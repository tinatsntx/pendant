import AVFoundation
import Foundation
@testable import PendantAudio
import XCTest

// Imported Ogg Opus (phase 6a-3): layout, timing, refusals, seeking and real decoding, all on synthetic streams.
final class OggOpusStreamTests: XCTestCase {
    private let rate = Double(OggOpusStreamInfo.sampleRate)

    // MARK: Layout and timing

    func testTimingComesFromGranulesPreSkipAndEndTrim() throws {
        var fixture = OggFixture()
        fixture.preSkip = 312
        fixture.endTrim = 500
        fixture.segmentsPerPage = 30
        let file = fixture.build((0..<100).map { stubPacket($0) })
        let info = try OggOpusStream.scan(MemorySource(file.data))
        XCTAssertEqual(info.channels, 1)
        XCTAssertEqual(info.preSkip, 312)
        XCTAssertEqual(info.packetCount, 100)
        XCTAssertEqual(info.firstPacketSample, 0)
        XCTAssertEqual(info.playableStart, 312)
        XCTAssertEqual(info.playableEnd, 96_000 - 500)
        XCTAssertEqual(info.duration, Double(96_000 - 500 - 312) / rate, accuracy: 1e-12)
        XCTAssertEqual(info.seekPoints.first?.offset, Int64(file.audioPages[0]))
        XCTAssertEqual(info.seekPoints.first?.sample, 0)
        XCTAssertEqual(info.clamped(-3), 0)
        XCTAssertEqual(info.clamped(.nan), 0)
        XCTAssertEqual(info.clamped(1_000), info.duration)
    }

    func testAStreamMayStartAfterZero() throws {
        var fixture = OggFixture()
        fixture.base = 480_000
        fixture.segmentsPerPage = 25
        let file = fixture.build((0..<60).map { stubPacket($0) })
        let info = try OggOpusStream.scan(MemorySource(file.data))
        XCTAssertEqual(info.firstPacketSample, 480_000)
        XCTAssertEqual(info.playableStart, 480_312)
        XCTAssertEqual(info.duration, Double(60 * 960 - 312) / rate, accuracy: 1e-12)
    }

    func testTheStartingClockLeavesRoomForPlayback() {
        // The last sample fits, but there is no room left for subsequent packet or decoder arithmetic.
        // Keep this test safe to run on the original reader, too.
        var fixture = OggFixture()
        fixture.base = Int64.max - 960
        assertRefuses(fixture.build([stubPacket(0)]).data, .damaged)
    }

    func testAnUntrimmedStreamStillNeedsItsFinalMarker() {
        var fixture = OggFixture()
        fixture.endOfStream = false
        assertRefuses(fixture.build([stubPacket(0), stubPacket(1)]).data, .damaged)
    }

    func testCompatibleMinorVersionsIncludeZero() throws {
        for version in [UInt8(0), 1, 15] {
            var fixture = OggFixture()
            fixture.version = version
            let source = MemorySource(fixture.build([stubPacket(0)]).data)
            XCTAssertEqual(try OggOpusStream.scan(source).packetCount, 1)
        }
    }

    func testPacketLengthsComeFromEachTOC() throws {
        // RFC 6716 §3.1: 10, 20, 40 and 60 ms SILK, 2.5 ms CELT, a code 1 pair, a code 2 pair and a code 3 triple.
        let packets = [
            FixturePacket(data: Data([0x00, 1, 2]), samples: 480),
            FixturePacket(data: Data([0x08, 1, 2]), samples: 960),
            FixturePacket(data: Data([0x10, 1, 2]), samples: 1_920),
            FixturePacket(data: Data([0x18, 1, 2]), samples: 2_880),
            FixturePacket(data: Data([0x80, 1, 2]), samples: 120),
            FixturePacket(data: Data([0xF9, 1, 2]), samples: 1_920),
            FixturePacket(data: Data([0xFA, 1, 2, 3]), samples: 1_920),
            FixturePacket(data: Data([0xFB, 0x03, 1, 2, 3]), samples: 2_880)
        ]
        for packet in packets { XCTAssertEqual(OpusPacketTiming.samples(packet.data), packet.samples) }
        var fixture = OggFixture()
        fixture.preSkip = 0
        let info = try OggOpusStream.scan(MemorySource(fixture.build(packets).data))
        XCTAssertEqual(info.packetCount, packets.count)
        XCTAssertEqual(info.playableEnd, Int64(packets.reduce(0) { $0 + $1.samples }))
    }

