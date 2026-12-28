import Foundation
import GPUTallyCore

enum Format {
    static let locale = Locale(identifier: "ja_JP")

    static func hours(_ v: Double) -> String {
        v.formatted(.number.locale(locale).precision(.fractionLength(v < 1000 ? 1 : 0)))
    }

    static func percent(_ f: Double) -> String { "\(Int((f * 100).rounded(.down)))%" }

    /// 全体に占める割合。わずかでも使っていれば0%にせず、他にも使った人がいれば100%にしない。
    static func share(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "0%" }
        let p = part / whole * 100
        if part > 0, p < 1 { return "1%未満" }
        if part < whole, p > 99 { return "99%超" }
        return "\(Int(p.rounded()))%"
    }

    static func day(_ d: Date) -> String { d.formatted(.dateTime.locale(locale).year().month().day()) }

    /// 今日なら「13:05」、それより前なら「12月28日 18:02」。
    static func time(_ d: Date) -> String {
        let time = d.formatted(.dateTime.locale(locale).hour(.twoDigits(amPM: .omitted)).minute())
        return Calendar.current.isDateInToday(d) ? time : d.formatted(.dateTime.locale(locale).month().day()) + " " + time
    }

    static func ago(_ d: Date) -> String {
        if Date().timeIntervalSince(d) < 60 { return "たった今" }
        return d.formatted(.relative(presentation: .numeric).locale(locale))
    }

    static func elapsed(since d: Date) -> String {
        let m = max(Int(Date().timeIntervalSince(d) / 60), 0)
        if m >= 24 * 60 { return "\(m / 1440)日\(m % 1440 / 60)時間" }
        return m >= 60 ? "\(m / 60)時間\(m % 60)分" : "\(m)分"
    }

    static func period(_ c: ClusterConfig) -> String {
        switch c.periodKind {
        case .month: return "今月の累積"
        case .fiscalYear: return c.fiscalStartMonth == 1 ? "今年の累積" : "今年度の累積"
        case .since: return "累積"
        }
    }
}
