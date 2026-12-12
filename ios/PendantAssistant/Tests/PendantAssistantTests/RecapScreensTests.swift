import Foundation
@testable import PendantAssistant
import PendantModels
import Testing

// Phase 4b-2: what the Recaps screens decide, on Linux. A tap on an alert opens the history and then its entry on top
// of whatever is open; a passage plays only from a row that may play; history and entries are read with the privacy
// index brought up to date first, and only when the marks can't judge; a stale read shows nothing Private (lines,
// answers, citation numbers and quotes are withheld, and only a current read may say an entry is gone); an entry's
// page orders its parts, says why anything is hidden, explains a prompt no model answered with the passages offered
// and the phrase search, and never claims there were no recordings; the schedule editor keeps the owner's edits
// across a read, saves an untouched time as stored, and checks a draft as the store will. Synthetic data only.

private let screenOriginals = [
    recapPublic: AskSourceProvenance(revision: "10:10:1", version: "v1", span: nil),
    recapOther: AskSourceProvenance(revision: "20:20:1", version: "v1", span: nil)
]

/// An entry as a charging run would store it, with the provenance its sources were read under.
private func screenEntry(_ id: String, kind: RecapKind = .recap, state: RecapEntryState = .ready, title: String = "Morning recap",
                         prompt: String = "", occurrence: String = "2026-12-02", coveredDay: String = "2026-12-01",
                         created: Date = recapDate("2026-12-02 07:05"), notify: Bool = false, modelID: String? = "apple/system",
                         body: RecapBody) -> RecapEntry {
    var entry = RecapEntry(id: id, scheduleID: "s-" + id, occurrence: occurrence, kind: kind, title: title, prompt: prompt,
                           coveredDay: coveredDay, due: recapDate("2026-12-02 07:00"), created: created, updated: created,
                           trigger: .wake, state: state, writer: "apple/system#recap-1", modelID: modelID, fingerprint: "fp",
                           notifyPending: notify, body: body)
    entry.body.provenance = screenOriginals.filter { entry.body.recordings.contains($0.key) }
    return entry
}

/// A recap with a summary line on one recording and a to-do and a follow-up on the other, stored out of order.
private let screenRecapBody = RecapBody(items: [
    RecapItem(section: .followUps, text: "Follow up with Rowan", sources: [recapDay[3].source(quote: "follow up")]),
    RecapItem(section: .summary, text: "Lantern festival planning", sources: [recapDay[0].source(quote: "lantern festival")]),
    RecapItem(section: .todos, text: "Call the plumber", sources: [recapDay[2].source(quote: "call the plumber")]),
])

private let screenAnswerBody = RecapBody(answer: "Ninety dollars [1].",
                                         citations: [RecapCitation(number: 1, source: recapDay[1].source(quote: "lantern budget"))],
                                         answerSources: [recapPublic])

private func screenBook(_ store: MemoryRecapStore, marks: SwitchableMarks) -> RecapBook {
    let clock = AskCounter()
    return RecapBook(store: store, index: EmptyRecapIndex(), marks: marks, calendar: recapCalendar(),
                     now: { recapDate("2026-12-02 09:00") }, makeID: { clock.id() })
}

/// An hour and minute as a list, to compare.
private func hourMinute(_ time: (hour: Int, minute: Int)) -> [Int] { [time.hour, time.minute] }

/// Counts the privacy index refreshes a read asked for.
private final class RefreshCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

// MARK: Navigation

@Test func anAlertsTapOpensTheHistoryThenItsEntryOnTop() {
    #expect(RecapRoute.pages(for: .entry("A-1")) == [.history, .entry("A-1")])
    #expect(RecapRoute.pages(for: .history) == [.history])
    let link = PassageLink(recordingID: recapPublic, offset: 42)
    #expect(RecapRoute.playing(link) == .passage(recordingID: recapPublic, offset: 42))
}

