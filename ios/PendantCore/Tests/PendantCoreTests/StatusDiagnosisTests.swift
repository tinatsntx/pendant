import Foundation
import XCTest
@testable import PendantCore

// Synthetic status replies only. Field shapes follow pendant-cli proto/server.proto at the pinned revision.

/// The stop check as it stood at 9f5298f, kept verbatim so the diagnosis-based check can be proven identical.
private enum LegacyStopCheck {
    static func confirms(_ payload: Data, requestID: UInt32) throws -> Bool {
        let top = try Wire.fields(payload)
        guard requestID != 0, top.allSatisfy({ $0.number == 5 || $0.number == 6 }),
              let status = try Wire.message(top, 5), let response = try Wire.message(top, 6) else { return false }
        let fields = try Wire.fields(response)
        guard fields.allSatisfy({ $0.number == 1 }),
              try Wire.scalar(fields, 1, default: 0) == UInt64(requestID) else { return false }
        let content = try Wire.fields(status)
        guard try Wire.scalar(content, 6, default: 0) == 0 else { return false }
        try validate(content)
        if try Wire.unique(content, 6) != nil { return true }
        guard try Wire.scalar(content, 8, default: 0) == 1,
              let storage = try Wire.message(content, 5) else { return false }
        // Equivalent to the private `Self(storage:)`: the payload initializer reaches it through 5/5.
        return (try? TrialStorageSnapshot(payload: Wire.bytes(5, Wire.bytes(5, storage)))) != nil
    }

    private enum StatusField {
        case unsigned(UInt64), signed32, string
        func accepts(_ field: Wire.Field) -> Bool {
            switch self {
            case .unsigned(let maximum): return field.value.map { $0 <= maximum } == true
            case .signed32: return field.value.map { Int32(exactly: Int64(bitPattern: $0)) != nil } == true
            case .string: return field.type == 2 && field.bytes.flatMap { String(data: $0, encoding: .utf8) } != nil
            }
        }
    }

    private static func validate(_ fields: [Wire.Field]) throws {
        let u32 = StatusField.unsigned(UInt64(UInt32.max))
        let bool = StatusField.unsigned(1)
        let nested: [UInt64: [StatusField]] = [
            1: [.unsigned(3), .signed32, .signed32, .string],
            2: [.string, .string],
            3: [u32],
            5: [u32, .signed32, u32, u32, u32],
            7: [.unsigned(2), .unsigned(1), u32],
            9: [.unsigned(2), .signed32, .signed32, .signed32, .signed32, .signed32, bool, bool, .unsigned(1)]
        ]
        guard Set(fields.map(\.number)).count == fields.count else { throw CoreError.conflict }
        for field in fields {
            switch field.number {
            case 4 where u32.accepts(field), 6 where StatusField.unsigned(3).accepts(field), 8 where bool.accepts(field):
                continue
            default:
                guard let schema = nested[field.number], field.type == 2, let bytes = field.bytes else { throw CoreError.malformed }
                let members = try Wire.fields(bytes)
                guard Set(members.map(\.number)).count == members.count,
                      members.allSatisfy({ $0.number <= schema.count && schema[Int($0.number) - 1].accepts($0) }) else {
                    throw CoreError.malformed
                }
            }
        }
    }
}

final class StatusDiagnosisTests: XCTestCase {
    private let storage = Wire.bytes(5, Wire.integer(1, 7) + Wire.integer(2, 9) + Wire.integer(3, 3)
                                        + Wire.integer(4, 1014) + Wire.integer(5, 1024))
    private func reply(_ status: Data, request: UInt64? = 42) -> Data {
        Wire.bytes(5, status) + Wire.bytes(6, request.map { Wire.integer(1, $0) } ?? Data())
    }

    private func report(_ path: String, _ type: UInt64, value: UInt64? = nil, length: Int? = nil, _ problem: String) -> StatusFieldReport {
        StatusFieldReport(path: path, wireType: type, value: value, length: length, problem: problem)
    }

