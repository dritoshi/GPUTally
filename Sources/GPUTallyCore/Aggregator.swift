import Foundation

/// ジョブの一覧を GPU時間（割り当てGPU数 × 実行時間）に集計する。
/// 重み付けや換算係数は一切かけない。
public struct Aggregator {
    public let calendar: Calendar
    public let now: Date
    public let periodStart: Date
    /// 累積をどこまで数えるか。期間が終わっていれば終了日、途中なら現在時刻。
    public let periodCutoff: Date
    public let dailyDays: Int

    public init(calendar: Calendar, now: Date, periodStart: Date, periodCutoff: Date? = nil, dailyDays: Int) {
        self.calendar = calendar; self.now = now; self.periodStart = periodStart
        self.periodCutoff = periodCutoff ?? now; self.dailyDays = dailyDays
    }

    public var todayStart: Date { calendar.startOfDay(for: now) }
    public var monthStart: Date { calendar.dateInterval(of: .month, for: now)!.start }
    public var dailyStart: Date { calendar.date(byAdding: .day, value: -(dailyDays - 1), to: todayStart)! }
    /// sacct に渡す開始時刻。画面に出すすべての集計を覆う。
    public var queryStart: Date { min(periodStart, monthStart, dailyStart) }

    private struct Run {
        let start: Date, end: Date
        let gpus: GPUCount
        /// 一時停止の時間を除くための係数（ElapsedRaw / 開始から終了まで）。通常は 1。
        let active: Double

        func hours(from a: Date, to b: Date) -> Double {
            let seconds = min(end, b).timeIntervalSince(max(start, a))
            return seconds > 0 ? seconds * active / 3600 : 0
        }
    }

    /// queue が nil なら、終了の記録漏れを照合しない。stale は、記録漏れとみなして除いた件数。
    public func aggregate(jobs: [SacctJob], queue: [QueueEntry]?) -> (usage: SlurmUsage, stale: Int) {
        let queuedIDs = queue.map { Set($0.map(\.id)) }

        var usage = SlurmUsage()
        var byType: [String: Double] = [:], byAccount: [String: Double] = [:], byUser: [String: Double] = [:]
        var daily = buckets(from: dailyStart, to: now, unit: .day)
        var monthly = buckets(from: periodStart, to: periodCutoff, unit: .month)
        var stale = 0

        for job in jobs {
            guard job.gpus.total > 0, let start = job.start else { continue }
            if job.end == nil {
                // 終了が記録されないまま残ったジョブ（runaway）を数えると、使用量が際限なく増える。
                if let ids = queuedIDs, !ids.contains(job.id) { stale += 1; continue }
                usage.running.append(RunningJob(id: job.id, name: job.name, user: job.user,
                                                partition: job.partition, gpus: job.gpus.total, start: start))
            }
            let end = job.end ?? now
            let span = end.timeIntervalSince(start)
            guard span > 0 else { continue }
            let run = Run(start: start, end: end, gpus: job.gpus, active: min(job.elapsed / span, 1))
            let gpus = Double(job.gpus.total)

            let inPeriod = run.hours(from: periodStart, to: periodCutoff)
            usage.totalGPUHours += inPeriod * gpus
            usage.todayGPUHours += run.hours(from: todayStart, to: now) * gpus
            usage.monthGPUHours += run.hours(from: monthStart, to: now) * gpus
            if inPeriod > 0 {
                for (type, n) in job.gpus.byType { byType[type, default: 0] += inPeriod * Double(n) }
                byAccount[job.account, default: 0] += inPeriod * gpus
                byUser[job.user, default: 0] += inPeriod * gpus
            }
            add(run, to: &daily)
            add(run, to: &monthly)
        }

        usage.running.sort { $0.start < $1.start }
        usage.pendingJobs = queue?.filter { $0.state == "PENDING" }.count
        usage.byGPUType = NamedHours.ranked(byType)
        usage.byAccount = NamedHours.ranked(byAccount)
        usage.byUser = NamedHours.ranked(byUser)
        usage.daily = daily.map { BucketHours(start: $0.start, gpuHours: $0.hours) }
        usage.monthly = monthly.map { BucketHours(start: $0.start, gpuHours: $0.hours) }
        return (usage, stale)
    }

    private typealias Bucket = (start: Date, end: Date, hours: Double)

    /// [from, to] を日または月で区切る。先頭が月の途中でも、その日から始める。
    private func buckets(from: Date, to: Date, unit: Calendar.Component) -> [Bucket] {
        var result: [Bucket] = []
        var start = from
        while start < to {
            let end = calendar.dateInterval(of: unit, for: start)!.end
            result.append((start, min(end, to), 0))
            start = end
        }
        return result
    }

    private func add(_ run: Run, to buckets: inout [Bucket]) {
        // 区間は古い順なので、実行の始まりを含む最初の区間を二分探索で見つける。
        var i = 0, high = buckets.count
        while i < high {
            let mid = (i + high) / 2
            if buckets[mid].end > run.start { high = mid } else { i = mid + 1 }
        }
        for i in i..<buckets.count {
            guard buckets[i].start < run.end else { break }
            buckets[i].hours += run.hours(from: buckets[i].start, to: buckets[i].end) * Double(run.gpus.total)
        }
    }
}
