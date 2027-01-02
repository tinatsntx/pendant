import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI

struct SyncTab: View {
    @Environment(SyncEngine.self) private var engine
    @State private var confirmingBacklogFree = false
    @State private var confirmingAutoFree = false
    @State private var confirmingSetAside = false

    var body: some View {
        NavigationStack {
            List {
                PendantSectionPickerSection()
                if let help = engine.pairingHelp {
                    Section {
                        Label(help.title, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(help.explanation).font(.callout)
                        ForEach(Array(help.steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 1). \(step)").font(.callout)
                        }
                        Text(help.warning).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let recovery = engine.interruptedSyncMessage {
                    Section {
                        if engine.phase == .idle {
                            Label(recovery, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            if engine.journalProblem != nil {
                                Button("Retry") { engine.reloadJournal(); engine.launch() }
                            } else {
                                Button("Retry sync now") { engine.syncNow() }.disabled(!engine.canSync)
                                Button("Stop interrupted sync") { engine.stopInterruptedSync() }
                                Button("Check connection") { engine.checkOnFreshConnection() }
                                if engine.canSetDownloadAside {
                                    Button("Set aside and choose a Pendant") { confirmingSetAside = true }
                                        .confirmationDialog("Set this download aside?", isPresented: $confirmingSetAside,
                                                            titleVisibility: .visible) {
                                            Button("Set aside", role: .destructive) { engine.setDownloadAside() }
                                        } message: {
                                            Text(SyncEngine.setAsideWarning)
                                        }
                                }
                                // The pairing steps above can say otherwise about pairing, and already cover a reset.
                                if engine.pairingHelp == nil {
                                    Text("Keep your Pendant paired. A factory reset erases recordings that haven’t synced.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            HStack {
                                ProgressView()
                                Text(recovery)
                            }
                        }
                    }
                }

                Section("Your Pendant") {
                    if let pendant = engine.pendant {
                        LabeledContent(pendant.name, value: "…" + pendant.id.uuidString.suffix(6))
                        PendantStatusRows()
                        if let reading = engine.recordingAtCheck {
                            LabeledContent("Recording mode", value: reading.label)
                            Text("Reported by the Pendant \(reading.observed.formatted(date: .abbreviated, time: .shortened)). Check Recordings for saved audio.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let auto = engine.automation {
                            LabeledContent("Storage used", value: AutoSyncScheduler.storageUsedLabel(
                                fraction: auto.state.storageFraction, observed: auto.state.storageObserved))
                        }
                    } else {
                        Text("No Pendant connected yet.").foregroundStyle(.secondary)
                    }
                    if engine.phase == .choosing {
                        if engine.recoveryNeeded { Text("Select the original Pendant").bold() }
                        if engine.candidates.isEmpty {
                            HStack { ProgressView(); Text("Searching…") }
                        }
                        ForEach(engine.candidates.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                            if engine.recoveryNeeded {
                                Button("Identify \(engine.candidates[id] ?? "Pendant") · \(id.uuidString) as the original") {
                                    engine.identifyOriginalRecorder(id)
                                }
                            } else {
                                Button("\(engine.candidates[id] ?? "Pendant") · …\(id.uuidString.suffix(6))") { engine.choose(id) }
                            }
                        }
                    } else if engine.phase == .idle, engine.pendant != nil {
                        Button("Switch Pendant") { engine.chooseDifferentPendant() }
                            .disabled(engine.recoveryNeeded || engine.storagePending || !engine.canSync)
                        if engine.storagePending {
                            Text(SyncEngine.storageWaitReason).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let note = engine.setAsideNote {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("Sync") {
                    if engine.interruptedSyncMessage != engine.syncStatusMessage {
                        Text(engine.syncStatusMessage).font(.callout)
                    }
                    SyncProgressRows()
                    if engine.exporting {
                        VStack(alignment: .leading, spacing: 6) {
                            if let exp = engine.exportProgress, exp.total > 0 {
                                ProgressView(value: Double(min(exp.completed, exp.total)), total: Double(exp.total))
                                Text("\(exp.stage) \(exp.completed.formatted()) of \(exp.total.formatted()) pages")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                HStack {
                                    ProgressView()
                                    Text(engine.exportProgress?.stage ?? "Saving backup…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Button("Cancel backup", role: .destructive) { engine.cancelExport() }
                                .font(.caption)
                        }
                    }
                    if engine.phase == .idle {
                        Button {
                            engine.syncNow()
                        } label: {
                            Label(engine.offerVerificationSync ? "Sync and verify for Auto-free" : "Sync now",
                                  systemImage: "arrow.down.circle.fill")
                                .font(.headline)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!engine.canSync)
                        if engine.summary.recoveredPendingFiles > 0 {
                            InterruptedCopiesLink()
                        } else if let reason = engine.manualFreeBlock {
                            Label(reason, systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if engine.summary.pages > 64 {
                            Button {
                                confirmingBacklogFree = true
                            } label: {
                                Label("Free space on Pendant", systemImage: "trash.circle")
                            }
                            .disabled(!engine.canFreeArchivedBacklog)
                            .confirmationDialog("Free space on Pendant?", isPresented: $confirmingBacklogFree) {
                                Button("Free space on Pendant", role: .destructive) { engine.freeArchivedPendantStorage() }
                            } message: {
                                Text("Deletes older recordings from your Pendant that are already saved on this iPhone, while keeping the newest 64 pages on your Pendant.")
                            }
                        }
                    } else if [.choosing, .finding, .connecting, .checkingStatus, .receiving].contains(engine.phase)
                                || engine.isFreeingBacklog {
                        Button("Stop", role: .destructive) { engine.cancel() }
                    } else {
                        HStack { ProgressView(); Text("Finishing safely…").foregroundStyle(.secondary) }
                    }
                    if let problem = engine.libraryProblem, problem != engine.syncStatusMessage {
                        Text(problem).foregroundStyle(.red)
                    }
                    ArchiveRetryButton()
                }

                if engine.summary.pages > 0 { SyncSpeechSection() }

                if let last = engine.lastOutcome {
                    Section("Last sync") {
                        LabeledContent("Finished", value: last.finished.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Status", value: last.result.label)
                        if let origin = last.origin {
                            LabeledContent("Started by", value: origin == .automatic ? "Automatic sync" : "Manual sync")
                        }
                        if last.result != .interrupted {
                            LabeledContent("New", value: "\(last.newPages.formatted()) pages")
                            LabeledContent("Already saved", value: "\(last.replayed.formatted()) pages")
                            if last.missing > 0 {
                                LabeledContent("Remaining", value: "\(last.missing.formatted()) pages")
                            }
                            let skipped = last.conflicts + last.unverified
                            if skipped > 0 {
                                LabeledContent("Skipped", value: "\(skipped.formatted()) pages")
                            }
                        }
                        if !last.note.isEmpty {
                            Text(last.note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }

                if let auto = engine.automation {
                    Section {
                        Toggle("Automatic sync", isOn: Binding(
                            get: { auto.state.enabled }, set: { engine.setAutomaticEnabled($0) }))
                            .disabled(!auto.state.qualified)
                        if !auto.state.qualified {
                            Text("Complete one manual sync to turn on automatic sync.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if auto.state.enabled {
                            LabeledContent("Last auto-sync", value: auto.state.lastAutomatic?.formatted(date: .abbreviated, time: .shortened) ?? "None yet")
                            if let missed = auto.state.lastUnreachable {
                                LabeledContent("Not in range", value: missed.formatted(date: .abbreviated, time: .shortened))
                            }
                            LabeledContent("Next check", value: engine.automaticExpectation)
                        }
                        if let finished = auto.lastBackgroundSync(for: engine.pendant?.id) {
                            LabeledContent("Last background sync", value: finished.formatted(date: .abbreviated, time: .shortened))
                        } else if auto.state.enabled {
                            LabeledContent("Last background sync", value: "None yet")
                        }
                        Toggle("Auto-free Pendant space", isOn: Binding(
                            get: { engine.autoFreeAfterSync },
                            set: { next in
                                if next { confirmingAutoFree = true } else { engine.setAutoFreeAfterSync(false) }
                            }
                        ))
                        .disabled(!engine.canToggleAutoFreeAfterSync)
                        .confirmationDialog("Turn on auto-free?", isPresented: $confirmingAutoFree) {
                            Button("Turn on auto-free", role: .destructive) { engine.setAutoFreeAfterSync(true) }
                        } message: {
                            Text("After a complete sync, Keeper checks the recordings saved on this iPhone before clearing older pages from your Pendant. It keeps at least the newest 64 pages. If your iPhone locks, Keeper can check again after unlock.")
                        }
                        if engine.summary.recoveredPendingFiles > 0 && engine.phase != .idle {
                            InterruptedCopiesLink()
                        } else if let notice = engine.autoFreeEvidenceNotice, engine.phase != .idle {
                            Label(notice, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if engine.autoFreeAfterSync, engine.phase == .idle, !engine.autoFreeWaitingForUnlock,
                           engine.lastOldestPageStop == nil,
                           let notice = engine.storageNoticeForDisplay, !engine.syncStatusMessage.contains(notice) {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                        }
                        Toggle("Reopen reminder", isOn: Binding(
                            get: { auto.state.reopenReminderEnabled == true }, set: { auto.setReopenReminderEnabled($0) }))
                        if auto.state.reopenReminderEnabled == true {
                            Text("Reminds you if Keeper hasn’t synced in \(AutoSyncScheduler.reopenReminderHours) hours.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Toggle("Daily audio summary", isOn: Binding(get: { auto.state.dailyEnabled },
                            set: { auto.setDailyEnabled($0, now: Date()) }))
                            .disabled(!auto.state.qualified)
                    } header: {
                        Text("Automatic sync")
                    } footer: {
                        Text("Last background sync shows when a download finished while Keeper was offscreen. iOS decides when Keeper can run again. Leave the Limitless app closed. If you swipe Keeper closed, reopen it to resume background sync.")
                    }
                }
            }
            .navigationTitle(KeeperAppName.display)
        }
    }
}

/// Counts belong to listed clips, not flash pages. Never carry the previous
/// download's group over to a new batch while its recording scan catches up.
private struct SyncSpeechSection: View {
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var scene
    @State private var progress: SpeechProgress?

    private var store: TranscriptStore? {
        guard scene == .active, engine.protectedDataAvailable, KeeperMedia.isUnlocked else { return nil }
        return automation.media?.transcripts
    }

    var body: some View {
        Section("Transcription") {
            if !engine.protectedDataAvailable {
                Label("Unlock this iPhone to check transcription.", systemImage: "lock")
            } else if !engine.recordingDatesComplete {
                Text("Keeper is checking recording dates before counting clips.")
            } else if store == nil {
                Text("Transcript counts are unavailable until the recording library opens.")
            } else {
                if let counts = progress?.counts(for: engine.speechDownload) {
                    coverage(counts, title: "Last download")
                } else if engine.speechDownload != nil {
                    Text("Waiting for the next clip count for this download.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let counts = progress?.library {
                    coverage(counts, title: "All recordings at last check")
                } else if let progress {
                    Text("\(progress.queued.formatted()) clips waiting at the last check")
                }
                if let saved = progress?.lastSave {
                    LabeledContent("Last auto-save", value: saved.formatted(date: .abbreviated, time: .standard))
                }
                if automation.recentRunning, let status = automation.recentStatus {
                    HStack { ProgressView().controlSize(.small); Text(status) }
                } else if progress?.engineUnavailable == true, (progress?.queued ?? 0) > 0 {
                    Label("Speech recognition is unavailable. Open Today to check speech setup.", systemImage: "waveform.slash")
                } else if automation.problem != nil || (progress?.hadFailure == true && (progress?.queued ?? 0) > 0) {
                    Text("Some clips couldn’t be transcribed. Open Today for details.")
                } else if (progress?.queued ?? 0) > 0 {
                    Text(automation.speechAccess(engine) == .betweenClips
                         ? "Transcription will resume after the sync or storage check."
                         : "Keeper works on saved clips automatically. Open Today to follow progress.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if progress?.library == nil {
                    Text("Waiting for the first transcript count.").foregroundStyle(.secondary)
                }
                if let progress, progress.queued > 0, !progress.engineUnavailable, !automation.recentRunning,
                   automation.speechAccess(engine) == .ready {
                    Button("Resume transcription") {
                        guard !automation.recentRunning, automation.speechAccess(engine) == .ready else { return }
                        automation.retryRecent()
                    }
                }
            }
        }
        .task(id: store.map(ObjectIdentifier.init)) {
            progress = nil
            guard let store else { return }
            for await _ in await store.updates() {
                guard !Task.isCancelled, self.store === store else { return }
                let current = await automation.speechProgress()
                guard !Task.isCancelled, self.store === store else { return }
                progress = current
            }
        }
    }

    private func coverage(_ counts: SpeechProgress.Counts, title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            if counts.total > 0 {
                Text("\(counts.saved.formatted()) of \(counts.total.formatted()) clips have saved transcripts")
                    .monospacedDigit()
                if counts.saved != counts.total {
                    Text(counts.detail).font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text("No listed audio clips in this count.").foregroundStyle(.secondary)
            }
        }
    }
}

private struct InterruptedCopiesLink: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        NavigationLink {
            InterruptedCopiesView()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label("Check saved copies", systemImage: "checkmark.shield")
                Text(engine.interruptedCopies?.title ?? "Keeper checks interrupted files on this iPhone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("keeper.checkSavedCopies")
    }
}

private struct InterruptedCopiesView: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        List {
            Section {
                if engine.summary.recoveredPendingFiles == 0 {
                    Label("No interrupted files", systemImage: "checkmark.circle")
                } else if !engine.protectedDataAvailable {
                    Label("Unlock this iPhone to check the files.", systemImage: "lock")
                } else if !engine.copyCheckWithinLimit {
                    Text("There are too many interrupted files for one safe comparison. Keep them on this iPhone and save a backup. Auto-free is paused.")
                } else if let review = engine.interruptedCopies {
                    Text(review.title).font(.headline)
                    ForEach(review.copies.indices, id: \.self) { index in
                        let copy = review.copies[index]
                        LabeledContent("File \(index + 1)") {
                            switch copy {
                            case .page: Text("Recording page matched")
                            case .route: Text("File location matched")
                            case .lookup: Text("Index entry matched")
                            case .unmatched: Text("No exact match")
                            case .sizeLimit: Text("Not checked · size limit")
                            case .empty: Text("Empty file")
                            case .notLocal: Text("Original in iCloud Drive")
                            case .inaccessible: Text("Couldn’t check safely")
                            }
                        }
                    }
                    if let last = engine.lastUnresolvedCopyCheck, !review.requiresLocalRepair {
                        Text("The full sync on \(last.formatted(date: .abbreviated, time: .shortened)) still couldn’t confirm every file. Repeating the same sync won’t help unless something changes. Keep the files and save a backup.")
                            .font(.callout)
                    } else {
                        Text(review.explanation).font(.callout)
                    }
                } else if !engine.inspectingCopies {
                    Text("Keeper couldn’t check all the files. Make sure the archive is open and the original Pendant is selected.")
                }
                if engine.inspectingCopies {
                    ProgressView("Checking saved copies")
                } else if engine.copyCheckWithinLimit {
                    Button("Check again on this iPhone") { engine.inspectInterruptedCopies() }
                        .disabled(!engine.archiveReady || !engine.protectedDataAvailable || engine.pendant == nil)
                }
                if let date = engine.lastCopyInspection, engine.interruptedCopies != nil {
                    LabeledContent("Last checked", value: date.formatted(date: .abbreviated, time: .standard))
                }
            } header: {
                Text("Interrupted saves")
            } footer: {
                Text("This check runs automatically. It keeps every file and doesn’t contact the Pendant. Clearing skipped files won’t resolve an interrupted save.")
            }
            Section("Auto-free") {
                if engine.summary.hasNonPendingEvidence {
                    NavigationLink("Review skipped files") { EvidenceReviewView() }
                } else if !engine.autoFreeAfterSync {
                    Text("Auto-free is off. You can turn it on under Automatic sync.")
                } else if engine.autoFreeWaitingForUnlock {
                    Text("Keeper will recheck storage after unlock with your Pendant nearby.")
                } else if engine.isFreeingBacklog {
                    Text(engine.message)
                } else if engine.phase == .receiving {
                    Text(engine.verificationDownloadMessage ?? "Keeper is downloading pages from the Pendant.")
                } else if let stop = engine.lastOldestPageStop {
                    OldestPageWarning(stop: stop)
                } else if engine.lastAutoFreeKeptTail {
                    Label("The last storage check verified the files and left the newest 64 pages on the Pendant.", systemImage: "checkmark.circle")
                } else if engine.lastUnresolvedCopyCheck != nil || engine.interruptedCopies?.requiresLocalRepair == true ||
                          engine.summary.recoveredPendingFiles > InterruptedCopyReview.limit {
                    Text("Auto-free stays paused. You can still use Sync now on the Pendant screen after a repair.")
                } else if engine.offerVerificationSync && engine.canSync {
                    Button("Sync and verify for Auto-free") {
                        guard engine.offerVerificationSync, engine.canSync else { return }
                        engine.syncNow()
                    }
                } else if let reason = engine.manualFreeBlock {
                    Text(reason)
                }
                if let notice = engine.storageNoticeForDisplay, engine.phase == .idle, !engine.autoFreeWaitingForUnlock,
                   notice != engine.oldestPageNotice {
                    Text(notice).font(.callout)
                }
            }
            if engine.exporting || (engine.protectedDataAvailable && engine.summary.recoveredPendingFiles > 0 &&
                                    engine.interruptedCopies?.matchesAll != true) {
                ArchiveBackupSection()
            }
        }
        .navigationTitle("Saved copies")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { engine.inspectInterruptedCopies() }
    }
}

/// Only this visible, active card requests readings. Discovery callbacks consult the same live permission.
private struct PendantStatusRows: View {
    @Environment(PendantLinkStatus.self) private var link
    @Environment(SyncEngine.self) private var engine
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if link.connected {
            LabeledContent("Bluetooth") {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        LabeledContent("Battery", value: link.displayedBattery)
            .accessibilityValue(link.connected ? link.displayedBattery : "Not connected")
            // Restarted on every scene change; SwiftUI doesn't cancel a task when Keeper goes to the background.
            .task(id: scenePhase) {
                guard !Task.isCancelled else { return }
                guard scenePhase == .active else {
                    link.readAccess = { .blocked }
                    return
                }
                link.readAccess = { [weak engine] in engine?.pendantLinkAccess ?? .blocked }
                while !Task.isCancelled, scenePhase == .active {
                    link.tick()
                    try? await Task.sleep(for: .seconds(PendantLinkSchedule.tick))
                }
            }
            .onDisappear { link.readAccess = { .blocked } }
            // A new link, or a sync just ended: read now rather than at the next tick (the schedule rate-limits).
            .onChange(of: link.connected) { readNowIfActive() }
            .onChange(of: engine.linkReadsAllowed) { readNowIfActive() }
        LabeledContent("Signal", value: link.displayedSignal)
            .accessibilityValue(link.connected ? link.displayedSignal : "Not connected")
        if !link.connected {
            Text("Battery and signal show while the Pendant is connected.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func readNowIfActive() {
        guard scenePhase == .active else { return }
        link.tick()
    }
}

/// Keep the frequent transfer updates out of the settings and archive rows.
private struct SyncProgressRows: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        if engine.phase == .receiving || engine.phase == .stopping, let progress = engine.displayedProgress {
            ProgressRows(progress: progress, running: engine.phase == .receiving)
        }
        if let stop = engine.lastOldestPageStop {
            OldestPageWarning(stop: stop)
        } else if let step = engine.spaceStep {
            PendantSpaceStage(step: step, verification: engine.verificationDownloadMessage, freeing: engine.backlogFreeingProgress)
        }
        if let last = engine.lastAutoFreeProgress {
            if engine.backlogFreeingProgress == nil {
                PendantSpaceReceipt(title: "Last confirmed progress", freed: last.freed, remaining: last.remaining,
                                    date: last.confirmedAt, earlier: engine.isEarlierSync(last.sync))
            }
        } else if let last = engine.lastConfirmedAutoFree {
            PendantSpaceReceipt(title: "Last confirmed Auto-free", freed: last.freed, remaining: last.remaining,
                                date: last.confirmedAt, earlier: engine.isEarlierSync(last.sync))
        }
    }
}

struct PendantSpaceStage: View {
    let step: SyncEngine.SpaceStep
    let verification: String?
    let freeing: SyncEngine.BacklogFreeingProgress?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(step.title, systemImage: step == .paused ? "pause.circle" : "externaldrive")
                .font(.subheadline.bold())
            if let message = verification ?? step.detail {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            if let freeing {
                ProgressView(value: Double(min(freeing.freed, max(1, freeing.target))), total: Double(max(1, freeing.target)))
                Text("\(freeing.freed.formatted()) of \(freeing.target.formatted()) pages confirmed freed · \(freeing.percentFree) free")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct PendantSpaceReceipt: View {
    let title: String
    let freed: Int
    let remaining: Int
    let date: Date
    let earlier: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(earlier ? "\(title) · Earlier sync" : title).font(.subheadline.bold())
            Text("\(freed.formatted()) pages freed · \(remaining.formatted()) on the Pendant at that check")
                .monospacedDigit()
            Text(date.formatted(date: .abbreviated, time: .shortened))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ProgressRows: View {
    let progress: SyncEngine.Progress
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress.fraction)
            Text("Download · \(progress.received.formatted()) of \(progress.window.count.formatted()) pages")
                .font(.subheadline.monospacedDigit())
            if running, let remaining = progress.transferEstimate, let rate = progress.rate {
                let duration = Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
                Text("About \(duration) of downloading left · \(rate.formatted(.number.precision(.fractionLength(1)))) pages/s")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(progress.transferBreakdown
                 + (progress.conflicts + progress.unverified > 0 ? " · \((progress.conflicts + progress.unverified).formatted()) skipped" : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
            if running, progress.savedInWindow > progress.newInWindow, progress.received < progress.window.count {
                Text("The Pendant resends older pages. Keeper checks them without adding duplicate recordings. Saved pages stay on this iPhone if the connection drops.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ArchiveRetryButton: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        if engine.recoveringArchive {
            ProgressView("Recovering library…")
        } else if let label = engine.archiveRetryLabel, engine.phase == .idle,
                  engine.protectedDataAvailable, !engine.archiveOpening {
            Button(label) { engine.retryArchivePreparation() }
        }
    }
}

struct ArchiveTab: View {
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @AppStorage("keeper.transcription.minimumDurationSeconds") private var minTranscriptionSeconds: Double = 0

    var body: some View {
        NavigationStack {
            List {
                PendantSectionPickerSection()
                Section("Your library") {
                    LabeledContent("Audio saved", value: String(format: "%.1f hrs", Double(engine.summary.pages) * 1.4 / 3600))
                    if !engine.summary.days.isEmpty {
                        NavigationLink {
                            ArchiveDaysView(days: engine.summary.days)
                        } label: {
                            LabeledContent("Days recorded", value: engine.summary.days.count.formatted())
                        }
                    } else {
                        LabeledContent("Days recorded", value: "0")
                    }
                    LabeledContent("Saved pages", value: engine.summary.pages.formatted())
                    if let reason = engine.archiveProtectionReason {
                        LabeledContent("Library status", value: "Stopped to protect your recordings")
                        Text(reason)
                        Text("Do not delete Keeper. Open Diagnostics below to export or copy the diagnostic report.")
                        if let detail = engine.lastFaultDetail {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    } else if engine.libraryProblem != nil || !engine.archiveReady {
                        LabeledContent("Library status", value: engine.libraryProblem == nil
                                       ? (engine.archiveSetupMessage ?? engine.summary.state) : "Unavailable")
                    }
                    if let problem = engine.libraryProblem {
                        Text(problem).foregroundStyle(.red)
                    }
                    ArchiveRetryButton()
                    if engine.ioFaulted || engine.archivePausedUnlocked, let detail = engine.lastFaultDetail {
                        Text(detail).font(.caption2).foregroundStyle(.secondary)
                    }
                }

                if engine.summary.recoveredPendingFiles > 0 {
                    Section("Interrupted saves") { InterruptedCopiesLink() }
                }
                StorageFreeingSettings(autoFreeAfterSync: engine.autoFreeAfterSync,
                                       canToggleAutoFree: engine.canToggleAutoFreeAfterSync,
                                       hasPassedTrial: engine.storageTrialPassed, pending: engine.storagePending,
                                       ownerWantsAutomatic: engine.ownerWantsStorageFreeing,
                                       canStartTrial: engine.canStartStorageTrial,
                                       canFreeBacklog: engine.canFreeArchivedBacklog,
                                       manualFreeBlock: engine.manualFreeBlock,
                                       matchedCopies: engine.interruptedCopies?.matchesAll == true && !engine.summary.hasNonPendingEvidence,
                                       isFreeingBacklog: engine.isFreeingBacklog,
                                       backlogFreed: engine.backlogFreeingProgress?.freed,
                                       backlogTarget: engine.backlogFreeingProgress?.target,
                                       backlogPercentFree: engine.backlogFreeingProgress?.percentFree,
                                       notice: engine.storageNoticeForDisplay,
                                       setAutoFree: engine.setAutoFreeAfterSync,
                                       setAutomatic: engine.setAutomaticStorageFreeing,
                                       startTrial: engine.startStorageTrial,
                                       startBacklogFree: engine.freeArchivedPendantStorage,
                                       stopBacklogFree: engine.cancel)

                if let storage = engine.storage {
                    StorageOffloadSection(storage: storage, revision: engine.storageRevision) {
                        engine.exportArchive(documents: .documentsDirectory, complete: true)
                    }
                }

                if engine.summary.hasNonPendingEvidence {
                    Section {
                        NavigationLink {
                            EvidenceReviewView()
                        } label: {
                            LabeledContent("Review skipped files", value: engine.summary.skippedFileCount.formatted())
                        }
                    } header: {
                        Text("Skipped files")
                    } footer: {
                        Text("Unreadable or extra packets saved during earlier syncs. Your saved recordings are unaffected.")
                    }
                }

                Section("Privacy") {
                    NavigationLink {
                        PausesView()
                    } label: {
                        Label("Private time", systemImage: "lock")
                    }
                }

                #if KEEPER_AI_NETWORK
                if #available(iOS 26.0, *) {
                    MeetingSetupRows { KeeperAIState.shared.reload() }
                }
                #endif

                Section("Transcription") {
                    if let store = automation.media?.transcripts {
                        AutoTranscriptionStatusView(store: store)
                    }
                    Picker("Skip short clips", selection: $minTranscriptionSeconds) {
                        Text("Off").tag(0.0)
                        Text("Under 3s").tag(3.0)
                        Text("Under 5s").tag(5.0)
                        Text("Under 10s").tag(10.0)
                    }
                    .onChange(of: minTranscriptionSeconds) { _, _ in
                        // Completion schedules a scan with the latest setting.
                        guard engine.recordingDatesComplete else { return }
                        if let library = engine.library { automation.schedule(in: library) }
                        automation.retryRecent()
                    }
                    if engine.archiveStoppedForProtection {
                        Text("Transcripts are unavailable while the archive is stopped.").font(.footnote)
                    } else if engine.archiveRetryLabel != nil || engine.recoveringArchive {
                        Text("Transcripts are unavailable until the archive is recovered.").font(.footnote)
                    } else if engine.showsRecordingUpdate && engine.protectedDataAvailable {
                        Text("Recordings are still updating. This setting will apply when the update finishes.")
                            .font(.footnote)
                    } else if let problem = automation.problem {
                        Text(problem).font(.footnote)
                        Button("Retry") {
                            if let library = engine.library { automation.schedule(in: library) }
                        }
                    } else if automation.media?.transcripts == nil {
                        ProgressView(engine.archiveSetupMessage ?? "Opening transcript library")
                    }
                }

                KeeperSpeechLanguageSection()

                ArchiveBackupSection()

                Section {
                    NavigationLink("AI settings") { AISettingsDestination() }
                    NavigationLink("Diagnostics") { DiagnosticsView() }
                    NavigationLink("About") { AboutView() }
                }
            }
            .navigationTitle("Archive")
            .refreshable { engine.refreshSummary() }
            .onAppear { engine.refreshSummary() }
        }
    }
}

private struct ArchiveBackupSection: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        Section {
            if engine.exporting {
                VStack(alignment: .leading, spacing: 6) {
                    if let exp = engine.exportProgress, exp.total > 0 {
                        ProgressView(value: Double(min(exp.completed, exp.total)), total: Double(exp.total))
                        Text("\(exp.stage) \(exp.completed.formatted()) of \(exp.total.formatted()) pages")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            ProgressView()
                            Text(engine.exportProgress?.stage ?? "Saving backup…")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Cancel backup", role: .destructive) { engine.cancelExport() }
            } else {
                Button(exportLabel) {
                    engine.exportArchive(documents: .documentsDirectory)
                }
                .buttonStyle(.borderedProminent)
                .disabled(engine.phase != .idle || engine.maintainingStorage || !engine.summary.canExport)
            }
            if let message = engine.exportMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(message.hasPrefix("Export failed") ? Color.red : Color.secondary)
            }
        } header: {
            Text("Backup & Export")
        } footer: {
            Text("Saves local recordings and interrupted files to Files › On My iPhone › \(KeeperAppName.display) › Exports. For audio moved to iCloud Drive, use Full backup with iCloud audio in Archive.")
        }
    }

    private var exportLabel: String {
        if engine.summary.hasOnlyReceipts { return "Export receipt report" }
        return engine.summary.pages == 0 && engine.summary.hasEvidence ? "Export skipped files" : "Save backup to Files"
    }
}

private struct ArchiveDaysView: View {
    let days: [ArchiveSummary.Day]

    var body: some View {
        List {
            ForEach(days.reversed()) { day in
                LabeledContent(day.day, value: durationLabel(pages: day.pages))
            }
        }
        .navigationTitle("Days recorded")
    }

    private func durationLabel(pages: Int) -> String {
        let minutes = Int((Double(pages) * 1.4 / 60).rounded())
        if minutes >= 60 {
            return String(format: "%.1f hrs", Double(pages) * 1.4 / 3600)
        }
        if minutes >= 1 {
            return "\(minutes) min"
        }
        return "\(pages.formatted()) pages"
    }
}

extension SyncOutcome.Result {
    var label: String {
        switch self {
        case .complete: "Complete"
        case .incomplete: "Incomplete — tap Sync now to finish"
        case .interrupted: "Stopped safely"
        }
    }
}

/// Builds AI settings only when it is opened. A `NavigationLink` makes its destination as soon as the
/// Archive tab is drawn, and AI settings makes `AIServices`, which reads the usage ledger and the
/// activity log; those are read the first time an AI feature is used, never just by showing a tab.
private struct AISettingsDestination: View {
    var body: some View { AISettingsView() }
}

private struct EvidenceReviewView: View {
    @Environment(SyncEngine.self) private var engine
    @State private var review: KeeperArchive.ReviewEvidenceSummary?
    @State private var confirmingClear = false

    var body: some View {
        List {
            Section {
                if engine.clearingReviewEvidence {
                    HStack {
                        ProgressView()
                        Text("Clearing skipped files…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button("Clear skipped files", role: .destructive) { confirmingClear = true }
                        .disabled(!engine.canClearReviewEvidence)
                        .confirmationDialog("Clear skipped files from this iPhone?", isPresented: $confirmingClear) {
                            Button("Clear skipped files", role: .destructive) {
                                engine.clearReviewEvidence()
                            }
                        } message: {
                            Text("Removes unreadable and extra packets from earlier syncs. Your saved recordings are not touched.")
                        }
                }
                if let message = engine.reviewEvidenceMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                if engine.summary.recoveredPendingFiles > 0 {
                    Text("Clearing skipped files does not remove or verify interrupted writes. Keep them on this iPhone.")
                } else {
                    Text("Clearing skipped files leaves verified recordings untouched.")
                }
            }

            Section("Counts") {
                LabeledContent("Unverified packets", value: (review?.unverifiedCount ?? engine.summary.unverifiedFiles).formatted())
                LabeledContent("Differing copies", value: (review?.conflictCount ?? engine.summary.conflictFiles).formatted())
                LabeledContent("Quarantined", value: (review?.quarantineCount ?? engine.summary.quarantinedFiles).formatted())
                if engine.summary.recoveredPendingFiles > 0 {
                    LabeledContent("Separate interrupted saves", value: (review?.pendingCount ?? engine.summary.recoveredPendingFiles).formatted())
                }
            }

            if let review, !review.groups.isEmpty {
                Section {
                    ForEach(review.groups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(group.count.formatted()) × \(group.reason)")
                                .font(.caption.monospaced())
                            if !group.sampleIndices.isEmpty {
                                Text("Sample pages: \(group.sampleIndices.map(String.init).joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Technical details (\(review.sampledUnverified) of \(review.unverifiedCount) sampled)")
                } footer: {
                    Text("Structure only (protobuf field numbers and wire types). No audio bytes or transcripts.")
                }
            } else if review == nil {
                Section {
                    HStack {
                        ProgressView()
                        Text("Checking skipped files…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Skipped files")
        .task(id: engine.storageRevision) {
            review = await engine.inspectReviewEvidence()
        }
    }
}
