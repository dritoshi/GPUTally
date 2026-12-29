import Foundation
import GPUTallyCore

enum Format {
    static func hours(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(v < 1000 ? 1 : 0)))
    }

    /// 上限が極端に小さいと何百桁にもなるので、画面に収まるところで止める。
    static func percent(_ f: Double) -> String {
        f < 100 ? rounded(f * 100, .down) + "%" : String(localized: "9,999%超")
    }

    /// 小数点以下を丸める。Int に変換すると、桁の大きすぎる値で落ちる。
    private static func rounded(_ v: Double, _ rule: FloatingPointRoundingRule) -> String {
        v.formatted(.number.precision(.fractionLength(0)).rounded(rule: rule))
    }

    /// 全体に占める割合。わずかでも使っていれば0%にせず、他にも使った人がいれば100%にしない。
    static func share(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "0%" }
        let p = part / whole * 100
        if part > 0, p < 1 { return String(localized: "1%未満") }
        if part < whole, p > 99 { return String(localized: "99%超") }
        return rounded(p, .toNearestOrAwayFromZero) + "%"
    }

    /// 更新の間隔（分）。
    static func interval(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    /// 選べる間隔。設定ファイルに書かれた、一覧に無い値も選ばれた状態で見せる。
    static func intervalChoices(including current: Int?) -> [Int] {
        Set(AppConfig.intervals + (current.map { [$0] } ?? [])).sorted()
    }

    static func day(_ d: Date) -> String { d.formatted(.dateTime.year().month().day()) }

    /// 今日なら時刻だけ、それより前なら日付も付ける。
    static func time(_ d: Date) -> String {
        d.formatted(Calendar.current.isDateInToday(d) ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute())
    }

    static func ago(_ d: Date) -> String {
        if Date().timeIntervalSince(d) < 60 { return String(localized: "たった今") }
        return d.formatted(.relative(presentation: .numeric))
    }

    static func elapsed(since d: Date) -> String {
        let s = max(Date().timeIntervalSince(d), 0)
        let units: Set<Duration.UnitsFormatStyle.Unit> = s >= 86400 ? [.days, .hours] : s >= 3600 ? [.hours, .minutes] : [.minutes]
        return Duration.seconds(min(s, 1e15)).formatted(
            .units(allowed: units, width: .narrow, zeroValueUnits: .show(length: 1), fractionalPart: .hide(rounded: .down)))
    }

    /// 「今日」の列の見出し。日付が変わった後は、値が何日のものかを出す。
    static func dayHeading(_ day: Date?, now: Date) -> String {
        guard let day, !Calendar.current.isDate(day, inSameDayAs: now) else { return String(localized: "今日") }
        return day.formatted(.dateTime.month(.defaultDigits).day())
    }

    static func monthHeading(_ day: Date?, now: Date) -> String {
        guard let day, !Calendar.current.isDate(day, equalTo: now, toGranularity: .month) else { return String(localized: "今月") }
        return day.formatted(.dateTime.month(.abbreviated))
    }

    /// 期間の累積の見出し。取得した後に月や年度が替わっていれば、「今月」「今年度」とは呼ばない。
    static func periodTitle(_ c: ClusterConfig, isOver: Bool) -> String {
        if isOver { return String(localized: "累積GPU時間") }
        switch c.periodKind {
        case .month: return String(localized: "今月の累積GPU時間")
        case .fiscalYear: return c.fiscalStartMonth == 1 ? String(localized: "今年の累積GPU時間") : String(localized: "今年度の累積GPU時間")
        case .since: return String(localized: "累積GPU時間")
        }
    }
}
