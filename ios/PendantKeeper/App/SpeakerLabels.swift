import Foundation
import PendantCore

/// Where a passage is in its recording's audio. A recording's ID names its first page and packet, and it holds
/// only the pages that follow without a gap. So while the ID stays, pages can only join or leave at its end, and
/// an offset keeps naming the same sound, unless Keeper starts reading the pages differently: that can add or
/// drop packets inside one. `reading` says which way, and times from different ways are never matched.
struct SpeakerTime: Codable, Equatable {
    let recording: String
    let start: Double
    let end: Double
    let reading: Int

    /// Nil for a time that covers nothing: zero-length, reversed or not a number.
    init?(recording: String, start: Double, end: Double, reading: Int = FlashPage.interpretationRevision) {
        self.recording = recording
        self.start = start
        self.end = end
        self.reading = reading
        guard isUsable else { return nil }
    }

    var isUsable: Bool { start.isFinite && end.isFinite && start < end }

    func overlaps(_ other: SpeakerTime) -> Bool {
        recording == other.recording && start < other.end && other.start < end
    }
}

struct SpeakerPassage: Identifiable {
    let id: String
    let text: String
    let time: SpeakerTime?

    init(recordingID: String, start: Double, end: Double, text: String, reading: Int = FlashPage.interpretationRevision) {
        let words = SpeakerBook.cleaned(text)
        id = archiveSHA256(Data("\(recordingID)\n\(start)\n\(end)\n\(words)".utf8))
        self.text = words
        time = SpeakerTime(recording: recordingID, start: start, end: end, reading: reading)
    }
}

/// Separate from the transcript and from every model prompt. A label belongs to a passage,
/// never to an entire recording, which can contain many different people.
///
/// Transcribing a recording again changes its passages, and with them their keys. So a label also keeps the
/// time it was given for, and a passage nobody has labelled shows the name that most of its time belongs to.
/// Nothing has to run when a transcript is replaced: this file can't be opened while the iPhone is locked.
struct SpeakerBook: Codable, Equatable {
    struct Person: Codable, Equatable, Identifiable {
        let id: UUID
        var name: String
        var isMe: Bool
        var title: String { isMe && name != "Me" ? "\(name) (me)" : name }
    }

    private(set) var people: [Person] = []
    private var labels: [String: UUID] = [:]
    /// The times labels were given for, oldest first. Where two overlap, the newer one counts.
    private var spans: [Span] = []
    /// Every label that had no time was looked up in the saved transcripts (`place`).
    private var placed = false
    var me: Person? { people.first(where: \.isMe) }

    /// Who it names is in `labels`. A key that isn't there is a name the owner removed or a person they had
    /// Keeper forget, so an older label can't bring a name back.
    private struct Span: Codable, Equatable {
        let key: String
        /// Nil if the saved time was damaged. The entry still counts for its exact passage.
        var time: SpeakerTime?
    }

    init() {}

