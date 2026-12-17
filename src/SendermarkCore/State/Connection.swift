import Foundation
import SQLite3

extension State {
    /// A value bound to a statement parameter.
    enum Value {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)

        static func text(_ value: String?) -> Value { value.map(Value.text) ?? .null }
        /// Dates are kept as seconds since the Apple reference date (2001-01-01 UTC), the value
        /// `Date` itself holds, so a date read back equals the date written.
        static func date(_ value: Date?) -> Value {
            value.map { .real($0.timeIntervalSinceReferenceDate) } ?? .null
        }
    }

    /// One result row. Column indexes are zero-based.
    struct Row {
        fileprivate let statement: OpaquePointer

        private func isNull(_ column: Int32) -> Bool {
            sqlite3_column_type(statement, column) == SQLITE_NULL
        }

        func text(_ column: Int32) -> String? {
            guard !isNull(column) else { return nil }
            // Read by byte count, not up to the first NUL: text may hold U+0000.
            guard let pointer = sqlite3_column_text(statement, column) else { return "" }
            let count = Int(sqlite3_column_bytes(statement, column))
            return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
        }

        func integer(_ column: Int32) -> Int64? {
            isNull(column) ? nil : sqlite3_column_int64(statement, column)
        }

        func real(_ column: Int32) -> Double? {
            isNull(column) ? nil : sqlite3_column_double(statement, column)
        }

        func date(_ column: Int32) -> Date? {
            real(column).map(Date.init(timeIntervalSinceReferenceDate:))
        }

        func blob(_ column: Int32) -> Data? {
            guard !isNull(column) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let pointer = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: pointer, count: count)
        }
    }

    /// A thin wrapper over one SQLite connection from the system library. It is the only place
    /// in the module that calls the SQLite C interface.
    final class Connection {
        private let handle: OpaquePointer

        /// Opens an existing file for reading and writing. It never creates one: `Store` creates
        /// the file itself so that it starts private to the owner.
        init(path: String) throws {
            var opened: OpaquePointer?
            let code = sqlite3_open_v2(path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
            guard code == SQLITE_OK, let opened else {
                let reason = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
                sqlite3_close_v2(opened)
                throw StoreError.cannotOpen(path: path, reason: reason)
            }
            handle = opened
            sqlite3_extended_result_codes(handle, 1)
            sqlite3_busy_timeout(handle, 5000)
        }

        deinit {
            sqlite3_close_v2(handle)
        }

        var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }
        var changes: Int { Int(sqlite3_changes(handle)) }

        private func failure() -> StoreError {
            .sqlite(code: sqlite3_extended_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
        }

        /// Runs one or more statements that take no parameters and return nothing.
        func execute(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
        }

        /// Runs one statement and maps each row it returns.
        func query<T>(_ sql: String, _ bindings: [Value] = [], _ read: (Row) throws -> T) throws -> [T] {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
                throw failure()
            }
            defer { sqlite3_finalize(statement) }

            // SQLite copies the bytes before the bind call returns.
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in bindings.enumerated() {
                let index = Int32(offset + 1)
                let code: Int32
                switch value {
                case .null:
                    code = sqlite3_bind_null(statement, index)
                case let .integer(number):
                    code = sqlite3_bind_int64(statement, index, number)
                case let .real(number):
                    // SQLite stores NaN as NULL, so it would not read back as written.
                    guard !number.isNaN else {
                        throw StoreError.invalidValue(reason: "a number or date that is not a number (NaN)")
                    }
                    code = sqlite3_bind_double(statement, index, number)
                case let .text(string):
                    // The explicit byte length keeps a string that holds U+0000 whole; a length
                    // of -1 would stop at the first NUL.
                    var utf8 = string
                    code = utf8.withUTF8 { bytes in
                        // An empty buffer may have no base address, which SQLite would bind as NULL.
                        guard let base = bytes.baseAddress, !bytes.isEmpty else {
                            return sqlite3_bind_text(statement, index, "", 0, transient)
                        }
                        return base.withMemoryRebound(to: CChar.self, capacity: bytes.count) {
                            sqlite3_bind_text64(
                                statement, index, $0, sqlite3_uint64(bytes.count), transient, UInt8(SQLITE_UTF8))
                        }
                    }
                case let .blob(data):
                    // An empty Data has no base address, which SQLite would bind as NULL.
                    code = data.isEmpty
                        ? sqlite3_bind_zeroblob(statement, index, 0)
                        // The 64-bit call lets SQLite refuse a blob over its size limit instead of
                        // the length conversion trapping.
                        : data.withUnsafeBytes {
                            sqlite3_bind_blob64(statement, index, $0.baseAddress, sqlite3_uint64($0.count), transient)
                        }
                }
                guard code == SQLITE_OK else { throw failure() }
            }

            var rows: [T] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: rows.append(try read(Row(statement: statement)))
                case SQLITE_DONE: return rows
                default: throw failure()
                }
            }
        }

        /// Runs one statement that returns no rows.
        func run(_ sql: String, _ bindings: [Value] = []) throws {
            _ = try query(sql, bindings) { _ in () }
        }

        /// Runs `body` in a transaction and rolls back if it throws. A writing transaction takes
        /// the write lock at once; a read-only one gives `body` a single consistent view.
        func transaction<T>(readOnly: Bool = false, _ body: () throws -> T) throws -> T {
            try execute(readOnly ? "BEGIN DEFERRED" : "BEGIN IMMEDIATE")
            do {
                let result = try body()
                try execute("COMMIT")
                return result
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }
}
