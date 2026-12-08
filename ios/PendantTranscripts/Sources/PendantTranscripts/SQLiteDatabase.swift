import Foundation
import SQLite3

struct SQLiteFailure: LocalizedError {
    let detail: String
    /// SQLite's result code, 0 when not known.
    var code: Int32 = 0
    var errorDescription: String? { "Transcript index: \(detail)" }

    /// The database holds nothing that can be read back: it is not a database, is corrupt, or lacks the
    /// tables. Storage errors (full, I/O, busy, can't open) are not this: the data may still be there.
    var meansNothingReadable: Bool {
        [SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_ERROR].contains(code & 0xff)
    }
}

final class SQLiteDatabase {
    private let connection: OpaquePointer
    private static let copyText = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        guard code == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the database."
            sqlite3_close(db)
            throw SQLiteFailure(detail: message, code: code)
        }
        connection = db
        sqlite3_busy_timeout(db, 5_000)
    }

    deinit { sqlite3_close(connection) }

    func execute(_ sql: String, _ arguments: [String] = []) throws {
        try query(sql, arguments) { _ in }
    }

    func query(
        _ sql: String, _ arguments: [String] = [], row: (OpaquePointer) throws -> Void
    ) throws {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &statement, nil))
        guard let statement else { throw SQLiteFailure(detail: "Could not prepare a statement.") }
        defer { sqlite3_finalize(statement) }
        for (index, value) in arguments.enumerated() {
            let result = value.withCString {
                sqlite3_bind_text(statement, Int32(index + 1), $0, Int32(value.utf8.count), Self.copyText)
            }
            try check(result)
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else {
                throw SQLiteFailure(detail: String(cString: sqlite3_errmsg(connection)), code: result)
            }
            try row(statement)
        }
    }

    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let start = sqlite3_column_text(statement, column) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: start, count: count), as: UTF8.self)
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else {
            throw SQLiteFailure(detail: String(cString: sqlite3_errmsg(connection)), code: code)
        }
    }
}
