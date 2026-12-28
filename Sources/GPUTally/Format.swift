import Foundation
import GPUTallyCore

enum Format {
    static func hours(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(v < 1000 ? 1 : 0)))
    }

    static func percent(_ f: Double) -> String { "\(Int((f * 100).rounded(.down)))%" }

    /// 全体に占める割合。わずかでも使っていれば0%にせず、他にも使った人がいれば100%にしない。
    static func share(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "0%" }
        let p = part / whole * 100
        if part > 0, p < 1 { return String(localized: "1%未満") }
        if part < whole, p > 99 { return String(localized: "99%超") }
        return "\(Int(p.rounded()))%"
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
        let m = max(Int(Date().timeIntervalSince(d) / 60), 0)
        let units: Set<Duration.UnitsFormatStyle.Unit> = m >= 24 * 60 ? [.days, .hours] : m >= 60 ? [.hours, .minutes] : [.minutes]
        return Duration.seconds(m * 60).formatted(
            .units(allowed: units, width: .narrow, zeroValueUnits: .show(length: 1), fractionalPart: .hide(rounded: .down)))
    }

    /// 期間の累積の見出し。
    static func periodTitle(_ c: ClusterConfig) -> String {
        switch c.periodKind {
        case .month: return String(localized: "今月の累積GPU時間")
        case .fiscalYear: return c.fiscalStartMonth == 1 ? String(localized: "今年の累積GPU時間") : String(localized: "今年度の累積GPU時間")
        case .since: return String(localized: "累積GPU時間")
        }
    }
}
