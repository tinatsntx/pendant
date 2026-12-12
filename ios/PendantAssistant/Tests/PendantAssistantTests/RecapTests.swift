import Foundation
@testable import PendantAssistant
import PendantModels
import PendantModelsTesting
import Testing

// Phase 4b-1: the recap and scheduled-prompt core, on Linux. Schedules run at local time across daylight saving and
// never before they start; the model's items and citations are checked by hand; the extractive recap quotes its own
// passages; a prompt with no on-device model says why and hands over to phrase search; the router can only ever pick
// the model on this iPhone; history hides what is Private now; notification text never carries transcript words.
// Synthetic data only.

func recapCalendar(_ zone: String = "UTC") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

func recapDate(_ text: String, zone: String = "UTC") -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: text)!
}

func recapTiming(hour: Int = 7, minute: Int = 0, weekdays: Set<Int> = RecapScheduleRules.everyDay,
                 coverage: RecapCoverage = .previousDay, start: Date = .distantPast, id: String = "s") -> RecapTiming {
    RecapTiming(scheduleID: id, hour: hour, minute: minute, weekdays: weekdays, coverage: coverage, start: start, enabled: true)
}

/// A model that answers each request with the next scripted reply, or fails as scripted. It records every request.
final class RecapScriptModel: RecapModelSource, @unchecked Sendable {
    enum Step { case reply(String), fail(ModelError), cut(String) }
    private let lock = NSLock()
    private var steps: [Step]
    private var sent: [ModelRequest] = []
    let ready: Bool

    init(_ steps: [Step], ready: Bool = true) {
        self.steps = steps
        self.ready = ready
    }

    var requests: [ModelRequest] { lock.withLock { sent } }

    func status() async -> AskModelStatus {
        ready ? .ready(AskDestination(locality: .onDevice, model: ModelRef(provider: "apple", model: "system"), modelName: "Apple"))
            : .unavailable("Needs iOS 26 or later")
    }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
        let step = lock.withLock { () -> Step in
            sent.append(request)
            return steps.isEmpty ? .fail(.unavailable("no more steps")) : steps.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.answeredBy(ModelRef(provider: "apple", model: "system"), .onDevice))
            switch step {
            case .reply(let text):
                continuation.yield(.event(.text(text)))
                continuation.yield(.event(.finished(.complete)))
                continuation.finish()
            case .cut(let text):
                continuation.yield(.event(.text(text)))
                continuation.yield(.event(.finished(.length)))
                continuation.finish()
            case .fail(let error):
                continuation.finish(throwing: error)
            }
        }
    }
}

func recapReply(_ items: [(section: String, text: String, passage: Int, quote: String)]) -> String {
    let encoded = items.map { item -> [String: Any] in
        ["section": item.section, "text": item.text, "passage": item.passage, "quote": item.quote]
    }
    return String(decoding: try! JSONSerialization.data(withJSONObject: ["items": encoded]), as: UTF8.self)
}

let recapPublic = "dev:1:e1:10:0", recapOther = "dev:1:e1:20:0"

private let recapOriginals = [
    recapPublic: AskSourceProvenance(revision: "10:10:1", version: "v1", span: nil),
    recapOther: AskSourceProvenance(revision: "20:20:1", version: "v1", span: nil)
]

/// A day with a decision, a to-do, a follow-up and a lesson, on two recordings.
let recapDay: [TodoPassage] = [
    todoPassage(0, "Morning, the lantern festival planning starts today.", recording: recapPublic),
    todoPassage(1, "We decided the lantern budget is ninety dollars.", recording: recapPublic),
    todoPassage(2, "I need to call the plumber tomorrow about the leak.", recording: recapPublic),
    todoPassage(3, "I will follow up with Rowan about the lantern volunteers.", recording: recapOther),
    todoPassage(4, "Next time we should book the hall earlier.", recording: recapOther),
]

// MARK: Schedules

