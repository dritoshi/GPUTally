import Foundation

/// 前回までに読んだジョブの記録。次の取得では最近の分だけを読み、古い分はここから使う。
/// 集計した値ではなくジョブごとに残すので、期間の始まりや日付の区切りが変わっても、全部を読んだときと同じ結果になる。
struct JobHistory: Codable, Equatable {
    /// 前回の取得からさかのぼって読み直す長さ。スパコン側で記録が遅れて届いたジョブを拾う。
    static let overlap: TimeInterval = 24 * 3600
    /// 期間の初めから全部を読み直す間隔。overlap より遅れた訂正も、これで拾う。
    static let fullReadInterval: TimeInterval = 7 * 24 * 3600
    /// 読み方や残し方を変えたら上げる。違う版の記録は使わない。
    static let currentVersion = 1

    /// どれかが変わったら、前の記録とつながらない。
    struct Scope: Codable, Equatable {
        /// ~/.ssh/config を書き換えて、同じ名前で別のスパコンにつなぐこともあるので、実際の接続先も比べる。
        let host: String, address: String, setup: String, accounts: [String]
        var user = "", whole = "", wholeAccounts = ""
        /// ほかの人のジョブを隠す設定か。わからなければ nil。
        var hidesJobs: Bool?

        /// つなぐ前にわかる項目だけを比べる。
        func connectsSame(as o: Scope) -> Bool {
            host == o.host && address == o.address && setup == o.setup && accounts == o.accounts
        }
    }

    var version = currentVersion
    var scope: Scope
    var mine: JobList
    /// 全体の分。取得できたことがなければ nil。
    var all: JobList?
}

/// sacct の1回分の条件（自分の分か全体の分）で読んだジョブ。
struct JobList: Equatable {
    struct Run: Hashable, Codable { let id: String, start: Int }

    /// この時刻より後に終わったジョブがそろっている。
    private(set) var coveredFrom: Date
    /// 全部を読み直した時刻と、最後に読んだ時刻。どちらもスパコンの時計。
    private(set) var readAllAt: Date
    private(set) var syncedAt: Date
    /// GPU を使って終わったジョブ。
    private(set) var finished: [SacctJob]
    /// 最後に読んだとき、GPU を使って実行中だったジョブ。
    private(set) var open: Set<Run>
    /// ジョブのあった利用者（GPU を使わないジョブも含む）と、最後のジョブが終わった時刻。
    private(set) var users: [String: Date]

    /// 次に読むときの境目。これより前に終わったジョブは記録から、後のジョブは読み直したものから使う。
    private var boundary: Date { syncedAt - JobHistory.overlap }

    /// 期間の初めから全部を読んだ結果。
    init(jobs: [SacctJob], from start: Date, now: Date) {
        coveredFrom = start; readAllAt = now; syncedAt = now
        finished = []; open = []; users = [:]
        update(jobs, from: start, now: now)
    }

    /// 次に sacct で読み始める時刻。全部を読み直すなら nil。
    func nextStart(needed start: Date, now: Date) -> Date? {
        guard coveredFrom <= start, boundary > start,
              now.timeIntervalSince(readAllAt) < JobHistory.fullReadInterval else { return nil }
        // 境目ちょうどに終わったジョブを、Slurm の版による扱いの違いで落とさないよう、1秒前から読む。
        return boundary - 1
    }

    /// nextStart から読んだ rows を継ぎ足す。つながらなければ nil。戻り値の jobs は、全部を読んだときと同じ中身。
    func adding(_ rows: [SacctJob], from start: Date, now: Date) -> (list: JobList, jobs: [SacctJob])? {
        guard now >= syncedAt else { return nil }  // スパコンの時計が戻った
        let recent = rows.filter { $0.end.map { $0 >= boundary } ?? true }
        // 前回動いていたジョブが見つからなければ、境目より前にさかのぼって記録が直されている。
        guard open.isSubset(of: recent.compactMap(\.run)) else { return nil }
        let jobs = finished.filter { $0.end! >= start && $0.end! < boundary } + recent
        var next = self
        next.coveredFrom = max(coveredFrom, start); next.syncedAt = now
        next.update(jobs, from: start, now: now)
        return (next, jobs)
    }

    private mutating func update(_ jobs: [SacctJob], from start: Date, now: Date) {
        finished = jobs.filter { $0.end != nil && $0.start != nil && $0.gpus.total > 0 }.map(\.compact)
        open = Set(jobs.filter { $0.end == nil && $0.gpus.total > 0 }.compactMap(\.run))
        users = users.filter { $0.value >= start }
        for j in jobs { users[j.user] = max(users[j.user] ?? .distantPast, j.end ?? now) }
    }
}

