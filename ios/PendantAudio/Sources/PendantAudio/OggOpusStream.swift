import Foundation

// Imported Ogg Opus (parity plan phase 6a-3, docs/keeper-ai-design.md §22): files the Limitless exporter saved, played
// on this iPhone. Unlike Pendant pages (Recording.swift), these are whole Ogg Opus streams from another encoder, so
// nothing here assumes mono, 16 kHz or 20 ms packets. Every duration comes from the packets' own TOC bytes and the
// pages' granule positions.
//
// Sources: RFC 3533 (Ogg pages: capture pattern, flags, granule, serial, sequence, CRC, lacing), RFC 7845 (Ogg Opus:
// OpusHead, OpusTags, the 48 kHz granule clock, pre-skip, end trimming, seeking pre-roll) and RFC 6716 §3.1-3.2 (TOC
// byte and frame counts). This file only reads bytes; decoding is in OggOpusDecoder.swift.

/// Random access to the bytes of one Ogg Opus file. The file's owner checks it before handing it over; this side only
/// reads, in bounded pieces.
public protocol OggOpusByteSource: Sendable {
    /// The file's size, fixed when it was opened.
    var byteCount: Int64 { get }
    /// Up to `maximum` bytes from `offset`: fewer only at the end of the file, and empty there.
    func read(at offset: Int64, maximum: Int) throws -> Data
}

/// Why a file can't be played. Every message is fixed text, with no path or content.
public enum OggOpusError: Error, Sendable, Equatable, LocalizedError {
    case unreadable
    case notOgg
    case damaged
    case unsupported
    case empty
    case tooLong
    case decoderUnavailable
    case undecodable

    public var errorDescription: String? {
        switch self {
        case .unreadable: "The audio couldn't be read."
        case .notOgg: "This isn't Ogg audio."
        case .damaged: "The audio is damaged, so it won't be played."
        case .unsupported: "This audio uses an Ogg or Opus layout that can't be played here."
        case .empty: "This audio window has no sound to play."
        case .tooLong: "This audio window is longer than can be played here."
        case .decoderUnavailable: "The iPhone's Opus decoder isn't available."
        case .undecodable: "Too much of this audio couldn't be decoded, so playback stopped."
        }
    }
}

/// Caps that keep reading bounded whatever the file holds.
public struct OggOpusLimits: Sendable, Equatable {
    public var maximumBytes: Int64 = 1 << 30
    /// Exporter windows are at most two hours; anything much longer is refused.
    public var maximumDuration: TimeInterval = 4 * 60 * 60
    /// Above the largest valid Opus packet: 48 frames of at most 1,275 bytes, plus framing (RFC 6716 §3.2.5).
    public var maximumPacketBytes = 61_440
    /// OpusTags is read only to check it, but must still fit.
    public var maximumTagsBytes = 1 << 20

    public init() {}

    public static let standard = OggOpusLimits()
}

/// What a scan found: the stream's layout and timing, and where to start reading for a position. Checked in full
/// before anything plays.
public struct OggOpusStreamInfo: Sendable, Equatable {
    /// The Opus granule clock (RFC 7845 §4).
    public static let sampleRate = 48_000

    public let channels: Int
    /// Samples the decoder discards at the start (RFC 7845 §4.2).
    public let preSkip: Int
    /// Output gain from OpusHead, in dB.
    public let outputGainDecibels: Double
    /// Audio packets in the stream.
    public let packetCount: Int
    let serial: UInt32
    /// Granule-clock position of the first audio packet's first sample.
    let firstPacketSample: Int64
    /// The first and last sample played, on the granule clock: after pre-skip, up to the end trim.
    let playableStart: Int64
    let playableEnd: Int64
    /// Pages a decoder can start from, at least a second apart, oldest first.
    let seekPoints: [OggOpusSeekPoint]

    /// Seconds of sound.
    public var duration: TimeInterval { Double(playableEnd - playableStart) / Double(Self.sampleRate) }

