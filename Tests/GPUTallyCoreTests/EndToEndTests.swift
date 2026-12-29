import Foundation
import Network
import Testing
@testable import GPUTallyCore

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")

private func fetcher(timeout: Int = 60, outputLimit: Int = 256 << 20) -> Fetcher {
    Fetcher(ssh: SSHClient(executable: fixtures.appendingPathComponent("fake-ssh").path, timeout: timeout, outputLimit: outputLimit))
}

/// 本物の ssh の代わりに手元の bash でスクリプトを実行し、取得から集計までを通す。
@Suite struct EndToEndTests {
    @Test func slurm() async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "ok"))
        let r = try #require(s.slurm)
        #expect(r.user == NSUserName() && r.visibility == .visible && r.note == nil)
        // 自分だけの集計と、全体の内訳にある自分の行が一致する
        #expect(r.mine.byUser.map(\.name) == [r.user] && r.all.byUser.count == 8)
        #expect(r.mine.totalGPUHours > 0 && r.others.totalGPUHours > 0)
        #expect(!r.others.byUser.contains { $0.name == r.user })
        #expect(r.mine.running.map(\.id) == ["900001"] && r.all.running.map(\.id) == ["900001", "900002"])
        #expect(r.mine.runningGPUs == 4 && r.all.runningGPUs == 5)
        #expect(r.mine.pendingJobs == 1 && r.all.pendingJobs == 3)
        #expect(r.limits == [SlurmLimit(account: "lab-a", user: "", usedGPUHours: 2850, limitGPUHours: 5000)])
        #expect(Set(r.all.byGPUType.map(\.name)) == ["a100", "h100"])
        #expect(s.warnings == [])
    }

    /// ほかの人のジョブが見えない理由を取り違えない。自分の分はどの場合も同じように取れる。
    @Test(arguments: [("private", SlurmReport.Visibility.hidden), ("coordinator", .partial), ("solo", .visible),
                      ("noconfig", .unknown), ("sharedslow", .unavailable), ("noaccounts", .unavailable)])
    func visibility(host: String, expected: SlurmReport.Visibility) async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: host))
        let r = try #require(s.slurm)
        #expect(r.visibility == expected)
        #expect(r.mine.runningGPUs == 4 && r.mine.totalGPUHours > 0)
        #expect((r.others.totalGPUHours > 0) == (host == "coordinator"))
        #expect(r.showsAll == ["coordinator", "solo"].contains(host))
        #expect((r.note == nil) == (expected == .unavailable))
        #expect(s.warnings.count == (expected == .unavailable ? 1 : 0))
        if host == "sharedslow" { #expect(s.warnings[0].contains("60秒")) }
    }

    /// ジョブが非公開でも、課題全体の合計は sreport から出す。
    @Test func hiddenJobsUseHourlyTotal() async throws {
        let c = ClusterConfig(sshHost: "private", scope: .account, limitGPUHours: 100_000)
        let s = try await fetcher().fetch(c)
        let r = try #require(s.slurm), h = try #require(r.hourly)
        // 同じ履歴を公開しているスパコンの値と比べる。違うのは、直前の正時より後の実行中ジョブ（自分4GPU、ほか1GPU）だけ
        let open = try #require(try await fetcher().fetch(ClusterConfig(sshHost: "ok")).slurm)
        #expect((-0.01...4.01).contains(open.mine.totalGPUHours - h.mine))
        #expect((-0.01...1.01).contains(open.others.totalGPUHours - h.others))
        // 全体は「自分の最新の値 + ほかの人」なので、自分より小さくならない
        #expect(r.othersTotal == h.others && r.wholeTotal == r.mine.totalGPUHours + h.others)
        #expect(c.quota(for: s)?.used == r.wholeTotal)
        #expect(r.others.totalGPUHours == 0 && !r.showsAll)
        #expect(r.note?.contains("sreport") == true && s.warnings == [])
    }

    /// 合計も非公開、または sreport が失敗するなら、自分の分を全体と偽らない。
    @Test(arguments: ["privateusage", "noreport"])
    func hiddenTotal(host: String) async throws {
        let c = ClusterConfig(sshHost: host, scope: .account, limitGPUHours: 100_000)
        let s = try await fetcher().fetch(c)
        let r = try #require(s.slurm)
        #expect(r.visibility == .hidden && r.hourly == nil && r.wholeTotal == nil && c.quota(for: s) == nil)
        #expect(r.note?.contains("集計できません") == true && r.mine.totalGPUHours > 0)
    }

    /// 公開かどうかを確かめられず、ほかの人のジョブも見えないなら、sreport の合計を使う。それも無ければ不明とする。
    @Test func unknownVisibility() async throws {
        let c = ClusterConfig(sshHost: "noconfig", scope: .account)
        let r = try #require(try await fetcher().fetch(c).slurm), h = try #require(r.hourly)
        #expect(h.others > 0 && r.wholeTotal == r.mine.totalGPUHours + h.others && r.runningGPUs(for: .account) == nil)
        let none = try #require(try await fetcher().fetch(ClusterConfig(sshHost: "noconfigreport")).slurm)
        #expect(none.visibility == .unknown && none.wholeTotal == nil && none.note?.contains("不明") == true)
    }

    /// ほかの利用者がジョブ名に何を入れても、数字や名前は変わらない。
    @Test func jobNamesCannotForge() async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "evil")), ok = try await fetcher().fetch(ClusterConfig(sshHost: "ok"))
        let r = try #require(s.slurm), open = try #require(ok.slurm)
        #expect(r.user == NSUserName() && s.warnings == [] && r.all.runningGPUs == 5)
        #expect(r.all.byUser.map(\.name) == open.all.byUser.map(\.name))
        #expect(abs(r.all.totalGPUHours - open.all.totalGPUHours) < 0.05)
    }

    /// 目印と区切りは、取得のたびに、しかも sacct ごとに変わる。
    @Test func tokensDiffer() {
        let c = ClusterConfig(sshHost: "ok"), period = (at(2026, 4, 1), nil as Date?)
        let a = RemoteScript.slurm(c, reading: .init(mine: Date(), all: Date()), period: period, limit: 1), b = RemoteScript.slurm(c, reading: .init(mine: Date(), all: Date()), period: period, limit: 1)
        #expect(Set([a.script.marker, b.script.marker, a.delimiters.mine, a.delimiters.all, b.delimiters.mine, b.delimiters.all]).count == 6)
    }

    /// 応答しないコマンドがあっても、それまでに取れた自分の分は表示する。
    @Test func hangingCommandKeepsMine() async throws {
        let id = "lab-\(Int.random(in: 100_000...999_999))"
        let c = ClusterConfig(sshHost: "hang", accounts: ["lab-a", id])
        let s: UsageSnapshot
        // 遅い Mac では自分の分も短い制限時間に間に合わないことがあるので、そのときだけ長くしてやり直す。
        do { s = try await fetcher(timeout: 28).fetch(c) } catch FetchError.remote(let m) where m.contains("制限時間") { s = try await fetcher(timeout: 70).fetch(c) }
        #expect(s.slurm?.visibility == .unavailable && s.slurm!.mine.totalGPUHours > 0 && s.slurm?.wholeTotal == nil)
        #expect(s.warnings.count == 1 && s.warnings[0].contains("制限時間"))
        #expect(try await SSHClient.run("/usr/bin/pgrep", ["-f", id], input: "", timeout: 30).stdout == "")
    }

    /// 時間切れになったら、スパコン側で動いているコマンドを、中で起動したものまで止める。
    @Test(arguments: [("", "sleep ID | cat"), ("sleep ID", "echo 1"), ("trap '' TERM", "sleep ID; sleep ID")])
    func hangingCommandIsStopped(setup: String, command: String) async throws {
        let id = "31.\(Int.random(in: 100_000...999_999))"
        func fill(_ s: String) -> String { s.replacingOccurrences(of: "ID", with: id) }
        let c = ClusterConfig(sshHost: "ok", kind: .custom, setupCommand: fill(setup), customCommand: fill(command), customPattern: "(?<used>.)")
        do { _ = try await fetcher(timeout: 22).fetch(c); Issue.record("止まらなかった") } catch FetchError.remote(let m) { #expect(m.contains("制限時間")) }
        #expect(try await SSHClient.run("/usr/bin/pgrep", ["-f", "sleep \(id)"], input: "", timeout: 30).stdout == "")
    }

    /// 圧縮し、転送を止め、共有元にならない。相手の名前は、必ず指定の終わり（--）の後に置く。
    @Test func sshOptions() async throws {
        let args = try await SSHClient(executable: "/bin/echo").run(host: "host", script: "").stdout
        for option in [" -C ", " -a -x ", "ControlMaster=no", "ClearAllForwardings=yes"] { #expect(args.contains(option)) }
        #expect(args.hasSuffix("-- host bash -l -s\n"))
        #expect(await fetcher().ssh.loginScript(host: "ok").contains(" -fNMC "))
    }

    @Test func floodIsCut() async {
        let started = Date()
        do { _ = try await fetcher(outputLimit: 1 << 20).fetch(ClusterConfig(sshHost: "flood")); Issue.record("打ち切らなかった") } catch {
            #expect(error.localizedDescription.contains("多すぎる") && Date().timeIntervalSince(started) < 40)
        }
    }

    /// 取り消したら、時間切れを待たずに ssh も終わる。
    @Test func cancelStopsCommand() async throws {
        let started = Date()
        let task = Task { try await fetcher().fetch(ClusterConfig(sshHost: "slow")) }
        try await Task.sleep(for: .seconds(1))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 40)
    }

    @Test(arguments: ["inf", "nan", "1e300", "99999999999999999", "-5", "x"])
    func brokenClock(value: String) async {
        do { _ = try await fetcher().fetch(ClusterConfig(sshHost: "clock-\(value)")); Issue.record("\(value)") } catch {
            #expect(error.localizedDescription.contains("現在時刻"))
        }
    }

    /// わからないことを、0や空欄で済ませない。
    @Test func unknownsAreShown() async throws {
        await #expect(throws: FetchError.self) { try await fetcher().fetch(ClusterConfig(sshHost: "nogpu")) }
        #expect(try await fetcher().fetch(ClusterConfig(sshHost: "maybegpu")).warnings.contains { $0.contains("記録しているか") })
        let share = try await fetcher().fetch(ClusterConfig(sshHost: "noshare"))
        #expect(share.warnings.count == 1 && share.warnings[0].contains("sshare") && share.slurm?.limits == [])
        let queue = try await fetcher().fetch(ClusterConfig(sshHost: "noqueue"))
        #expect(queue.slurm?.mine.pendingJobs == nil && queue.slurm?.all.pendingJobs == nil && queue.warnings.count == 1)
    }

    /// account を使っていないスパコンでは、全利用者を全体とする。
    @Test func clusterWithoutAccounts() async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "noacct"))
        let r = try #require(s.slurm)
        let open = try #require(try await fetcher().fetch(ClusterConfig(sshHost: "ok")).slurm)
        #expect(r.whole == .cluster && open.whole == .account && r.visibility == .visible && s.warnings == [])
        // 同じ履歴なので、account で絞った場合と同じ合計になる（実行中の5GPUが数秒進む分だけ違う）
        #expect(abs(r.all.totalGPUHours - open.all.totalGPUHours) < 0.05 && r.all.byUser.count == 8)
        #expect(r.all.runningGPUs == 5 && r.all.pendingJobs == 3 && r.mine.pendingJobs == 1)
    }

    /// 非公開なら自分の分だけにして、理由を出す。
    @Test func clusterWithoutAccountsHidden() async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "noacctprivate"))
        let r = try #require(s.slurm)
        #expect(r.whole == .cluster && r.visibility == .hidden && r.wholeTotal == nil && r.mine.totalGPUHours > 0)
        #expect(r.note?.contains("クラスタ全体は集計できません") == true && s.warnings == [])
    }

    /// account の名前が付いたジョブがあるなら、所属を取得できないだけなので、全利用者を集計しない。
    @Test func missingAccountsAreNotCluster() async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "noaccounts"))
        #expect(s.slurm?.whole == .account && s.slurm?.wholeTotal == nil && s.warnings.first?.contains("accountを入力") == true)
    }

    /// ジョブを公開しているスパコンでは sreport を実行しない。
    @Test func sreportOnlyWhenHidden() async throws {
        func sections(_ host: String) async throws -> [String: RemoteScript.Section] {
            let c = ClusterConfig(sshHost: host)
            let script = RemoteScript.slurm(c, reading: .init(mine: at(2026, 4, 1), all: at(2026, 4, 1)), period: (at(2026, 4, 1), at(2026, 6, 1)), now: at(2026, 12, 29), limit: 60).script
            return try script.sections(try await fetcher().ssh.run(host: host, script: script.text).stdout)
        }
        #expect(try await sections("ok")["sreport"] == nil)
        #expect(try await sections("hiddenqueue")["sreport"] == nil)
        // 終わった期間は、終了日で締めた値になる
        let closed = try #require(try await sections("private")["sreport"])
        let total = try #require(SlurmParser.sreport(closed.text, me: [NSUserName()]))
        let whole = try #require(try await fetcher().fetch(ClusterConfig(sshHost: "private")).slurm?.hourly)
        #expect(closed.status == 0 && total.all > 0 && total.all < whole.all)
    }

    /// squeue だけが非公開なら、ほかの人の実行中ジョブを「記録漏れ」として捨てない。
    @Test func hiddenQueueKeepsRunningJobs() async throws {
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "hiddenqueue"))
        #expect(s.slurm?.others.runningGPUs == 1)
        #expect(s.warnings.count == 1 && s.warnings[0].contains("待機中") && s.slurm?.mine.pendingJobs == 1 && s.slurm?.all.pendingJobs == nil)
    }

    @Test func narrowsToChosenAccount() async throws {
        let r = try #require(try await fetcher().fetch(ClusterConfig(sshHost: "ok", accounts: ["lab-b"])).slurm)
        #expect(r.mine.byAccount.map(\.name) == ["lab-b"] && r.all.byAccount.map(\.name) == ["lab-b"])
    }

    /// PrivateData 以外の設定（パスワードなど）は手元に送らない。
    @Test func sendsOnlyPrivateData() async throws {
        let c = ClusterConfig(sshHost: "private")
        let r = try await fetcher().ssh.run(host: c.sshHost, script: RemoteScript.slurm(c, reading: .init(mine: Date(), all: Date()), period: (Date(), nil), limit: 60).script.text)
        #expect(!r.stdout.contains("secret") && r.stdout.contains("dbd=accounts,jobs"))
    }

    /// 自分と全体を分ける前の版が保存した使用量は、読めないものとして扱う。
    @Test func oldCacheIsEmpty() throws {
        let old = #"{"fetchedAt":0,"periodStart":0,"warnings":[],"slurm":{"totalGPUHours":5}}"#
        #expect(try JSONDecoder().decode(UsageSnapshot.self, from: Data(old.utf8)).isEmpty)
    }

    @Test func accountNameIsNotExecuted() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gputally-\(UUID())").path
        _ = try await fetcher().fetch(ClusterConfig(sshHost: "ok", accounts: ["x'; touch \(file); '", "$(touch \(file))"]))
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    @Test func accountChoices() async throws {
        #expect(try await fetcher().accounts(ClusterConfig(sshHost: "ok")) == ["lab-a", "lab-b"])
        // sacctmgr に出ないときは sshare から読む。使用量の取得も同じ一覧を使う
        #expect(try await fetcher().accounts(ClusterConfig(sshHost: "noassoc")) == ["lab-b", "lab-c"])
        #expect(try await fetcher().fetch(ClusterConfig(sshHost: "noassoc")).slurm?.visibility == .visible)
        // Slurm 以外は、グループ名やコマンドが未入力でも取得できる
        let groups = try await fetcher().accounts(ClusterConfig(sshHost: "ok", kind: .custom))
        #expect(groups.contains("staff") && Set(groups).count == groups.count)
    }

    @Test func accountChoiceErrors() async {
        func message(_ host: String) async -> String {
            do { return "\(try await fetcher().accounts(ClusterConfig(sshHost: host)))" } catch { return error.localizedDescription }
        }
        #expect(await message("noaccounts").contains("直接入力"))
        #expect(await message("noslurm").contains("事前コマンド"))
        #expect(await message("denied").contains("Permission denied"))
        #expect(await message("-oProxyCommand=x").contains("使えない文字"))
    }

    @Test func customCommand() async throws {
        let c = ClusterConfig(sshHost: "ok", kind: .custom, accounts: ["g1"],
                              customCommand: "echo {group} 25 100", customPattern: #"^{group} (?<used>\d+) (?<limit>\d+)$"#)
        #expect(try await fetcher().fetch(c).custom?.remaining == 75)
    }

    /// 取得コマンドの中でどう囲んでも、グループ名はコマンドとして実行されない。ふつうの名前はどの囲み方でも使える。
    @Test(arguments: ["{group}", "\"{group}\"", "'{group}'", "\"x{group}\"", "$(echo {group})"])
    func groupNameIsNotExecuted(use: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gputally-\(UUID())").path
        func fetch(_ name: String) async throws -> CustomUsage? {
            try await fetcher().fetch(ClusterConfig(sshHost: "ok", kind: .custom, accounts: [name], customCommand: "echo \(use) 5; true",
                                                    customPattern: #" (?<used>\d+)$"#)).custom
        }
        for name in ["$(touch \(file))", "`touch \(file)`", "x'; touch \(file); '", "x\"; touch \(file); \"", "x; touch \(file)"] {
            #expect(try await fetch(name)?.used == 5)
            #expect(!FileManager.default.fileExists(atPath: file))
        }
        let plain = ClusterConfig(sshHost: "ok", kind: .custom, accounts: ["lab-1"], customCommand: "echo \(use)=5", customPattern: #"^x?{group}=(?<used>\d+)$"#)
        #expect(try await fetcher().fetch(plain).custom?.used == 5)
    }

    /// ジョブの一覧は圧縮して送る。gzip が無いスパコンでは、そのまま送り、結果は変わらない。
    @Test func jobsArePacked() async throws {
        let noGzip = #"command() { [ "$2" = gzip ] && return 1; builtin command "$@"; }"#
        var totals: [Double] = []
        for (setup, name) in [("", "sacct.gz"), (noGzip, "sacct")] {
            let c = ClusterConfig(sshHost: "ok", setupCommand: setup)
            let script = RemoteScript.slurm(c, reading: .init(mine: at(2026, 4, 1), all: at(2026, 4, 1)), period: (at(2026, 4, 1), nil), limit: 60).script
            let raw = try await fetcher().ssh.run(host: "ok", script: script.text).stdout
            #expect(raw.contains(" begin \(name)\n") && raw.contains(" begin \(name.replacingOccurrences(of: "sacct", with: "sacct_all"))\n"))
            totals.append(try #require(try await fetcher().fetch(c).slurm).all.totalGPUHours)
        }
        #expect(abs(totals[0] - totals[1]) < 0.05 && totals[0] > 0)
    }

    @Test func unpack() async throws {
        func pack(_ command: String) async throws -> String { try await SSHClient.run("/bin/bash", ["-c", "\(command) | gzip -c | base64"], input: "", timeout: 30, outputLimit: 4 << 20).stdout }
        let row = try await pack("printf '名前|1\\n'"), none = try await pack("true")
        #expect(try RemoteScript.unpack(row) == "名前|1\n")
        #expect(try RemoteScript.unpack(none) == "")
        // 1MB になるもの。途中で切れたら使わず、上限を超えたら打ち切る
        let zeros = try await pack("head -c 1048576 /dev/zero | tr '\\0' x")
        #expect(zeros.utf8.count < 5000)
        #expect(try RemoteScript.unpack(zeros)?.utf8.count == 1 << 20)
        for cut in ["", "abc", "あ", String(zeros.prefix(zeros.count / 2))] { #expect(try RemoteScript.unpack(cut) == nil) }
        #expect(throws: FetchError.self) { try RemoteScript.unpack(zeros, limit: 1 << 19) }
    }

    /// 大きな入力と出力が同時に流れても、詰まらず、欠けない。
    @Test func largeInputAndOutput() async throws {
        let text = String(repeating: "0123456789abcde\n", count: 1 << 17)
        let r = try await SSHClient.run("/bin/sh", ["-c", "tee /dev/stderr"], input: text, timeout: 60, outputLimit: 4 << 20)
        #expect(r.stdout == text && r.stderr == text && r.status == 0)
        // 入力を読まずに終わる相手
        let quit = try await SSHClient.run("/bin/sh", ["-c", "echo done; exit 3"], input: text, timeout: 60)
        #expect(quit.stdout == "done\n" && quit.status == 3)
    }

    /// 共用のスレッドに空きが無いほど Mac が混んでいても、出力が空だったことにしない。
    @Test func busyMacKeepsOutput() async throws {
        let gate = DispatchSemaphore(value: 0), busy = 100
        for _ in 0..<busy { DispatchQueue.global(qos: .utility).async { gate.wait() } }
        defer { for _ in 0..<busy { gate.signal() } }
        try await Task.sleep(for: .seconds(1))
        #expect(try await SSHClient.run("/bin/echo", ["ok"], input: "", timeout: 30).stdout == "ok\n")
    }

    /// ControlPersist で残る接続が出力先を握っていても、取得を終えられる。
    @Test func lingeringMasterDoesNotBlock() async throws {
        let started = Date()
        let s = try await fetcher().fetch(ClusterConfig(sshHost: "persist"))
        #expect(s.slurm?.all.runningGPUs == 5)
        #expect(Date().timeIntervalSince(started) < 40)
    }

    @Test(arguments: [("ok", "接続しました"), ("denied", "接続できませんでした"), ("loggedin", "接続しました")])
    func loginScript(host: String, message: String) async throws {
        let script = await fetcher().ssh.loginScript(host: host)
        #expect(try await SSHClient.run("/bin/sh", ["-c", script], input: "", timeout: 30).stdout.contains(message))
    }

    @Test func errors() async {
        func error(_ host: String, timeout: Int = 60) async -> FetchError? {
            do { _ = try await fetcher(timeout: timeout).fetch(ClusterConfig(sshHost: host)); return nil }
            catch { return error as? FetchError }
        }
        if case .needsLogin = await error("denied") {} else { Issue.record("denied") }
        if case .hostKey(_, changed: false) = await error("newhost") {} else { Issue.record("newhost") }
        if case .unreachable = await error("down") {} else { Issue.record("down") }
        #expect(await error("slow", timeout: 1) == .timeout(1))
        if case .remote(let m) = await error("noslurm") { #expect(m.contains("事前コマンド")) } else { Issue.record("noslurm") }
    }
}

/// 本物の ssh が出したメッセージの分類。
@Suite struct ClassifyTests {
    @Test(arguments: [
        "ssh: Could not resolve hostname nonexistent.invalid: nodename nor servname provided, or not known",
        "ssh: connect to host 192.0.2.1 port 22: Operation timed out",
        "Connection timed out during banner exchange\nConnection to UNKNOWN port 65535 timed out",
    ])
    func unreachable(_ stderr: String) {
        if case .unreachable = SSHClient.classify(stderr) {} else { Issue.record("\(stderr)") }
    }

    /// ssh は CRLF と LF の行を混ぜて出す。原因の行だけを取り出せること。
    @Test func mixedLineEndings() async throws {
        let r = try await SSHClient.run("/usr/bin/printf", ["no such identity: /x: No such file\\r\\nu@h: Permission denied (publickey).\\r\\n"], input: "", timeout: 30)
        #expect(SSHClient.classify(r.stderr + r.stdout) == .needsLogin("u@h: Permission denied (publickey)."))
    }

    @Test func others() {
        if case .connection = SSHClient.classify("ssh: connect to host 127.0.0.1 port 59999: Connection refused") {} else { Issue.record("refused") }
        #expect(SSHClient.classify("@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\nHost key verification failed.\nu@h: Permission denied")
                == .hostKey("ホスト鍵が以前の記録と違います", changed: true))
        // ログイン時の案内文が先に出ても、拒否の行を拾う
        #expect(SSHClient.classify("Welcome to HPC\nu@h: Permission denied (publickey).") == .needsLogin("u@h: Permission denied (publickey)."))
    }
}

@Suite struct DiagnoserTests {
    private func run(_ host: String, _ reach: Reachability = .reachable) async -> [DiagnosisStep.Kind: DiagnosisStep.Status] {
        // 制限時間はアプリと同じ標準の値にする。短くすると、遅いマシンでは正常でも時間切れになる。
        let ssh = SSHClient(executable: fixtures.appendingPathComponent("fake-ssh").path)
        var last: [DiagnosisStep] = []
        for await s in Diagnoser(ssh: ssh, probe: { _ in reach }).run(ClusterConfig(sshHost: host)) { last = s }
        return Dictionary(uniqueKeysWithValues: last.map { ($0.kind, $0.status) })
    }

    @Test func passes() async {
        let r = await run("ok")
        for kind in [DiagnosisStep.Kind.config, .network, .login, .usage] { #expect(r[kind] == .ok, "\(kind)") }
    }

    @Test func stopsAtNetwork() async {
        let r = await run("down", .unreachable)
        #expect(r[.network] == .failed && r[.login] == .skipped && r[.usage] == .skipped)
    }

    @Test func stopsAtLogin() async {
        let r = await run("denied")
        #expect(r[.network] == .ok && r[.login] == .failed && r[.usage] == .skipped)
    }

    @Test func networkTargets() async {
        let ssh = SSHClient(executable: fixtures.appendingPathComponent("fake-ssh").path)
        #expect(await ssh.networkTarget(host: "ok") == NetworkTarget(host: "ok.example.org", port: 22, isJump: false))
        #expect(await ssh.networkTarget(host: "viajump") == NetworkTarget(host: "gate.example.org", port: 2222, isJump: true))
        #expect(await ssh.networkTarget(host: "viacommand") == nil)
    }

    /// 手元で待ち受けたポートと、閉じたポートに実際につないでみる。
    @Test func probesRealPorts() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { $0.cancel() }
        await withCheckedContinuation { cont in
            listener.stateUpdateHandler = { if case .ready = $0 { cont.resume() } }
            listener.start(queue: .global())
        }
        let port = Int(listener.port!.rawValue)
        #expect(await Reachability.probe(NetworkTarget(host: "127.0.0.1", port: port, isJump: false)) == .reachable)
        listener.cancel()
        #expect(await Reachability.probe(NetworkTarget(host: "127.0.0.1", port: 59999, isJump: false)) == .refused)
        #expect(await Reachability.probe(NetworkTarget(host: "nonexistent.invalid", port: 22, isJump: false), timeout: 3) == .unreachable)
    }
}