@Test func anAlertCarriesARouteAndAnOpaqueIDOnly() {
    let entry = RecapAlertRoute.entry("6F1C2D3E-0000-4000-8000-00000000ABCD")
    #expect(entry.userInfo == ["keeper.recaps.route": "entry", "keeper.recaps.entry": "6F1C2D3E-0000-4000-8000-00000000ABCD"])
    #expect(RecapAlertRoute(userInfo: entry.userInfo as [AnyHashable: Any]) == entry)
    #expect(RecapAlertRoute(userInfo: RecapAlertRoute.history.userInfo as [AnyHashable: Any]) == .history)
    // Other alerts (sync, the 9 pm summary, the reminder to reopen Keeper) are not recap alerts: their taps are left alone.
    #expect(RecapAlertRoute(userInfo: [:]) == nil)
    #expect(RecapAlertRoute(userInfo: ["kind": "daily-summary"]) == nil)
    #expect(RecapAlertRoute(userInfo: ["keeper.recaps.route": "share"]) == nil)
    // An entry ID Keeper couldn't have made opens the history instead.
    let bads: [Any] = ["", "../etc", "id with spaces", String(repeating: "a", count: 65), 7, "é"]
    for bad in bads {
        #expect(RecapAlertRoute(userInfo: ["keeper.recaps.route": "entry", "keeper.recaps.entry": bad]) == .history)
    }
    #expect(RecapAlertRoute(userInfo: ["keeper.recaps.route": "entry"]) == .history)
}

// MARK: Reads

@Test func historyRefreshesThePrivacyIndexOnlyWhenTheMarksCantJudge() async throws {
    let store = MemoryRecapStore()
    let marks = SwitchableMarks()
    let book = screenBook(store, marks: marks)
    _ = try await store.storeRecapEntry(screenEntry("e1", body: screenRecapBody), stillCurrent: { true })
    let refreshes = RefreshCount()
    let read = try await book.history(refreshingIndex: { refreshes.add() })
    #expect(refreshes.value == 0)
    #expect(read.first?.items.compactMap(\.text).count == 3)
    // A stale index: the refresh runs first, and once it brings the marks up to date the lines show.
    marks.setUnavailable("Still checking")
    let refreshed = try await book.history(refreshingIndex: { refreshes.add(); marks.setUnavailable(nil) })
    #expect(refreshes.value == 1)
    #expect(refreshed.first?.items.compactMap(\.text).count == 3)
    // A refresh that can't help still leaves every line hidden.
    marks.setUnavailable("Still checking")
    let still = try await book.history(refreshingIndex: { refreshes.add() })
    #expect(refreshes.value == 2)
    #expect(still.first?.items.allSatisfy { $0.text == nil } == true)
}

@Test func anEntryIsLookedUpAfreshAndADeletedOneIsGone() async throws {
    let store = MemoryRecapStore()
    let marks = SwitchableMarks()
    let book = screenBook(store, marks: marks)
    _ = try await store.storeRecapEntry(screenEntry("e1", body: screenRecapBody), stillCurrent: { true })
    guard case .found(let listing) = try await book.lookUp("e1", refreshingIndex: {}) else {
        Issue.record("e1 not found")
        return
    }
    #expect(listing.id == "e1")
    #expect(try await book.lookUp("unknown", refreshingIndex: {}) == .gone)
    try await book.deleteEntry("e1")
    #expect(try await book.lookUp("e1", refreshingIndex: {}) == .gone)
    #expect(try await book.history(refreshingIndex: {}).isEmpty)
}

