#if canImport(SQLite3)
import Foundation
import SQLite3

/// A SQLite failure with its extended result code and the system error behind it.
struct HistorySQLiteFailure: Error, Sendable {
    let detail: String
    var code: Int32 = SQLITE_ERROR
    var systemErrno: Int32 = 0

    /// The file is not a database or is damaged: it is set aside, never deleted.
    var meansDamaged: Bool { [SQLITE_NOTADB, SQLITE_CORRUPT].contains(code & 0xff) }

    /// The disk or the database is full, or an I/O error with ENOSPC underneath.
    var meansFull: Bool {
        let primary = code & 0xff
        return primary == SQLITE_FULL || ((primary == SQLITE_CANTOPEN || primary == SQLITE_IOERR) && systemErrno == ENOSPC)
    }
}

enum HistoryValue {
    case text(String)
    case real(Double)
    case integer(Int64)
    case null

    static func optional(_ text: String?) -> HistoryValue { text.map(HistoryValue.text) ?? .null }
    static func optional(_ date: Date?) -> HistoryValue { date.map { .real($0.timeIntervalSince1970) } ?? .null }
}

struct HistoryRow {
    let statement: OpaquePointer

    func text(_ column: Int32) -> String {
        guard let start = sqlite3_column_text(statement, column) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: start, count: count), as: UTF8.self)
    }

    func optionalText(_ column: Int32) -> String? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : text(column)
    }

    func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

    func optionalDate(_ column: Int32) -> Date? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: real(column))
    }
}

/// The few SQLite calls the history store needs, on one connection (the same shape as the Ask store's).
final class HistoryDatabase {
    private let connection: OpaquePointer
    private static var copyText: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }
    /// `SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN` in Apple's SQLite.
    static let completeUnlessOpen: Int32 = 0x0020_0000
    /// `SQLITE_OPEN_NOFOLLOW`: the path may not name a symbolic link.
    static let noFollow: Int32 = 0x0100_0000

    init(url: URL, create: Bool) throws {
        var db: OpaquePointer?
        var flags = SQLITE_OPEN_READWRITE | Self.noFollow
        if create { flags |= SQLITE_OPEN_CREATE }
        #if os(iOS)
        flags |= Self.completeUnlessOpen
        #endif
        let code = sqlite3_open_v2(url.path, &db, flags, nil)
        guard code == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "The Limitless history could not be opened."
            let systemErrno = db.map { sqlite3_system_errno($0) } ?? 0
            sqlite3_close(db)
            throw HistorySQLiteFailure(detail: message, code: code, systemErrno: systemErrno)
        }
        connection = db
        sqlite3_extended_result_codes(db, 1)
        sqlite3_busy_timeout(db, 5_000)
    }

    deinit { sqlite3_close(connection) }

    func execute(_ sql: String, _ arguments: [HistoryValue] = []) throws {
        try query(sql, arguments) { _ in }
    }

    func query(_ sql: String, _ arguments: [HistoryValue] = [], row: (HistoryRow) throws -> Void) throws {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &statement, nil))
        guard let statement else { throw HistorySQLiteFailure(detail: "Could not prepare a statement.") }
        defer { sqlite3_finalize(statement) }
        for (index, value) in arguments.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch value {
            case .text(let text):
                result = text.withCString { sqlite3_bind_text(statement, position, $0, Int32(text.utf8.count), Self.copyText) }
            case .real(let number):
                result = sqlite3_bind_double(statement, position, number)
            case .integer(let number):
                result = sqlite3_bind_int64(statement, position, number)
            case .null:
                result = sqlite3_bind_null(statement, position)
            }
            try check(result)
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw failure(result) }
            try row(HistoryRow(statement: statement))
        }
    }

    var lastInsertedRow: Int64 { sqlite3_last_insert_rowid(connection) }
    var isAutocommit: Bool { sqlite3_get_autocommit(connection) != 0 }
    /// Writes the open transaction's changed pages into the file now (tests use it to leave a hot journal).
    func flushCache() throws { try check(sqlite3_db_cacheflush(connection)) }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw failure(code) }
    }

    private func failure(_ code: Int32) -> HistorySQLiteFailure {
        HistorySQLiteFailure(detail: String(cString: sqlite3_errmsg(connection)), code: code,
                             systemErrno: sqlite3_system_errno(connection))
    }
}
#endif
