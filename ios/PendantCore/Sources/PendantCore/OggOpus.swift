import Foundation

public enum OggOpus {
    /// Mux already encoded mono, single-frame 20 ms packets; no codec or capture APIs.
    /// RFC 7845 sections 3-5 (48 kHz granule clock, independent of input sample rate).
    /// Pendant input profile: omi@fab07e226686d94f8ae506f5f83c64de947f53b6
    /// app/ios/Runner/Batch/LimitlessBatchAudioWriter.swift:28,91-95 (50 fps, 16000, mono).
    public static func mux(frames: [Data], serial: UInt32 = 1) throws -> Data {
        guard !frames.isEmpty, frames.count <= 1_000_000,
              frames.allSatisfy({ !$0.isEmpty && $0.count <= 1275 && [0xb8, 0x78, 0xf8].contains($0.first!) }) else {
            throw CoreError.unsupportedAudio
        }
        // RFC 7845 section 5.1: version 1, mono, input rate 16000, zero gain, mapping family 0.
        // UNVERIFIED: no encoder-delay evidence in either pinned source. Use pre-skip 0,
        // preserve every supplied sample, and do not claim sample-accurate original timing.
        let head = Data("OpusHead".utf8) + Data([1, 1]) + little(UInt16(0)) + little(UInt32(16_000)) + Data([0, 0, 0])
        let vendor = Data("PendantCore synthetic/offline mux".utf8)
        let tags = Data("OpusTags".utf8) + little(UInt32(vendor.count)) + vendor + little(UInt32(0))
        var output = page(packet: head, flags: 2, granule: 0, serial: serial, sequence: 0)
        output.append(page(packet: tags, flags: 0, granule: 0, serial: serial, sequence: 1))
        for (i, packet) in frames.enumerated() {
            output.append(page(packet: packet, flags: i == frames.count - 1 ? 4 : 0,
                               granule: UInt64(i + 1) * 960, serial: serial, sequence: UInt32(i + 2)))
        }
        return output
    }

    private static func little<T: FixedWidthInteger>(_ value: T) -> Data {
        var v = value.littleEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }

    // RFC 3533 sections 5-6: a packet ending at an exact multiple of 255 needs
    // a terminating zero lace. CRC polynomial 0x04c11db7; checksum bytes start at 22.
    private static func page(packet: Data, flags: UInt8, granule: UInt64, serial: UInt32, sequence: UInt32) -> Data {
        let laces = Data(repeating: 255, count: packet.count / 255) + Data([UInt8(packet.count % 255)])
        var bytes = Data("OggS".utf8) + Data([0, flags]) + little(granule) + little(serial) + little(sequence)
        bytes.append(Data(repeating: 0, count: 4))
        bytes.append(UInt8(laces.count)); bytes.append(laces); bytes.append(packet)
        var crc: UInt32 = 0
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x80000000 != 0 ? 0x04c11db7 : 0) }
        }
        bytes.replaceSubrange(22..<26, with: little(crc))
        return bytes
    }
}
