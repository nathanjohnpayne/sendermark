import Foundation
import SQLite3

extension State {
    /// The state database: opens or creates it, brings it to the current schema version, and
    /// reads and writes each table through its record type.
    ///
    /// A store is one SQLite connection. It is not shared across threads by this type; the one
    /// writer rule across processes is the writer lock's (#65), not the store's.
    public final class Store {
        /// The file this store reads and writes.
        public let url: URL
        /// The schema version of the open database. After `init` it is always the version this
        /// build supports.
        public let schemaVersion: Int

        private let connection: Connection

        /// Opens the state database at `url`, creating the file and its directory if they do not
        /// exist, and migrates an older database to the current schema.
        ///
        /// The location is always given by the caller: pass `State.defaultDatabaseURL` for the
        /// real store, and a file in a temporary directory in tests.
        ///
        /// A file that is not a Sendermark state database, or one written by a newer version, is
        /// refused with an error and left unchanged. A migration that fails is rolled back.
        public convenience init(at url: URL) throws {
            try self.init(at: url, migrations: Schema.migrations)
        }

        /// `migrations` is a parameter so that tests can exercise versions that do not exist yet.
        init(at url: URL, migrations: [String]) throws {
            self.url = url
            let path = url.path
            try Self.createPrivateFileIfMissing(at: url)
            try Self.refuseForeignFile(at: url)
            let connection = try Connection(path: path)

            // Admit the file: it must be empty or a Sendermark database no newer than this
            // build. The three values are read in one transaction so that they describe one
            // moment, even while another process is creating the schema.
            let version: Int
            do {
                version = try connection.transaction(readOnly: true) {
                    try Self.admit(connection, path: path, supported: migrations.count)
                }
            } catch let StoreError.sqlite(code, _) where code & 0xFF == SQLITE_NOTADB {
                throw StoreError.notASendermarkDatabase(path: path)
            }

            // One transaction per step: a failure leaves the database at the last version that
            // fully applied, with every row it had.
            for target in stride(from: version + 1, through: migrations.count, by: 1) {
                do {
                    try connection.transaction {
                        // Admit the file again now that this process holds the write lock. Another
                        // process may have migrated it since the read above, in which case this
                        // step is already done; or written its own tables, in which case the
                        // file is refused before anything is added to it.
                        let current = try Self.admit(connection, path: path, supported: migrations.count)
                        guard current == target - 1 else { return }
                        try connection.execute(migrations[target - 1])
                        if target == 1 {
                            try connection.execute("PRAGMA application_id = \(Schema.applicationID)")
                        }
                        try connection.execute("PRAGMA user_version = \(target)")
                    }
                } catch let StoreError.sqlite(_, message) {
                    throw StoreError.migrationFailed(from: target - 1, to: target, reason: message)
                }
            }
            let reached = Int(try Self.scalar(connection, "PRAGMA user_version"))
            guard reached == migrations.count else {
                throw StoreError.newerSchema(found: reached, supported: migrations.count)
            }
            self.connection = connection
            schemaVersion = migrations.count
        }

        /// Creates the directory (mode 0700) and an empty database file (mode 0600) when the file
        /// is missing, so that the store is never readable by another account, even briefly
        /// (PRD § Architecture, Privacy lifecycle). An existing file or directory is not changed.
        private static func createPrivateFileIfMissing(at url: URL) throws {
            let path = url.path
            guard !FileManager.default.fileExists(atPath: path) else { return }
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw StoreError.cannotOpen(path: path, reason: error.localizedDescription)
            }
            let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if descriptor >= 0 {
                close(descriptor)
            } else if errno != EEXIST {
                throw StoreError.cannotOpen(path: path, reason: String(cString: strerror(errno)))
            }
        }

