import Foundation

public struct Fetcher: Sendable {
    public let ssh: SSHClient
    public let calendar: Calendar
    public static let dailyDays = 30

    public init(ssh: SSHClient = SSHClient(), calendar: Calendar = .current) {
        self.ssh = ssh; self.calendar = calendar
    }

    public func fetch(_ c: ClusterConfig, now: Date = Date()) async throws -> UsageSnapshot {
        if let e = c.validationError() { throw FetchError.config(e) }
        switch c.kind {
        case .slurm: return try await fetchSlurm(c, now: now)
        case .custom: return try await fetchCustom(c, now: now)
        }
    }

    /// 設定画面の一覧に出す、自分が所属する account（Slurm 以外ではグループ）。
    public func accounts(_ c: ClusterConfig) async throws -> [String] {
        if let e = c.hostError() { throw FetchError.config(e) }
        let r = try await ssh.run(host: c.sshHost, script: RemoteScript.accounts(c))
        let out = RemoteScript.sections(r.stdout), err = RemoteScript.sections(r.stderr)
        guard let s = out["accounts"], s.status == 0 else {
            throw FetchError.remote(Self.explain(section: "accounts", out: out, err: err, result: r))
        }
        var seen = Set<String>()
        let names = s.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        if names.isEmpty { throw FetchError.remote(
            String(localized: "所属先が見つかりませんでした。名前がわかれば直接入力してください。accountを使っていないスパコンなら、空のままで構いません")) }
        return names
    }

