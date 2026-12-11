import Foundation
@testable import PendantAssistant
import PendantModels
import PendantModelsTesting
import Testing

// Phase 3b-1: shared fakes for the Ask engine tests. An in-memory passage index, an in-memory history
// store, switchable Private marks, and the real router over a config whose Ask route lists a cloud model,
// a Mac model and Apple's on-device model, each answered by a scripted provider with its own probe.
// Synthetic data only.

let askZone = TimeZone(identifier: "UTC")!

/// A Keeper-form recording ID on device "dev", session 1, epoch "e1", starting at `page`.
func askID(_ page: UInt32) -> String { "dev:1:e1:\(page):0" }

func askNoon(_ day: String) -> Date { ISO8601DateFormatter().date(from: day + "T12:00:00Z")! }

/// Passages held in memory: question words ORed, more distinct words first, then the later day first.
final class AskIndex: PassageIndexReading, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [IndexedPassage] = []
    private var saved: [String: Int] = [:]
    private var generation: UInt64 = 0
    var complete = true

    /// A recording's passages on one day, one per text, ten seconds apart from ordinal `first`.
    func add(_ id: String, day: String, _ texts: [String], from first: Int = 0) {
        let parts = id.split(separator: ":")
        let revision = "\(parts[3]):\(parts[3]):1"
        lock.withLock {
            generation += 1
            saved[id] = saved[id, default: 1]
            let version = "v\(saved[id, default: 1])"
            for (offset, text) in texts.enumerated() {
                let ordinal = first + offset
                rows.append(IndexedPassage(recordingID: id, ordinal: ordinal, startOffset: Double(ordinal) * 10,
                                           endOffset: Double(ordinal) * 10 + 9, day: day,
                                           date: askNoon(day).addingTimeInterval(Double(ordinal) * 10), text: text,
                                           hash: "\(id)#\(ordinal)#\(text)", sourceRevision: revision, version: version))
            }
        }
    }

    /// A re-transcription changing one passage: the recording's version moves on.
    func replace(_ id: String, ordinal: Int, text: String) {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.recordingID == id && $0.ordinal == ordinal }) else { return }
            generation += 1
            rows[index].text = text
            rows[index].hash = "\(id)#\(ordinal)#\(text)"
            saved[id, default: 1] += 1
            for row in rows.indices where rows[row].recordingID == id { rows[row].version = "v\(saved[id, default: 1])" }
        }
    }

    /// Gives one passage a covered span its recording's other passages don't have: they then disagree on
    /// provenance.
    func setSpan(_ id: String, ordinal: Int, _ span: DateInterval?) {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.recordingID == id && $0.ordinal == ordinal }) else { return }
            generation += 1
            rows[index].span = span
        }
    }

    /// A re-transcription that changes the recording's pages: every passage gets the new revision, and the
    /// recording's version moves on.
    func setRevision(_ id: String, _ revision: String) {
        lock.withLock {
            generation += 1
            saved[id, default: 1] += 1
            for row in rows.indices where rows[row].recordingID == id {
                rows[row].sourceRevision = revision
                rows[row].version = "v\(saved[id, default: 1])"
            }
        }
    }

    /// Each recording's transcript source as the index holds it now.
    func sources(of ids: Set<String>) -> [String: TranscriptSource] {
        lock.withLock {
            var result: [String: TranscriptSource] = [:]
            for id in ids {
                guard let row = rows.first(where: { $0.recordingID == id }),
                      let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: row.sourceRevision,
                                                            span: row.span, version: row.version) else { continue }
                result[id] = source
            }
            return result
        }
    }

    func timeZone() async -> TimeZone { askZone }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        let wanted = Set(terms.flatMap(QueryTerms.words))
        let (all, generation, complete) = lock.withLock { (rows, self.generation, self.complete) }
        let scored = all
            .filter { days?.contains($0.day) ?? true }
            .map { ($0, Set(QueryTerms.words($0.text)).intersection(wanted).count) }
            .filter { $0.1 > 0 }
            .sorted { ($0.1, $0.0.day, $1.0.recordingID, -$0.0.ordinal) > ($1.1, $1.0.day, $0.0.recordingID, -$1.0.ordinal) }
        return IndexedPassageRead(passages: Array(scored.dropFirst(offset).prefix(limit).map(\.0)), complete: complete,
                                  generation: generation)
    }

    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        let wanted = QueryTerms.words(name)
        let (all, generation) = lock.withLock { (rows, self.generation) }
        var found: [IndexedMention] = []
        for row in all where days?.contains(row.day) ?? true {
            let words = QueryTerms.words(row.text)
            guard !wanted.isEmpty, words.count >= wanted.count else { continue }
            if (0...(words.count - wanted.count)).contains(where: { Array(words[$0..<($0 + wanted.count)]) == wanted }) {
                found.append(IndexedMention(passages: [row]))
            }
        }
        return IndexedMentionRead(mentions: Array(found.prefix(limit)), complete: true, generation: generation)
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        let (all, generation) = lock.withLock { (rows, self.generation) }
        let found = all.filter { $0.recordingID == id && ordinals.contains($0.ordinal) }.sorted { $0.ordinal < $1.ordinal }
        return IndexedPassageRead(passages: found, complete: true, generation: generation)
    }

    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        lock.withLock { saved.filter { recordingIDs.contains($0.key) }.mapValues { "v\($0)" } }
    }
}