    /// Builds from before labels had a time read `people` and `labels`, and drop the rest when they write. A time
    /// that can't be read costs only itself, and is looked up again.
    init(from decoder: any Decoder) throws {
        struct Saved: Decodable {
            enum CodingKeys: CodingKey { case key, time }
            var span: Span?
            var damaged = false
            init(from decoder: any Decoder) {
                guard let values = try? decoder.container(keyedBy: CodingKeys.self),
                      let key = try? values.decode(String.self, forKey: .key) else { damaged = true; return }
                let time = (try? values.decode(SpeakerTime.self, forKey: .time)).flatMap { $0.isUsable ? $0 : nil }
                span = Span(key: key, time: time)
                damaged = time == nil && values.contains(.time)
            }
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        people = try values.decode([Person].self, forKey: .people)
        labels = try values.decode([String: UUID].self, forKey: .labels)
        let saved = try? values.decode([Saved].self, forKey: .spans)
        spans = saved?.compactMap(\.span) ?? []
        placed = saved?.contains(where: \.damaged) == false && (try? values.decode(Bool.self, forKey: .placed)) == true
    }

    func person(at passage: SpeakerPassage) -> Person? {
        var id = labels[passage.id]
        if let time = passage.time {
            let half = (time.end - time.start) / 2
            // Sums of times are off by less than this, so an exact half stays a half. One sample of audio is longer.
            let rounding = min(half, 1) * 1e-6
            let own = spans.lastIndex { $0.key == passage.id }
            // A label or removal for exactly these words holds until newer ones give half the time to anyone else.
            // Then it no longer has more than half, and these words are like any others.
            let known = own != nil || id != nil
            // Anything older than the passage's own label can't count, even if that label's time was damaged.
            let newer = shares(of: time, in: spans[(own.map { $0 + 1 } ?? 0)...])
            let others = known ? newer.filter { $0.key != id }.values.reduce(0, +) : half
            if others >= half - rounding {
                id = newer.first { $0.key != nil && $0.value > half + rounding }?.key
            }
        }
        return people.first { $0.id == id }
    }

    /// Seconds of `time` that belong to each person. Nil stands for a removed name, and for a time from another
    /// way of reading the pages.
    private func shares(of time: SpeakerTime, in spans: ArraySlice<Span>) -> [UUID?: Double] {
        var free = [time.start..<time.end]
        var shares: [UUID?: Double] = [:]
        for span in spans.reversed() {
            guard !free.isEmpty else { break }
            guard let other = span.time, other.overlaps(time) else { continue }
            var left: [Range<Double>] = []
            for part in free {
                let taken = part.clamped(to: other.start..<other.end)
                guard !taken.isEmpty else { left.append(part); continue }
                shares[other.reading == time.reading ? labels[span.key] : nil, default: 0] += taken.upperBound - taken.lowerBound
                left += [part.lowerBound..<taken.lowerBound, taken.upperBound..<part.upperBound].filter { !$0.isEmpty }
            }
            free = left
        }
        return shares
    }

    enum Problem: Error { case invalidName, duplicateName, missingPerson, alreadyMe }

    static func cleaned(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    mutating func save(_ name: String, isMe: Bool, editing: UUID? = nil) throws -> UUID {
        let name = Self.cleaned(name)
        guard !name.isEmpty, name.count <= 60,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Problem.invalidName
        }
        if isMe, let me, me.id != editing { throw Problem.alreadyMe }
        guard !people.contains(where: { $0.id != editing && $0.name.caseInsensitiveCompare(name) == .orderedSame })
        else { throw Problem.duplicateName }
        let id = editing ?? UUID()
        let entry = Person(id: id, name: name, isMe: isMe)
        if let editing {
            guard let i = people.firstIndex(where: { $0.id == editing }) else { throw Problem.missingPerson }
            people[i] = entry
        } else {
            people.append(entry)
        }
        return id
    }

    mutating func label(_ passage: SpeakerPassage, as id: UUID?) throws {
        if let id, !people.contains(where: { $0.id == id }) { throw Problem.missingPerson }
        labels[passage.id] = id
        spans.removeAll { $0.key == passage.id }
        if let time = passage.time { spans.append(Span(key: passage.id, time: time)) }
    }

    mutating func forget(_ id: UUID) {
        people.removeAll { $0.id == id }
        let forgotten = Set(labels.filter { $0.value == id }.keys)
        labels = labels.filter { $0.value != id }
        // Where a forgotten name had replaced someone else's, its time stays without a name instead of going back
        // to the old one. While another label has no time, it might be that one, also if its time is never found.
        let timed = Set(spans.compactMap { $0.time == nil ? nil : $0.key })
        let waiting = labels.keys.contains { !timed.contains($0) }
        spans = spans.indices.compactMap { index in
            let span = spans[index]
            guard forgotten.contains(span.key), !waiting, let time = span.time else { return span }
            return spans[..<index].contains { labels[$0.key] != nil && $0.time?.overlaps(time) == true } ? span : nil
        }
    }

    /// Labels and removals without a time, until they were looked up once: those from before labels had one, and
    /// those whose saved time was damaged.
    var unplaced: Set<String> {
        placed ? [] : Set(labels.keys).union(spans.map(\.key)).subtracting(spans.compactMap { $0.time == nil ? nil : $0.key })
    }

    /// Give them the times found for them. Labels from before labels had a time are older than every label that
    /// has one. A label whose transcript is gone stays as it is.
    mutating func place(_ found: SpeakerTimes) {
        let waiting = unplaced.subtracting(spans.map(\.key))
        for index in spans.indices where spans[index].time == nil { spans[index].time = found.times[spans[index].key] }
        spans.insert(contentsOf: found.times.filter { waiting.contains($0.key) }.sorted { $0.value.start < $1.value.start }
            .map { Span(key: $0.key, time: $0.value) }, at: 0)
        if found.complete { placed = true }
    }
}

/// The times saved transcripts give for passages, by key.
struct SpeakerTimes: Equatable {
    var times: [String: SpeakerTime] = [:]
    /// Whether every transcript that might hold a passage was read. If not, Keeper looks again later.
    var complete = true
}

/// A failed read must never turn into an empty write. Only a genuinely new library starts empty.
struct SpeakerFile {
    let file: URL

