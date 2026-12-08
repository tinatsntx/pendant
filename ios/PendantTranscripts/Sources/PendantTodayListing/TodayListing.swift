/// What Today shows for a day it lists (review of PR #28 at 8409fc4). `main` lists exactly the days its
/// query returns: every day with an indexed summary, or the days whose summary matches the search. A
/// host can list more days for its own notes (Keeper's AI notes). Such a day may have recordings that
/// `main` would not show yet (a Private recording awaiting its first summary) or a summary file the
/// index no longer names, so it shows only the host's notes: nothing reads a transcript or a summary
/// for it.
public enum TodayDayContent: Sendable, Hashable {
    /// `main`'s day: its summary and passages, with the host's sections first.
    case full
    /// Listed only for the host's notes: just those notes.
    case notesOnly
}

public enum TodayListing {
    /// `.full` only for a day `main`'s query returned (`qualifying`); every other day, one listed only
    /// for the host's notes included, is `.notesOnly`.
    public static func content(for day: String, qualifying: Set<String>, noteDays: Set<String>) -> TodayDayContent {
        qualifying.contains(day) ? .full : .notesOnly
    }

    /// The days to list, newest first: `main`'s days and the host's note days, each once.
    public static func days(qualifying: [String], noteDays: [String]) -> [String] {
        Array(Set(qualifying).union(noteDays)).sorted(by: >)
    }
}