    func testEveryDiagnosisCase() throws {
        let off = Wire.integer(6, 0)
        let cases: [(String, Data, UInt32, BatchStopDiagnosis)] = [
            ("explicit off", reply(storage + off), 42, .confirmed),
            ("implicit off", reply(storage + Wire.integer(8, 1)), 42, .confirmed),
            ("zero request", reply(storage + off), 0, .noRequestID),
            ("truncated", Data([0x2a, 0x05, 0x01]), 42, .malformedPayload),
            ("(a) top-level field", reply(storage + off) + Wire.bytes(2, Data([1, 2, 3])), 42, .unexpectedTopLevelField(2)),
            ("(a) top-level varint", Wire.integer(3, 1) + reply(storage + off), 42, .unexpectedTopLevelField(3)),
            ("no status", Wire.bytes(6, Wire.integer(1, 42)), 42, .noStatusMessage),
            ("(b) no response", Wire.bytes(5, storage + off), 42, .noResponseMessage),
            ("(b) mismatch", reply(storage + off, request: 41), 42, .requestIDMismatch(expected: 42, received: 41)),
            ("(b) absent id", reply(storage + off, request: nil), 42, .requestIDMismatch(expected: 42, received: nil)),
            ("(b) extra response field", Wire.bytes(5, storage + off) + Wire.bytes(6, Wire.integer(1, 42) + Wire.integer(2, 0)), 42,
             .extraResponseField(2)),
            ("(c) downloads on", reply(storage + Wire.integer(6, 1)), 42, .downloadsOn(mode: 1)),
            ("(c) mode 2", reply(storage + Wire.integer(6, 2) + Wire.integer(8, 1)), 42, .downloadsOn(mode: 2)),
            ("(d) unknown status field", reply(storage + off + Wire.integer(10, 4)), 42,
             .deviceStatusFieldRejected(report("5.10", 0, value: 4, "unknown field"))),
            ("(d) field 4 out of range", reply(storage + Wire.integer(6, 0) + Wire.integer(4, UInt64(UInt32.max) + 1)), 42,
             .deviceStatusFieldRejected(report("5.4", 0, value: UInt64(UInt32.max) + 1, "out of range"))),
            ("(d) has_all_fields 2", reply(storage + off + Wire.integer(8, 2)), 42,
             .deviceStatusFieldRejected(report("5.8", 0, value: 2, "out of range"))),
            ("(d) nested member unknown", reply(storage + off + Wire.bytes(9, Wire.integer(10, 1))), 42,
             .deviceStatusFieldRejected(report("5.9.10", 0, value: 1, "unknown field"))),
            ("(d) nested member range", reply(storage + off + Wire.bytes(7, Wire.integer(1, 3))), 42,
             .deviceStatusFieldRejected(report("5.7.1", 0, value: 3, "out of range"))),
            ("(d) nested wire type", reply(storage + off + Wire.integer(9, 1)), 42,
             .deviceStatusFieldRejected(report("5.9", 0, value: 1, "wrong wire type"))),
            ("(d) nested string", reply(storage + off + Wire.bytes(2, Wire.bytes(1, Data([0xff])))), 42,
             .deviceStatusFieldRejected(report("5.2.1", 2, length: 1, "invalid UTF-8"))),
            ("(d) storage member unknown", reply(Wire.bytes(5, Wire.integer(6, 1)) + off), 42,
             .deviceStatusFieldRejected(report("5.5.6", 0, value: 1, "unknown field"))),
            ("(d) duplicate status field", reply(storage + off + Wire.integer(4, 1) + Wire.integer(4, 2)), 42,
             .deviceStatusFieldRejected(report("5.4", 0, value: 2, "duplicate"))),
            ("(d) unparseable nested", reply(storage + off + Wire.bytes(3, Data([0x08]))), 42,
             .deviceStatusFieldRejected(report("5.3", 2, length: 1, "unparseable"))),
            ("mode wire type", reply(storage + Wire.bytes(6, Data())), 42, .malformedField(report("5.6", 2, length: 0, "wrong wire type"))),
            ("duplicate mode", reply(storage + off + off), 42, .malformedField(report("5.6", 0, value: 0, "duplicate"))),
            ("duplicate status", reply(storage + off) + Wire.bytes(5, Data()), 42, .malformedField(report("5", 2, length: 16, "duplicate"))),
            ("status varint", Wire.integer(5, 1) + Wire.bytes(6, Wire.integer(1, 42)), 42, .malformedField(report("5", 0, value: 1, "wrong wire type"))),
            ("response id wire type", Wire.bytes(5, storage + off) + Wire.bytes(6, Wire.bytes(1, Data())), 42,
             .malformedField(report("6.1", 2, length: 0, "wrong wire type"))),
            ("unparseable status", Wire.bytes(5, Data([0x08])) + Wire.bytes(6, Wire.integer(1, 42)), 42,
             .malformedField(report("5", 2, length: 1, "unparseable"))),
            ("(e) mode omitted, no has_all_fields", reply(storage), 42, .modeOmitted(hasAllFields: 0)),
            ("(e) mode omitted, has_all_fields 0", reply(storage + Wire.integer(8, 0)), 42, .modeOmitted(hasAllFields: 0)),
            ("(e) storage missing", reply(Wire.integer(8, 1)), 42, .storageMissing),
            ("(e) storage invalid", reply(Wire.bytes(5, Wire.integer(5, 0)) + Wire.integer(8, 1)), 42, .storageInvalid),
        ]
        for (name, payload, request, expected) in cases {
            XCTAssertEqual(TrialStorageSnapshot.batchStoppedDiagnosis(payload, requestID: request), expected, name)
            try assertAgreement(payload, request, name)
        }
    }

