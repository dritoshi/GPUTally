import GPUTallyCore
import SwiftUI

struct ClusterEditor: View {
    @ObservedObject var store: Store
    @Binding var draft: ClusterConfig
    let saved: ClusterConfig?
    var save: () -> Void
    var discard: () -> Void
    var remove: () -> Void

    @State private var steps: [DiagnosisStep] = []
    @State private var test: Task<Void, Never>?
    @State private var showGuide: Bool
    /// 案内のコマンドに入れる鍵ファイル。
    @State private var keyFile = "~/.ssh/id_ed25519"
    @State private var confirmRemove = false
    @State private var accountsText: String
    @State private var limitText: String
    @Binding private var accountCache: [ClusterConfig.ConnectionKey: [String]]
    @State private var loadingAccounts = false
    @State private var accountsError: String?
    /// 一覧があっても、名前を直接入力する。
    @State private var typesAccount = false
    private let hosts = SSHConfigHosts.load()

    init(store: Store, draft: Binding<ClusterConfig>, saved: ClusterConfig?,
         accountCache: Binding<[ClusterConfig.ConnectionKey: [String]]>,
         save: @escaping () -> Void, discard: @escaping () -> Void, remove: @escaping () -> Void) {
        self.store = store; _draft = draft; self.saved = saved; _accountCache = accountCache
        self.save = save; self.discard = discard; self.remove = remove
        _showGuide = State(initialValue: saved == nil)
        _accountsText = State(initialValue: draft.wrappedValue.accounts.joined(separator: ", "))
        _limitText = State(initialValue: draft.wrappedValue.limitGPUHours.map { $0.formatted(.number.grouping(.never)) } ?? "")
    }

    private var state: ClusterState { store.state(draft.id) }
    /// 保存済みの設定で、いま取得できている。
    private var isLive: Bool { state.snapshot != nil && state.error == nil }
    /// 最後に取得したときの「全体」の範囲。
    private var whole: SlurmReport.Whole { state.snapshot?.slurm?.whole ?? .account }

    private var limitError: String? {
        limitText.isEmpty || draft.limitGPUHours != nil ? nil : String(localized: "上限は0より大きい数値で入力してください")
    }
    private var problem: String? { limitError ?? draft.validationError() }

    var body: some View {
        Form {
            summary
            connection
            diagnosis
            if draft.kind == .slurm { target } else { command; period }
            if draft.kind == .slurm { limit }
            interval
            if saved != nil { removal }
        }
        .settingsForm()
        .safeAreaInset(edge: .bottom, spacing: 0) { if saved == nil || draft != saved || problem != nil { saveBar } }
        .onChange(of: draft) { old, new in invalidateTest(old, new) }
        .onChange(of: draft.connectionKey) { accountsError = nil; typesAccount = false }
        // すでに更新できているスパコンなら、設定を開いただけで一覧を出す。
        .task(id: canAutoLoad) { if canAutoLoad { await loadAccounts() } }
        .onDisappear(perform: stopTest)
        .task(id: draft.sshHost) { await findKeyFile() }
        .onChange(of: accountsText) { _, t in
            draft.accounts = t.split(whereSeparator: { ",、 　".contains($0) }).map(String.init)
        }
        .onChange(of: limitText) { _, t in
            draft.limitGPUHours = Double(t.replacingOccurrences(of: ",", with: "")).flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        }
    }

    /// 見出しと、いま更新できているか。
    private var summary: some View {
        Section {
            HStack(spacing: 12) {
                IconChip(symbol: "server.rack", color: .indigo, side: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(saved == nil ? String(localized: "新しいスパコン") : draft.displayName).font(.title3.weight(.semibold)).lineLimit(1)
                    Text(saved == nil ? "SSHの接続先を入力し、接続テストで確かめてから追加します。" : "\(draft.sshHost)・\(source)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if saved != nil {
                    if state.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("更新", systemImage: "arrow.clockwise") { Task { await store.refresh(draft.id) } }
                    }
                }
            }
            .padding(.vertical, 4)
            if saved != nil {
                let status = ConnectionStatus(state, isOffline: store.isOffline)
                LabeledContent {
                    HStack(spacing: 5) {
                        Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
                        Text(status.title)
                    }
                } label: {
                    if status.advice.isEmpty { Text("状態") } else { RowLabel("状態", "\(status.advice)") }
                }
                if let s = state.snapshot {
                    LabeledContent("最終更新", value: Format.time(s.fetchedAt))
                    if let r = s.slurm {
                        LabeledContent("累積", value: String(localized:
                            "自分 \(Format.hours(r.mine.totalGPUHours)) / \(r.whole.label) \(r.wholeTotal.map(Format.hours) ?? "—") GPU時間"))
                    }
                }
            }
        }
    }

