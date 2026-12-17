import Foundation
import Testing
@testable import SendermarkCore

// Every test opens a database in a directory of its own under the system temporary
// directory and removes it afterwards. No test opens `State.defaultDatabaseURL` or touches
// `~/Library/Application Support/Sendermark/`.

/// Runs `body` with a fresh directory that is removed afterwards.
private func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("sendermark-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try body(directory)
}

private func permissions(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

/// The column names of a table, in declaration order, read with a second connection.
private func columns(of table: String, in url: URL) throws -> [String] {
    try State.Connection(path: url.path).query("SELECT name FROM pragma_table_info(?)", [.text(table)]) {
        $0.text(0) ?? ""
    }
}

private func userVersion(_ url: URL) throws -> Int64 {
    try State.Connection(path: url.path).query("PRAGMA user_version") { $0.integer(0) ?? -1 }.first ?? -1
}

private let aTime = Date(timeIntervalSince1970: 1_766_000_000.123456)

@Suite("State store")
struct StateStoreTests {
    // MARK: Opening and the schema

    @Test("opening a missing file creates a private database at the current schema version")
    func createsPrivateDatabase() throws {
        try withTemporaryDirectory { directory in
            let folder = directory.appendingPathComponent("Sendermark", isDirectory: true)
            let url = folder.appendingPathComponent("state.sqlite")
            let store = try State.Store(at: url)

            #expect(store.url == url)
            #expect(store.schemaVersion == State.Schema.currentVersion)
            #expect(try userVersion(url) == Int64(State.Schema.currentVersion))
            #expect(try permissions(folder) == 0o700)
            #expect(try permissions(url) == 0o600)
            // Nothing is left beside the database from creating it.
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["state.sqlite"])
        }
    }

    @Test("the five tables have the key fields the Data model lists, and no others")
    func schemaMatchesDataModel() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            _ = try State.Store(at: url)

            let tables = try State.Connection(path: url.path).query(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            ) { $0.text(0) ?? "" }
            #expect(tables == ["company", "journal", "logo", "proposal", "sender"])

            #expect(try columns(of: "company", in: url) == [
                "contact_identifier", "organization_name", "domain", "resolution_source", "confirmed_at",
            ])
            #expect(try columns(of: "logo", in: url) == [
                "contact_identifier", "brand_id", "etag", "pending_image_hash", "displayed_at", "approved_hash",
                "approved_at", "written_hash", "written_at", "last_checked", "status",
            ])
            #expect(try columns(of: "sender", in: url) == [
                "canonical_handle", "raw_handle", "region", "service", "type", "first_seen", "last_seen",
                "message_count", "status",
            ])
            #expect(try columns(of: "proposal", in: url) == [
                "id", "canonical_handle", "proposed_domain", "signals", "confidence", "decision", "decided_at",
                "destination_contact_identifier", "destination_name", "destination_domain", "evidence_hash",
            ])
            #expect(try columns(of: "journal", in: url) == [
                "sequence", "run_id", "change_id", "contact_identifier", "operation", "state", "before_state",
                "intended_after_hash", "readback_hash", "timestamp",
            ])
        }
    }

    @Test("the status values are the ones the Data model names")
    func statusValues() {
        #expect(State.Logo.Status.allCases.map(\.rawValue) == [
            "current", "missing", "manual", "needs_a_look", "pending", "awaiting_review",
        ])
        #expect(State.Sender.Status.allCases.map(\.rawValue) == [
            "confirmed", "proposed", "rejected", "shared", "suspicious", "unattributed", "ambiguous",
        ])
        #expect(State.Sender.Kind.allCases.map(\.rawValue) == ["short_code", "toll_free", "long_code", "other"])
        #expect(State.JournalEntry.State.allCases.map(\.rawValue) == [
            "prepared", "applied", "failed", "not_applied", "needs_attention",
        ])
    }

    @Test("the default location is state.sqlite in Application Support/Sendermark")
    func defaultLocation() {
        #expect(State.defaultDatabaseURL.path.hasSuffix("/Library/Application Support/Sendermark/state.sqlite"))
    }

    // MARK: Reads and writes

    @Test("company rows are written, read, replaced and kept across a reopen")
    func company() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            let bare = State.Company(contactIdentifier: "B-2", organizationName: "Bare")
            var full = State.Company(
                contactIdentifier: "A-1:ABPerson", organizationName: "Vanguard", domain: "vanguard.com",
                resolutionSource: "card url", confirmedAt: aTime)
            do {
                let store = try State.Store(at: url)
                #expect(try store.companies().isEmpty)
                #expect(try store.company(contactIdentifier: "A-1:ABPerson") == nil)
                try store.save(full)
                try store.save(bare)
                #expect(try store.company(contactIdentifier: "A-1:ABPerson") == full)
                #expect(try store.companies() == [full, bare])

                full.domain = nil
                full.organizationName = "The Vanguard Group"
                try store.save(full)
                #expect(try store.companies() == [full, bare])
            }
            #expect(try State.Store(at: url).companies() == [full, bare])
        }
    }

    @Test("text is stored whole: empty strings, non-ASCII text and embedded NUL characters")
    func textIsLossless() throws {
        try withTemporaryDirectory { directory in
            let store = try State.Store(at: directory.appendingPathComponent("state.sqlite"))
            let withNUL = State.Company(
                contactIdentifier: "A\u{0}1", organizationName: "Before\u{0}After", domain: "", resolutionSource: "é—🏦")
            // Differs from the first key only after the NUL, so it must be a second row.
            let sibling = State.Company(contactIdentifier: "A\u{0}2", organizationName: "")
            try store.save(withNUL)
            try store.save(sibling)
            #expect(try store.company(contactIdentifier: "A\u{0}1") == withNUL)
            #expect(try store.company(contactIdentifier: "A\u{0}2") == sibling)
            #expect(try store.company(contactIdentifier: "A") == nil)
            #expect(try store.companies().count == 2)
        }
    }

    @Test("logo rows round-trip with every status", arguments: State.Logo.Status.allCases)
    func logo(status: State.Logo.Status) throws {
        try withTemporaryDirectory { directory in
            let store = try State.Store(at: directory.appendingPathComponent("state.sqlite"))
            var logo = State.Logo(
                contactIdentifier: "A-1", brandID: "brand_123", etag: "\"abc\"", pendingImageHash: "p-hash",
                displayedAt: aTime, approvedHash: "a-hash", approvedAt: aTime.addingTimeInterval(1),
                writtenHash: "w-hash", writtenAt: aTime.addingTimeInterval(2),
                lastChecked: aTime.addingTimeInterval(3), status: status)
            try store.save(logo)
            #expect(try store.logo(contactIdentifier: "A-1") == logo)

            // Replacing clears the fields that are now nil.
            logo = State.Logo(contactIdentifier: "A-1", status: status)
            try store.save(logo)
            #expect(try store.logos() == [logo])
            #expect(try store.logo(contactIdentifier: "missing") == nil)
        }
    }

    @Test("sender rows round-trip with every type and status")
    func sender() throws {
        try withTemporaryDirectory { directory in
            let store = try State.Store(at: directory.appendingPathComponent("state.sqlite"))
            var expected: [State.Sender] = []
            for (index, kind) in State.Sender.Kind.allCases.enumerated() {
                for status in State.Sender.Status.allCases {
                    let sender = State.Sender(
                        canonicalHandle: "\(index)-\(status.rawValue)", rawHandle: " 262-966 ", region: "us",
                        service: "SMS", kind: kind, firstSeen: aTime, lastSeen: aTime.addingTimeInterval(86_400),
                        messageCount: 12, status: status)
                    try store.save(sender)
                    expected.append(sender)
                }
            }
            #expect(try store.senders() == expected.sorted { $0.canonicalHandle < $1.canonicalHandle })

            var first = expected[0]
            first.messageCount = 13
            first.region = nil
            first.status = .shared
            try store.save(first)
            #expect(try store.sender(canonicalHandle: first.canonicalHandle) == first)
            #expect(try store.senders().count == expected.count)

            first.messageCount = -1
            #expect(throws: State.StoreError.self) { try store.save(first) }
        }
    }

    @Test("proposals are inserted with an ID, updated, and listed by sender")
    func proposal() throws {
        try withTemporaryDirectory { directory in
            let store = try State.Store(at: directory.appendingPathComponent("state.sqlite"))
            let pending = State.Proposal(
                canonicalHandle: "262966:us", proposedDomain: "vanguard.com",
                signalsJSON: #"{"linkDomains":["vanguard.com"],"prefix":"Vanguard Msg:"}"#, confidence: 0.75)

            var first = try store.insert(pending)
            let second = try store.insert(pending)
            let other = try store.insert(
                State.Proposal(canonicalHandle: "+18005550100", proposedDomain: "chase.com", signalsJSON: "[]"))
            #expect(first.id != nil && second.id != nil && first.id != second.id)
            #expect(try store.proposals() == [first, second, other])
            #expect(try store.proposals(canonicalHandle: "262966:us") == [first, second])

            first.decision = "approve"
            first.decidedAt = aTime
            first.destinationContactIdentifier = "A-1"
            first.destinationName = "Vanguard"
            first.destinationDomain = "vanguard.com"
            first.evidenceHash = "e-hash"
            try store.update(first)
            #expect(try store.proposal(id: try #require(first.id)) == first)
            #expect(try store.proposal(id: try #require(second.id)) == second)

            #expect(throws: State.StoreError.unknownProposal(id: nil)) { try store.update(pending) }
            var missing = pending
            missing.id = 9_999
            #expect(throws: State.StoreError.unknownProposal(id: 9_999)) { try store.update(missing) }

            var invalid = pending
            invalid.signalsJSON = "not json"
            #expect(throws: State.StoreError.self) { try store.insert(invalid) }
            #expect(try store.proposals().count == 3)
        }
    }

    @Test("journal rows are appended, moved between states, and never replaced")
    func journal() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            let priorImage = Data((0..<2_048).map { UInt8(truncatingIfNeeded: $0) })
            let first = State.JournalEntry(
                runID: "run-2", changeID: "change-b", contactIdentifier: "A-1", operation: "set photo",
                state: .prepared, beforeState: priorImage, intendedAfterHash: "after-hash", timestamp: aTime)
            let second = State.JournalEntry(
                runID: "run-2", changeID: "change-a", contactIdentifier: "A-2", operation: "add number",
                state: .prepared, beforeState: Data(), timestamp: aTime.addingTimeInterval(1))
            let earlierRun = State.JournalEntry(
                runID: "run-1", changeID: "change-c", contactIdentifier: "A-1", operation: "set url",
                state: .failed, beforeState: Data([0]), intendedAfterHash: "h", readbackHash: "r", timestamp: aTime)

            var applied = first
            do {
                let store = try State.Store(at: url)
                try store.append(first)
                try store.append(second)
                try store.append(earlierRun)

                // Order is the order journaled, not the order of the IDs.
                #expect(try store.journalEntries(runID: "run-2") == [first, second])
                #expect(try store.journalEntries() == [first, second, earlierRun])
                #expect(try store.journalEntries(state: .prepared) == [first, second])
                #expect(try store.journalEntry(changeID: "change-a") == second)
                #expect(try store.journalEntry(changeID: "nope") == nil)

                var clash = second
                clash.changeID = "change-b"
                #expect(throws: State.StoreError.duplicateChange(changeID: "change-b")) { try store.append(clash) }
                #expect(try store.journalEntry(changeID: "change-b") == first)

                applied.state = .applied
                applied.readbackHash = "readback-hash"
                try store.setJournalState(changeID: "change-b", to: .applied, readbackHash: "readback-hash")
                #expect(try store.journalEntry(changeID: "change-b") == applied)
                #expect(try store.journalEntries(state: .prepared) == [second])

                for state in State.JournalEntry.State.allCases {
                    try store.setJournalState(changeID: "change-a", to: state, readbackHash: nil)
                    #expect(try store.journalEntry(changeID: "change-a")?.state == state)
                }
                #expect(throws: State.StoreError.unknownChange(changeID: "nope")) {
                    try store.setJournalState(changeID: "nope", to: .applied, readbackHash: nil)
                }
            }
            // The before-state, including a large image, survives a reopen byte for byte.
            #expect(try State.Store(at: url).journalEntry(changeID: "change-b") == applied)
        }
    }

    // MARK: Migration

    @Test("an empty file is migrated to the current version")
    func migratesEmptyFile() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            #expect(FileManager.default.createFile(atPath: url.path, contents: Data()))
            let store = try State.Store(at: url)
            #expect(store.schemaVersion == State.Schema.currentVersion)
            try store.save(State.Company(contactIdentifier: "A-1", organizationName: "Chase"))
            #expect(try store.companies().count == 1)
        }
    }

    @Test("a database from an older schema version is migrated and keeps its rows")
    func migratesOlderVersion() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            let company = State.Company(contactIdentifier: "A-1", organizationName: "Chase", domain: "chase.com")
            do {
                let store = try State.Store(at: url)
                try store.save(company)
            }

            let later = State.Schema.migrations + [
                "CREATE TABLE added_later (value TEXT NOT NULL) STRICT; INSERT INTO added_later VALUES ('x');",
                "ALTER TABLE added_later ADD COLUMN second TEXT;",
            ]
            let store = try State.Store(at: url, migrations: later)
            #expect(store.schemaVersion == later.count)
            #expect(try userVersion(url) == Int64(later.count))
            #expect(try store.companies() == [company])
            #expect(try columns(of: "added_later", in: url) == ["value", "second"])

            // Opening again applies nothing twice.
            _ = try State.Store(at: url, migrations: later)
            let rows = try State.Connection(path: url.path).query("SELECT count(*) FROM added_later") {
                $0.integer(0) ?? -1
            }
            #expect(rows == [1])
        }
    }

    @Test("a migration that fails is rolled back and the data is kept")
    func failedMigrationRollsBack() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            let company = State.Company(contactIdentifier: "A-1", organizationName: "Chase")
            do {
                let store = try State.Store(at: url)
                try store.save(company)
            }

            let broken = State.Schema.migrations + ["DROP TABLE company; CREATE TABLE logo (again TEXT);"]
            #expect {
                _ = try State.Store(at: url, migrations: broken)
            } throws: { error in
                guard case let State.StoreError.migrationFailed(from, to, _) = error else { return false }
                return from == State.Schema.currentVersion && to == State.Schema.currentVersion + 1
            }
            #expect(try userVersion(url) == Int64(State.Schema.currentVersion))
            #expect(try State.Store(at: url).companies() == [company])
        }
    }

    @Test("a database from a newer schema version is refused with a clear error and left unchanged")
    func refusesNewerVersion() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            let newer = State.Schema.migrations + ["CREATE TABLE from_the_future (value TEXT) STRICT;"]
            _ = try State.Store(at: url, migrations: newer)
            let before = try Data(contentsOf: url)

            let expected = State.StoreError.newerSchema(found: newer.count, supported: State.Schema.currentVersion)
            #expect(throws: expected) { _ = try State.Store(at: url) }
            #expect(expected.description.contains("Update Sendermark"))
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test("a file that is not a Sendermark database is refused and left unchanged")
    func refusesForeignFiles() throws {
        try withTemporaryDirectory { directory in
            // Not a database at all.
            let text = directory.appendingPathComponent("notes.sqlite")
            let words = Data(String(repeating: "This is not a database. ", count: 100).utf8)
            try words.write(to: text)
            #expect(throws: State.StoreError.notASendermarkDatabase(path: text.path)) {
                _ = try State.Store(at: text)
            }
            #expect(try Data(contentsOf: text) == words)

            // A SQLite database that belongs to something else.
            let foreign = directory.appendingPathComponent("other.sqlite")
            #expect(FileManager.default.createFile(atPath: foreign.path, contents: Data()))
            try State.Connection(path: foreign.path).execute("CREATE TABLE company (name TEXT); INSERT INTO company VALUES ('x');")
            let before = try Data(contentsOf: foreign)
            #expect(throws: State.StoreError.notASendermarkDatabase(path: foreign.path)) {
                _ = try State.Store(at: foreign)
            }
            #expect(try Data(contentsOf: foreign) == before)
        }
    }

    @Test("a database that carries another application's ID is refused and left unchanged")
    func refusesAnotherApplicationsDatabase() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("other.sqlite")
            #expect(FileManager.default.createFile(atPath: url.path, contents: Data()))
            do {
                let raw = try State.Connection(path: url.path)
                // Sendermark's own table names and a plausible version, under another ID.
                try raw.execute(State.Schema.migrations[0])
                try raw.execute("PRAGMA application_id = 12345; PRAGMA user_version = 1;")
            }
            let before = try Data(contentsOf: url)
            #expect(throws: State.StoreError.notASendermarkDatabase(path: url.path)) {
                _ = try State.Store(at: url)
            }
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test("a negative schema version is an error, not a crash")
    func refusesNegativeVersion() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            _ = try State.Store(at: url)
            try State.Connection(path: url.path).execute("PRAGMA user_version = -1")
            #expect(throws: State.StoreError.unreadableValue(table: "database", column: "user_version", value: "-1")) {
                _ = try State.Store(at: url)
            }
        }
    }

    @Test("a value SQLite would change is refused and nothing is written")
    func refusesValuesThatWouldNotRoundTrip() throws {
        try withTemporaryDirectory { directory in
            let store = try State.Store(at: directory.appendingPathComponent("state.sqlite"))
            var proposal = State.Proposal(canonicalHandle: "262966:us", proposedDomain: "vanguard.com", signalsJSON: "[]")

            proposal.confidence = .nan
            #expect(throws: State.StoreError.self) { try store.insert(proposal) }
            proposal.confidence = nil
            proposal.decidedAt = Date(timeIntervalSinceReferenceDate: .nan)
            #expect(throws: State.StoreError.self) { try store.insert(proposal) }
            proposal.decidedAt = nil
            // Valid JSON up to the NUL, not valid as a whole.
            proposal.signalsJSON = "[]\u{0}junk"
            #expect(throws: State.StoreError.self) { try store.insert(proposal) }
            #expect(try store.proposals().isEmpty)

            proposal.signalsJSON = "[]"
            proposal.confidence = .infinity
            let stored = try store.insert(proposal)
            #expect(try store.proposal(id: try #require(stored.id)) == stored)

            // Change IDs that differ only after a NUL are two changes.
            let entry = State.JournalEntry(
                runID: "run", changeID: "A", contactIdentifier: "A-1", operation: "set photo", state: .prepared,
                beforeState: Data(), timestamp: aTime)
            var second = entry
            second.changeID = "A\u{0}B"
            try store.append(entry)
            try store.append(second)
            #expect(try store.journalEntries() == [entry, second])
        }
    }

    @Test("a stored status this version does not know is an error, not a skipped row")
    func unknownStoredValue() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("state.sqlite")
            let store = try State.Store(at: url)
            try store.save(State.Logo(contactIdentifier: "A-1", status: .current))

            // Rewrite the table without its CHECK, as a later schema with a new status would.
            let raw = try State.Connection(path: url.path)
            try raw.execute(
                """
                CREATE TABLE logo_copy AS SELECT * FROM logo;
                DROP TABLE logo;
                ALTER TABLE logo_copy RENAME TO logo;
                UPDATE logo SET status = 'retired';
                """)
            #expect(throws: State.StoreError.unreadableValue(table: "logo", column: "status", value: "retired")) {
                _ = try store.logos()
            }
        }
    }
}
