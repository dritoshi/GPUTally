import AppKit
import GPUTallyCore
import Network
import SwiftUI

struct ClusterState {
    var snapshot: UsageSnapshot?
    var error: FetchError?
    var isLoading = false
}

@MainActor
final class Store: ObservableObject {
    @Published private(set) var config: AppConfig
    @Published private(set) var states: [UUID: ClusterState] = [:]
    /// 次に自動更新する時刻。
    @Published private(set) var nextRefresh: [UUID: Date] = [:]
    /// Mac 自体がネットワークにつながっていない。
    @Published private(set) var isOffline = false

    let ssh = SSHClient()
    private let directory: URL
    private let history: HistoryFolder
    private var timer: Timer?
    /// 最後に取得を始めた時刻。
    private var attempts: [UUID: Date] = [:]
    private var retryTimer: Timer?
    private let pathMonitor = NWPathMonitor()
    private var pathChange: Task<Void, Never>?
    private var knowsPath = false
    private var loginWatch: Task<Void, Never>?
    private var fetches: [UUID: Task<UsageSnapshot, Error>] = [:]
    /// 前回の取得に失敗した後で、届かないことを確かめたスパコン。
    private var blocked: Set<UUID> = []
    /// 「ターミナルでログイン」を使った接続先。
    private var loginHosts: Set<String> = []
    /// 設定ファイルを読めなかったときの説明。
    private(set) var loadProblem: String?
    /// 読めない設定ファイルをよけられなかったら、上書きしないよう保存を止める。
    private var canSaveConfig = true

