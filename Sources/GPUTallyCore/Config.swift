import Foundation

/// 使用量の取得方法。
public enum SourceKind: String, Codable, CaseIterable, Sendable {
    case slurm
    /// Slurm 以外（ABCI, TSUBAME など）。任意コマンドの出力を正規表現で読む。
    case custom
}

/// 使用量のうち、自分の分か account 全体か。
public enum UsageScope: String, Codable, CaseIterable, Sendable {
    case me
    case account
}

/// 累積を数える期間。
public enum PeriodKind: String, Codable, CaseIterable, Sendable {
    case month
    case fiscalYear
    case since
}

public struct ClusterConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    /// ~/.ssh/config の Host 名、または user@host。
    public var sshHost: String
    public var kind: SourceKind
    /// メニューバーの数字と、上限との比較に使うほう。取得と画面の表示は常に両方。
    public var scope: UsageScope
    /// Slurm account（課題番号・グループ名）。空なら所属すべて。
    public var accounts: [String]
    public var periodKind: PeriodKind
    /// 年度の開始月（1〜12）。
    public var fiscalStartMonth: Int
    public var sinceDate: Date
    /// `since` のときだけ使う終了日。nil なら終わりを決めない。
    public var untilDate: Date?
    /// 自分で決めた上限（GPU時間）。nil なら上限なし。
    public var limitGPUHours: Double?
    /// 取得前にリモートで実行するコマンド（例: `module load slurm`）。
    public var setupCommand: String
    public var customCommand: String
    /// 名前付きグループ used / limit / remaining のどれかを含む正規表現。
    public var customPattern: String
    public var customUnit: String
    /// このスパコンだけの自動更新の間隔。nil なら全体の設定に合わせる。
    public var refreshMinutes: Int?

    public init(
        id: UUID = UUID(), name: String = "", sshHost: String = "", kind: SourceKind = .slurm,
        scope: UsageScope = .me, accounts: [String] = [], periodKind: PeriodKind = .fiscalYear,
        fiscalStartMonth: Int = 4, sinceDate: Date = Date(), untilDate: Date? = nil,
        limitGPUHours: Double? = nil, setupCommand: String = "", customCommand: String = "",
        customPattern: String = "", customUnit: String = String(localized: "ポイント")
    ) {
        self.id = id; self.name = name; self.sshHost = sshHost; self.kind = kind
        self.scope = scope; self.accounts = accounts; self.periodKind = periodKind
        self.fiscalStartMonth = fiscalStartMonth; self.sinceDate = sinceDate; self.untilDate = untilDate
        self.limitGPUHours = limitGPUHours; self.setupCommand = setupCommand
        self.customCommand = customCommand; self.customPattern = customPattern; self.customUnit = customUnit
    }

    public var displayName: String { name.isEmpty ? (sshHost.isEmpty ? String(localized: "未設定") : sshHost) : name }

    /// 期間の [開始, 終了)。終了が決まっていなければ nil。
    public func period(now: Date, calendar: Calendar) -> (start: Date, end: Date?) {
        switch periodKind {
        case .month:
            let start = calendar.dateInterval(of: .month, for: now)!.start
            return (start, calendar.date(byAdding: .month, value: 1, to: start))
        case .fiscalYear:
            let c = calendar.dateComponents([.year, .month], from: now)
            let year = c.month! >= fiscalStartMonth ? c.year! : c.year! - 1
            let start = calendar.date(from: DateComponents(year: year, month: fiscalStartMonth, day: 1))!
            return (start, calendar.date(byAdding: .year, value: 1, to: start))
        case .since:
            let start = calendar.startOfDay(for: sinceDate)
            // 終了日は当日を含む。
            let end = untilDate.flatMap {
                calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0))
            }
            return (start, end)
        }
    }

    /// 接続のしかたを決める項目。これが同じなら、選べる account も同じ。
    public struct ConnectionKey: Hashable, Sendable {
        let host: String, setup: String, kind: SourceKind
    }
    public var connectionKey: ConnectionKey { ConnectionKey(host: sshHost, setup: setupCommand, kind: kind) }

    /// 一覧から account を選ぶ・外す。並びは一覧の順に揃え、一覧に無いものは残す。
    public static func toggle(_ name: String, in selected: [String], choices: [String]) -> [String] {
        let next = selected.contains(name) ? selected.filter { $0 != name } : selected + [name]
        return choices.filter(next.contains) + next.filter { !choices.contains($0) }
    }

    /// 取得する内容が同じか。表示名、上限、使う数字は取得した後の見せ方だけに、更新の間隔は次にいつ取得するかだけに関わる。
    public func fetchesSame(as other: ClusterConfig) -> Bool {
        var c = self
        c.name = other.name; c.limitGPUHours = other.limitGPUHours; c.scope = other.scope
        c.refreshMinutes = other.refreshMinutes
        return c == other
    }

    /// 接続先だけの不備。ログインするだけなら、ほかの項目は未入力でもよい。
    public func hostError() -> String? {
        let host = sshHost.trimmingCharacters(in: .whitespaces)
        if host.isEmpty { return String(localized: "SSHの接続先が未入力です") }
        // "-oProxyCommand=..." のような値が ssh のオプションとして解釈されるのを防ぐ。
        // 記号は ssh 自身も受け付けない。ssh の設定にある ProxyCommand などへ渡る前に止める。
        if host.hasPrefix("-") || host.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || "'\"`$;&<>|(){}".unicodeScalars.contains($0) }) {
            return String(localized: "SSHの接続先に使えない文字が含まれています")
        }
        return nil
    }

    /// 設定の不備。問題なければ nil。
    public func validationError() -> String? {
        if let e = hostError() { return e }
        if kind == .custom {
            if customCommand.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "取得コマンドが未入力です") }
            if (customCommand + customPattern).contains("{group}"), accounts.isEmpty {
                return String(localized: "グループ名が未入力です")
            }
            if let e = CustomParser.patternError(customPattern) { return e }
        }
        if periodKind == .since, let until = untilDate, until < sinceDate { return String(localized: "終了日が開始日より前です") }
        return nil
    }
}

