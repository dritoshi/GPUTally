import Foundation

/// リモートで実行するスクリプトの組み立てと、出力の切り分け。
/// 読み取り系コマンドだけを使い、リモートには何も書き込まない。
public enum RemoteScript {
    static let marker = "@@GPUTALLY@@"

    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// 全体の sacct にかける時間の上限（秒）。超えても自分の分は表示できるよう、ssh の制限時間より短くする。
    static let sharedTimeout = 60
    static let sreportTimeout = 30

    public static func slurm(_ c: ClusterConfig, queryStart: Date, period: (start: Date, end: Date?), now: Date = Date()) -> String {
        func date(_ d: Date) -> String { "$(date -d @\(Int(d.timeIntervalSince1970)) +%Y-%m-%dT%H:%M:%S)" }
        let end = period.end.flatMap { $0 <= now ? date($0) : nil } ?? "now"
        // 自分の分（"$@" の条件）と全体の分（"${ALL[@]}" の条件）を続けて取得する。
        // 所属 account が見つからず、自分のジョブの account もすべて空欄なら、account を使っていない
        // スパコンとみなし、全体を全利用者とする。
        // squeue を sacct より先に実行する。逆だと、間に終わったジョブが
        // 「sacct では実行中、キューには無い」ように見えてしまう。
        return wrap(setup: c.setupCommand, body: """
        ME=$(id -un)
        \(myAccounts)
        \(privateData)
        SINCE=\(date(queryStart)) || return 4
        ACCT=\(quote(c.accounts.joined(separator: ",")))
        set -- -u "$ME"
        if [ -n "$ACCT" ]; then set -- "$@" -A "$ACCT"; else ACCT=$(my_accounts | paste -sd, -); fi
        export SLURM_TIME_FORMAT=%s
        WHOLE=; ALL=()
        if [ -n "$ACCT" ]; then WHOLE=account; ALL=(-A "$ACCT")
        elif sacct -X -D -P -n -S "$SINCE" "$@" -o Account | awk 'NF { n = 1 } END { exit !(NR && !n) }'; then WHOLE=cluster
        fi
        LIMIT=; command -v timeout >/dev/null && LIMIT=timeout
        PRIVATE=$(private_data)
        run now date +%s
        run me echo "$ME"
        run whole echo "$WHOLE"
        run tres sacctmgr -n -P show tres format=Type,Name
        run private echo "$PRIVATE"
        run squeue squeue -h -r "$@" -o '%A|%T|%u'
        [ -z "$WHOLE" ] || run squeue_all squeue -h -r "${ALL[@]}" -o '%A|%T|%u'
        run sshare sshare -P -n -o Account,User,GrpTRESMins,GrpTRESRaw
        run sacct sacct -X -D -P -n -S "$SINCE" "$@" -o \(SlurmParser.sacctFields)
        [ -z "$WHOLE" ] || run sacct_all ${LIMIT:+$LIMIT \(sharedTimeout)} sacct -X -D -P -n -S "$SINCE" -a "${ALL[@]}" -o \(SlurmParser.sacctFields)
        # ほかの人のジョブが非公開のスパコンだけ、合計を sreport から読む。
        case "$ACCT,$(echo "$PRIVATE" | sed -n 's/^dbd=//p')," in
          ,*) ;;
          *,jobs,*) run sreport ${LIMIT:+$LIMIT \(sreportTimeout)} sreport -n -P -t Seconds -T ALL cluster AccountUtilizationByUser Tree \
            Accounts="$ACCT" Start="\(date(period.start))" End="\(end)" format=Accounts,Login,TresName,Used ;;
        esac
        """)
    }

    /// 前半に slurm.conf、「SlurmDBD configuration」の後に slurmdbd の設定が出る。
    /// ほかの設定は手元に送らず、PrivateData の行だけを取り出す。
    private static let privateData = """
        private_data() {
          sacctmgr show config | awk -F ' *= *' '/^SlurmDBD configuration/ { d = 1 } /^PrivateData/ { print (d ? "dbd=" : "ctld=") $2 }'
        }
        """

    /// 自分が所属する account。sacctmgr で見せていないスパコンでは sshare から読む。
    private static let myAccounts = """
        my_accounts() {
          command -v sacctmgr >/dev/null || command -v sshare >/dev/null || { echo "sacctmgr: command not found" >&2; return 127; }
          _a=$(sacctmgr -n -P show assoc where user="$ME" format=Account | sed '/^$/d' | sort -u)
          [ -n "$_a" ] || _a=$(sshare -U -u "$ME" -n -P -o Account | sed 's/^ *//; /^$/d' | sort -u)
          [ -z "$_a" ] || printf '%s\\n' "$_a"
        }
        """

    /// 設定画面で選べる名前を1行に1つずつ出す。Slurm 以外では、所属する Unix グループを候補にする。
    public static func accounts(_ c: ClusterConfig) -> String {
        let body = c.kind == .slurm
            ? "ME=$(id -un)\n\(myAccounts)\nrun accounts my_accounts"
            : "my_groups() { id -Gn | tr ' ' '\\n'; }\nrun accounts my_groups"
        return wrap(setup: c.setupCommand, body: body)
    }

    public static func custom(_ c: ClusterConfig) -> String {
        let group = c.accounts.first ?? ""
        let command = c.customCommand.replacingOccurrences(of: "{group}", with: quote(group))
        return wrap(setup: c.setupCommand, body: "custom() {\n\(command)\n}\nrun custom custom")
    }

    /// 全体を関数にしてから呼ぶ。標準入力で渡したスクリプトを、
    /// 途中のコマンドが読み取ってしまうのを防ぐため。
    private static func wrap(setup: String, body: String) -> String {
        """
        run() {
          _name=$1; shift
          printf '\\n\(marker) begin %s\\n' "$_name"; printf '\\n\(marker) begin %s\\n' "$_name" >&2
          "$@"; _rc=$?
          printf '\\n\(marker) end %s %d\\n' "$_name" "$_rc"
          printf '\\n\(marker) end %s %d\\n' "$_name" "$_rc" >&2
        }
        main() {
        export LC_ALL=C
        \(setup.isEmpty ? ":" : setup)
        \(body)
        }
        main </dev/null
        exit $?

        """
    }

    public struct Section: Equatable, Sendable {
        public var text = ""
        public var status: Int?
    }

    /// ログイン時のメッセージなど、目印の外側にある行は捨てる。
    public static func sections(_ output: String) -> [String: Section] {
        var result: [String: Section] = [:]
        var current: String?
        var lines: [Substring] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix(marker) else {
                if current != nil { lines.append(line) }
                continue
            }
            let f = line.dropFirst(marker.count).split(separator: " ")
            if f.count == 2, f[0] == "begin" {
                current = String(f[1]); lines = []
                result[current!] = Section()
            } else if f.count == 3, f[0] == "end", let name = current, name == f[1] {
                result[name] = Section(text: lines.joined(separator: "\n"), status: Int(f[2]))
                current = nil
            }
        }
        return result
    }
}
