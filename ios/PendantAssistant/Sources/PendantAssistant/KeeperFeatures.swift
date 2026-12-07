import PendantModels

/// Features this build of Keeper turns on or off (docs/keeper-ai-design.md §11).
public enum KeeperFeatures {
    /// Whether transcript or note text may leave Keeper by another app: the ChatGPT, Gemini and Claude
    /// hand-offs, Share and Copy from the hand-off sheet, the "Get Keeper transcripts" Shortcuts action,
    /// and requests with transcript sources through the outbound gate.
    ///
    /// Off in this release: the export privacy design is still under review, so Keeper ships the
    /// Private marks, transcripts, search, AI notes and on-device Ask without any way for transcript text
    /// to leave. The export code stays in the tree for a later release to turn back on. With it off,
    /// every way out fails closed twice: no screen or Shortcuts action offers it, and each release
    /// entry point refuses (`HandoffComposer.release`, `isReleasable` and `isCurrent`,
    /// `ShortcutHandlers.prepareTranscripts`, `release` and `checkCurrent`, and the app's
    /// `releaseForShare`).
    public static let transcriptExport = false

    /// The outbound gate the app uses. With export off it judges every recording Private, as before
    /// phase 2b (`EveryRecordingPrivate`), so no request with transcript sources can pass, whatever
    /// the marks say; it keeps the marks' revision and holds counter.
    public static func outboundGate(marks: StoredPrivacyMarks, exportEnabled: Bool = transcriptExport,
                                    policies: @escaping @Sendable () async -> [Feature: FeaturePolicy]) -> OutboundGate {
        guard exportEnabled else {
            let pending = marks.pending
            return OutboundGate(policies: policies, marks: EveryRecordingPrivate(), revision: marks.settingsRevision,
                                holds: { pending.generation })
        }
        return marks.outboundGate(policies: policies)
    }
}