        /// Refuses, without opening it in SQLite, a file that is plainly not Sendermark's: one
        /// that is not a SQLite database, or one that carries another application's ID. Opening
        /// such a file for writing could replay an interrupted transaction of its owner's, which
        /// would change a file this store then refuses.
        ///
        /// An empty file passes, and so does a database with no application ID: `admit` decides
        /// about those from inside SQLite.
        private static func refuseForeignFile(at url: URL) throws {
            let path = url.path
            let header: Data
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                header = try handle.read(upToCount: 100) ?? Data()
            } catch {
                throw StoreError.cannotOpen(path: path, reason: error.localizedDescription)
            }
            guard !header.isEmpty else { return }
            guard header.count == 100, header.prefix(16) == Data("SQLite format 3\u{0}".utf8) else {
                throw StoreError.notASendermarkDatabase(path: path)
            }
            // The application ID is a big-endian 32-bit integer at offset 68 of the header.
            let applicationID = header[68..<72].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard applicationID == 0 || applicationID == UInt32(bitPattern: Schema.applicationID) else {
                throw StoreError.notASendermarkDatabase(path: path)
            }
        }

        /// Reads the file's identity and schema version and returns the version, or throws if
        /// this build must not use the file. Call it inside a transaction.
        private static func admit(_ connection: Connection, path: String, supported: Int) throws -> Int {
            let applicationID = try scalar(connection, "PRAGMA application_id")
            let version = try scalar(connection, "PRAGMA user_version")
            let objects = try scalar(connection, "SELECT count(*) FROM sqlite_master")

            let isEmpty = applicationID == 0 && version == 0 && objects == 0
            guard isEmpty || applicationID == Int64(Schema.applicationID) else {
                throw StoreError.notASendermarkDatabase(path: path)
            }
            guard version >= 0 else {
                throw StoreError.unreadableValue(table: "database", column: "user_version", value: "\(version)")
            }
            guard version <= supported else {
                throw StoreError.newerSchema(found: Int(version), supported: supported)
            }
            return Int(version)
        }

        private static func scalar(_ connection: Connection, _ sql: String) throws -> Int64 {
            try connection.query(sql) { $0.integer(0) ?? 0 }.first ?? 0
        }

        private static func unreadable(_ table: String, _ column: String, _ value: String?) -> StoreError {
            .unreadableValue(table: table, column: column, value: value ?? "NULL")
        }
    }
}

// MARK: - company

extension State.Store {
    private static let companyColumns = "contact_identifier, organization_name, domain, resolution_source, confirmed_at"

    /// Inserts the company, or replaces the row with the same contact identifier.
    public func save(_ company: State.Company) throws {
        try connection.run(
            """
            INSERT INTO company (\(Self.companyColumns)) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (contact_identifier) DO UPDATE SET
                organization_name = excluded.organization_name,
                domain = excluded.domain,
                resolution_source = excluded.resolution_source,
                confirmed_at = excluded.confirmed_at
            """,
            [
                .text(company.contactIdentifier), .text(company.organizationName), .text(company.domain),
                .text(company.resolutionSource), .date(company.confirmedAt),
            ]
        )
    }

    public func company(contactIdentifier: String) throws -> State.Company? {
        try connection.query(
            "SELECT \(Self.companyColumns) FROM company WHERE contact_identifier = ?",
            [.text(contactIdentifier)],
            Self.readCompany
        ).first
    }

    /// Every company, ordered by contact identifier.
    public func companies() throws -> [State.Company] {
        try connection.query(
            "SELECT \(Self.companyColumns) FROM company ORDER BY contact_identifier", [], Self.readCompany)
    }

    private static func readCompany(_ row: State.Row) -> State.Company {
        State.Company(
            contactIdentifier: row.text(0) ?? "",
            organizationName: row.text(1) ?? "",
            domain: row.text(2),
            resolutionSource: row.text(3),
            confirmedAt: row.date(4)
        )
    }
}

// MARK: - logo

extension State.Store {
    private static let logoColumns = """
        contact_identifier, brand_id, etag, pending_image_hash, displayed_at, approved_hash, approved_at, \
        written_hash, written_at, last_checked, status
        """

    /// Inserts the logo row, or replaces the row with the same contact identifier.
    public func save(_ logo: State.Logo) throws {
        try connection.run(
            """
            INSERT INTO logo (\(Self.logoColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (contact_identifier) DO UPDATE SET
                brand_id = excluded.brand_id,
                etag = excluded.etag,
                pending_image_hash = excluded.pending_image_hash,
                displayed_at = excluded.displayed_at,
                approved_hash = excluded.approved_hash,
                approved_at = excluded.approved_at,
                written_hash = excluded.written_hash,
                written_at = excluded.written_at,
                last_checked = excluded.last_checked,
                status = excluded.status
            """,
            [
                .text(logo.contactIdentifier), .text(logo.brandID), .text(logo.etag),
                .text(logo.pendingImageHash), .date(logo.displayedAt), .text(logo.approvedHash),
                .date(logo.approvedAt), .text(logo.writtenHash), .date(logo.writtenAt),
                .date(logo.lastChecked), .text(logo.status.rawValue),
            ]
        )
    }

    public func logo(contactIdentifier: String) throws -> State.Logo? {
        try connection.query(
            "SELECT \(Self.logoColumns) FROM logo WHERE contact_identifier = ?",
            [.text(contactIdentifier)],
            Self.readLogo
        ).first
    }

    /// Every logo row, ordered by contact identifier.
    public func logos() throws -> [State.Logo] {
        try connection.query("SELECT \(Self.logoColumns) FROM logo ORDER BY contact_identifier", [], Self.readLogo)
    }

