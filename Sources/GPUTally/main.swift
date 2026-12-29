import AppKit
import SwiftUI

MainActor.assumeIsolated {
    let app = NSApplication.shared
    if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > i + 1 {
        // 画面を PNG に書き出して終了する（見た目の確認用）。
        app.setActivationPolicy(.prohibited)
        let dark = CommandLine.arguments.contains("--dark")
        let settings = CommandLine.arguments.firstIndex(of: "--settings").map { CommandLine.arguments.dropFirst($0 + 1).first ?? "" }
        Snapshot.write(to: CommandLine.arguments[i + 1], dark: dark, settings: settings)
    } else {
        replaceOlderInstances()
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// 更新した後に、古い版を終了しないまま新しい版を開くと、2つが同時に動いて互いの設定を上書きする。
/// 後から起動したほうだけを残す。設定を読む前に済ませる。
@MainActor
private func replaceOlderInstances() {
    // 動作確認のために設定を分けて起動したときは、普段使っているほうを終了させない。
    guard ProcessInfo.processInfo.environment["GPUTALLY_HOME"] == nil, let id = Bundle.main.bundleIdentifier else { return }
    let me = NSRunningApplication.current, started = me.launchDate ?? Date()
    let older = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        .filter { $0 != me && ($0.launchDate ?? .distantPast) < started }
    func isAlive(_ a: NSRunningApplication) -> Bool { kill(a.processIdentifier, 0) == 0 }
    older.forEach { $0.terminate() }
    let deadline = Date().addingTimeInterval(8)
    while older.contains(where: isAlive), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    older.filter(isAlive).forEach { $0.forceTerminate() }
}
