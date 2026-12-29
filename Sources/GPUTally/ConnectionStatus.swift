import GPUTallyCore
import SwiftUI

/// 取得結果から決まる、いま更新できる状態かどうか。
enum ConnectionStatus: Equatable {
    case waiting, live, offline, unreachable, noResponse, needsLogin, hostKey(changed: Bool), config, failed

    init(_ state: ClusterState, isOffline: Bool) {
        switch state.error {
        case nil: self = state.snapshot == nil ? .waiting : .live
        case .unreachable: self = isOffline ? .offline : .unreachable
        case .timeout: self = isOffline ? .offline : .noResponse
        case .needsLogin: self = .needsLogin
        case .hostKey(_, let changed): self = .hostKey(changed: changed)
        case .config: self = .config
        case .connection, .remote: self = isOffline ? .offline : .failed
        }
    }

    var title: String {
        switch self {
        case .waiting: return String(localized: "取得を待っています")
        case .live: return String(localized: "更新できています")
        case .offline: return String(localized: "Macがネットワークにつながっていません")
        case .unreachable: return String(localized: "スパコンに届きません")
        case .noResponse: return String(localized: "スパコンの応答がありません")
        case .needsLogin: return String(localized: "認証が必要です")
        case .hostKey(let changed): return changed ? String(localized: "ホスト鍵が変わっています") : String(localized: "ホスト鍵の確認が必要です")
        case .config: return String(localized: "設定に不備があります")
        case .failed: return String(localized: "使用量を取得できません")
        }
    }

    var advice: String {
        switch self {
        case .waiting, .live: return ""
        case .offline: return String(localized: "Wi-Fiなどの接続を確認してください。")
        case .unreachable: return String(localized: "VPNが切れている可能性があります。VPNに接続すると自動で更新します。")
        case .noResponse: return String(localized: "スパコンが混んでいるか、途中でVPNが切れた可能性があります。")
        case .needsLogin: return String(localized: "鍵がssh-agentに入っているか確認してください。パスワードやワンタイムパスワードが必要なら、ターミナルでログインします。")
        case .hostKey(let changed):
            return changed ? String(localized: "なりすましの可能性もあります。センターからホスト鍵変更の案内が出ていないか確認してください。")
                           : String(localized: "初めて接続するホストです。ターミナルでログインし、ホスト鍵を確認してください。")
        case .config: return String(localized: "設定画面で内容を直してください。")
        case .failed: return String(localized: "接続先か、使用量のコマンドに問題があります。")
        }
    }

    var offersLogin: Bool { self == .needsLogin || self == .hostKey(changed: false) }

    var symbol: String {
        switch self {
        case .waiting: return "clock"
        case .live: return "checkmark.circle.fill"
        case .offline: return "wifi.slash"
        case .unreachable: return "network.slash"
        case .noResponse: return "hourglass"
        case .needsLogin: return "key.fill"
        case .hostKey: return "exclamationmark.shield.fill"
        case .config: return "gearshape.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .waiting: return .secondary
        case .live: return .green
        case .hostKey(changed: true): return .red
        default: return .orange
        }
    }
}
