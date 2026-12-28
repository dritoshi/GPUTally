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
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