    private var source: String { draft.kind == .slurm ? "Slurm" : String(localized: "コマンドで取得") }

    private var connection: some View {
        Section("接続") {
            TextField("表示名", text: $draft.name, prompt: Text("例: 研究室クラスタ"))
            HStack {
                TextField("SSHの接続先", text: $draft.sshHost, prompt: Text("~/.ssh/configのHost名、またはuser@host"))
                if !hosts.isEmpty {
                    Menu("選択") { ForEach(hosts, id: \.self) { h in Button(h) { draft.sshHost = h } } }
                        .fixedSize()
                }
            }
            Picker("取得方法", selection: $draft.kind) {
                Text("Slurm").tag(SourceKind.slurm)
                Text("その他（コマンドを指定）").tag(SourceKind.custom)
            }
            TextField(text: $draft.setupCommand, prompt: Text("例: module load slurm")) {
                RowLabel("事前コマンド", "Slurmを使う前に必要な場合だけ入力します。")
            }
        }
    }

    private var guide: some View {
        DisclosureGroup("接続の準備", isExpanded: $showGuide) {
            VStack(alignment: .leading, spacing: 12) {
                GuideStep(1, "必要ならVPNに接続します", "いつものVPNアプリでつないでください。GPUTallyはVPNを操作しません。")
                GuideStep(2, "ターミナルからパスワードなしで入れるか確かめます", "GPUTallyは同じ鍵と ~/.ssh/config を使います。",
                          command: "ssh \(draft.hostError() != nil ? String(localized: "接続先") : RemoteScript.word(draft.sshHost))")
                GuideStep(3, "鍵にパスフレーズがあれば、ssh-agentに登録します", "GPUTallyはパスフレーズを尋ねません。",
                          command: "ssh-add --apple-use-keychain \(RemoteScript.word(keyFile))")
                GuideStep(4, "パスワードやワンタイムパスワードが必要な場合",
                          "「ターミナルでログイン」で一度認証すると、その接続が続く間は自動で更新します。")
            }
            .padding(.vertical, 6)
        }
    }

    private var diagnosis: some View {
        Section {
            ForEach(steps) { StepRow(step: $0) }
            // 選ぶ欄は画面の下に隠れやすいので、選べるようになったことをここで知らせる。
            if !steps.isEmpty, let names = accountCache[draft.connectionKey] {
                Label(draft.kind == .slurm ? "所属するaccountが\(names.count)個見つかりました。下の「集計」で選べます。"
                                           : "所属するグループが\(names.count)個見つかりました。下の「取得コマンド」で選べます。",
                      systemImage: "arrow.down.circle")
            }
            HStack {
                Button(steps.isEmpty ? "接続テスト" : "もう一度テスト", action: runTest)
                    .disabled(problem != nil || test != nil)
                Button("ターミナルでログイン") { store.login(draft) }.disabled(problem != nil)
                Spacer()
                if test != nil { ProgressView().controlSize(.small) }
            }
            guide
        } header: { Text("接続の確認") }
    }

    private var target: some View {
        Section {
            if noAccounts {
                LabeledContent("account", value: String(localized: "使われていません"))
            } else {
                accountRow("account", prompt: "課題番号など。空なら所属すべて")
            }
            periodRows
        } header: { Text("集計") } footer: {
            SectionNote(noAccounts ? "accountを使っていないスパコンなので、自分の分と、ほかの全利用者の分を集計します。"
                            : "自分の分と、accountのほかの人の分を分けて集計し、両方を表示します。")
        }
    }

