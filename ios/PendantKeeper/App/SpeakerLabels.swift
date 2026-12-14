import Foundation

/// Separate from the transcript and from every model prompt. A label belongs to a passage,
/// never to an entire recording, which can contain many different people.
struct SpeakerBook: Codable, Equatable {
    struct Person: Codable, Equatable, Identifiable {
        let id: UUID
        var name: String
        var isMe: Bool
        var title: String { isMe && name != "Me" ? "\(name) (me)" : name }
    }

    private(set) var people: [Person] = []
    private var labels: [String: UUID] = [:]
    var me: Person? { people.first(where: \.isMe) }

    func person(at key: String) -> Person? {
        guard let id = labels[key] else { return nil }
        return people.first { $0.id == id }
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

    mutating func label(_ key: String, as id: UUID?) throws {
        if let id, !people.contains(where: { $0.id == id }) { throw Problem.missingPerson }
        labels[key] = id
    }

    mutating func forget(_ id: UUID) {
        people.removeAll { $0.id == id }
        labels = labels.filter { $0.value != id }
    }
}

/// A failed read must never turn into an empty write. Only a genuinely new library starts empty.
struct SpeakerFile {
    let file: URL

    func read() throws -> SpeakerBook {
        do { return try JSONDecoder().decode(SpeakerBook.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return SpeakerBook() }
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

#if canImport(UIKit)
import CryptoKit
import Observation
import SwiftUI
import UIKit

struct SpeakerPassage: Identifiable {
    let id: String
    let text: String

    init(recordingID: String, start: Double, end: Double, text: String) {
        let words = SpeakerBook.cleaned(text)
        let key = "\(recordingID)\n\(start)\n\(end)\n\(words)"
        id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        self.text = words
    }
}

@MainActor
@Observable
final class KeeperSpeakers {
    static let shared = KeeperSpeakers()
    private(set) var book: SpeakerBook?

    private func library() throws -> SpeakerFile {
        guard KeeperMedia.isUnlocked else { throw CocoaError(.fileReadNoPermission) }
        return try SpeakerFile(file: SyncJournalStore.defaultDirectory()
            .appendingPathComponent("Saved Speakers", isDirectory: true)
            .appendingPathComponent("speakers.json"))
    }

    func lock() { book = nil }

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
}

struct SpeakerButton: View {
    let passage: SpeakerPassage
    let select: (SpeakerPassage) -> Void

    var body: some View {
        let person = KeeperSpeakers.shared.book?.person(at: passage.id)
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
                    Section {
                        Text(verbatim: passage.text)
                        if book.person(at: passage.id) != nil {
                            Button("Remove label from this passage", role: .destructive) {
                                change { try $0.label(passage.id, as: nil) }
                            }
                        }
                    }
                    if !book.people.isEmpty {
                        Section("Saved people") {
                            ForEach(book.people) { person in
                                HStack {
                                    Button {
                                        change { try $0.label(passage.id, as: person.id) }
                                    } label: {
                                        HStack {
                                            Text(verbatim: person.title)
                                            Spacer()
                                            if person.id == book.person(at: passage.id)?.id {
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
                                if editing == nil { try book.label(passage.id, as: id) }
                            }
                        }
                        .disabled(SpeakerBook.cleaned(name).isEmpty)
                        if editing != nil {
                            Button("Cancel edit") { editing = nil; isMe = false; name = "" }
                        }
                    } header: {
                        Text(editing == nil ? "New person" : "Edit saved person")
                    } footer: {
                        Text("Names stay on this iPhone. A label applies only to this passage. Changing a saved name updates all its labels.")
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
