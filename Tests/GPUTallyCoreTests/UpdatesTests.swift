import Foundation
import Testing
@testable import GPUTallyCore

@Suite struct UpdatesTests {
    private func json(_ tag: String, _ page: String) -> Data { Data(#"{"tag_name":"\#(tag)","html_url":"\#(page)","draft":false}"#.utf8) }
    private let page = "https://github.com/dritoshi/GPUTally/releases/tag/v0.2.0"

    @Test(arguments: [
        ("0.2.0", "0.1.0", true), ("0.10.0", "0.9.9", true), ("1.0", "0.99.99", true), ("1.0.1", "1.0", true),
        ("0.1.0", "0.1.0", false), ("1.0", "1.0.0", false), ("0.1.9", "0.2.0", false), ("0.9", "0.10", false),
        ("next", "0.1.0", false), ("", "0.1.0", false), ("0.2.0-beta", "0.1.0", false), ("+1.0", "0.1.0", false), ("0.2.0", "開発版", false),
    ])
    func newer(version: String, current: String, expected: Bool) { #expect(Updates.isNewer(version, than: current) == expected) }

    @Test func parsesRelease() throws {
        #expect(try Updates.parse(json("v0.2.0", page)) == .init(version: "0.2.0", page: URL(string: page)!))
        #expect(try Updates.parse(json("0.2.0", page)).version == "0.2.0")
    }

    /// 応答のリンクは使わず、必ずこのレポジトリのページを開く。
    @Test(arguments: ["https://example.com/dritoshi/GPUTally/releases", "https://github.com/dritoshi/GPUTally/../../evil/repo", "file:///Applications/"])
    func ignoresLinks(link: String) throws {
        #expect(try Updates.parse(json("v9.0.0", link)).page.absoluteString == "https://github.com/dritoshi/GPUTally/releases/tag/v9.0.0")
        #expect(throws: Updates.Failure.unreadable) { try Updates.parse(json("v9/../../../../evil", link)) }
    }

    @Test func rejectsUnreadable() {
        #expect(throws: Updates.Failure.unreadable) { try Updates.parse(Data("<html>".utf8)) }
        #expect(throws: Updates.Failure.unreadable) { try Updates.parse(json("nightly", page)) }
    }

    /// 以前の版が保存した設定には項目が無い。読めて、確認は有効になる。
    @Test func oldConfigChecksForUpdates() throws {
        var config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"clusters":[],"refreshMinutes":30,"menuBarDisplay":"used"}"#.utf8))
        #expect(config.checksForUpdates)
        #expect(config.refreshMinutes == 30)
        config.checksForUpdates = false
        #expect(try !JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config)).checksForUpdates)
    }
}
