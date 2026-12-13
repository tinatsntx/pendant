import PendantModels

/// Features this build of Keeper turns on or off (docs/keeper-ai-design.md §11).
public enum KeeperFeatures {
    /// Only the verified conversation the owner confirms in Today. No automatic or provider access.
    public static let selectedMeeting = true

    /// General transcript and note export to another app: the ChatGPT, Gemini and Claude
    /// hand-offs, Share and Copy from the hand-off sheet, the "Get Keeper transcripts" Shortcuts action,
    /// and requests with transcript sources through the outbound gate.
    ///
    /// Off in this release: the export privacy design is still under review, so Keeper ships the
    /// Private marks, transcripts, search, AI notes and on-device Ask without general hand-offs.
    /// The single confirmed meeting above has a separate permission. With general export off,
    /// every way out fails closed twice: no screen or Shortcuts action offers it, and each release
    /// entry point refuses (`HandoffComposer.release`, `isReleasable` and `isCurrent`,
    /// `ShortcutHandlers.prepareTranscripts`, `release` and `checkCurrent`, and the app's
    /// `releaseForShare`).
    public static let transcriptExport = false

    /// Keeper's Shortcuts actions: "Save AI result to Keeper", and "Get Keeper transcripts" with
    /// export. Off in this release, with hand-offs and Share. App Intents registers every `AppIntent`
    /// type an app compiles, so `KeeperShortcuts.swift` compiles only under `KEEPER_SHORTCUTS`, which is
    /// defined nowhere: no intent and no App Shortcut registers. A build that defines it still refuses
    /// in each `perform` while this is false.
    public static let shortcuts = false

    /// Gate 3c of the parity plan: Ask on a cloud or Mac model, with its consent sheet. Off, and only a
    /// hook in this release (phase 3b-1): Ask is built with `OnDeviceAskModel` alone, which routes with
    /// every request counted as Private, so the router never picks a model off the phone. Turning this on
    /// needs export (#32) or an owner-approved gate split, a consent sheet on first use and its own
    /// review; nothing reads it yet.
    public static let cloudAsk = false

    /// What a Shortcuts action says while `shortcuts` is off.
    public static let shortcutsOffMessage = "Shortcuts actions are turned off in this version of Keeper."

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
