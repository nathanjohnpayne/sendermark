import Foundation

/// Sendermark's own SQLite state: resolutions, proposals and the journal (PRD § Architecture).
///
/// The store is `State.Store` (`State/Store.swift`). It holds the five tables of PRD § Data
/// model (`State/Schema.swift`), read and written through the record types in
/// `State/Records.swift`. This module decides only how rows are kept; what writes each table
/// belongs to the issue that owns that behaviour (#15, Out of scope).
///
/// Secrets are never kept here: the Logo.dev keys and the Twilio credentials live in the
/// Keychain (PRD § Architecture, Secrets), and no table has a column for one.
public enum State {
    /// Where the state database lives when no other location is given:
    /// `~/Library/Application Support/Sendermark/state.sqlite` (PRD § Architecture, State).
    ///
    /// Computing this URL touches nothing on disk. Tests never open it; they pass a file in a
    /// temporary directory to `Store.init(at:)` instead.
    public static var defaultDatabaseURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sendermark", isDirectory: true)
            .appendingPathComponent("state.sqlite", isDirectory: false)
    }

    /// Why the store could not be opened, read or written.
    public enum StoreError: Error, Equatable, CustomStringConvertible {
        /// The file or its directory could not be created or opened.
        case cannotOpen(path: String, reason: String)
        /// The file exists and holds data, but it is not a Sendermark state database. It is left
        /// untouched.
        case notASendermarkDatabase(path: String)
        /// The database was written by a newer Sendermark than this one. It is left untouched.
        case newerSchema(found: Int, supported: Int)
        /// A migration failed and was rolled back; the database is still at version `from`.
        case migrationFailed(from: Int, to: Int, reason: String)
        /// A journal row with this change ID already exists. The existing row is kept.
        case duplicateChange(changeID: String)
        /// No journal row has this change ID.
        case unknownChange(changeID: String)
        /// No proposal has this ID, or the proposal passed for update has none.
        case unknownProposal(id: Int64?)
        /// A stored value is not one this version understands. The row is not skipped.
        case unreadableValue(table: String, column: String, value: String)
        /// A value given to the store cannot be stored without changing it. Nothing was written.
        case invalidValue(reason: String)
        /// Any other SQLite failure, with SQLite's extended result code and message.
        case sqlite(code: Int32, message: String)

        public var description: String {
            switch self {
            case let .cannotOpen(path, reason):
                "Cannot open the state database at \(path): \(reason)"
            case let .notASendermarkDatabase(path):
                "The file at \(path) is not a Sendermark state database. It was not changed."
            case let .newerSchema(found, supported):
                "The state database has schema version \(found), but this version of Sendermark "
                    + "supports up to \(supported). Update Sendermark. The database was not changed."
            case let .migrationFailed(from, to, reason):
                "Migrating the state database from schema version \(from) to \(to) failed and was "
                    + "rolled back: \(reason)"
            case let .duplicateChange(changeID):
                "The journal already has a change with ID \(changeID)."
            case let .unknownChange(changeID):
                "The journal has no change with ID \(changeID)."
            case let .unknownProposal(id):
                "There is no proposal with ID \(id.map(String.init) ?? "(none)")."
            case let .unreadableValue(table, column, value):
                "The state database holds an unknown value \"\(value)\" in \(table).\(column)."
            case let .invalidValue(reason):
                "The value cannot be stored: \(reason)"
            case let .sqlite(code, message):
                "SQLite error \(code): \(message)"
            }
        }
    }
}
