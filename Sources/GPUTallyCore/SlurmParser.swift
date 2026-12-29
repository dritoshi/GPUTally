import Foundation

/// AllocTRES から読み取った GPU 数。
public struct GPUCount: Equatable, Sendable {
    public var total: Int
    /// 型番 → 枚数。型番が記録されていない分は `untyped`。
    public var byType: [String: Int]
    public static let untyped = "型番の記録なし"  // 訳さない。保存したデータにも入るので、画面に出すときに訳す
}

public struct SacctJob: Equatable, Sendable {
    public let id: String
    public let user: String
    public let account: String
    public let partition: String
    public let state: String
    public let start: Date?
    /// 実行中なら nil。
    public let end: Date?
    public let elapsed: TimeInterval
    public let gpus: GPUCount
    public let name: String
}

public struct QueueEntry: Equatable, Sendable {
    public let id: String
    public let state: String
    public var user = ""
}

public enum SlurmParser {
    /// `billing=40,cpu=40,gres/gpu:a100=4,gres/gpu=4,mem=200G,node=1` から GPU 数を読む。
    /// `gres/gpumem` `gres/gpuutil` `gres/shard` は GPU の枚数ではないので数えない。
    /// 読めない値（数字でない、負、桁あふれ）があれば nil。
    public static func gpuCount(tres: String) -> GPUCount? {
        var total: Int?
        var types: [String: Int] = [:], typed = 0
        for item in tres.split(separator: ",") {
            guard let eq = item.lastIndex(of: "=") else { continue }
            let key = item[..<eq], value = item[item.index(after: eq)...]
            if key == "gres/gpu" {
                guard let n = count(value) else { return nil }
                total = n
            } else if key.hasPrefix("gres/gpu:") {
                let type = String(key.dropFirst("gres/gpu:".count))
                guard let n = count(value), let all = sum([typed, n]) else { return nil }
                types[type, default: 0] += n
                typed = all
            }
        }
        let all = total ?? typed
        if all > typed { types[GPUCount.untyped] = all - typed }
        return GPUCount(total: all, byType: types)
    }

    private static func count(_ s: some StringProtocol) -> Int? { Int(s).flatMap { $0 >= 0 ? $0 : nil } }

    /// 桁があふれたら nil。
    static func sum(_ values: [Int]) -> Int? {
        values.reduce(0 as Int?) { a, b in
            a.flatMap { let r = $0.addingReportingOverflow(b); return r.overflow ? nil : r.partialValue }
        }
    }

    /// JobName は利用者が自由に決められ、改行も入る。
    public static let sacctFields = "JobIDRaw,User,Account,Partition,State,Start,End,ElapsedRaw,AllocTRES,JobName"

    /// delimiter は、ジョブ名に入れようのない文字列。区切りが1つも無い行は、改行を含むジョブ名の続きなので読み飛ばす。
    public static func sacct(_ text: String, delimiter: String) -> (jobs: [SacctJob], unreadable: Int) {
        var jobs: [SacctJob] = []
        var unreadable = 0, seenRow = false
        let separator = Array(delimiter.utf8)
        for line in Array(text.utf8).split(separator: UInt8(ascii: "\n")) {
            let f = fields(line, separator)
            if f.count == 1, seenRow || f[0].allSatisfy(\.isWhitespace) { continue }
            if f.count > 1 { seenRow = true }
            guard f.count == 10, let elapsed = count(f[7]), let gpus = gpuCount(tres: f[8]),
                  let start = time(f[5]), let end = time(f[6]) else {
                unreadable += 1
                continue
            }
            jobs.append(SacctJob(id: f[0], user: f[1], account: f[2], partition: f[3], state: f[4],
                                 start: start.date, end: end.date, elapsed: TimeInterval(elapsed), gpus: gpus, name: f[9]))
        }
        return (jobs, unreadable)
    }

    /// 文字単位で分けると、結合文字で始まるジョブ名が区切りとくっつくので、バイト単位で分ける。
    private static func fields(_ line: ArraySlice<UInt8>, _ separator: [UInt8]) -> [String] {
        var result: [String] = [], start = line.startIndex, i = start
        while let hit = line[i...].firstIndex(of: separator[0]) {
            guard line[hit...].starts(with: separator) else { i = hit + 1; continue }
            result.append(String(decoding: line[start..<hit], as: UTF8.self))
            start = hit + separator.count
            i = start
        }
        return result + [String(decoding: line[start...], as: UTF8.self)]
    }

