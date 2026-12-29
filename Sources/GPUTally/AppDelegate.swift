import AppKit
import Combine
import GPUTallyCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private let settings = SettingsModel()
    private let updater = Updater()
    private var observers: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        if let problem = store.loadProblem {
            let alert = NSAlert()
            alert.messageText = String(localized: "設定ファイルを読み取れませんでした")
            alert.informativeText = problem
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        statusItem.button?.imagePosition = .imageLeading

        let content = PopoverView(store: store, updater: updater, openAbout: { [weak self] in self?.showSettings(.about) },
                                  openSettings: { [weak self] in self?.showSettings() })
        let host = NSHostingController(rootView: content
            .background { PopoverBackground().ignoresSafeArea() })
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.hasFullSizeContent = true  // 吹き出しの矢印まで同じ背景にする

        // objectWillChange は変更前に届くので、次の周回で読む。
        store.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in self?.updateStatusItem() }.store(in: &observers)
        followAppearance()
        updateStatusItem()
        store.start()
        updater.setAutomatic(store.config.checksForUpdates)
        if store.config.clusters.isEmpty || CommandLine.arguments.contains("--open-settings") { showSettings() }
    }

    /// 「ターミナルでログイン」で残した接続を、アプリを終えた後まで残さない。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard store.hasLogins else { return .terminateNow }
        Task {
            await store.closeLogins()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// ポップオーバーはアプリの外観を引き継がないので、macOS 側で切り替わったときも含めて毎回伝える。
    private func followAppearance() {
        store.$config.map(\.appearance).removeDuplicates()
            .sink { NSApp.appearance = $0?.nsAppearance }.store(in: &observers)
        NSApp.publisher(for: \.effectiveAppearance)
            .sink { [popover] in popover.appearance = $0 }.store(in: &observers)
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let cluster = store.selected
        let state = cluster.map { store.state($0.id) }
        let snapshot = state?.snapshot
        let quota = cluster.flatMap { c in snapshot.flatMap(c.quota(for:)) }

        button.image = quota.map { MeterIcon.meter(used: $0.fraction, elapsed: snapshot?.elapsedFraction) } ?? MeterIcon.plain()
        // 最新でない数字は薄く表示する。
        button.appearsDisabled = state?.error != nil

        var title = ""
        if let snapshot {
            switch store.config.menuBarDisplay {
            case .iconOnly: break
            case .used:
                if let cluster, let s = snapshot.slurm { title = s.total(for: cluster.scope).map { Format.hours($0) + "h" } ?? "—" }
                else if let v = snapshot.custom.flatMap({ $0.used ?? $0.remaining }) { title = Format.hours(v) }
            case .percent: title = quota.map { Format.percent($0.fraction) } ?? ""
            case .runningGPUs: if let cluster, let s = snapshot.slurm { title = "\(s.runningGPUs(for: cluster.scope).map(String.init) ?? "—") GPU" }
            }
        }
        button.title = title
        button.toolTip = cluster.map { c in
            let status = ConnectionStatus(store.state(c.id), isOffline: store.isOffline).title
            let last = snapshot.map { String(localized: "最終更新 \(Format.time($0.fetchedAt))") } ?? String(localized: "未取得")
            let usage = snapshot?.slurm.map { r in
                String(localized: "自分 \(Format.hours(r.mine.totalGPUHours)) / 全体 \(r.wholeTotal.map(Format.hours) ?? String(localized: "不明")) GPU時間")
            }
            return [c.displayName, usage, status, last].compactMap { $0 }.joined(separator: "\n")
        } ?? "GPUTally"
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc func showSettings() { showSettings(nil) }

    /// pane を渡すと、その項目を開く。
    private func showSettings(_ pane: SettingsModel.Pane?) {
        popover.performClose(nil)
        // 閉じていたら、いま選んでいるスパコンの設定から始める。編集中の内容は settings が持っているので残る。
        let isNew = settingsWindow?.isVisible != true
        if isNew {
            if let id = store.selected?.id { settings.pane = .cluster(id) } else { settings.add() }
            settingsWindow = SettingsView.makeWindow(store: store, model: settings, updater: updater)
            settingsWindow?.center()
        }
        if let pane { settings.pane = pane }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        // 最初の入力欄が選択された状態で開くと、うっかり打った文字で名前が変わるので外す。
        if isNew { DispatchQueue.main.async { [settingsWindow] in settingsWindow?.makeFirstResponder(nil) } }
    }

    /// Dock に出ないアプリでも、入力欄でコピーや貼り付けのショートカットを使えるようにする。
    private func installMenu() {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let item = NSMenuItem(), menu = NSMenu(title: title)
            for (t, action, key) in items { menu.addItem(withTitle: t, action: action, keyEquivalent: key) }
            item.submenu = menu
            main.addItem(item)
        }
        add("GPUTally", [(String(localized: "設定…"), #selector(showSettings as () -> Void), ","),
                       (String(localized: "GPUTallyを終了"), #selector(NSApplication.terminate(_:)), "q")])
        add(String(localized: "編集"), [(String(localized: "取り消す"), Selector(("undo:")), "z"), (String(localized: "やり直す"), Selector(("redo:")), "Z"),
                    (String(localized: "カット"), #selector(NSText.cut(_:)), "x"), (String(localized: "コピー"), #selector(NSText.copy(_:)), "c"),
                    (String(localized: "ペースト"), #selector(NSText.paste(_:)), "v"), (String(localized: "すべてを選択"), #selector(NSText.selectAll(_:)), "a")])
        add(String(localized: "ウインドウ"), [(String(localized: "閉じる"), #selector(NSWindow.performClose(_:)), "w")])
        NSApp.mainMenu = main
    }
}

/// 後ろのウィンドウや壁紙がぼけて透ける、従来の吹き出しの素材。
/// 新しいデザインの macOS では吹き出しの標準の背景がガラスに変わり、透け方が違ってしまうので、自分で敷く。
private struct PopoverBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