public enum MenuBarDisplay: String, Codable, CaseIterable, Sendable {
    case iconOnly, used, percent, runningGPUs
}

/// 画面の明るさ。選んでいなければ macOS に合わせる。
public enum Appearance: String, Codable, CaseIterable, Sendable {
    case light, dark
}

public struct AppConfig: Codable, Equatable, Sendable {
    public var clusters: [ClusterConfig]
    /// 設定ファイルに書かれている値。使うときは interval か defaultInterval で読む。
    public var refreshMinutes: Int
    public var menuBarDisplay: MenuBarDisplay
    public var selectedClusterID: UUID?
    /// nil なら macOS の設定に合わせる。
    public var appearance: Appearance?
    /// 新しい版を自動で確認する。以前の版の設定ファイルには無いので、書かれているときだけ従う。
    private var updateCheck: Bool?
    public var checksForUpdates: Bool {
        get { updateCheck ?? true }
        set { updateCheck = newValue }
    }

    public init(clusters: [ClusterConfig] = [], refreshMinutes: Int = standardInterval,
                menuBarDisplay: MenuBarDisplay = .used, selectedClusterID: UUID? = nil, appearance: Appearance? = nil) {
        self.appearance = appearance
        self.clusters = clusters; self.refreshMinutes = refreshMinutes
        self.menuBarDisplay = menuBarDisplay; self.selectedClusterID = selectedClusterID
    }

    /// 自動更新の間隔（分）。スパコンに負荷をかけないよう、shortestInterval より短くはできない。
    public static let shortestInterval = 60, standardInterval = 120
    /// 設定画面で選べる値。
    public static let intervals = [60, 120, 180, 360, 720, 1440]

    /// 全体の間隔。以前の版で選べた短い値や、設定ファイルに直接書かれた短い値は使わず、標準の間隔にする。
    public var defaultInterval: Int { Self.allowed(refreshMinutes) ?? Self.standardInterval }
    public func interval(for c: ClusterConfig) -> Int { Self.allowed(c.refreshMinutes) ?? defaultInterval }

    private static func allowed(_ minutes: Int?) -> Int? { minutes.flatMap { (shortestInterval...525_600).contains($0) ? $0 : nil } }

    /// 次に自動で取得する時刻。last は、前回取得を始めた時刻。取得したことがないか、時計が戻っていれば今すぐ。
    public func nextFetch(of c: ClusterConfig, last: Date?, now: Date = Date()) -> Date {
        guard let last, last <= now else { return now }
        return max(last.addingTimeInterval(Double(interval(for: c)) * 60), now)
    }
}

/// Slurm 以外のスパコン用プリセット。書式は各センターの公式ドキュメントの出力例に合わせている。
public struct CustomPreset: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let command: String
    public let pattern: String
    public let unit: String

    public static let all: [CustomPreset] = [
        // Group / Disk / CloudStorage / Used / Point / Used%
        CustomPreset(
            name: "ABCI 3.0 (show_point)",
            command: "show_point -g {group}",
            pattern: #"^\h*{group}\h+\S+\h+\S+\h+(?<used>[\d,.]+)\h+(?<limit>[\d,.]+)\h+[\d.]+\h*$"#,
            unit: String(localized: "ABCIポイント")),
        // gid / group_name / deposit / balance
        CustomPreset(
            name: "TSUBAME4.0 (t4-user-info)",
            command: "t4-user-info group point -g {group}",
            pattern: #"^\h*\d+\h+{group}\h+[\d,.]+\h+(?<remaining>[\d,.]+)\h*$"#,
            unit: String(localized: "TSUBAMEポイント")),
    ]
}
