import Foundation
import PendantModels

/// Where Ask keeps chats and stars. Keeper's is `AssistantStore` (`Assistant Library/assistant.sqlite3`,
/// module `PendantAssistantStore`); tests use one in memory. Every write is atomic: a failed write leaves
/// what was stored before, and never a half-written message.
public protocol AskHistoryStore: Sendable {
    /// Every chat, most recently updated first.
    func chats() async throws -> [AskChat]
    /// A chat's turns in order, each with its answer when one was stored.
    func turns(inChat chatID: String) async throws -> [AskTurn]
    /// One turn with its answer, or nil when it is not stored.
    func turn(_ id: String) async throws -> AskTurn?
    /// Stores a question (its `answer` is ignored), and `newChat` with it in the same write when given.
    /// Without `newChat`, the turn's chat must exist. The store gives the question its position, the next
    /// one in its chat, in the same write, so two questions asked at once in one chat never share one; the
    /// turn's own `position` is ignored. Returns the turn as stored.
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn
    /// Stores the answer to a stored question, replacing any earlier answer to it (Retry) in the same write.
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws
    /// Deletes a chat with its questions, answers and citations, in one write.
    func deleteChat(_ chatID: String) async throws
    /// Stars a passage, or updates the star already on the same recording and offset.
    func star(_ star: StarredPassage) async throws
    /// Removes the star on that recording and offset, if any.
    func unstar(recordingID: String, offset: TimeInterval) async throws
    /// A star button's tap, in one write: removes the star on `star`'s recording and offset if there is one, else
    /// stores `star`. Returns whether the passage is starred afterwards. Two taps at once can't both read "not
    /// starred" and both star (review round 2 of PR #60, H3).
    func toggleStar(_ star: StarredPassage) async throws -> Bool
    /// Every star, newest first.
    func stars() async throws -> [StarredPassage]
}

/// A question or a chat a store write needs is not stored.
public struct AskHistoryNotFound: Error, Sendable, Equatable {
    public var id: String
    public init(id: String) { self.id = id }
}

/// One match from Keeper's phrase search (`TranscriptStore.search`), which also finds words the passage
/// index has no passage for (words carried over from an older index, issue #37).
public struct PhraseHit: Sendable, Equatable {
    public var recordingID: String
    public var offset: TimeInterval
    public var snippet: String

    public init(recordingID: String, offset: TimeInterval, snippet: String) {
        self.recordingID = recordingID
        self.offset = offset
        self.snippet = snippet
    }
}

/// Keeper's phrase search, read only.
public protocol PhraseSearching: Sendable {
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit]
    /// Whether the index holds recordings carried over from an older index: words with no passages or
    /// days, which only phrase search reads. Ask never says a scoped question's matches are all Private
    /// while there are some, or when this can't be read.
    func hasIndexOnlyRecordings() async throws -> Bool
}
