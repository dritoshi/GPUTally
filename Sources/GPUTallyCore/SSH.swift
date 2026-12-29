import Foundation

public struct CommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
}

public enum FetchError: LocalizedError, Equatable, Sendable {
    case config(String)
    /// 名前解決や接続ができない。VPN が切れているときはたいていこれになる。
    case unreachable(String)
    /// 鍵、パスワード、ワンタイムパスワードなど、本人の認証が必要。
    case needsLogin(String)
    /// ホスト鍵が未登録、または以前と違う。
    case hostKey(String, changed: Bool)
    case connection(String)
    case timeout(Int)
    case remote(String)

    public var errorDescription: String? {
        switch self {
        case .config(let m), .unreachable(let m), .needsLogin(let m), .hostKey(let m, _), .connection(let m), .remote(let m):
            return m
        case .timeout(let s):
            return String(localized: "\(s)秒以内に応答がありませんでした")
        }
    }

    static var tooMuchOutput: FetchError { .remote(String(localized: "スパコンからの出力が多すぎるため、読み取りを中止しました")) }

    /// 本人が操作するまで、自動で再試行しても直らないもの。
    public var needsUser: Bool {
        switch self {
        case .needsLogin, .hostKey, .config: return true
        default: return false
        }
    }
}

/// `ssh -G` で得た、実際に使われる接続設定。
public struct ResolvedHost: Equatable, Sendable {
    public var hostname = ""
    public var port = 22
    public var user = ""
    public var proxyJump: String?
    public var proxyCommand: String?
    public var controlPath: String?
    public var identityAgent: String?
    public var identityFiles: [String] = []

    init(_ output: String) {
        for line in output.split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let value = String(line[line.index(after: space)...])
            let optional = value.lowercased() == "none" ? nil : value
            switch line[..<space].lowercased() {
            case "hostname": hostname = value
            case "port": port = Int(value) ?? 22
            case "user": user = value
            case "proxyjump": proxyJump = optional
            case "proxycommand": proxyCommand = optional
            case "controlpath": controlPath = optional
            case "identityagent": identityAgent = optional
            case "identityfile": identityFiles.append(value)
            default: break
            }
        }
    }
}

public struct NetworkTarget: Equatable, Sendable {
    public let host: String
    public let port: Int
    /// 踏み台を経由するときの、踏み台側の宛先か。
    public let isJump: Bool
}

public struct SSHClient: Sendable {
    public let executable: String
    public let timeout: Int
    /// 受け取る出力の上限（バイト）。壊れた、または悪意のあるスパコンが出力し続けても、メモリーを使い切らないようにする。
    public let outputLimit: Int
    private static let connectTimeout = 20

    /// GPUTALLY_SSH は、テスト用に ssh を差し替えるための環境変数。
    public init(executable: String = ProcessInfo.processInfo.environment["GPUTALLY_SSH"] ?? "/usr/bin/ssh",
                timeout: Int = 120, outputLimit: Int = 256 << 20) {
        self.executable = executable; self.timeout = timeout; self.outputLimit = outputLimit
    }

    /// スパコン側のスクリプトにかける時間の上限（秒）。手元より先に終わらせ、途中までの結果を受け取れるようにする。
    var remoteLimit: Int { max(timeout - Self.connectTimeout, 1) }

    public func resolve(host: String) async -> ResolvedHost? {
        guard let r = try? await Self.run(executable, ["-G", "--", host], input: "", timeout: 10), r.status == 0 else { return nil }
        return ResolvedHost(r.stdout)
    }

    /// ユーザーの ssh 設定に ControlPath があればそれを使い、無ければアプリ用の場所を使う。
    /// ソケットのパスには長さ制限があるため ~/.ssh に置く。
    public func controlOptions(host: String) async -> [String] {
        await resolve(host: host)?.controlPath != nil ? [] : ["-o", "ControlPath=~/.ssh/gputally-%C"]
    }

    /// Mac から最初につなぐ相手。踏み台があれば踏み台。ProxyCommand 経由なら判断できないので nil。
    public func networkTarget(host: String) async -> NetworkTarget? {
        guard let r = await resolve(host: host), !r.hostname.isEmpty else { return nil }
        guard let jump = r.proxyJump?.split(separator: ",").first.map(String.init) else {
            return r.proxyCommand == nil ? NetworkTarget(host: r.hostname, port: r.port, isJump: false) : nil
        }
        // user@host:port。踏み台の名前も ~/.ssh/config の別名のことがある。
        var name = jump.split(separator: "@").last.map(String.init) ?? jump
        var port: Int?
        if let colon = name.lastIndex(of: ":"), let p = Int(name[name.index(after: colon)...]) {
            port = p
            name = String(name[..<colon])
        }
        guard !name.hasPrefix("-"), let j = await resolve(host: name), !j.hostname.isEmpty else { return nil }
        return NetworkTarget(host: j.hostname, port: port ?? j.port, isJump: true)
    }

