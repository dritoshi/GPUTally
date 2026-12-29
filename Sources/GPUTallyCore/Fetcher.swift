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
        let reply = try await run(RemoteScript.accounts(c, limit: ssh.remoteLimit), on: c)
        guard let s = reply.out["accounts"], s.status == 0 else { throw FetchError.remote(reply.explain("accounts")) }
        var seen = Set<String>()
        let names = s.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        if names.isEmpty { throw FetchError.remote(
            String(localized: "所属先が見つかりませんでした。名前がわかれば直接入力してください。accountを使っていないスパコンなら、空のままで構いません")) }
        return names
    }

    /// スクリプトの出力を、コマンドごとに切り分けたもの。
    fileprivate struct Reply {
        let out: [String: RemoteScript.Section], err: [String: RemoteScript.Section]
        let result: CommandResult

        /// 成功したコマンドの出力。
        func text(_ name: String) -> String? { out[name].flatMap { $0.status == 0 ? $0.text : nil } }
    }

    private func run(_ script: RemoteScript, on c: ClusterConfig) async throws -> Reply {
        let r = try await ssh.run(host: c.sshHost, script: script.text)
        return Reply(out: try script.sections(r.stdout), err: try script.sections(r.stderr), result: r)
    }

    private func fetchSlurm(_ c: ClusterConfig, now: Date) async throws -> UsageSnapshot {
        let period = c.period(now: now, calendar: calendar)
        let queryStart = Aggregator(calendar: calendar, now: now, periodStart: period.start,
                                    dailyDays: Self.dailyDays).queryStart
        let (script, delimiters) = RemoteScript.slurm(c, queryStart: queryStart, period: period, now: now, limit: ssh.remoteLimit)
        let reply = try await run(script, on: c)

        guard let sacct = reply.text("sacct") else { throw FetchError.remote(reply.explain("sacct")) }
        // 実行中ジョブの経過時間はクラスタ側の時計が基準なので、Mac の時計は使わない。
        guard let clusterNow = reply.text("now").flatMap({ SlurmParser.epoch($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
            throw FetchError.remote(String(localized: "クラスタの現在時刻を取得できませんでした"))
        }
        let me = reply.text("me")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 名前がわからないと、自分のジョブをほかの人の分としても数えてしまう。
        guard !me.isEmpty else { throw FetchError.remote(String(localized: "スパコンでの自分のユーザー名を取得できませんでした")) }

        let own = SlurmParser.sacct(sacct, delimiter: delimiters.mine)
        let myNames = Set(own.jobs.map(\.user)).union([me])
        let shared = reply.text("sacct_all").map { SlurmParser.sacct($0, delimiter: delimiters.all) }
        let othersJobs = shared?.jobs.filter { !myNames.contains($0.user) } ?? []

        var warnings: [String] = []
        // GPU を記録していない Slurm では、使っていても0になる。使っていないことと区別する。
        if !(own.jobs + othersJobs).contains(where: { $0.gpus.total > 0 }) {
            switch reply.text("tres").flatMap(SlurmParser.tracksGPU) {
            case false?: throw FetchError.remote(String(localized: "このSlurmはGPUを使用量として記録していないため、GPU時間を計算できません"))
            case nil: warnings.append(String(localized: "このSlurmがGPUの使用量を記録しているかを確認できませんでした。記録していない場合も0と表示されます"))
            default: break
            }
        }

        let privacy = reply.out["private"]?.text ?? ""
        let myQueue = reply.text("squeue").map(SlurmParser.squeue)
        // squeue がほかの人のジョブを隠すスパコンでは、キューに無くても実行中かもしれないので照合に使わない。
        let othersQueue = SlurmParser.hidesJobs(privacy, .ctld) == true
            ? nil : reply.text("squeue_all").map(SlurmParser.squeue)?.filter { !myNames.contains($0.user) }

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
        let limits = reply.text("sshare").flatMap(SlurmParser.sshare)
        let hourly = visibility == .hidden || visibility == .unknown
            ? reply.text("sreport").flatMap { SlurmParser.sreport($0, me: myNames) } : nil
        let whole: SlurmReport.Whole = reply.out["whole"]?.text.contains("cluster") == true ? .cluster : .account
        let report = SlurmReport(user: me, mine: mine.usage, others: others.usage, visibility: visibility,
                                 limits: limits ?? [], hourly: hourly, whole: whole)

        if shared == nil { warnings.append(reply.explainShared(whole, noJobs: own.jobs.isEmpty)) }
        let stale = mine.stale + others.stale
        if stale > 0 { warnings.append(String(localized: "終了時刻が記録されていないのにキューに無いジョブ \(stale) 件を集計から除きました")) }
        // account 全体の出力には自分の行も含まれるので、足さずに多いほうを出す。
        let unreadable = max(own.unreadable, shared?.unreadable ?? 0)
        if unreadable > 0 { warnings.append(String(localized: "sacctの \(unreadable) 行を読み取れず、集計に含めていません")) }
        if myQueue == nil {
            warnings.append(String(localized: "squeueを実行できず、待機中のジョブ数は不明です"))
        } else if report.showsAll, othersQueue == nil {
            warnings.append(String(localized: "ほかの人の待機中のジョブを取得できないため、全体の待機中は不明です"))
        }
        if limits == nil { warnings.append(String(localized: "sshareで確認できないため、Slurmに設定された上限は不明です")) }
        return UsageSnapshot(fetchedAt: Date(), periodStart: period.start, periodEnd: period.end,
                             slurm: report, warnings: warnings)
    }

    private func fetchCustom(_ c: ClusterConfig, now: Date) async throws -> UsageSnapshot {
        let reply = try await run(RemoteScript.custom(c, limit: ssh.remoteLimit), on: c)
        guard let text = reply.text("custom") else { throw FetchError.remote(reply.explain("custom")) }
        guard let usage = CustomParser.parse(text, pattern: c.customPattern,
                                             group: c.accounts.first ?? "", unit: c.customUnit) else {
            let head = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400)
            throw FetchError.remote(String(localized: "コマンドの出力から数値を読み取れません。正規表現を確認してください。出力:\n\(head)"))
        }
        let period = c.period(now: now, calendar: calendar)
        return UsageSnapshot(fetchedAt: Date(), periodStart: period.start, periodEnd: period.end, custom: usage)
    }
}

