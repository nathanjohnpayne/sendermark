extension State {
    /// The schema of the state database and how it changes between versions.
    ///
    /// The version is SQLite's `user_version`. `migrations[n]` takes a database from version `n`
    /// to version `n + 1`, so an empty file is version 0 and the first migration creates the
    /// tables. A released migration is never edited: a schema change is a new entry at the end.
    enum Schema {
        /// SQLite's `application_id` for a Sendermark state database ("SMRK"). A file that holds
        /// data under another ID is refused, not migrated.
        static let applicationID: Int32 = 0x534D_524B

        /// The schema version this build reads and writes.
        static var currentVersion: Int { migrations.count }

        static let migrations: [String] = [createTables]

        /// Version 1: the five tables of PRD § Data model, with the key fields it lists.
        ///
        /// - Times are REAL seconds since 2001-01-01 UTC (`Date.timeIntervalSinceReferenceDate`).
        /// - Hashes, identifiers, handles, regions and services are TEXT, stored as given.
        /// - The status and state columns accept only the values § Data model names.
        /// - No table references another. Contact identifiers are stored as given and are not
        ///   assumed stable (PRD § Architecture, State; #60), so nothing is keyed across tables
        ///   by the database itself.
        private static let createTables = """
            CREATE TABLE company (
                contact_identifier TEXT NOT NULL PRIMARY KEY,
                organization_name  TEXT NOT NULL,
                domain             TEXT,
                resolution_source  TEXT,
                confirmed_at       REAL
            ) STRICT;

            CREATE TABLE logo (
                contact_identifier TEXT NOT NULL PRIMARY KEY,
                brand_id           TEXT,
                etag               TEXT,
                pending_image_hash TEXT,
                displayed_at       REAL,
                approved_hash      TEXT,
                approved_at        REAL,
                written_hash       TEXT,
                written_at         REAL,
                last_checked       REAL,
                status             TEXT NOT NULL CHECK (status IN (
                    'current', 'missing', 'manual', 'needs_a_look', 'pending', 'awaiting_review'))
            ) STRICT;

            CREATE TABLE sender (
                canonical_handle TEXT NOT NULL PRIMARY KEY,
                raw_handle       TEXT NOT NULL,
                region           TEXT,
                service          TEXT,
                type             TEXT NOT NULL CHECK (type IN (
                    'short_code', 'toll_free', 'long_code', 'other')),
                first_seen       REAL,
                last_seen        REAL,
                message_count    INTEGER NOT NULL CHECK (message_count >= 0),
                status           TEXT NOT NULL CHECK (status IN (
                    'confirmed', 'proposed', 'rejected', 'shared', 'suspicious', 'unattributed',
                    'ambiguous'))
            ) STRICT;

            CREATE TABLE proposal (
                id                             INTEGER PRIMARY KEY AUTOINCREMENT,
                canonical_handle               TEXT NOT NULL,
                proposed_domain                TEXT NOT NULL,
                signals                        TEXT NOT NULL CHECK (json_valid(signals)),
                confidence                     REAL,
                decision                       TEXT,
                decided_at                     REAL,
                destination_contact_identifier TEXT,
                destination_name               TEXT,
                destination_domain             TEXT,
                evidence_hash                  TEXT
            ) STRICT;
            CREATE INDEX proposal_canonical_handle ON proposal (canonical_handle);

            CREATE TABLE journal (
                sequence            INTEGER PRIMARY KEY AUTOINCREMENT,
                run_id              TEXT NOT NULL,
                change_id           TEXT NOT NULL UNIQUE,
                contact_identifier  TEXT NOT NULL,
                operation           TEXT NOT NULL,
                state               TEXT NOT NULL CHECK (state IN (
                    'prepared', 'applied', 'failed', 'not_applied', 'needs_attention')),
                before_state        BLOB NOT NULL,
                intended_after_hash TEXT,
                readback_hash       TEXT,
                timestamp           REAL NOT NULL
            ) STRICT;
            CREATE INDEX journal_run_id ON journal (run_id);
            """
    }
}