    /// `time` within the audio, clamped to it. Not a finite number reads as the start.
    public func clamped(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return 0 }
        return min(max(0, time), duration)
    }

    /// The granule-clock sample for `time` seconds into the audio.
    func sample(at time: TimeInterval) -> Int64 {
        playableStart + Int64((clamped(time) * Double(Self.sampleRate)).rounded(.down))
    }

    /// Seconds into the audio for a granule-clock sample.
    func time(at sample: Int64) -> TimeInterval {
        Double(sample - playableStart) / Double(Self.sampleRate)
    }

    /// Where to start reading to play from `sample`: the last seek point at least 80 ms of pre-roll before it
    /// (RFC 7845 §6), or the first one.
    func seekPoint(for sample: Int64) -> OggOpusSeekPoint {
        let target = sample - Int64(OggOpusStream.preRoll)
        var low = 0
        var high = seekPoints.count - 1
        var found = 0
        while low <= high {
            let middle = (low + high) / 2
            if seekPoints[middle].sample <= target {
                found = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return seekPoints[found]
    }
}

/// A page where reading can start: the first packet that begins on it starts at `sample`.
struct OggOpusSeekPoint: Sendable, Equatable {
    let offset: Int64
    let sequence: UInt32
    let sample: Int64
    /// Whether the page starts with the end of a packet from the page before, which a reader starting here drops.
    let skipsContinuation: Bool
}

/// One Ogg page, checked: capture pattern, version, flags, CRC and a body exactly as long as its lacing says.
struct OggPage {
    static let headerSize = 27
    static let noGranule = UInt64.max

    let offset: Int64
    let length: Int
    let flags: UInt8
    let granule: UInt64
    let serial: UInt32
    let sequence: UInt32
    let lacing: [UInt8]
    let body: Data

    var continued: Bool { flags & 0x01 != 0 }
    var beginsStream: Bool { flags & 0x02 != 0 }
    var endsStream: Bool { flags & 0x04 != 0 }
    var end: Int64 { offset + Int64(length) }
}

/// Reads pages one after another from an offset. Each page is at most 65,307 bytes, read in up to three pieces.
struct OggPageCursor {
    let source: any OggOpusByteSource
    private(set) var offset: Int64

    init(source: any OggOpusByteSource, offset: Int64) {
        self.source = source
        self.offset = offset
    }

    /// The next page, or nil exactly at the end of the file. A page cut short by the end is damage.
    mutating func next() throws -> OggPage? {
        guard offset < source.byteCount else { return nil }
        let header = try read(at: offset, count: OggPage.headerSize)
        guard header[0] == 0x4F, header[1] == 0x67, header[2] == 0x67, header[3] == 0x53 else {
            throw offset == 0 ? OggOpusError.notOgg : OggOpusError.damaged
        }
        guard header[4] == 0 else { throw OggOpusError.unsupported }
        let flags = header[5]
        guard flags & ~0x07 == 0 else { throw OggOpusError.damaged }
        let lacing = try [UInt8](read(at: offset + Int64(OggPage.headerSize), count: Int(header[26])))
        let bodyLength = lacing.reduce(0) { $0 + Int($1) }
        let body = try read(at: offset + Int64(OggPage.headerSize + lacing.count), count: bodyLength)
        var crc = OggCRC.update(0, header.prefix(22))
        crc = OggCRC.update(crc, Data(repeating: 0, count: 4))
        crc = OggCRC.update(crc, header.suffix(from: 26))
        crc = OggCRC.update(crc, Data(lacing))
        crc = OggCRC.update(crc, body)
        guard crc == Self.little32(header, 22) else { throw OggOpusError.damaged }
        let page = OggPage(offset: offset, length: OggPage.headerSize + lacing.count + bodyLength, flags: flags,
                           granule: Self.little64(header, 6), serial: Self.little32(header, 14),
                           sequence: Self.little32(header, 18), lacing: lacing, body: body)
        offset = page.end
        return page
    }

    /// Exactly `count` bytes at `at`, copied into a fresh zero-based `Data`.
    private func read(at position: Int64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        guard position + Int64(count) <= source.byteCount else { throw OggOpusError.damaged }
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let piece: Data
            do {
                piece = try source.read(at: position + Int64(data.count), maximum: count - data.count)
            } catch {
                throw OggOpusError.unreadable
            }
            guard !piece.isEmpty, piece.count <= count - data.count else { throw OggOpusError.unreadable }
            data.append(piece)
        }
        return data
    }

    static func little32(_ data: Data, _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[at + $1]) << (8 * UInt32($1)) }
    }

    static func little64(_ data: Data, _ at: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[at + $1]) << (8 * UInt64($1)) }
    }
}

