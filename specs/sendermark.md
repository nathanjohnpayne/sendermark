---
spec_id: sendermark
tested: false
reason: implementation spec for product code that does not exist yet; the Swift package and its test target arrive with #14, and each module issue adds the tests for its own section
---

# Sendermark implementation spec

Feature: how this repository implements the Sendermark PRD. It states the module boundaries of `SendermarkCore`, the command-line surface, where state lives, and the invariants every write must keep.

## Authority and conventions

The product requirements are the PRD, version v0.4, canonical in the docs vault. Its read-only mirror, `docs/projects/sendermark/prds/sendermark.md`, and the wireframes that draw the interface, `plans/sendermark-wireframes.html`, are both pending from #1 and are not on `main` yet, so neither path resolves in this repository until #1 merges; until then, the PRD headings this spec cites are read in the docs vault copy. This spec references both and does not copy or edit them. Where this spec and the PRD differ, the PRD wins and this spec is corrected.

This spec adds no requirement. Every statement below is traced to the PRD or to an issue, in one of three forms:

- `§ Heading` (with an item number where the section is numbered) cites a PRD section by its heading.
- "PRD silent; settled by #N" marks a point the PRD does not cover and an issue does. The issue's acceptance criteria are the requirement; this spec only records where it lives.
- "Open point O-N" marks a point that neither the PRD nor an issue settles, or where an issue and the PRD disagree. These are listed in [Open points](#open-points) and are not decided here.

Wireframe decisions and questions are cited by their ids (D-01 to D-11, Q-01 to Q-07), as § Interface names them.

## Scope and phasing

Sendermark is a native Swift Mac utility built as a `SendermarkCore` package with a `sendermark` command-line tool first and the Mac app second (§ Decisions 1 and 6; § Architecture). The build order is § Build plan: Phase 0 proves the platform, Phase 1 is the CLI for logos, Phase 2 the CLI for senders, Phase 3 the Mac app, Phase 4 the P1 attribution work. The empty package and its CI may be set up during Phase 0 provided they ship no product behaviour and touch no real contact or message (§ Build plan, Phase 0; #14).

Scheduled, unattended runs exist only in the app bundle, not the bare CLI (§ Decisions 6; #41). The app (P1, § Requirements) is a second front end over the same `SendermarkCore`; its screens are specified by § Interface and the wireframes, not by this spec.

## Module boundaries

The modules are those named in § Architecture. The § Architecture diagram places the CLI and the app over `SendermarkCore`, and places access to Contacts, Messages, Logo.dev and Twilio in its modules.

| Module | Owns | PRD | Issues |
|---|---|---|---|
| `ContactsStore` | Reading company cards through `Contacts.framework`, and the personal-number exclusion index. The single write path every feature uses: backup gate, container rule, field allowlist, journal, readback, rate limit. Card creation. | § Architecture; § Company resolution; § Contact write rules | #16, #20, #33 |
| `MessagesReader` | A consistent read-only snapshot of `chat.db`, and every SQL query against the Messages schema. Returns each sending handle raw, with the service and region Messages recorded, counts, first and last dates, and message text. | § Architecture, Messages access; § How the platform behaves; § Risks | #26 |
| `LogoClient` | Logo.dev: the secret-key API lookup and the download from the URL it returns (saved logos), CDN preview URLs with the publishable key (display only), and the flag endpoint. Keychain storage of both Logo.dev keys. | § Architecture; § Decisions 7; § Logo pipeline 1, 3, 5 and 8; § Logo.dev: what the test showed | #18 |
| `LogoNormalizer` | Turning a downloaded image into the bytes to write, with Core Graphics, or a reason it cannot. Reporting whether it returned the image unchanged, padded it or re-encoded it: PRD silent; settled by #19. | § Architecture; § Logo pipeline 4 | #19 |
| `Attribution` | Signals, scoring and shared-sender detection over classified candidates. Makes no network request. | § Architecture; § Sender discovery and attribution; § Decisions 5 | #29 |
| `PhoneLookup` | Twilio Lookup as supporting evidence. P1, off by default, and not scaffolded until its issue. | § Architecture; § Decisions 8; § Requirements, P1 | #52; #14 excludes it |
| `State` | The SQLite store holding resolutions, proposals and the journal: the five § Data model tables. A schema version and migrations: PRD silent; settled by #15. | § Architecture, State; § Data model | #15 |

Boundary rules:

1. All SQL against the Messages schema lives in `MessagesReader`, so a schema change breaks one module and fails closed while the logo commands keep working (§ Risks, "Apple changes the Messages database schema"; #26).
2. Every Contacts write goes through `ContactsStore`'s one write path; no other module calls `Contacts.framework` to save (PRD silent; settled by #20).
3. The only network peers are Logo.dev and, when turned on, Twilio Lookup; there are no analytics and no telemetry (§ Architecture, Network). `Attribution` makes no request (PRD silent beyond § Decisions 5; settled by #29). Sendermark makes no request to the Short Code Registry; it only links to it (§ Requirements, P0).
4. `LogoClient` has no code path that writes a CDN response to disk (§ Decisions 7; #18).
5. Secrets are read from and written to the Keychain only (§ Architecture, Secrets).

How `LogoClient` keeps rule 4 and the key rules (PRD silent; settled by #18):

- `LogoClient.Client` writes nothing to disk. A download is returned as bytes for `LogoNormalizer`, and a preview is returned as an address that the client never fetches. Its transport keeps no cache and no cookies and follows no redirect.
- A download takes the `Logo` value a lookup returned, never an address, and the address inside that value is not readable outside the module. So the only address an image can be saved from is one the secret-key API returned. A lookup whose download address is not HTTPS on a Logo.dev host is refused.
- A download asks for `size=800&format=png` and is returned only if the answer is a 200 that carries a PNG. A 404, a 202 or an error page is an error, never an image. The secret key is sent to the API host only, not with the download.
- A lookup returns the `etag` and the source image's size and format every time. A 404 is "no logo". A 202 is retried after 30 seconds as long as the retry would start within 300 seconds of the lookup's start, counting the time requests take, then reported as still indexing. A 402 is its own error, which says the month's credit is spent, and the caller stops the check (#22). A 401, 403, 429 or any other status is reported and not retried.
- Preview addresses are `https://img.logo.dev/<domain>` with the publishable key, `format=png` and `fallback=404`.
- A key is held in a type that prints as `<redacted>`. A secret key starts with `sk_` and a publishable key with `pk_`; a value of the wrong kind is refused when stored and again when used, so a secret key cannot end up in a preview address. Errors carry Logo.dev's status and its own message with the key removed, and never a download address, which is a temporary credential; a `Logo` that is printed or dumped does not show its address either.
- The keys are generic passwords in the login keychain under the service `Sendermark`. Tests use made-up keys in memory; the one test that uses the Keychain writes under a service name of its own and runs only when `SENDERMARK_KEYCHAIN_TESTS` is set.
- Only a plain host name is accepted as a domain: lower-cased, two or more labels of letters, digits and hyphens. An internationalized name is given in its `xn--` form.

How `LogoNormalizer` decides (§ Logo pipeline 4; details PRD silent; settled by #19):

- `LogoNormalizer.normalize` takes the downloaded bytes and returns the bytes to write with a report, or a reason there are none: the download is not an image, it is smaller than 16 or larger than 4096 pixels on its longer side, it has no pixel that counts as a mark, or it cannot be brought under the limit. A picture stored turned or mirrored with an orientation tag is measured and redrawn upright. It reads and writes no file.
- The limit is 200,000 bytes, and every returned image is smaller.
- The safe area is the circle inscribed in the square canvas less a margin of 5 percent of its radius (`safeAreaMargin`). The value is a default to tune after the device check (#11).
- In an opaque tile the background is the most common colour on the outermost ring of pixels, and the mark is every pixel that differs from it by more than 24 of 255 in any channel. In a transparent logo the mark is every pixel whose alpha is above 16 of 255; fainter pixels are not counted, and an image with no other pixels is refused as empty. Each pixel of the ring is counted once. The report gives the mark's furthest distance from the centre as a fraction of the inscribed circle's radius, measured to each pixel's far corner.
- An image is returned byte for byte only when it is a PNG or JPEG, opaque, square, under the limit, and its mark is inside the safe area. The report says `unchanged`.
- A mark outside the safe area is padded: the whole picture is shrunk about its centre onto its own background until the mark is just inside the safe area. The report says `padded`.
- A transparent logo is flattened onto black when the average luminance of its mark is above 0.5, and onto white otherwise. An image that is not square is centred on a square of its background. Either one, and an image that was only over the limit, is reported as `reencoded` unless it was also padded.
- A changed image is at most 800 pixels on a side and is written as a PNG when that is under the limit. Otherwise it is written as a JPEG at falling quality, and then at smaller sizes down to 256 pixels, until it is under the limit.

Several responsibilities the issues assign to "`SendermarkCore`" are not placed in a named module by the PRD: domain resolution (#21), handle canonicalization and classification (#27), the seed map (#28), proposal generation (#30), startup reconciliation (#58), undo (#23), the writer lock (#65) and private file creation and cleanup (#64). See open point O-1.

## Command-line surface

The executable is `sendermark` (§ User flow). At scaffold it has `--help` and `--version` only, and `--help` never lists a command that is not implemented (PRD silent; settled by #14).

Commands the PRD names:

| Command | What it does | PRD | Issues |
|---|---|---|---|
| `sendermark scan` | Reads Contacts and Messages and reports company cards, domains resolved or ambiguous, logo status per card, and unattributed business senders with message counts. Changes nothing; two runs with no change in between print identical output. | § User flow 1; § Requirements, P0 | #17, #30 |
| `sendermark logos --apply` | Writes normalized, approved logos to resolved cards and prints a summary of what changed. | § User flow 3; § Logo pipeline | #22 |
| `sendermark logos` (without `--apply`) | Writes nothing. PRD silent; settled by #22 (dry default). | — | #22 |
| `sendermark logos --take-over` | Hands one card whose photo the owner changed back to Sendermark. | § Logo pipeline 6 | #22 |
| `sendermark review` | Walks the proposal queue one proposal at a time and records a decision: approve, reject, reassign, skip, or mark as shared sender. Prints in the order of the app's Review screen. | § User flow 4; § Decisions 6; D-02, D-04, D-08 | #31 |
| `sendermark undo <run>` | Reverts every change a run made, per the undo invariants below. | § Contact write rules; § Requirements, P0 | #23 |
| `sendermark undo <change>` | Reverts one change the same way. | § Contact write rules | #23 |

Behaviour the PRD or an issue requires but neither names as a command: confirming a domain for a card without a confident one (§ User flow 2; #21), the first-logo before-and-after sheet (§ Logo pipeline 7; #24), applying approved senders and creating cards (§ User flow 5; #32, #33), the `.vcf` backup export (§ Contact write rules; #20), deriving seed-map entries from existing cards (#28), listing runs and changes with their ids (#23), listing what is stored and deleting it all (#64), and deleting history for a run, before a date, or entirely (§ Architecture, Privacy lifecycle; #64). See open point O-2 for their names and O-3 for how the CLI shows an image.

Lock discipline across commands (§ Contact write rules, "One writer at a time"; #65): applying, undoing, reconciling and cleaning up require the writer lock, and a process that does not hold it does none of them. Reporting which run holds the lock and since when, and letting `scan`, run listing and the review queue run without it: PRD silent; settled by #65.

## Where state lives

| What | Where | PRD | Issues |
|---|---|---|---|
| State database | `~/Library/Application Support/Sendermark/state.sqlite`. Overridable for tests, and no test touches the real directory: PRD silent; settled by #15 | § Architecture, State | #15 |
| Logo cache | `~/Library/Application Support/Sendermark/logo-cache/`; contents unspecified (O-6) | § Architecture, State | — |
| Contacts backups | `~/Library/Application Support/Sendermark/backups/`, one dated `.vcf` export | § Architecture, State; § Contact write rules | #20 |
| Logo.dev keys, Twilio credentials | Keychain; never in the repository or the state file. Never in logs or test fixtures: PRD silent; settled by #18 and #52 | § Architecture, Secrets | #18, #52 |
| A company's domain | The card's URL field, so the key survives a lost state file; also `company` | § Company resolution | #21 |
| Messages snapshot | A private file that lives only for the run that made it; its directory is unspecified (O-6) | § Architecture, Messages access and Privacy lifecycle | #26 |
| Personal-number exclusion index | Holds phone numbers from non-company cards and nothing else. Memory only, never written to the state store: PRD silent; settled by #16 | § Sender discovery and attribution, Handles | #16 |
| Seed map | A hand-maintained file in the repository. Only entries the owner approved for commit are committed: PRD silent; settled by #28 | § Sender discovery and attribution, Signals 1 | #28 |
| Writer lock and logs | Unspecified (O-6) | § Contact write rules; § Architecture, Privacy lifecycle | #65, #64 |

Contact identifiers are local to this Mac, which is acceptable because the Mac is the only writer (§ Architecture, State). Which identifier is stored, for linked cards in particular, is settled by #60 before the read and write paths rely on one (#16, #20).

The tables and their key fields are § Data model: `company`, `logo`, `sender`, `proposal` and `journal`. They are not restated here. The store carries a schema version; opening an older database migrates it or fails with a clear error and never drops data silently (PRD silent; settled by #15). The canonical handle defined in § Sender discovery and attribution, Handles, is the one key used by the seed map, `sender`, `proposal` and approvals.

How `State` keeps them (PRD silent; settled by #15):

- The store is `State.Store`, opened with a location the caller always gives. `State.defaultDatabaseURL` is the real one; tests pass a file in a temporary directory.
- The schema version is SQLite's `user_version`, and the file carries Sendermark's `application_id`. Each migration runs in its own transaction, so one that fails leaves the database at the last version that applied in full. A file that holds data but is not a Sendermark database, and a database from a newer version, are both refused with an error and left unchanged. The one exception: the store has to open a file in SQLite to identify it, and SQLite first replays a transaction its owner left interrupted, so a refused database that had one can change. The store does not read the file's header itself to avoid this, because closing its own descriptor on the database would release the locks of any other SQLite connection in the process.
- A missing database is created with mode 0600, in a directory created with mode 0700. Enforcing those modes on files that already exist is #64.
- The `logo` and `sender` statuses, the sender type and the `journal` state accept only the values § Data model names, stored in lower case with underscores (`needs_a_look`, `not_applied`). A stored value this version does not know is an error on read, never a skipped row.
- `company`, `logo` and `sender` have one row per key (contact identifier, contact identifier, canonical handle), and saving replaces that row. A sender may have several `proposal` rows over time, each with a store-assigned id. A `journal` row is keyed by change ID and is never replaced: once journaled, only its state and readback hash change.
- Times are stored as seconds since 2001-01-01 UTC. Identifiers, handles and hashes are stored as given, whole, including any NUL character. A value SQLite would alter is refused and nothing is written: a number or date that is NaN, and signals JSON that contains a NUL. No table references another, and no table has a column for a secret.
- The encoding of the journal's before-state is the write path's (#20), and the values of `company.resolution source`, `proposal.decision` and `journal.operation` belong to #21, #31 and #20; the store keeps all four as given. The data in open point O-7 is not in the first schema version and arrives by migration with its issue.

Lifecycle (§ Architecture, Privacy lifecycle; #64): the directory is mode 0700 and its files 0600. Leftovers from an interrupted run are deleted at the next start, and only by the process holding the writer lock (§ Contact write rules). Never deleting a file that belongs to a run still in progress: PRD silent; settled by #26, #64 and #65. The state file keeps no message text beyond the redacted samples review shows, and drops them when the proposal is decided. A change's before-image is kept until the owner deletes it, so undo has no expiry. The full backup has its own shorter retention, whose period is proposed and approved in #64, and deleting it does not affect undo. Deleting history ends undo for those changes, and Sendermark says so before it deletes.

## Invariants every write must keep

### Every Contacts write

- **INV-1 Container.** Write only to the default, writable container, which is not necessarily iCloud; skip read-only directories (§ Contact write rules; #16, #20, #60).
- **INV-2 Field allowlist.** A write may set only the photo, the URL and sender numbers; a card Sendermark creates also gets the organization name and the organization contact type, and nothing else (§ Contact write rules; #20, #33).
- **INV-3 Owner's numbers.** Never remove or relabel a number Sendermark did not add (§ Contact write rules).
- **INV-4 Notes.** Never read or write the Notes field (§ Contact write rules).
- **INV-5 Person cards.** Never read person cards for logos and never modify them (§ What Sendermark is not). The only data taken from them is the phone-number index (§ Sender discovery and attribution, Handles).
- **INV-6 Backup first.** Before the first write ever, all contacts are exported to a dated `.vcf`; the first applying run refuses to proceed until it exists (§ Contact write rules; § Requirements, P0).
- **INV-7 Journal.** Each write is journaled as prepared, with the before-state of the fields it changes including the prior image and nothing more of the card, before the save; and as applied only after the card is read back (§ Contact write rules; § Data model, `journal`; #20). That a failed save leaves the card as it was and marks the row failed: PRD silent beyond the `failed` state in § Data model; settled by #20.
- **INV-8 Reconcile first.** At every start that holds the writer lock, before any write, prepared rows are resolved by reading the card: one that matches neither state is reported as needing attention, left alone, and keeps its before-image. A photo counts as written when it decodes to the same picture (§ Contact write rules; #58). Reconciliation never touches a row that belongs to a run still in progress (PRD silent beyond § Contact write rules, "One writer at a time"; settled by #58 and #65). A start that cannot take the lock does not reconcile (§ Contact write rules) and reports which run holds it and since when (PRD silent; settled by #65). What a command that runs without the lock, such as `scan`, does with rows left prepared or needing attention is open point O-13. That applying commands refuse to run while a row needs attention: PRD silent; settled by #22 and #32.
- **INV-9 One writer.** The CLI, the app and a scheduled run share one lock; a process without it neither writes, reconciles nor cleans up (§ Contact write rules; #65).
- **INV-10 Rate.** No more than 15 cards a minute (§ Contact write rules).
- **INV-11 Undoable.** Every change can be undone (§ Product goals 4); after a crash at any point in a write, every change that reached Contacts can still be undone (§ Requirements, P0; #58).

### Logo writes

- **INV-12 Source.** Every image written to a card was downloaded from the URL the secret-key API returned; no CDN image is ever saved, and no monogram or 404 result is ever written (§ Decisions 7; § Logo pipeline 1 and 3; § Requirements, P0).
- **INV-13 Shape.** Every written image is square, opaque and under 200 KB; an opaque tile is written as delivered and a transparent one is flattened; no mark is clipped by the circular or rounded-square avatar (§ Logo pipeline 4; § Requirements, P0). Where no-clipping and byte identity conflict, no-clipping wins (PRD silent; settled by #19).
- **INV-14 Quality gate.** A logo whose source is a small raster, below 256 px on its short side, is held as "Needs a look" and not written (§ Logo pipeline 2; § Requirements, P0). That it is a named constant: PRD silent; settled by #22.
- **INV-15 First-logo approval.** No card receives its first Sendermark logo without an approval bound to the hash of the exact normalized image, which may be given only after that image has been displayed. If the image changes afterwards, display and approval are both cleared and nothing is written (§ Decisions 3; § Logo pipeline 7; #24).
- **INV-16 Later changes.** A change to an approved logo is held for the same review until the owner decides otherwise (§ Decisions 3; § Open questions, Product; #61, #22, #41).
- **INV-17 Unchanged source.** An unchanged `etag` means no download and no write, and a second run with no upstream change performs zero writes (§ Logo pipeline 5; § Requirements, P0; #22). This spec reads "no write" as covering a card whose image for that `etag` has already been written: an image that was displayed and approved for the current `etag` but not yet written, whether a first logo (INV-15) or a held change approved later (INV-16), is still written once, and only if its hash equals the approved hash. The PRD does not say which stored `etag` the check compares against, so this reading is open point O-14 for the owner to confirm.
- **INV-18 Manual photos.** If a card's photo does not match the hash Sendermark last wrote, skip the card, flag it once, and write to it again only after `--take-over` (§ Logo pipeline 6; § Requirements, P0).
- **INV-19 Domains.** A domain from a name lookup is never written until the owner confirms it; a confirmed domain is written to the card's URL field and never asked again (§ Company resolution; § User flow 2; § Requirements, P0). Likely duplicates are reported, never merged (§ Company resolution).

### Sender writes

- **INV-20 Approval.** No phone number is written to any card without an explicit approval recorded in `proposal` (§ Trust model; § Requirements, P0).
- **INV-21 Binding and recheck.** An approval is bound to the evidence and to the destination card's identifier, name and domain. Before writing, Sendermark rechecks all of them and whether the number has since appeared on another card; anything changed returns to review (§ Trust model; § Data model, `proposal`; #31, #32).
- **INV-22 Trust bars.** Proposals obey § Trust model per sender type: email and iMessage senders are never proposed; toll-free and ten-digit numbers need the stated evidence and are approved one at a time, never in a batch; a sender whose link domains conflict is never proposed and is listed as suspicious, and has no add action (§ Trust model; § Requirements, P0; D-04; #30, #31).
- **INV-23 Shared senders.** A handle whose messages name two or more distinct brands is marked shared and never proposed for a company card (§ Sender discovery and attribution, Shared senders; § Requirements, P0).
- **INV-24 Number form.** Numbers are added with the one custom label `text alerts`; numeric handles are stored as digits only and non-numeric handles verbatim; senders are compared on canonical handles, never on bare digits or display formatting (§ Contact write rules; § What the manual cards show; § Sender discovery and attribution, Handles). A handle that cannot be made canonical is skipped and reported, never guessed (§ Sender discovery and attribution, Handles).
- **INV-25 Shared-card warning.** Until reply routing is shown, review warns before a number joins a card that already has another sender (§ How the platform behaves; #59, #31).

### Undo

- **INV-26 Scope.** Undo touches only fields Sendermark itself changed, and never a later edit: a Sendermark field edited since the change is reported as a conflict and keeps its newer value. Restoring the whole card byte for byte is not promised (§ Contact write rules; § Requirements, P0). See O-4 for the override flag #23 adds.
- **INV-27 Created cards.** Undoing a card Sendermark created deletes it only when the card is unchanged since; a card that has changed is kept, with just Sendermark's fields reverted (§ Contact write rules). See O-4.
- **INV-28 Undo is a write.** An undo is itself journaled and goes through the same backup gate, rate limit and lock (PRD silent; settled by #23).

### Things never written

- **INV-29 Messages.** The live Messages database is opened read-only and is never written, checkpointed or vacuumed; every wait on it is bounded so that a busy database ends the run instead of blocking Messages; the database and its `-wal` and `-shm` files are never copied separately (§ Architecture, Messages access; § What Sendermark is not; #26). Sendermark never sends, deletes or modifies a message (§ What Sendermark is not).
- **INV-30 Scan.** `sendermark scan` writes nothing, and Contacts and Messages modification dates are unchanged after it (§ User flow 1; § Requirements, P0). See O-5 for whether this covers Sendermark's own state store.
- **INV-31 Logs.** Logs carry no message text, no contact name and no full handle (§ Architecture, Privacy lifecycle; #64).

## Open points

Points the PRD does not settle and no issue settles yet, or where an issue and the PRD disagree. None is decided here.

| Id | Point | Where it arises | Status |
|---|---|---|---|
| O-1 | Which module owns domain resolution, handle canonicalization and classification, the seed map, proposal generation, startup reconciliation, undo, the writer lock, and private file creation and cleanup. The issues say only "`SendermarkCore`"; the § Architecture module list does not place them. Also unplaced: whether Keychain access is shared by `LogoClient` and `PhoneLookup`. The PRD defines no dependencies between modules. | § Architecture; #18, #21, #23, #27, #28, #30, #52, #58, #64, #65 | Open; no issue settles it |
| O-2 | Names and arguments of the commands the PRD does not name: domain confirmation, the first-logo sheet, sender apply and card creation, backup, seed-map derivation, run and change listing, storage listing and deletion, history deletion. For every command, the output format and exit codes; and the format of run and change ids. | § User flow; #20, #21, #23, #24, #28, #32, #33, #64 | Open; no issue names them |
| O-3 | How the CLI displays the exact normalized image for the first-logo sheet, so that display can be recorded per card with its hash. | § Logo pipeline 7; #24 | Open; #24 requires display but not the medium |
| O-4 | #23 lets the owner pass a per-change flag that overwrites a later edit, and #23 and #33 revert a changed created card's own fields only with that flag. § Contact write rules says undo reports the conflict instead of overwriting and reverts the own fields of a changed created card; § Requirements, P0 says undo "overwrites no later edit". | § Contact write rules; § Requirements, P0; #23, #33 | Open; issue and PRD disagree |
| O-5 | Whether "scan writes nothing" covers Sendermark's own state store and the snapshot file. #27 stores `sender` rows and #30 writes `proposal` rows and the scan's sender section; #26 writes a temporary snapshot. | § User flow 1; § Requirements, P0; #26, #27, #30 | Open; issue and PRD may disagree |
| O-6 | Locations not given: the Messages snapshot's directory, the writer lock, and logs. Contents and retention of `logo-cache/`, beyond the rule that no CDN image is saved. | § Architecture, State and Privacy lifecycle; #26, #64, #65 | Open; no issue settles it |
| O-7 | Data the issues require that § Data model does not list: the Twilio result cache (#52), the mark that keeps an undone logo from being replaced until it changes at the source (#23), and the lock holder's run and process (#65). | § Data model; #23, #52, #65 | Open; tables or columns not defined |
| O-8 | Which Logo.dev service serves the name lookup and `redirect=404` that resolution uses, and whether it spends credit. #21 relies on #18 for both; #18 lists no name-lookup method, and the PRD records `redirect=404` among CDN results. | § Company resolution 3; § Logo.dev: what the test showed; #18, #21 | Open; no issue settles it |
| O-9 | What counts as a "strong signal" for a short-code proposal, and how `proposal.confidence` is computed from signals given "in order of weight". | § Trust model; § Sender discovery and attribution, Signals; § Data model; #29, #30 | Open; no issue defines it |
| O-10 | Lists the PRD names but does not enumerate: consumer mail domains, link shorteners, and the rule that recognizes a toll-free number. The margin inside the circular safe area is no longer open: #19 names it and sets a default. | § Company resolution 2; § Sender discovery and attribution, Candidates and Signals 2; § Logo pipeline 4; #19, #21, #27, #29 | Open; no issue enumerates them |
| O-11 | What the `reassign` review action does to a proposal. | § User flow 4; #31 | Open; #31 gives it a key only |
| O-12 | How the installed tool locates the seed map, which the PRD places in the repository. | § Sender discovery and attribution, Signals 1; #28 | Open; no issue settles it |
| O-13 | What a start without the writer lock does with journal rows left prepared or marked as needing attention. § Contact write rules says rows are resolved "at every start" and that a process without the lock does not reconcile; #58 runs reconciliation only under the lock, and #65 lets `scan`, run listing and the review queue run without it. Neither says whether such a command reports those rows, waits for the lock, or takes a free lock to reconcile first, nor how reconciling would fit "scan writes nothing" (O-5). | § Contact write rules; #58, #65 | Open; no issue settles it |
| O-14 | Which stored `etag` § Logo pipeline 5 compares against: the one recorded when the card's image was last written, or the one recorded at the last check. `logo` keeps one `etag` beside separate pending, approved and written hashes (§ Data model), and § Logo pipeline 7 spends the lookup before approval. Compared against the last check, an image approved after the lookup that fetched it could never be written while the source is unchanged; INV-17 takes the reading that keeps approval workable. Also unsettled: where the approved image is kept between approval and write, so that writing it needs no second download (see O-6 on `logo-cache/`). | § Logo pipeline 5 and 7; § Data model; #18, #22, #24 | Open; PRD ambiguous |
| O-15 | Whether every sender number gets the label `text alerts`, or labels by purpose. Until it is decided, the one label `text alerts` from § Contact write rules holds (INV-24). | § Open questions, Product; § Contact write rules; Q-03 | Open; no issue settles it |
| O-16 | Whether shared verification senders get a generic card or stay bare. #29 leaves them bare in the first release. | § Open questions, Product; #29 | Open; #29 covers only the first release |
| O-17 | Whether a bad logo can be flagged on the free plan. § Logo pipeline 8 calls the flag endpoint free. Logo.dev's reference for `POST /v2/flag` says it is not billed but needs the Pro plan or above, and answers 403 below it; it also names a web form at `logo.dev/update`. `LogoClient` calls the endpoint and reports the 403. | § Logo pipeline 8; #18 | Open; not tried against the live account |

Points that are open in the PRD and have an issue that will settle them. Until then, the PRD's stated default holds:

| Point | PRD | Settled by | Default until then |
|---|---|---|---|
| Whether Contacts preserves an image as written | § Open questions, Platform | #11 | Readback is recorded and compared by decoded picture (#20, #58) |
| Which number a reply reaches in a merged conversation | § How the platform behaves; § Open questions, Platform | #59 | No promise; review warns (INV-25) |
| Default container, linked-card identifiers, identifier stability | § Contact write rules; § Open questions, Platform | #60 | Stored identifiers are not relied on before #60 |
| Whether a changed approved logo applies without review, attended or not | § Decisions 3; § Open questions, Product | #61 | Held for review (INV-16) |
| Outgoing-data policy for the language-model pass | § Decisions 5; § Open questions, Product | #62 | The pass stays off and is not built |
| Whether an `attributedBody` decoder is needed in P0 | § Open questions, Engineering | #12 | Unread text is counted and reported (#26) |
| How the app gets Full Disk Access for scheduled runs | § Open questions, Engineering | #36 | No scheduled runs before the app bundle |
| What a "Needs a look" logo offers | Q-06 | #38 (decided: use my own image; frame to be drawn) | Held, not written |