    func testCorrelatedDownloadsOnModeRequiresAnOtherwiseValidReply() {
        for mode: UInt64 in 1...3 {
            XCTAssertEqual(TrialStorageSnapshot.correlatedDownloadsOnMode(reply(storage + Wire.integer(6, mode)), requestID: 42), mode)
        }
        let refused: [(String, Data, UInt32)] = [
            ("OFF", reply(storage + Wire.integer(6, 0)), 42),
            ("unknown mode", reply(storage + Wire.integer(6, 4)), 42),
            ("omitted mode", reply(storage + Wire.integer(8, 1)), 42),
            ("other request", reply(storage + Wire.integer(6, 1)), 41),
            ("no request ID", reply(storage + Wire.integer(6, 1)), 0),
            ("no response", reply(storage + Wire.integer(6, 1), request: nil), 42),
            ("no storage", reply(Wire.integer(6, 1)), 42),
            ("invalid storage", reply(Wire.bytes(5, Wire.integer(9, 1)) + Wire.integer(6, 1)), 42),
            ("unknown status field", reply(storage + Wire.integer(6, 1) + Wire.integer(10, 1)), 42),
            ("duplicate mode", reply(storage + Wire.integer(6, 1) + Wire.integer(6, 1)), 42),
            ("extra top-level field", reply(storage + Wire.integer(6, 1)) + Wire.integer(7, 1), 42),
            ("extra response field", Wire.bytes(5, storage + Wire.integer(6, 1)) + Wire.bytes(6, Wire.integer(1, 42) + Wire.integer(2, 1)), 42),
            ("contradictory storage", reply(contradictory + Wire.integer(6, 1)), 42),
        ]
        for (name, payload, request) in refused {
            XCTAssertNil(TrialStorageSnapshot.correlatedDownloadsOnMode(payload, requestID: request), name)
        }
    }

    /// Reversed bounds with 3 occupied slots: parseable, but the preflight refuses it as contradictory.
    private var contradictory: Data {
        var bytes = Wire.integer(1, 20)
        bytes.append(Wire.integer(2, 19))
        bytes.append(Wire.integer(4, 97))
        bytes.append(Wire.integer(5, 100))
        return Wire.bytes(5, bytes)
    }

    func testStorageConsistencyMatchesThePreflightRule() throws {
        func snapshot(oldest: UInt64, newest: Int64, free: UInt64, total: UInt64) throws -> TrialStorageSnapshot {
            var bytes = Wire.integer(1, oldest)
            bytes.append(Wire.integer(2, UInt64(bitPattern: newest)))
            bytes.append(Wire.integer(4, free))
            bytes.append(Wire.integer(5, total))
            return try TrialStorageSnapshot(payload: Wire.bytes(5, Wire.bytes(5, bytes)))
        }
        XCTAssertTrue(try snapshot(oldest: 7, newest: 9, free: 97, total: 100).isConsistent)
        XCTAssertTrue(try snapshot(oldest: 20, newest: 19, free: 100, total: 100).isConsistent, "empty with no occupied slot")
        XCTAssertTrue(try snapshot(oldest: 0, newest: -1, free: 100, total: 100).isConsistent, "no first page yet")
        XCTAssertFalse(try snapshot(oldest: 20, newest: 19, free: 97, total: 100).isConsistent)
        XCTAssertFalse(try snapshot(oldest: 0, newest: -1, free: 99, total: 100).isConsistent)
        XCTAssertFalse(try snapshot(oldest: 5, newest: 2, free: 0, total: 100).isConsistent)
        // The same reply with OFF still passes the unchanged stop check: consistency is the preflight's own rule.
        XCTAssertTrue(try TrialStorageSnapshot.confirmsBatchStopped(reply(contradictory + Wire.integer(6, 0)), requestID: 42))
    }