@Test func aStaleReadShowsNothingPrivateAndOnlyACurrentReadSaysGone() async throws {
    let store = MemoryRecapStore()
    let marks = SwitchableMarks()
    let book = screenBook(store, marks: marks)
    _ = try await store.storeRecapEntry(screenEntry("e1", body: screenRecapBody), stillCurrent: { true })
    _ = try await store.storeRecapEntry(screenEntry("p1", kind: .prompt, title: "Budget", prompt: "What was the budget?",
                                                   body: screenAnswerBody), stillCurrent: { true })

    // Nothing read yet: a spinner, never another entry's words.
    var read = RemindersRead<RecapEntryLookup>()
    #expect(read.screen(revision: 0) == .loading)
    let token = read.beginRead()
    read.loaded(try await book.lookUp("p1", refreshingIndex: {}), token: token, revision: 0)
    guard case .shown(let fresh) = read.screen(revision: 0) else {
        Issue.record("not shown")
        return
    }
    #expect(fresh.answer == "Ninety dollars [1]." && fresh.citations.map(\.number) == [1])
    #expect(fresh.citations.first?.source.quote == nil && fresh.citations.first?.source.changed == true)
    #expect(fresh.heldBackNote == nil && fresh.marksNote == nil)
    #expect(fresh.prompt == "What was the budget?")

    // A Private mark asked for since (the revision moved): the answer and its citation numbers are withheld.
    guard case .shown(let stale) = read.screen(revision: 1) else {
        Issue.record("not shown while stale")
        return
    }
    #expect(stale.answer == nil && stale.citations.isEmpty)
    #expect(stale.heldBackNote == RecapScreenWording.waitingForMarks)
    #expect(stale.marksNote == RecapScreenWording.checkingMarks)
    #expect(stale.title == "Budget" && stale.prompt == "What was the budget?")

    // Set aside (Keeper left the foreground, or recaps changed): withheld until the next read lands.
    read.invalidate()
    guard case .shown(let setAside) = read.screen(revision: 0) else {
        Issue.record("not shown while set aside")
        return
    }
    #expect(setAside.answer == nil)

    // Gone only by a read under the current marks.
    var gone = RemindersRead<RecapEntryLookup>()
    let goneToken = gone.beginRead()
    gone.loaded(.gone, token: goneToken, revision: 0)
    #expect(gone.screen(revision: 0) == .gone)
    #expect(gone.screen(revision: 1) == .loading)

    // The history withholds every line, quote and answer while stale.
    var history = RemindersRead<[RecapEntryListing]>()
    let historyToken = history.beginRead()
    history.loaded(try await book.history(refreshingIndex: {}), token: historyToken, revision: 0)
    #expect(history.shown(revision: 0)?.flatMap(\.items).compactMap(\.text).count == 3)
    let withheld = try #require(history.shown(revision: 1))
    #expect(withheld.flatMap(\.items).allSatisfy { $0.text == nil })
    #expect(withheld.flatMap(\.items).flatMap(\.sources).allSatisfy { $0.content == .timeOnly })
    #expect(withheld.allSatisfy { $0.answer == nil && $0.citations.isEmpty && $0.heldBack })
    #expect(withheld.map(\.title).sorted() == ["Budget", "Morning recap"])
}

@Test func aLateReadIsDroppedForTheLatestOne() async throws {
    var read = RemindersRead<RecapEntryLookup>()
    let first = read.beginRead()
    let second = read.beginRead()
    #expect(read.loaded(.gone, token: first, revision: 0) == false)
    #expect(read.screen(revision: 0) == .loading)
    #expect(!read.isCurrent(first) && read.isCurrent(second))
}

// MARK: An entry's page

