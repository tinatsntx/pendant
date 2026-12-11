import Foundation
import SQLite3

package struct SQLiteFailure: LocalizedError {
    package let detail: String
    /// SQLite's extended result code for the failure. Its low byte is the primary code.
    package var code: Int32 = SQLITE_ERROR
    /// The operating system's error number behind an I/O or open failure (`sqlite3_system_errno`), or 0.
    package var systemErrno: Int32 = 0
    package var errorDescription: String? { "Transcript index: \(detail)" }

    /// A short read at the end of the file (`SQLITE_IOERR_SHORT_READ`): the file is truncated.
    package static let shortRead: Int32 = SQLITE_IOERR | (2 << 8)

    /// The file can never be read back as an index: it is not a database, it is damaged or truncated,
    /// or it lacks the tables. Any other failure (locked, protected, other I/O errors, a full disk) may
    /// pass, so the file is kept and read again later.
    package var meansUnreadableIndex: Bool {
        code == Self.shortRead
            || [SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_ERROR, SQLITE_EMPTY, SQLITE_FORMAT].contains(code & 0xff)
    }

    /// The disk or the database is full, or an I/O error on a write or sync has ENOSPC underneath. A
    /// failure to create a file on a full disk (`SQLITE_CANTOPEN`) rarely reports ENOSPC, because SQLite
    /// retries the open read-only; the store judges that one by the free space (`meansCannotOpen`).
    package var meansFull: Bool {
        let primary = code & 0xff
        return primary == SQLITE_FULL || ((primary == SQLITE_CANTOPEN || primary == SQLITE_IOERR) && systemErrno == ENOSPC)
    }

    /// SQLite could not open or create a file.
    package var meansCannotOpen: Bool { code & 0xff == SQLITE_CANTOPEN }
}

/// `package` so the conversation cache (`PendantConversations`) can use the same wrapper; the app sees none of it.
package final class SQLiteDatabase {
    private let connection: OpaquePointer
    private static let copyText = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// With `create` false, a missing file is an error and nothing is created.
    package init(url: URL, create: Bool = true) throws {
        var db: OpaquePointer?
        let flags = create ? SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE : SQLITE_OPEN_READWRITE
        let code = sqlite3_open_v2(url.path, &db, flags, nil)
        guard code == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the database."
            let systemErrno = db.map { sqlite3_system_errno($0) } ?? 0
            sqlite3_close(db)
            throw SQLiteFailure(detail: message, code: code, systemErrno: systemErrno)
        }
        connection = db
        // Extended codes tell a truncated file (a short read) from an I/O error that may pass.
        sqlite3_extended_result_codes(db, 1)
        sqlite3_busy_timeout(db, 5_000)
    }

    deinit { sqlite3_close(connection) }

    package func execute(_ sql: String, _ arguments: [String] = []) throws {
        try query(sql, arguments) { _ in }
    }

    package func query(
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
            guard result == SQLITE_ROW else { throw failure(result) }
            try row(statement)
        }
    }

    /// Write the open transaction's changed pages into the database file now (tests use it to leave a
    /// genuinely hot journal).
    package func flushCache() throws { try check(sqlite3_db_cacheflush(connection)) }

    package static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let start = sqlite3_column_text(statement, column) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: start, count: count), as: UTF8.self)
    }

    package static func int64(_ statement: OpaquePointer, _ column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw failure(code) }
    }

    private func failure(_ code: Int32) -> SQLiteFailure {
        SQLiteFailure(detail: String(cString: sqlite3_errmsg(connection)), code: code,
                      systemErrno: sqlite3_system_errno(connection))
    }
}
