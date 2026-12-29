import Foundation
import Testing
@testable import GPUTallyCore

private let hour = 3600, day = 24 * 3600

/// sacct の代わりに、決まった時点で見えるはずの行を返す。
private struct World {
    struct Job { let id: Int, user: String, start: Int, end: Int, gpus: Int, elapsed: Int; var recorded: Int }
    var jobs: [Job] = []

    init(seed: UInt64, from: Int, days: Int, delay: ClosedRange<Int>) {
        var r = SplitMix(state: seed)
        for i in 0..<(days * 12) {
            let start = from + Int.random(in: -3 * day..<days * day, using: &r)
            let length = Int.random(in: 0...(i % 10 == 0 ? 6 * day : 9 * hour), using: &r)
            let end = start + length, late = Int.random(in: 0..<4, using: &r) == 0 ? Int.random(in: delay, using: &r) : 0
            // 5件に1件は、前のジョブと同じ番号（再投入された分）。
            jobs.append(Job(id: i % 5 == 0 ? max(i - 1, 0) : i, user: ["me", "a", "b", "c"].randomElement(using: &r)!, start: start, end: end,
                            gpus: [0, 0, 1, 2, 8].randomElement(using: &r)!, elapsed: Int.random(in: 0...length, using: &r), recorded: end + late))
        }
    }

    /// now の時点で、since 以降に終わったか、まだ終わっていない行。記録が遅れているジョブは、実行中に見える。
    func sacct(since: Int, now: Int) -> [SacctJob] {
        jobs.filter { $0.start <= now }.compactMap { j in
            let done = j.recorded <= now
            guard !done || j.end >= since else { return nil }
            return SacctJob(id: "\(j.id)", user: j.user, account: "lab", partition: "p", state: "S", start: Date(timeIntervalSince1970: Double(j.start)),
                            end: done ? Date(timeIntervalSince1970: Double(j.end)) : nil, elapsed: Double(done ? j.elapsed : now - j.start),
                            gpus: GPUCount(total: j.gpus, byType: j.gpus > 0 ? ["a100": j.gpus] : [:]), name: "秘密の名前")
        }
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
}

private func time(_ t: Int) -> Date { Date(timeIntervalSince1970: Double(t)) }

/// 集計に使う項目だけを、並び順によらずに比べる。
private func rows(_ jobs: [SacctJob]) -> [String] {
    jobs.filter { $0.gpus.total > 0 }.map { "\($0.user) \($0.start!) \($0.end as Any) \($0.elapsed) \($0.gpus.byType)" }.sorted()
}

@Suite struct HistoryTests {
    /// 不規則な間隔で35日間取り続けても、毎回、全部を読んだときと1件も違わない。記録が24時間まで遅れても同じ。
    @Test(arguments: 0..<12)
    func sameAsFullRead(seed: Int) throws {
        let t0 = 1_780_000_000, world = World(seed: UInt64(seed), from: t0, days: 40, delay: 0...(day - 1))
        var r = SplitMix(state: UInt64(seed) + 99), now = t0 + 3 * day, list: JobList?, added = 0, full = 0
        while now < t0 + 38 * day {
            // 期間の始まりは、日がたつにつれて後ろへ動くこともある。
            let start = max(t0 - 5 * day, now - 20 * day)
            let expected = world.sacct(since: start, now: now)
            if let old = list, let from = old.nextStart(needed: time(start), now: time(now)) {
                #expect(Int(from.timeIntervalSince1970) == Int(old.syncedAt.timeIntervalSince1970) - day - 1)
                let next = try #require(old.adding(world.sacct(since: Int(from.timeIntervalSince1970), now: now), from: time(start), now: time(now)))
                #expect(rows(next.jobs) == rows(expected))
                // GPU を使わなかった利用者も忘れない
                #expect(Set(next.list.users.keys) == Set(expected.map(\.user)))
                list = next.list; added += 1
            } else {
                list = JobList(jobs: expected, from: time(start), now: time(now)); full += 1
            }
            // 保存して読み直しても変わらない
            let saved = try JSONEncoder().encode(list)
            #expect(try JSONDecoder().decode(JobList.self, from: saved) == list)
            #expect(!String(decoding: saved, as: UTF8.self).contains("秘密"))
            now += Int.random(in: 60...(12 * hour), using: &r)
        }
        // 全部を読むのは、およそ週に1回だけ
        #expect((5...6).contains(full) && added > 80)
    }

