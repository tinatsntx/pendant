import Foundation
import XCTest
@testable import PendantKeeper

final class KeeperBuildInfoTests: XCTestCase {
    private let ciInfo: [String: Any] = [
        "CFBundleShortVersionString": "0.2.0",
        "CFBundleVersion": "16",
        "KeeperGitCommit": "ecb837d",
        "KeeperBuildDate": "2026-12-07T23:30:00Z",
    ]

    func testCIBuildShowsEveryField() throws {
        let info = KeeperBuildInfo(info: ciInfo, appName: "Pendant Keeper")
        XCTAssertEqual(info.appName, "Pendant Keeper")
        XCTAssertEqual(info.versionLabel, "0.2.0")
        XCTAssertEqual(info.buildLabel, "16")
        XCTAssertEqual(info.commitLabel, "ecb837d")
        XCTAssertEqual(info.builtAt, Date(timeIntervalSince1970: 1_796_686_200))
        XCTAssertEqual(info.summaryLine, "Pendant Keeper 0.2.0 (16) · ecb837d")
    }

    func testLocalBuildHasNoCommitOrBuildTime() {
        let info = KeeperBuildInfo(info: ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "1"],
                                   appName: "Pendant Keeper")
        XCTAssertNil(info.commit)
        XCTAssertEqual(info.commitLabel, "Local build")
        XCTAssertNil(info.builtAt)
        XCTAssertNil(info.builtLabel())
        XCTAssertEqual(info.summaryLine, "Pendant Keeper 0.2.0 (1) · Local build")
    }

    func testEmptyOrBlankKeysCountAsMissing() {
        let info = KeeperBuildInfo(info: ["CFBundleShortVersionString": "", "CFBundleVersion": "  ",
                                          "KeeperGitCommit": " \n", "KeeperBuildDate": ""],
                                   appName: "Pendant Keeper")
        XCTAssertNil(info.version)
        XCTAssertNil(info.build)
        XCTAssertEqual(info.versionLabel, "Unknown")
        XCTAssertEqual(info.buildLabel, "Unknown")
        XCTAssertEqual(info.commitLabel, "Local build")
        XCTAssertNil(info.builtLabel())
        XCTAssertEqual(info.summaryLine, "Pendant Keeper · Local build")
    }

    func testEmptyDictionary() {
        let info = KeeperBuildInfo(info: [:], appName: "Pendant Keeper")
        XCTAssertEqual(info.summaryLine, "Pendant Keeper · Local build")
        XCTAssertNil(info.builtLabel())
    }

    func testValuesAreTrimmedAndNumericBuildIsAccepted() {
        let info = KeeperBuildInfo(info: ["CFBundleShortVersionString": " 0.2.0\n", "CFBundleVersion": 42,
                                          "KeeperGitCommit": " abc1234 "],
                                   appName: "Pendant Keeper")
        XCTAssertEqual(info.summaryLine, "Pendant Keeper 0.2.0 (42) · abc1234")
    }

    func testNonStringValuesAreIgnored() {
        let info = KeeperBuildInfo(info: ["KeeperGitCommit": ["ecb837d"], "KeeperBuildDate": 1_796_686_200],
                                   appName: "Pendant Keeper")
        XCTAssertEqual(info.commitLabel, "Local build")
        XCTAssertNil(info.builtAt)
    }

    func testUnparseableBuildDateHidesTheRow() {
        var raw = ciInfo
        raw["KeeperBuildDate"] = "yesterday"
        let info = KeeperBuildInfo(info: raw, appName: "Pendant Keeper")
        XCTAssertNil(info.builtAt)
        XCTAssertNil(info.builtLabel())
        XCTAssertEqual(info.commitLabel, "ecb837d")
    }

    func testFractionalSecondsAreAccepted() {
        var raw = ciInfo
        raw["KeeperBuildDate"] = "2026-12-07T23:30:00.250Z"
        let info = KeeperBuildInfo(info: raw, appName: "Pendant Keeper")
        XCTAssertEqual(info.builtAt, Date(timeIntervalSince1970: 1_796_686_200.25))
    }

    func testBuildTimeUsesTheGivenTimeZone() throws {
        let info = KeeperBuildInfo(info: ciInfo, appName: "Pendant Keeper")
        let locale = Locale(identifier: "en_US")
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        // 23:30 UTC on 7 December is already 8 December in Tokyo.
        XCTAssertTrue(try XCTUnwrap(info.builtLabel(locale: locale, timeZone: tokyo)).contains("Dec 8, 2026"))
        XCTAssertTrue(try XCTUnwrap(info.builtLabel(locale: locale, timeZone: utc)).contains("Dec 7, 2026"))
    }
}