/// Private marks the test can change between questions.
final class SwitchableMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String>
    private var reason: String?

    init(_ ids: Set<String> = []) { self.ids = ids }

    func set(_ ids: Set<String>) { lock.withLock { self.ids = ids } }
    func setUnavailable(_ reason: String?) { lock.withLock { self.reason = reason } }

    func privateRecordings(among ids: Set<String>) async -> Set<String> { lock.withLock { ids.intersection(self.ids) } }
    func unavailable() async -> String? { lock.withLock { reason } }
    /// Judges sources read with the text as `StoredPrivacyMarks` does for an untrusted one: Private.
    func privateRecordings(among ids: Set<String>, snapshots: [String: TranscriptSource]) async -> Set<String> {
        let marked = lock.withLock { ids.intersection(self.ids) }
        return marked.union(ids.filter { snapshots[$0]?.untrusted == true })
    }
}

/// The history in memory, with every write atomic, and a switch that makes every write fail as a full disk does.
actor MemoryAskStore: AskHistoryStore {
    struct Full: Error {}

    private var chatList: [String: AskChat] = [:]
    private var questions: [String: AskTurn] = [:]
    private var answers: [String: AskAnswer] = [:]
    private var starList: [StarredPassage] = []
    var failsWrites = false

    func setFailsWrites(_ fails: Bool) { failsWrites = fails }

    func chats() -> [AskChat] { chatList.values.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) } }

    func turns(inChat chatID: String) -> [AskTurn] {
        questions.values.filter { $0.chatID == chatID }.sorted { $0.position < $1.position }.map { turn in
            var turn = turn
            turn.answer = answers[turn.id]
            return turn
        }
    }

    func turn(_ id: String) -> AskTurn? {
        guard var turn = questions[id] else { return nil }
        turn.answer = answers[id]
        return turn
    }

    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) throws -> AskTurn {
        if failsWrites { throw Full() }
        if let newChat {
            chatList[newChat.id] = newChat
        } else {
            guard chatList[turn.chatID] != nil else { throw AskHistoryNotFound(id: turn.chatID) }
            chatList[turn.chatID]?.updated = turn.asked
        }
        var stored = turn
        stored.answer = nil
        // The next position in the chat, in the same actor step as the insert, as `AssistantStore` does.
        stored.position = (questions.values.filter { $0.chatID == turn.chatID }.map(\.position).max() ?? -1) + 1
        questions[turn.id] = stored
        return stored
    }

    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) throws {
        if failsWrites { throw Full() }
        guard let question = questions[turnID] else { throw AskHistoryNotFound(id: turnID) }
        answers[turnID] = answer
        chatList[question.chatID]?.updated = answer.answered
    }

    func deleteChat(_ chatID: String) throws {
        if failsWrites { throw Full() }
        chatList[chatID] = nil
        for (id, turn) in questions where turn.chatID == chatID {
            questions[id] = nil
            answers[id] = nil
        }
    }

    func star(_ star: StarredPassage) throws {
        if failsWrites { throw Full() }
        starList.removeAll { $0.recordingID == star.recordingID && $0.offset == star.offset }
        starList.append(star)
    }

    func unstar(recordingID: String, offset: TimeInterval) throws {
        if failsWrites { throw Full() }
        starList.removeAll { $0.recordingID == recordingID && $0.offset == offset }
    }

    func toggleStar(_ star: StarredPassage) throws -> Bool {
        if failsWrites { throw Full() }
        if starList.contains(where: { $0.recordingID == star.recordingID && $0.offset == star.offset }) {
            starList.removeAll { $0.recordingID == star.recordingID && $0.offset == star.offset }
            return false
        }
        starList.append(star)
        return true
    }

    func stars() -> [StarredPassage] { starList.sorted { $0.created > $1.created } }
}