    /// 一覧を取得できていればプルダウン、まだなら入力欄と取得ボタン。
    @ViewBuilder private func accountRow(_ label: LocalizedStringKey, prompt: LocalizedStringKey) -> some View {
        if let names = accountCache[draft.connectionKey], !typesAccount {
            LabeledContent(label) {
                Menu(accountTitle) {
                    if draft.kind == .slurm {
                        Toggle("所属すべて", isOn: Binding(get: { draft.accounts.isEmpty }, set: { _ in setAccounts([]) }))
                        Divider()
                    }
                    // 一覧に無い名前が設定されていれば、それも外せるように出す。
                    ForEach(names + draft.accounts.filter { !names.contains($0) }, id: \.self) { name in
                        Toggle(name, isOn: Binding(get: { draft.accounts.contains(name) }, set: { _ in pick(name, from: names) }))
                    }
                    Divider()
                    Button("直接入力する") { typesAccount = true }
                    Button("一覧を取り直す") { Task { await loadAccounts(force: true) } }
                }
                .fixedSize()
            }
        } else {
            HStack {
                TextField(label, text: $accountsText, prompt: Text(prompt))
                if loadingAccounts {
                    ProgressView().controlSize(.small)
                } else if accountCache[draft.connectionKey] != nil {
                    Button("一覧から選ぶ") { typesAccount = false }
                } else {
                    Button("一覧を取得") { Task { await loadAccounts() } }.disabled(draft.hostError() != nil)
                }
            }
            if let accountsError {
                Text(accountsError).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private var accountTitle: String {
        if !draft.accounts.isEmpty { return draft.accounts.joined(separator: ", ") }
        return draft.kind == .slurm ? String(localized: "所属すべて") : String(localized: "選択してください")
    }

    /// Slurm は複数選べる。それ以外は {group} に入る1つだけ。
    private func pick(_ name: String, from names: [String]) {
        setAccounts(draft.kind == .slurm ? ClusterConfig.toggle(name, in: draft.accounts, choices: names) : [name])
    }

    private func setAccounts(_ names: [String]) { accountsText = names.joined(separator: ", ") }

    private var canAutoLoad: Bool { isLive && !noAccounts && saved?.connectionKey == draft.connectionKey }

    /// account を使っていないスパコンだと、前回の取得でわかっている。
    private var noAccounts: Bool {
        whole == .cluster && draft.accounts.isEmpty && accountsText.isEmpty && saved?.connectionKey == draft.connectionKey
    }

    private func loadAccounts(force: Bool = false) async {
        let target = draft, key = target.connectionKey
        guard !loadingAccounts, force || accountCache[key] == nil else { return }
        loadingAccounts = true
        defer { loadingAccounts = false }
        do {
            accountCache[key] = try await Fetcher(ssh: store.ssh).accounts(target)
            if draft.connectionKey == key { accountsError = nil }
        } catch {
            if draft.connectionKey == key, !(error is CancellationError) { accountsError = error.localizedDescription }
        }
    }

    private var limit: some View {
        Section {
            Picker(selection: $draft.scope) {
                Text("自分").tag(UsageScope.me)
                Text((noAccounts ? .cluster : SlurmReport.Whole.account).label).tag(UsageScope.account)
            } label: { RowLabel("使う数字", "メニューバーに出し、上限と比べるほうを選びます。") }
            TextField(text: $limitText, prompt: Text("なし")) {
                RowLabel("上限（GPU時間）", "入力すると、使用率と期間の経過を比べます。")
            }
        } header: { Text("メニューバーと上限") }
    }

    private var command: some View {
        Section {
            Menu("プリセットを使う") {
                ForEach(CustomPreset.all) { p in
                    Button(p.name) {
                        draft.customCommand = p.command; draft.customPattern = p.pattern; draft.customUnit = p.unit
                    }
                }
            }
            accountRow("グループ名", prompt: "{group} に入る名前")
            TextField("コマンド", text: $draft.customCommand, axis: .vertical).font(.body.monospaced())
            TextField("正規表現", text: $draft.customPattern, axis: .vertical).font(.body.monospaced())
            TextField("単位", text: $draft.customUnit)
        } header: { Text("取得コマンド") } footer: {
            SectionNote("出力から (?<used>…) 使用済み、(?<limit>…) 上限、(?<remaining>…) 残り の数値を読み取ります。")
        }
    }

    private var period: some View {
        Section { periodRows } header: { Text("予算の期間") } footer: { SectionNote("期間の経過と、使った割合を比べます。") }
    }

    @ViewBuilder private var periodRows: some View {
        Picker("期間", selection: $draft.periodKind) {
            Text("年度").tag(PeriodKind.fiscalYear)
            Text("月ごと").tag(PeriodKind.month)
            Text("日付を指定").tag(PeriodKind.since)
        }
        switch draft.periodKind {
        case .month: EmptyView()
        case .fiscalYear:
            Picker("開始月", selection: $draft.fiscalStartMonth) {
                ForEach(1...12, id: \.self) { Text(Calendar.current.monthSymbols[$0 - 1]).tag($0) }
            }
        case .since:
            DatePicker("開始日", selection: $draft.sinceDate, displayedComponents: .date)
            Toggle("終了日を決める", isOn: Binding(
                get: { draft.untilDate != nil },
                set: { draft.untilDate = $0 ? Calendar.current.date(byAdding: .year, value: 1, to: draft.sinceDate) : nil }))
            if let until = draft.untilDate {
                DatePicker("終了日", selection: Binding(get: { until }, set: { draft.untilDate = $0 }), displayedComponents: .date)
            }
        }
    }

    private var interval: some View {
        Section {
            Picker("自動更新の間隔", selection: $draft.refreshMinutes) {
                Text("全体の設定に合わせる（\(Format.interval(store.config.defaultInterval))）").tag(nil as Int?)
                ForEach(Format.intervalChoices(including: draft.refreshMinutes.map { _ in store.config.interval(for: draft) }), id: \.self) {
                    Text(Format.interval($0)).tag($0 as Int?)
                }
            }
        } header: { Text("更新") } footer: {
            SectionNote("ジョブの多いスパコンでは長めにしてください。最短は1時間です。「更新」ボタンを押すと、間隔を待たずに取得します。")
        }
    }

    private var removal: some View {
        Section {
            Button("このスパコンを削除…", role: .destructive) { confirmRemove = true }
                .buttonStyle(.borderless).foregroundStyle(.red)
                .confirmationDialog("\(draft.displayName)を削除しますか？", isPresented: $confirmRemove) {
                    Button("削除", role: .destructive, action: remove)
                } message: { Text("このアプリの登録だけを消します。スパコン側には影響しません。") }
        }
    }

    /// 変更があるときだけ下に出す。
    private var saveBar: some View {
        HStack(spacing: 10) {
            // 追加を始めたばかりで何も入力していないうちは、不備を指摘しない。
            let untouched = draft == ClusterConfig(id: draft.id, sinceDate: draft.sinceDate) && limitError == nil
            if let problem, !untouched {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else if saved != nil {
                Text("保存していない変更があります").foregroundStyle(.secondary)
            }
            Spacer()
            Button(saved == nil ? "キャンセル" : "元に戻す", action: discard)
            Button(saved == nil ? "追加" : "保存", action: save)
                .buttonStyle(.borderedProminent).keyboardShortcut("s").disabled(problem != nil || draft == saved)
        }
        .font(.callout)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func runTest() {
        let target = draft
        test = Task {
            for await s in Diagnoser(ssh: store.ssh).run(target) where !Task.isCancelled { steps = s }
            guard !Task.isCancelled else { return }
            test = nil
            // ログインまで通っていれば、使用量の取得に失敗していても一覧は出せる。
            if !noAccounts, steps.contains(where: { $0.kind == .login && $0.status == .ok }) { await loadAccounts() }
        }
    }

    /// 設定を変えたら、その変更で当てにならなくなったテスト結果だけを消す。
    private func invalidateTest(_ old: ClusterConfig, _ new: ClusterConfig) {
        if test != nil || old.connectionKey != new.connectionKey {
            stopTest()
            steps = []
            return
        }
        guard !old.fetchesSame(as: new), let i = steps.firstIndex(where: { $0.kind == .usage }),
              [.ok, .warning, .failed].contains(steps[i].status) else { return }
        steps[i].status = .pending
        steps[i].detail = String(localized: "設定を変えたので、まだ確認していません")
        steps[i].hint = ""
    }

    private func stopTest() {
        test?.cancel()
        test = nil
    }

    private func findKeyFile() async {
        try? await Task.sleep(for: .milliseconds(400))  // 入力が落ち着くまで待つ
        guard !Task.isCancelled, draft.validationError() == nil, let r = await store.ssh.resolve(host: draft.sshHost) else { return }
        if let f = r.identityFiles.first(where: { FileManager.default.fileExists(atPath: NSString(string: $0).expandingTildeInPath) }) {
            keyFile = f
        }
    }
}

private struct GuideStep: View {
    let number: Int
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var command: String?

    init(_ number: Int, _ title: LocalizedStringKey, _ detail: LocalizedStringKey, command: String? = nil) {
        self.number = number; self.title = title; self.detail = detail; self.command = command
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).").monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                if let command {
                    HStack {
                        Text(command).font(.callout.monospaced()).textSelection(.enabled)
                        Button("コピー", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("コピー")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct StepRow: View {
    let step: DiagnosisStep
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon.frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                if !step.detail.isEmpty {
                    Text(step.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !step.hint.isEmpty { Text(step.hint).font(.callout) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        switch step.status {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary).accessibilityLabel("未確認")
        case .running: ProgressView().controlSize(.small)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("正常")
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("注意")
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityLabel("失敗")
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.tertiary).accessibilityLabel("省略")
        }
    }
}

enum SSHConfigHosts {
    /// ~/.ssh/config の Host 名（ワイルドカードを除く）。入力候補に出すだけ。
    static func load() -> [String] {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").flatMap { line -> [String] in
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard words.first?.lowercased() == "host" else { return [] }
            return words.dropFirst().map(String.init).filter { !$0.contains { "*?!".contains($0) } }
        }
    }
}
