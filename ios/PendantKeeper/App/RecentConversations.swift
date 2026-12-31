import Foundation
import PendantAssistant
import PendantAudio
import PendantConversations
import PendantModels
import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI
import UIKit

extension RecentConversation {
    var possiblePlayback: Bool {
        notes?.title.hasPrefix("Likely playback · ") == true ||
        PlaybackTimes.saved.overlaps(from: start, through: end) ||
        passages.contains { MeetingSignal.likelyPlayback($0.text) }
    }
}

struct MeetingRoute: Hashable {
    let day: String
    let anchor: PassageAnchor
}

struct ConversationDayRoute: Hashable {
    let day: String
}

enum Meetings {
    static func reader(_ store: TranscriptStore) async throws -> ConversationCardReader {
        guard let privacy = KeeperPrivacy.shared else { throw HandoffRefusal.stale }
        if await privacy.marks.unavailable() != nil { await KeeperAutomation.todayPrivacyRefresh.run() }
        try Task.checkCancellation()
        let support = try SyncJournalStore.defaultDirectory()
        return ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: privacy.marks)
    }

    static func writer() async -> ConversationWriter {
        let apple = (try? KeeperPrivacy.shared?.library.loadCatalog())?.provider("apple").map { AppleOnDeviceProvider(spec: $0) }
        return ConversationWriter(provider: apple)
    }

    static func days(_ zone: TimeZone) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = zone
        format.dateFormat = "yyyy-MM-dd"
        let now = Date()
        return [now, calendar.date(byAdding: .day, value: -1, to: now)].compactMap { $0.map { format.string(from: $0) } }
    }
}

private struct MeetingRead: Equatable {
    let active: Bool
    let revision: Int
    let refresh: Int
}

struct RecentConversations: View {
    let store: TranscriptStore
    let refresh: Int
    var earlierDay: String? = nil
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var phase
    @State private var rows: [RecentConversation] = []
    @State private var written: RecentConversation?
    @State private var loaded: MeetingRead?
    @State private var preview: MeetingRead?
    @State private var unavailable = false
    @State private var retry = 0
    @State private var dayChange = 0
    @State private var earlier: [String] = []
    @State private var showingOlderDay: String?
    @State private var queued = 0
    @State private var recentQueued: Int?
    @State private var lastTranscribedAt: Date?
    @State private var lastTranscribedRecordingStart: Date?
    @State private var speechIssue: String?
    @State private var setup = false
    #if KEEPER_AI_NETWORK
    @AppStorage("keeper.meetingAutomation.lastSave") private var lastSave: Double = 0
    @State private var drafted: Set<String> = []
    #endif
    @AppStorage("keeper.transcription.minimumDurationSeconds") private var skipUnder: Double = 0

    private var read: MeetingRead {
        let state = KeeperAIState.shared
        return MeetingRead(active: phase == .active && state.privacyReadable && KeeperMedia.isUnlocked,
                           revision: state.privacyRevision, refresh: refresh &+ dayChange &+ retry &+ automation.notesRevision)
    }

    private var idle: Bool {
        read.active && engine.linkReadsAllowed && !engine.exporting && !engine.diskFull && !engine.recoveryNeeded
    }