@Test func aScheduleIsCheckedBeforeItIsSaved() throws {
    let date = recapDate("2026-12-01 09:00")
    let recap = RecapSchedule(id: "r", kind: .recap, title: "  Morning   recap ", prompt: "ignored", hour: 7, minute: 0,
                              created: date, updated: date, start: date)
    let checked = try RecapScheduleRules.checked(recap, among: [])
    #expect(checked.title == "Morning recap")
    #expect(checked.prompt.isEmpty)
    #expect(throws: RecapScheduleInvalid.secondRecap) {
        try RecapScheduleRules.checked(RecapSchedule(id: "r2", kind: .recap, title: "Again", hour: 8, minute: 0, created: date,
                                                     updated: date, start: date), among: [checked])
    }
    // The same recap saved again is not a second one.
    #expect(try RecapScheduleRules.checked(checked, among: [checked]) == checked)
    func prompt(_ text: String, hour: Int = 20, minute: Int = 0, days: Set<Int> = [2]) -> RecapSchedule {
        RecapSchedule(id: "p", kind: .prompt, title: "Prompt", prompt: text, hour: hour, minute: minute, weekdays: days,
                      created: date, updated: date, start: date)
    }
    #expect(throws: RecapScheduleInvalid.prompt) { try RecapScheduleRules.checked(prompt("   "), among: []) }
    #expect(throws: RecapScheduleInvalid.prompt) {
        try RecapScheduleRules.checked(prompt(String(repeating: "a", count: RecapScheduleRules.maximumPrompt + 1)), among: [])
    }
    #expect(throws: RecapScheduleInvalid.time) { try RecapScheduleRules.checked(prompt("What?", hour: 24), among: []) }
    #expect(throws: RecapScheduleInvalid.time) { try RecapScheduleRules.checked(prompt("What?", minute: 60), among: []) }
    #expect(throws: RecapScheduleInvalid.days) { try RecapScheduleRules.checked(prompt("What?", days: []), among: []) }
    #expect(throws: RecapScheduleInvalid.days) { try RecapScheduleRules.checked(prompt("What?", days: [0]), among: []) }
    let many = (0..<RecapScheduleRules.maximumSchedules).map { index -> RecapSchedule in
        var other = prompt("What \(index)?")
        other.id = "other-\(index)"
        return other
    }
    #expect(throws: RecapScheduleInvalid.tooMany) { try RecapScheduleRules.checked(prompt("One more?"), among: many) }
    // The timing kept outside the store has no title and no prompt.
    let timing = try RecapScheduleRules.checked(prompt("What did Rowan say?"), among: []).timing
    let encoded = String(decoding: try JSONEncoder().encode(timing), as: UTF8.self)
    #expect(!encoded.contains("Rowan") && !encoded.contains("Prompt"))
}

@Test func runsAreDueAtLocalTimeOnChosenDaysAndNeverBeforeTheyStart() {
    let calendar = recapCalendar()
    // 2026-12-01 is a Tuesday (weekday 3).
    let start = recapDate("2026-12-01 09:00")
    let daily = recapTiming(start: start)
    let due = RecapTimes.due(daily, after: recapDate("2026-11-28 00:00"), through: recapDate("2026-12-04 08:00"), calendar: calendar)
    // Saved at 9:00 for 7:00: the first run is the next morning, and the week before is never back-filled.
    #expect(due.map(\.key) == ["2026-12-02", "2026-12-03", "2026-12-04"])
    #expect(due.map(\.coveredDay) == ["2026-12-01", "2026-12-02", "2026-12-03"])
    #expect(due.first?.due == recapDate("2026-12-02 07:00"))
    #expect(RecapTimes.next(daily, after: recapDate("2026-12-01 09:00"), calendar: calendar)?.due == recapDate("2026-12-02 07:00"))
    #expect(RecapTimes.next(daily, after: recapDate("2026-12-02 07:00"), calendar: calendar)?.due == recapDate("2026-12-03 07:00"))

    let evenings = recapTiming(hour: 20, minute: 30, weekdays: [2, 6], coverage: .sameDay)
    let some = RecapTimes.due(evenings, after: recapDate("2026-11-30 00:00"), through: recapDate("2026-12-06 23:00"), calendar: calendar)
    // Monday and Friday only, reading their own day.
    #expect(some.map(\.key) == ["2026-11-30", "2026-12-04"])
    #expect(some.map(\.coveredDay) == ["2026-11-30", "2026-12-04"])
    #expect(RecapTimes.next(evenings, after: recapDate("2026-12-01 00:00"), calendar: calendar)?.key == "2026-12-04")

    var off = daily
    off.enabled = false
    #expect(RecapTimes.next(off, after: start, calendar: calendar) == nil)
    #expect(RecapTimes.due(off, after: start, through: recapDate("2026-12-09 00:00"), calendar: calendar).isEmpty)
    #expect(RecapTimes.nextDue([off, evenings, daily], after: recapDate("2026-12-03 08:00"), calendar: calendar)
            == recapDate("2026-12-04 07:00"))
    #expect(RecapTimes.nextDue([off], after: start, calendar: calendar) == nil)
    #expect(RecapTimes.previousDay(before: "2026-03-01") == "2026-02-28")
}

/// 7:00 stays 7:00 local across a change of clocks; a time the day skips still runs that day, once; a time the day has
/// twice runs once.
@Test func runsFollowLocalTimeAcrossDaylightSaving() {
    let chicago = recapCalendar("America/Chicago")
    let morning = recapTiming()
    let spring = RecapTimes.due(morning, after: recapDate("2026-03-07 00:00", zone: "America/Chicago"),
                                through: recapDate("2026-03-09 12:00", zone: "America/Chicago"), calendar: chicago)
    #expect(spring.map(\.key) == ["2026-03-07", "2026-03-08", "2026-03-09"])
    #expect(spring.allSatisfy { chicago.component(.hour, from: $0.due) == 7 && chicago.component(.minute, from: $0.due) == 0 })
    // The night clocks went forward is an hour short.
    #expect(spring[1].due.timeIntervalSince(spring[0].due) == 23 * 3600)

    let skipped = recapTiming(hour: 2, minute: 30)
    let gap = RecapTimes.due(skipped, after: recapDate("2026-03-07 12:00", zone: "America/Chicago"),
                             through: recapDate("2026-03-08 12:00", zone: "America/Chicago"), calendar: chicago)
    #expect(gap.map(\.key) == ["2026-03-08"])
    #expect(RecapTimes.localDay(gap[0].due, calendar: chicago) == "2026-03-08")
    #expect(gap[0].due > recapDate("2026-03-08 01:00", zone: "America/Chicago"))
    #expect(gap[0].due < recapDate("2026-03-08 05:00", zone: "America/Chicago"))

    let twice = recapTiming(hour: 1, minute: 30)
    let fall = RecapTimes.due(twice, after: recapDate("2026-10-31 12:00", zone: "America/Chicago"),
                              through: recapDate("2026-11-02 12:00", zone: "America/Chicago"), calendar: chicago)
    #expect(fall.map(\.key) == ["2026-11-01", "2026-11-02"])
    let autumn = RecapTimes.due(morning, after: recapDate("2026-10-31 00:00", zone: "America/Chicago"),
                                through: recapDate("2026-11-02 12:00", zone: "America/Chicago"), calendar: chicago)
    #expect(autumn.allSatisfy { chicago.component(.hour, from: $0.due) == 7 })
    #expect(autumn[1].due.timeIntervalSince(autumn[0].due) == 25 * 3600)
}