    private static func readLogo(_ row: State.Row) throws -> State.Logo {
        guard let status = row.text(10).flatMap(State.Logo.Status.init(rawValue:)) else {
            throw unreadable("logo", "status", row.text(10))
        }
        return State.Logo(
            contactIdentifier: row.text(0) ?? "",
            brandID: row.text(1),
            etag: row.text(2),
            pendingImageHash: row.text(3),
            displayedAt: row.date(4),
            approvedHash: row.text(5),
            approvedAt: row.date(6),
            writtenHash: row.text(7),
            writtenAt: row.date(8),
            lastChecked: row.date(9),
            status: status
        )
    }
}

// MARK: - sender

extension State.Store {
    private static let senderColumns =
        "canonical_handle, raw_handle, region, service, type, first_seen, last_seen, message_count, status"

    /// Inserts the sender, or replaces the row with the same canonical handle.
    public func save(_ sender: State.Sender) throws {
        try connection.run(
            """
            INSERT INTO sender (\(Self.senderColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (canonical_handle) DO UPDATE SET
                raw_handle = excluded.raw_handle,
                region = excluded.region,
                service = excluded.service,
                type = excluded.type,
                first_seen = excluded.first_seen,
                last_seen = excluded.last_seen,
                message_count = excluded.message_count,
                status = excluded.status
            """,
            [
                .text(sender.canonicalHandle), .text(sender.rawHandle), .text(sender.region),
                .text(sender.service), .text(sender.kind.rawValue), .date(sender.firstSeen),
                .date(sender.lastSeen), .integer(Int64(sender.messageCount)), .text(sender.status.rawValue),
            ]
        )
    }

    public func sender(canonicalHandle: String) throws -> State.Sender? {
        try connection.query(
            "SELECT \(Self.senderColumns) FROM sender WHERE canonical_handle = ?",
            [.text(canonicalHandle)],
            Self.readSender
        ).first
    }

    /// Every sender, ordered by canonical handle.
    public func senders() throws -> [State.Sender] {
        try connection.query("SELECT \(Self.senderColumns) FROM sender ORDER BY canonical_handle", [], Self.readSender)
    }

    private static func readSender(_ row: State.Row) throws -> State.Sender {
        guard let kind = row.text(4).flatMap(State.Sender.Kind.init(rawValue:)) else {
            throw unreadable("sender", "type", row.text(4))
        }
        guard let status = row.text(8).flatMap(State.Sender.Status.init(rawValue:)) else {
            throw unreadable("sender", "status", row.text(8))
        }
        return State.Sender(
            canonicalHandle: row.text(0) ?? "",
            rawHandle: row.text(1) ?? "",
            region: row.text(2),
            service: row.text(3),
            kind: kind,
            firstSeen: row.date(5),
            lastSeen: row.date(6),
            messageCount: Int(row.integer(7) ?? 0),
            status: status
        )
    }
}

// MARK: - proposal

extension State.Store {
    private static let proposalColumns = """
        canonical_handle, proposed_domain, signals, confidence, decision, decided_at, \
        destination_contact_identifier, destination_name, destination_domain, evidence_hash
        """

    private static func bindings(_ proposal: State.Proposal) throws -> [State.Value] {
        // SQLite's JSON check stops reading at a NUL, so it would accept whatever follows one.
        guard !proposal.signalsJSON.utf8.contains(0) else {
            throw State.StoreError.invalidValue(reason: "signals JSON that contains a NUL character")
        }
        return [
            .text(proposal.canonicalHandle), .text(proposal.proposedDomain), .text(proposal.signalsJSON),
            proposal.confidence.map(State.Value.real) ?? .null, .text(proposal.decision),
            .date(proposal.decidedAt), .text(proposal.destinationContactIdentifier),
            .text(proposal.destinationName), .text(proposal.destinationDomain), .text(proposal.evidenceHash),
        ]
    }

    /// Adds a proposal and returns it with the ID the store gave it. Any `id` on the argument is
    /// ignored. A handle may have more than one proposal over time.
    public func insert(_ proposal: State.Proposal) throws -> State.Proposal {
        try connection.run(
            "INSERT INTO proposal (\(Self.proposalColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            try Self.bindings(proposal)
        )
        var stored = proposal
        stored.id = connection.lastInsertRowID
        return stored
    }

    /// Replaces every field of the proposal with this ID.
    public func update(_ proposal: State.Proposal) throws {
        guard let id = proposal.id else { throw State.StoreError.unknownProposal(id: nil) }
        try connection.run(
            """
            UPDATE proposal SET
                canonical_handle = ?, proposed_domain = ?, signals = ?, confidence = ?, decision = ?,
                decided_at = ?, destination_contact_identifier = ?, destination_name = ?,
                destination_domain = ?, evidence_hash = ?
            WHERE id = ?
            """,
            try Self.bindings(proposal) + [.integer(id)]
        )
        guard connection.changes == 1 else { throw State.StoreError.unknownProposal(id: id) }
    }

