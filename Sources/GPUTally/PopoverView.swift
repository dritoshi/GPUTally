import Charts
import GPUTallyCore
import SwiftUI

extension Color {
    /// 自分の分。明暗それぞれの背景に合わせた値。
    static let mine = adaptive(light: 0x257de0, dark: 0x338ced)
    /// ほかの人の分。
    static let others = adaptive(light: 0xeb6834, dark: 0xe76624)

    private static func adaptive(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let v = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
        })
    }
}

struct PopoverView: View {
    @ObservedObject var store: Store
    @ObservedObject var updater: Updater
    var openAbout: () -> Void
    var openSettings: () -> Void
    @State private var contentHeight: CGFloat = 200

    /// 画面の高さに収まらないときだけスクロールさせる。
    private var maxHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 800) - 120 }

    var body: some View {
        VStack(spacing: 0) {
            if let cluster = store.selected {
                if store.config.clusters.count > 1 {
                    ClusterTabs(store: store, selected: cluster.id)
                    Divider()
                }
                ScrollView {
                    ClusterView(store: store, cluster: cluster, openSettings: openSettings)
                        .id(cluster.id)
                        .padding(16)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(contentHeight, maxHeight))
            } else {
                EmptyClusterView(openSettings: openSettings)
            }
            Divider()
            if let release = updater.release {
                Button(action: openAbout) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                        Text("新しい版 \(release.version) があります")
                        Spacer()
                        Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Divider()
            }
            footer
        }
        .frame(width: 360)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("更新", systemImage: "arrow.clockwise") { Task { await store.refreshAll() } }
                .keyboardShortcut("r")
                .disabled(store.config.clusters.isEmpty)
            Spacer()
            Button("設定", systemImage: "gearshape", action: openSettings).keyboardShortcut(",")
            Button("終了", systemImage: "power") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

private struct EmptyClusterView: View {
    var openSettings: () -> Void
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "memorychip").font(.largeTitle).foregroundStyle(.secondary)
            Text("スパコンが登録されていません").font(.headline)
            Text("SSHの接続先を登録すると、GPUの使用量をここに表示します。")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("スパコンを追加", action: openSettings).buttonStyle(.borderedProminent)
        }
        .padding(24)
    }
}