/// 失敗の説明。
extension Fetcher.Reply {
    fileprivate func explainShared(_ whole: SlurmReport.Whole, noJobs: Bool) -> String {
        guard let s = out["sacct_all"] else {
            // account を使っていないスパコンかどうかは、自分のジョブの account 欄で見分けている。
            if noJobs { return String(localized: "所属するaccountが見つからず、期間内に自分のジョブも無いため、全体は集計していません") }
            return String(localized: "所属するaccountを取得できないため、自分の分だけを表示しています。設定でaccountを入力してください")
        }
        if s.status == RemoteScript.Section.timedOut {
            return String(localized: "\(whole.label)の取得が制限時間（\(RemoteScript.sharedTimeout)秒）内に終わらなかったため、自分の分だけを表示しています。")
                + (whole == .account ? String(localized: "設定でaccountを絞ると取得できることがあります") : "")
        }
        return String(localized: "\(whole.label)を取得できないため、自分の分だけを表示しています。\n") + explain("sacct_all")
    }

    fileprivate func explain(_ section: String) -> String {
        let name = ["custom": String(localized: "取得コマンド"), "accounts": String(localized: "Slurmのコマンド"), "sacct_all": "sacct"][section] ?? section
        if out[section]?.status == RemoteScript.Section.timedOut || out[section] == nil && out[RemoteScript.Section.timeout] != nil {
            return String(localized: "\(name)が制限時間内に終わりませんでした。スパコンが混んでいる可能性があります。")
        }
        let source = out[section] == nil ? result.stderr : (err[section]?.text ?? "")
        let detail = source.split(separator: "\n").map(String.init)
            .filter { !$0.contains("@@GPUTALLY-") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(3).joined(separator: "\n")
        if out[section]?.status == 127 {
            return String(localized: "\(name)が見つかりません。設定の「事前コマンド」で module load などを指定してください。\n\(detail)")
        }
        return String(localized: "\(name)が失敗しました。\n\(detail)")
    }
}
