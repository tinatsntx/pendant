import Foundation
import PendantCore

enum PageOutcome: Sendable {
    case audio(timestamp: UInt64?, packets: Int)
    case skipped
    case issue(RecordingIssue.Reason)
}

/// A page is counted once, including when the recording splits inside it.
/// Missing page ranges have no saved data and are not counted.
public struct RecordingDayCoverage: Sendable, Equatable {
    public private(set) var audio = 0
    public private(set) var deviceData = 0
    public private(set) var encrypted = 0
    public private(set) var unsupported = 0
    public private(set) var audioFieldOnly = 0
    public private(set) var unknown = 0
    public private(set) var unavailable = 0

    public var total: Int { audio + deviceData + encrypted + unsupported + audioFieldOnly + unknown + unavailable }

    public var diagnosticCounts: String {
        "checked=\(total) audio=\(audio) deviceOnly=\(deviceData) encrypted=\(encrypted) " +
        "unsupported=\(unsupported) audioFieldWithoutPackets=\(audioFieldOnly) unknown=\(unknown) unavailable=\(unavailable)"
    }

    /// Restrict conclusions to what the index actually recognized. In particular,
    /// a control flag can be present in an audio field without any sound.
    public var missingAudioExplanation: String? {
        guard total > 0, audio == 0 else { return nil }
        if deviceData == total {
            return "Keeper recognized device updates but couldn’t find audio in the saved pages."
        }
        if unavailable > 0 {
            return "Keeper couldn’t check all the audio. Unlock this iPhone and check Archive Issues in Recordings."
        }
        if encrypted > 0 {
            return "Some audio is marked as encrypted. Keeper couldn’t find any playable clips."
        }
        if unsupported > 0 {
            return "Keeper found audio in a format it can’t play or transcribe."
        }
        if audioFieldOnly > 0 {
            return "Audio fields can include start and stop markers. Keeper found no playable sound."
        }
        return "Keeper found no playable audio in these pages. Check the recording light and try a short test recording."
    }

    mutating func add(_ result: PageOutcome, layout: FlashPage.PacketlessLayout?) {
        switch result {
        case .audio: audio += 1
        case .issue(.encryptedPage): encrypted += 1
        case .issue(.unsupportedPackets): unsupported += 1
        case .skipped, .issue(.unrecognizedData):
            switch layout {
            case .deviceData: deviceData += 1
            case .audioField: audioFieldOnly += 1
            case .unknown, nil: unknown += 1
            }
        case .issue: unavailable += 1
        }
    }
}

struct RecordingGroups {
    let root: URL
    let maximumGap: TimeInterval
    private let maximumPackets = Int(PendantOpus.maximumDuration) * PendantOpus.packetsPerSecond

    private var recordings: [Recording] = []
    private var audioByDay: [String: RecordingDayCoverage] = [:]
    private var allIssues: [RecordingIssue] = []
    private var pendingIssues: [RecordingIssue] = []
    private var currentIssues: [RecordingIssue] = []
    private var scope: PageScope?
    private var previousIndex: UInt32?
    private var previousTime: UInt64?
    private var trusted = false
    private let dates: RecordingTime.ReceiptReader?
    private var slices: [PageSlice] = []
    private var clock = RecordingClock(packetsPerSecond: PendantOpus.packetsPerSecond)

    init(root: URL, maximumGap: TimeInterval) {
        self.root = root
        dates = RecordingTime.ReceiptReader(in: root)
        self.maximumGap = maximumGap
    }

    mutating func add(_ entry: LedgerEntry, result: PageOutcome, inCloud: Bool = false,
                      layout: FlashPage.PacketlessLayout? = nil) {
        add(entry, result: result, inCloud: inCloud, layout: layout,
            pageDate: Self.trustedDate(entry, result: result, dates: dates))
    }

    // Read the phone's receipt on every scan, including checkpoint hits. Large
    // scans do this on the page worker before reducing results in ledger order.
    static func trustedDate(_ entry: LedgerEntry, result: PageOutcome, dates: RecordingTime.ReceiptReader?) -> Date? {
        guard case let .audio(milliseconds, _) = result, let milliseconds else { return nil }
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        return dates?.trustedDate(scope: entry.scope, index: entry.index) == date ? date : nil
    }