@Test func anEntrysPartsAreInOrderAndAPrivateRecordingsLinesAreHidden() async throws {
    let store = MemoryRecapStore()
    let marks = SwitchableMarks()
    let book = screenBook(store, marks: marks)
    let entry = screenEntry("e1", body: screenRecapBody)
    let content = RecapEntryContent(await book.listing(entry), privacyKnown: true)
    #expect(content.parts.map(\.section) == [.summary, .todos, .followUps])
    #expect(content.parts.map(\.title) == ["Summary", "To-dos", "Follow-ups"])
    #expect(content.coveredDay == "2026-12-01" && !content.coversUpToRun)
    #expect(content.origin == RecapScreenWording.origin("apple/system"))
    #expect(content.stateMessage == nil && content.searchQuery == nil && content.heldBackNote == nil)
    // Every source of a public recording may play (here it reads "source changed": the index has no passage).
    let rows = content.parts.flatMap(\.lines).flatMap(\.sources)
    #expect(rows.allSatisfy { RecapEntryContent.plays($0) && RecapRoute.playing($0) != nil })

    marks.set([recapOther])
    let marked = RecapEntryContent(await book.listing(entry), privacyKnown: true)
    let lines = marked.parts.flatMap(\.lines)
    #expect(lines.map(\.text) == ["Lantern festival planning", "Call the plumber", nil])
    #expect(marked.heldBackNote == RecapScreenWording.heldBack)
    // A Private recording's source shows its time only, with no play button.
    let hidden = try #require(lines.last?.sources.first)
    #expect(hidden.quote == nil && !hidden.changed && RecapRoute.playing(hidden) == nil)
    #expect(RecapScreenWording.status(of: await book.listing(entry)) == "Ready, some parts hidden")

    marks.set([])
    marks.setUnavailable("Still checking")
    let unknown = RecapEntryContent(await book.listing(entry), privacyKnown: true)
    #expect(unknown.parts.flatMap(\.lines).allSatisfy { $0.text == nil })
    #expect(unknown.marksNote == RecapWording.marksUnknown)
    #expect(unknown.parts.flatMap(\.lines).flatMap(\.sources).allSatisfy { RecapRoute.playing($0) == nil })
    #expect(RecapScreenWording.status(of: await book.listing(entry)) == "Hidden until Keeper has checked your Private marks")
}

@Test func aPromptNoModelAnsweredSaysWhyOffersPassagesAndPhraseSearch() async throws {
    let book = screenBook(MemoryRecapStore(), marks: SwitchableMarks())
    let body = RecapBody(offered: [recapDay[1].source(quote: "lantern budget")], noModelReason: "Apple Intelligence is off",
                         searchQuery: "lantern budget")
    let entry = screenEntry("p1", kind: .prompt, state: .noModel, title: "Budget", prompt: "What was the lantern budget?",
                            occurrence: "2026-12-01", modelID: nil, body: body)
    let content = RecapEntryContent(await book.listing(entry), privacyKnown: true)
    #expect(content.searchQuery == "lantern budget")
    #expect(content.offered.count == 1)
    #expect(content.coversUpToRun)
    let message = try #require(content.stateMessage)
    #expect(message.contains("Apple Intelligence is off"))
    #expect(message.contains("These passages hold its words."))
    #expect(message.contains("search your transcripts"))
    #expect(content.origin == nil)
    #expect(RecapScreenWording.status(of: await book.listing(entry)) == "No on-device model")

    // Unanswered with nothing offered: says so, and still offers the search.
    let none = screenEntry("p2", kind: .prompt, state: .unanswered, title: "Budget", prompt: "What was the lantern budget?",
                           modelID: nil, body: RecapBody(searchQuery: "lantern budget"))
    let unanswered = RecapEntryContent(await book.listing(none), privacyKnown: true)
    #expect(unanswered.stateMessage?.contains("No passage Keeper may read holds its words.") == true)
    #expect(unanswered.searchQuery == "lantern budget")

    // A ready answer never offers the search.
    let ready = screenEntry("p3", kind: .prompt, title: "Budget", prompt: "What was the lantern budget?", body: screenAnswerBody)
    #expect(RecapEntryContent(await book.listing(ready), privacyKnown: true).searchQuery == nil)
}

@Test func anEmptyResultNeverClaimsThereWereNoRecordings() async throws {
    let book = screenBook(MemoryRecapStore(), marks: SwitchableMarks())
    let recap = screenEntry("e1", state: .nothingToRecap, body: RecapBody())
    let content = RecapEntryContent(await book.listing(recap), privacyKnown: true)
    #expect(content.stateMessage == RecapScreenWording.nothingForRecap)
    #expect(RecapScreenWording.nothingForRecap.contains("or nothing in them stood out"))
    #expect(RecapScreenWording.status(of: await book.listing(recap)) == "Nothing came up")
    let prompt = screenEntry("p1", kind: .prompt, state: .nothingToRecap, title: "Budget", prompt: "Budget?", body: RecapBody())
    #expect(RecapScreenWording.status(of: await book.listing(prompt)) == "Nothing to answer from")
    // History rows carry the title, the day and a status line: never a line, an answer or a quote.
    let row = RecapHistoryRow(await book.listing(screenEntry("e2", body: screenRecapBody)))
    #expect(row.title == "Morning recap" && row.coveredDay == "2026-12-01" && row.status == "Ready")
}

