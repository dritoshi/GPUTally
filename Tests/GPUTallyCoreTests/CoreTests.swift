import Foundation
import Testing
@testable import GPUTallyCore

let tokyo: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    return c
}()

func at(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
    tokyo.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
}

func job(_ id: String = "1", _ start: Date, _ end: Date?, gpus: Int, elapsed: TimeInterval? = nil, now: Date = Date()) -> SacctJob {
    SacctJob(id: id, user: "u", account: "a", partition: "p", state: end == nil ? "RUNNING" : "COMPLETED",
             start: start, end: end, elapsed: elapsed ?? (end ?? now).timeIntervalSince(start),
             gpus: GPUCount(total: gpus, byType: [GPUCount.untyped: gpus]), name: "n")
}

@Suite struct ParserTests {
    @Test func gpuCounts() {
        #expect(SlurmParser.gpuCount(tres: "billing=40,cpu=40,gres/gpu:a100=4,gres/gpu=4,mem=200G,node=1")
                == GPUCount(total: 4, byType: ["a100": 4]))
        #expect(SlurmParser.gpuCount(tres: "cpu=1,gres/gpu=2")?.byType == [GPUCount.untyped: 2])
        #expect(SlurmParser.gpuCount(tres: "gres/gpu:h100=8,node=1")?.total == 8)
        #expect(SlurmParser.gpuCount(tres: "gres/gpu=3,gres/gpu:v100=2")?.byType == ["v100": 2, GPUCount.untyped: 1])
        // 枚数ではない TRES は数えない
        #expect(SlurmParser.gpuCount(tres: "gres/gpumem=40G,gres/gpuutil=90,gres/shard=5,cpu=2")?.total == 0)
        #expect(SlurmParser.gpuCount(tres: "")?.total == 0)
        // 数字でない、負、桁あふれは、落ちずに「読めない」とする
        for bad in ["gres/gpu=abc", "gres/gpu=-1", "gres/gpu=99999999999999999999", "gres/gpu:a=9223372036854775807,gres/gpu:b=1"] {
            #expect(SlurmParser.gpuCount(tres: bad) == nil)
        }
    }

    @Test func sacctLines() {
        let r = SlurmParser.sacct("""
        before the first row

        10#alice#g1#gpu#COMPLETED#1000#4600#3600#gres/gpu=2#train|v2|final
        11#alice#g1#gpu#RUNNING#5000#Unknown#60#gres/gpu=1#run
        12#alice#g1#gpu#PENDING#Unknown#Unknown#0##wait
        13#alice#g1#gpu#CANCELLED by 1001#1000#2000#1000#cpu=1#x
        rest of a job name
        broken#line
        14#alice#g1#gpu#COMPLETED#2026-01-01T00:00:00#4600#3600#gres/gpu=2#iso
        15#alice#g1#gpu#COMPLETED#1000#4600#nan#gres/gpu=2#x
        16#alice#g1#gpu#RUNNING#99999999999999999#Unknown#1#gres/gpu=2#x

        """, delimiter: "#")
        #expect(r.jobs.count == 4)
        #expect(r.unreadable == 5)
        #expect(r.jobs[0].name == "train|v2|final")
        #expect(r.jobs[1].end == nil && r.jobs[1].start != nil)
        #expect(r.jobs[2].start == nil)
    }

    /// 結合文字で始まるジョブ名は、文字単位で分けると直前の区切りとくっつく。
    @Test(arguments: ["\u{301}x", "\u{200D}x", "\u{FE0F}x", "\r\nx"])
    func jobNameJoinsDelimiter(name: String) {
        let r = SlurmParser.sacct("1ZZu1ZZaZZpZZCOMPLETEDZZ1000ZZ4600ZZ3600ZZgres/gpu=2ZZ\(name)\n", delimiter: "ZZ")
        #expect(r.jobs.count == 1 && r.jobs.first?.gpus.total == 2 && r.unreadable == 0)
    }

    /// 桁の大きすぎる枚数を足しても落ちない。
    @Test func hugeRunningCount() {
        let job = RunningJob(id: "1", name: "", user: "", partition: "", gpus: .max, start: Date())
        #expect(SlurmUsage(running: [job, job]).runningGPUs == .max)
    }

    @Test func sshareLimitsAreMinutes() {
        let l = SlurmParser.sshare("""
        root|||cpu=5,gres/gpu=9
         lab|| cpu=100,gres/gpu=60000|cpu=1,gres/gpu=30000
         lab|| cpu=100,gres/gpu=60000|cpu=1,gres/gpu=30000
          lab|alice||gres/gpu=100
        """)
        #expect(l == [SlurmLimit(account: "lab", user: "", usedGPUHours: 500, limitGPUHours: 1000)])
        #expect(SlurmParser.sshare("") == [])
        #expect(SlurmParser.sshare("lab||gres/gpu=60000|gres/gpu=x") == nil && SlurmParser.sshare("error") == nil)
    }

    @Test func tresTracking() {
        #expect(SlurmParser.tracksGPU("cpu|\nmem|\ngres|gpu\n") == true)
        #expect(SlurmParser.tracksGPU("gres|gpu:a100") == true)
        #expect(SlurmParser.tracksGPU("cpu|\ngres|gpumem\n") == false)
        #expect(SlurmParser.tracksGPU("\n") == nil)
    }

    @Test func privateData() {
        let t = "ctld=none\ndbd=accounts,jobs,usage\n"
        #expect(SlurmParser.hidesJobs(t, .dbd) == true && SlurmParser.hidesJobs(t, .ctld) == false)
        #expect(SlurmParser.hidesJobs("ctld=jobs\n", .dbd) == nil)
    }

    /// 外観の項目が無い以前の設定も読め、macOS に合わせる扱いになる。
    @Test func appearanceIsOptional() throws {
        let old = #"{"clusters":[],"refreshMinutes":30,"menuBarDisplay":"percent"}"#
        var c = try JSONDecoder().decode(AppConfig.self, from: Data(old.utf8))
        #expect(c.appearance == nil && c.refreshMinutes == 30 && c.menuBarDisplay == .percent)
        c.appearance = .dark
        #expect(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(c)) == c)
    }

    @Test func sreportTotals() {
        // 下位の lab-sub は lab に含まれるので足さない。型番ごとの値も gres/gpu に含まれる
        let t = """
        lab||cpu|999
        lab||gres/gpu|36000
        lab||gres/gpu:a100|36000
        lab||gres/gpumem|7
        lab|me|gres/gpu|3600
         lab-sub||gres/gpu|18000
         lab-sub|me|gres/gpu|7200
         lab-sub|bob|gres/gpu|10800
        other||gres/gpu|3600
        """
        let h = SlurmParser.sreport(t, me: ["me"])
        #expect(h == HourlyTotal(all: 11, mine: 3) && h?.others == 8)
        #expect(SlurmParser.sreport("lab||gres/gpu:a100|3600\nlab||gres/gpu:h100|7200", me: ["me"]) == HourlyTotal(all: 3, mine: 0))
        // 自分の行しか無い、一部の account の合計が無い、自分のほうが多い
        #expect(SlurmParser.sreport("lab|me|gres/gpu|3600", me: ["me"]) == nil)
        #expect(SlurmParser.sreport("lab||gres/gpu|3600\nx|me|gres/gpu|60", me: ["me"]) == nil)
        #expect(SlurmParser.sreport("lab||gres/gpu|60\nlab|me|gres/gpu|3600", me: ["me"]) == nil)
        #expect(SlurmParser.sreport("", me: ["me"]) == nil)
        // 読めない値を飛ばして合計を小さく見せない
        #expect(SlurmParser.sreport("lab||gres/gpu|3600\nlab|bob|gres/gpu|nan", me: ["me"]) == nil)
    }

    @Test func sectionsIgnoreLoginMessages() throws {
        let script = RemoteScript.custom(ClusterConfig(), limit: 1), m = script.marker
        let s = try script.sections("Welcome!\n\(m) begin a\nx\n\n\(m) end a 0\nnoise\n\(m) begin b\ncut")
        #expect(s["a"]?.status == 0)
        #expect(s["a"]?.text.contains("x") == true)
        #expect(s["b"] == RemoteScript.Section())
        #expect(try script.sections("\(m) begin a\nx\n\(m) timeout\n")["a"]?.status == 124)
        // 前の回の目印は通用しない
        #expect(try RemoteScript.custom(ClusterConfig(), limit: 1).sections("\(m) begin a\nx\n\(m) end a 0").isEmpty)
    }

    /// 端末に貼り付けてもらうコマンドで、記号が働かないようにする。
    @Test func pastedWords() {
        #expect(RemoteScript.word("me@hpc.example.org") == "me@hpc.example.org")
        #expect(RemoteScript.word("~/.ssh/id_ed25519") == "~/.ssh/id_ed25519")
        #expect(RemoteScript.word("~/my key;x") == "~/'my key;x'")
        #expect(RemoteScript.word("$(x)") == "'$(x)'" && RemoteScript.word("鍵") == "'鍵'")
    }

    @Test func customValues() {
        func parse(_ t: String) -> CustomUsage? { CustomParser.parse(t, pattern: #"(?<used>\S+)(?: (?<remaining>\S+))?"#, group: "", unit: "") }
        #expect(parse("1,234.5")?.used == 1234.5)
        for bad in ["nan", "inf", "1e999", "1e308 1e308"] { #expect(parse(bad) == nil) }
    }

    /// 照合に終わりが見えない正規表現でも、打ち切って戻る。
    @Test func slowPattern() {
        let started = Date()
        #expect(CustomParser.parse(String(repeating: "a", count: 40) + "!", pattern: "^(a+)+$(?<used>x)?", group: "", unit: "", timeout: 1) == nil)
        #expect(Date().timeIntervalSince(started) < 120)
    }

    /// 出力例は各センターの公式ドキュメントのもの。
    @Test func presets() throws {
        let abci = CustomPreset.all[0], tsubame = CustomPreset.all[1]
        let a = try #require(CustomParser.parse("""
        Group                 Disk            CloudStorage                    Used           Point   Used%
        grpname                  5                  0.0124             12,345.6789         100,000      12
        `- username          -                         -                  0.1234               -       0
        """, pattern: abci.pattern, group: "grpname", unit: abci.unit))
        #expect(a.used == 12345.6789 && a.limit == 100_000)
        #expect(abs(a.remaining! - 87654.3211) < 1e-6)
        let text = """
        gid     group_name                        deposit      balance
        --------------------------------------------------------------
        0000    group-foo                           15.00      1000.00
        9999    group-bar                           20.00       300.00
        """
        let t = CustomParser.parse(text, pattern: tsubame.pattern, group: "group-bar", unit: tsubame.unit)
        #expect(t?.remaining == 300 && t?.used == nil)
        #expect(CustomParser.parse(text, pattern: tsubame.pattern, group: "group-ba", unit: "") == nil)
    }
}

@Suite struct ConfigTests {
    @Test func fiscalYear() {
        let c = ClusterConfig(periodKind: .fiscalYear, fiscalStartMonth: 4)
        #expect(c.period(now: at(2026, 12, 29), calendar: tokyo).start == at(2026, 4, 1))
        #expect(c.period(now: at(2027, 3, 31, 23), calendar: tokyo).start == at(2026, 4, 1))
        let next = c.period(now: at(2027, 4, 1), calendar: tokyo)
        #expect(next.start == at(2027, 4, 1) && next.end == at(2028, 4, 1))
    }

    @Test func endDateIsInclusive() {
        let c = ClusterConfig(periodKind: .since, sinceDate: at(2026, 5, 10, 15), untilDate: at(2026, 6, 30, 9))
        let p = c.period(now: at(2026, 7, 1), calendar: tokyo)
        #expect(p.start == at(2026, 5, 10) && p.end == at(2026, 7, 1))
    }

    @Test func togglesAccounts() {
        let all = ["a", "b", "c"]
        #expect(ClusterConfig.toggle("a", in: ["c"], choices: all) == ["a", "c"])
        #expect(ClusterConfig.toggle("c", in: ["a", "c"], choices: all) == ["a"])
        #expect(ClusterConfig.toggle("a", in: ["a"], choices: all) == [])
        #expect(ClusterConfig.toggle("b", in: ["other"], choices: all) == ["b", "other"])
    }

    @Test func rejectsOptionLikeHost() {
        #expect(ClusterConfig(sshHost: "-oProxyCommand=touch /tmp/x").validationError() != nil)
        #expect(ClusterConfig(sshHost: "a b").validationError() != nil)
        for bad in ["h;id", "$(id)", "`id`", "a|b", "u'@h", "h\u{7}"] { #expect(ClusterConfig(sshHost: bad).hostError() != nil) }
        for good in ["user@hpc.example.org", #"LAB\user@hpc"#, "ssh://u@[::1]:22", "研究室"] { #expect(ClusterConfig(sshHost: good).hostError() == nil) }
    }
}

@Suite struct AggregatorTests {
    let now = at(2026, 12, 29, 12)
    var agg: Aggregator { Aggregator(calendar: tokyo, now: now, periodStart: at(2026, 4, 1), dailyDays: 30) }

    @Test func clipsToPeriodStart() {
        // 3/31 22時〜4/1 2時、4GPU → 期間内は2時間 × 4
        let u = agg.aggregate(jobs: [job("1", at(2026, 3, 31, 22), at(2026, 4, 1, 2), gpus: 4)], queue: []).usage
        #expect(abs(u.totalGPUHours - 8) < 1e-9)
    }

    @Test func cutsOffAtPeriodEnd() {
        let a = Aggregator(calendar: tokyo, now: now, periodStart: at(2026, 12, 1), periodCutoff: at(2026, 12, 11), dailyDays: 30)
        let u = a.aggregate(jobs: [job("1", at(2026, 12, 10, 23), at(2026, 12, 11, 5), gpus: 1)], queue: []).usage
        #expect(abs(u.totalGPUHours - 1) < 1e-9)
        #expect(abs(u.monthGPUHours - 6) < 1e-9)
    }

    @Test func runningAndStale() {
        let jobs = [job("1", at(2026, 12, 29, 9), nil, gpus: 2, now: now), job("2", at(2026, 5, 1), nil, gpus: 8, now: now)]
        let r = agg.aggregate(jobs: jobs, queue: [QueueEntry(id: "1", state: "RUNNING"), QueueEntry(id: "9", state: "PENDING")])
        #expect(abs(r.usage.todayGPUHours - 6) < 1e-9)
        #expect(r.usage.runningGPUs == 2 && r.usage.pendingJobs == 1)
        #expect(r.stale == 1)
        // squeue が使えないときは照合せず、sacct の記録に従う。待機中は0ではなく不明
        let unknown = agg.aggregate(jobs: jobs, queue: nil).usage
        #expect(unknown.runningGPUs == 10 && unknown.pendingJobs == nil && r.usage.adding(unknown).pendingJobs == nil)
    }

    /// 自分とほかの人を別々に集計して足した結果が、まとめて集計した結果と同じになる。
    @Test func addingMatchesCombined() {
        let a = [job("1", at(2026, 3, 31, 22), at(2026, 12, 2), gpus: 2), job("2", at(2026, 12, 29, 3), nil, gpus: 1, now: now)]
        let b = [job("3", at(2026, 11, 30, 5), at(2026, 12, 29, 1), gpus: 4), job("4", at(2026, 12, 28), nil, gpus: 8, now: now)]
        let sum = agg.aggregate(jobs: a, queue: nil).usage.adding(agg.aggregate(jobs: b, queue: nil).usage)
        let whole = agg.aggregate(jobs: a + b, queue: nil).usage
        #expect(abs(sum.totalGPUHours - whole.totalGPUHours) < 1e-6 && abs(sum.monthGPUHours - whole.monthGPUHours) < 1e-6)
        #expect(sum.daily.map(\.start) == whole.daily.map(\.start) && sum.monthly.map(\.start) == whole.monthly.map(\.start))
        for (x, y) in zip(sum.daily + sum.monthly, whole.daily + whole.monthly) { #expect(abs(x.gpuHours - y.gpuHours) < 1e-6) }
        #expect(sum.byUser.count == 1 && abs(sum.byUser[0].gpuHours - whole.byUser[0].gpuHours) < 1e-6)
        #expect(sum.runningGPUs == 9)
    }

    @Test(arguments: [(99.999, 100, Quota.Level.below), (100, 100, .reached), (100.001, 100, .over), (0, 100, .below), (5, 1e-300, .over), (5, 0, .below)])
    func quotaLevel(used: Double, limit: Double, expected: Quota.Level) {
        #expect(Quota(used: used, limit: limit).level == expected)
        #expect(SlurmLimit(account: "a", user: "", usedGPUHours: used, limitGPUHours: limit).quota.level == expected)
    }

    /// 日付や月が変わった後に、前の日の値を「今日」「今月」と呼ばないための情報。
    @Test func snapshotKnowsItsDay() {
        for (now, day) in [(at(2026, 12, 31, 23, 59), at(2026, 12, 31)), (at(2027, 1, 1), at(2026, 12, 31)), (at(2027, 1, 1, 0, 1), at(2027, 1, 1))] {
            let u = Aggregator(calendar: tokyo, now: now, periodStart: at(2026, 4, 1), dailyDays: 30).aggregate(jobs: [], queue: []).usage
            #expect(u.day == day)
        }
        let s = UsageSnapshot(fetchedAt: at(2026, 12, 31), periodStart: at(2026, 12, 1), periodEnd: at(2027, 1, 1))
        #expect(!s.isPeriodOver(now: at(2026, 12, 31, 23, 59)) && s.isPeriodOver(now: at(2027, 1, 1)))
        #expect(!UsageSnapshot(fetchedAt: at(2026, 12, 31), periodStart: at(2026, 12, 1), periodEnd: nil).isPeriodOver(now: at(2030, 1, 1)))
    }

    /// 全体が見えないのに「残り」を出さない。
    @Test func quotaNeedsVisibleTotal() {
        func fraction(_ scope: UsageScope, _ v: SlurmReport.Visibility) -> Double? {
            let r = SlurmReport(user: "u", mine: SlurmUsage(totalGPUHours: 20), others: SlurmUsage(totalGPUHours: 30), visibility: v)
            return ClusterConfig(scope: scope, limitGPUHours: 100)
                .quota(for: UsageSnapshot(fetchedAt: now, periodStart: now, periodEnd: nil, slurm: r))?.fraction
        }
        #expect(fraction(.me, .hidden) == 0.2 && fraction(.account, .visible) == 0.5)
        for v in [SlurmReport.Visibility.hidden, .unavailable, .unknown] { #expect(fraction(.account, v) == nil) }
    }

    /// メニューバーに、全体の代わりに自分の値を出さない。
    @Test func unknownTotalIsNotMine() {
        let mine = SlurmUsage(totalGPUHours: 20, running: [RunningJob(id: "1", name: "", user: "u", partition: "", gpus: 4, start: now)])
        for v in [SlurmReport.Visibility.hidden, .unavailable, .unknown] {
            let r = SlurmReport(user: "u", mine: mine, others: SlurmUsage(), visibility: v)
            #expect(r.total(for: .account) == nil && r.runningGPUs(for: .account) == nil)
            #expect(r.total(for: .me) == 20 && r.runningGPUs(for: .me) == 4)
        }
    }

    /// 期間の始まりがどれだけ前でも、区間の探し方で値が変わらず、時間もかからない。
    @Test func longPeriod() {
        let a = Aggregator(calendar: tokyo, now: now, periodStart: at(1, 1, 1), dailyDays: 30)
        // ほかのテストと同時に動くので、待ち時間を含まない、このスレッドの計算時間で測る。
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let u = a.aggregate(jobs: (0..<20_000).map { job("\($0)", at(2026, 11, 30, 20), at(2026, 12, 1, 4), gpus: 1) }, queue: []).usage
        #expect(u.monthly.suffix(2).map(\.gpuHours) == [80_000, 80_000])
        #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started < 5_000_000_000)
    }

    @Test func excludesSuspendedTime() {
        let u = agg.aggregate(jobs: [job("1", at(2026, 12, 1), at(2026, 12, 1, 10), gpus: 1, elapsed: 5 * 3600)], queue: []).usage
        #expect(abs(u.totalGPUHours - 5) < 1e-9)
    }

    /// 乱数で作ったジョブを1分刻みで数えた答えと突き合わせる。
    @Test func matchesBruteForce() {
        var rng = SystemRandomNumberGenerator()
        let origin = at(2026, 11, 20), period = at(2026, 12, 3)
        let total = Int(now.timeIntervalSince(origin) / 60)
        var used = [Int](repeating: 0, count: total)
        let jobs = (0..<300).map { i -> SacctJob in
            let s = Int.random(in: 0..<total, using: &rng), e = min(s + Int.random(in: 1...4000, using: &rng), total)
            let g = Int.random(in: 1...8, using: &rng)
            for m in s..<e { used[m] += g }
            return job("\(i)", origin.addingTimeInterval(Double(s) * 60), origin.addingTimeInterval(Double(e) * 60), gpus: g)
        }
        func brute(_ a: Date, _ b: Date) -> Double {
            let lo = max(Int(a.timeIntervalSince(origin) / 60), 0), hi = Int(b.timeIntervalSince(origin) / 60)
            return Double(used[lo..<hi].reduce(0, +)) / 60
        }
        let a = Aggregator(calendar: tokyo, now: now, periodStart: period, dailyDays: 30)
        let u = a.aggregate(jobs: jobs, queue: []).usage
        #expect(abs(u.totalGPUHours - brute(period, now)) < 1e-6)
        #expect(abs(u.todayGPUHours - brute(at(2026, 12, 29), now)) < 1e-6)
        #expect(abs(u.monthGPUHours - brute(at(2026, 12, 1), now)) < 1e-6)
        #expect(u.daily.count == 30)
        for (i, d) in u.daily.enumerated() {
            let end = i + 1 < u.daily.count ? u.daily[i + 1].start : now
            #expect(abs(d.gpuHours - brute(d.start, end)) < 1e-6)
        }
        #expect(abs(u.monthly.reduce(0) { $0 + $1.gpuHours } - u.totalGPUHours) < 1e-6)
        #expect(abs(u.byUser.reduce(0) { $0 + $1.gpuHours } - u.totalGPUHours) < 1e-6)
    }
}
