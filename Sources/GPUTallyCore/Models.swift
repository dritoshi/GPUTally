import Foundation

public struct NamedHours: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let gpuHours: Double
    public init(name: String, gpuHours: Double) { self.name = name; self.gpuHours = gpuHours }

    /// 多い順に並べる。
    static func ranked(_ d: [String: Double]) -> [NamedHours] {
        d.map { NamedHours(name: $0.key, gpuHours: $0.value) }
            .sorted { $0.gpuHours != $1.gpuHours ? $0.gpuHours > $1.gpuHours : $0.name < $1.name }
    }
}

public struct BucketHours: Codable, Equatable, Identifiable, Sendable {
    public var id: Date { start }
    public let start: Date
    public let gpuHours: Double
    public init(start: Date, gpuHours: Double) { self.start = start; self.gpuHours = gpuHours }
}

public struct RunningJob: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let user: String
    public let partition: String
    public let gpus: Int
    public let start: Date
    public init(id: String, name: String, user: String, partition: String, gpus: Int, start: Date) {
        self.id = id; self.name = name; self.user = user; self.partition = partition
        self.gpus = gpus; self.start = start
    }
}

/// sshare に設定されている GPU の GrpTRESMins 上限。
public struct SlurmLimit: Codable, Equatable, Identifiable, Sendable {
    public var id: String { account + "/" + user }
    public let account: String
    public let user: String
    public let usedGPUHours: Double
    public let limitGPUHours: Double
    public var quota: Quota { Quota(used: usedGPUHours, limit: limitGPUHours) }
    public init(account: String, user: String, usedGPUHours: Double, limitGPUHours: Double) {
        self.account = account; self.user = user
        self.usedGPUHours = usedGPUHours; self.limitGPUHours = limitGPUHours
    }
}

/// ひとまとまりのジョブ（自分の分、ほかの人の分など）の使用量。
public struct SlurmUsage: Codable, Equatable, Sendable {
    public var totalGPUHours: Double
    public var todayGPUHours: Double
    public var monthGPUHours: Double
    /// 直近の日別（古い順、使用ゼロの日も含む）。
    public var daily: [BucketHours]
    /// 累積期間の月別（古い順、使用ゼロの月も含む）。
    public var monthly: [BucketHours]
    public var byGPUType: [NamedHours]
    public var byAccount: [NamedHours]
    public var byUser: [NamedHours]
    public var running: [RunningJob]
    /// 待ち行列を取得できなければ nil。
    public var pendingJobs: Int?
    /// 「今日」の値が何日のものか。日付が変わると、次に取得するまでは前の日のまま。
    public var day: Date? { daily.last?.start }
    public var runningGPUs: Int { SlurmParser.sum(running.map(\.gpus)) ?? .max }

    public init(totalGPUHours: Double = 0, todayGPUHours: Double = 0, monthGPUHours: Double = 0,
                daily: [BucketHours] = [], monthly: [BucketHours] = [], byGPUType: [NamedHours] = [],
                byAccount: [NamedHours] = [], byUser: [NamedHours] = [], running: [RunningJob] = [],
                pendingJobs: Int? = 0) {
        self.totalGPUHours = totalGPUHours; self.todayGPUHours = todayGPUHours; self.monthGPUHours = monthGPUHours
        self.daily = daily; self.monthly = monthly; self.byGPUType = byGPUType; self.byAccount = byAccount
        self.byUser = byUser; self.running = running; self.pendingJobs = pendingJobs
    }