extension SacctJob {
    /// 同じジョブを見分ける組。再投入されたジョブは番号が同じなので、開始時刻も使う。まだ始まっていなければ nil。
    fileprivate var run: JobList.Run? { start.map { JobList.Run(id: id, start: Int($0.timeIntervalSince1970)) } }

    /// 集計に使わない項目を除く。ジョブ名などは、ほかの人の分も含むので手元に残さない。
    fileprivate var compact: SacctJob {
        SacctJob(id: "", user: user, account: account, partition: "", state: "", start: start, end: end,
                 elapsed: elapsed, gpus: gpus, name: "")
    }
}

/// 数十万件になることがあるので、利用者・account・GPU の組み合わせは表にまとめ、時刻は整数で並べる。
extension JobList: Codable {
    private struct Kind: Codable, Hashable { let user: String, account: String, gpus: Int, types: [String: Int] }
    private enum CodingKeys: String, CodingKey { case coveredFrom, readAllAt, syncedAt, open, users, kinds, runs }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(coveredFrom, forKey: .coveredFrom); try c.encode(readAllAt, forKey: .readAllAt)
        try c.encode(syncedAt, forKey: .syncedAt); try c.encode(open, forKey: .open); try c.encode(users, forKey: .users)
        var kinds: [Kind] = [], numbers: [Kind: Int] = [:], runs: [Int] = []
        runs.reserveCapacity(finished.count * 4)
        for j in finished {
            let kind = Kind(user: j.user, account: j.account, gpus: j.gpus.total, types: j.gpus.byType)
            let n = numbers[kind] ?? kinds.count
            if n == kinds.count { kinds.append(kind); numbers[kind] = n }
            runs += [n, Int(j.start!.timeIntervalSince1970), Int(j.end!.timeIntervalSince1970), Int(j.elapsed)]
        }
        try c.encode(kinds, forKey: .kinds); try c.encode(runs, forKey: .runs)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        coveredFrom = try c.decode(Date.self, forKey: .coveredFrom); readAllAt = try c.decode(Date.self, forKey: .readAllAt)
        syncedAt = try c.decode(Date.self, forKey: .syncedAt); open = try c.decode(Set<Run>.self, forKey: .open)
        users = try c.decode([String: Date].self, forKey: .users)
        let kinds = try c.decode([Kind].self, forKey: .kinds), runs = try c.decode([Int].self, forKey: .runs)
        guard runs.count % 4 == 0 else { throw CocoaError(.coderReadCorrupt) }
        finished = try stride(from: 0, to: runs.count, by: 4).map { i in
            guard kinds.indices.contains(runs[i]), kinds[runs[i]].gpus > 0, runs[i + 3] >= 0,
                  let start = SlurmParser.date(runs[i + 1]), let end = SlurmParser.date(runs[i + 2]) else { throw CocoaError(.coderReadCorrupt) }
            let k = kinds[runs[i]]
            return SacctJob(id: "", user: k.user, account: k.account, partition: "", state: "", start: start, end: end,
                            elapsed: TimeInterval(runs[i + 3]), gpus: GPUCount(total: k.gpus, byType: k.types), name: "")
        }
    }
}

/// JobHistory をスパコンごとのファイルに残す場所。取り直せる記録なので、読み書きに失敗しても、全部を読み直すだけで済む。
public struct HistoryFolder: Sendable {
    let url: URL
    public init(url: URL) { self.url = url }

    private func file(_ id: UUID) -> URL { url.appendingPathComponent("\(id.uuidString).json") }

    func load(_ id: UUID) -> JobHistory? {
        guard let data = try? Data(contentsOf: file(id)), let h = try? JSONDecoder().decode(JobHistory.self, from: data),
              h.version == JobHistory.currentVersion else { return nil }
        return h
    }

    /// ほかの利用者の名前と使用時間が入るので、自分だけが読めるようにする。
    func save(_ history: JobHistory, for id: UUID) {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(history).write(to: file(id), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(id).path)
        } catch {
            NSLog("GPUTally: couldn't save job history: %@", error.localizedDescription)
            // 古い記録に継ぎ足しても正しい結果になるので、残っていてもよい。
        }
    }

    public func remove(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }

    /// 登録されていないスパコンの記録を消す。
    public func removeAll(except ids: Set<UUID>) {
        for f in (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [] {
            if let id = UUID(uuidString: f.deletingPathExtension().lastPathComponent), !ids.contains(id) { remove(id) }
        }
    }
}