    private let start = time(1_000_000_000), t0 = 1_000_000_000 + 30 * day
    private func job(_ id: String, _ start: Int, _ end: Int?, gpus: Int = 1) -> SacctJob {
        SacctJob(id: id, user: "me", account: "", partition: "", state: "", start: time(start), end: end.map(time), elapsed: 60,
                 gpus: GPUCount(total: gpus, byType: ["x": gpus]), name: "")
    }

    /// 前回動いていたジョブが見つからなければ、昔の記録が直されているので、全部を読み直す。
    @Test func rewrittenRecordNeedsFullRead() {
        let list = JobList(jobs: [job("1", t0 - 5 * day, nil)], from: start, now: time(t0)), later = time(t0 + 2 * hour)
        #expect(list.adding([job("1", t0 - 5 * day, nil)], from: start, now: later) != nil)
        #expect(list.adding([job("1", t0 - 5 * day, t0 - hour)], from: start, now: later)?.jobs.count == 1)
        #expect(list.adding([], from: start, now: later) == nil)
        #expect(list.adding([job("1", t0 - 5 * day, t0 - 2 * day)], from: start, now: later) == nil)
        // 同じ番号で始まりが違うのは、再投入された別の回
        #expect(list.adding([job("1", t0 - day, nil)], from: start, now: later) == nil)
    }

    @Test func whenToReadAll() {
        let list = JobList(jobs: [], from: start, now: time(t0))
        #expect(list.nextStart(needed: start, now: time(t0 + 60)) == time(t0 - day - 1))
        #expect(list.nextStart(needed: start, now: time(t0 + 7 * day - 1)) != nil)
        #expect(list.nextStart(needed: start, now: time(t0 + 7 * day)) == nil)
        // 期間を前に延ばしたら足りない。後ろへ縮めた後に戻したときも足りない
        #expect(list.nextStart(needed: start - 1, now: time(t0 + 60)) == nil)
        let shrunk = list.adding([], from: start + 100, now: time(t0 + 60))!.list
        #expect(shrunk.nextStart(needed: start + 100, now: time(t0 + 120)) != nil && shrunk.nextStart(needed: start, now: time(t0 + 120)) == nil)
        // 期間が始まったばかりなら、全部を読むのと変わらない
        #expect(list.nextStart(needed: time(t0 - hour), now: time(t0 + 60)) == nil)
        #expect(list.adding([], from: start, now: time(t0 - 1)) == nil)
    }

    /// 壊れた記録で落ちたり、おかしな数字を出したりしない。
    @Test(arguments: ["[0,1,2]", "[1,5,6,7]", "[-1,5,6,7]", "[0,-5,6,7]", "[0,5,9223372036854775807,7]", "[0,5,6,-7]", "\"x\""])
    func brokenRuns(runs: String) throws {
        let json = #"{"coveredFrom":0,"readAllAt":0,"syncedAt":0,"open":[],"users":{},"kinds":[{"user":"a","account":"b","gpus":1,"types":{}}],"runs":RUNS}"#
        #expect(try JSONDecoder().decode(JobList.self, from: Data(json.replacingOccurrences(of: "RUNS", with: "[0,5,6,7]").utf8)).finished.count == 1)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(JobList.self, from: Data(json.replacingOccurrences(of: "RUNS", with: runs).utf8)) }
    }

