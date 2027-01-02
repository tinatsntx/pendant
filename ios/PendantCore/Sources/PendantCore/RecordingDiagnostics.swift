import Foundation

// Display only. The archive, playback, synchronization and storage-freeing
// decisions never consult these observations.
extension FlashPage {
    public enum PacketlessLayout: String, Codable, Sendable {
        case deviceData, audioField, unknown
    }

    /// Structural diagnostics only. Report known Chunk field numbers, never
    /// payloads, unknown numbers, log messages or values inside those fields.
    @_spi(KeeperStorageFreeing)
    public var recordingFieldTags: [UInt8] {
        guard let bytes = flashPageBytes, let page = try? Wire.fields(bytes) else { return [] }
        var tags = Set<UInt8>()
        for chunk in page where chunk.number == 3 && chunk.type == 2 {
            guard let body = chunk.bytes, let records = try? Wire.fields(body) else { continue }
            for record in records where (2...13).contains(record.number) { tags.insert(UInt8(record.number)) }
        }
        return tags.sorted()
    }

    /// Inspect only the tags of pages with no extracted packets. In particular,
    /// an opaque log chunk can look random without containing an audio field.
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/flash_page.proto:42-64.
    public var packetlessLayout: PacketlessLayout? {
        guard frames.isEmpty, !hasEncryptedAudioRecord, classification != .malformed,
              let bytes = flashPageBytes, let page = try? Wire.fields(bytes) else { return nil }
        var hasDeviceData = false
        var hasAudio = false
        var header = Set<UInt64>()
        for field in page {
            if field.number == 1 || field.number == 2 {
                guard field.type == 0, header.insert(field.number).inserted else { return .unknown }
                continue
            }
            guard field.number == 3, let chunkBytes = field.bytes,
                  let chunk = try? Wire.fields(chunkBytes) else { return .unknown }
            let content = chunk.filter { $0.number != 1 }
            guard chunk.count <= 2, content.count == 1, let record = content.first,
                  record.type == 2, (2...13).contains(record.number),
                  chunk.allSatisfy({ $0.number != 1 || $0.type == 0 }) else { return .unknown }
            if record.number == 2 { hasAudio = true } else { hasDeviceData = true }
        }
        if hasAudio { return .audioField }
        return hasDeviceData ? .deviceData : .unknown
    }
}

extension TrialStorageSnapshot {
    public enum RecordingMode: UInt64, Sendable {
        case notRecording = 0, recording = 1, listening = 2
    }

    /// A point-in-time reading from an existing, accepted status reply. An
    /// omitted state is inconclusive. Never use it to infer a paused microphone.
    /// pendant-cli at the revision above, proto/server.proto DeviceStatus 7
    /// and proto/shared.proto RecordingStatus 1.
    public static func recordingMode(_ payload: Data, requestID: UInt32) -> RecordingMode? {
        guard (try? confirmsBatchStopped(payload, requestID: requestID)) == true,
              let top = try? Wire.fields(payload), let status = try? Wire.message(top, 5),
              let fields = try? Wire.fields(status), let recording = try? Wire.message(fields, 7),
              let nested = try? Wire.fields(recording), let state = try? Wire.unique(nested, 1),
              let value = state.value else { return nil }
        return RecordingMode(rawValue: value)
    }
}