    func read() throws -> SpeakerBook {
        do { return try JSONDecoder().decode(SpeakerBook.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return SpeakerBook() }
    }

    /// Times for the labels that have none, from the saved transcripts in `folder`. Nil when there is nothing to
    /// save. It keeps no words and writes nothing. Cancelling its task ends it at the next transcript with what it
    /// has found so far.
    func findTimes(in folder: URL) throws -> SpeakerTimes? {
        struct Saved: Decodable {
            struct Segment: Decodable { let startOffset: Double; let endOffset: Double; let text: String }
            let recordingID: String
            let segments: [Segment]
        }
        var waiting = try read().unplaced
        guard !waiting.isEmpty else { return nil }
        var found = SpeakerTimes()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" {
            if Task.isCancelled { found.complete = false; break }
            guard let data = try? Data(contentsOf: file) else { found.complete = false; continue }
            // A damaged transcript shows no passages, so there is nothing in it to wait for.
            guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { continue }
            for segment in saved.segments {
                let passage = SpeakerPassage(recordingID: saved.recordingID, start: segment.startOffset,
                                             end: segment.endOffset, text: segment.text)
                if waiting.remove(passage.id) != nil { found.times[passage.id] = passage.time }
            }
            if waiting.isEmpty { return SpeakerTimes(times: found.times) }
        }
        return found.complete || !found.times.isEmpty ? found : nil
    }

    func write(_ book: SpeakerBook) throws {
        let data = try JSONEncoder().encode(book)
        var folder = file.deletingLastPathComponent()
        #if os(iOS)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        #endif
    }
}

/// Runs the one-time lookup for callers about to replace a transcript. It remembers nothing: a caller after a
/// failed or stopped lookup looks again.
@MainActor
final class SpeakerLookups {
    private var running: [UUID: Task<SpeakerTimes?, Never>] = [:]

    /// Throws only if the caller was cancelled, which must then leave the transcript alone. A lookup that fails
    /// is no reason not to transcribe.
    func run(find: @escaping @Sendable () throws -> SpeakerTimes?, save: (SpeakerTimes) throws -> Void) async throws {
        try Task.checkCancellation()
        let id = UUID()
        let lookup = Task.detached(priority: .utility) { try? find() }
        running[id] = lookup
        let found = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
        // `stop` took it out: the iPhone locked, and nothing may be written after that.
        if running.removeValue(forKey: id) != nil, var found {
            // It may have been stopped after its last check.
            if Task.isCancelled { found.complete = false }
            try? save(found)
        }
        try Task.checkCancellation()
    }

    func stop() {
        for lookup in running.values { lookup.cancel() }
        running = [:]
    }
}

#if canImport(UIKit)
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class KeeperSpeakers {
    static let shared = KeeperSpeakers()
    private(set) var book: SpeakerBook?
    @ObservationIgnored private let lookups = SpeakerLookups()

    private func library() throws -> SpeakerFile {
        guard KeeperMedia.isUnlocked else { throw CocoaError(.fileReadNoPermission) }
        return try SpeakerFile(file: SyncJournalStore.defaultDirectory()
            .appendingPathComponent("Saved Speakers", isDirectory: true)
            .appendingPathComponent("speakers.json"))
    }

    func lock() { book = nil; lookups.stop() }

    func load() {
        if book == nil { book = try? library().read() }
    }

    func update(_ edit: (inout SpeakerBook) throws -> Void) throws {
        let file = try library()
        var next = try file.read()
        try edit(&next)
        try file.write(next)
        book = next
    }

    /// Wait for labels from before labels had a time to get theirs. Call before a transcript is replaced: the
    /// time is only known while the transcript they were given on is still saved. While the iPhone is locked the
    /// names can't be read, so this returns at once and the replacement goes ahead. Throws if the caller was
    /// cancelled.
    func placeOlderLabels() async throws {
        try Task.checkCancellation()
        guard let file = try? library(),
              let folder = KeeperTranscripts.directory?.appending(path: "recordings", directoryHint: .isDirectory) else { return }
        try await lookups.run(find: { try file.findTimes(in: folder) }, save: { found in try update { $0.place(found) } })
    }
}

struct SpeakerButton: View {
    let passage: SpeakerPassage
    let select: (SpeakerPassage) -> Void

