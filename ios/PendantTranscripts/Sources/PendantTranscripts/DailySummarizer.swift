import Foundation

protocol DailySummaryModel: Sendable {
    func summarize(_ material: String, reducing: Bool) async throws -> String
}

public struct DailySummarizer: Sendable {
    private let model: (any DailySummaryModel)?
    private let byteBudget: Int

    public init() {
        self.init(model: availableDailySummaryModel())
    }

    init(model: (any DailySummaryModel)?, byteBudget: Int = 2_000) {
        self.model = model
        self.byteBudget = max(64, byteBudget)
    }

    /// Each completed day is durable before generation begins on the next.
    public func regenerateChangedDays(in store: TranscriptStore) async throws {
        for key in try await store.daysNeedingSummary() {
            try Task.checkCancellation()
            let day = try await store.transcriptDay(key)
            guard day.summary == nil, !day.passages.isEmpty else { continue }
            let summary = try await summarize(day.passages.map(\.text))
            try await store.saveSummary(summary, for: day)
        }
    }

    func summarize(_ passages: [String]) async throws -> DailySummary {
        try Task.checkCancellation()
        if let model {
            do {
                var inputs = try chunks(passages)
                var reducing = false
                while !inputs.isEmpty {
                    var notes: [String] = []
                    for input in inputs {
                        try Task.checkCancellation()
                        let response = try await model.summarize(input, reducing: reducing)
                        try Task.checkCancellation()
                        let note = response.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !note.isEmpty else { throw CocoaError(.coderValueNotFound) }
                        if inputs.count == 1 {
                            return DailySummary(engine: .foundationModels, text: note)
                        }
                        // Two partial notes and their separator always fit the next request.
                        notes.append(Self.prefix(note, bytes: (byteBudget - 1) / 2))
                    }
                    inputs = try chunks(notes)
                    reducing = true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        return DailySummary(engine: .extractive, text: try ExtractiveDailyNotes.summarize(passages))
    }

    /// Bound input even for an unbroken multilingual passage. Keep whole passages
    /// together when possible and split oversized ones at Unicode scalar boundaries.
    private func chunks(_ passages: [String]) throws -> [String] {
        var chunks: [String] = []
        var current = ""
        var bytes = 0
        for passage in passages where !passage.isEmpty {
            try Task.checkCancellation()
            if bytes > 0 {
                if bytes + 1 + passage.utf8.count > byteBudget {
                    chunks.append(current)
                    current = ""
                    bytes = 0
                } else {
                    current.append("\n")
                    bytes += 1
                }
            }
            for scalar in passage.unicodeScalars {
                let size = scalar.utf8.count
                if bytes + size > byteBudget {
                    try Task.checkCancellation()
                    chunks.append(current)
                    current = ""
                    bytes = 0
                }
                current.unicodeScalars.append(scalar)
                bytes += size
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func prefix(_ text: String, bytes limit: Int) -> String {
        var result = ""
        var bytes = 0
        for scalar in text.unicodeScalars {
            bytes += scalar.utf8.count
            if bytes > limit { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}
