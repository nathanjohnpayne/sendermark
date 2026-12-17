import Foundation

// The rows of the five tables in PRD § Data model. Each type carries the key fields that
// section lists and nothing else. Identifiers, handles and hashes are opaque strings here:
// their form belongs to the issues that produce them.

extension State {
    /// A company card and the domain it resolved to (`company`).
    public struct Company: Equatable, Sendable {
        /// The Contacts identifier, stored as given. It is local to this Mac and is not assumed
        /// stable across machines (PRD § Architecture, State).
        public var contactIdentifier: String
        public var organizationName: String
        public var domain: String?
        public var resolutionSource: String?
        public var confirmedAt: Date?

        public init(
            contactIdentifier: String,
            organizationName: String,
            domain: String? = nil,
            resolutionSource: String? = nil,
            confirmedAt: Date? = nil
        ) {
            self.contactIdentifier = contactIdentifier
            self.organizationName = organizationName
            self.domain = domain
            self.resolutionSource = resolutionSource
            self.confirmedAt = confirmedAt
        }
    }

    /// The logo state of one company card (`logo`).
    public struct Logo: Equatable, Sendable {
        /// The statuses PRD § Data model names for `logo`.
        public enum Status: String, CaseIterable, Sendable {
            case current
            case missing
            case manual
            case needsALook = "needs_a_look"
            case pending
            case awaitingReview = "awaiting_review"
        }

        public var contactIdentifier: String
        public var brandID: String?
        public var etag: String?
        public var pendingImageHash: String?
        public var displayedAt: Date?
        public var approvedHash: String?
        public var approvedAt: Date?
        public var writtenHash: String?
        public var writtenAt: Date?
        public var lastChecked: Date?
        public var status: Status

        public init(
            contactIdentifier: String,
            brandID: String? = nil,
            etag: String? = nil,
            pendingImageHash: String? = nil,
            displayedAt: Date? = nil,
            approvedHash: String? = nil,
            approvedAt: Date? = nil,
            writtenHash: String? = nil,
            writtenAt: Date? = nil,
            lastChecked: Date? = nil,
            status: Status
        ) {
            self.contactIdentifier = contactIdentifier
            self.brandID = brandID
            self.etag = etag
            self.pendingImageHash = pendingImageHash
            self.displayedAt = displayedAt
            self.approvedHash = approvedHash
            self.approvedAt = approvedAt
            self.writtenHash = writtenHash
            self.writtenAt = writtenAt
            self.lastChecked = lastChecked
            self.status = status
        }
    }

    /// One sending handle from Messages (`sender`), keyed by its canonical handle.
    public struct Sender: Equatable, Sendable {
        /// The sender types PRD § Data model names.
        public enum Kind: String, CaseIterable, Sendable {
            case shortCode = "short_code"
            case tollFree = "toll_free"
            case longCode = "long_code"
            case other
        }

        /// The statuses PRD § Data model names for `sender`.
        public enum Status: String, CaseIterable, Sendable {
            case confirmed
            case proposed
            case rejected
            case shared
            case suspicious
            case unattributed
            case ambiguous
        }

        public var canonicalHandle: String
        /// The handle exactly as Messages reports it.
        public var rawHandle: String
        public var region: String?
        public var service: String?
        public var kind: Kind
        public var firstSeen: Date?
        public var lastSeen: Date?
        public var messageCount: Int
        public var status: Status

        public init(
            canonicalHandle: String,
            rawHandle: String,
            region: String? = nil,
            service: String? = nil,
            kind: Kind,
            firstSeen: Date? = nil,
            lastSeen: Date? = nil,
            messageCount: Int,
            status: Status
        ) {
            self.canonicalHandle = canonicalHandle
            self.rawHandle = rawHandle
            self.region = region
            self.service = service
            self.kind = kind
            self.firstSeen = firstSeen
            self.lastSeen = lastSeen
            self.messageCount = messageCount
            self.status = status
        }
    }

    /// A proposal to attach a sender to a company, with its decision and approval binding
    /// (`proposal`).
    public struct Proposal: Equatable, Sendable {
        /// The row's ID. `nil` until the store has inserted the proposal.
        public var id: Int64?
        public var canonicalHandle: String
        public var proposedDomain: String
        /// The signals as a JSON document. The store rejects text that is not valid JSON.
        public var signalsJSON: String
        public var confidence: Double?
        public var decision: String?
        public var decidedAt: Date?
        /// The approval binding: the destination card as it was approved, and the evidence hash.
        public var destinationContactIdentifier: String?
        public var destinationName: String?
        public var destinationDomain: String?
        public var evidenceHash: String?

        public init(
            id: Int64? = nil,
            canonicalHandle: String,
            proposedDomain: String,
            signalsJSON: String,
            confidence: Double? = nil,
            decision: String? = nil,
            decidedAt: Date? = nil,
            destinationContactIdentifier: String? = nil,
            destinationName: String? = nil,
            destinationDomain: String? = nil,
            evidenceHash: String? = nil
        ) {
            self.id = id
            self.canonicalHandle = canonicalHandle
            self.proposedDomain = proposedDomain
            self.signalsJSON = signalsJSON
            self.confidence = confidence
            self.decision = decision
            self.decidedAt = decidedAt
            self.destinationContactIdentifier = destinationContactIdentifier
            self.destinationName = destinationName
            self.destinationDomain = destinationDomain
            self.evidenceHash = evidenceHash
        }
    }

    /// One change to a contact card (`journal`).
    public struct JournalEntry: Equatable, Sendable {
        /// The states PRD § Data model names for `journal`.
        public enum State: String, CaseIterable, Sendable {
            case prepared
            case applied
            case failed
            case notApplied = "not_applied"
            case needsAttention = "needs_attention"
        }

        public var runID: String
        public var changeID: String
        public var contactIdentifier: String
        public var operation: String
        public var state: State
        /// The before-state of the changed fields, including the prior image. Its encoding
        /// belongs to the write path (#20); the store keeps the bytes as given.
        public var beforeState: Data
        public var intendedAfterHash: String?
        public var readbackHash: String?
        public var timestamp: Date

        public init(
            runID: String,
            changeID: String,
            contactIdentifier: String,
            operation: String,
            state: State,
            beforeState: Data,
            intendedAfterHash: String? = nil,
            readbackHash: String? = nil,
            timestamp: Date
        ) {
            self.runID = runID
            self.changeID = changeID
            self.contactIdentifier = contactIdentifier
            self.operation = operation
            self.state = state
            self.beforeState = beforeState
            self.intendedAfterHash = intendedAfterHash
            self.readbackHash = readbackHash
            self.timestamp = timestamp
        }
    }
}
