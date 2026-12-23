import XCTest
@testable import WebMediaDownloader

final class WebMediaDownloaderTests: XCTestCase {
    func testCompareVersions() {
        XCTAssertEqual(YtdlpManager.compareVersions("2026.10.26", "2026.12.12"), .orderedAscending)
        XCTAssertEqual(YtdlpManager.compareVersions("2026.12.12", "2026.10.26"), .orderedDescending)
        XCTAssertEqual(YtdlpManager.compareVersions("2026.12.12", "2026.12.12"), .orderedSame)
        XCTAssertEqual(YtdlpManager.compareVersions("2026.12.12", "2026.12.12.1"), .orderedAscending)
        XCTAssertEqual(YtdlpManager.compareVersions("v1.1.0", "1.2.0"), .orderedAscending)
        XCTAssertEqual(YtdlpManager.compareVersions("1.10.0", "1.2.0"), .orderedDescending)
    }
    
    func testExpectedHashParsing() {
        let sample = """
        aaaa1111bbbb2222  yt-dlp
        cccc3333dddd4444 *yt-dlp_macos.zip
        eeee5555ffff6666\tyt-dlp_linux
        """
        XCTAssertEqual(YtdlpManager.expectedHash(in: sample, for: "yt-dlp_macos.zip"), "cccc3333dddd4444")
        XCTAssertEqual(YtdlpManager.expectedHash(in: sample, for: "yt-dlp"), "aaaa1111bbbb2222")
        XCTAssertEqual(YtdlpManager.expectedHash(in: sample, for: "yt-dlp_linux"), "eeee5555ffff6666")
        XCTAssertNil(YtdlpManager.expectedHash(in: sample, for: "missing.zip"))
    }
    
    func testNormalizeAppTag() {
        XCTAssertEqual(AppUpdateChecker.normalizeTag("v1.2.0"), "1.2.0")
        XCTAssertEqual(AppUpdateChecker.normalizeTag("V2.0.1"), "2.0.1")
        XCTAssertEqual(AppUpdateChecker.normalizeTag(" 1.1.0 "), "1.1.0")
    }
}