    public func proposal(id: Int64) throws -> State.Proposal? {
        try connection.query(
            "SELECT id, \(Self.proposalColumns) FROM proposal WHERE id = ?", [.integer(id)], Self.readProposal
        ).first
    }

    /// The proposals for one sender, oldest first.
    public func proposals(canonicalHandle: String) throws -> [State.Proposal] {
        try connection.query(
            "SELECT id, \(Self.proposalColumns) FROM proposal WHERE canonical_handle = ? ORDER BY id",
            [.text(canonicalHandle)],
            Self.readProposal
        )
    }

    /// Every proposal, oldest first.
    public func proposals() throws -> [State.Proposal] {
        try connection.query("SELECT id, \(Self.proposalColumns) FROM proposal ORDER BY id", [], Self.readProposal)
    }

    private static func readProposal(_ row: State.Row) -> State.Proposal {
        State.Proposal(
            id: row.integer(0),
            canonicalHandle: row.text(1) ?? "",
            proposedDomain: row.text(2) ?? "",
            signalsJSON: row.text(3) ?? "",
            confidence: row.real(4),
            decision: row.text(5),
            decidedAt: row.date(6),
            destinationContactIdentifier: row.text(7),
            destinationName: row.text(8),
            destinationDomain: row.text(9),
            evidenceHash: row.text(10)
        )
    }
}

// MARK: - journal

extension State.Store {
    private static let journalColumns = """
        run_id, change_id, contact_identifier, operation, state, before_state, intended_after_hash, \
        readback_hash, timestamp
        """

    /// Adds a journal row. A change ID that is already journaled is refused and the existing
    /// row, with its before-state, is kept: a journal row is never replaced.
    public func append(_ entry: State.JournalEntry) throws {
        do {
            try connection.run(
                "INSERT INTO journal (\(Self.journalColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                [
                    .text(entry.runID), .text(entry.changeID), .text(entry.contactIdentifier),
                    .text(entry.operation), .text(entry.state.rawValue), .blob(entry.beforeState),
                    .text(entry.intendedAfterHash), .text(entry.readbackHash), .date(entry.timestamp),
                ]
            )
        } catch let State.StoreError.sqlite(code, _) where code == SQLITE_CONSTRAINT | (8 << 8) {
            // SQLITE_CONSTRAINT_UNIQUE: only change_id is unique in this table.
            throw State.StoreError.duplicateChange(changeID: entry.changeID)
        }
    }

    /// Moves a journal row to a new state and records its readback hash. Nothing else in the
    /// row can change: the before-state and the intended after-state are fixed once journaled.
    public func setJournalState(
        changeID: String, to state: State.JournalEntry.State, readbackHash: String?
    ) throws {
        try connection.run(
            "UPDATE journal SET state = ?, readback_hash = ? WHERE change_id = ?",
            [.text(state.rawValue), .text(readbackHash), .text(changeID)]
        )
        guard connection.changes == 1 else { throw State.StoreError.unknownChange(changeID: changeID) }
    }

    public func journalEntry(changeID: String) throws -> State.JournalEntry? {
        try connection.query(
            "SELECT \(Self.journalColumns) FROM journal WHERE change_id = ?", [.text(changeID)], Self.readJournalEntry
        ).first
    }

    /// The changes of one run, in the order they were journaled.
    public func journalEntries(runID: String) throws -> [State.JournalEntry] {
        try connection.query(
            "SELECT \(Self.journalColumns) FROM journal WHERE run_id = ? ORDER BY sequence",
            [.text(runID)],
            Self.readJournalEntry
        )
    }

    /// The changes in one state, in the order they were journaled.
    public func journalEntries(state: State.JournalEntry.State) throws -> [State.JournalEntry] {
        try connection.query(
            "SELECT \(Self.journalColumns) FROM journal WHERE state = ? ORDER BY sequence",
            [.text(state.rawValue)],
            Self.readJournalEntry
        )
    }

    /// Every change, in the order it was journaled.
    public func journalEntries() throws -> [State.JournalEntry] {
        try connection.query("SELECT \(Self.journalColumns) FROM journal ORDER BY sequence", [], Self.readJournalEntry)
    }

    private static func readJournalEntry(_ row: State.Row) throws -> State.JournalEntry {
        guard let state = row.text(4).flatMap(State.JournalEntry.State.init(rawValue:)) else {
            throw unreadable("journal", "state", row.text(4))
        }
        return State.JournalEntry(
            runID: row.text(0) ?? "",
            changeID: row.text(1) ?? "",
            contactIdentifier: row.text(2) ?? "",
            operation: row.text(3) ?? "",
            state: state,
            beforeState: row.blob(5) ?? Data(),
            intendedAfterHash: row.text(6),
            readbackHash: row.text(7),
            timestamp: row.date(8) ?? Date(timeIntervalSinceReferenceDate: 0)
        )
    }
}
