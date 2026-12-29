import Foundation

public enum CustomParser {
    static let groups = ["used", "limit", "remaining"]

    public static func patternError(_ pattern: String) -> String? {
        guard groups.contains(where: { pattern.contains("(?<\($0)>") }) else {
            return String(localized: "正規表現に (?<used>…) (?<limit>…) (?<remaining>…) のどれかが必要です")
        }
        do {
            _ = try regex(pattern, group: "x")
            return nil
        } catch {
            return String(localized: "正規表現の書式が正しくありません")
        }
    }

    private static func regex(_ pattern: String, group: String) throws -> NSRegularExpression {
        let p = pattern.replacingOccurrences(of: "{group}", with: NSRegularExpression.escapedPattern(for: group))
        return try NSRegularExpression(pattern: p, options: [.anchorsMatchLines])
    }

    /// 最初に一致した行から数値を取り出す。一致しないか、timeout 秒かけても終わらなければ nil。
    public static func parse(_ text: String, pattern: String, group: String, unit: String, timeout: TimeInterval = 10) -> CustomUsage? {
        guard let re = try? regex(pattern, group: group) else { return nil }
        // 書き方と出力の組み合わせによっては照合が終わらないので、途中経過の知らせを受けて打ち切る。
        let deadline = Date().addingTimeInterval(timeout)
        var match: NSTextCheckingResult?
        re.enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) { m, _, stop in
            match = m
            if m != nil || Date() > deadline { stop.pointee = true }
        }
        guard let m = match else { return nil }
        func value(_ name: String) -> Double? {
            guard pattern.contains("(?<\(name)>"), let r = Range(m.range(withName: name), in: text) else { return nil }
            return Double(text[r].replacingOccurrences(of: ",", with: ""))
        }
        let used = value("used"), limit = value("limit"), remaining = value("remaining")
        let result = CustomUsage(
            used: used ?? zip2(limit, remaining).map { $0 - $1 },
            limit: limit ?? zip2(used, remaining).map { $0 + $1 },
            remaining: remaining ?? zip2(limit, used).map { $0 - $1 },
            unit: unit)
        // nan や、桁があふれて無限大になった値は使わない。
        let values = [result.used, result.limit, result.remaining].compactMap { $0 }
        return values.isEmpty || !values.allSatisfy(\.isFinite) ? nil : result
    }

    private static func zip2(_ a: Double?, _ b: Double?) -> (Double, Double)? {
        guard let a, let b else { return nil }
        return (a, b)
    }
}
