import Foundation
import PendantModels

/// A star as listed: its passage's text when that may be shown, else its time only.
public struct StarListing: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        /// The passage as starred, read again now and allowed by the shared source check.
        case text(String)
        /// The recording or its day is Private now, or its privacy can't be judged: time only, no text.
        case privateTimeOnly
        /// The passage is no longer as starred (re-transcribed, or gone): time only, no text.
        case changed
    }

    public var star: StarredPassage
    public var content: Content

    public init(star: StarredPassage, content: Content) {
        self.star = star
        self.content = content
    }

    public var id: PassageLink { star.link }
    /// Plays from the star.
    public var link: PassageLink { star.link }
}

/// Starred passages (design §2.6): star or unstar a passage, list stars, and play from one. Stars hold no
/// transcript text; listing reads each passage again from the passage index and runs the shared source
/// check, so a star on a recording that is Private now shows its time only.
public struct AskStars: Sendable {
    public var history: any AskHistoryStore
    public var index: any PassageIndexReading
    public var marks: any PrivacyMarks
    public var now: @Sendable () -> Date

    public init(history: any AskHistoryStore, index: any PassageIndexReading, marks: any PrivacyMarks,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.history = history
        self.index = index
        self.marks = marks
        self.now = now
    }

    public func star(_ citation: AskCitation) async throws {
        guard !citation.isImported else { throw AskStarRefused() }
        try await history.star(starred(citation))
    }

    private func starred(_ citation: AskCitation) -> StarredPassage {
        StarredPassage(recordingID: citation.recordingID, offset: citation.startOffset, endOffset: citation.endOffset,
                       ordinal: citation.ordinal, passageHash: citation.passageHash, date: citation.date, created: now())
    }

    private func starred(_ passage: IndexedPassage) -> StarredPassage {
        StarredPassage(recordingID: passage.recordingID, offset: passage.startOffset, endOffset: passage.endOffset,
                       ordinal: passage.ordinal, passageHash: passage.hash, date: passage.date, created: now())
    }

    public func star(_ passage: RetrievedPassage) async throws {
        try await history.star(StarredPassage(recordingID: passage.recordingID, offset: passage.startOffset,
                                              endOffset: passage.endOffset, ordinal: passage.ordinal,
                                              passageHash: passage.passageHash, date: passage.date, created: now()))
    }

    public func star(_ passage: IndexedPassage) async throws {
        try await history.star(starred(passage))
    }

    public func unstar(recordingID: String, offset: TimeInterval) async throws {
        try await history.unstar(recordingID: recordingID, offset: offset)
    }

    public func isStarred(recordingID: String, offset: TimeInterval) async throws -> Bool {
        try await history.stars().contains { $0.recordingID == recordingID && $0.offset == offset }
    }

    /// A star button's tap: unstars the citation's passage if it is starred now, else stars it, judged by
    /// what is stored, never by an icon drawn before a star changed elsewhere (review round 1 of PR #60, F7).
    /// The history reads and flips the star in one write, so two quick taps leave it as it was (review round 2,
    /// H3). Returns whether it is starred afterwards.
    @discardableResult
    public func toggle(_ citation: AskCitation) async throws -> Bool {
        // Stars mark recording passages only: imported Limitless history is never starred (phase 6a-4).
        guard !citation.isImported else { throw AskStarRefused() }
        return try await history.toggleStar(starred(citation))
    }

    /// As `toggle(_:)` for a citation, for a passage in the recording view.
    @discardableResult
    public func toggle(_ passage: IndexedPassage) async throws -> Bool {
        try await history.toggleStar(starred(passage))
    }

    /// Every star, newest first. A star's text is shown only when its passage reads back exactly as
    /// starred from the saved transcript's version and the shared source check allows it, judged with
    /// the provenance the index stored with it. Anything else shows its time only.
    public func list() async throws -> [StarListing] {
        let stars = try await history.stars()
        guard !stars.isEmpty else { return [] }
        let saved = await index.versions(of: Set(stars.map(\.recordingID)))
        var read: [Int: IndexedPassage] = [:]
        for (position, star) in stars.enumerated() {
            guard let found = try? await index.passages(ofRecording: star.recordingID, ordinals: star.ordinal...star.ordinal),
                  let passage = found.passages.first(where: { $0.ordinal == star.ordinal }),
                  passage.hash == star.passageHash, saved[star.recordingID] == passage.version else { continue }
            read[position] = passage
        }
        // One snapshot per recording, as retrieval and request assembly build it: starred passages of one
        // recording that disagree on version, revision or span make it untrusted, so Private (review
        // round 1 of PR #58, B5).
        var snapshots: [String: TranscriptSource] = [:]
        for (id, group) in Dictionary(grouping: read.values, by: \.recordingID) {
            let first = group[0]
            let agrees = group.allSatisfy {
                $0.version == first.version && $0.sourceRevision == first.sourceRevision && $0.span == first.span
            }
            if let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: first.sourceRevision,
                                                     span: first.span, version: first.version, untrusted: !agrees) {
                snapshots[id] = source
            }
        }
        let withText = await SourceCheck.filter(read.map { SourcedItem(sources: [$0.value.recordingID], value: $0.key) },
                                                marks: marks, snapshots: snapshots)
        let shown = Set(withText.allowed.map(\.value))
        let unread = stars.indices.filter { read[$0] == nil }
        let checkedUnread = await SourceCheck.filter(unread.map { SourcedItem(sources: [stars[$0].recordingID], value: $0) },
                                                     marks: marks)
        let changed = Set(checkedUnread.allowed.map(\.value))
        return stars.enumerated().map { position, star in
            if shown.contains(position), let passage = read[position] { return StarListing(star: star, content: .text(passage.text)) }
            if changed.contains(position) { return StarListing(star: star, content: .changed) }
            return StarListing(star: star, content: .privateTimeOnly)
        }
    }
}

/// A star asked for on something that isn't a recording passage: a citation of imported Limitless history (phase 6a-4).
public struct AskStarRefused: Error, Sendable, Equatable {
    public init() {}
}