    var body: some View {
        let person = KeeperSpeakers.shared.book?.person(at: passage)
        Button { select(passage) } label: {
            Label(person?.title ?? "Who’s speaking?",
                  systemImage: person == nil ? "person.crop.circle.badge.plus" : "person.crop.circle.fill")
                .font(.subheadline)
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityHint("Name or change the speaker for this passage.")
    }
}

struct SpeakerPicker: View {
    let passage: SpeakerPassage
    @Environment(\.dismiss) private var dismiss
    @State private var editing: SpeakerBook.Person?
    @State private var removing: SpeakerBook.Person?
    @State private var name = ""
    @State private var isMe = false
    @State private var problem: String?
    private var library: KeeperSpeakers { .shared }

    private func change(_ edit: (inout SpeakerBook) throws -> Void) {
        do {
            try library.update(edit)
            dismiss()
        } catch SpeakerBook.Problem.invalidName {
            problem = "Use a name between 1 and 60 characters."
        } catch SpeakerBook.Problem.duplicateName {
            problem = "That name is already saved. Choose it above or add a last initial."
        } catch SpeakerBook.Problem.alreadyMe {
            problem = "You already have a name marked as you. Select it or edit it first."
        } catch {
            problem = "Couldn’t save this change. Unlock the phone and check available storage."
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let book = library.book {
                    let current = book.person(at: passage)
                    Section {
                        Text(verbatim: passage.text)
                        if current != nil {
                            Button("Remove label from this passage", role: .destructive) {
                                change { try $0.label(passage, as: nil) }
                            }
                        }
                    }
                    if !book.people.isEmpty {
                        Section("Saved people") {
                            ForEach(book.people) { person in
                                HStack {
                                    Button {
                                        change { try $0.label(passage, as: person.id) }
                                    } label: {
                                        HStack {
                                            Text(verbatim: person.title)
                                            Spacer()
                                            if person.id == current?.id {
                                                Image(systemName: "checkmark")
                                            }
                                        }.contentShape(Rectangle())
                                    }
                                    Menu {
                                        Button("Edit name") {
                                            editing = person
                                            name = person.name
                                            isMe = person.isMe
                                        }
                                        Button("Forget person", role: .destructive) { removing = person }
                                    } label: {
                                        Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                                    }.accessibilityLabel("Manage \(person.name)")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    Section {
                        TextField("Name", text: $name)
                            .textInputAutocapitalization(.words).autocorrectionDisabled()
                        if book.me == nil || book.me?.id == editing?.id {
                            Toggle("This is me", isOn: $isMe)
                        }
                        Button(editing == nil ? "Save and label this passage" : "Update person") {
                            change { book in
                                let id = try book.save(name, isMe: isMe, editing: editing?.id)
                                if editing == nil { try book.label(passage, as: id) }
                            }
                        }
                        .disabled(SpeakerBook.cleaned(name).isEmpty)
                        if editing != nil {
                            Button("Cancel edit") { editing = nil; isMe = false; name = "" }
                        }
                    } header: {
                        Text(editing == nil ? "New person" : "Edit saved person")
                    } footer: {
                        Text("Names stay on this iPhone. A label applies only to this passage. If the recording is transcribed again, a name you choose now stays with the same moment. Changing a saved name updates all its labels.")
                    }
                } else {
                    ContentUnavailableView("Names unavailable", systemImage: "lock",
                        description: Text("Unlock this iPhone and try again."))
                }
            }
            .navigationTitle("Who’s speaking?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog("Forget \(removing?.name ?? "this person")?",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { person in
                Button("Forget person", role: .destructive) { change { $0.forget(person.id) } }
            } message: { _ in
                Text("This removes their name and every label for them. Recordings and transcripts stay intact.")
            }
            .alert("Couldn’t save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(problem ?? "") }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                dismiss()
            }
        }
    }
}

struct SpeakerLabels: ViewModifier {
    @Binding var selected: SpeakerPassage?
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .task(id: phase) {
                if phase == .active { KeeperSpeakers.shared.load() }
            }
            .sheet(item: $selected) { SpeakerPicker(passage: $0) }
    }
}
#endif
