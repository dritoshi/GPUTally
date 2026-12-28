import AppKit
import GPUTallyCore

/// 新しい版があるかの確認。入れ替えはせず、方法を案内する。
@MainActor
final class Updater: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, upToDate, available(Updates.Release), failed(String)
    }

    @Published private(set) var phase = Phase.idle
    private var timer: Timer?

    /// 開発中に実行ファイルを直接起動したときは nil。
    static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    static let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    static let buildDate = (Bundle.main.infoDictionary?["GPUTallyBuildDate"] as? String)
        .flatMap { try? Date($0, strategy: .iso8601) }
    /// Homebrew は、版ごとの Cellar フォルダーに本体を置く。
    static let isHomebrew = Bundle.main.bundleURL.resolvingSymlinksInPath().path.contains("/Cellar/")

    var release: Updates.Release? {
        if case .available(let r) = phase { return r }
        return nil
    }

    /// 起動時と、その後1日ごとに確認する。
    func setAutomatic(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        guard on else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check(automatic: true) }
        }
        Task { await check(automatic: true) }
    }

    func check(automatic: Bool = false) async {
        guard let current = Self.version, phase != .checking else { return }
        let before = phase
        phase = .checking
        // GPUTALLY_UPDATE_URL は、動作確認のときに手元のサーバーを見るための環境変数。
        let override = ProcessInfo.processInfo.environment["GPUTALLY_UPDATE_URL"].flatMap(URL.init(string:))
        do {
            let latest = try await Updates.latest(from: override ?? Updates.latestURL)
            phase = Updates.isNewer(latest.version, than: current) ? .available(latest) : .upToDate
        } catch {
            // 自動の確認では、つながらないことをわざわざ知らせない。
            phase = automatic ? before : .failed(error.localizedDescription)
        }
    }
}
