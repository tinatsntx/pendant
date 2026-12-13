import Foundation

/// One narrowly scoped, opt-in Shortcuts exchange. Eligibility never replaces MeetingHandoff's
/// verification. Keep neither a transcript copy nor arbitrary, unbound model output in this ledger.
public struct MeetingAutomation: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let fingerprint: String
        public let start: Date
        public let end: Date
        public let issued: Date
        public let token: UUID
        public fileprivate(set) var draft: String?

        public func wrap(_ prompt: String) -> String {
            "Keeper reference \(token.uuidString) (omit this reference from the notes).\n" + prompt
        }
    }

    public private(set) var entries: [Entry] = []
    public init() {}

    public static func soundsLikeWork(_ lines: [String]) -> Bool {
        var work = false
        for line in lines {
            if MeetingSignal.likelyPlayback(line) { return false }
            if work { continue }
            let words = " " + QueryTerms.words(line).joined(separator: " ") + " "
            work = MeetingSignal.commitment(line) ||
                ["meeting agenda", "action items", "our next meeting", "next steps", "we decided",
                 "we approved", "we agreed", "the deadline", "project update", "follow up with",
                 "send the proposal", "the budget", "client meeting", "project timeline"]
                .contains { words.contains(" " + $0 + " ") }
        }
        return work
    }

    public func eligible(start: Date, end: Date, since: Double, now: Date, playback: PlaybackTimes) -> Bool {
        guard since > 0, start.timeIntervalSince1970 >= since, start <= end,
              now.timeIntervalSince(start) <= 86400, now.timeIntervalSince(end) >= 120,
              !playback.overlaps(from: start, through: end) else { return false }
        // Late speech or a transcript correction can regroup the same meeting under a new fingerprint.
        return !entries.contains { $0.start <= end && start <= $0.end }
    }

    public mutating func reserve(_ fingerprint: String, start: Date, end: Date, since: Double,
                                 now: Date, playback: PlaybackTimes) -> Entry? {
        guard !fingerprint.isEmpty, !entries.contains(where: { $0.fingerprint == fingerprint }),
              eligible(start: start, end: end, since: since, now: now, playback: playback) else { return nil }
        let entry = Entry(fingerprint: fingerprint, start: start, end: end, issued: now, token: UUID())
        // Bound storage without evicting a recent reservation and authorizing a duplicate hand-off.
        if entries.count >= 128 {
            guard let oldest = entries.first, now.timeIntervalSince(oldest.issued) > 86400 else { return nil }
            entries.removeFirst()
        }
        entries.append(entry)
        return entry
    }

    /// Match the original Shortcut variable, never an identifier chosen or echoed by a model.
    public func pending(_ original: String, since: Double, now: Date) -> Entry? {
        guard since > 0, original.utf8.count <= 1_300_000,
              let reference = original.split(separator: "\n", maxSplits: 1).first else { return nil }
        return entries.last { entry in
            entry.draft == nil && entry.start.timeIntervalSince1970 >= since &&
            entry.issued <= now && now.timeIntervalSince(entry.issued) < 3600 &&
            reference == entry.wrap("").dropLast()
        }
    }

    public mutating func finish(original: String, verified: String, fingerprint: String, draft: String,
                                since: Double, now: Date, playback: PlaybackTimes) -> Bool {
        guard let entry = pending(original, since: since, now: now), entry.fingerprint == fingerprint,
              !playback.overlaps(from: entry.start, through: entry.end),
              entry.wrap(verified).utf8.elementsEqual(original.utf8),
              draft.utf8.count <= 24_000, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft != original, let index = entries.lastIndex(where: { $0.token == entry.token }) else { return false }
        entries[index].draft = draft
        return true
    }
}