/// IDs in order, so tests can name them.
final class AskCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    func id() -> String { lock.withLock { next += 1; return "id-\(next)" } }
}

/// Phrase search over fixed hits.
struct FixedPhrases: PhraseSearching {
    var hits: [PhraseHit]
    /// Whether the transcript index holds recordings carried over from an older index (no passages).
    var indexOnly = false
    func hasIndexOnlyRecordings() async throws -> Bool { indexOnly }
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        let words = Set(QueryTerms.words(text))
        return Array(hits.filter { !words.isDisjoint(with: QueryTerms.words($0.snippet)) }.prefix(limit))
    }
}

/// A history whose chat reads wait until `parties` readers have arrived, so concurrent follow-ups all read
/// the chat before any of them stores its question: the race a store-allocated position must survive.
actor BarrierAskStore: AskHistoryStore {
    let inner = MemoryAskStore()
    private let parties: Int
    private var arrived = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(parties: Int) { self.parties = parties }

    func chats() async throws -> [AskChat] { await inner.chats() }
    func turns(inChat chatID: String) async throws -> [AskTurn] {
        let turns = await inner.turns(inChat: chatID)
        arrived += 1
        if arrived >= parties {
            for continuation in waiting { continuation.resume() }
            waiting = []
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        return turns
    }
    func turn(_ id: String) async throws -> AskTurn? { await inner.turn(id) }
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn { try await inner.addQuestion(turn, newChat: newChat) }
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws { try await inner.saveAnswer(answer, forTurn: turnID) }
    func deleteChat(_ chatID: String) async throws { try await inner.deleteChat(chatID) }
    func star(_ star: StarredPassage) async throws { try await inner.star(star) }
    func unstar(recordingID: String, offset: TimeInterval) async throws { try await inner.unstar(recordingID: recordingID, offset: offset) }
    func toggleStar(_ star: StarredPassage) async throws -> Bool { try await inner.toggleStar(star) }
    func stars() async throws -> [StarredPassage] { await inner.stars() }
}

/// Phrase search over many fixed hits, honouring the limit, recording each limit asked for.
final class PagedPhrases: PhraseSearching, @unchecked Sendable {
    private let lock = NSLock()
    private let hits: [PhraseHit]
    private var asked: [Int] = []
    private let indexOnly: Bool
    init(_ hits: [PhraseHit], indexOnly: Bool = false) {
        self.hits = hits
        self.indexOnly = indexOnly
    }
    var limits: [Int] { lock.withLock { asked } }
    func hasIndexOnlyRecordings() async throws -> Bool { indexOnly }
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        lock.withLock { asked.append(limit) }
        let words = Set(QueryTerms.words(text))
        return Array(hits.filter { !words.isDisjoint(with: QueryTerms.words($0.snippet)) }.prefix(limit))
    }
}

