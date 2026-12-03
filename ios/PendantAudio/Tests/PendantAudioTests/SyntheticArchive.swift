import Foundation
import PendantCore

struct SyntheticArchive {
    static let timestamp: UInt64 = 1_750_000_000_000
    static let packet = Data([0xb8]) + Data(repeating: 1, count: 39)
    let directory: URL
    let archive: Archive
    let derivedRoot: URL
    let scope: PageScope

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        archive = try Archive(root: directory.appending(path: "archive"), backupRoot: nil)
        derivedRoot = directory.appending(path: "derived")
        scope = try PageScope(device: "synthetic", session: 7, epoch: "initial")
    }

    func close() {
        archive.close()
        try? FileManager.default.removeItem(at: directory)
    }

    func capture(_ index: UInt32, offset: UInt64 = 0, scope: PageScope? = nil,
                 packets: [Data] = [Self.packet], boundary: UInt64? = nil, bytes: Data? = nil) throws {
        let scope = scope ?? self.scope
        // Same single-packet schema as PendantCoreTests/CoreTests.swift's synthetic helper.
        var page = integer(1, Self.timestamp + offset)
        for packet in packets {
            page.append(message(3, message(2, message(4, packet) + integer(11, 1))))
        }
        // A packet-less recording-boundary record: did_start_recording 8 or did_stop_recording 9.
        if let boundary { page.append(message(3, message(2, integer(boundary, 1)))) }
        let raw = bytes ?? integer(2, UInt64(scope.session)) + integer(5, UInt64(index)) + message(6, page)
        try archive.capture(storageBuffer: raw, scope: scope, index: index, day: "2025-06-15")
    }

    private func varint(_ number: UInt64) -> Data {
        var remaining = number
        var bytes = Data()
        while remaining >= 0x80 {
            bytes.append(UInt8(remaining & 0x7f) | 0x80)
            remaining >>= 7
        }
        bytes.append(UInt8(remaining))
        return bytes
    }

    private func integer(_ field: UInt64, _ value: UInt64) -> Data {
        varint(field << 3) + varint(value)
    }

    private func message(_ field: UInt64, _ data: Data) -> Data {
        varint(field << 3 | 2) + varint(UInt64(data.count)) + data
    }
}

let packageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
