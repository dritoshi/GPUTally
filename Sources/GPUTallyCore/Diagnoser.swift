import Foundation

public struct DiagnosisStep: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable { case config, key, network, login, usage }
    public enum Status: Equatable, Sendable { case pending, running, ok, warning, failed, skipped }
    public var id: Kind { kind }
    public let kind: Kind
    public var status: Status = .pending
    public var detail = ""
    /// 失敗したときに次にすること。
    public var hint = ""

    public var title: String {
        switch kind {
        case .config: return "SSHの設定"
        case .key: return "鍵"
        case .network: return "ネットワーク（VPN）"
        case .login: return "SSHログイン"
        case .usage: return "使用量の取得"
        }
    }
}

/// どこで止まっているかがわかるように、接続を段階ごとに確かめる。
public struct Diagnoser: Sendable {
    public let ssh: SSHClient
    public let probe: @Sendable (NetworkTarget) async -> Reachability

    public init(ssh: SSHClient = SSHClient(),
                probe: @escaping @Sendable (NetworkTarget) async -> Reachability = { await Reachability.probe($0) }) {
        self.ssh = ssh; self.probe = probe
    }

    public func run(_ c: ClusterConfig) -> AsyncStream<[DiagnosisStep]> {
        AsyncStream { stream in
            let task = Task {
                var steps = DiagnosisStep.Kind.allCases.map { DiagnosisStep(kind: $0) }
                for i in steps.indices {
                    steps[i].status = .running
                    stream.yield(steps)
                    steps[i] = await check(steps[i].kind, c)
                    if Task.isCancelled { break }
                    if steps[i].status == .failed {
                        for j in steps.indices where j > i { steps[j].status = .skipped }
                        break
                    }
                    stream.yield(steps)
                }
                stream.yield(steps)
                stream.finish()
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }

    private func check(_ kind: DiagnosisStep.Kind, _ c: ClusterConfig) async -> DiagnosisStep {
        func step(_ status: DiagnosisStep.Status, _ detail: String, _ hint: String = "") -> DiagnosisStep {
            DiagnosisStep(kind: kind, status: status, detail: detail, hint: hint)
        }
        switch kind {
        case .config:
            if let e = c.validationError() { return step(.failed, e) }
            guard let r = await ssh.resolve(host: c.sshHost) else {
                return step(.failed, "sshが設定を読めません", "~/.ssh/config の書式を確認してください")
            }
            let via = r.proxyJump.map { "（踏み台 \($0)）" } ?? ""
            return step(.ok, "\(r.user)@\(r.hostname):\(r.port)\(via)")

        case .key:
            let r = await ssh.resolve(host: c.sshHost)
            let files = (r?.identityFiles ?? []).filter { FileManager.default.fileExists(atPath: Self.expand($0)) }
            let count = await Self.agentKeyCount(identityAgent: r?.identityAgent)
            if let count, count > 0 { return step(.ok, "ssh-agentに鍵が\(count)個あります") }
            let agent = count == nil ? "ssh-agentに接続できません" : "ssh-agentに鍵がありません"
            if let file = files.first {
                return step(.warning, "\(agent)。鍵ファイル \(file) を使います",
                            "鍵にパスフレーズがある場合は、先に ssh-add --apple-use-keychain \(file) を実行してください")
            }
            return step(.warning, "\(agent)。鍵ファイルも見つかりません",
                        "鍵認証を使う場合は、~/.ssh/config の IdentityFile か IdentityAgent を確認してください")

        case .network:
            if await ssh.hasSharedConnection(host: c.sshHost) { return step(.ok, "ログイン済みの接続を使います") }
            guard let t = await ssh.networkTarget(host: c.sshHost) else {
                return step(.skipped, "ProxyCommand経由のため、ここでは確認できません")
            }
            let name = "\(t.isJump ? "踏み台 " : "")\(t.host):\(t.port)"
            switch await probe(t) {
            case .reachable: return step(.ok, "\(name) に届きます")
            case .refused:
                return step(.failed, "\(name) に届きましたが、接続を拒否されました", "ホスト名とポート番号を確認してください")
            case .unreachable:
                return step(.failed, "\(name) に届きません", "VPNが必要なスパコンなら、VPNに接続してからもう一度試してください")
            }

        case .login:
            let started = Date()
            do {
                _ = try await ssh.run(host: c.sshHost, script: "exit 0\n")
                return step(.ok, String(format: "ログインできました（%.1f秒）", Date().timeIntervalSince(started)))
            } catch let e as FetchError {
                return step(.failed, e.localizedDescription, Self.loginHint(e))
            } catch {
                return step(.failed, error.localizedDescription)
            }

        case .usage:
            do {
                let s = try await Fetcher(ssh: ssh).fetch(c)
                let detail = ["取得できました", s.slurm?.note].compactMap { $0 }.joined(separator: "。")
                return step(s.warnings.isEmpty ? .ok : .warning, detail, s.warnings.joined(separator: "\n"))
            } catch {
                return step(.failed, error.localizedDescription)
            }
        }
    }

    private static func loginHint(_ e: FetchError) -> String {
        switch e {
        case .needsLogin:
            return "鍵がスパコンに登録されているか、ssh-agentに入っているかを確認してください。"
                + "パスワードやワンタイムパスワードが必要なスパコンでは「ターミナルでログイン」を使います"
        case .hostKey(_, changed: false): return "初めて接続するホストです。「ターミナルでログイン」でホスト鍵を確認してください"
        case .hostKey(_, changed: true): return "なりすましの可能性もあります。センターからホスト鍵変更の案内が出ていないか確認してください"
        case .unreachable: return "VPNの接続を確認してください"
        default: return ""
        }
    }

    static func expand(_ path: String) -> String { NSString(string: path).expandingTildeInPath }

    /// アプリから見える ssh-agent の鍵の数。agent につながらなければ nil。
    static func agentKeyCount(identityAgent: String?) async -> Int? {
        var env = ProcessInfo.processInfo.environment
        if let identityAgent, identityAgent != "SSH_AUTH_SOCK" {
            env["SSH_AUTH_SOCK"] = expand(identityAgent.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        guard let r = try? await SSHClient.run("/usr/bin/ssh-add", ["-l"], input: "", timeout: 10, environment: env) else { return nil }
        switch r.status {
        case 0: return r.stdout.split(separator: "\n").count
        case 1: return 0
        default: return nil
        }
    }
}
