import Foundation

/// The source type of imported Limitless history (parity plan phase 6a, docs/keeper-ai-design.md §20).
///
/// Text read from a Limitless export folder is the owner's own history, kept on this iPhone only. It is
/// never sent to a provider, handed off to another app or exported, even once cloud Ask, hand-offs and
/// export are turned on. Every piece of it carries a source ID in its own namespace, so the shared
/// source check, the outbound gate and the hand-off composer can tell it from a Keeper recording:
///
///     limitless-history/<64 lowercase hex digits>
///
/// The digits are a SHA-256 digest the history library makes from the lifelog's ID
/// (`PendantHistory.HistoryIdentifiers`). A `/` never appears in a Keeper recording ID
/// (`PrivateMarkSet.isRecordingID`), so no imported ID can parse as a recording, even though the broader
/// refusal check reserves every ID starting with the namespace name.
public enum ImportedHistorySource {
    /// The namespace's name, without the separator.
    public static let namespace = "limitless-history"
    /// What every imported source ID starts with.
    public static let prefix = namespace + "/"
    /// How screens name the source.
    public static let label = "Limitless history"

    /// The source ID for a digest: 64 lowercase hex digits. Nil for anything else.
    public static func id(digest: String) -> String? {
        isDigest(digest) ? prefix + digest : nil
    }

    /// Whether `id` is a well-formed imported source ID: the prefix, then exactly 64 lowercase hex digits.
    public static func isWellFormed(_ id: String) -> Bool {
        guard id.hasPrefix(prefix) else { return false }
        return isDigest(String(id.dropFirst(prefix.count)))
    }

    /// Whether `id` claims the namespace at all, well formed or not: it starts with the namespace's name
    /// in any letter case, after any leading white space. Every outbound check refuses such an ID, so a
    /// damaged or hand-made variant (`LIMITLESS-HISTORY/…`, `limitless-history:…`) is refused too.
    public static func claimsNamespace(_ id: String) -> Bool {
        let trimmed = id.drop { $0.isWhitespace || $0.isNewline }
        return trimmed.prefix(namespace.count).lowercased() == namespace
    }

    /// Whether any of `ids` claims the namespace.
    public static func containsImported<S: Sequence>(_ ids: S) -> Bool where S.Element == String {
        ids.contains(where: claimsNamespace)
    }

    /// Whether text from these sources must stay on this iPhone because of imported history: any source
    /// claims the namespace, alone or mixed with recordings. Request assembly sets the router's
    /// `includesPrivateMaterial` from this as well as from the Private marks; the outbound gate refuses
    /// such a request whatever the marks say (`OutboundGate.verdicts`).
    public static func mustStayOnDevice(_ sources: TextSources) -> Bool {
        switch sources {
        case .ownerTextOnly, .unknown: false
        case .recordings(let ids): containsImported(ids)
        }
    }

    private static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Where checked text is going.
public enum SourceDestination: Sendable, Equatable {
    /// Staying on this iPhone, as on-device Ask, search and screens use it. Imported history may be used.
    case onDevice
    /// Leaving this iPhone: a provider request, a hand-off, Share, Copy, a Shortcuts result or an export.
    /// Imported history never may, alone or mixed with recordings.
    case offPhone
}

extension SourceCheck {
    /// The shared source check for a destination.
    ///
    /// - `.offPhone`: an item with any source claiming the imported-history namespace is left out,
    ///   whatever the marks say; the rest are judged exactly as `filter(_:marks:snapshots:)` judges them.
    /// - `.onDevice`: a well-formed imported source is allowed without reading the marks, since the
    ///   Private marks cover Keeper recordings and days only. Every other source is judged exactly as
    ///   `filter(_:marks:snapshots:)` judges it, so an item that mixes imported history with a Private or
    ///   unknown recording is still left out, and a malformed namespace claim counts as Private.
    ///
    /// `filter(_:marks:snapshots:)` without a destination is unchanged: it never knew this namespace, so
    /// it counts every imported source as Private, for every caller written before phase 6a.
    public static func filter<Value: Sendable>(_ items: [SourcedItem<Value>], marks: any PrivacyMarks,
                                               snapshots: [String: TranscriptSource]? = nil,
                                               destination: SourceDestination) async -> Result<Value> {
        switch destination {
        case .offPhone:
            var kept: [SourcedItem<Value>] = []
            var importedOut = 0
            var imported = Set<String>()
            for item in items {
                let claimed = item.sources.filter(ImportedHistorySource.claimsNamespace)
                if claimed.isEmpty {
                    kept.append(item)
                } else {
                    importedOut += 1
                    imported.formUnion(claimed)
                }
            }
            var result = await filter(kept, marks: marks, snapshots: snapshots)
            result.leftOut += importedOut
            result.privateRecordings.formUnion(imported)
            return result
        case .onDevice:
            // Judge each item's recording sources as before, with its imported sources set aside.
            var allowedImported = Set<String>()
            var malformed = Set<String>()
            var judged: [SourcedItem<Int>] = []
            for (index, item) in items.enumerated() {
                let claimed = item.sources.filter(ImportedHistorySource.claimsNamespace)
                for id in claimed {
                    if ImportedHistorySource.isWellFormed(id) { allowedImported.insert(id) } else { malformed.insert(id) }
                }
                let recordings = item.sources.subtracting(claimed)
                if !recordings.isEmpty { judged.append(SourcedItem(sources: recordings, value: index)) }
            }
            let recordingResult = await filter(judged, marks: marks, snapshots: snapshots)
            let allowedRecordingItems = Set(recordingResult.allowed.map(\.value))
            var allowed: [SourcedItem<Value>] = []
            var leftOut = 0
            for (index, item) in items.enumerated() {
                let claimed = item.sources.filter(ImportedHistorySource.claimsNamespace)
                let recordings = item.sources.subtracting(claimed)
                let importedOK = claimed.isDisjoint(with: malformed)
                let recordingsOK = recordings.isEmpty || allowedRecordingItems.contains(index)
                if !item.sources.isEmpty && importedOK && recordingsOK {
                    allowed.append(item)
                } else {
                    leftOut += 1
                }
            }
            var result = Result(allowed: allowed, leftOut: leftOut,
                                privateRecordings: recordingResult.privateRecordings.union(malformed))
            result.importedSources = allowedImported.intersection(allowed.reduce(into: Set<String>()) { $0.formUnion($1.sources) })
            return result
        }
    }
}