    init() {
        // GPUTALLY_HOME は、動作確認のときに本番の設定と分けるための環境変数。
        if let home = ProcessInfo.processInfo.environment["GPUTALLY_HOME"] {
            directory = URL(fileURLWithPath: home, isDirectory: true)
        } else {
            directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("GPUTally", isDirectory: true)
        }
        history = HistoryFolder(url: directory.appendingPathComponent("history", isDirectory: true))
        let file = directory.appendingPathComponent("config.json")
        do { config = try Self.load(AppConfig.self, from: file) ?? AppConfig() } catch {
            config = AppConfig()
            let kept = "config-unreadable-\(Int(Date().timeIntervalSince1970)).json"
            do {
                try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent(kept))
                loadProblem = String(localized: "設定が空の状態で始めます。元のファイルは、同じフォルダーの \(kept) に残しました。")
            } catch {
                canSaveConfig = false
                loadProblem = String(localized: "元のファイルを上書きしないよう、終了するまで設定の変更を保存しません。")
            }
            loadProblem! += "\n\n\(directory.path)\n\(error.localizedDescription)"
        }
        // 使用量は取り直せるので、読めなければ捨てる。
        let cache = (try? Self.load([UUID: UsageSnapshot].self, from: directory.appendingPathComponent("cache.json"))) ?? [:]
        // 以前の版が保存した使用量は中身を読めないので、取り直すまで表示しない。
        for c in config.clusters { states[c.id] = ClusterState(snapshot: cache[c.id].flatMap { $0.isEmpty ? nil : $0 }) }
    }

    var selected: ClusterConfig? {
        config.clusters.first { $0.id == config.selectedClusterID } ?? config.clusters.first
    }

    func state(_ id: UUID) -> ClusterState { states[id] ?? ClusterState() }

    // MARK: 設定

    func select(_ id: UUID) { config.selectedClusterID = id; saveConfig() }

    func setRefreshMinutes(_ m: Int) { config.refreshMinutes = m; saveConfig(); schedule() }

    func setMenuBarDisplay(_ d: MenuBarDisplay) { config.menuBarDisplay = d; saveConfig() }

    func setAppearance(_ a: Appearance?) { config.appearance = a; saveConfig() }

    func setChecksForUpdates(_ on: Bool) { config.checksForUpdates = on; saveConfig() }

    func save(_ cluster: ClusterConfig) {
        let old = config.clusters.first { $0.id == cluster.id }
        if let i = config.clusters.firstIndex(where: { $0.id == cluster.id }) {
            config.clusters[i] = cluster
        } else {
            config.clusters.append(cluster)
        }
        saveConfig()
        // 表示名などを変えただけなら、前の数字をそのまま使える。
        if let old, old.fetchesSame(as: cluster) { return schedule() }
        // 条件を変えると前の数字は意味が変わるので、残さずに取り直す。
        cancelFetch(cluster.id)
        states[cluster.id] = ClusterState()
        saveCache()
        if let old { closeLogin(old.sshHost) }
        Task { await refresh(cluster.id) }
    }

    func remove(_ id: UUID) {
        let host = config.clusters.first { $0.id == id }?.sshHost
        config.clusters.removeAll { $0.id == id }
        if config.selectedClusterID == id { config.selectedClusterID = nil }
        cancelFetch(id)
        states[id] = nil
        attempts[id] = nil
        history.remove(id)
        saveConfig(); saveCache(); schedule()
        if let host { closeLogin(host) }
    }

    // MARK: 取得

    func start() {
        history.removeAll(except: Set(config.clusters.map(\.id)))
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshDue() }
        }
        watchNetwork()
        Task { await refreshDue() }
    }

    /// VPN につないだら、次の定期更新を待たずに取り直す。
    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status == .unsatisfied
            Task { @MainActor in
                guard let self else { return }
                if self.isOffline != offline { self.isOffline = offline }
                // 監視を始めた直後にも、変化が無くても1回届く。
                guard self.knowsPath else { self.knowsPath = true; return }
                // VPN の接続中は通知が続けて届くので、落ち着いてから一度だけ試す。
                self.pathChange?.cancel()
                self.pathChange = Task {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { await self.retryUnreachable(networkChanged: true) }
                }
            }
        }
        pathMonitor.start(queue: .main)
        // VPN の種類によっては経路の変化が通知されないので、届くようになったかを1分ごとにも見る。
        retryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.retryUnreachable() }
        }
    }

    /// つながるようになったスパコンを取り直す。
    /// 届くのに失敗しているスパコンは、混んでいるか、踏み台の奥が止まっている。1分ごとに取り直すと、負荷をかけたり、
    /// 踏み台へのログインを繰り返して不正アクセスとみなされたりするので、定期更新に任せる。
    private func retryUnreachable(networkChanged: Bool = false) async {
        guard !isOffline else { return }
        for c in config.clusters where fetches[c.id] == nil {
            switch state(c.id).error {
            case .unreachable?: break
            case .timeout? where networkChanged: break  // 取得の途中で VPN が切れていたのかもしれない
            default: continue
            }
            guard await isReachable(c) else { blocked.insert(c.id); continue }
            if blocked.remove(c.id) != nil || networkChanged { await refresh(c.id, automatic: true) }
        }
    }

    private func isReachable(_ c: ClusterConfig) async -> Bool {
        guard let target = await ssh.networkTarget(host: c.sshHost) else { return false }
        return await Reachability.probe(target) == .reachable
    }

    /// 次に取得する時刻が来たら起きるようにする。
    private func schedule() {
        let now = Date()
        nextRefresh = Dictionary(config.clusters.map { ($0.id, nextFetch(of: $0, now: now)) }, uniquingKeysWith: { a, _ in a })
        timer?.invalidate()
        timer = nil
        // 取得中のスパコンは、始めた時刻から数えるので、もう次の時刻になっている。
        guard let next = nextRefresh.values.min() else { return }
        timer = Timer.scheduledTimer(withTimeInterval: max(next.timeIntervalSince(now), 1), repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.refreshDue() }
        }
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for c in config.clusters { group.addTask { await self.refresh(c.id) } }
        }
    }

    /// 前回から設定した間隔が過ぎたスパコンだけを取り直す。起動やスリープからの復帰が続いても、間隔より短くはならない。
    private func refreshDue() async {
        let now = Date()
        await withTaskGroup(of: Void.self) { group in
            for c in config.clusters where fetches[c.id] == nil && nextFetch(of: c, now: now) <= now {
                group.addTask { await self.refresh(c.id, automatic: true) }
            }
        }
        schedule()
    }

    private func nextFetch(of c: ClusterConfig, now: Date) -> Date {
        config.nextFetch(of: c, last: attempts[c.id] ?? states[c.id]?.snapshot?.fetchedAt, now: now)
    }

    func refresh(_ id: UUID, automatic: Bool = false) async {
        guard let c = config.clusters.first(where: { $0.id == id }), fetches[id] == nil else { return }
        // 認証に失敗したまま自動で再試行を続けると、不正アクセスとみなされて遮断されかねない。
        let needsLogin = automatic && state(id).error?.needsUser == true
        let task = Task { [ssh, history] in
            if needsLogin, await !ssh.hasSharedConnection(host: c.sshHost) { throw CancellationError() }
            return try await Fetcher(ssh: ssh, history: history).fetch(c)
        }
        fetches[id] = task
        attempts[id] = Date()
        schedule()
        states[id, default: ClusterState()].isLoading = true
        let result = await task.result

        // 取得中に条件が変わったり削除されたりしていたら、結果を捨てる。
        guard fetches[id] == task else { return }
        fetches[id] = nil
        states[id]?.isLoading = false
        switch result {
        case .success(let s): states[id] = ClusterState(snapshot: s)
        case .failure(is CancellationError): return
        case .failure(let e): states[id]?.error = e as? FetchError ?? .connection(e.localizedDescription)
        }
        blocked.remove(id)
        saveCache()
        if case .unreachable? = state(id).error, await !isReachable(c) { blocked.insert(id) }
    }

    private func cancelFetch(_ id: UUID) {
        fetches.removeValue(forKey: id)?.cancel()
        blocked.remove(id)
    }

    /// ターミナルで認証してもらい、つながったら自動で取得する。
    func login(_ c: ClusterConfig) {
        loginWatch?.cancel()
        loginHosts.insert(c.sshHost)
        loginWatch = Task {
            let file = directory.appendingPathComponent("login.command")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await ssh.loginScript(host: c.sshHost).write(to: file, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            } catch {
                states[c.id, default: ClusterState()].error = .connection(error.localizedDescription)
                return
            }
            NSWorkspace.shared.open(file)
            for _ in 0..<100 {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
                if await ssh.hasSharedConnection(host: c.sshHost) { return await refresh(c.id) }
            }
        }
    }

    /// ほかに使うスパコンが無ければ、残しておいた接続を切る。
    private func closeLogin(_ host: String) {
        guard hasLogins, !config.clusters.contains(where: { $0.sshHost == host }) else { return }
        Task { await ssh.closeSharedConnection(host: host) }
    }

    /// アプリ用の場所に、ログイン済みの接続が残っているか。
    var hasLogins: Bool {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh").path
        return (try? FileManager.default.contentsOfDirectory(atPath: folder))?.contains { $0.hasPrefix("gputally-") } == true
    }

    func closeLogins() async {
        await withTaskGroup(of: Void.self) { [ssh] group in
            for host in loginHosts.union(config.clusters.map(\.sshHost)) {
                group.addTask { await ssh.closeSharedConnection(host: host) }
            }
        }
    }

    // MARK: 保存

    private func saveConfig() { if canSaveConfig { write(config, to: "config.json") } }

    private func saveCache() { write(states.compactMapValues(\.snapshot), to: "cache.json") }

    private func write<T: Encodable>(_ value: T, to name: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(value).write(to: directory.appendingPathComponent(name), options: .atomic)
        } catch {
            NSLog("GPUTally: couldn't save %@: %@", name, error.localizedDescription)
        }
    }

    /// ファイルが無ければ nil。
    private static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) } catch CocoaError.fileReadNoSuchFile { return nil }
    }
}