    private struct ParsedTime { let date: Date? }

    /// SLURM_TIME_FORMAT=%s なのでエポック秒。未開始・未終了は "Unknown" / "None"。
    private static func time(_ s: String) -> ParsedTime? {
        if s == "Unknown" || s == "None" || s.isEmpty || s == "0" { return ParsedTime(date: nil) }
        return epoch(s).map { ParsedTime(date: $0) }
    }

    /// 暦の計算が終わらなくなるような、ありえない時刻は nil。
    static func epoch(_ s: String) -> Date? {
        Int(s).flatMap(date)
    }

    static func date(_ t: Int) -> Date? {
        guard t > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(t))
        return date < .distantFuture ? date : nil
    }

    /// `squeue -o '%A|%T|%u'`
    public static func squeue(_ text: String) -> [QueueEntry] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|", omittingEmptySubsequences: false)
            guard f.count == 3 else { return nil }
            return QueueEntry(id: String(f[0]), state: String(f[1]), user: String(f[2]))
        }
    }

    /// PrivateData の設定。sacct には slurmdbd、squeue には slurmctld の値が効く。
    public enum Daemon: String { case dbd, ctld }

    /// ほかの人のジョブを隠す設定か。`dbd=accounts,jobs` の形の行を読み、行が無ければ nil。
    public static func hidesJobs(_ text: String, _ daemon: Daemon) -> Bool? {
        let prefix = daemon.rawValue + "="
        return text.split(separator: "\n").last { $0.hasPrefix(prefix) }.map {
            $0.dropFirst(prefix.count).split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "jobs" }
        }
    }

    /// `sshare -P -n -o Account,User,GrpTRESMins,GrpTRESRaw`（TRES は分単位）。読めない行があれば nil。
    public static func sshare(_ text: String) -> [SlurmLimit]? {
        var seen = Set<String>(), limits: [SlurmLimit] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, let limit = gpuCount(tres: f[2]) else { return nil }
            if limit.total == 0 { continue }
            guard let used = gpuCount(tres: f[3]) else { return nil }
            let item = SlurmLimit(
                account: f[0].trimmingCharacters(in: .whitespaces), user: f[1].trimmingCharacters(in: .whitespaces),
                usedGPUHours: Double(used.total) / 60, limitGPUHours: Double(limit.total) / 60)
            if seen.insert(item.id).inserted { limits.append(item) }
        }
        return limits
    }

    /// `sreport -n -P -t Seconds -T ALL cluster AccountUtilizationByUser Tree format=Accounts,Login,TresName,Used`
    /// Login が空の行が account の合計で、下位の account の分も含む。下位の行は字下げされるので、足さずに二重計上を防ぐ。
    /// 全体を見せてもらえないときは合計の行が返らない。その場合と、読めない値がある場合は nil。
    public static func sreport(_ text: String, me: Set<String>) -> HourlyTotal? {
        var all: [String: Double] = [:], mine: [String: Double] = [:]
        var totals = Set<String>(), joined = Set<String>()
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, f[2] == "gres/gpu" || f[2].hasPrefix("gres/gpu:") else { continue }
            guard let seconds = count(f[3]).map(Double.init) else { return nil }
            let account = f[0].trimmingCharacters(in: .whitespaces)
            if f[1].isEmpty {
                totals.insert(account)
                if !f[0].hasPrefix(" ") { all[f[2], default: 0] += seconds }
            } else if me.contains(f[1]) {
                joined.insert(account)
                mine[f[2], default: 0] += seconds
            }
        }
        // gres/gpu は型番ごとの値の合計。記録していないスパコンでは型番ごとの値を足す。
        func hours(_ d: [String: Double]) -> Double { (d["gres/gpu"] ?? d.values.reduce(0, +)) / 3600 }
        let result = HourlyTotal(all: hours(all), mine: hours(mine))
        return totals.isEmpty || !joined.isSubset(of: totals) || result.others < 0 ? nil : result
    }

    /// `sacctmgr show tres format=Type,Name` に gres|gpu があるか。一覧が空ならわからないので nil。
    public static func tracksGPU(_ text: String) -> Bool? {
        let lines = text.split(separator: "\n")
        return lines.isEmpty ? nil : lines.contains { $0 == "gres|gpu" || $0.hasPrefix("gres|gpu:") }
    }
}