    /// 実際につなぐ相手。~/.ssh/config を読めなければ空。
    func address(host: String) async -> String {
        await resolve(host: host).map { "\($0.hostname):\($0.port)" } ?? ""
    }

    public func run(host: String, script: String) async throws -> CommandResult {
        let args = await controlOptions(host: host) + [
            "-T",
            "-a", "-x",  // 手元の ssh-agent と画面を、無人の間にスパコン側から使わせない
            "-C",
            "-o", "BatchMode=yes",  // パスワードを尋ねて止まらないようにする
            "-o", "ConnectTimeout=\(Self.connectTimeout)",
            // ログイン済みの接続は使うが、自分は共有元にならない。共有元になると、時間切れで終了したときに、
            // 相乗りしていたユーザーの端末まで切れる。
            "-o", "ControlMaster=no",
            "-o", "RemoteCommand=none",
            "-o", "ClearAllForwardings=yes",
            "--", host, "bash", "-l", "-s",
        ]
        let r = try await Self.run(executable, args, input: script, timeout: timeout, outputLimit: outputLimit)
        // 255 は ssh 自身の失敗。
        if r.status == 255 { throw Self.classify(r.stderr) }
        return r
    }

    /// 認証済みの接続（ControlMaster）が残っているか。ネットワークには出ない。
    public func hasSharedConnection(host: String) async -> Bool {
        let args = await controlOptions(host: host) + ["-O", "check", "--", host]
        return (try? await Self.run(executable, args, input: "", timeout: 10))?.status == 0
    }

    /// ログイン済みの接続を切る。ユーザー自身の ControlPath を使う接続は、端末でも使われているので触らない。
    public func closeSharedConnection(host: String) async {
        let options = await controlOptions(host: host)
        if !options.isEmpty { _ = try? await Self.run(executable, options + ["-O", "exit", "--", host], input: "", timeout: 5) }
    }

    /// パスワードやワンタイムパスワードを端末で入力してもらうためのスクリプト。
    /// 認証後の接続を裏に残し、アプリはそれを使い回す。すでに残っていれば、増やさずにそれを使う。
    /// ssh で圧縮するかどうかは、この接続を始めるときに決まる。
    public func loginScript(host: String) async -> String {
        let options = await controlOptions(host: host).map(RemoteScript.quote).joined(separator: " ")
        let ssh = RemoteScript.quote(executable), target = "-- " + RemoteScript.quote(host)
        func message(_ key: String.LocalizationValue) -> String { RemoteScript.quote(String(localized: key)) }
        return """
        #!/bin/sh
        echo \(message("GPUTally: スパコンに接続します"))
        if \(ssh) \(options) -O check \(target) 2>/dev/null ||
          \(ssh) -fNMC \(options) -o ClearAllForwardings=yes -o ServerAliveInterval=60 \(target); then
          echo \(message("接続しました。このウインドウは閉じて構いません。"))
        else
          echo \(message("接続できませんでした。"))
        fi

        """
    }

