import AppKit
import SwiftUI

@MainActor
enum Snapshot {
    /// settings は設定画面で開く項目（general, display, about, cluster, new）。nil ならメニューバーから開く画面を書き出す。
    static func write(to path: String, dark: Bool, settings: String?) {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let store = Store(), updater = Updater()
        Task {
            // 新しい版があるときの見た目は、手元のサーバーを指定したときだけ書き出す。
            if ProcessInfo.processInfo.environment["GPUTALLY_UPDATE_URL"] != nil { await updater.check() }
            let window: NSWindow
            if let settings {
                let model = SettingsModel()
                switch settings {
                case "general": model.pane = .general
                case "display": model.pane = .display
                case "about": model.pane = .about
                case "new": model.add()
                default: if let id = store.selected?.id { model.pane = .cluster(id) }
                }
                window = SettingsView.makeWindow(store: store, model: model, updater: updater)
                // 画面には出さずに、実際のウィンドウとして配置する。
                window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
                window.orderBack(nil)
                try? await Task.sleep(for: .seconds(1))
            } else {
                await store.refreshAll()
                let host = NSHostingView(rootView: PopoverView(store: store, updater: updater, openAbout: {}, openSettings: {})
                    .background(Color(nsColor: .windowBackgroundColor)))
                window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 400),
                                  styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                // 高さの計算が落ち着くまで、配置を何度か繰り返す。
                for _ in 0..<5 {
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            // タイトルバーも含めて描く。
            let view = window.contentView!.superview ?? window.contentView!
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            do {
                try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        NSApp.run()
    }
}
