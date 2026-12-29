import Compression
import Foundation

/// リモートで実行するスクリプトと、その出力の切り分け方。
/// 読み取り系コマンドだけを使い、リモートには何も書き込まない。
public struct RemoteScript: Sendable {
    public let text: String
    /// 出力の目印。出力にはほかの利用者が決めたジョブ名も入るので、まねできないように毎回変える。
    let marker: String

    /// sacct の列の区切り。ジョブ名に改行や区切りを入れて偽の行を作れないように、これも毎回変える。
    /// コマンドの引数は、実行中はほかの利用者からも見える。先に見た値を使われないよう、2回の sacct で別の値にする。
    struct Delimiters { let mine: String, all: String }

    /// 推測できない文字列。
    static func token() -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<10).map { _ in letters.randomElement()! })
    }

    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// どんな引用符の中に置いても、シェルが特別扱いする文字が無いか。
    static func isPlain(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && s.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "_.-@+:/,%".unicodeScalars.contains($0))
        }
    }

    /// 端末に貼り付けてもらうコマンドに入れる1語。特別な文字があるときだけ引用符で囲む。
    public static func word(_ s: String) -> String {
        if s.hasPrefix("~/") { return "~/" + word(String(s.dropFirst(2))) }
        return isPlain(s) ? s : quote(s)
    }

    /// 全体の sacct にかける時間の上限（秒）。超えても自分の分は表示できるよう、ssh の制限時間より短くする。
    static let sharedTimeout = 60
    static let sreportTimeout = 30

    /// どこから読むか。前回までの記録に継ぎ足すときは、期間の初めより後になる。
    struct Reading {
        var mine: Date, all: Date
        /// 前回、account を使っていないスパコンだと確かめてある。
        var knownCluster = false
    }

    static func slurm(_ c: ClusterConfig, reading: Reading, period: (start: Date, end: Date?), now: Date = Date(),
                      limit: Int) -> (script: RemoteScript, delimiters: Delimiters) {
        let delimiters = Delimiters(mine: token(), all: token())
        func date(_ d: Date) -> String { "$(date -d @\(Int(d.timeIntervalSince1970)) +%Y-%m-%dT%H:%M:%S)" }
        let end = period.end.flatMap { $0 <= now ? date($0) : nil } ?? "now"
        // 自分の分（"$@" の条件）と全体の分（"${ALL[@]}" の条件）を続けて取得する。
        // 所属 account が見つからず、自分のジョブの account もすべて空欄なら、account を使っていない
        // スパコンとみなし、全体を全利用者とする。
        // squeue を sacct より先に実行する。逆だと、間に終わったジョブが
        // 「sacct では実行中、キューには無い」ように見えてしまう。
        let script = wrap(setup: c.setupCommand, limit: limit, body: """
        ME=$(id -un)
        \(myAccounts)
        \(privateData)
        SINCE=\(date(reading.mine)) && SINCE_ALL=\(date(reading.all)) || return 4
        ACCT=\(quote(c.accounts.joined(separator: ",")))
        set -- -u "$ME"
        if [ -n "$ACCT" ]; then set -- "$@" -A "$ACCT"; else ACCT=$(my_accounts | paste -sd, -); fi
        export SLURM_TIME_FORMAT=%s
        WHOLE=; ALL=()
        if [ -n "$ACCT" ]; then WHOLE=account; ALL=(-A "$ACCT")
        elif \(reading.knownCluster ? "true" : #"sacct -X -D -P -n -S "$SINCE" "$@" -o Account | awk 'NF { n = 1 } END { exit !(NR && !n) }'"#); then WHOLE=cluster
        fi
        # --foreground が無いと、timeout は別のプロセスグループに分かれ、全体の時間切れで一緒に止められない。
        LIMIT=; timeout --foreground 10 true 2>/dev/null && LIMIT="timeout --foreground"
        PRIVATE=$(private_data)
        run now date +%s
        run me echo "$ME"
        run whole echo "$WHOLE"
        run scope echo "$ACCT"
        run tres sacctmgr -n -P show tres format=Type,Name
        run private echo "$PRIVATE"
        run squeue squeue -h -r "$@" -o '%A|%T|%u'
        [ -z "$WHOLE" ] || run squeue_all squeue -h -r "${ALL[@]}" -o '%A|%T|%u'
        run sshare sshare -P -n -o Account,User,GrpTRESMins,GrpTRESRaw
        \(packed)
        run sacct$GZ $PACK sacct -X -D -P -n --delimiter=\(delimiters.mine) -S "$SINCE" "$@" -o \(SlurmParser.sacctFields)
        [ -z "$WHOLE" ] || run sacct_all$GZ $PACK ${LIMIT:+$LIMIT \(sharedTimeout)} sacct -X -D -P -n --delimiter=\(delimiters.all) -S "$SINCE_ALL" -a "${ALL[@]}" -o \(SlurmParser.sacctFields)
        # ほかの人のジョブが非公開か、公開かどうかを確かめられないスパコンだけ、合計を sreport から読む。
        DBD=$(echo "$PRIVATE" | sed -n 's/^dbd=//p')
        case "$ACCT,${DBD:-jobs}," in
          ,*) ;;
          *,jobs,*) run sreport ${LIMIT:+$LIMIT \(sreportTimeout)} sreport -n -P -t Seconds -T ALL cluster AccountUtilizationByUser Tree \
            Accounts="$ACCT" Start="\(date(period.start))" End="\(end)" format=Accounts,Login,TresName,Used ;;
        esac
        """)
        return (script, delimiters)
    }

    /// ジョブの一覧は数十MBになることがあるので、圧縮して送る。ssh の圧縮だけでは、6割ほどまでしか縮まない。
    /// 名前の末尾の .gz が、圧縮してあることを示す。gzip が無いスパコンでは、そのまま送る。
    private static let packed = """
        packed() ( set -o pipefail; "$@" | gzip -c | base64 )
        PACK=; GZ=
        if command -v gzip >/dev/null && command -v base64 >/dev/null; then PACK=packed; GZ=.gz; fi
        """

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
    static func accounts(_ c: ClusterConfig, limit: Int) -> RemoteScript {
        let body = c.kind == .slurm
            ? "ME=$(id -un)\n\(myAccounts)\nrun accounts my_accounts"
            : "my_groups() { id -Gn | tr ' ' '\\n'; }\nrun accounts my_groups"
        return wrap(setup: c.setupCommand, limit: limit, body: body)
    }

    static func custom(_ c: ClusterConfig, limit: Int) -> RemoteScript {
        let group = c.accounts.first ?? ""
        // 引用符で囲んで埋め込むと、"{group}" と書かれたときに囲みが外れ、名前の中の $( ) が実行されてしまう。
        // 特別な文字がある名前は変数で渡す。変数の中身は、引用符の内でも外でもコマンドとして実行されない。
        let command = c.customCommand.replacingOccurrences(of: "{group}", with: isPlain(group) ? group : "\"$GPUTALLY_GROUP\"")
        return wrap(setup: c.setupCommand, limit: limit, body: """
        GPUTALLY_GROUP=\(quote(group))
        custom() {
        \(command)
        }
        run custom custom
        """)
    }

    /// 全体を関数にしてから呼ぶ。標準入力で渡したスクリプトを、
    /// 途中のコマンドが読み取ってしまうのを防ぐため。
    /// limit 秒を過ぎたら、実行中のコマンドごと止める。手元の ssh を終了しても、スパコン側のコマンドは止まらない。
    private static func wrap(setup: String, limit: Int, body: String) -> RemoteScript {
        let marker = "@@GPUTALLY-\(token())@@"
        return RemoteScript(text: """
        run() {
          _name=$1; shift
          printf '\\n\(marker) begin %s\\n' "$_name"; printf '\\n\(marker) begin %s\\n' "${_name%.gz}" >&2
          "$@"; _rc=$?
          printf '\\n\(marker) end %s %d\\n' "$_name" "$_rc"
          printf '\\n\(marker) end %s %d\\n' "${_name%.gz}" "$_rc" >&2
        }
        main() {
        export LC_ALL=C
        \(setup.isEmpty ? ":" : setup)
        \(body)
        }
        # プロセスグループを分け、中で動いているコマンドもまとめて止められるようにする。
        set -m
        main </dev/null &
        _main=$!
        ( sleep \(limit); kill -TERM -- -$_main; sleep 5; kill -KILL -- -$_main ) </dev/null >/dev/null 2>&1 &
        _timer=$!
        wait $_main
        _rc=$?
        case $_rc in 143|137) printf '\\n\(marker) timeout\\n' ;; *) kill -TERM -- -$_timer 2>/dev/null ;; esac
        exit $_rc

        """, marker: marker)
    }

    public struct Section: Equatable, Sendable {
        public var text = ""
        public var status: Int?
        /// 時間切れで止めたときの終了コード（timeout コマンドと同じ値）。
        static let timedOut = 124
        /// 全体の制限時間を過ぎたことを示す区間の名前。
        static let timeout = "timeout"
    }

    /// ログイン時のメッセージなど、目印の外側にある行は捨てる。
    func sections(_ output: String) throws -> [String: Section] {
        var result: [String: Section] = [:]
        var current: (name: String, start: String.Index)?
        for line in output.utf8.split(separator: UInt8(ascii: "\n")) where line.starts(with: marker.utf8) {
            let f = Substring(line.dropFirst(marker.utf8.count)).split(separator: " ")
            func close(_ status: Int?) {
                guard let c = current else { return }
                result[c.name] = Section(text: String(output[c.start..<line.startIndex]), status: status)
                current = nil
            }
            if f.count == 2, f[0] == "begin" {
                current = (String(f[1]), line.endIndex)
                result[current!.name] = Section()
            } else if f.count == 3, f[0] == "end", current?.name == String(f[1]) {
                close(Int(f[2]))
            } else if f == [Substring(Section.timeout)] {
                close(Section.timedOut)
                result[Section.timeout] = Section(status: Section.timedOut)
            }
        }
        for (name, s) in result where name.hasSuffix(".gz") {
            result[name] = nil
            // 途中で失敗したものは、圧縮も途中で終わっている。
            let text = s.status == 0 ? try Self.unpack(s.text) : ""
            result[String(name.dropLast(3))] = Section(text: text ?? "", status: text == nil ? nil : s.status)
        }
        return result
    }

    /// 展開した後の大きさの上限（バイト）。小さなデータが展開すると巨大になることもあるので、展開しながら確かめる。
    static let unpackedLimit = 256 << 20

    /// base64 で送られた gzip を展開する。壊れているか、途中で切れていれば nil。
    static func unpack(_ base64: String, limit: Int = unpackedLimit) throws -> String? {
        // 先頭の10バイトは固定の見出し、末尾の8バイトは検査用の値と元の大きさ。
        guard let packed = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), packed.count >= 18,
              packed.prefix(4).elementsEqual([0x1f, 0x8b, 8, 0]) else { return nil }
        var rest = packed.dropFirst(10).dropLast(8), text = Data()
        guard let filter = try? InputFilter(.decompress, using: .zlib, readingFrom: { (n: Int) -> Data? in
            defer { rest = rest.dropFirst(n) }
            return Data(rest.prefix(n))
        }) else { return nil }
        while let chunk = try? filter.readData(ofLength: 1 << 16), !chunk.isEmpty {
            guard text.count + chunk.count <= limit else { throw FetchError.tooMuchOutput }
            text.append(chunk)
        }
        let size = packed.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        return text.count == size ? String(decoding: text, as: UTF8.self) : nil
    }
}