@Test func anAnswerHiddenByAMarkHidesItsCitationNumbersToo() async throws {
    let marks = SwitchableMarks()
    let book = screenBook(MemoryRecapStore(), marks: marks)
    let entry = screenEntry("p1", kind: .prompt, title: "Budget", prompt: "What was the budget?", body: screenAnswerBody)
    #expect(RecapScreenWording.status(of: await book.listing(entry)) == "Answered")
    marks.set([recapPublic])
    let listing = await book.listing(entry)
    let content = RecapEntryContent(listing, privacyKnown: true)
    #expect(content.answer == nil && content.citations.isEmpty)
    #expect(content.stateMessage == RecapScreenWording.hiddenAnswer)
    #expect(RecapScreenWording.status(of: listing) == "Answer hidden")
}

// MARK: Schedules

@Test func newSchedulesStartFromKeepersDefaults() {
    let calendar = recapCalendar("America/Chicago")
    let recap = RecapScheduleDraft(new: .recap, in: calendar)
    #expect(recap.title == RecapWording.recapTitle && recap.coverage == .previousDay && recap.weekdays == RecapScheduleRules.everyDay)
    #expect(hourMinute(recap.hourAndMinute(in: calendar)) == [7, 0] && !recap.hasEdits)
    let prompt = RecapScheduleDraft(new: .prompt, in: calendar)
    #expect(prompt.title.isEmpty && prompt.coverage == .sameDay && hourMinute(prompt.hourAndMinute(in: calendar)) == [21, 0])
    #expect(prompt.problem(among: [], in: calendar) == .title)
    var named = prompt
    named.title = "Evening"
    #expect(named.problem(among: [], in: calendar) == .prompt)
    named.prompt = "What did I promise today?"
    #expect(named.problem(among: [], in: calendar) == nil)
    named.toggle(weekday: 1)
    named.toggle(weekday: 9)
    #expect(named.weekdays == Set(2...7))
    for day in 2...7 { named.toggle(weekday: day) }
    #expect(named.problem(among: [], in: calendar) == .days)
    named.title = String(repeating: "x", count: RecapScheduleRules.maximumTitle + 1)
    #expect(named.problem(among: [], in: calendar) == .title)
    #expect(named.titleCount == RecapScheduleRules.maximumTitle + 1)
}

@Test func theEditorChecksASecondRecapAndTheScheduleLimit() async throws {
    let calendar = recapCalendar()
    let book = screenBook(MemoryRecapStore(), marks: SwitchableMarks())
    let recap = try await book.addRecap()
    #expect(RecapScheduleDraft(new: .recap, in: calendar).problem(among: [recap], in: calendar) == .secondRecap)
    // The stored recap edited is not a second one.
    var edit = RecapScheduleDraft(recap, in: calendar)
    edit.toggle(weekday: 1)
    #expect(edit.problem(among: [recap], in: calendar) == nil)
    var schedules = [recap]
    for index in 1..<RecapScheduleRules.maximumSchedules {
        schedules.append(try await book.addPrompt(title: "P\(index)", prompt: "Q\(index)?", hour: 21, minute: 0))
    }
    let board = RecapScheduleBoard(schedules)
    #expect(!board.canAddPrompt && !board.canAddRecap && board.prompts.count == RecapScheduleRules.maximumSchedules - 1)
    var extra = RecapScheduleDraft(new: .prompt, in: calendar)
    extra.title = "One more"
    extra.prompt = "Anything?"
    #expect(extra.problem(among: schedules, in: calendar) == .tooMany)
    #expect(RecapScreenWording.problem(.tooMany).contains("\(RecapScheduleRules.maximumSchedules)"))
    // A stored one can still be edited at the limit.
    var last = RecapScheduleDraft(schedules[schedules.count - 1], in: calendar)
    last.title = "Renamed"
    #expect(last.problem(among: schedules, in: calendar) == nil)
    #expect(board.schedule(schedules[1].id) == schedules[1] && board.recap == recap)
    #expect(RecapScheduleBoard([]).isEmpty && RecapScheduleBoard([]).canAddRecap)
}

