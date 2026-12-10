import Foundation
import PendantCore

enum PageOutcome: Sendable {
    case audio(timestamp: UInt64, packets: Int)
    case skipped
    case issue(RecordingIssue.Reason)
}

struct RecordingGroups {
    let root: URL
    let maximumGap: TimeInterval
    private let maximumPackets = Int(PendantOpus.maximumDuration) * PendantOpus.packetsPerSecond

    private var recordings: [Recording] = []
    private var allIssues: [RecordingIssue] = []
    private var pendingIssues: [RecordingIssue] = []
    private var currentIssues: [RecordingIssue] = []
    private var scope: PageScope?
    private var previousIndex: UInt32?
    private var previousTime: UInt64?
    private var slices: [PageSlice] = []
    private var clock = RecordingClock(packetsPerSecond: PendantOpus.packetsPerSecond)

    init(root: URL, maximumGap: TimeInterval) {
        self.root = root
        self.maximumGap = maximumGap
    }

    mutating func add(_ entry: LedgerEntry, result: PageOutcome, inCloud: Bool = false) {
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
            appendAudio(entry, timestamp: timestamp, count: packets, inCloud: inCloud)
        }
    }

    private mutating func appendAudio(_ entry: LedgerEntry, timestamp: UInt64, count: Int, inCloud: Bool) {
        // Omi's pinned LimitlessProtocol.swift:245-270 reads the page timestamp in epoch milliseconds.
        let pageStart = Date(timeIntervalSince1970: Double(timestamp) / 1_000)
        if let previousTime,
           timestamp < previousTime || Double(timestamp - previousTime) / 1_000 > maximumGap ||
           pageStart.timeIntervalSince(clock.start) >= PendantOpus.maximumDuration {
            endRecording()
        }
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
            clock.append(pageStart: pageStart, packets: packets)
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
                                    archiveRoot: root, slices: slices, clock: clock))
        currentIssues.removeAll()
        slices.removeAll()
        clock = RecordingClock(packetsPerSecond: PendantOpus.packetsPerSecond)
        previousTime = nil
    }

    mutating func finish() -> RecordingIndex.Snapshot {
        endRecording()
        attachIssuesToPrevious()
        recordings.sort {
            if $0.start != $1.start { return $0.start > $1.start }
            return $0.id < $1.id
        }
        return RecordingIndex.Snapshot(recordings: recordings, issues: allIssues)
    }
}
