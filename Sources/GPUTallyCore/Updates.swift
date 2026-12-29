import Foundation

/// GitHub のリリースから、新しい版があるかを調べる。
public enum Updates {
    public static let repository = URL(string: "https://github.com/dritoshi/GPUTally")!
    public static let latestURL = URL(string: "https://api.github.com/repos/dritoshi/GPUTally/releases/latest")!

    public struct Release: Equatable, Sendable {
        public let version: String
        public let page: URL
    }

    public enum Failure: LocalizedError, Equatable {
        case status(Int), unreadable

        public var errorDescription: String? {
            switch self {
            case .status(404): return String(localized: "公開されたリリースがまだありません")
            case .status(403), .status(429): return String(localized: "GitHubの利用回数の制限に達しました。しばらくしてから試してください")
            case .status(let code): return String(localized: "GitHubから取得できませんでした（\(code)）")
            case .unreadable: return String(localized: "GitHubの応答を読み取れませんでした")
            }
        }
    }

    public static func latest(from url: URL = latestURL) async throws -> Release {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 { throw Failure.status(code) }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> Release {
        struct Response: Decodable { let tag_name: String }
        guard let r = try? JSONDecoder().decode(Response.self, from: data) else { throw Failure.unreadable }
        let version = r.tag_name.hasPrefix("v") ? String(r.tag_name.dropFirst()) : r.tag_name
        guard numbers(version) != nil else { throw Failure.unreadable }
        // 開くリンクは応答のものを使わず、版の番号から組み立てる。
        return Release(version: version, page: repository.appendingPathComponent("releases/tag/\(r.tag_name)"))
    }

    /// 「0.10.0」は「0.9」より新しく、「1.0」と「1.0.0」は同じ。読めない版は、新しいとはみなさない。
    public static func isNewer(_ version: String, than current: String) -> Bool {
        guard var a = numbers(version), var b = numbers(current) else { return false }
        while a.count < b.count { a.append(0) }
        while b.count < a.count { b.append(0) }
        return b.lexicographicallyPrecedes(a)
    }

    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        let isPlain = version.utf8.allSatisfy { (0x30...0x39).contains($0) || $0 == UInt8(ascii: ".") }
        return !isPlain || parts.contains(nil) ? nil : parts.map { $0! }
    }
}