@Test func aReadWhileEditingKeepsTheOwnersEditsAndFollowsTheRest() async throws {
    let calendar = recapCalendar("Europe/Berlin")
    let book = screenBook(MemoryRecapStore(), marks: SwitchableMarks())
    let stored = try await book.addPrompt(title: "Evening", prompt: "What did I promise?", hour: 21, minute: 15,
                                          weekdays: Set(2...6), coverage: .sameDay)
    var draft = RecapScheduleDraft(stored, in: calendar)
    #expect(hourMinute(draft.hourAndMinute(in: calendar)) == [21, 15])
    draft.prompt = "What did I promise today?"
    #expect(draft.hasEdits && draft.promptTouched && !draft.titleTouched)

    // Elsewhere, the schedule was renamed, retimed and turned off.
    var elsewhere = stored
    elsewhere.title = "Night"
    elsewhere.hour = 22
    elsewhere.enabled = false
    draft.follow(elsewhere, in: calendar)
    #expect(draft.title == "Night" && draft.prompt == "What did I promise today?" && !draft.enabled)
    #expect(hourMinute(draft.hourAndMinute(in: calendar)) == [22, 15])
    let saved = draft.schedule(onto: elsewhere, in: calendar, now: recapDate("2026-12-02 09:00"))
    #expect(saved.title == "Night" && saved.prompt == "What did I promise today?" && saved.hour == 22 && !saved.enabled)
    #expect(saved.weekdays == Set(2...6) && saved.coverage == .sameDay)

    // Another schedule's read is ignored.
    var other = stored
    other.id = "another"
    other.title = "Other"
    draft.follow(other, in: calendar)
    #expect(draft.title == "Night")

    // Only the time picker, once changed, writes a new time.
    draft.time = RecapScheduleDraft.pickerDate(hour: 6, minute: 45, in: calendar)
    #expect(draft.timeTouched && hourMinute(draft.hourAndMinute(in: calendar)) == [6, 45])
    #expect(draft.schedule(onto: elsewhere, in: calendar, now: Date()).hour == 6)
}

@Test func anUntouchedTimeIsSavedAsStoredInAnyZone() async throws {
    // The picker can't show 2:30 on a day it is skipped; the draft's fixed reference day has no change, and an
    // untouched picker never rewrites what was stored.
    let book = screenBook(MemoryRecapStore(), marks: SwitchableMarks())
    let stored = try await book.addRecap(hour: 2, minute: 30)
    for zone in ["America/Chicago", "Australia/Lord_Howe", "Asia/Kolkata", "UTC"] {
        let calendar = recapCalendar(zone)
        var draft = RecapScheduleDraft(stored, in: calendar)
        draft.toggle(weekday: 4)
        let saved = draft.schedule(onto: stored, in: calendar, now: Date())
        #expect(saved.hour == 2 && saved.minute == 30, "\(zone)")
        #expect(!draft.timeTouched)
    }
}

@Test func daysAreSaidPlainlyInThePhonesOrder() {
    let symbols = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    #expect(RecapScreenWording.days(RecapScheduleRules.everyDay, symbols: symbols, firstWeekday: 1) == "Every day")
    #expect(RecapScreenWording.days(Set(2...6), symbols: symbols, firstWeekday: 1) == "Weekdays")
    #expect(RecapScreenWording.days([1, 7], symbols: symbols, firstWeekday: 2) == "Weekends")
    #expect(RecapScreenWording.days([1, 3, 5], symbols: symbols, firstWeekday: 1) == "Sun, Tue, Thu")
    #expect(RecapScreenWording.days([1, 3, 5], symbols: symbols, firstWeekday: 2) == "Tue, Thu, Sun")
    #expect(RecapScreenWording.orderedWeekdays(firstWeekday: 2) == [2, 3, 4, 5, 6, 7, 1])
    #expect(RecapScreenWording.orderedWeekdays(firstWeekday: 0) == [1, 2, 3, 4, 5, 6, 7])
    #expect(RecapScreenWording.coverage(.previousDay) == "Reads the day before")
}