    var body: some View {
        let key = read
        let latest = rows.first
        if earlierDay == nil {
            Section {
                status
            }
            .sheet(isPresented: $setup) {
                NavigationStack {
                    List {
                        KeeperSpeechLanguageSection()
                        Section {
                            Button("Allow on-device speech recognition") {
                                let language = KeeperTranscriptionLanguage.shared.choice(for: nil).transcriptionLocale
                                Task {
                                    speechIssue = try? await OnDeviceTranscriber(language).prepareAutomaticSpeech()
                                    automation.retryRecent()
                                    setup = false
                                }
                            }
                        } footer: {
                            Text("For the standard speech recognizer, allow Speech Recognition once. If access was denied, turn it on in Settings → Privacy & Security → Speech Recognition.")
                        }
                    }
                    .navigationTitle("Automatic transcription")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { setup = false; automation.retryRecent() } }
                }
            }
            #if KEEPER_AI_NETWORK
            if #available(iOS 26.0, *) {
                MeetingSetupRows { retry &+= 1 }
                    .task(id: lastSave) { drafted = MeetingShortcuts.draftIDs() }
            }
            #endif
        }
        Section {
            if !key.active || unavailable {
                Label("Unlock Keeper and check Private marks to see conversations.", systemImage: "lock")
            } else if loaded != key && preview != key {
                ProgressView("Reading recent conversations")
            } else if rows.isEmpty && earlierDay == nil && automation.recentRunning {
                Text("Saved conversations will appear here as each transcript finishes.")
                    .foregroundStyle(.secondary)
            } else if rows.isEmpty {
                Text(earlierDay != nil ? "No conversations on this day." :
                    missingAudio.isEmpty ? "No conversations yet for today or yesterday. Check Recordings for a clip you can play." :
                    "A conversation needs a recording with speech. The pages listed above haven’t produced playable audio.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rows) { row in
                    if row.notes == nil {
                        Label("Private · \(row.start.formatted(date: .abbreviated, time: .shortened))", systemImage: "lock")
                    } else if let anchor = row.passages.first?.anchor {
                        NavigationLink(value: MeetingRoute(day: row.day, anchor: anchor)) {
                            VStack(alignment: .leading) {
                                ConversationRow(item: written?.fingerprint == row.fingerprint ? written ?? row : row)
                                #if KEEPER_AI_NETWORK
                                if drafted.contains(row.fingerprint) {
                                    Label("Notes ready", systemImage: "doc.text").font(.caption).foregroundStyle(.tint)
                                }
                                #endif
                            }
                        }
                    }
                }
            }
        } header: {
            Text(earlierDay ?? showingOlderDay.map { "Latest conversations · " + $0 } ?? "Recent conversations")
        } footer: {
            if unavailable || (idle && !automation.recentRunning && automation.recentStatus != nil) {
                Button("Check again") {
                    retry &+= 1
                    automation.retryRecent()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in dayChange &+= 1 }
        .task(id: key) {
            preview = nil
            if !key.active || loaded?.revision != key.revision {
                rows = []
                written = nil
                earlier = []
                showingOlderDay = nil
                loaded = nil
            }
            unavailable = false
            guard key.active else { return }
            for await _ in await store.updates() {
                do {
                    let state = try await store.autoTranscriptionStatus()
                    try Task.checkCancellation()
                    queued = state.queuedCount
                    recentQueued = state.recentQueuedCount
                    lastTranscribedAt = state.lastTranscribedAt
                    lastTranscribedRecordingStart = state.lastTranscribedRecordingStart
                    speechIssue = state.queuedCount > 0 ? state.engineUnavailableReason : nil
                    let reader = try await Meetings.reader(store)
                    var values: [RecentConversation] = []
                    let recent = Meetings.days(await store.timeZone)
                    for day in earlierDay.map({ [$0] }) ?? recent {
                        values += try await reader.recent(on: day)
                        // First paint needn't wait for yesterday or the archive day list.
                        // Only publish through the same active, unlocked privacy revision.
                        guard !Task.isCancelled, read == key else { return }
                        if loaded != key, preview != key, earlierDay == nil, !values.isEmpty {
                            rows = values
                            showingOlderDay = nil
                            preview = key
                            unavailable = false
                        }
                    }
                    var olderDays: [String] = []
                    var fallback: String?
                    if earlierDay == nil {
                        let days = Set(try await store.daysWithSummaries()).union(try await store.daysNeedingSummary())
                        try Task.checkCancellation()
                        olderDays = days.subtracting(recent).sorted(by: >)
                        // A full Pendant may deliver old audio first. Show the last day
                        // with saved speech, through the same privacy-checked reader.
                        if values.isEmpty {
                            for day in olderDays {
                                guard !Task.isCancelled, read == key else { return }
                                let conversations = try await reader.recent(on: day)
                                guard !conversations.isEmpty else { continue }
                                values = conversations
                                fallback = day
                                break
                            }
                            if let fallback { olderDays.removeAll { $0 == fallback } }
                        }
                    }
                    guard !Task.isCancelled, read == key else { return }
                    earlier = olderDays
                    showingOlderDay = fallback
                    rows = values
                    loaded = key
                    preview = nil
                    unavailable = false
                } catch {
                    guard !Task.isCancelled else { return }
                    rows = []
                    written = nil
                    preview = nil
                    unavailable = true
                }
            }
        }
        .task(id: idle && !automation.recentRunning && loaded == key ? latest?.fingerprint : nil) {
            guard idle, !automation.recentRunning, loaded == key, let latest, latest.notes != nil, !latest.modelWritten else { return }
            let reader = try? await Meetings.reader(store)
            let result = try? await reader?.summarize(latest, with: Meetings.writer())
            if !Task.isCancelled && read == key { written = result }
        }
        if earlierDay == nil, key.active, loaded == key, !earlier.isEmpty {
            Section("Earlier conversations") {
                ForEach(earlier, id: \.self) { day in
                    NavigationLink(day, value: ConversationDayRoute(day: day))
                }
            }
        }
    }

    private var missingAudio: [String] {
        guard read.active, loaded == read, !unavailable, let media = automation.media else { return [] }
        // Match the archive's local folder day, not a rolling 48-hour
        // transcription cutoff. Don't diagnose a partial or stale scan.
        return Meetings.days(.current).enumerated().compactMap { offset, day in
            guard offset == 0 || rows.isEmpty, let stats = media.audioByDay[day],
                  engine.summary.days.first(where: { $0.day == day })?.pages == stats.total,
                  let reason = stats.missingAudioExplanation else { return nil }
            return (offset == 0 ? "Today" : "Yesterday") + " · \(stats.total.formatted()) pages. " + reason
        }
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 7) {
            PendantUpdateStatus()
            let warnings = missingAudio
            if !warnings.isEmpty {
                Label("No playable audio found for these dates", systemImage: "waveform.slash")
                    .font(.headline)
                ForEach(warnings, id: \.self) { explanation in
                    Text(explanation).font(.subheadline)
                }
                if let reading = engine.recordingAtCheck {
                    Text("Your Pendant reported “\(reading.label)” on \(reading.observed.formatted(date: .abbreviated, time: .shortened)). This shows its mode at that moment.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let latest = automation.media?.latestRecordingStart {
                    Text("Latest recording starts \(latest.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if read.active, loaded == read, !unavailable, let lastTranscribedAt {
                Label("Last automatic save \(lastTranscribedAt.formatted(date: .abbreviated, time: .shortened))",
                      systemImage: "text.bubble")
                    .font(.subheadline)
                if let date = lastTranscribedRecordingStart, automation.media?.includesCalendarStart(date) == true {
                    Text("Recorded \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if automation.media?.hasIndexed == true {
                    Text(lastTranscribedRecordingStart == nil ? "The recording may be older." : Recording.unknownDateLabel).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let saved = automation.lastBackgroundSave {
                Label("Saved in background \(saved.formatted(date: .abbreviated, time: .shortened))",
                      systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            if let issue = speechIssue, !automation.recentRunning {
                Label(issue, systemImage: "waveform.slash")
                Button("Set up speech on this iPhone") { setup = true }
            } else if let checked = automation.media?.speechPagesChecked, automation.recentRunning,
                      automation.recentStatus == KeeperAutomation.checkingRecordings {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(checked > 0 ? "Indexing for transcription · \(checked.formatted()) pages checked" : "Reading the recording index…")
                        .monospacedDigit()
                }
            } else if let status = automation.recentStatus {
                HStack {
                    if automation.recentRunning { ProgressView().controlSize(.small) }
                    Text(status)
                }
            } else if let problem = automation.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
            } else if warnings.isEmpty && rows.isEmpty && queued == 0 && loaded == read {
                Button("Check speech setup") { setup = true }
            }
            if queued > 0 {
                if let recentQueued {
                    Text("Waiting for transcription · \(recentQueued) from the last 48 hours, \(max(0, queued - recentQueued)) older")
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(queued) clips waiting for transcription").foregroundStyle(.secondary)
                }
                if #available(iOS 26.0, *), speechIssue == nil {
                    let access = automation.speechAccess(engine)
                    if automation.catchUp.running {
                        Label(access == .betweenClips ? "Waiting for a sync or storage check to finish…" :
                            "Background run · \(automation.catchUp.savedCount) saved", systemImage: "waveform")
                        Button("Stop background run") { automation.stopRecentWork(.paused(.stopped)) }
                    } else if automation.catchUp.starting {
                        ProgressView("Starting background run…")
                    } else {
                        Button("Start a longer run (optional)") {
                            // A sync can start after this button was drawn.
                            guard automation.speechAccess(engine) == .ready else { return }
                            automation.catchUp.start(queued: queued)
                        }
                            .disabled(access != .ready)
                        if let notice = automation.catchUp.notice {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                        }
                        if access == .betweenClips {
                            Text("Transcription waits while Keeper syncs or checks storage. You can start a longer run when that finishes.")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if automation.catchUp.notice == nil {
                            Text("Keeper transcribes automatically, newest clips first. For a large backlog, you can request extra time while using other apps. Locking your iPhone or iOS limits can pause it.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if skipUnder > 0 {
                Button("Include replies under \(Int(skipUnder)) seconds") {
                    skipUnder = 0
                    automation.manualTranscriptSaved()
                    automation.retryRecent()
                }
            }
            if automation.backgroundUnavailable || UIApplication.shared.backgroundRefreshStatus != .available {
                Text("Background processing is limited. Check Background App Refresh and Low Power Mode in Settings.")
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
    }
}

/// Recompute relative times without restarting the conversation reader or
/// reusing the stricter unchanged-download timestamp as a freshness signal.
private struct PendantUpdateStatus: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        if let notice = engine.syncInterruptionNotice {
            Label(notice, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            if engine.phase == .idle, engine.canSync {
                Button("Retry sync now") { engine.syncNow() }
            }
        } else if engine.isBusy {
            Label("Updating from your Pendant…", systemImage: "arrow.triangle.2.circlepath")
        } else if let sync = engine.automation {
            if !sync.state.enabled {
                if sync.state.qualified {
                    Button("Turn on automatic sync") { engine.setAutomaticEnabled(true) }
                } else {
                    Label("Pull down for the first sync to start automatic updates.", systemImage: "arrow.down")
                }
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let due = sync.nextExpected.map { $0 <= context.date } ?? true
                    VStack(alignment: .leading, spacing: 6) {
                        if let missed = sync.state.lastUnreachable {
                            Label("Pendant out of range \(missed.formatted(.relative(presentation: .named)))",
                                  systemImage: "antenna.radiowaves.left.and.right.slash")
                        } else if sync.state.failures > 0 {
                            Label("Couldn’t sync. Next check \(engine.automaticExpectation)",
                                  systemImage: "exclamationmark.triangle")
                        } else if let last = sync.lastSuccessfulCheck {
                            Label("Pendant checked \(last.formatted(.relative(presentation: .named)))",
                                  systemImage: due ? "clock" : "checkmark.circle")
                        } else {
                            Label("Waiting for the first check", systemImage: "clock")
                        }
                        if due && engine.canSync {
                            Button("Check for new recordings") { engine.wakeAutomatic(.foreground) }
                        }
                    }
                }
            }
        }
    }
}

private struct ConversationRow: View {
    let item: RecentConversation
    @State private var cue: MeetingCue?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.start.formatted(date: .abbreviated, time: .shortened) + " – " + item.end.formatted(date: .omitted, time: .shortened))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(verbatim: item.notes?.title ?? "Conversation").font(.headline)
            if item.possiblePlayback && item.notes?.title.hasPrefix("Likely playback · ") != true {
                Label("Likely playback", systemImage: "tv").font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: item.notes?.summary ?? "").font(.subheadline).lineLimit(3).foregroundStyle(.secondary)
            if let cue {
                Label(cue.text, systemImage: cue.action ? "checklist" : "flag")
                    .font(.subheadline).lineLimit(2).foregroundStyle(.tint)
            }
            let clips = Set(item.passages.map(\.recordingID)).count
            if clips > 1 { Text("\(clips) clips grouped").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 4)
        .task(id: item.fingerprint) {
            cue = nil
            let cues = await MeetingCue.find(in: item)
            if !Task.isCancelled { cue = cues.first(where: \.action) ?? cues.first }
        }
    }
}

struct MeetingDetail: View {
    let store: TranscriptStore
    let route: MeetingRoute
    let play: (String, TimeInterval) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var meeting: RecentConversation?
    @State private var loaded: MeetingRead?
    @State private var failed = false

    private var read: MeetingRead {
        let state = KeeperAIState.shared
        return MeetingRead(active: phase == .active && state.privacyReadable && KeeperMedia.isUnlocked,
                           revision: state.privacyRevision, refresh: 0)
    }

    var body: some View {
        let key = read
        Group {
            if !key.active || failed {
                ContentUnavailableView("Conversation unavailable", systemImage: "lock",
                    description: Text("Return to Today to check the latest audio and Private marks."))
            } else if let meeting, loaded == key {
                MeetingPage(store: store, item: meeting, play: play)
                    .id(meeting.fingerprint)
            } else {
                ProgressView("Opening conversation")
            }
        }
        .navigationTitle("Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: key) {
            meeting = nil
            failed = false
            guard key.active else { return }
            for await _ in await store.updates() {
                do {
                    let reader = try await Meetings.reader(store)
                    // Newest-first recognition can prepend clips to this meeting, changing its ID.
                    // Follow the passage that was tapped only while it is still readable.
                    let value = try await reader.recent(on: route.day).first { $0.notes != nil && $0.passages.contains { $0.anchor == route.anchor } }
                    guard !Task.isCancelled, read == key else { return }
                    meeting = value
                    loaded = key
                    failed = value == nil
                } catch {
                    guard !Task.isCancelled else { return }
                    meeting = nil
                    failed = true
                }
            }
        }
    }
}

private struct MeetingAction: Identifiable {
    let id = UUID()
    let text: String
    let lists: [TodoList]
}

private struct MeetingPage: View {
    let store: TranscriptStore
    let item: RecentConversation
    let play: (String, TimeInterval) -> Void
    @Environment(KeeperRemindersService.self) private var reminders
    @State private var summary: RecentConversation?
    @State private var action: MeetingAction?
    @State private var question = ""
    @State private var asked = ""
    @State private var reply = ""
    @State private var hits: [Int] = []
    @State private var asking = false
    @State private var askID = 0
    @State private var message: String?
    @State private var transcriptOpen = true
    @State private var selectedSpeaker: SpeakerPassage?
    @State private var transfer: Transfer?
    @State private var preparing = false
    @State private var transferTask: Task<Void, Never>?
    @State private var share: ShareRequest?
    @State private var editor: ShareRequest?
    @State private var cues: [MeetingCue] = []
    #if KEEPER_AI_NETWORK
    @AppStorage("keeper.meetingAutomation.lastSave") private var lastSave: Double = 0
    @State private var shortcutDraft: String?
    #endif

    private enum Transfer: String, Identifiable {
        case copy = "Copy", share = "Share", writing = "Open in Writing Tools"
        var id: String { rawValue }
        var explanation: String {
            switch self {
            case .copy: "Other apps can read your clipboard for 10 minutes. Paste it into ChatGPT or Codex."
            case .share: "The app you choose can keep a copy. Review the transcript before sharing."
            case .writing: "Releases an editable copy to the system editor. If you use Compose with ChatGPT, your text can be sent to OpenAI. Your ChatGPT account settings apply."
            }
        }
    }

    var body: some View {
        List {
            if let notes = (summary ?? item).notes {
                Section {
                    Text(verbatim: notes.title).font(.title2.bold())
                    Text(verbatim: notes.summary)
                    ForEach(notes.topics.indices, id: \.self) { index in
                        let topic = notes.topics[index]
                        Button { play(topic.anchor.recordingID, topic.anchor.offset) } label: {
                            Label(topic.title, systemImage: "play.circle")
                        }
                    }
                } header: {
                    Text(item.start.formatted(date: .abbreviated, time: .shortened) + " – " + item.end.formatted(date: .omitted, time: .shortened))
                } footer: {
                    Text((summary ?? item).modelWritten ? "On-device summary · Check against the transcript." : "Highlights from the transcript")
                }
            }
            Section {
                DisclosureGroup("Transcript (\(item.passages.count) passages)", isExpanded: $transcriptOpen) {
                    ForEach(item.passages.indices, id: \.self) { index in
                        let line = item.passages[index]
                        VStack(alignment: .leading, spacing: 0) {
                            passage(index, text: line.text)
                            SpeakerButton(passage: SpeakerPassage(recordingID: line.recordingID,
                                start: line.offset, end: line.endOffset, text: line.text),
                                select: { selectedSpeaker = $0 })
                        }
                    }
                }
            }
            #if KEEPER_AI_NETWORK
            if let shortcutDraft, item.notes != nil {
                Section {
                    Text(verbatim: shortcutDraft)
                } header: {
                    Label("Meeting notes", systemImage: "doc.text")
                } footer: {
                    Text("Draft from your shortcut. Check the names, dates and decisions against the transcript.")
                }
            }
            #endif
            if KeeperFeatures.selectedMeeting {
                Section("Work with this meeting") {
                    if #available(iOS 18.2, *), UIWritingToolsCoordinator.isWritingToolsAvailable {
                        Button { transfer = .writing } label: {
                            Label("Use ChatGPT in Writing Tools…", systemImage: "pencil.and.scribble")
                        }
                    }
                    Button { transfer = .copy } label: { Label("Copy meeting prompt and transcript", systemImage: "doc.on.doc") }
                    Button { transfer = .share } label: { Label("Share meeting…", systemImage: "square.and.arrow.up") }
                    if preparing { ProgressView("Checking the transcript") }
                    if let message { Text(message).font(.footnote) }
                }.disabled(preparing)
            }
            questions
            let decisions = cues.filter { !$0.action }
            if !decisions.isEmpty {
                Section("Possible decisions") {
                    ForEach(decisions) { cue in passage(cue.index, text: cue.text) }
                }
            }
            let actions = cues.filter(\.action)
            if !actions.isEmpty {
                Section {
                    ForEach(actions) { cue in
                        VStack(alignment: .leading, spacing: 8) {
                            passage(cue.index, text: cue.text)
                            Button("Make a Keeper reminder…") {
                                Task {
                                    guard let todos = await reminders.open(), let lists = try? await todos.book.lists() else {
                                        message = "Couldn’t open Keeper reminders."
                                        return
                                    }
                                    action = MeetingAction(text: cue.text, lists: lists)
                                }
                            }.buttonStyle(.borderless)
                        }
                    }
                } header: { Text("Suggested follow-ups") } footer: {
                    Text("Review the wording and due date before saving. A saved reminder is your own separate copy in Keeper.")
                }
            }
            if let notes = (summary ?? item).notes {
                Section {
                    DisclosureGroup("Follow-up draft") {
                        Text(verbatim: MeetingCue.draft(notes: notes, cues: cues))
                    }
                } footer: {
                    Text("Check the quoted details before using this draft. Nothing is sent automatically.")
                }
            }
        }
        .modifier(SpeakerLabels(selected: $selectedSpeaker))
        #if KEEPER_AI_NETWORK
        .task(id: lastSave) {
            shortcutDraft = item.notes == nil ? nil : MeetingShortcuts.draft(for: item.fingerprint)
        }
        #endif
        .task {
            cues = await MeetingCue.find(in: item)
            guard !Task.isCancelled, !item.modelWritten, let reader = try? await Meetings.reader(store) else { return }
            let value = try? await reader.summarize(item, with: Meetings.writer())
            if !Task.isCancelled { summary = value }
        }
        .task(id: askID) {
            guard askID > 0 else { return }
            let query = asked
            let previous = reply
            reply = ""
            hits = item.matches(query)
            let reader = try? await Meetings.reader(store)
            let result = try? await reader?.answer(query, about: item, with: Meetings.writer(), previous: previous)
            guard !Task.isCancelled else { return }
            asking = false
            reply = result ?? (hits.isEmpty ? "No on-device answer or matching words. Try a name or phrase from the meeting." :
                                "An on-device answer isn’t available. Here are the closest transcript passages.")
        }
        .sheet(item: $action) { draft in
            RemindersNewSheet(lists: draft.lists, list: TodoList.defaultID, initialText: draft.text) { reminders.changed() }
        }
        .alert(item: $transfer) { choice in
            Alert(title: Text("\(choice.rawValue) this conversation?"),
                  message: Text("Includes the transcript and a prompt for notes, actions and a follow-up email. " + choice.explanation),
                  primaryButton: .default(Text(choice.rawValue)) { send(choice) }, secondaryButton: .cancel())
        }
        .sheet(item: $share) { request in
            MeetingShare(request: request) { message = "The conversation changed. Share again from Today." }
        }
        .sheet(item: $editor) { request in
            if #available(iOS 18.2, *) { MeetingEditor(request: request) }
        }
        .onDisappear { transferTask?.cancel() }
    }

    private var questions: some View {
        Section {
            TextField("What did we agree to?", text: $question, axis: .vertical).lineLimit(1...4)
            Button(asking ? "Checking…" : "Ask about this meeting") {
                asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
                question = ""
                asking = true
                askID &+= 1
            }.disabled(asking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !asked.isEmpty {
                Text(verbatim: asked).font(.headline)
                if asking { ProgressView() } else { Text(verbatim: reply) }
                ForEach(hits, id: \.self) { index in passage(index, text: item.passages[index].text) }
            }
        } header: { Text("Ask on this iPhone") } footer: {
            Text("Uses selected excerpts with Apple Intelligence when available. Tap a time to hear the original.")
        }
    }

    private func passage(_ index: Int, text: String) -> some View {
        let line = item.passages[index]
        return Button { play(line.recordingID, line.offset) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label("[\(index + 1)]  " + line.start.formatted(date: .omitted, time: .standard), systemImage: "play.circle")
                    .font(.caption.monospacedDigit())
                Text(verbatim: text).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
        }.buttonStyle(.borderless)
    }

    private func send(_ choice: Transfer) {
        guard !preparing else { return }
        message = nil
        preparing = true
        let epoch = PrivacyEpoch.shared.value
        transferTask = Task {
            defer { preparing = false }
            do {
                guard let privacy = KeeperPrivacy.shared else { throw HandoffRefusal.stale }
                let reader = try await Meetings.reader(store)
                let rows = try await reader.recent(on: item.day)
                guard let current = rows.first(where: { $0.id == item.id && $0.fingerprint == item.fingerprint }),
                      current.notes != nil, !current.passages.isEmpty else { throw HandoffRefusal.stale }
                let day = try await KeeperTranscriptReader(store: store).passages(onDay: current.day)
                let lines = current.passages.map {
                    MeetingHandoff.Line(id: $0.recordingID, offset: $0.offset, date: $0.start, text: $0.text)
                }
                let composer = HandoffComposer(keeperMarks: privacy.exportMarks, versions: KeeperTranscriptVersions(),
                                               timeZone: await store.timeZone, exportEnabled: KeeperFeatures.selectedMeeting)
                let checked = try await MeetingHandoff.prepare(lines: lines, day: day, readAt: epoch, composer: composer)
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active, KeeperMedia.isUnlocked,
                      let text = checked.currentText() else { throw HandoffRefusal.stale }
                switch choice {
                case .copy:
                    UIPasteboard.general.setItems([["public.utf8-plain-text": text]],
                                                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                    message = "Copied on this iPhone for 10 minutes. Paste in ChatGPT or Codex."
                case .share:
                    share = ShareRequest(checked: checked)
                case .writing:
                    editor = ShareRequest(checked: checked)
                }
            } catch HandoffRefusal.tooLarge {
                message = "This conversation is too long to share in full. Nothing was sent."
            } catch {
                message = "Nothing sent. Only current, verified transcripts without Private audio can leave Keeper."
            }
        }
    }
}

private struct MeetingCue: Identifiable, Sendable {
    let index: Int
    let text: String
    let action: Bool
    var id: String { text }

    static func draft(notes: ConversationNotes, cues: [MeetingCue]) -> String {
        var blocks = ["Hi everyone,\n\nThanks for the conversation. Here’s what I took away.", notes.summary]
        if !cues.isEmpty {
            blocks.append("A few points to confirm\n" + cues.prefix(8).map { "• " + $0.text }.joined(separator: "\n"))
        }
        blocks.append("Please send any corrections and confirm who will take each next step and by when.")
        return blocks.joined(separator: "\n\n")
    }

    static func find(in meeting: RecentConversation) async -> [MeetingCue] {
        guard !meeting.possiblePlayback else { return [] }
        var found: [MeetingCue] = []
        var seen: Set<String> = []
        for (index, passage) in meeting.passages.enumerated() {
            if Task.isCancelled { break }
            for sentence in TodoExtraction.sentences(in: passage.text) where seen.insert(sentence).inserted {
                guard MeetingSignal.hasActionDetail(sentence) else { continue }
                let decision = ["we agreed", "we decided", "we approved", "the decision is", "we settled on"]
                    .contains { sentence.localizedCaseInsensitiveContains($0) }
                let action = ExtractiveActionItems.isAction(sentence)
                if decision || action { found.append(MeetingCue(index: index, text: sentence, action: action)) }
            }
        }
        return found
    }
}

private struct ShareRequest: Identifiable, Sendable {
    let id = UUID()
    let checked: MeetingHandoff
}

/// An explicit hand-off to iOS. No account access, URL, pasteboard write or automatic submission.
/// This working copy never writes back to the transcript or to the conversation cache.
@available(iOS 18.2, *)
private struct MeetingEditor: View {
    let request: ShareRequest
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var opened = false
    @State private var selection: TextSelection?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if opened {
                    Text("Select the text, open Writing Tools, then choose Compose. Ask ChatGPT to follow the prompt above the transcript.")
                    Text("Copy any results you want to keep before closing.")
                        .font(.footnote).foregroundStyle(.secondary)
                    #if KEEPER_AI_NETWORK
                    NavigationLink("Connect a ChatGPT account") {
                        List { ChatGPTAccountGuide() }
                            .navigationTitle("Connect ChatGPT")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                    #endif
                    TextEditor(text: $draft, selection: $selection)
                        .writingToolsBehavior(.complete)
                        .accessibilityLabel("Meeting prompt and editable transcript copy")
                } else {
                    ContentUnavailableView("Meeting unavailable", systemImage: "lock",
                        description: Text("Reopen the conversation and check the transcript."))
                }
            }
            .padding()
            .navigationTitle("Writing Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Select all") { selection = TextSelection(range: draft.startIndex..<draft.endIndex) }
                        .disabled(!opened || draft.isEmpty)
                }
            }
            .onAppear {
                guard !opened, KeeperMedia.isUnlocked, let text = request.checked.currentText() else { return }
                draft = text
                opened = true
            }
        }
    }
}

/// Supply bytes only when requested. A refusal is an error, never an empty clipboard item.
private struct MeetingShare: UIViewControllerRepresentable {
    let request: ShareRequest
    let refused: @MainActor @Sendable () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let provider = NSItemProvider()
        let checked = request.checked
        let fail = refused
        provider.registerDataRepresentation(forTypeIdentifier: "public.utf8-plain-text", visibility: .all) { @Sendable finish in
            guard let text = checked.currentText() else {
                finish(nil, HandoffRefusal.stale)
                Task { @MainActor in fail() }
                return nil
            }
            finish(Data(text.utf8), nil)
            return nil
        }
        let controller = UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [provider]))
        controller.excludedActivityTypes = [.copyToPasteboard]
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