// MARK: The recap

@Test func theModelsRecapItemsAreCheckedOneByOne() {
    let chunk = TodoExtraction.chunks(recapDay, digest: todoDigest)[0]
    let reply = recapReply([
        ("highlights", "The lantern budget was set at ninety dollars", 2, "lantern budget is ninety"),
        ("todos", "Call the plumber", 3, "call the plumber"),
        ("weather", "Unknown section", 1, "lantern festival"),
        ("todos", "Invented", 999, "invented"),
        ("followUps", "Quote not in its passage", 4, "the plumber"),
        ("summary", String(repeating: "word ", count: 60), 1, "lantern festival"),
        ("improvements", "Book earlier", 5, "the"),
    ])
    let items = RecapExtraction.items(fromReply: reply, chunk: chunk, passages: recapDay)
    #expect(items?.map(\.text) == ["The lantern budget was set at ninety dollars", "Call the plumber"])
    #expect(items?.first?.sources.first?.recordingID == recapPublic)
    #expect(items?.first?.sources.first?.ordinal == 1)
    #expect(items?.first?.sources.first?.quote == "lantern budget is ninety")
    #expect(RecapExtraction.items(fromReply: "Here is your recap", chunk: chunk, passages: recapDay) == nil)
    #expect(RecapExtraction.items(fromReply: "```json\n{\"items\": []}\n```", chunk: chunk, passages: recapDay) == [])
}

@Test func theExtractiveRecapQuotesItsOwnPassages() {
    let items = RecapExtraction.extractive(recapDay, isAction: { $0.lowercased().contains("need to") })
    func texts(_ section: RecapSection) -> [String] { items.filter { $0.section == section }.map(\.text) }
    #expect(texts(.highlights) == ["We decided the lantern budget is ninety dollars"])
    #expect(texts(.todos) == ["I need to call the plumber tomorrow about the leak"])
    #expect(texts(.followUps) == ["I will follow up with Rowan about the lantern volunteers"])
    #expect(texts(.improvements) == ["Next time we should book the hall earlier"])
    let summary = items.first { $0.section == .summary }
    #expect(summary?.text.hasPrefix("Talked about: lantern") == true)
    // Every item quotes words its own passage says.
    for item in items {
        for source in item.sources {
            let passage = recapDay.first { $0.recordingID == source.recordingID && $0.ordinal == source.ordinal }
            #expect(passage.map { AskCitations.contains($0.text, quote: source.quote) } == true, "\(item.text)")
        }
    }
}

@Test func mergingFoldsRepeatsAndCapsEachPart() {
    let source = recapDay[2].source(quote: "call the plumber")
    let other = recapDay[1].source(quote: "lantern budget")
    let repeated = [RecapItem(section: .todos, text: "Call the plumber!", sources: [source])]
    let again = [RecapItem(section: .todos, text: "call the plumber", sources: [other])]
    let merged = RecapExtraction.merge([repeated, again])
    #expect(merged.count == 1)
    #expect(merged[0].sources == [source, other])
    let many = (0..<20).map { RecapItem(section: .highlights, text: "Highlight \($0)", sources: [source]) }
    #expect(RecapExtraction.merge([many]).count == RecapExtraction.limits[.highlights])
    // Parts come in order, the summary first.
    let mixed = RecapExtraction.merge([[RecapItem(section: .improvements, text: "Earlier", sources: [source]),
                                        RecapItem(section: .summary, text: "About lanterns", sources: [source])]])
    #expect(mixed.map(\.section) == [.summary, .improvements])
    #expect(RecapExtraction.modelChunks(count: 3) == [0, 1, 2])
    #expect(RecapExtraction.modelChunks(count: 20).count == RecapExtraction.maximumModelChunks)
    #expect(RecapExtraction.modelChunks(count: 20).contains(0) && RecapExtraction.modelChunks(count: 20).contains(19))
}