    @Test func intervals() throws {
        #expect(AppConfig().defaultInterval == 120)
        var config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"clusters":[],"refreshMinutes":15,"menuBarDisplay":"used"}"#.utf8))
        var c = ClusterConfig()
        for (all, own, expected) in [(15, nil, 120), (59, nil, 120), (60, nil, 60), (-1, nil, 120), (.max, nil, 120), (180, nil, 180),
                                     (180, 60, 60), (180, 59, 180), (15, 5, 120), (60, 1440, 1440)] as [(Int, Int?, Int)] {
            config.refreshMinutes = all; c.refreshMinutes = own
            #expect(config.interval(for: c) == expected)
        }
        config.refreshMinutes = 120; c.refreshMinutes = nil
        let now = Date()
        #expect(config.nextFetch(of: c, last: nil, now: now) == now)
        #expect(config.nextFetch(of: c, last: now - 60, now: now) == now + 7140)
        #expect(config.nextFetch(of: c, last: now - 8000, now: now) == now)
        #expect(config.nextFetch(of: c, last: now + 9999, now: now) == now)
        // 間隔を変えただけなら、使用量は取り直さない。以前の設定ファイルには項目が無い
        var slow = c; slow.refreshMinutes = 360
        #expect(slow.fetchesSame(as: c))
        #expect(try !String(decoding: JSONEncoder().encode(c), as: UTF8.self).contains("refreshMinutes"))
        #expect(try JSONDecoder().decode(ClusterConfig.self, from: JSONEncoder().encode(slow)) == slow)
    }
}

/// 偽のスパコンで、取得から保存、継ぎ足しまでを通す。
@Suite struct HistoryEndToEndTests {
    /// スパコンの側の状態。取得のたびに読まれるファイルを書き換えて変える。
    final class Remote {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gputally-\(UUID())")
        let now = Int(Date().timeIntervalSince1970)
        var config: ClusterConfig, extra = ""
        let plain: Fetcher, keeping: Fetcher

        init(_ host: String) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            config = ClusterConfig(sshHost: host, setupCommand: ". '\(dir.path)/env'")
            let fake = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-ssh").path
            plain = Fetcher(ssh: SSHClient(executable: fake, timeout: 60))
            keeping = Fetcher(ssh: SSHClient(executable: fake, timeout: 60), history: HistoryFolder(url: dir.appendingPathComponent("history")))
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        /// ago 秒前の時点で取得する。読み始めた時刻（何秒前か）も返す。
        func fetch(ago: Int, keep: Bool = true) async throws -> (report: SlurmReport, reads: [String: Int], snapshot: UsageSnapshot) {
            let t = now - ago, log = dir.appendingPathComponent("log")
            try? FileManager.default.removeItem(at: log)
            try "export FAKE_NOW=\(t) FAKE_CLOCK=\(t) FAKE_RUN=\(now - 12 * day) FAKE_LOG='\(log.path)'; \(extra)"
                .write(to: dir.appendingPathComponent("env"), atomically: true, encoding: .utf8)
            let s = try await (keep ? keeping : plain).fetch(config, now: time(t))
            let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ") }
            return (try #require(s.slurm), Dictionary(lines.map { (String($0[0]), t - Int($0[1])!) }, uniquingKeysWith: max), s)
        }
        var file: URL { dir.appendingPathComponent("history/\(config.id.uuidString).json") }
    }

    private func same(_ a: SlurmUsage, _ b: SlurmUsage) -> Bool {
        func near(_ x: [Double], _ y: [Double]) -> Bool { x.count == y.count && zip(x, y).allSatisfy { abs($0 - $1) < 1e-6 } }
        func near(_ x: [NamedHours], _ y: [NamedHours]) -> Bool { x.map(\.name) == y.map(\.name) && near(x.map(\.gpuHours), y.map(\.gpuHours)) }
        return near([a.totalGPUHours, a.todayGPUHours, a.monthGPUHours], [b.totalGPUHours, b.todayGPUHours, b.monthGPUHours])
            && near(a.daily.map(\.gpuHours), b.daily.map(\.gpuHours)) && near(a.monthly.map(\.gpuHours), b.monthly.map(\.gpuHours))
            && near(a.byGPUType, b.byGPUType) && near(a.byAccount, b.byAccount) && near(a.byUser, b.byUser)
            && a.running == b.running && a.pendingJobs == b.pendingJobs
    }