    private func fetchSlurm(_ c: ClusterConfig, now: Date) async throws -> UsageSnapshot {
        let period = c.period(now: now, calendar: calendar)
        let queryStart = Aggregator(calendar: calendar, now: now, periodStart: period.start,
                                    dailyDays: Self.dailyDays).queryStart
        let r = try await ssh.run(host: c.sshHost, script: RemoteScript.slurm(c, queryStart: queryStart, period: period, now: now))
        let out = RemoteScript.sections(r.stdout), err = RemoteScript.sections(r.stderr)

        guard let sacct = out["sacct"], sacct.status == 0 else {
            throw FetchError.remote(Self.explain(section: "sacct", out: out, err: err, result: r))
        }
        // 実行中ジョブの経過時間はクラスタ側の時計が基準なので、Mac の時計は使わない。
        guard let epoch = out["now"].flatMap({ TimeInterval($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
            throw FetchError.remote(String(localized: "クラスタの現在時刻を取得できませんでした"))
        }
        let clusterNow = Date(timeIntervalSince1970: epoch)
        let me = out["me"]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 名前がわからないと、自分のジョブをほかの人の分としても数えてしまう。
        guard !me.isEmpty else { throw FetchError.remote(String(localized: "スパコンでの自分のユーザー名を取得できませんでした")) }

        let own = SlurmParser.sacct(sacct.text)
        let myNames = Set(own.jobs.map(\.user)).union([me])
        let shared = out["sacct_all"].flatMap { $0.status == 0 ? SlurmParser.sacct($0.text) : nil }
        let othersJobs = shared?.jobs.filter { !myNames.contains($0.user) } ?? []

        func queue(_ name: String) -> [QueueEntry]? {
            out[name].flatMap { $0.status == 0 ? SlurmParser.squeue($0.text) : nil }
        }
        let privacy = out["private"]?.text ?? ""
        let myQueue = queue("squeue")
        // squeue がほかの人のジョブを隠すスパコンでは、キューに無くても実行中かもしれないので照合に使わない。
        let othersQueue = SlurmParser.hidesJobs(privacy, .ctld) == true
            ? nil : queue("squeue_all")?.filter { !myNames.contains($0.user) }

        // 終了日を過ぎた期間は、終了日で締める。
        let end = min(clusterNow, period.end ?? clusterNow)
        let agg = Aggregator(calendar: calendar, now: clusterNow, periodStart: period.start,
                             periodCutoff: end, dailyDays: Self.dailyDays)
        let mine = agg.aggregate(jobs: own.jobs, queue: myQueue)
        let others = agg.aggregate(jobs: othersJobs, queue: othersQueue)

        let visibility: SlurmReport.Visibility
        switch (shared == nil, SlurmParser.hidesJobs(privacy, .dbd), othersJobs.isEmpty) {
        case (true, _, _): visibility = .unavailable
        case (_, true, let none): visibility = none ? .hidden : .partial
        case (_, nil, true): visibility = .unknown
        default: visibility = .visible
        }
        let limits = out["sshare"].flatMap { $0.status == 0 ? SlurmParser.sshare($0.text) : nil } ?? []
        let hourly = visibility == .hidden
            ? out["sreport"].flatMap { $0.status == 0 ? SlurmParser.sreport($0.text, me: myNames) : nil } : nil
        let whole: SlurmReport.Whole = out["whole"]?.text.contains("cluster") == true ? .cluster : .account
        let report = SlurmReport(user: me, mine: mine.usage, others: others.usage, visibility: visibility,
                                 limits: limits, hourly: hourly, whole: whole)

        var warnings: [String] = []
        if shared == nil { warnings.append(Self.explainShared(whole, noJobs: own.jobs.isEmpty, out: out, err: err, result: r)) }
        let stale = mine.stale + others.stale
        if stale > 0 { warnings.append(String(localized: "終了時刻が記録されていないのにキューに無いジョブ \(stale) 件を集計から除きました")) }
        // account 全体の出力には自分の行も含まれるので、足さずに多いほうを出す。
        let unreadable = max(own.unreadable, shared?.unreadable ?? 0)
        if unreadable > 0 { warnings.append(String(localized: "sacctの \(unreadable) 行を読み取れず、集計に含めていません")) }
        if myQueue == nil {
            warnings.append(String(localized: "squeueを実行できず、待機中のジョブ数は不明です"))
        } else if report.showsAll, othersQueue == nil {
            warnings.append(String(localized: "ほかの人の待機中のジョブ数は取得できません。全体の待機中は自分の分だけです"))
        }
        if let tres = out["tres"], tres.status == 0, !SlurmParser.tracksGPU(tres.text) {
            warnings.append(String(localized: "このSlurmはGPUを使用量として記録していないため、GPU時間を計算できません"))
        }
        return UsageSnapshot(fetchedAt: Date(), periodStart: period.start, periodEnd: period.end,
                             slurm: report, warnings: warnings)
    }

    private func fetchCustom(_ c: ClusterConfig, now: Date) async throws -> UsageSnapshot {
        let r = try await ssh.run(host: c.sshHost, script: RemoteScript.custom(c))
        let out = RemoteScript.sections(r.stdout), err = RemoteScript.sections(r.stderr)
        guard let s = out["custom"], s.status == 0 else {
            throw FetchError.remote(Self.explain(section: "custom", out: out, err: err, result: r))
        }
        guard let usage = CustomParser.parse(s.text, pattern: c.customPattern,
                                             group: c.accounts.first ?? "", unit: c.customUnit) else {
            let head = s.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400)
            throw FetchError.remote(String(localized: "コマンドの出力が正規表現に一致しません。出力:\n\(head)"))
        }
        let period = c.period(now: now, calendar: calendar)
        return UsageSnapshot(fetchedAt: Date(), periodStart: period.start, periodEnd: period.end, custom: usage)
    }

    private static func explainShared(_ whole: SlurmReport.Whole, noJobs: Bool, out: [String: RemoteScript.Section], err: [String: RemoteScript.Section],
                                      result: CommandResult) -> String {
        guard let s = out["sacct_all"] else {
            // account を使っていないスパコンかどうかは、自分のジョブの account 欄で見分けている。
            if noJobs { return String(localized: "所属するaccountが見つからず、期間内に自分のジョブも無いため、全体は集計していません") }
            return String(localized: "所属するaccountを取得できないため、自分の分だけを表示しています。設定でaccountを入力してください")
        }
        if s.status == 124 {
            return String(localized: "\(whole.label)の取得に\(RemoteScript.sharedTimeout)秒以上かかったため、自分の分だけを表示しています。")
                + (whole == .account ? String(localized: "設定でaccountを絞ると取得できることがあります") : "")
        }
        return String(localized: "\(whole.label)を取得できないため、自分の分だけを表示しています。\n")
            + explain(section: "sacct_all", out: out, err: err, result: result)
    }

    private static func explain(section: String, out: [String: RemoteScript.Section],
                                err: [String: RemoteScript.Section], result: CommandResult) -> String {
        let name = ["custom": String(localized: "取得コマンド"), "accounts": String(localized: "Slurmのコマンド"), "sacct_all": "sacct"][section] ?? section
        let source = out[section] == nil ? result.stderr : (err[section]?.text ?? "")
        let detail = source.split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix(RemoteScript.marker) && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(3).joined(separator: "\n")
        if out[section]?.status == 127 {
            return String(localized: "\(name)が見つかりません。設定の「事前コマンド」で module load などを指定してください。\n\(detail)")
        }
        return String(localized: "\(name)が失敗しました。\n\(detail)")
    }
}