@Test func theRecapWriterUsesTheModelAndFallsBackWithoutLosingTheDay() async throws {
    let isAction: (String) -> Bool = { $0.lowercased().contains("need to") }
    let good = RecapScriptModel([.reply(recapReply([("todos", "Call the plumber", 3, "call the plumber")]))])
    let written = try await RecapWriter.recap(recapDay, status: await good.status(), source: good, background: true,
                                              isAction: isAction, digest: todoDigest)
    #expect(written.state == .ready)
    #expect(written.body.items.map(\.text) == ["Call the plumber"])
    #expect(written.writer == "apple/system#recap-1")
    #expect(written.modelID == "apple/system")
    #expect(!written.retryLater)
    let request = try #require(good.requests.first)
    #expect(request.feature == .suggestions && request.background)
    #expect(request.sources == .recordings([recapPublic, recapOther]))

    // A refusal or an unusable answer: the extractive engine writes it, kept as the model's, so it is not asked again.
    let cut = RecapScriptModel([.cut("{\"items\": [")])
    let unusable = try await RecapWriter.recap(recapDay, status: await cut.status(), source: cut, background: true,
                                               isAction: isAction, digest: todoDigest)
    #expect(unusable.writer == "apple/system#recap-1" && !unusable.retryLater)
    #expect(unusable.body.items.contains { $0.section == .todos })

    // Busy: written extractively meanwhile, under the extractive writer, and asked again later.
    let busy = RecapScriptModel([.fail(.unavailable("Model assets are not ready"))])
    let later = try await RecapWriter.recap(recapDay, status: await busy.status(), source: busy, background: true,
                                            isAction: isAction, digest: todoDigest)
    #expect(later.writer == RecapWriterKey.extractive(.recap) && later.retryLater)
    #expect(later.body.notices == [.simplerMethod])

    // No model: the extractive recap, saying so, never another route.
    let none = RecapScriptModel([], ready: false)
    let extractive = try await RecapWriter.recap(recapDay, status: await none.status(), source: none, background: true,
                                                 isAction: isAction, digest: todoDigest)
    #expect(none.requests.isEmpty)
    #expect(extractive.writer == RecapWriterKey.extractive(.recap))
    #expect(extractive.body.notices == [.simplerMethod])
    #expect(extractive.body.items.count >= 4)

    let empty = try await RecapWriter.recap([], status: await good.status(), source: good, background: true, isAction: isAction,
                                            digest: todoDigest)
    #expect(empty.state == .nothingToRecap && empty.body == RecapBody())
}

// MARK: A scheduled prompt

@Test func aPromptIsAnsweredWithCheckedCitations() async throws {
    let prompt = "What did we decide about the lantern budget?"
    let selection = RecapPromptRun.selection(prompt: prompt, passages: recapDay)
    #expect(selection.chosen.contains(1))
    #expect(!selection.partial)
    let model = RecapScriptModel([.reply("Ninety dollars [2 \"lantern budget is ninety\"], said once [9 \"nothing\"].")])
    let written = try await RecapWriter.prompt(prompt, passages: recapDay, day: "2026-12-02", timeZone: todoZone,
                                               status: await model.status(), source: model, background: false)
    #expect(written.state == .ready)
    #expect(written.body.answer == "Ninety dollars [2], said once.")
    #expect(written.body.citations.map(\.number) == [2])
    #expect(written.body.citations.first?.source.recordingID == recapPublic)
    #expect(written.body.citations.first?.source.ordinal == 1)
    #expect(Set(written.body.answerSources) == [recapPublic, recapOther])
    #expect(written.body.notices.isEmpty)
    #expect(written.writer == "apple/system#prompt-1")
    let request = try #require(model.requests.first)
    #expect(request.feature == .suggestions && !request.background)
    #expect(request.messages.map(\.text).joined().contains(prompt))

    let ungrounded = RecapScriptModel([.reply("Ninety dollars.")])
    let plain = try await RecapWriter.prompt(prompt, passages: recapDay, day: "2026-12-02", timeZone: todoZone,
                                             status: await ungrounded.status(), source: ungrounded, background: false)
    #expect(plain.body.notices == [.notGrounded])

    // A long day: only the passages that fit are sent, and the entry says so.
    let long = (0..<20).map { todoPassage($0, "Passage \($0) about the lantern budget and the harbor.") }
    let partial = RecapPromptRun.selection(prompt: prompt, passages: long)
    #expect(partial.partial && partial.chosen.count == RecapPromptRun.maximumPassages)
}

/// iOS 18 to 25, or Apple Intelligence off: a scheduled prompt says why, offers the passages holding its words and hands
/// its words to phrase search. Nothing else answers it.
@Test func withoutTheModelAPromptSaysWhyAndHandsOverToPhraseSearch() async throws {
    let none = RecapScriptModel([], ready: false)
    let written = try await RecapWriter.prompt("Who will follow up on the volunteers?", passages: recapDay, day: "2026-12-02",
                                               timeZone: todoZone, status: await none.status(), source: none, background: true)
    #expect(none.requests.isEmpty)
    #expect(written.state == .noModel)
    #expect(written.body.noModelReason == "Needs iOS 26 or later")
    #expect(written.body.searchQuery == "will follow volunteers")
    #expect(written.body.offered.map(\.ordinal) == [3])
    #expect(written.body.answer == nil)
    #expect(RecapWording.noModel("Needs iOS 26 or later").contains("Needs iOS 26 or later"))

    let busy = RecapScriptModel([.fail(.rateLimited(retryAfter: nil))])
    let later = try await RecapWriter.prompt("Who will follow up?", passages: recapDay, day: "2026-12-02", timeZone: todoZone,
                                             status: await busy.status(), source: busy, background: true)
    #expect(later.state == .unanswered && later.retryLater && later.writer == RecapWriterKey.extractive(.prompt))
    #expect(later.body.searchQuery == "will follow")
}