/// The Ogg CRC-32: polynomial 0x04c11db7, no reflection, initial value 0, no final xor (RFC 3533 §6).
enum OggCRC {
    static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 { value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04c1_1db7 : value << 1 }
        return value
    }

    static func update(_ crc: UInt32, _ bytes: Data) -> UInt32 {
        var crc = crc
        for byte in bytes { crc = (crc << 8) ^ table[Int(((crc >> 24) ^ UInt32(byte)) & 0xff)] }
        return crc
    }
}

/// Joins lacing segments into packets across pages (RFC 3533 §5). A lacing value below 255 ends a packet; a page that
/// starts inside a packet must say so with its continued flag, and one that doesn't must not.
struct OggPacketAssembler {
    var maximum: Int
    private var partial: Data?
    /// Starting mid-stream: the open packet's start was never read, so it is dropped when it ends.
    private var discarding = false

    init(maximum: Int) {
        self.maximum = maximum
    }

    /// Whether a packet is open at the end of the last page.
    var isOpen: Bool { partial != nil }

    /// For a reader starting on a continued page: drop the end of the packet it continues.
    mutating func startInsidePacket() {
        partial = Data()
        discarding = true
    }

    /// The packets `page` completes, in order.
    mutating func packets(on page: OggPage) throws -> [Data] {
        guard !page.lacing.isEmpty else { return [] }
        guard page.continued == (partial != nil) else { throw OggOpusError.damaged }
        var done: [Data] = []
        var current = partial ?? Data()
        var open = partial != nil
        var position = page.body.startIndex
        for lace in page.lacing {
            let size = Int(lace)
            if !discarding {
                current.append(page.body[position..<(position + size)])
                guard current.count <= maximum else { throw OggOpusError.damaged }
            }
            position += size
            open = true
            if lace < 255 {
                if discarding {
                    discarding = false
                } else {
                    done.append(current)
                }
                current = Data()
                open = false
            }
        }
        partial = open ? current : nil
        return done
    }
}

/// Opus packet timing from the TOC byte (RFC 6716 §3.1-3.2).
enum OpusPacketTiming {
    /// The packet's length at 48 kHz, or nil for a packet no decoder accepts: empty, a code 1 packet whose two frames
    /// can't be equal, a code 2 or 3 packet too short for its header, no frames, or more than 120 ms.
    static func samples(_ packet: Data) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let frame: Int
        switch config {
        case 0...11: frame = [480, 960, 1_920, 2_880][config % 4]
        case 12...15: frame = [480, 960][config % 2]
        default: frame = [120, 240, 480, 960][config % 4]
        }
        let frames: Int
        switch toc & 0x03 {
        case 0:
            frames = 1
        case 1:
            guard (packet.count - 1) % 2 == 0 else { return nil }
            frames = 2
        case 2:
            guard packet.count >= 2 else { return nil }
            frames = 2
        default:
            guard packet.count >= 2 else { return nil }
            frames = Int(packet[packet.startIndex + 1] & 0x3F)
            guard frames > 0 else { return nil }
        }
        let total = frame * frames
        return total <= 5_760 ? total : nil
    }
}

/// Reads and checks a whole Ogg Opus file before it plays.
public enum OggOpusStream {
    /// Samples decoded and discarded before a seek target, so the decoder has settled (RFC 7845 §6: 80 ms).
    static let preRoll = 3_840

