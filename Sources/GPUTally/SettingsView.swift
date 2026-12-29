import GPUTallyCore
import ServiceManagement
import SwiftUI

/// 設定画面で開いている項目と、編集中の内容。別の項目を見たり、ウィンドウを閉じたりしても消えない。
@MainActor
final class SettingsModel: ObservableObject {
    enum Pane: Hashable { case general, display, about, cluster(UUID) }

    @Published var pane = Pane.general
    /// 保存済みの内容と違うスパコンだけを持つ。
    @Published private(set) var drafts: [UUID: ClusterConfig] = [:]
    /// 追加中で、まだ保存していないスパコン。
    @Published private(set) var newID: UUID?
    /// 取得済みの account 一覧。スパコンを選び直すたびにログインし直さないように取っておく。
    @Published var accountCache: [ClusterConfig.ConnectionKey: [String]] = [:]
    /// 編集を取り消したときに、入力欄を作り直すための番号。
    @Published private(set) var revision = 0
    weak var window: NSWindow?

    func add() {
        let c = newID.flatMap { drafts[$0] } ?? ClusterConfig()
        drafts[c.id] = c
        newID = c.id
        pane = .cluster(c.id)
    }

    func edit(_ c: ClusterConfig, saved: ClusterConfig?) { drafts[c.id] = c == saved ? nil : c }

    /// 保存したので、編集中の内容を手放す。
    func finish(_ id: UUID) {
        drafts[id] = nil
        if newID == id { newID = nil }
    }

    func discard(_ id: UUID) {
        finish(id)
        revision += 1
    }
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var model: SettingsModel
    let updater: Updater

    static func makeWindow(store: Store, model: SettingsModel, updater: Updater) -> NSWindow {
        let view = SettingsView(store: store, model: model, updater: updater)
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = view.title
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        // 中身が空でもツールバーを付けると、「システム設定」のように項目名が右側の上に出る。
        w.toolbar = NSToolbar()
        w.toolbarStyle = .unifiedCompact
        w.titlebarSeparatorStyle = .none
        model.window = w
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 820, height: 680))
        w.contentMinSize = NSSize(width: 720, height: 480)
        return w
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)  // 最後に書かないと効かない
        } detail: {
            detail
        }
        .onChange(of: title) { model.window?.title = title }
    }

    private var sidebar: some View {
        // 何も無いところをクリックしても、選択を外さない。
        List(selection: Binding<SettingsModel.Pane?>(get: { model.pane }, set: { if let p = $0 { model.pane = p } })) {
            Section {
                SidebarRow(title: "一般", symbol: "gearshape.fill", color: .gray).tag(SettingsModel.Pane.general)
                SidebarRow(title: "表示", symbol: "circle.lefthalf.filled", color: .blue).tag(SettingsModel.Pane.display)
                SidebarRow(title: "情報", symbol: "info", color: .teal).tag(SettingsModel.Pane.about)
            }
            Section("スパコン") {
                ForEach(store.config.clusters) { c in
                    ClusterRow(name: c.displayName, state: store.state(c.id), isOffline: store.isOffline,
                               isEdited: model.drafts[c.id] != nil)
                        .tag(SettingsModel.Pane.cluster(c.id))
                }
                if let id = model.newID {
                    SidebarRow(title: "新しいスパコン", symbol: "plus", color: .secondary).tag(SettingsModel.Pane.cluster(id))
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button("スパコンを追加", systemImage: "plus", action: model.add)
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 12)
        }
    }

    private var title: String {
        switch model.pane {
        case .general: return String(localized: "一般")
        case .display: return String(localized: "表示")
        case .about: return String(localized: "情報")
        case .cluster(let id): return saved(id)?.displayName ?? String(localized: "新しいスパコン")
        }
    }

    private func saved(_ id: UUID) -> ClusterConfig? { store.config.clusters.first { $0.id == id } }

    @ViewBuilder private var detail: some View {
        switch model.pane {
        case .general: GeneralPane(store: store)
        case .display: DisplayPane(store: store)
        case .about: AboutPane(store: store, updater: updater)
        case .cluster(let id):
            let saved = saved(id)
            if let current = model.drafts[id] ?? saved {
                ClusterEditor(
                    store: store,
                    draft: Binding(get: { model.drafts[id] ?? current }, set: { model.edit($0, saved: saved) }),
                    saved: saved,
                    accountCache: $model.accountCache,
                    save: { store.save(current); model.finish(id) },
                    discard: {
                        model.discard(id)
                        if saved == nil { model.pane = store.selected.map { .cluster($0.id) } ?? .general }
                    },
                    remove: {
                        store.remove(id)
                        model.discard(id)
                        model.pane = store.selected.map { .cluster($0.id) } ?? .general
                    }
                )
                .id("\(id) \(model.revision)")
            } else {
                ContentUnavailableView("スパコンを選択してください", systemImage: "server.rack")
            }
        }
    }
}

