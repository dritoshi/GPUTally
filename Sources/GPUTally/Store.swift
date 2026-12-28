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
    @Published private(set) var nextRefresh: Date?
    /// Mac 自体がネットワークにつながっていない。
    @Published private(set) var isOffline = false

    let ssh = SSHClient()
    private let directory: URL
    private var timer: Timer?
    private var retryTimer: Timer?
    private let pathMonitor = NWPathMonitor()
    private var pathChange: Task<Void, Never>?
    private var loginWatch: Task<Void, Never>?

    init() {
        // GPUTALLY_HOME は、動作確認のときに本番の設定と分けるための環境変数。
        if let home = ProcessInfo.processInfo.environment["GPUTALLY_HOME"] {
            directory = URL(fileURLWithPath: home, isDirectory: true)
        } else {
            directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("GPUTally", isDirectory: true)
        }
        config = Self.load(AppConfig.self, from: directory.appendingPathComponent("config.json")) ?? AppConfig()
        let cache = Self.load([UUID: UsageSnapshot].self, from: directory.appendingPathComponent("cache.json")) ?? [:]
        // 以前の版が保存した使用量は中身を読めないので、取り直すまで表示しない。
        for c in config.clusters { states[c.id] = ClusterState(snapshot: cache[c.id].flatMap { $0.isEmpty ? nil : $0 }) }
    }

    var selected: ClusterConfig? {
        config.clusters.first { $0.id == config.selectedClusterID } ?? config.clusters.first
    }

    func state(_ id: UUID) -> ClusterState { states[id] ?? ClusterState() }

    // MARK: 設定

    func select(_ id: UUID) { config.selectedClusterID = id; saveConfig() }

    func setRefreshMinutes(_ m: Int) { config.refreshMinutes = m; saveConfig(); startTimer() }

    func setMenuBarDisplay(_ d: MenuBarDisplay) { config.menuBarDisplay = d; saveConfig() }

    func setAppearance(_ a: Appearance?) { config.appearance = a; saveConfig() }

    func setChecksForUpdates(_ on: Bool) { config.checksForUpdates = on; saveConfig() }

    func save(_ cluster: ClusterConfig) {
        if let i = config.clusters.firstIndex(where: { $0.id == cluster.id }) {
            config.clusters[i] = cluster
        } else {
            config.clusters.append(cluster)
        }
        saveConfig()
        // 条件を変えると前の数字は意味が変わるので、残さずに取り直す。
        states[cluster.id] = ClusterState()
        saveCache()
        Task { await refresh(cluster.id) }
    }

    func remove(_ id: UUID) {
        config.clusters.removeAll { $0.id == id }
        if config.selectedClusterID == id { config.selectedClusterID = nil }
        states[id] = nil
        saveConfig(); saveCache()
    }

    // MARK: 取得

    func start() {
        startTimer()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll(automatic: true) }
        }
        watchNetwork()
        Task { await refreshAll(automatic: true) }
    }

    /// VPN につないだら、次の定期更新を待たずに取り直す。
    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status == .unsatisfied
            Task { @MainActor in
                guard let self else { return }
                if self.isOffline != offline { self.isOffline = offline }
                // VPN の接続中は通知が続けて届くので、落ち着いてから一度だけ試す。
                self.pathChange?.cancel()
                self.pathChange = Task {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { await self.retryUnreachable() }
                }
            }
        }
        pathMonitor.start(queue: .main)
        // VPN の種類によっては経路の変化が通知されないので、届くようになったかを1分ごとにも見る。
        retryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.retryUnreachable() }
        }
    }

    private func retryUnreachable() async {
        guard !isOffline else { return }
        for c in config.clusters {
            guard state(c.id).error?.isNetwork == true, let target = await ssh.networkTarget(host: c.sshHost),
                  await Reachability.probe(target) == .reachable else { continue }
            await refresh(c.id, automatic: true)
        }
    }

    private func startTimer() {
        timer?.invalidate()
        defer { nextRefresh = timer?.fireDate }
        timer = Timer.scheduledTimer(withTimeInterval: Double(config.refreshMinutes) * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.nextRefresh = self?.timer?.fireDate
                await self?.refreshAll(automatic: true)
            }
        }
    }

    func refreshAll(automatic: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for c in config.clusters { group.addTask { await self.refresh(c.id, automatic: automatic) } }
        }
    }

    func refresh(_ id: UUID, automatic: Bool = false) async {
        guard let c = config.clusters.first(where: { $0.id == id }), !state(id).isLoading else { return }
        states[id, default: ClusterState()].isLoading = true
        // 認証に失敗したまま自動で再試行を続けると、不正アクセスとみなされて遮断されかねない。
        if automatic, state(id).error?.needsUser == true, await !ssh.hasSharedConnection(host: c.sshHost) {
            states[id]?.isLoading = false
            return
        }
        let result: Result<UsageSnapshot, Error>
        do { result = .success(try await Fetcher(ssh: ssh).fetch(c)) } catch { result = .failure(error) }

        // 取得中に設定が変わったり削除されたりしていたら、結果を捨てる。
        guard let current = config.clusters.first(where: { $0.id == id }) else { return }
        guard current == c else {
            states[id]?.isLoading = false
            return await refresh(id)
        }
        switch result {
        case .success(let s): states[id] = ClusterState(snapshot: s)
        case .failure(let e):
            states[id]?.isLoading = false
            states[id]?.error = e as? FetchError ?? .connection(e.localizedDescription)
        }
        saveCache()
    }

    /// ターミナルで認証してもらい、つながったら自動で取得する。
    func login(_ c: ClusterConfig) {
        loginWatch?.cancel()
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

    // MARK: 保存

    private func saveConfig() { write(config, to: "config.json") }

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

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do { return try JSONDecoder().decode(type, from: data) } catch {
            // 読めない設定を黙って上書きしない。
            let backup = url.appendingPathExtension("broken")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: url, to: backup)
            NSLog("GPUTally: couldn't read %@: %@", url.path, error.localizedDescription)
            return nil
        }
    }
}
