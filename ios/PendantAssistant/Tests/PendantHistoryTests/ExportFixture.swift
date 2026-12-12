import Foundation
@testable import PendantHistory

// Synthetic `api_export.py` folders for the history tests: made-up lifelogs and fake Ogg bytes, laid out as
// the exporter writes them (see HistoryFormat.swift). No real recording, transcript or account is used.

/// A temporary folder removed when the test ends.
final class TemporaryFolder {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// One synthetic lifelog as the API returns it.
func lifelog(_ id: String, start: String, end: String, title: String? = nil, contents: [[String: Any]]? = nil,
             markdown: String? = nil, updatedAt: String? = nil) -> [String: Any] {
    var object: [String: Any] = ["id": id, "startTime": start, "endTime": end]
    if let title { object["title"] = title }
    if let contents { object["contents"] = contents }
    if let markdown { object["markdown"] = markdown }
    if let updatedAt { object["updatedAt"] = updatedAt }
    return object
}

/// One node of `contents`.
func node(_ type: String, _ content: String, speaker: String? = nil, start: String? = nil, children: [[String: Any]]? = nil) -> [String: Any] {
    var object: [String: Any] = ["type": type, "content": content]
    if let speaker { object["speakerName"] = speaker }
    if let start { object["startTime"] = start }
    if let children { object["children"] = children }
    return object
}

/// Fake Ogg bytes: an Ogg capture pattern and version byte, then synthetic filler.
func fakeOgg(_ label: String, size: Int = 600) -> Data {
    var data = Data([0x4F, 0x67, 0x67, 0x53, 0x00])
    let filler = Data("synthetic-ogg-\(label)-".utf8)
    while data.count < size { data.append(filler) }
    return data.prefix(size)
}

/// Builds an export folder.
struct ExportFixture {
    let root: URL

    init(in folder: TemporaryFolder, name: String = "api-export") {
        root = folder.url.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func dayFolder(_ kind: String, _ day: String) -> URL {
        let url = root.appendingPathComponent(kind).appendingPathComponent(day)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes a day's pages, chained by cursors, and its `_complete.json` when `complete`. Returns the
    /// page digests.
    @discardableResult
    func lifelogDay(_ day: String, pages: [[[String: Any]]], complete: Bool = true, timezone: String = "America/Chicago",
                    lastCursor: String? = nil) throws -> [String] {
        let folder = dayFolder("lifelogs", day)
        var manifestPages: [[String: Any]] = []
        var digests: [String] = []
        var count = 0
        for (index, lifelogs) in pages.enumerated() {
            let isLast = index == pages.count - 1
            let cursor: Any
            if !isLast {
                cursor = "cursor-\(day)-\(index + 2)"
            } else if let lastCursor {
                cursor = lastCursor
            } else {
                cursor = NSNull()
            }
            let body: [String: Any] = ["data": ["lifelogs": lifelogs], "meta": ["lifelogs": ["nextCursor": cursor, "count": lifelogs.count]]]
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let name = LimitlessExportFolder.pageName(index + 1)
            try data.write(to: folder.appendingPathComponent(name))
            let digest = HistoryDigest.hex(data)
            digests.append(digest)
            manifestPages.append(["file": name, "sha256": digest])
            count += lifelogs.count
        }
        if complete {
            let marker: [String: Any] = ["day": day, "lifelogs": count, "pages": manifestPages, "timezone": timezone]
            try JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys])
                .write(to: folder.appendingPathComponent("_complete.json"))
        }
        return digests
    }

    /// Writes a raw file into a day folder.
    func write(_ data: Data, kind: String, day: String, name: String) throws {
        try data.write(to: dayFolder(kind, day).appendingPathComponent(name))
    }

    /// Appends `_windows.jsonl` records, the way the exporter does.
    func windowRecords(_ day: String, _ lines: [String]) throws {
        let url = dayFolder("audio", day).appendingPathComponent("_windows.jsonl")
        var existing = (try? Data(contentsOf: url)) ?? Data()
        for line in lines { existing.append(Data((line + "\n").utf8)) }
        try existing.write(to: url)
    }

