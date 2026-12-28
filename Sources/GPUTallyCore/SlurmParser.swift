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
    /// 読めない値があれば nil。
    public static func gpuCount(tres: String) -> GPUCount? {
        var total: Int?
        var types: [String: Int] = [:]
        for item in tres.split(separator: ",") {
            guard let eq = item.lastIndex(of: "=") else { continue }
            let key = item[..<eq], value = item[item.index(after: eq)...]
            if key == "gres/gpu" {
                guard let n = Int(value) else { return nil }
                total = n
            } else if key.hasPrefix("gres/gpu:") {
                guard let n = Int(value) else { return nil }
                types[String(key.dropFirst("gres/gpu:".count)), default: 0] += n
            }
        }
        let typed = types.values.reduce(0, +)
        let sum = total ?? typed
        if sum > typed { types[GPUCount.untyped] = sum - typed }
        return GPUCount(total: sum, byType: types)
    }

    /// 列: JobIDRaw|User|Account|Partition|State|Start|End|ElapsedRaw|AllocTRES|JobName
    /// JobName は `|` を含みうるので最後に置き、そこだけ分割しない。
    public static let sacctFields = "JobIDRaw,User,Account,Partition,State,Start,End,ElapsedRaw,AllocTRES,JobName"

    public static func sacct(_ text: String) -> (jobs: [SacctJob], unreadable: Int) {
        var jobs: [SacctJob] = []
        var unreadable = 0
        for line in text.split(separator: "\n") where !line.allSatisfy(\.isWhitespace) {
            let f = line.split(separator: "|", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 10, let elapsed = TimeInterval(f[7]), let gpus = gpuCount(tres: f[8]),
                  let start = time(f[5]), let end = time(f[6]) else {
                unreadable += 1
                continue
            }
            jobs.append(SacctJob(id: f[0], user: f[1], account: f[2], partition: f[3], state: f[4],
                                 start: start.date, end: end.date, elapsed: elapsed, gpus: gpus, name: f[9]))
        }
        return (jobs, unreadable)
    }

    private struct ParsedTime { let date: Date? }

    /// SLURM_TIME_FORMAT=%s なのでエポック秒。未開始・未終了は "Unknown" / "None"。
    private static func time(_ s: String) -> ParsedTime? {
        if s == "Unknown" || s == "None" || s.isEmpty { return ParsedTime(date: nil) }
        guard let t = TimeInterval(s) else { return nil }
        return ParsedTime(date: t > 0 ? Date(timeIntervalSince1970: t) : nil)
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

    /// `sshare -P -n -o Account,User,GrpTRESMins,GrpTRESRaw`（TRES は分単位）
    public static func sshare(_ text: String) -> [SlurmLimit] {
        var seen = Set<String>()
        return text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, let limit = gpuCount(tres: f[2]), limit.total > 0,
                  let used = gpuCount(tres: f[3]) else { return nil }
            let item = SlurmLimit(
                account: f[0].trimmingCharacters(in: .whitespaces), user: f[1].trimmingCharacters(in: .whitespaces),
                usedGPUHours: Double(used.total) / 60, limitGPUHours: Double(limit.total) / 60)
            return seen.insert(item.id).inserted ? item : nil
        }
    }

    /// `sreport -n -P -t Seconds -T ALL cluster AccountUtilizationByUser Tree format=Accounts,Login,TresName,Used`
    /// Login が空の行が account の合計で、下位の account の分も含む。下位の行は字下げされるので、足さずに二重計上を防ぐ。
    /// 全体を見せてもらえないときは合計の行が返らない。その場合は nil。
    public static func sreport(_ text: String, me: Set<String>) -> HourlyTotal? {
        var all: [String: Double] = [:], mine: [String: Double] = [:]
        var totals = Set<String>(), joined = Set<String>()
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, f[2] == "gres/gpu" || f[2].hasPrefix("gres/gpu:"), let seconds = Double(f[3]) else { continue }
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

    /// `sacctmgr show tres format=Type,Name` に gres|gpu があるか。
    public static func tracksGPU(_ text: String) -> Bool {
        text.split(separator: "\n").contains {
            $0 == "gres|gpu" || $0.hasPrefix("gres|gpu:")
        }
    }
}