    func testPacketsNoDecoderAcceptsAreRefusedByLength() {
        XCTAssertNil(OpusPacketTiming.samples(Data()))
        // Code 1 needs two equal frames: an odd payload can't be split.
        XCTAssertNil(OpusPacketTiming.samples(Data([0xF9, 1])))
        XCTAssertNil(OpusPacketTiming.samples(Data([0xFA])))
        XCTAssertNil(OpusPacketTiming.samples(Data([0xFB])))
        XCTAssertNil(OpusPacketTiming.samples(Data([0xFB, 0])))
        // Three 60 ms frames is 180 ms, over the 120 ms limit.
        XCTAssertNil(OpusPacketTiming.samples(Data([0x1B, 3, 1])))
        XCTAssertEqual(OpusPacketTiming.samples(Data([0x1B, 2, 1])), 5_760)
    }

    func testPacketsContinuedAcrossPagesAreRejoinedExactly() throws {
        // 600 bytes laces as 255, 255, 90 and 510 bytes as 255, 255, 0; four laces a page splits nearly every packet.
        let packets = (0..<200).map { stubPacket($0, bytes: $0 % 3 == 0 ? 510 : 600) }
        var fixture = OggFixture()
        fixture.segmentsPerPage = 4
        let file = fixture.build(packets)
        XCTAssertGreaterThan(file.audioPages.count, 20)
        let source = MemorySource(file.data)
        let info = try OggOpusStream.scan(source)
        XCTAssertEqual(info.packetCount, 200)
        XCTAssertGreaterThan(info.seekPoints.count, 2)
        XCTAssertTrue(info.seekPoints.contains { $0.skipsContinuation }, "Expected a seek point on a continued page")
        for point in info.seekPoints {
            var reader = OggOpusPacketReader(source: source, info: info, from: point)
            var index = Int(point.sample / 960)
            while let packet = try reader.next() {
                XCTAssertEqual(packet.data, packets[index].data, "packet \(index) from seek point \(point.sample)")
                XCTAssertEqual(packet.start, Int64(index * 960))
                XCTAssertEqual(packet.samples, 960)
                index += 1
            }
            XCTAssertEqual(index, 200)
        }
    }

    func testReadsAreBoundedAndShortReadsAreJoined() throws {
        let packets = (0..<300).map { stubPacket($0, bytes: 700) }
        let file = OggFixture().build(packets).data
        let whole = MemorySource(file)
        let info = try OggOpusStream.scan(whole)
        // One page is at most 27 + 255 + 255 * 255 bytes; no read asks for more than a page's body.
        XCTAssertLessThanOrEqual(whole.largestRead, 255 * 255)
        let trickle = MemorySource(file, pieceLimit: 7)
        XCTAssertEqual(try OggOpusStream.scan(trickle), info)
    }

    func testStereoMappingFamilyZeroIsAccepted() throws {
        var fixture = OggFixture()
        fixture.channels = 2
        let info = try OggOpusStream.scan(MemorySource(fixture.build((0..<10).map { stubPacket($0) }).data))
        XCTAssertEqual(info.channels, 2)
    }

    // MARK: Refusals