    /// 2回目からは最近の分だけを読み、数字・内訳・注意書きは、全部を読んだときと同じになる。
    @Test(arguments: ["ok", "noacct", "private", "coordinator", "hiddenqueue", "solo", "noconfig", "noacctprivate"])
    func readsOnlyRecent(host: String) async throws {
        let remote = try Remote(host)
        let first = try await remote.fetch(ago: 5 * day)
        #expect(first.reads["me"]! > 20 * day)
        for ago in [3 * day, 3 * day - 7200, 0] {
            let next = try await remote.fetch(ago: ago), full = try await remote.fetch(ago: ago, keep: false)
            let gap = ago == 3 * day ? 2 * day : ago == 0 ? 3 * day - 7200 : 7200
            #expect(next.reads == ["me": gap + day + 1, "all": gap + day + 1].filter { full.reads[$0.key] != nil })
            #expect(full.reads["me"]! > 20 * day)
            #expect(same(next.report.mine, full.report.mine) && same(next.report.others, full.report.others))
            #expect(next.report.visibility == full.report.visibility && next.report.whole == full.report.whole)
            #expect(next.report.hourly == full.report.hourly && next.snapshot.warnings == full.snapshot.warnings)
            #expect(next.report.mine.totalGPUHours > first.report.mine.totalGPUHours)
        }
        // 自分だけが読める。ジョブ名は残さない
        #expect(try FileManager.default.attributesOfItem(atPath: remote.file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try !String(contentsOf: remote.file, encoding: .utf8).contains("train|"))
    }

    /// 前の記録とつながらないときは、同じ取得の中で全部を読み直す。
    @Test(arguments: ["week", "broken", "privacy", "rerun", "accounts", "period"])
    func readsAllAgain(reason: String) async throws {
        let remote = try Remote("ok")
        _ = try await remote.fetch(ago: 8 * day)
        var ago = 7 * day
        switch reason {
        case "week": ago = day
        case "broken": try Data("{".utf8).write(to: remote.file)
        case "privacy": remote.extra = "export FAKE_ONLY_MINE=1 FAKE_DBD=jobs"
        case "rerun": remote.extra = "export FAKE_RUN=\(remote.now - 9 * day)"
        case "accounts": remote.config.accounts = ["lab-b"]
        default: remote.config.periodKind = .since; remote.config.sinceDate = time(remote.now - 700 * day)
        }
        let next = try await remote.fetch(ago: ago), full = try await remote.fetch(ago: ago, keep: false)
        #expect(next.reads == full.reads && next.reads["me"]! > 20 * day)
        #expect(same(next.report.mine, full.report.mine) && same(next.report.others, full.report.others))
        #expect(next.report.visibility == (reason == "privacy" ? .hidden : .visible))
        // その次からは、また最近の分だけになる
        #expect(try await remote.fetch(ago: ago - 7200).reads["me"] == 7200 + day + 1)
    }

    /// 全体だけが時間切れになっても、全体の記録を捨てず、次は前に読めたところから読む。
    @Test func keepsWholeAcrossFailure() async throws {
        let remote = try Remote("ok")
        _ = try await remote.fetch(ago: 4 * day)
        remote.extra = "export FAKE_SLOW=1"
        #expect(try await remote.fetch(ago: 3 * day).report.visibility == .unavailable)
        remote.extra = ""
        let next = try await remote.fetch(ago: 2 * day), full = try await remote.fetch(ago: 2 * day, keep: false)
        #expect(next.reads == ["me": 2 * day + 1, "all": 3 * day + 1])
        #expect(same(next.report.mine, full.report.mine) && same(next.report.others, full.report.others))
    }

    @Test func folderKeepsOnlyRegistered() async throws {
        let remote = try Remote("ok"), folder = HistoryFolder(url: remote.file.deletingLastPathComponent())
        _ = try await remote.fetch(ago: 0)
        let other = remote.file.deletingLastPathComponent().appendingPathComponent("memo.txt")
        try Data().write(to: other)
        folder.removeAll(except: [remote.config.id]); #expect(folder.load(remote.config.id) != nil)
        folder.removeAll(except: []); #expect(folder.load(remote.config.id) == nil)
        #expect(FileManager.default.fileExists(atPath: other.path))
    }
}
