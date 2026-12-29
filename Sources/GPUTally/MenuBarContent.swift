import AppKit
import GPUTallyCore

/// メニューバーに出すアイコンと文字、マウスを重ねたときの説明。
@MainActor
struct MenuBarContent {
    var image = MeterIcon.plain()
    var title = ""
    var toolTip = "GPUTally"

    init(_ store: Store) {
        guard let cluster = store.selected else { return }
        let state = store.state(cluster.id), display = store.config.menuBarDisplay
        let status = ConnectionStatus(state, isOffline: store.isOffline).title
        guard let snapshot = state.snapshot else {
            toolTip = [cluster.displayName, status, String(localized: "未取得")].joined(separator: "\n")
            return
        }
        let quota = cluster.quota(for: snapshot)
        if let quota {
            image = quota.level == .below ? MeterIcon.meter(used: quota.fraction, elapsed: snapshot.elapsedFraction) : MeterIcon.limitReached()
        }
        switch display {
        case .iconOnly: break
        case .used:
            if let s = snapshot.slurm { title = s.total(for: cluster.scope).map { Format.hours($0) + "h" } ?? "—" }
            else if let v = snapshot.custom.flatMap({ $0.used ?? $0.remaining }) { title = Format.hours(v) }
        case .percent: title = quota.map { Format.percent($0.fraction) } ?? "—"
        case .runningGPUs: if let s = snapshot.slurm { title = "\(s.runningGPUs(for: cluster.scope).map(String.init) ?? "—") GPU" }
        }
        let usage = snapshot.slurm.map { r in
            String(localized: "自分 \(Format.hours(r.mine.totalGPUHours)) / 全体 \(r.wholeTotal.map(Format.hours) ?? String(localized: "不明")) GPU時間")
        }
        let limit = quota.map { String(localized: "上限 \(Format.hours($0.limit)) の \(Format.percent($0.fraction))") }
        let warning: String?
        switch quota?.level {
        case .over?: warning = String(localized: "上限を超えています")
        case .reached?: warning = String(localized: "上限に達しています")
        default: warning = quota == nil && display == .percent ? Self.noPercentReason(cluster) : nil
        }
        toolTip = [cluster.displayName, usage, limit, warning, status, String(localized: "最終更新 \(Format.time(snapshot.fetchedAt))")]
            .compactMap { $0 }.joined(separator: "\n")
    }

    /// 上限に対する割合を出せない理由。
    static func noPercentReason(_ c: ClusterConfig) -> String {
        if c.kind == .custom { return String(localized: "コマンドの出力から使用済みと上限の両方を読み取れないため、メニューバーに割合を表示できません。") }
        if c.limitGPUHours == nil { return String(localized: "上限が未設定のため、メニューバーに割合を表示できません。スパコンの設定で入力してください。") }
        return String(localized: "全体の使用量がわからないため、メニューバーに割合を表示できません。")
    }
}