    func testFragmentDumpKeepsOnlyHeaderValues() {
        var packet = Wire.integer(1, 9)
        packet.append(Wire.integer(2, 1))
        packet.append(Wire.integer(3, 2))
        packet.append(Wire.integer(4, 987_654_321))
        packet.append(Wire.integer(7, 123_456))
        packet.append(Wire.bytes(8, Data([1, 2, 3])))
        let dump = StatusPayloadDump(fragment: packet)
        XCTAssertEqual(dump.fields.map(\.path), ["1", "2", "3", "4", "7", "8"])
        XCTAssertEqual(dump.fields.map(\.value), [9, 1, 2, nil, nil, nil])
        XCTAssertEqual(dump.fields.map(\.length), [nil, nil, nil, nil, nil, 3])
        XCTAssertEqual(dump.compact, "\(packet.count) bytes: 1=9 2=1 3=2 4:varint 7:varint 8:len 3")
        XCTAssertFalse(dump.compact.contains("987654321"))
        XCTAssertFalse(dump.compact.contains("123456"))
    }

    func testSummariesNameTheFailedCondition() {
        for mode: UInt64 in 1...3 {
            XCTAssertEqual(BatchStopDiagnosis.downloadsOn(mode: mode).summary, "Pendant reported downloads on, mode \(mode).")
            XCTAssertEqual(BatchStopDiagnosis.downloadsOn(mode: mode).code, "downloadsOn")
        }
        // Only modes 1–3 are downloading per the proto. Mode 4 and any other unknown value are never "downloads on".
        for mode: UInt64 in [4, 5, 255, UInt64.max] {
            let diagnosis = BatchStopDiagnosis.downloadsOn(mode: mode)
            XCTAssertEqual(diagnosis.summary, "Pendant reported an unknown mode \(mode).")
            XCTAssertFalse(diagnosis.summary.contains("downloads on"))
            XCTAssertEqual(diagnosis.code, "unknownMode")
        }
        XCTAssertEqual(BatchStopDiagnosis.requestIDMismatch(expected: 42, received: 41).summary, "The Pendant answered request 41, not 42.")
        XCTAssertEqual(BatchStopDiagnosis.requestIDMismatch(expected: 42, received: nil).summary,
                       "The Pendant's reply had no request ID (expected 42).")
        XCTAssertEqual(BatchStopDiagnosis.deviceStatusFieldRejected(report("5.10", 0, value: 4, "unknown field")).summary,
                       "Pendant status field 5.10: unknown field, wire type 0, value 4.")
        XCTAssertEqual(BatchStopDiagnosis.modeOmitted(hasAllFields: 0).summary, "Pendant omitted the sync mode with has_all_fields = 0.")
        XCTAssertEqual(BatchStopDiagnosis.unexpectedTopLevelField(2).code, "unexpectedTopLevelField")
    }

    /// The diagnosis-based check returns, refuses and throws exactly where the 9f5298f implementation did.
    func testStopCheckMatchesLegacyImplementationOverMutations() throws {
        let off = Wire.integer(6, 0)
        let seeds: [Data] = [
            reply(storage + off), reply(storage + Wire.integer(8, 1)), reply(storage), reply(storage + Wire.integer(6, 1)),
            reply(storage + off + Wire.bytes(9, Wire.integer(1, 2) + Wire.integer(7, 1))),
            reply(storage + off + Wire.bytes(1, Wire.integer(1, 3) + Wire.bytes(4, Data("v1".utf8)))),
            reply(Wire.bytes(5, Data()) + Wire.integer(8, 1)), reply(storage + off, request: nil), Data(),
        ]
        var corpus = seeds
        var generator = SplitMix(seed: 0x5eed)
        for seed in seeds where !seed.isEmpty {
            for _ in 0..<400 {
                var mutated = seed
                switch generator.next() % 3 {
                case 0: mutated[Int(generator.next() % UInt64(mutated.count))] = UInt8(truncatingIfNeeded: generator.next())
                case 1: mutated.removeSubrange(Int(generator.next() % UInt64(mutated.count))...)
                default: mutated.append(contentsOf: [UInt8(truncatingIfNeeded: generator.next()), UInt8(truncatingIfNeeded: generator.next())])
                }
                corpus.append(mutated)
            }
        }
        var outcomes = Set<String>()
        for (n, payload) in corpus.enumerated() {
            for request: UInt32 in [0, 42, 41] {
                try assertAgreement(payload, request, "mutation \(n) request \(request)")
                outcomes.insert(TrialStorageSnapshot.batchStoppedDiagnosis(payload, requestID: request).code)
            }
        }
        XCTAssertTrue(outcomes.isSuperset(of: ["confirmed", "noRequestID", "malformedPayload", "downloadsOn"]), "\(outcomes)")
    }