// MARK: On this iPhone only

let recapConfig = askConfig.replacingOccurrences(of: #""routes": { "ask": ["cloud/big", "mac/llama", "apple/system"] }"#,
                                                 with: #""routes": { "suggestions": ["cloud/big", "mac/llama", "apple/system"] }"#)

func recapRouter(apple: [ScriptStep], unavailable: String? = nil, probes: AskProbes) throws -> ModelRouter {
    let catalog = try ModelCatalog.resolve(defaults: Data(recapConfig.utf8), user: nil)
    #expect(catalog.route(for: .suggestions).map(\.provider) == ["cloud", "mac", "apple"])
    let byID: [String: ScriptProbe] = ["apple": probes.apple, "cloud": probes.cloud, "mac": probes.mac]
    let factory: ProviderFactory = { spec in
        let script: [ScriptStep] = spec.id == "apple" ? apple : [.text("Off-phone text"), .finish]
        let available: ProviderAvailability = spec.id == "apple" ? unavailable.map(ProviderAvailability.unavailable) ?? .available
            : .available
        return ScriptedModelProvider(spec: spec, script: script, available: available, probe: byID[spec.id] ?? ScriptProbe())
    }
    let factories = Dictionary(uniqueKeysWithValues: ProviderKind.known.map { ($0, factory) })
    let open = RoutingState(policies: [.suggestions: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)],
                            savedCredentials: ["cloud"])
    return ModelRouter(registry: ModelRegistry(catalog: catalog, factories: factories), state: open)
}

@Test func theRouterOnlyEverPicksTheOnDeviceModelForRecaps() async throws {
    let probes = AskProbes()
    let source = OnDeviceRecapModel(router: try recapRouter(apple: [.text(recapReply([("todos", "Call the plumber", 3, "call the plumber")])),
                                                                    .finish], probes: probes), background: true)
    guard case .ready(let destination) = await source.status() else {
        Issue.record("no model")
        return
    }
    #expect(destination.model == ModelRef(provider: "apple", model: "system"))
    let written = try await RecapWriter.recap(recapDay, status: .ready(destination), source: source, background: true,
                                              isAction: { _ in false }, digest: todoDigest)
    #expect(written.body.items.map(\.text) == ["Call the plumber"])
    #expect(probes.apple.requests.count == 1)
    #expect(probes.offPhoneRequests == 0)
    #expect(source.context.includesPrivateMaterial && source.context.feature == .suggestions)

    let none = AskProbes()
    let off = OnDeviceRecapModel(router: try recapRouter(apple: [], unavailable: "Apple Intelligence is off", probes: none), background: false)
    #expect(await off.status() == .unavailable("Apple Intelligence is off"))
    let prompt = try await RecapWriter.prompt("What about the plumber?", passages: recapDay, day: "2026-12-02", timeZone: todoZone,
                                              status: await off.status(), source: off, background: false)
    #expect(prompt.state == .noModel && prompt.body.noModelReason == "Apple Intelligence is off")
    #expect(none.offPhoneRequests == 0 && none.apple.requests.isEmpty)
}

// MARK: History and wording

@Test func aPrivateRecordingsPartsAreRemovedFromABody() {
    let body = RecapBody(items: [RecapItem(section: .todos, text: "Call the plumber", sources: [recapDay[2].source(quote: "call the plumber")]),
                                 RecapItem(section: .followUps, text: "Follow up with Rowan", sources: [recapDay[3].source(quote: "follow up")])],
                         answer: "Ninety [1].", citations: [RecapCitation(number: 1, source: recapDay[1].source(quote: "lantern budget"))],
                         answerSources: [recapPublic], offered: [recapDay[2].source(quote: "plumber")], notices: [.notGrounded])
    #expect(body.recordings == [recapPublic, recapOther])
    let removed = body.removing([recapPublic])
    #expect(removed.items.map(\.text) == ["Follow up with Rowan"])
    #expect(removed.answer == nil && removed.citations.isEmpty && removed.answerSources.isEmpty && removed.offered.isEmpty)
    #expect(removed.notices == [.privateRemoved])
    #expect(removed.recordings == [recapOther])
    #expect(body.removing(["dev:1:e1:99:0"]) == body)
}

@Test func notificationTextCarriesCountsOnly() {
    let recap = RecapReady(entryID: "e1", scheduleID: "r", occurrence: "2026-12-02", kind: .recap, added: true, notify: true)
    let prompt = RecapReady(entryID: "e2", scheduleID: "p", occurrence: "2026-12-02", kind: .prompt, added: true, notify: true)
    let quiet = RecapReady(entryID: "e3", scheduleID: "q", occurrence: "2026-12-01", kind: .prompt, added: true, notify: false)
    #expect(RecapWording.notification(for: [recap]) == "Your morning recap is ready.")
    #expect(RecapWording.notification(for: [recap, prompt]) == "Your morning recap and 1 scheduled prompt are ready.")
    #expect(RecapWording.notification(for: [prompt]) == "1 scheduled prompt is ready.")
    #expect(RecapWording.notification(for: [quiet]) == nil)
    #expect(RecapWording.notification(for: []) == nil)
    var second = prompt
    second.entryID = "e4"
    #expect(RecapWording.notification(for: [prompt, second]) == "2 scheduled prompts are ready.")
}

