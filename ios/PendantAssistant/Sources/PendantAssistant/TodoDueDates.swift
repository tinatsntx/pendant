import Foundation

/// A to-do's due date, read from the words it was said in, never guessed (§16). Keeper sets one only when
/// the sentence states a day explicitly, in English or Spanish (decision 5):
///
/// - "today", "tonight", "hoy", "esta noche", "esta mañana" (this morning): the day the passage was said.
/// - "tomorrow", "mañana" (not "la mañana", the morning): the next day; "the day after tomorrow",
///   "pasado mañana": the day after.
/// - A weekday ("Friday", "on Friday", "by next Friday", "el viernes"): the first such day after the day it
///   was said, so "Friday" said on a Friday is a week later. "next" does not add a week. A weekday that has
///   passed ("last Friday", "this past Monday", "the previous Tuesday", "el viernes pasado", "el pasado lunes",
///   "el lunes anterior") is no due date. A weekday followed by a calendar date ("Friday, December 11",
///   "el viernes 11 de diciembre") is that date, the more exact of the two.
/// - A month and a day ("December 12", "12 December", "Dec 12th", "12 de diciembre"), with a year when one
///   follows: that date, or, without a year, its next occurrence on or after the day it was said, however many
///   years ahead ("February 29" said in 2026 is 29 February 2028). A date no year has ("April 31") is none.
/// - With a day, a time: "at 3", "at 3:30 pm", "at 15:00", "3pm", "noon", "a las 5", "a las 17:30",
///   "mediodía". "at 3" with no am or pm reads as 3:00 in the afternoon from 1 to 7, else as said. A time
///   with no day sets nothing.
///
/// Relative words resolve against the day the passage was said, in the transcript store's zone: a recording
/// synced or transcribed days later still gets the day its speaker meant. Numeric dates such as "12/1" are
/// left alone (month first or day first can't be told), and so is anything vaguer ("next week", "soon").
public enum TodoDueDates {
    public static func resolve(_ sentence: String, spokenAt: Date, timeZone: TimeZone) -> TodoDue? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let words = tokens(sentence)
        guard let day = date(in: words, spokenAt: spokenAt, calendar: calendar) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return TodoDue(day: formatter.string(from: day), time: time(in: words))
    }

    /// Lowercased words without accents, keeping ":" inside a time ("3:30").
    static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == ":") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ":")) }
            .filter { !$0.isEmpty }
    }

    static let weekdays: [String: Int] = [
        "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7,
        "domingo": 1, "lunes": 2, "martes": 3, "miercoles": 4, "jueves": 5, "viernes": 6, "sabado": 7,
    ]

    static let months: [String: Int] = [
        "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7, "august": 8,
        "september": 9, "october": 10, "november": 11, "december": 12,
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9, "oct": 10,
        "nov": 11, "dec": 12,
        "enero": 1, "febrero": 2, "marzo": 3, "abril": 4, "mayo": 5, "junio": 6, "julio": 7, "agosto": 8,
        "septiembre": 9, "setiembre": 9, "octubre": 10, "noviembre": 11, "diciembre": 12,
    ]

    /// A day of the month: "12", "12th", "1st", "2nd", "3rd".
    static func dayOfMonth(_ word: String) -> Int? {
        var digits = word
        for suffix in ["st", "nd", "rd", "th"] where digits.hasSuffix(suffix) && digits.count > suffix.count {
            digits.removeLast(suffix.count)
            break
        }
        guard digits.count <= 2, digits.allSatisfy(\.isASCII), let day = Int(digits), (1...31).contains(day) else { return nil }
        return day
    }

    private static func date(in words: [String], spokenAt: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: spokenAt)
        func adding(_ days: Int) -> Date? { calendar.date(byAdding: .day, value: days, to: today) }
        for (index, word) in words.enumerated() {
            let next = index + 1 < words.count ? words[index + 1] : nil
            let previous = index > 0 ? words[index - 1] : nil
            switch word {
            case "today", "tonight", "hoy":
                return today
            case "noche" where previous == "esta":
                return today
            case "tomorrow":
                if previous == "after", index >= 2, words[index - 2] == "day" { return adding(2) }
                return adding(1)
            case "manana":
                if previous == "pasado" { return adding(2) }
                // "la mañana", "de la mañana", "por la mañana": the morning, not tomorrow.
                if previous == "la" || previous == "las" { continue }
                // "esta mañana": this morning, the day it was said.
                if previous == "esta" { return today }
                return adding(1)
            default:
                break
            }
            if let weekday = weekdays[word] {
                // A weekday that has passed is no due date: "last Friday", "el viernes pasado".
                if ["last", "past", "previous", "pasado", "pasada"].contains(previous ?? "")
                    || ["pasado", "pasada", "anterior"].contains(next ?? "") {
                    continue
                }
                // "Friday, December 11", "el viernes 11 de diciembre": the date that follows is read next instead.
                if startsCalendarDate(at: index + 1, in: words) { continue }
                let current = calendar.component(.weekday, from: today)
                let ahead = (weekday - current + 7) % 7
                return adding(ahead == 0 ? 7 : ahead)
            }
            // "December 12", "Dec 12th", optionally with a year. "mar" (the sea) never starts one: speech is
            // transcribed "March". "may" does not after a pronoun ("may I", "we may 2 ..." are not dates).
            if let month = months[word], word != "mar", let next, let day = dayOfMonth(next),
               word != "may" || index == 0 || !["i", "you", "we", "they", "he", "she", "it"].contains(previous ?? "") {
                // An impossible date ("April 31") is no due date, but a real one later in the sentence still is (G6).
                if let found = occurrence(month: month, day: day, year: year(after: index + 1, in: words), from: today, calendar: calendar) {
                    return found
                }
                continue
            }
            // "12 December", "12 de diciembre", optionally with a year.
            if let day = dayOfMonth(word), next != nil {
                let joined = next == "de" || next == "of"
                let monthIndex = index + (joined ? 2 : 1)
                guard monthIndex < words.count, let month = months[words[monthIndex]] else { continue }
                // Month names that are also everyday words ("may", "mar", the sea) count only after "of" or "de".
                if ["may", "mar"].contains(words[monthIndex]), !joined { continue }
                if let found = occurrence(month: month, day: day, year: year(after: monthIndex, in: words), from: today, calendar: calendar) {
                    return found
                }
                continue
            }
        }
        return nil
    }

    /// Whether a month and a day start at `index`: "December 11", "Dec 11th", "11 December", "11 de diciembre", read
    /// as `date(in:)` reads them.
    static func startsCalendarDate(at start: Int, in words: [String]) -> Bool {
        guard start < words.count else { return false }
        let index = ["the", "el"].contains(words[start]) ? start + 1 : start
        guard index + 1 < words.count else { return false }
        let word = words[index], next = words[index + 1]
        if months[word] != nil, word != "mar", dayOfMonth(next) != nil { return true }
        guard dayOfMonth(word) != nil else { return false }
        let joined = next == "de" || next == "of"
        let monthIndex = index + (joined ? 2 : 1)
        guard monthIndex < words.count, months[words[monthIndex]] != nil else { return false }
        return joined || !["may", "mar"].contains(words[monthIndex])
    }

    /// A four-digit year right after `index` (or after "de"/"of"), if any.
    private static func year(after index: Int, in words: [String]) -> Int? {
        var position = index + 1
        if position < words.count, words[position] == "de" || words[position] == "of" { position += 1 }
        guard position < words.count, words[position].count == 4, let year = Int(words[position]), (2000...2200).contains(year) else {
            return nil
        }
        return year
    }

    private static func occurrence(month: Int, day: Int, year: Int?, from today: Date, calendar: Calendar) -> Date? {
        let thisYear = calendar.component(.year, from: today)
        func make(_ year: Int) -> Date? {
            let components = DateComponents(calendar: calendar, timeZone: calendar.timeZone, year: year, month: month, day: day)
            guard let date = calendar.date(from: components),
                  calendar.component(.month, from: date) == month, calendar.component(.day, from: date) == day else { return nil }
            return date
        }
        if let year { return make(year) }
        // The next occurrence on or after today: within a year for most dates, up to eight years ahead for February
        // 29 (a century year not divisible by 400 has none). A date no year has is none.
        for candidate in thisYear...(thisYear + 8) {
            if let date = make(candidate), date >= today { return date }
        }
        return nil
    }

    /// `HH:mm` from "at 3", "at 3:30 pm", "15:00", "3pm", "noon", "a las 5", "mediodía"; nil when none.
    static func time(in words: [String]) -> String? {
        for (index, word) in words.enumerated() {
            if word == "noon" || word == "mediodia" { return "12:00" }
            let next = index + 1 < words.count ? words[index + 1] : nil
            let afterNext = index + 2 < words.count ? words[index + 2] : nil
            let previous = index > 0 ? words[index - 1] : nil
            let beforePrevious = index > 1 ? words[index - 2] : nil
            var text = word
            var meridiem: String?
            for suffix in ["am", "pm"] where text.hasSuffix(suffix) && text.count > suffix.count {
                text.removeLast(suffix.count)
                meridiem = suffix
                break
            }
            guard let clock = clock(text) else { continue }
            if meridiem == nil {
                if next == "am" || next == "pm" { meridiem = next }
                else if (next == "a" || next == "p"), afterNext == "m" { meridiem = next! + "m" }
            }
            // With "am" or "pm" the hour is 1 to 12: "0pm" and "13pm" are no time (Gemini review G6).
            if meridiem != nil, !(1...12).contains(clock.hour) { continue }
            let introduced = previous == "at" || (previous == "las" && beforePrevious == "a") || (previous == "la" && beforePrevious == "a")
            guard meridiem != nil || introduced || text.contains(":") else { continue }
            var hour = clock.hour
            if meridiem == "pm", hour < 12 { hour += 12 }
            if meridiem == "am", hour == 12 { hour = 0 }
            if meridiem == nil, !text.contains(":"), (1...7).contains(hour) { hour += 12 }
            guard (0...23).contains(hour) else { continue }
            return String(format: "%02d:%02d", hour, clock.minute)
        }
        return nil
    }

    private static func clock(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let hour = Int(parts[0]), hour <= 23 else { return nil }
        let minute = parts.count == 2 ? Int(parts[1]) ?? 99 : 0
        guard minute <= 59, parts.count == 1 || parts[1].count == 2 else { return nil }
        return (hour, minute)
    }
}