    private func assertAgreement(_ payload: Data, _ request: UInt32, _ name: String) throws {
        let diagnosis = TrialStorageSnapshot.batchStoppedDiagnosis(payload, requestID: request)
        // Downloads left on is only ever a refused, correlated reply with a known non-OFF mode.
        if let mode = TrialStorageSnapshot.correlatedDownloadsOnMode(payload, requestID: request) {
            XCTAssertTrue((1...3).contains(mode), name)
            XCTAssertEqual(diagnosis, .downloadsOn(mode: mode), name)
            XCTAssertEqual(try? LegacyStopCheck.confirms(payload, requestID: request), false, name)
            XCTAssertEqual(try? StorageFreeingStatus.matchesResponse(payload, requestID: request), true, name)
        }
        let legacy = Result { try LegacyStopCheck.confirms(payload, requestID: request) }
        let current = Result { try TrialStorageSnapshot.confirmsBatchStopped(payload, requestID: request) }
        switch (legacy, current) {
        case let (.success(old), .success(new)):
            XCTAssertEqual(old, new, name)
            XCTAssertEqual(new, diagnosis == .confirmed, name)
        case let (.failure(old), .failure(new)):
            XCTAssertEqual(old as? CoreError, new as? CoreError, name)
            XCTAssertNotEqual(diagnosis, .confirmed, name)
        default:
            XCTFail("\(name): legacy \(legacy), current \(current)")
        }
    }

    func testDumpRecordsStructureOnly() {
        let marker = Data("SECRETAUDIO".utf8)
        let page = Wire.bytes(2, marker + Data(repeating: 0xb8, count: 40))
        let status = storage + Wire.integer(6, 1) + Wire.integer(8, 1)
            + Wire.bytes(1, Wire.integer(1, 2) + Wire.bytes(4, Data("fw-1.2.3".utf8)))
            + Wire.bytes(11, Wire.bytes(1, marker))
        let payload = Wire.bytes(5, status) + Wire.bytes(6, Wire.integer(1, 42)) + page
        let dump = StatusPayloadDump(payload: payload)
        XCTAssertEqual(dump.byteCount, payload.count)
        XCTAssertTrue(dump.complete)
        XCTAssertEqual(dump.fields.map(\.path), ["5", "5.5", "5.5.1", "5.5.2", "5.5.3", "5.5.4", "5.5.5", "5.6", "5.8",
                                                 "5.1", "5.1.1", "5.1.4", "5.11", "6", "6.1", "2"])
        XCTAssertEqual(dump.fields.first { $0.path == "5.6" }, .init(path: "5.6", wireType: 0, value: 1, length: nil))
        XCTAssertEqual(dump.fields.first { $0.path == "5.1.4" }, .init(path: "5.1.4", wireType: 2, value: nil, length: 8))
        XCTAssertEqual(dump.fields.first { $0.path == "2" }, .init(path: "2", wireType: 2, value: nil, length: 51))
        XCTAssertEqual(dump.fields.first { $0.path == "5.11" }?.length, 13) // An unknown member is never expanded.
        XCTAssertEqual(dump.compact, "\(payload.count) bytes: 5:len \(status.count) {5.5:len 12 {5.5.1=7 5.5.2=9 5.5.3=3 5.5.4=1014 "
                       + "5.5.5=1024} 5.6=1 5.8=1 5.1:len 12 {5.1.1=2 5.1.4:len 8} 5.11:len 13} 6:len 2 {6.1=42} 2:len 51")
        let encoded = String(decoding: (try? JSONEncoder().encode(dump)) ?? Data(), as: UTF8.self)
        for text in [dump.compact, encoded] {
            XCTAssertFalse(text.contains("SECRET"))
            XCTAssertFalse(text.contains("fw-1"))
            XCTAssertFalse(text.contains(marker.base64EncodedString().prefix(8)))
        }
    }

    func testDumpMarksIncompleteAndBoundsFieldCount() {
        let truncated = StatusPayloadDump(payload: Wire.bytes(5, Wire.integer(6, 0)) + Data([0x32, 0x09, 0x08]))
        XCTAssertFalse(truncated.complete)
        XCTAssertTrue(truncated.compact.hasSuffix("(incomplete)"))
        let unparsed = StatusPayloadDump(payload: Wire.bytes(5, Data([0x08])))
        XCTAssertEqual(unparsed.unparsed, ["5"])
        let many = StatusPayloadDump(payload: Wire.bytes(5, Data((0..<300).flatMap { _ in Wire.integer(4, 1) })))
        XCTAssertEqual(many.fields.count, StatusPayloadDump.fieldLimit)
        XCTAssertTrue(many.truncated)
    }
}

private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