/// Recap history in memory, with the store's rules: one entry per schedule and local date.
actor MemoryRecapStore: RecapStore {
    var schedules: [RecapSchedule] = []
    var entries: [RecapEntry] = []
    var deleted: [String: Set<String>] = [:]

    func recapSchedules() -> [RecapSchedule] { schedules.sorted { ($0.created, $0.id) < ($1.created, $1.id) } }
    func saveRecapSchedule(_ schedule: RecapSchedule) {
        schedules.removeAll { $0.id == schedule.id }
        schedules.append(schedule)
    }
    func deleteRecapSchedule(_ id: String) { schedules.removeAll { $0.id == id } }
    func recapEntries() -> [RecapEntry] { entries.sorted { ($0.due, $1.scheduleID) > ($1.due, $0.scheduleID) } }
    func recapEntry(_ id: String) -> RecapEntry? { entries.first { $0.id == id } }
    @discardableResult
    func storeRecapEntry(_ entry: RecapEntry, stillCurrent: @escaping @Sendable () -> Bool) throws -> RecapStored {
        guard stillCurrent() else { throw TodoPrivacyChanged() }
        if deleted[entry.scheduleID]?.contains(entry.occurrence) == true { throw RecapRunDeleted() }
        if let index = entries.firstIndex(where: { $0.scheduleID == entry.scheduleID && $0.occurrence == entry.occurrence }) {
            var kept = entry
            kept.id = entries[index].id
            kept.created = entries[index].created
            kept.trigger = entries[index].trigger
            kept.notifyPending = entries[index].notifyPending
            entries[index] = kept
            return RecapStored(id: kept.id, added: false)
        }
        entries.append(entry)
        return RecapStored(id: entry.id, added: true)
    }
    func deleteRecapEntry(_ id: String) {
        guard let entry = recapEntry(id) else { return }
        deleted[entry.scheduleID, default: []].insert(entry.occurrence)
        entries.removeAll { $0.id == id }
    }
    func deletedRecapRuns() -> [String: Set<String>] { deleted }
    func markRecapsAnnounced(_ ids: Set<String>) {
        for index in entries.indices where ids.contains(entries[index].id) { entries[index].notifyPending = false }
    }
    func recapEntryRecordings() -> Set<String> { entries.reduce(into: []) { $0.formUnion($1.body.recordings) } }
    @discardableResult
    func removeRecapText(_ removal: RecapRemoval) -> Int {
        var changed = 0
        for index in entries.indices {
            let body = removal.applying(to: entries[index].body)
            guard body != entries[index].body else { continue }
            entries[index].body = body
            entries[index].fingerprint = ""
            changed += 1
        }
        return changed
    }
}

/// An index that has no passage: every source reads "source changed" when allowed, its time only when Private.
struct EmptyRecapIndex: PassageIndexReading {
    func timeZone() async -> TimeZone { todoZone }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int, limit: Int) async throws -> IndexedPassageRead {
        IndexedPassageRead(passages: [], complete: true)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        IndexedMentionRead(mentions: [], complete: true)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        IndexedPassageRead(passages: [], complete: true)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { [:] }
}

@Test func theBookKeepsSchedulesAndHidesWhatIsPrivateNow() async throws {
    let store = MemoryRecapStore()
    let marks = SwitchableMarks()
    let clock = AskCounter()
    let book = RecapBook(store: store, index: EmptyRecapIndex(), marks: marks, calendar: recapCalendar(),
                         now: { recapDate("2026-12-01 09:00") }, makeID: { clock.id() })
    let recap = try await book.addRecap()
    #expect(recap.title == RecapWording.recapTitle && recap.coverage == .previousDay && recap.hour == 7)
    await #expect(throws: RecapScheduleInvalid.secondRecap) { try await book.addRecap(hour: 8) }
    let prompt = try await book.addPrompt(title: "Evening", prompt: "What did I promise today?", hour: 21, minute: 0)
    #expect(try await book.schedules().map(\.id) == [recap.id, prompt.id])
    #expect(try await book.nextDue() == recapDate("2026-12-01 21:00"))
    var retimed = prompt
    retimed.hour = 22
    let saved = try await book.update(retimed)
    #expect(saved.start == recapDate("2026-12-01 09:00") && saved.created == prompt.created)
    try await book.setEnabled(prompt.id, false)
    #expect(try await book.nextDue() == recapDate("2026-12-02 07:00"))
    try await book.deleteSchedule(prompt.id)
    #expect(try await book.schedules().map(\.id) == [recap.id])

    var entry = RecapEntry(id: "e1", scheduleID: recap.id, occurrence: "2026-12-02", kind: .recap, title: recap.title, prompt: "",
                           coveredDay: "2026-12-01", due: recapDate("2026-12-02 07:00"), created: recapDate("2026-12-02 07:05"),
                           updated: recapDate("2026-12-02 07:05"), trigger: .wake, state: .ready, writer: "apple/system#recap-1",
                           fingerprint: "fp", notifyPending: true,
                           body: RecapBody(items: [RecapItem(section: .todos, text: "Call the plumber",
                                                             sources: [recapDay[2].source(quote: "call the plumber")]),
                                                   RecapItem(section: .followUps, text: "Follow up with Rowan",
                                                             sources: [recapDay[3].source(quote: "follow up")])]))
    entry.body.provenance = recapOriginals.filter { entry.body.recordings.contains($0.key) }
    _ = try await store.storeRecapEntry(entry, stillCurrent: { true })
    #expect(try await book.pendingAnnouncements().map(\.entryID) == ["e1"])
    try await book.markAnnounced(["e1"])
    #expect(try await book.pendingAnnouncements().isEmpty)

    let shown = try #require(try await book.entry("e1"))
    #expect(shown.items.map(\.text) == ["Call the plumber", "Follow up with Rowan"])
    #expect(!shown.heldBack)
    marks.set([recapPublic])
    let marked = try #require(try await book.entry("e1"))
    #expect(marked.items.map(\.text) == [nil, "Follow up with Rowan"])
    #expect(marked.items[0].sources.map(\.content) == [.timeOnly])
    #expect(marked.heldBack)
    marks.set([])
    marks.setUnavailable("Still checking")
    let unknown = try #require(try await book.history().first)
    #expect(unknown.items.allSatisfy { $0.text == nil })
    #expect(unknown.marksUnavailable == "Still checking")
}

