import Foundation
import Network

public enum Reachability: Equatable, Sendable {
    case reachable, refused, unreachable

    /// TCP でつながるかだけを見る。認証はしない。
    public static func probe(_ target: NetworkTarget, timeout: TimeInterval = 5) async -> Reachability {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: target.port)) else { return .unreachable }
        let params = NWParameters.tcp
        params.preferNoProxies = true  // ssh はシステムのプロキシ設定を使わない
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: params)
        let queue = DispatchQueue(label: "gputally.probe")
        return await withCheckedContinuation { cont in
            // queue 上でしか触らない。
            nonisolated(unsafe) var done = false
            let finish: @Sendable (Reachability) -> Void = { result in
                guard !done else { return }
                done = true
                connection.cancel()
                cont.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.reachable)
                case .waiting(let e), .failed(let e):
                    if case .posix(.ECONNREFUSED) = e { finish(.refused) } else { finish(.unreachable) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.unreachable) }
        }
    }
}