    static func classify(_ stderr: String) -> FetchError {
        let lines = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        /// 合図になった行をそのまま説明に使う。
        func line(_ signs: [String]) -> String? {
            lines.first { l in signs.contains { l.localizedCaseInsensitiveContains($0) } }
        }
        if stderr.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return .hostKey(String(localized: "ホスト鍵が以前の記録と違います"), changed: true)
        }
        if let m = line(["host key is known for", "Host key verification failed"]) { return .hostKey(m, changed: false) }
        if let m = line(["Permission denied", "Too many authentication failures", "No supported authentication methods"]) {
            return .needsLogin(m)
        }
        if let m = line(["Could not resolve hostname", "timed out", "No route to host", "Network is unreachable",
                         "Network is down", "Host is down"]) {
            return .unreachable(m)
        }
        return .connection(lines.last ?? String(localized: "sshが理由を示さずに終了しました"))
    }

    /// 呼び出し元の Task が取り消されたら、コマンドも終了する。
    static func run(_ path: String, _ args: [String], input: String, timeout: Int, outputLimit: Int = 1 << 20,
                    environment: [String: String]? = nil) async throws -> CommandResult {
        let child = Child()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                // 終わるまで待つので、共用のスレッドは使わない。空きが無いと、いつまでも始まらない。
                Thread.detachNewThread {
                    cont.resume(with: Result {
                        try runBlocking(child, path, args, input: input, timeout: timeout, outputLimit: outputLimit, environment: environment)
                    })
                }
            }
        } onCancel: { child.stop(.cancelled) }
    }

    /// 起動したコマンド。別のスレッドから止められる。
    private final class Child: @unchecked Sendable {
        enum Reason { case cancelled, timedOut, tooMuchOutput }
        private let lock = NSLock()
        private let process = Process()
        private var started = false
        private var reason: Reason?

        /// 止めた理由。自分で終わったなら nil。
        var stopped: Reason? { lock.withLock { reason } }

        func start(_ configure: (Process) -> Void) throws {
            try lock.withLock {
                if reason != nil { return }
                configure(process)
                try process.run()
                started = true
            }
        }

        func stop(_ why: Reason) {
            lock.withLock {
                if reason == nil { reason = why }
                if started, process.isRunning { process.terminate() }
            }
        }

        var status: Int32 { process.terminationStatus }
    }

    /// コマンドの出力先につないだパイプ。読める分だけを読み、続きを待たない。
    private final class Output {
        private let file: FileHandle
        private var data = Data()
        /// 書き込む側がすべて閉じるまで true。
        private(set) var isOpen = true

        init(_ pipe: Pipe) {
            file = pipe.fileHandleForReading
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        }

        var descriptor: Int32 { file.fileDescriptor }

        /// いまパイプにある分をすべて読む。limit を超えたら捨てて false を返す。
        func read(limit: Int) -> Bool {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while isOpen {
                let n = Darwin.read(descriptor, &buffer, buffer.count)
                if n > 0 {
                    guard data.count + n <= limit else { data = Data(); return false }
                    data.append(contentsOf: buffer[..<n])
                } else if n < 0, errno == EINTR {
                    continue
                } else if n < 0, errno == EAGAIN {
                    break
                } else {
                    isOpen = false
                }
            }
            return true
        }

        /// ssh のメッセージには改行が CRLF の行がある。Swift は CRLF を1文字とみなし "\n" で分割できないので、揃えておく。
        var text: String { String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n") }
    }

    /// コマンドに渡す入力。相手が読まなくても、書き込みで止まらない。
    private final class Input {
        private let file: FileHandle
        private var rest: ArraySlice<UInt8>
        private(set) var isOpen = true

        init(_ pipe: Pipe, _ text: String) {
            file = pipe.fileHandleForWriting; rest = Array(text.utf8)[...]
            // 相手が先に終了したとき、書き込みの SIGPIPE でアプリごと落ちないようにする。
            _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        }

        var descriptor: Int32 { file.fileDescriptor }

        func write() {
            while isOpen, !rest.isEmpty {
                let n = rest.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                if n > 0 { rest = rest.dropFirst(n); continue }
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN { return }
                break
            }
            // 渡し終えたか、相手が閉じた。
            if isOpen { isOpen = false; try? file.close() }
        }
    }

    private static func runBlocking(_ child: Child, _ path: String, _ args: [String], input: String, timeout: Int, outputLimit: Int,
                                    environment: [String: String]?) throws -> CommandResult {
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let exited = DispatchSemaphore(value: 0)
        do {
            try child.start { p in
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                if let environment { p.environment = environment }
                p.standardInput = stdin; p.standardOutput = stdout; p.standardError = stderr
                p.terminationHandler = { _ in exited.signal() }
            }
        } catch { throw FetchError.connection(String(localized: "sshを起動できません: \(error.localizedDescription)")) }
        // 起動する前に取り消された。
        if child.stopped != nil { throw CancellationError() }

        // 出力が多いとパイプが詰まるので、stdout と stderr を交互に読みながら終わるのを待つ。
        let out = Output(stdout), err = Output(stderr), input = Input(stdin, input)
        let deadline = DispatchTime.now() + .seconds(timeout)
        var ended = false
        while child.stopped == nil {
            // 終わったかを先に見てから読む。ssh が終わっていれば、その出力はすべてパイプに入っている。
            // ControlPersist の常駐プロセスが出力先を握り続けることがあるので、閉じられるのは待たない。
            ended = ended || exited.wait(timeout: .now()) == .success
            for o in [out, err] where !o.read(limit: outputLimit) { child.stop(.tooMuchOutput) }
            if ended { break }
            if DispatchTime.now() >= deadline { child.stop(.timedOut); break }
            input.write()
            var waiting = [out, err].filter(\.isOpen).map { pollfd(fd: $0.descriptor, events: Int16(POLLIN), revents: 0) }
            if waiting.isEmpty {
                ended = exited.wait(timeout: min(deadline, .now() + .milliseconds(100))) == .success
            } else {
                if input.isOpen { waiting.append(pollfd(fd: input.descriptor, events: Int16(POLLOUT), revents: 0)) }
                _ = poll(&waiting, nfds_t(waiting.count), 100)
            }
        }
        switch child.stopped {
        case .cancelled: throw CancellationError()
        case .timedOut: throw FetchError.timeout(timeout)
        case .tooMuchOutput: throw FetchError.tooMuchOutput
        case nil: break
        }
        return CommandResult(status: child.status, stdout: out.text, stderr: err.text)
    }
}