@Test func recapsWordingIsKeepersOwnAndPlain() {
    let all = [RecapScreenWording.timingNote, RecapScreenWording.recapNote, RecapScreenWording.promptNote,
               RecapScreenWording.alertsFooter, RecapScreenWording.alertsDenied, RecapScreenWording.alertsAsk,
               RecapScreenWording.emptyHistoryWithSchedules, RecapScreenWording.emptyHistoryNoSchedules,
               RecapScreenWording.noSchedulesMessage, RecapScreenWording.deleteEntryMessage, RecapScreenWording.deleteScheduleMessage]
    for text in all {
        #expect(!text.contains("http") && !text.contains("Limitless") && !text.lowercased().contains("cloud"), "\(text)")
    }
    // Charging timing is best effort, and missed runs appear quietly on open.
    #expect(RecapScreenWording.timingNote.contains("charging"))
    #expect(RecapScreenWording.timingNote.contains("appears quietly the next time you open Keeper"))
    // The alert never says what an entry holds.
    #expect(RecapScreenWording.alertsFooter.contains("never its words"))
}

/// The index is current at the start of a read. A sync makes it stale during the source check.
private actor RecapMarksChangingDuringRead: PrivacyMarks {
    private var stale = false

    func unavailable() async -> String? { stale ? "Still checking" : nil }

    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        stale = true
        return ids
    }
}

@Test func recapScreensWaitWhenThePrivacyIndexChangesDuringARead() async throws {
    let store = MemoryRecapStore()
    _ = try await store.storeRecapEntry(screenEntry("p1", kind: .prompt, body: screenAnswerBody), stillCurrent: { true })
    func book() -> RecapBook {
        RecapBook(store: store, index: EmptyRecapIndex(), marks: RecapMarksChangingDuringRead(), calendar: recapCalendar())
    }
    // Each read starts with fresh marks. Both pages must know to retry when the archive changes.
    let history = try await book().history(refreshingIndex: {})
    let row = try #require(history.first)
    #expect(row.marksUnavailable == "Still checking")
    #expect(row.heldBack && row.answer == nil && row.citations.isEmpty)
    guard case .found(let entry) = try await book().lookUp("p1", refreshingIndex: {}) else {
        Issue.record("Missing prompt")
        return
    }
    #expect(entry.marksUnavailable == "Still checking")
    #expect(entry.heldBack && entry.answer == nil && entry.citations.isEmpty)
    let current = screenBook(store, marks: SwitchableMarks())
    let recovered = try await current.history(refreshingIndex: {})
    #expect(recovered.first?.answer == screenAnswerBody.answer)
}

@Test func backgroundingDiscardsAnOutstandingRecapRefresh() async throws {
    let book = screenBook(MemoryRecapStore(), marks: SwitchableMarks())
    let listing = await book.listing(screenEntry("p1", kind: .prompt, body: screenAnswerBody))
    var read = RemindersRead<RecapEntryLookup>()
    let first = read.beginRead()
    read.loaded(.found(listing), token: first, revision: 0)
    let manual = read.beginRead()
    read.invalidate(discardPending: true)
    let accepted = read.loaded(.found(listing), token: manual, revision: 0)
    #expect(!accepted)
    #expect(!read.isCurrent(manual))
    guard case .shown(let hidden) = read.screen(revision: 0) else {
        Issue.record("Missing withheld entry")
        return
    }
    #expect(hidden.answer == nil && hidden.citations.isEmpty)
    let fresh = read.beginRead()
    read.loaded(.found(listing), token: fresh, revision: 0)
    #expect(read.current(revision: 0) == .found(listing))
}