/// A cloud API, a Mac and the phone. Ask's route lists the cloud first, as an owner who chose it would.
let askConfig = """
    { "schema": 1, "monthlyBudgetUSD": 10,
      "providers": [
        { "id": "apple", "kind": "apple-foundation-models", "name": "Apple on device",
          "models": [{ "id": "system", "name": "Apple on-device model", "context": 4096, "maxOutput": 512, "json": "object" }] },
        { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid",
          "auth": "x-api-key",
          "models": [{ "id": "big", "context": 200000, "maxOutput": 8192, "json": "schema", "price": { "in": 2, "out": 10 } }] },
        { "id": "mac", "kind": "openai-chat-completions", "name": "My Mac", "baseURL": "http://studio.local:11434/v1",
          "auth": "none", "price": { "in": 0, "out": 0 }, "models": [{ "id": "llama", "context": 32000 }] } ],
      "routes": { "ask": ["cloud/big", "mac/llama", "apple/system"] } }
    """

/// Every switch open: cloud and Mac allowed for Ask, in the background too, with a key saved.
let everythingAllowed = RoutingState(
    policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)],
    savedCredentials: ["cloud"])

/// The probes of each provider, by ID.
struct AskProbes {
    let apple = ScriptProbe()
    let cloud = ScriptProbe()
    let mac = ScriptProbe()

    var offPhoneRequests: Int { cloud.requests.count + mac.requests.count }
}

func askRouter(apple: [ScriptStep], unavailable: String? = nil, probes: AskProbes) throws -> ModelRouter {
    let catalog = try ModelCatalog.resolve(defaults: Data(askConfig.utf8), user: nil)
    let byID: [String: ScriptProbe] = ["apple": probes.apple, "cloud": probes.cloud, "mac": probes.mac]
    let factory: ProviderFactory = { spec in
        let script: [ScriptStep] = spec.id == "apple" ? apple : [.text("Off-phone text"), .finish]
        let available: ProviderAvailability = spec.id == "apple" ? unavailable.map(ProviderAvailability.unavailable) ?? .available
            : .available
        return ScriptedModelProvider(spec: spec, script: script, available: available, probe: byID[spec.id] ?? ScriptProbe())
    }
    let factories = Dictionary(uniqueKeysWithValues: ProviderKind.known.map { ($0, factory) })
    return ModelRouter(registry: ModelRegistry(catalog: catalog, factories: factories), state: everythingAllowed)
}

struct AskWorld {
    let index = AskIndex()
    let marks = SwitchableMarks()
    let store = MemoryAskStore()
    let probes = AskProbes()
    let ids = AskCounter()
    var today = "2026-11-30"

    func engine(apple: [ScriptStep], unavailable: String? = nil, phrases: (any PhraseSearching)? = nil) throws -> AskEngine {
        let now = askNoon(today)
        let ids = ids
        return AskEngine(retriever: PassageRetriever(index: index, marks: marks, now: { now }),
                         model: OnDeviceAskModel(router: try askRouter(apple: apple, unavailable: unavailable, probes: probes)),
                         history: store, phrases: phrases, now: { now }, makeID: { ids.id() })
    }
}

/// Every event of a run, and the turn it ended with.
func collect(_ run: AskRun) async -> (events: [AskEvent], turn: AskTurn?) {
    var events: [AskEvent] = []
    for await event in run.events { events.append(event) }
    return (events, await run.finished())
}

/// The text of every message the model was sent.
func sentText(_ request: ModelRequest?) -> String {
    (request?.messages ?? []).map(\.text).joined(separator: "\n") + "\n" + (request?.system ?? "")
}

/// Waits up to two seconds for `condition`.
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

/// Phrase search as the transcript index runs it: a hit only when the query's words appear next to each
/// other, in order, in the snippet. Honours the limit.
struct ExactPhrases: PhraseSearching {
    var hits: [PhraseHit]
    var indexOnly = false
    func hasIndexOnlyRecordings() async throws -> Bool { indexOnly }
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        let wanted = QueryTerms.words(text)
        return Array(hits.filter { AskCitations.contains($0.snippet, quote: text) && !wanted.isEmpty }.prefix(limit))
    }
}
