import Foundation

/// Which build is on this iPhone, read from the app's Info dictionary for **Archive → About**.
///
/// The GitHub Actions sideload build (Keeper S) sets `CFBundleVersion` to the run number and adds the
/// short commit (`KeeperGitCommit`) and the UTC build time (`KeeperBuildDate`, ISO 8601). An Xcode
/// build has neither key, so it shows "Local build" and no build time.
struct KeeperBuildInfo: Equatable, Sendable {
    static let commitKey = "KeeperGitCommit"
    static let buildDateKey = "KeeperBuildDate"
    static let localBuild = "Local build"
    static let unknown = "Unknown"

    let appName: String
    /// `CFBundleShortVersionString`, such as 0.2.0. Nil when missing or empty.
    let version: String?
    /// `CFBundleVersion`. In CI this is the GitHub Actions run number. Nil when missing or empty.
    let build: String?
    /// The short git commit. Nil for a local build.
    let commit: String?
    /// When CI built the app. Nil when the key is missing or not an ISO 8601 time.
    let builtAt: Date?

    init(info: [String: Any], appName: String) {
        self.appName = appName
        version = Self.text(info["CFBundleShortVersionString"])
        build = Self.text(info["CFBundleVersion"])
        commit = Self.text(info[Self.commitKey])
        builtAt = Self.text(info[Self.buildDateKey]).flatMap(Self.parseISO8601)
    }

    var versionLabel: String { version ?? Self.unknown }
    var buildLabel: String { build ?? Self.unknown }
    var commitLabel: String { commit ?? Self.localBuild }

    /// The build time in the given locale and time zone, or nil to hide the row.
    func builtLabel(locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        guard let builtAt else { return nil }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
        style.timeZone = timeZone
        return builtAt.formatted(style)
    }

    /// One line for a bug report, such as "Keeper S 0.2.0 (15) · ecb837d".
    var summaryLine: String {
        var line = appName
        if let version { line += " \(version)" }
        if let build { line += " (\(build))" }
        return line + " · \(commitLabel)"
    }

    private static func text(_ value: Any?) -> String? {
        let raw: String
        switch value {
        case let string as String: raw = string
        case let number as Int: raw = String(number)
        default: return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseISO8601(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

extension KeeperBuildInfo {
    /// This install's build, from the main bundle.
    static var current: KeeperBuildInfo {
        KeeperBuildInfo(info: Bundle.main.infoDictionary ?? [:], appName: KeeperAppName.display)
    }
}