    /// 同じ期間・同じ区切りで集計したもの同士を足す。実行中のジョブは self の分が先に並ぶ。
    public func adding(_ o: SlurmUsage) -> SlurmUsage {
        func sum(_ a: [BucketHours], _ b: [BucketHours]) -> [BucketHours] {
            zip(a, b).map { BucketHours(start: $0.start, gpuHours: $0.gpuHours + $1.gpuHours) }
        }
        func sum(_ a: [NamedHours], _ b: [NamedHours]) -> [NamedHours] {
            NamedHours.ranked(Dictionary((a + b).map { ($0.name, $0.gpuHours) }, uniquingKeysWith: +))
        }
        return SlurmUsage(
            totalGPUHours: totalGPUHours + o.totalGPUHours, todayGPUHours: todayGPUHours + o.todayGPUHours,
            monthGPUHours: monthGPUHours + o.monthGPUHours, daily: sum(daily, o.daily), monthly: sum(monthly, o.monthly),
            byGPUType: sum(byGPUType, o.byGPUType), byAccount: sum(byAccount, o.byAccount), byUser: sum(byUser, o.byUser),
            running: running + o.running, pendingJobs: pendingJobs.flatMap { a in o.pendingJobs.map { a + $0 } })
    }
}

/// sreport による、期間内の account 全体の合計。1時間ごとの集計なので、直近の分は入っていない。
/// ほかの人の分は、時点の揃っている sreport 同士で引いて求める。
public struct HourlyTotal: Codable, Equatable, Sendable {
    public let all: Double
    public let mine: Double
    public var others: Double { all - mine }
    public init(all: Double, mine: Double) { self.all = all; self.mine = mine }
}

/// 自分の分と、同じ account のほかの人の分。
public struct SlurmReport: Codable, Equatable, Sendable {
    /// ほかの人のジョブがどこまで見えているか。
    public enum Visibility: String, Codable, Sendable {
        case visible
        /// 非公開の設定だが、一部は見えている（account の管理者など）。
        case partial
        case hidden
        /// 1件も見えず、公開・非公開の設定も読めない。
        case unknown
        /// 取得に失敗した。理由は warnings に入れる。
        case unavailable
    }
    /// 「全体」が指す範囲。
    public enum Whole: String, Codable, Sendable {
        case account
        /// account を使っていないスパコンの、全利用者。
        case cluster
        public var label: String { self == .account ? String(localized: "account全体") : String(localized: "クラスタ全体") }
    }

    /// スパコン側の自分のユーザー名。
    public var user: String
    public var mine: SlurmUsage
    public var others: SlurmUsage
    public var visibility: Visibility
    public var limits: [SlurmLimit]
    /// ほかの人のジョブが見えないか、見えているか確かめられないスパコンで、合計だけを取れたとき。
    public var hourly: HourlyTotal?
    private var wholeScope: Whole?  // 以前の版が保存したデータには無い
    public var whole: Whole { wholeScope ?? .account }

    public init(user: String, mine: SlurmUsage, others: SlurmUsage, visibility: Visibility, limits: [SlurmLimit] = [],
                hourly: HourlyTotal? = nil, whole: Whole = .account) {
        self.user = user; self.mine = mine; self.others = others; self.visibility = visibility; self.limits = limits
        self.hourly = hourly; wholeScope = whole
    }

    public var all: SlurmUsage { mine.adding(others) }
    /// ほかの人のジョブが見えていて、グラフや内訳も全体で出せるか。
    public var showsAll: Bool { visibility == .visible || visibility == .partial }

    /// ほかの人の累積。わからなければ nil。
    public var othersTotal: Double? { showsAll ? others.totalGPUHours : hourly?.others }
    /// 全体の累積。sreport の合計をそのまま使うと直近の分が抜けて自分より小さくなりうるので、
    /// どの場合も「自分の最新の値 + ほかの人」とする。
    public var wholeTotal: Double? { othersTotal.map { mine.totalGPUHours + $0 } }
    /// メニューバーに出す値。全体がわからなければ nil。自分の分で代えない。
    public func total(for scope: UsageScope) -> Double? { scope == .me ? mine.totalGPUHours : wholeTotal }
    public func runningGPUs(for scope: UsageScope) -> Int? {
        scope == .me ? mine.runningGPUs : showsAll ? all.runningGPUs : nil
    }