    mutating func add(_ entry: LedgerEntry, result: PageOutcome, inCloud: Bool,
                      layout: FlashPage.PacketlessLayout?, pageDate: Date?) {
        // Preserve the archive route. A fallback day folder is not a recording date.
        if case .audio = result, pageDate == nil {
            audioByDay[Recording.unknownDateLabel, default: RecordingDayCoverage()].add(result, layout: layout)
        } else if entry.rawPath.hasPrefix("raw/") {
            let day = entry.rawPath.dropFirst(4).prefix { $0 != "/" }
            audioByDay[String(day), default: RecordingDayCoverage()].add(result, layout: layout)
        }
        if scope != entry.scope {
            endRecording()
            attachIssuesToPrevious()
            pendingIssues.removeAll()
            previousIndex = nil
            scope = entry.scope
        }
        if let previousIndex, entry.index > previousIndex, entry.index - previousIndex > 1 {
            endRecording()
            addIssue(.missingPages, indices: (previousIndex + 1)...(entry.index - 1), scope: entry.scope)
        }
        previousIndex = entry.index

        switch result {
        case .skipped:
            endRecording()
        case .issue(let reason):
            endRecording()
            addIssue(reason, indices: entry.index...entry.index, scope: entry.scope)
        case let .audio(timestamp, packets):
            appendAudio(entry, timestamp: timestamp ?? 0, date: pageDate, count: packets, inCloud: inCloud)
        }
    }

    private mutating func appendAudio(_ entry: LedgerEntry, timestamp: UInt64, date: Date?, count: Int, inCloud: Bool) {
        // Omi's pinned LimitlessProtocol.swift:245-270 reads the page timestamp in epoch milliseconds.
        let pageStart = date ?? Date(timeIntervalSince1970: 0)
        if let previousTime,
           trusted != (date != nil) || timestamp < previousTime || Double(timestamp - previousTime) / 1_000 > maximumGap ||
           pageStart.timeIntervalSince(clock.start) >= PendantOpus.maximumDuration {
            endRecording()
        }
        trusted = date != nil
        if !pendingIssues.isEmpty {
            attachIssuesToPrevious()
            currentIssues = pendingIssues
            pendingIssues.removeAll()
        }

        var offset = 0
        while offset < count {
            let length = min(maximumPackets - clock.packetCount, count - offset)
            let packets = offset..<(offset + length)
            slices.append(PageSlice(entry: entry, packets: packets, inCloud: inCloud, reachesPageEnd: packets.upperBound == count))
            // Unknown pages still have a usable relative playback timeline.
            clock.append(pageStart: date ?? pageStart.addingTimeInterval(clock.duration), packets: packets)
            offset += length
            previousTime = timestamp
            if clock.packetCount == maximumPackets { endRecording() }
        }
    }

    private mutating func addIssue(_ reason: RecordingIssue.Reason, indices: ClosedRange<UInt32>, scope: PageScope) {
        let issue = RecordingIssue(scope: scope, indices: indices, reason: reason)
        pendingIssues.append(issue)
        allIssues.append(issue)
    }

    // Issues between playable runs belong to both neighbors. Preserve them in the snapshot
    // even if the scope has no playable run at all.
    private mutating func attachIssuesToPrevious() {
        guard !pendingIssues.isEmpty, let last = recordings.indices.last, recordings[last].scope == scope else { return }
        recordings[last].issues.append(contentsOf: pendingIssues)
    }

    private mutating func endRecording() {
        guard let scope, !slices.isEmpty else { return }
        recordings.append(Recording(scope: scope, issues: currentIssues,
                                    archiveRoot: root, slices: slices, clock: clock, hasTrustedDate: trusted))
        currentIssues.removeAll()
        slices.removeAll()
        clock = RecordingClock(packetsPerSecond: PendantOpus.packetsPerSecond)
        previousTime = nil
    }

    mutating func finish() -> RecordingIndex.Snapshot {
        endRecording()
        attachIssuesToPrevious()
        recordings.sort {
            if $0.hasTrustedDate != $1.hasTrustedDate { return $0.hasTrustedDate }
            if $0.start != $1.start { return $0.start > $1.start }
            return $0.id < $1.id
        }
        return RecordingIndex.Snapshot(recordings: recordings, issues: allIssues, audioByDay: audioByDay)
    }
}