    /// Checks every page and packet and builds the seek points. Throws `OggOpusError` for anything it won't play, and
    /// `CancellationError` when its task is cancelled. Reads the file once, a page at a time.
    ///
    /// It accepts one logical stream (no chaining or multiplexing) with OpusHead version 0.x, channel mapping family 0
    /// (mono or stereo), an OpusTags packet, audio starting on a fresh page, consecutive page numbers, granule positions
    /// that match the packets on every page (RFC 7845 §4), a start offset only on the first audio page, and an end trim
    /// only on the last page, which carries the end-of-stream flag.
    public static func scan(_ source: any OggOpusByteSource, limits: OggOpusLimits = .standard) throws -> OggOpusStreamInfo {
        guard source.byteCount > 0 else { throw OggOpusError.notOgg }
        guard source.byteCount <= limits.maximumBytes else { throw OggOpusError.tooLong }
        var cursor = OggPageCursor(source: source, offset: 0)
        var assembler = OggPacketAssembler(maximum: limits.maximumTagsBytes)

        // OpusHead: alone on the first page, which begins the stream, with granule 0 (RFC 7845 §3).
        guard let first = try cursor.next() else { throw OggOpusError.notOgg }
        guard first.beginsStream, !first.continued, !first.endsStream, first.granule == 0 else { throw OggOpusError.damaged }
        let heads = try assembler.packets(on: first)
        guard heads.count == 1, !assembler.isOpen else { throw OggOpusError.unsupported }
        let head = try Self.head(heads[0])
        let serial = first.serial
        var expectedSequence = first.sequence &+ 1

        enum Phase { case tags, audio }
        var phase = Phase.tags
        let limit = limits.maximumDuration * Double(OggOpusStreamInfo.sampleRate)
        guard let maximumSamples = Int64(exactly: limit.rounded(.down)),
              maximumSamples >= 0, maximumSamples <= Int64.max / 2 else { throw OggOpusError.tooLong }
        let scanLimit = maximumSamples + Int64(OggOpusStreamInfo.sampleRate)
        var relative: Int64 = 0
        var base: Int64?
        var lastGranule: Int64 = 0
        var packetCount = 0
        var points: [(offset: Int64, sequence: UInt32, relative: Int64, skips: Bool)] = []
        var ended = false

        while let page = try cursor.next() {
            try Task.checkCancellation()
            // Anything after the end of the stream is another stream chained on: not played.
            guard !ended, page.serial == serial, !page.beginsStream else { throw OggOpusError.unsupported }
            guard page.sequence == expectedSequence else { throw OggOpusError.damaged }
            expectedSequence &+= 1
            ended = page.endsStream
            switch phase {
            case .tags:
                let done = try assembler.packets(on: page)
                if done.isEmpty {
                    guard page.granule == 0 || page.granule == OggPage.noGranule else { throw OggOpusError.damaged }
                    continue
                }
                // OpusTags ends its last page, which has granule 0; audio starts on the next page (RFC 7845 §3, §5.2).
                guard done.count == 1, !assembler.isOpen, page.granule == 0, !page.endsStream else {
                    throw OggOpusError.damaged
                }
                let tags = done[0]
                guard tags.count >= 16, tags.prefix(8).elementsEqual("OpusTags".utf8) else { throw OggOpusError.damaged }
                assembler.maximum = limits.maximumPacketBytes
                phase = .audio
            case .audio:
                let packets = try assembler.packets(on: page)
                var durations: [Int64] = []
                for packet in packets {
                    guard let samples = OpusPacketTiming.samples(packet) else { throw OggOpusError.damaged }
                    durations.append(Int64(samples))
                }
                // A page where a fresh packet begins can start a reader: after the continued packet's end, if any.
                let beginsFresh = !page.lacing.isEmpty
                    && (!page.continued || durations.count >= 2 || (durations.count == 1 && assembler.isOpen))
                if beginsFresh {
                    let start = relative + (page.continued ? durations[0] : 0)
                    if points.last.map({ start - $0.relative >= Int64(OggOpusStreamInfo.sampleRate) }) ?? true {
                        points.append((offset: page.offset, sequence: page.sequence, relative: start, skips: page.continued))
                    }
                }
                let before = relative
                for duration in durations {
                    relative += duration
                    packetCount += 1
                }
                guard relative <= scanLimit else { throw OggOpusError.tooLong }
                if durations.isEmpty {
                    // No packet ends here: no granule, except an empty page repeating the last one.
                    guard page.granule == OggPage.noGranule
                        || (page.lacing.isEmpty && base != nil && page.granule == UInt64(lastGranule)) else {
                        throw OggOpusError.damaged
                    }
                    continue
                }
                guard page.granule != OggPage.noGranule, page.granule <= UInt64(Int64.max) else { throw OggOpusError.damaged }
                let granule = Int64(page.granule)
                if base == nil {
                    // A stream may start later than zero, never earlier, except when the only page is also trimmed.
                    if granule >= relative {
                        // Leave room for the entire scan, pre-skip and the decoder's last buffer.
                        let offset = granule - relative
                        guard offset <= Int64.max - scanLimit - Int64(UInt16.max) else { throw OggOpusError.damaged }
                        base = offset
                    } else if page.endsStream {
                        base = 0
                    } else {
                        throw OggOpusError.damaged
                    }
                }
                let expected = base! + relative
                if granule == expected {
                    lastGranule = granule
                } else if granule < expected && page.endsStream && granule >= base! + before {
                    // End trimming, on the last page only (RFC 7845 §4.4).
                    lastGranule = granule
                } else {
                    throw OggOpusError.damaged
                }
            }
        }
        guard phase == .audio, let base else { throw OggOpusError.empty }
        guard ended, !assembler.isOpen else { throw OggOpusError.damaged }
        let playableStart = base + Int64(head.preSkip)
        guard lastGranule > playableStart, !points.isEmpty else { throw OggOpusError.empty }
        guard lastGranule - playableStart <= maximumSamples else { throw OggOpusError.tooLong }
        return OggOpusStreamInfo(
            channels: head.channels, preSkip: head.preSkip, outputGainDecibels: head.gain, packetCount: packetCount,
            serial: serial, firstPacketSample: base, playableStart: playableStart, playableEnd: lastGranule,
            seekPoints: points.map {
                OggOpusSeekPoint(offset: $0.offset, sequence: $0.sequence, sample: base + $0.relative, skipsContinuation: $0.skips)
            })
    }