private struct ClusterTabs: View {
    @ObservedObject var store: Store
    let selected: UUID
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(store.config.clusters) { c in
                    Button { store.select(c.id) } label: {
                        HStack(spacing: 4) {
                            if store.state(c.id).error != nil {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .accessibilityLabel("エラーあり")
                            }
                            Text(c.displayName)
                        }
                        .font(.callout.weight(c.id == selected ? .semibold : .regular))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(c.id == selected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                                    in: .rect(cornerRadius: 6))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(c.id == selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}

private struct ClusterView: View {
    @ObservedObject var store: Store
    let cluster: ClusterConfig
    var openSettings: () -> Void

    var body: some View {
        let state = store.state(cluster.id)
        VStack(alignment: .leading, spacing: 16) {
            header
            StatusBox(store: store, cluster: cluster, openSettings: openSettings)
            if let snapshot = state.snapshot {
                if let report = snapshot.slurm {
                    SlurmHero(cluster: cluster, snapshot: snapshot, report: report)
                    SlurmDetail(report: report)
                } else if let custom = snapshot.custom {
                    CustomHero(cluster: cluster, snapshot: snapshot, usage: custom)
                }
                // 全体がわからない場合の理由は、上限の欄に出ている。
                if store.config.menuBarDisplay == .percent, cluster.quota(for: snapshot) == nil, cluster.limitGPUHours == nil {
                    Label(MenuBarContent.noPercentReason(cluster), systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(snapshot.warnings, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(cluster.displayName).font(.headline)
            Text(scope).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private var scope: String {
        let accounts = cluster.accounts.joined(separator: ", ")
        if cluster.kind == .custom { return accounts.isEmpty ? cluster.sshHost : accounts }
        if store.state(cluster.id).snapshot?.slurm?.whole == .cluster { return String(localized: "accountを使っていないスパコン") }
        return accounts.isEmpty ? String(localized: "所属するaccountすべて") : accounts
    }
}

/// 更新できる状態か、数字がいつのものか、次にいつ更新するかをまとめて示す。
private struct StatusBox: View {
    @ObservedObject var store: Store
    let cluster: ClusterConfig
    var openSettings: () -> Void

    var body: some View {
        let state = store.state(cluster.id)
        let status = ConnectionStatus(state, isOffline: store.isOffline)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if state.isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: status.symbol).foregroundStyle(status.color)
                }
                Text(state.isLoading ? String(localized: "更新しています…") : status.title).fontWeight(.medium)
            }
            // 「3分前」の表示を開いている間も進める。
            TimelineView(.everyMinute) { _ in
                Text(times(state, status)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = state.error, !state.isLoading {
                Text(status.advice).fixedSize(horizontal: false, vertical: true)
                Text(error.localizedDescription).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(6)
                HStack {
                    if status.offersLogin { Button("ターミナルでログイン") { store.login(cluster) } }
                    Button("再試行") { Task { await store.refresh(cluster.id) } }
                    Button("接続を確認", action: openSettings)
                }
                .controlSize(.small)
            }
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
    }

    private func times(_ state: ClusterState, _ status: ConnectionStatus) -> String {
        let last = state.snapshot.map { String(localized: "最終更新 \(Format.time($0.fetchedAt))（\(Format.ago($0.fetchedAt))）") } ?? String(localized: "まだ一度も取得できていません")
        let next: String
        switch status {
        case .offline, .unreachable: next = String(localized: "つながりしだい自動で更新")
        case .needsLogin, .hostKey, .config: next = String(localized: "自動更新は停止中")
        default: next = store.nextRefresh[cluster.id].map { String(localized: "次回 \(Format.time($0))") } ?? ""
        }
        return next.isEmpty ? last : String(localized: "\(last)・\(next)")
    }
}

/// 自分と全体の累積を並べ、全体に占める自分の割合を1本の棒で見せる。
private struct SlurmHero: View {
    let cluster: ClusterConfig
    let snapshot: UsageSnapshot
    let report: SlurmReport

    var body: some View {
        let mine = report.mine.totalGPUHours, others = report.othersTotal
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                figure(String(localized: "自分"), mine)
                figure(report.whole.label, report.wholeTotal)
            }
            if let q = cluster.quota(for: snapshot) {
                if cluster.scope == .account, let others {
                    QuotaMeter(quota: q, parts: [(mine, .mine), (others, .others)], elapsed: snapshot.elapsedFraction,
                               basis: report.whole.label, legend: hourlyLegend ?? (others > 0 ? Legend() : nil))
                } else {
                    share
                    QuotaMeter(quota: q, parts: [(q.used, .mine)], elapsed: snapshot.elapsedFraction, basis: String(localized: "自分"))
                }
            } else {
                share
            }
            if let note = report.note { caption(note) }
            if cluster.limitGPUHours != nil, cluster.scope == .account, others == nil {
                caption(String(localized: "\(report.whole.label)がわからないため、上限とは比べていません。"))
            }
        }
    }

    private var title: String {
        let end = snapshot.periodEnd.map { $0 <= snapshot.fetchedAt ? String(localized: "（終了）") : "" } ?? ""
        return String(localized: "\(Format.periodTitle(cluster, isOver: snapshot.isPeriodOver(now: Date())))・\(Format.day(snapshot.periodStart))から\(end)")
    }

    private func figure(_ label: String, _ value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.callout)
            Text(value.map(Format.hours) ?? "—").font(.system(size: 30, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// ほかの人の分は内訳や表に出ないので、割合ではなく時間を添える。使い始めたことに気づけるよう、0でも出す。
    private var hourlyLegend: Legend? {
        report.hourly.map { Legend(mine: Format.hours(report.mine.totalGPUHours), others: Format.hours($0.others)) }
    }

    /// 全体に占める自分の割合。
    @ViewBuilder private var share: some View {
        if let others = report.othersTotal, others > 0 || report.hourly != nil {
            let mine = report.mine.totalGPUHours, all = mine + others
            VStack(alignment: .leading, spacing: 5) {
                if all > 0 {
                    Meter(parts: [(mine / all, .mine), (others / all, .others)], label: "自分の割合", value: Format.share(mine, of: all))
                }
                hourlyLegend ?? Legend(mine: Format.share(mine, of: all), others: Format.share(others, of: all))
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Slurm 以外。残高だけを返すスパコンでは「残り」を主役にする。
private struct CustomHero: View {
    let cluster: ClusterConfig
    let snapshot: UsageSnapshot
    let usage: CustomUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(usage.used != nil ? "使用済み" : "残り").font(.subheadline).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text((usage.used ?? usage.remaining).map(Format.hours) ?? "—").font(.system(size: 34, weight: .semibold))
                Text(usage.unit).font(.callout).foregroundStyle(.secondary)
            }
            if let q = cluster.quota(for: snapshot) {
                QuotaMeter(quota: q, parts: [(q.used, .mine)], elapsed: snapshot.elapsedFraction)
            }
        }
    }
}

/// 上限に対してどこまで使ったかと、期間の経過との比較。
private struct QuotaMeter: View {
    let quota: Quota
    let parts: [(value: Double, color: Color)]
    var elapsed: Double?
    /// 誰の使用量を上限と比べているか。
    var basis: String?
    var legend: Legend?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Meter(parts: parts.map { ($0.value / quota.limit, $0.color) }, pace: elapsed, label: "使用率",
                  value: Format.percent(quota.fraction))
            legend
            HStack {
                Text("上限 \(Format.hours(quota.limit)) の \(Format.percent(quota.fraction))\(basis.map { String(localized: "（\($0)）") } ?? "")")
                Spacer()
                Text(quota.used > quota.limit ? "\(Format.hours(quota.used - quota.limit)) 超過" : "残り \(Format.hours(quota.limit - quota.used))")
            }
            .font(.callout)
            LimitWarning(level: quota.level)
            if let elapsed { pace(elapsed) }
        }
    }

    @ViewBuilder private func pace(_ elapsed: Double) -> some View {
        if quota.level != .below {
            EmptyView()
        } else if quota.fraction > elapsed {
            Label("期間は\(Format.percent(elapsed))経過。時間より速いペースで使っています", systemImage: "hare.fill")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("期間は\(Format.percent(elapsed))経過").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// 上限まで使ったことを知らせる。
private struct LimitWarning: View {
    let level: Quota.Level
    var body: some View {
        if level != .below {
            Label {
                Text(level == .over ? "上限を超えています" : "上限に達しています")
            } icon: {
                Image(systemName: MeterIcon.limitSymbol).foregroundStyle(.red)
            }
            .font(.caption)
        }
    }
}

/// 横長の棒。parts は全幅を 1 とする割合で、左から順に塗る。合計が 1 を超えたら全体を縮めて収める。
private struct Meter: View {
    let parts: [(fraction: Double, color: Color)]
    var pace: Double?
    var height: CGFloat = 8
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        GeometryReader { g in
            let shown = parts.filter { $0.fraction > 0 }
            // 上限が極端に小さいと割合が無限大になり、幅を計算できない。
            let gap: CGFloat = 2, scale = min(max(shown.reduce(0) { $0 + $1.fraction }, 1), .greatestFiniteMagnitude)
            let width = g.size.width - gap * CGFloat(max(shown.count - 1, 0))
            ZStack(alignment: .leading) {
                Rectangle().fill(.quaternary)
                HStack(spacing: gap) {
                    ForEach(shown.indices, id: \.self) { i in
                        Rectangle().fill(shown[i].color).frame(width: max(width * min(shown[i].fraction / scale, 1), 2))
                    }
                }
            }
            .frame(height: height).clipShape(.capsule)
            .overlay(alignment: .leading) {
                if let pace {
                    // 期間の経過位置。ここより右まで塗られていれば使いすぎのペース。
                    Rectangle().fill(.primary).frame(width: 2, height: height + 6).offset(x: (g.size.width - 2) * pace / scale)
                }
            }
            .frame(height: g.size.height)
        }
        .frame(height: height)
        .padding(.vertical, pace == nil ? 0 : 3)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

/// 自分とほかの人の色分け。割合を渡せば一緒に出す。
private struct Legend: View {
    var mine: String?
    var others: String?

    var body: some View {
        HStack(spacing: 12) {
            item(.mine, "自分", mine)
            item(.others, "ほかの人", others)
        }
        .font(.caption)
    }

    private func item(_ color: Color, _ name: LocalizedStringKey, _ share: String?) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).foregroundStyle(.secondary)
            if let share { Text(share).monospacedDigit() }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SlurmDetail: View {
    let report: SlurmReport

    var body: some View {
        let all = report.all
        // 開いたまま日付が変わっても、見出しを直す。
        TimelineView(.everyMinute) { _ in table(all, now: Date()) }
        UsageChart(mine: report.mine, others: report.others)
        if all.byGPUType.contains(where: { $0.name != GPUCount.untyped }) { Breakdown("GPUの種類", report, \.byGPUType) }
        if all.byAccount.count > 1 { Breakdown("account", report, \.byAccount) }
        if all.byUser.count > 1 { Breakdown("ユーザー", report, \.byUser, pinned: report.user) }
        if !report.limits.isEmpty { limits }
        if !all.running.isEmpty { running(all.running) }
    }

    private func table(_ all: SlurmUsage, now: Date) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 4) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                heading(Format.dayHeading(report.mine.day, now: now), "GPU時間"); heading(Format.monthHeading(report.mine.day, now: now), "GPU時間")
                heading(String(localized: "実行中"), "GPU（件数）"); heading(String(localized: "待機中"), "件")
            }
            row("自分", report.mine)
            if report.showsAll { row("全体", all) }
        }
        .frame(maxWidth: .infinity)
    }

    private func heading(_ name: String, _ unit: LocalizedStringKey) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(name).font(.caption)
            Text(unit).font(.caption2)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func row(_ name: LocalizedStringKey, _ u: SlurmUsage) -> some View {
        GridRow {
            Text(name).font(.callout)
            Group {
                Text(Format.hours(u.todayGPUHours))
                Text(Format.hours(u.monthGPUHours))
                Text("\(u.runningGPUs)（\(u.running.count)）")
                Text(u.pendingJobs.map { "\($0)" } ?? "—")
            }
            .font(.body.weight(.semibold)).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var limits: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Slurmに設定された上限")
            ForEach(report.limits) { l in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(l.user.isEmpty ? l.account : "\(l.account) / \(l.user)").lineLimit(1)
                        Spacer()
                        Text("\(Format.hours(l.usedGPUHours)) / \(Format.hours(l.limitGPUHours))").monospacedDigit()
                    }
                    .font(.callout)
                    // 自分とほかの人の内訳がない数字なので、どちらの色も使わない。
                    Meter(parts: [(l.quota.fraction, .secondary)], height: 5, label: "使用率", value: Format.percent(l.quota.fraction))
                    LimitWarning(level: l.quota.level)
                }
            }
        }
    }

    private func running(_ jobs: [RunningJob]) -> some View {
        let shown = 5
        return VStack(alignment: .leading, spacing: 6) {
            SectionTitle("実行中のジョブ")
            ForEach(jobs.prefix(shown)) { j in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(j.name).lineLimit(1).truncationMode(.middle)
                        Text("\(j.user == report.user ? String(localized: "自分") : j.user)・\(j.partition)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text("\(j.gpus) GPU").monospacedDigit()
                    Text(Format.elapsed(since: j.start)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 84, alignment: .trailing)
                }
                .font(.callout)
                .help("ジョブID \(j.id)")
            }
            if jobs.count > shown {
                Text("ほか\(jobs.count - shown)件").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct SectionTitle: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View { Text(text).font(.subheadline).foregroundStyle(.secondary) }
}

/// 項目ごとの内訳。棒は自分とほかの人の分を色で分ける。
private struct Breakdown: View {
    private struct Row: Identifiable {
        let id: String
        let name: String
        var mine: Double
        var others: Double
        var total: Double { mine + others }
    }
    private let title: LocalizedStringKey
    private let rows: [Row]

    init(_ title: LocalizedStringKey, _ report: SlurmReport, _ items: KeyPath<SlurmUsage, [NamedHours]>, pinned: String? = nil) {
        self.title = title
        let mine = Dictionary(uniqueKeysWithValues: report.mine[keyPath: items].map { ($0.name, $0.gpuHours) })
        let others = Dictionary(uniqueKeysWithValues: report.others[keyPath: items].map { ($0.name, $0.gpuHours) })
        func label(_ name: String) -> String {
            if name == pinned { return String(localized: "自分") }
            if name == GPUCount.untyped { return String(localized: "型番の記録なし") }
            return name.isEmpty ? String(localized: "（空欄）") : name
        }
        let all = report.all[keyPath: items].map {
            Row(id: $0.name, name: label($0.name), mine: mine[$0.name] ?? 0, others: others[$0.name] ?? 0)
        }
        // 上位5件と、残りの合計。自分の行（pinned）は、順位が低くてもまとめずに出す。
        guard all.count > 6 else { rows = all; return }
        let rest = all.dropFirst(5).filter { $0.id != pinned }
        rows = all.prefix(5) + all.dropFirst(5).filter { $0.id == pinned } + [Row(id: "|rest", name: String(localized: "ほか\(rest.count)件"), mine: rest.reduce(0) { $0 + $1.mine },
                                    others: rest.reduce(0) { $0 + $1.others })]
    }

    var body: some View {
        let top = rows.map(\.total).max() ?? 0
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(title)
            ForEach(rows) { r in
                HStack(spacing: 8) {
                    Text(r.name).lineLimit(1).truncationMode(.middle).frame(width: 110, alignment: .leading)
                    GeometryReader { g in
                        HStack(spacing: r.mine > 0 && r.others > 0 ? 2 : 0) {
                            Rectangle().fill(Color.mine).frame(width: width(r.mine, top, g.size.width))
                            Rectangle().fill(Color.others).frame(width: width(r.others, top, g.size.width))
                        }
                        .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3))
                    }
                    .frame(height: 8)
                    Text(Format.hours(r.total)).monospacedDigit().frame(width: 64, alignment: .trailing)
                }
                .font(.callout)
                .help(r.mine > 0 && r.others > 0 ? "自分 \(Format.hours(r.mine))・ほかの人 \(Format.hours(r.others))" : "")
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// すき間の 2 を除いた幅を、一番大きい項目に合わせて割り当てる。
    private func width(_ v: Double, _ top: Double, _ full: CGFloat) -> CGFloat { top > 0 ? max(full - 2, 0) * v / top : 0 }
}

private struct UsageChart: View {
    private struct Bar: Identifiable, Equatable {
        var id: Date { start }
        let start: Date
        let mine: Double
        let others: Double
    }
    /// 積み上げた上の段。下の段があれば間を少し空け、上の角を丸める。
    private struct UpperSegment: Shape {
        let gap: CGFloat
        func path(in r: CGRect) -> Path {
            UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3)
                .path(in: CGRect(x: r.minX, y: r.minY, width: r.width, height: max(r.height - gap, 0)))
        }
    }

    let mine: SlurmUsage
    let others: SlurmUsage
    @State private var monthly = false
    @State private var hovered: Date?

    private var unit: Calendar.Component { monthly ? .month : .day }
    private var data: [Bar] {
        zip(monthly ? mine.monthly : mine.daily, monthly ? others.monthly : others.daily)
            .map { Bar(start: $0.start, mine: $0.gpuHours, others: $1.gpuHours) }
    }

    var body: some View {
        let data = data
        let selection = hovered.flatMap { d in data.last { $0.start <= d } }
        let split = data.contains { $0.others > 0 }
        // 棒が少ないときに太くなりすぎず、多いときに重ならない幅にする。
        let width: MarkDimension = monthly && data.count <= 12 ? .fixed(16) : .ratio(0.75)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(monthly ? "月別のGPU時間" : "直近\(mine.daily.count)日のGPU時間")
                Spacer()
                Picker("集計の単位", selection: $monthly) {
                    Text("日別").tag(false)
                    Text("月別").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
            }
            HStack {
                if let s = selection {
                    Text(label(s.start)).font(.caption).foregroundStyle(.secondary)
                    if split { Legend(mine: Format.hours(s.mine), others: Format.hours(s.others)) }
                    else { Text(Format.hours(s.mine)).font(.caption) }
                } else if split {
                    Legend()
                }
            }
            .frame(height: 14)
            Chart(data) { b in
                BarMark(x: .value("日付", b.start, unit: unit), y: .value("GPU時間", b.mine), width: width)
                    .foregroundStyle(Color.mine.opacity(selection == nil || selection == b ? 1 : 0.4))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: b.others > 0 ? 0 : 3, topTrailingRadius: b.others > 0 ? 0 : 3))
                    .accessibilityLabel("\(label(b.start)) 自分")
                    .accessibilityValue("\(Format.hours(b.mine)) GPU時間")
                if b.others > 0 {
                    BarMark(x: .value("日付", b.start, unit: unit), y: .value("GPU時間", b.others), width: width)
                        .foregroundStyle(Color.others.opacity(selection == nil || selection == b ? 1 : 0.4))
                        .clipShape(UpperSegment(gap: b.mine > 0 ? 1.5 : 0))
                        .accessibilityLabel("\(label(b.start)) ほかの人")
                        .accessibilityValue("\(Format.hours(b.others)) GPU時間")
                }
            }
            .chartXAxis {
                AxisMarks(values: labeledDates(data)) { v in
                    AxisValueLabel(centered: monthly && data.count <= 12) {
                        // 右端に近い年が「20…」と省略されないようにする。
                        if let d = v.as(Date.self) { Text(d, format: dateFormat(d, data)).fixedSize() }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel()
                }
            }
            .chartOverlay { proxy in
                GeometryReader { g in
                    Rectangle().fill(.clear).contentShape(.rect).onContinuousHover { phase in
                        guard case .active(let p) = phase, let plot = proxy.plotFrame else { return hovered = nil }
                        hovered = proxy.value(atX: p.x - g[plot].minX, as: Date.self)
                    }
                }
            }
            .frame(height: 110)
        }
    }

    /// 目盛りを付ける日付。右端に近いものはラベルが切れるので付けない。
    private func labeledDates(_ data: [Bar]) -> [Date] {
        if monthly, data.count > 12 {
            // 1年を超えたら、1月の位置に年を出す。3年までは7月も出す。右端に近いものは切れるので出さない。
            let calendar = Calendar.current, years = data.count / 12 + 1, step = (years + 5) / 6
            return data.enumerated().filter { i, b in
                let c = calendar.dateComponents([.year, .month], from: b.start)
                return i + data.count / 9 < data.count && (c.month == 1 && c.year! % step == 0 || c.month == 7 && data.count <= 36)
            }.map(\.element.start)
        }
        let step = monthly ? max((data.count + 5) / 6, 1) : 7
        return data.indices.filter { $0 % step == 0 && (monthly || $0 + 3 < data.count) }.map { data[$0].start }
    }

    private func dateFormat(_ d: Date, _ data: [Bar]) -> Date.FormatStyle {
        guard monthly else { return .dateTime.month(.defaultDigits).day() }
        return data.count > 12 && Calendar.current.component(.month, from: d) == 1 ? .dateTime.year() : .dateTime.month(.abbreviated)
    }

    private func label(_ d: Date) -> String {
        d.formatted(monthly ? .dateTime.year().month() : .dateTime.month().day().weekday())
    }
}
