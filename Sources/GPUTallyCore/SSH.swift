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

    /// VPN の切断などで届いていないとみられるもの。
    public var isNetwork: Bool {
        switch self {
        case .unreachable, .timeout: return true
        default: return false
        }
    }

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

    /// GPUTALLY_SSH は、テスト用に ssh を差し替えるための環境変数。
    public init(executable: String = ProcessInfo.processInfo.environment["GPUTALLY_SSH"] ?? "/usr/bin/ssh",
                timeout: Int = 120) {
        self.executable = executable; self.timeout = timeout
    }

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

    public func run(host: String, script: String) async throws -> CommandResult {
        let args = await controlOptions(host: host) + [
            "-T",
            "-o", "BatchMode=yes",  // パスワードを尋ねて止まらないようにする
            "-o", "ConnectTimeout=20",
            "-o", "RemoteCommand=none",
            "-o", "ClearAllForwardings=yes",
            "--", host, "bash", "-l", "-s",
        ]
        let r = try await Self.run(executable, args, input: script, timeout: timeout)
        // 255 は ssh 自身の失敗。
        if r.status == 255 { throw Self.classify(r.stderr) }
        return r
    }

    /// 認証済みの接続（ControlMaster）が残っているか。ネットワークには出ない。
    public func hasSharedConnection(host: String) async -> Bool {
        let args = await controlOptions(host: host) + ["-O", "check", "--", host]
        return (try? await Self.run(executable, args, input: "", timeout: 10))?.status == 0
    }

    /// パスワードやワンタイムパスワードを端末で入力してもらうためのスクリプト。
    /// 認証後の接続を裏に残し、アプリはそれを使い回す。
    public func loginScript(host: String) async -> String {
        let options = await controlOptions(host: host).map(RemoteScript.quote).joined(separator: " ")
        func message(_ key: String.LocalizationValue) -> String { RemoteScript.quote(String(localized: key)) }
        return """
        #!/bin/sh
        echo \(message("GPUTally: スパコンに接続します"))
        if \(RemoteScript.quote(executable)) -fNM \(options) -o ClearAllForwardings=yes -o ServerAliveInterval=60 -- \(RemoteScript.quote(host)); then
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

    static func run(_ path: String, _ args: [String], input: String, timeout: Int,
                    environment: [String: String]? = nil) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(with: Result { try runBlocking(path, args, input: input, timeout: timeout, environment: environment) })
            }
        }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.withLock { data.append(d) } }
        /// ssh のメッセージには改行が CRLF の行がある。Swift は CRLF を1文字とみなし "\n" で分割できないので、揃えておく。
        var text: String {
            lock.withLock { String(decoding: data, as: UTF8.self) }.replacingOccurrences(of: "\r\n", with: "\n")
        }
    }

    private static func runBlocking(_ path: String, _ args: [String], input: String, timeout: Int,
                                    environment: [String: String]?) throws -> CommandResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let environment { p.environment = environment }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = stderr
        // 相手が先に終了したとき、書き込みの SIGPIPE でアプリごと落ちないようにする。
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { throw FetchError.connection(String(localized: "sshを起動できません: \(error.localizedDescription)")) }

        // 出力が多いとパイプが詰まるので、stdout と stderr を並行して読む。
        let out = Box(), err = Box()
        let readers = DispatchGroup()
        for (pipe, box) in [(stdout, out), (stderr, err)] {
            DispatchQueue.global(qos: .utility).async(group: readers) {
                while case let chunk = pipe.fileHandleForReading.availableData, !chunk.isEmpty { box.append(chunk) }
            }
        }
        try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try? stdin.fileHandleForWriting.close()

        if exited.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            p.terminate()
            throw FetchError.timeout(timeout)
        }
        // ControlPersist の常駐プロセスが出力先を握り続けることがあるので、終わりを待ち続けない。
        // ssh 自体は終了しているので、残りはパイプにある分だけ。途中で切れても、末尾の目印が無いことでわかる。
        _ = readers.wait(timeout: .now() + 2)
        return CommandResult(status: p.terminationStatus, stdout: out.text, stderr: err.text)
    }
}