    /// Saves an audio window with a correct record, returning the bytes.
    @discardableResult
    func savedWindow(_ day: String, startMs: Int64, endMs: Int64, file: String, audio: Data) throws -> Data {
        try write(audio, kind: "audio", day: day, name: file)
        try windowRecords(day, [savedRecord(startMs: startMs, endMs: endMs, file: file, audio: audio)])
        return audio
    }

    func savedRecord(startMs: Int64, endMs: Int64, file: String, audio: Data, digest: String? = nil, bytes: Int? = nil) -> String {
        #"{"start_ms": \#(startMs), "end_ms": \#(endMs), "checked": "2026-10-03T10:00:00-05:00", "status": "saved", "file": "\#(file)", "bytes": \#(bytes ?? audio.count), "sha256": "\#(digest ?? HistoryDigest.hex(audio))"}"#
    }

    func emptyRecord(startMs: Int64, endMs: Int64) -> String {
        #"{"start_ms": \#(startMs), "end_ms": \#(endMs), "checked": "2026-10-03T10:00:00-05:00", "status": "empty", "http": 404}"#
    }

    /// Every file under the root with its size, digest and modification time, to show nothing changed.
    func snapshot() throws -> [String: String] {
        var result: [String: String] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [:] }
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            let relative = String(url.path.dropFirst(root.path.count))
            if values.isRegularFile == true {
                let data = try Data(contentsOf: url)
                result[relative] = "\(data.count) \(HistoryDigest.hex(data)) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            } else {
                result[relative] = "folder"
            }
        }
        return result
    }
}

/// Milliseconds since 1970 of an ISO 8601 time, for audio windows.
func milliseconds(_ text: String) -> Int64 {
    Int64((HistoryTime.parse(text)!.timeIntervalSince1970 * 1000).rounded())
}

let chicago = TimeZone(identifier: "America/Chicago")!
let utc = TimeZone(identifier: "UTC")!

/// A small synthetic export: two complete days and today's incomplete day, with audio on day one.
func standardExport(in folder: TemporaryFolder, name: String = "api-export") throws -> ExportFixture {
    let export = ExportFixture(in: folder, name: name)
    try export.lifelogDay("2026-10-01", pages: [
        [lifelog("ll-a", start: "2026-10-01T09:00:00-05:00", end: "2026-10-01T09:30:00-05:00", title: "Synthetic standup",
                 contents: [node("heading1", "Synthetic standup"),
                            node("heading2", "Plans", children: [
                                node("blockquote", "The purple kite flew over the synthetic harbour.", speaker: "Speaker A",
                                     start: "2026-10-01T09:01:00-05:00"),
                                node("blockquote", "Café notes are ready.", speaker: "Speaker B",
                                     start: "2026-10-01T09:02:00-05:00")])]),
         lifelog("ll-b", start: "2026-10-01T11:00:00-05:00", end: "2026-10-01T11:10:00-05:00", title: "Lunch order",
                 markdown: "# Lunch order\n\nSynthetic noodles for everyone.")],
        [lifelog("ll-c", start: "2026-10-01T23:30:00-05:00", end: "2026-10-02T00:30:00-05:00", title: "Late call",
                 contents: [node("paragraph", "A synthetic call that runs past midnight.")])],
    ])
    try export.lifelogDay("2026-10-02", pages: [
        [lifelog("ll-d", start: "2026-10-02T08:00:00-05:00", end: "2026-10-02T08:20:00-05:00", title: "Morning walk",
                 contents: [node("paragraph", "Synthetic birds sang near the lantern.")])],
    ])
    try export.lifelogDay("2026-10-03", pages: [
        [lifelog("ll-e", start: "2026-10-03T07:00:00-05:00", end: "2026-10-03T07:05:00-05:00", title: "Today so far",
                 contents: [node("paragraph", "Still recording synthetic words.")])],
    ], complete: false)
    try export.savedWindow("2026-10-01", startMs: milliseconds("2026-10-01T08:00:00-05:00"),
                           endMs: milliseconds("2026-10-01T10:00:00-05:00"), file: "0800-1000.ogg", audio: fakeOgg("one"))
    try export.windowRecords("2026-10-01", [export.emptyRecord(startMs: milliseconds("2026-10-01T10:00:00-05:00"),
                                                               endMs: milliseconds("2026-10-01T12:00:00-05:00"))])
    return export
}
