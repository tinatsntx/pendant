import Foundation
import Testing

// Phase 2a archive integrity (docs/keeper-ai-design.md §5.4): the conversation cards read transcripts
// only through TranscriptStore's read API and write nothing but Assistant Cache. They never write
// transcript JSON, `summaries/` or the daily Markdown, and have no path to raw pages or the ledger.

private func conversationSources() throws -> [(name: String, code: [String])] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let folder = root.appending(path: "Sources/PendantConversations")
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.sorted()
    return try names.map { name in
        let source = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
        // Code lines only: doc comments may name what the code must not touch.
        let code = source.components(separatedBy: "\n").filter {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return !line.hasPrefix("//") && !line.hasPrefix("*") && !line.hasPrefix("/*")
        }
        return (name, code)
    }
}

/// The patterns a conversation source must not contain, with why.
let conversationForbidden: [(pattern: String, reason: String)] = [
    (#"^\s*(@\w+\s+)*import\s+(PendantCore|PendantAudio|PendantFileProtection)\b"#, "no path to raw pages or the ledger"),
    (#"^\s*(@\w+\s+)*import\s+(PendantTranscriptsUI|PendantModelsTransport)\b"#, "no UI and no networking module"),
    (#"\b(save|saveSummary|saveAutomatically|saveStatus|updateQueuedCount|regenerateChangedDays)\s*\("#, "a transcript store write"),
    (#"\.rebuild\s*\("#, "a transcript store rebuild"),
    (#"\bDailySummarizer\b"#, "daily notes are written by the transcription run only"),
    (#""(recordings|summaries|transcripts|Transcript Library)\b"#, "a transcript library path"),
    (#"\.md\b"#, "the daily Markdown"),
    (#"\.write\s*\(\s*to:|\b(createFile|moveItem|copyItem|replaceItem|replaceItemAt)\b|FileHandle\s*\(\s*(forWriting|forUpdating)"#, "a file write outside SQLite"),
]

@Test func conversationCardsReadTranscriptsAndWriteOnlyTheCache() throws {
    let sources = try conversationSources()
    try #require(sources.count >= 5)
    let allowedImports: Set<String> = ["Foundation", "CryptoKit", "PendantTranscripts", "PendantModels", "FoundationModels"]
    for (name, code) in sources {
        // Phase 4a-1: the to-do files also reach PendantAssistant, for the `TodoStore` protocol and the pure
        // extraction core. Never its store module: the to-dos are written through the protocol Keeper hands in.
        // Phase 4b-1: so do the recap files, for `RecapStore` and the pure recap core.
        let reachesAssistant = name.hasPrefix("Todo") || name.hasPrefix("Recap")
        let imports = reachesAssistant ? allowedImports.union(["PendantAssistant"]) : allowedImports
        for (number, line) in code.enumerated() {
            for rule in conversationForbidden where line.range(of: rule.pattern, options: .regularExpression) != nil {
                Issue.record("\(name): \(rule.reason): \(line.trimmingCharacters(in: .whitespaces)) (code line \(number + 1))")
            }
            if let match = line.firstMatch(of: /^\s*(?:@\w+\s+)*import\s+(\w+)/) {
                #expect(imports.contains(String(match.1)), "\(name) imports \(match.1)")
            }
            // Only the cache removes files: its own, when rebuilding.
            if line.contains("removeItem") { #expect(name == "ConversationCache.swift", "\(name) removes a file") }
        }
    }
    // The package graph has no path to PendantCore or PendantAudio either.
    let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Package.swift"), encoding: .utf8)
    #expect(!manifest.contains("PendantCore") && !manifest.contains("PendantAudio"))
}

/// Phase 4a-1: the to-dos are pulled from passages only. Their files never read a day's daily note or summary,
/// and never open Ask's store themselves. Phase 4b-1: nor do the recaps' (`Recap*`).
let todoForbidden: [(pattern: String, reason: String)] = [
    (#"\.summary\b|\bDailySummary\b|\bdailyNote\b|\bsummaries\b"#, "the daily notes"),
    (#"\bAssistantStore\b|import\s+PendantAssistantStore\b"#, "Ask's store, other than through `TodoStore`"),
]

@Test func toDosReadOnlyPassagesAndWriteOnlyThroughTheirStore() throws {
    let sources = try conversationSources().filter { $0.name.hasPrefix("Todo") || $0.name.hasPrefix("Recap") }
    try #require(sources.count >= 4)
    #expect(sources.contains { $0.name == "RecapGenerator.swift" } && sources.contains { $0.name == "RecapChargeRun.swift" })
    for (name, code) in sources {
        for (number, line) in code.enumerated() {
            for rule in todoForbidden where line.range(of: rule.pattern, options: .regularExpression) != nil {
                Issue.record("\(name): \(rule.reason): \(line.trimmingCharacters(in: .whitespaces)) (code line \(number + 1))")
            }
        }
    }
    for line in ["let notes = snapshot.day.summary", "let s: DailySummary? = nil", "import PendantAssistantStore",
                 "let store = AssistantStore(support: support)"] {
        #expect(todoForbidden.contains { line.range(of: $0.pattern, options: .regularExpression) != nil }, "\(line)")
    }
    for line in ["let snapshot = try await store.daySnapshot(day)", "try await todos.storeTodoChunk(suggestions)"] {
        #expect(!todoForbidden.contains { line.range(of: $0.pattern, options: .regularExpression) != nil }, "\(line)")
    }
}

/// The scan catches what it is meant to catch.
@Test func theConversationScanRejectsWrites() {
    let caught = [
        "import PendantCore", "@testable import PendantAudio", "try await store.save(transcript)",
        "try await store.saveSummary(summary, for: day)", "try await store.rebuild()", "let summarizer = DailySummarizer()",
        #"let folder = root.appending(path: "summaries")"#, #"let file = day + ".md""#, "try data.write(to: url)",
        "FileManager.default.moveItem(at: a, to: b)", "import PendantModelsTransport",
    ]
    for line in caught {
        #expect(conversationForbidden.contains { line.range(of: $0.pattern, options: .regularExpression) != nil }, "\(line)")
    }
    for line in ["let snapshot = try await store.daySnapshot(day)", "try db.execute(\"COMMIT\")", "import PendantModels",
                 "try await cache.replaceDay(stored)", "try FileManager.default.removeItem(at: file)"] {
        #expect(!conversationForbidden.contains { line.range(of: $0.pattern, options: .regularExpression) != nil }, "\(line)")
    }
}

/// Logs from the cards go through `AILog` only (as in PendantAssistant's `onlyAILogLogs`): a static message
/// and closed values, so no transcript text, title or summary can reach the system log.
let conversationLogging = #"\b(?:print|debugPrint|dump|NSLog|os_log)\s*\(|\bLogger\s*\(|\bOSLog\b"#

@Test func conversationCardsLogOnlyThroughAILog() throws {
    let sources = try conversationSources()
    try #require(sources.count >= 5)
    for (name, code) in sources {
        for (number, line) in code.enumerated() where line.range(of: conversationLogging, options: .regularExpression) != nil {
            Issue.record("\(name) logs outside AILog: \(line.trimmingCharacters(in: .whitespaces)) (code line \(number + 1))")
        }
    }
    for line in ["NSLog(\"%@\", text)", "print(notes.title)", "os_log(\"x\")", "let log = Logger(subsystem: s, category: c)",
                 "debugPrint(span)", "dump(row)", "let l = OSLog.default"] {
        #expect(line.range(of: conversationLogging, options: .regularExpression) != nil, "\(line)")
    }
    #expect("AILog.notice(.cards, \"conversation day skipped\", .error(kind))".range(of: conversationLogging, options: .regularExpression) == nil)
}