@Test func aFullyExtractiveFallbackNamesNoModel() async throws {
    for step in [RecapScriptModel.Step.cut("unfinished"), .reply("malformed")] {
        let model = RecapScriptModel([step])
        let result = try await RecapWriter.recap(recapDay, status: await model.status(), source: model, background: true,
                                                 isAction: { $0.contains("need to") }, digest: todoDigest)
        #expect(result.body.items.contains { $0.section == .todos })
        #expect(result.modelID == nil)
        #expect(result.body.notices.contains(.simplerMethod))
        #expect(result.writer == "apple/system#recap-1" && !result.retryLater)
    }
}

@Test func aWithheldAnswerAlsoWithholdsItsCitationNumbers() async {
    let marks = SwitchableMarks()
    let book = RecapBook(store: MemoryRecapStore(), index: EmptyRecapIndex(), marks: marks, calendar: recapCalendar())
    let date = recapDate("2026-12-02 07:00")
    let body = RecapBody(answer: "Ninety [1].", citations: [RecapCitation(number: 1, source: recapDay[1].source(quote: "lantern budget"))],
                         answerSources: [recapPublic, recapOther])
    var entry = RecapEntry(id: "e", scheduleID: "s", occurrence: "2026-12-02", kind: .prompt, title: "Budget",
                           prompt: "What was the budget?", coveredDay: "2026-12-01", due: date, created: date, updated: date,
                           trigger: .wake, state: .ready, writer: "apple/system#prompt-1", fingerprint: "fp", body: body)
    let missing = await book.listing(entry)
    #expect(missing.heldBack && missing.answer == nil && missing.citations.isEmpty)
    var removal = RecapRemoval(current: [])
    await removal.include(body, using: marks)
    let cleaned = removal.applying(to: body)
    #expect(cleaned.answer == nil && cleaned.citations.isEmpty && cleaned.recordings.isEmpty)
    #expect(cleaned.notices.contains(.privateRemoved))
    entry.body.provenance = recapOriginals.filter { entry.body.recordings.contains($0.key) }
    #expect(removal.applying(to: entry.body) == entry.body)
    let shown = await book.listing(entry)
    #expect(shown.answer == body.answer && shown.citations.count == 1)
    marks.set([recapOther])
    let hidden = await book.listing(entry)
    #expect(hidden.heldBack && hidden.answer == nil)
    #expect(hidden.citations.isEmpty)
}

@Test func skippedRecapTimeRunsAtTheFirstValidMinute() {
    let zone = "America/Chicago"
    let due = RecapTimes.nextDue([recapTiming(hour: 2, minute: 30)], after: recapDate("2026-03-07 12:00", zone: zone),
                                 calendar: recapCalendar(zone))
    #expect(due == recapDate("2026-03-08 03:00", zone: zone))
}

@Test func extractiveTopicsSpanModelChunkBoundaries() async throws {
    let padding = String(repeating: "in ", count: 900)
    let passages = [todoPassage(0, "Lantern " + padding), todoPassage(1, "Lantern " + padding)]
    try #require(TodoExtraction.chunks(passages, digest: todoDigest).count == 2)
    let model = RecapScriptModel([], ready: false)
    let result = try await RecapWriter.recap(passages, status: await model.status(), source: model, background: true,
                                             isAction: { _ in false }, digest: todoDigest)
    #expect(result.body.items.contains { $0.section == .summary && $0.text.contains("lantern") })
}