    /// OpusHead (RFC 7845 §5.1): major version 0, channel mapping family 0 with one or two channels.
    static func head(_ packet: Data) throws -> (channels: Int, preSkip: Int, gain: Double) {
        let bytes = [UInt8](packet)
        guard bytes.count >= 19, bytes.prefix(8).elementsEqual("OpusHead".utf8) else { throw OggOpusError.unsupported }
        let version = bytes[8]
        guard version >> 4 == 0 else { throw OggOpusError.unsupported }
        let channels = Int(bytes[9])
        let preSkip = Int(bytes[10]) | Int(bytes[11]) << 8
        let gain = Int16(bitPattern: UInt16(bytes[16]) | UInt16(bytes[17]) << 8)
        guard bytes[18] == 0, (1...2).contains(channels) else { throw OggOpusError.unsupported }
        return (channels, preSkip, Double(gain) / 256)
    }
}

/// Reads audio packets from a seek point to the end, with each packet's position on the granule clock. The scan has
/// already checked the whole file; this checks the pages again as it goes and never trusts a length it didn't read.
struct OggOpusPacketReader {
    struct Packet {
        let data: Data
        /// Granule-clock position of its first sample.
        let start: Int64
        let samples: Int
    }

    private var cursor: OggPageCursor
    private var assembler: OggPacketAssembler
    private var expectedSequence: UInt32
    private let serial: UInt32
    private var queue: [Data] = []
    private var queued = 0
    private var finished = false
    private(set) var nextSample: Int64

    init(source: any OggOpusByteSource, info: OggOpusStreamInfo, from point: OggOpusSeekPoint,
         limits: OggOpusLimits = .standard) {
        cursor = OggPageCursor(source: source, offset: point.offset)
        assembler = OggPacketAssembler(maximum: limits.maximumPacketBytes)
        if point.skipsContinuation { assembler.startInsidePacket() }
        expectedSequence = point.sequence
        serial = info.serial
        nextSample = point.sample
    }

    /// The next packet, or nil after the last one.
    mutating func next() throws -> Packet? {
        while queued == queue.count {
            guard !finished, let page = try cursor.next() else {
                guard !assembler.isOpen else { throw OggOpusError.damaged }
                return nil
            }
            guard page.serial == serial, !page.beginsStream else { throw OggOpusError.unsupported }
            guard page.sequence == expectedSequence else { throw OggOpusError.damaged }
            expectedSequence &+= 1
            finished = page.endsStream
            queue = try assembler.packets(on: page)
            queued = 0
        }
        let data = queue[queued]
        queued += 1
        guard let samples = OpusPacketTiming.samples(data) else { throw OggOpusError.damaged }
        let packet = Packet(data: data, start: nextSample, samples: samples)
        nextSample += Int64(samples)
        return packet
    }
}
