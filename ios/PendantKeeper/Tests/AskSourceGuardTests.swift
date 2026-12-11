import Foundation
import XCTest

/// Regression guards on Keeper's Ask adapter (phase 3b-1), which cannot be compiled or run on Linux. They
/// read the source and fail if Ask stops using the on-device adapters only, reaches the network adapters or
/// the transport module, or gains a copy or share path while export is off (#32).
final class AskSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The source with its comments removed, so a comment naming what is forbidden can't hide or fake a use.
    private func code(_ name: String) throws -> String {
        try source(name).components(separatedBy: "\n").map { line in
            line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
        }.joined(separator: "\n")
    }

    func testAskUsesTheOnDeviceAdaptersOnly() throws {
        let ask = try code("KeeperAsk.swift")
        XCTAssertTrue(ask.contains("factories: ModelRegistry.builtInFactories"))
        XCTAssertTrue(ask.contains("OnDeviceAskModel(router: router)"))
        XCTAssertTrue(ask.contains("[.ask: .onDeviceOnly]"))
        for forbidden in ["NetworkAdapters", "PendantModelsTransport", "KEEPER_AI_NETWORK", ".registry()", "AIServices",
                          "savedCredentials", "allowCloud", "allowHomeNetwork", "URLSession"] {
            XCTAssertFalse(ask.contains(forbidden), "KeeperAsk.swift uses \(forbidden)")
        }
    }

    func testAskHasNoCopyOrShare() throws {
        let ask = try code("KeeperAsk.swift")
        for forbidden in ["UIPasteboard", "ShareLink", "UIActivityViewController", "HandoffComposer", "composer",
                          "ShortcutHandlers", "openURL"] {
            XCTAssertFalse(ask.contains(forbidden), "KeeperAsk.swift uses \(forbidden)")
        }
    }

    func testAskHistoryLivesInAssistantLibraryAndIsNotACache() throws {
        let ask = try code("KeeperAsk.swift")
        XCTAssertTrue(ask.contains("AssistantStore(support: library.support)"))
        XCTAssertFalse(ask.contains("Assistant Cache"))
        XCTAssertFalse(ask.contains("isExcludedFromBackup"))
    }
}