@Test func eachDisplayedTopicDependsOnItsRecording() throws {
    let topics = ["apricot", "bicycle", "cabbage", "dolphin", "elephant"]
    let passages = topics.enumerated().map { index, word in
        todoPassage(index, "\(word.capitalized). \(word.capitalized).", recording: "dev:1:e1:\(10 + index):0")
    }
    let body = RecapBody(items: RecapExtraction.extractive(passages, isAction: { _ in false }))
    let summary = try #require(body.items.first { $0.section == .summary })
    #expect(summary.sources.count == 3)
    for (index, word) in topics.enumerated() {
        #expect(summary.text.contains(word))
        let remaining = body.removing([passages[index].recordingID])
        #expect(!remaining.items.contains { $0.text.contains(word) })
    }
}

@Test func aModelRecapDependsOnUnquotedRecordingsInItsInput() async throws {
    let model = RecapScriptModel([.reply(recapReply([("summary", "Lantern planning with Rowan", 1, "lantern festival")]))])
    let result = try await RecapWriter.recap(recapDay, status: await model.status(), source: model, background: true,
                                             isAction: { _ in false }, digest: todoDigest)
    let item = try #require(result.body.items.first)
    #expect(item.sources.map(\.recordingID) == [recapPublic])
    #expect(result.body.recordings.contains(recapOther))
    #expect(result.body.removing([recapOther]).items.isEmpty)
    let book = RecapBook(store: MemoryRecapStore(), index: EmptyRecapIndex(), marks: SwitchableMarks([recapOther]), calendar: recapCalendar())
    let date = recapDate("2026-12-02 07:00")
    var entry = RecapEntry(id: "e", scheduleID: "s", occurrence: "2026-12-02", kind: .recap, title: "Morning",
                           prompt: "", coveredDay: "2026-12-01", due: date, created: date, updated: date, trigger: .wake,
                           state: .ready, writer: result.writer, fingerprint: "fp", body: result.body)
    entry.body.provenance = recapOriginals.filter { entry.body.recordings.contains($0.key) }
    let hidden = await book.listing(entry)
    #expect(hidden.heldBack && hidden.items.allSatisfy { $0.text == nil })
}

@Test func recapKeysUseTheLocalGregorianDayRegardlessOfThePhoneCalendar() throws {
    var phone = Calendar(identifier: .buddhist)
    phone.timeZone = try #require(TimeZone(identifier: "Asia/Bangkok"))
    // Local midnight has passed, but UTC is still in December.
    let after = recapDate("2026-12-31 17:05")
    let morning = try #require(RecapTimes.next(recapTiming(), after: after, calendar: phone))
    #expect(morning.due == recapDate("2027-01-01 00:00"))
    #expect(morning.key == "2027-01-01")
    #expect(morning.coveredDay == "2026-12-31")
    let prompt = recapTiming(hour: 0, minute: 30, coverage: .sameDay)
    let runs = RecapTimes.due(prompt, after: after, through: recapDate("2026-12-31 17:31"), calendar: phone)
    #expect(runs.map(\.due) == [recapDate("2026-12-31 17:30")])
    #expect(runs.map(\.key) == ["2027-01-01"])
    #expect(runs.map(\.coveredDay) == ["2027-01-01"])
}

@Test func aPromptAnswerRequiresTrustworthyCitations() async throws {
    let index = AskIndex()
    let marks = SwitchableMarks()
    let book = RecapBook(store: MemoryRecapStore(), index: index, marks: marks, calendar: recapCalendar())
    let day = "2026-12-01"
    let lines = ["The festival is at noon.", "The budget is ninety dollars."]
    index.add(recapPublic, day: day, lines)
    let passages = try await index.passages(ofRecording: recapPublic, ordinals: 0...1).passages
    try #require(passages.count == 2)
    let citations = passages.map { passage in
        var source = todoPassage(passage.ordinal, passage.text, recording: recapPublic).source(quote: passage.text)
        source.passageHash = passage.hash
        source.recordingRevision = passage.sourceRevision
        return RecapCitation(number: passage.ordinal + 1, source: source)
    }
    let date = recapDate("2026-12-02 07:00")
    let body = RecapBody(answer: "Noon [1], ninety dollars [2].", citations: citations, answerSources: [recapPublic])
    var entry = RecapEntry(id: "e", scheduleID: "s", occurrence: "2026-12-02", kind: .prompt, title: "Festival",
                           prompt: "When and how much?", coveredDay: day, due: date, created: date, updated: date,
                           trigger: .wake, state: .ready, writer: "apple/system#prompt-1", fingerprint: "fp", body: body)
    entry.body.provenance = recapOriginals.filter { entry.body.recordings.contains($0.key) }
    let shown = await book.listing(entry)
    #expect(shown.answer == body.answer && !shown.heldBack)
    #expect(shown.citations.map { $0.source.content } == lines.map { TodoSourceListing.Content.quote($0) })

    // The recording ID is still public, but the two passages now disagree about the span it covers.
    index.setSpan(recapPublic, ordinal: 1, DateInterval(start: askNoon(day), duration: 60))
    let judged = await TodoBook.listings(citations.map(\.source), index: index, marks: marks)
    try #require(judged.map(\.content) == [.timeOnly, .timeOnly])
    let hidden = await book.listing(entry)
    #expect(hidden.heldBack)
    #expect(hidden.answer == nil)
    #expect(hidden.citations.isEmpty)
}