// MARK: サイドバー

private struct SidebarRow: View {
    let title: LocalizedStringKey
    let symbol: String
    let color: Color
    var body: some View {
        HStack(spacing: 8) {
            IconChip(symbol: symbol, color: color)
            Text(title).lineLimit(1)
        }
    }
}

private struct ClusterRow: View {
    let name: String
    let state: ClusterState
    let isOffline: Bool
    let isEdited: Bool

    var body: some View {
        let status = ConnectionStatus(state, isOffline: isOffline)
        HStack(spacing: 8) {
            IconChip(symbol: "server.rack", color: .indigo)
            Text(name).lineLimit(1)
            Spacer(minLength: 4)
            if isEdited {
                Image(systemName: "pencil").foregroundStyle(.secondary).help("保存していない変更があります")
                    .accessibilityLabel("保存していない変更があります")
            }
            if state.isLoading {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: status.symbol).font(.caption).foregroundStyle(status.color)
                    .help(status.title).accessibilityLabel(status.title)
            }
        }
    }
}

// MARK: 部品

/// 「システム設定」のような、色付きの角丸に入れたアイコン。
struct IconChip: View {
    let symbol: String
    let color: Color
    var side: CGFloat = 20
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.55, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(color.gradient, in: .rect(cornerRadius: side * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// 項目名と、その下の短い説明。
struct RowLabel: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    init(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) { self.title = title; self.detail = detail }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 節の下の説明。標準では右に寄るので、左に揃える。
struct SectionNote: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    func settingsForm() -> some View { formStyle(.grouped).toggleStyle(.switch).scrollContentBackground(.hidden) }
}

extension Appearance {
    var nsAppearance: NSAppearance? { NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
}

// MARK: アプリの設定

private struct DisplayPane: View {
    @ObservedObject var store: Store
    var body: some View {
        Form {
            Section {
                Picker("外観", selection: Binding(get: { store.config.appearance }, set: store.setAppearance)) {
                    Text("システムに合わせる").tag(Appearance?.none)
                    Text("ライト").tag(Appearance?.some(.light))
                    Text("ダーク").tag(Appearance?.some(.dark))
                }
                .pickerStyle(.segmented)
            } footer: {
                SectionNote("設定画面と、メニューバーから開く画面に反映します。メニューバーのアイコンの色はmacOSが決めます。")
            }
            Section("メニューバー") {
                Picker("アイコンの横に出す内容", selection: Binding(get: { store.config.menuBarDisplay }, set: store.setMenuBarDisplay)) {
                    Text("なし（アイコンのみ）").tag(MenuBarDisplay.iconOnly)
                    Text("累積の使用量").tag(MenuBarDisplay.used)
                    Text("上限に対する割合").tag(MenuBarDisplay.percent)
                    Text("実行中のGPU数").tag(MenuBarDisplay.runningGPUs)
                }
            }
        }
        .settingsForm()
    }
}

private struct GeneralPane: View {
    @ObservedObject var store: Store
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchError: String?

    var body: some View {
        Form {
            Section {
                Picker(selection: Binding(get: { store.config.defaultInterval }, set: store.setRefreshMinutes)) {
                    ForEach(Format.intervalChoices(including: store.config.defaultInterval), id: \.self) { Text(Format.interval($0)).tag($0) }
                } label: {
                    RowLabel("自動更新の間隔", "スパコンに負荷をかけないよう、最短は1時間です。スパコンごとの間隔は、それぞれの設定で変えられます。届かなかったスパコンは、VPNにつながると間隔を待たずに更新します。")
                }
                Toggle("ログイン時に起動", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        guard on != (SMAppService.mainApp.status == .enabled) else { return }
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            launchError = nil
                        } catch {
                            launchError = error.localizedDescription
                            launchAtLogin = !on
                        }
                    }
                if let launchError { Text(launchError).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .settingsForm()
    }
}