    /// 「全体」の数字の読み方。補足が要らなければ nil。
    public var note: String? {
        switch visibility {
        case .visible: return others.totalGPUHours > 0 ? nil : String(localized: "この期間に、ほかの人はGPUを使っていません。")
        case .partial: return String(localized: "ほかの人のジョブを非公開にしているスパコンです。全体には、見えている分だけを含みます。")
        case .hidden where hourly != nil, .unknown where hourly != nil:
            return String(localized: "ほかの人の分は1時間ごとの集計（sreport）で、直近の分を含みません。")
        case .hidden: return String(localized: "ほかの人のジョブを非公開にしているスパコンのため、\(whole.label)は集計できません。")
        case .unknown:
            return String(localized: "ほかの人のジョブが1件も見つからず、非公開なのかも確認できないため、\(whole.label)は不明です。")
        case .unavailable: return nil
        }
    }
}

public struct CustomUsage: Codable, Equatable, Sendable {
    public var used: Double?
    public var limit: Double?
    public var remaining: Double?
    public var unit: String
    public init(used: Double?, limit: Double?, remaining: Double?, unit: String) {
        self.used = used; self.limit = limit; self.remaining = remaining; self.unit = unit
    }
}

public struct UsageSnapshot: Codable, Equatable, Sendable {
    /// Mac の時計で、取得し終えた時刻。
    public var fetchedAt: Date
    public var periodStart: Date
    public var periodEnd: Date?
    public var slurm: SlurmReport?
    public var custom: CustomUsage?
    /// 数字の読み方に影響する注意（隠さず画面に出す）。
    public var warnings: [String]

    /// 自分と全体を分けて持つ前の "slurm" とは中身が違うので、保存するときの名前を変えている。
    private enum CodingKeys: String, CodingKey {
        case fetchedAt, periodStart, periodEnd, slurm = "slurmReport", custom, warnings
    }
    public var isEmpty: Bool { slurm == nil && custom == nil }

    public init(fetchedAt: Date, periodStart: Date, periodEnd: Date?, slurm: SlurmReport? = nil,
                custom: CustomUsage? = nil, warnings: [String] = []) {
        self.fetchedAt = fetchedAt; self.periodStart = periodStart; self.periodEnd = periodEnd
        self.slurm = slurm; self.custom = custom; self.warnings = warnings
    }

    /// 取得した後に、月や年度が替わっているか。
    public func isPeriodOver(now: Date) -> Bool { periodEnd.map { $0 <= now } ?? false }

    /// 期間のうち経過した割合。終わりが決まっていなければ nil。
    public var elapsedFraction: Double? {
        guard let end = periodEnd, end > periodStart else { return nil }
        return min(max(fetchedAt.timeIntervalSince(periodStart) / end.timeIntervalSince(periodStart), 0), 1)
    }
}

/// メーターに出す「使用 / 上限」。
public struct Quota: Equatable, Sendable {
    public let used: Double
    public let limit: Double
    public var fraction: Double { limit > 0 ? used / limit : 0 }
    public init(used: Double, limit: Double) { self.used = used; self.limit = limit }

    public enum Level: Sendable { case below, reached, over }
    public var level: Level { limit <= 0 || used < limit ? .below : used > limit ? .over : .reached }
}

extension ClusterConfig {
    /// 手動の上限 > コマンドが返した上限、の順で決める。
    public func quota(for snapshot: UsageSnapshot) -> Quota? {
        if let s = snapshot.slurm {
            // 全体が見えないまま比べると、残りを実際より多く見せてしまう。
            guard let limit = limitGPUHours, limit > 0, let used = s.total(for: scope) else { return nil }
            return Quota(used: used, limit: limit)
        }
        if let c = snapshot.custom, let used = c.used, let limit = c.limit, limit > 0 {
            return Quota(used: used, limit: limit)
        }
        return nil
    }
}