    func testFilesThatAreNotOggAreRefused() {
        assertRefuses(Data(), .notOgg)
        assertRefuses(Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEfmt this is not Ogg at all".utf8), .notOgg)
        assertRefuses(Data("OggS".utf8), .damaged)
    }

    func testDamageIsRefused() throws {
        var fixture = OggFixture()
        fixture.segmentsPerPage = 50
        let file = fixture.build((0..<200).map { stubPacket($0) })
        XCTAssertEqual(file.audioPages.count, 4)
        let middle = file.audioPages[1]
        var flipped = file.data
        flipped[middle + 40] ^= 0x01
        assertRefuses(flipped, .damaged)
        assertRefuses(file.data.prefix(file.data.count - 10), .damaged)
        assertRefuses(OggFixture.removing(file.data, page: middle), .damaged)
        var garbage = file.data
        garbage.replaceSubrange(middle..<(middle + 4), with: Data("Oggs".utf8))
        assertRefuses(garbage, .damaged)
        // An undefined flag bit and a version other than 0.
        assertRefuses(OggFixture.patch(file.data, page: middle) { $0[5] |= 0x08 }, .damaged)
        assertRefuses(OggFixture.patch(file.data, page: middle) { $0[4] = 1 }, .unsupported)
        // A continued flag on a page that starts a fresh packet.
        assertRefuses(OggFixture.patch(file.data, page: middle) { $0[5] |= 0x01 }, .damaged)
    }

    func testGranulesThatDisagreeWithThePacketsAreRefused() throws {
        var fixture = OggFixture()
        fixture.segmentsPerPage = 20
        fixture.endTrim = 100
        let file = fixture.build((0..<100).map { stubPacket($0) })
        XCTAssertNoThrow(try OggOpusStream.scan(MemorySource(file.data)))
        // A middle page claiming 100 samples fewer: end trimming anywhere but the last page.
        let second = file.audioPages[1]
        assertRefuses(OggFixture.patch(file.data, page: second) { $0.replaceSubrange(6..<14, with: little(UInt64(40 * 960 - 100))) },
                      .damaged)
        assertRefuses(OggFixture.patch(file.data, page: second) { $0.replaceSubrange(6..<14, with: little(UInt64(40 * 960 + 1))) },
                      .damaged)
        assertRefuses(OggFixture.patch(file.data, page: second) { $0.replaceSubrange(6..<14, with: little(UInt64.max)) }, .damaged)
        // The last page trimming more than its own packets.
        let last = try XCTUnwrap(file.audioPages.last)
        assertRefuses(OggFixture.patch(file.data, page: last) { $0.replaceSubrange(6..<14, with: little(UInt64(80 * 960 - 1))) },
                      .damaged)
        // A first page starting before zero, which only a single trimmed page may do.
        var early = OggFixture()
        early.segmentsPerPage = 20
        early.base = -480
        assertRefuses(early.build((0..<100).map { stubPacket($0) }).data, .damaged)
        // End trimming without an end-of-stream page.
        var open = OggFixture()
        open.endOfStream = false
        open.endTrim = 100
        assertRefuses(open.build((0..<100).map { stubPacket($0) }).data, .damaged)
    }

    func testLayoutsThatArentOneOpusStreamAreRefused() throws {
        let packets = (0..<50).map { stubPacket($0) }
        let file = OggFixture().build(packets)
        // Chained: a second stream after the first ends.
        var second = OggFixture()
        second.serial = 0xBEEF
        assertRefuses(file.data + second.build(packets).data, .unsupported)
        // Multiplexed: a page from another stream in the middle.
        var other = file.data
        let page = OggFixture.page(segments: [3], body: Data([0xF8, 1, 2]), flags: 0, granule: 960, serial: 0xBEEF, sequence: 2)
        other.insert(contentsOf: page, at: file.audioPages[0])
        assertRefuses(other, .unsupported)
        // OpusHead: three channels, mapping family 1, version 16, a different signature; and no OpusTags.
        let changes: [(inout OggFixture) -> Void] = [
            { $0.channels = 3 }, { $0.family = 1 }, { $0.version = 16 },
            { $0.head = Data("OpusHeaX".utf8) + Data(repeating: 1, count: 11) }
        ]
        for change in changes {
            var fixture = OggFixture()
            change(&fixture)
            assertRefuses(fixture.build(packets).data, .unsupported)
        }
        var noTags = OggFixture()
        noTags.tags = Data([0xF8]) + Data(repeating: 0, count: 30)
        assertRefuses(noTags.build(packets).data, .damaged)
        // A packet no decoder accepts.
        assertRefuses(OggFixture().build(packets + [FixturePacket(data: Data([0xF9, 1]), samples: 0)]).data, .damaged)
    }

    func testEmptyTooLongAndOversizedAreRefused() {
        for duration in [Double.nan, .infinity, .greatestFiniteMagnitude, -1] {
            var invalid = OggOpusLimits()
            invalid.maximumDuration = duration
            assertRefuses(OggFixture().build([stubPacket(0)]).data, .tooLong, limits: invalid)
        }
        assertRefuses(OggFixture().build([]).data, .empty)
        // Pre-skip covering all of it.
        var skipped = OggFixture()
        skipped.preSkip = 960 * 5
        assertRefuses(skipped.build((0..<5).map { stubPacket($0) }).data, .empty)
        var short = OggOpusLimits()
        short.maximumDuration = 1
        assertRefuses(OggFixture().build((0..<200).map { stubPacket($0) }).data, .tooLong, limits: short)
        var small = OggOpusLimits()
        small.maximumPacketBytes = 100
        assertRefuses(OggFixture().build([stubPacket(0, bytes: 600)]).data, .damaged, limits: small)
        var tiny = OggOpusLimits()
        tiny.maximumBytes = 100
        assertRefuses(OggFixture().build([stubPacket(0)]).data, .tooLong, limits: tiny)
    }

    func testAReadFailureIsReportedWithoutItsDetail() {
        struct Failing: OggOpusByteSource {
            var byteCount: Int64 { 4_096 }
            func read(at offset: Int64, maximum: Int) throws -> Data {
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "/private/var/secret.ogg"])
            }
        }
        XCTAssertThrowsError(try OggOpusStream.scan(Failing())) { error in
            XCTAssertEqual(error as? OggOpusError, .unreadable)
        }
        for error in [OggOpusError.unreadable, .notOgg, .damaged, .unsupported, .empty, .tooLong, .decoderUnavailable, .undecodable] {
            let message = error.localizedDescription
            XCTAssertFalse(message.contains("/"), message)
            XCTAssertEqual(OggOpusFailure.from(error).message, message)
        }
    }

    func testScanStopsWhenCancelled() async {
        let source = MemorySource(OggFixture().build((0..<100).map { stubPacket($0) }).data)
        let task = Task.detached { () async throws -> OggOpusStreamInfo in
            while !Task.isCancelled { await Task.yield() }
            return try OggOpusStream.scan(source)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    // MARK: Seeking

    func testSeekPointsLeaveEightyMillisecondsOfPreRoll() throws {
        var fixture = OggFixture()
        fixture.segmentsPerPage = 10
        let info = try OggOpusStream.scan(MemorySource(fixture.build((0..<500).map { stubPacket($0) }).data))
        let points = info.seekPoints
        XCTAssertGreaterThan(points.count, 5)
        for (earlier, later) in zip(points, points.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.sample - earlier.sample, 48_000)
            XCTAssertEqual(info.seekPoint(for: later.sample + 3_840), later)
            XCTAssertEqual(info.seekPoint(for: later.sample + 3_839), earlier)
        }
        XCTAssertEqual(info.seekPoint(for: 0), points[0])
        XCTAssertEqual(info.seekPoint(for: info.sample(at: info.duration)), points.last)
    }

    // MARK: Decoding

    func testARealToneDecodesAtItsTiming() throws {
        var fixture = OggFixture()
        fixture.preSkip = 312
        fixture.endTrim = 200
        fixture.segmentsPerPage = 40
        let packets = try encodedTone(seconds: 3)
        XCTAssertEqual(packets.count, 150)
        XCTAssertTrue(packets.allSatisfy { $0.samples == 960 }, "Encoder TOCs: \(Set(packets.compactMap(\.data.first)))")
        let source = MemorySource(fixture.build(packets).data)
        let info = try OggOpusStream.scan(source)
        XCTAssertEqual(info.duration, Double(150 * 960 - 312 - 200) / rate, accuracy: 1e-12)
        let reader = try OggOpusPCMReader(source: source, info: info, from: 0)
        let decoded = try decodeAll(reader)
        XCTAssertEqual(reader.concealedPackets, 0)
        // Positions count the decoder's own output, so allow one packet either way rather than assume its delay.
        XCTAssertLessThanOrEqual(abs(decoded.samples.count - Int(info.duration * rate)), 960)
        XCTAssertEqual(decoded.starts.first, 0)
        XCTAssertEqual(decoded.starts, decoded.starts.sorted())
        let steady = decoded.samples[48_000..<72_000]
        let power = steady.reduce(0) { $0 + Double($1 * $1) } / Double(steady.count)
        XCTAssertGreaterThan(power.squareRoot(), 0.05, "Decoded audio should not be silent")
        XCTAssertEqual(strongestFrequency(steady, sampleRate: 48_000), 440, accuracy: 4)
    }

    func testPacketDurationCanChangeDuringPlaybackAndAfterSeeking() throws {
        let short = try encodedTone(seconds: 1, packetFrames: 480)
        let long = try encodedTone(seconds: 3, packetFrames: 2_880)
        let regular = try encodedTone(seconds: 1)
        var fixture = OggFixture()
        fixture.segmentsPerPage = 20
        fixture.endTrim = 200
        let source = MemorySource(fixture.build(short + long + regular).data)
        let info = try OggOpusStream.scan(source)
        for start in [0.0, 0.75, 3.5] {
            let reader = try OggOpusPCMReader(source: source, info: info, from: start)
            let decoded = try decodeAll(reader)
            XCTAssertEqual(reader.concealedPackets, 0)
            XCTAssertEqual(decoded.starts.first, start)
            XCTAssertEqual(decoded.samples.count, 240_000 - 312 - 200 - Int(start * 48_000))
            let tail = decoded.samples.suffix(24_000)
            guard tail.count == 24_000 else { return XCTFail("Missing final tone") }
            XCTAssertEqual(strongestFrequency(tail, sampleRate: 48_000), 440, accuracy: 4)
        }
    }

    func testTenMillisecondPacketsKeepTheirDuration() throws {
        try checkTone(packetFrames: 480)
    }

    func testSixtyMillisecondPacketsKeepTheirDuration() throws {
        try checkTone(packetFrames: 2_880)
    }

    private func checkTone(packetFrames: Int) throws {
        let packets = try encodedTone(seconds: 3, packetFrames: packetFrames)
        XCTAssertEqual(packets.count, 144_000 / packetFrames)
        XCTAssertTrue(packets.allSatisfy { $0.samples == packetFrames })
        let source = MemorySource(OggFixture().build(packets).data)
        let info = try OggOpusStream.scan(source)
        let reader = try OggOpusPCMReader(source: source, info: info, from: 0)
        let decoded = try decodeAll(reader)
        XCTAssertEqual(reader.concealedPackets, 0)
        XCTAssertEqual(Double(decoded.samples.count), 144_000.0 - 312, accuracy: Double(packetFrames))
        let steady = decoded.samples.dropFirst(24_000).prefix(24_000)
        guard steady.count == 24_000 else { return XCTFail("Too little audio to measure the tone") }
        XCTAssertEqual(strongestFrequency(steady, sampleRate: 48_000), 440, accuracy: 4)
        let resumed = try OggOpusPCMReader(source: source, info: info, from: 1.5)
        let tail = try decodeAll(resumed)
        XCTAssertEqual(resumed.concealedPackets, 0)
        XCTAssertEqual(tail.starts.first, 1.5)
        XCTAssertEqual(Double(tail.samples.count), 72_000.0 - 312, accuracy: Double(packetFrames))
    }

    func testStereoOutputGainAppliesToBothChannels() throws {
        let packets = try encodedTone(seconds: 1, channels: 2)
        func peaks(gain: Int16) throws -> [Float] {
            var fixture = OggFixture()
            fixture.channels = 2
            fixture.gainQ8 = gain
            let source = MemorySource(fixture.build(packets).data)
            let info = try OggOpusStream.scan(source)
            let reader = try OggOpusPCMReader(source: source, info: info, from: 0)
            let chunk = try XCTUnwrap(reader.nextChunk())
            XCTAssertEqual(reader.concealedPackets, 0)
            defer { withExtendedLifetime(chunk) {} }
            let channels = try XCTUnwrap(chunk.buffer.floatChannelData)
            let count = Int(chunk.buffer.format.channelCount)
            XCTAssertEqual(count, 2)
            return (0..<count).map { channel in
                let samples = UnsafeBufferPointer(start: channels[channel], count: chunk.frames)
                return samples.reduce(Float.zero) { max($0, abs($1)) }
            }
        }
        let reference = try peaks(gain: 0)
        let quieter = try peaks(gain: -6 * 256)
        for (original, adjusted) in zip(reference, quieter) {
            XCTAssertGreaterThan(original, 0.05)
            XCTAssertEqual(adjusted, original * 0.5011872, accuracy: 0.001)
        }
    }

    func testDecodingFromAPositionStartsThere() throws {
        var fixture = OggFixture()
        fixture.segmentsPerPage = 30
        let source = MemorySource(fixture.build(try encodedTone(seconds: 4)).data)
        let info = try OggOpusStream.scan(source)
        let reader = try OggOpusPCMReader(source: source, info: info, from: 2.5)
        let next = try reader.nextChunk()
        let first = try XCTUnwrap(next)
        XCTAssertEqual(first.start, 2.5, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(first.frames, OggOpusPCMReader.chunkFrames + 11_520)
        let channel = try XCTUnwrap(first.buffer.floatChannelData?[0])
        let opening = UnsafeBufferPointer(start: channel, count: min(first.frames, 9_600))
        let power = opening.reduce(0) { $0 + Double($1 * $1) } / Double(opening.count)
        XCTAssertGreaterThan(power.squareRoot(), 0.05, "Pre-roll should leave the decoder settled at the position")
        var total = first.frames
        while let chunk = try reader.nextChunk() { total += chunk.frames }
        XCTAssertLessThanOrEqual(abs(total - Int((info.duration - 2.5) * rate)), 960)
        XCTAssertEqual(reader.concealedPackets, 0)
    }

    func testDecodingStopsWhenCancelled() async throws {
        let source = MemorySource(OggFixture().build(try encodedTone(seconds: 1)).data)
        let info = try OggOpusStream.scan(source)
        let worker = OggOpusDecodeWorker(source: source, info: info, start: 0)
        let task = Task.detached { () async throws -> OggOpusPCMChunk? in
            while !Task.isCancelled { await Task.yield() }
            return try await worker.next()
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    // MARK: Helpers

    private func assertRefuses(_ data: Data, _ expected: OggOpusError, limits: OggOpusLimits = .standard,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try OggOpusStream.scan(MemorySource(data), limits: limits), file: file, line: line) { error in
            XCTAssertEqual(error as? OggOpusError, expected, file: file, line: line)
        }
    }
}
