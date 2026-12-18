import Foundation

/// The Logo.dev API for saved logos and the Logo.dev CDN for previews (PRD § Architecture).
///
/// Logo.dev has two services with different rules (PRD § Decisions 7). The API is called with
/// the secret key and its results may be kept; the image CDN is called with the publishable key
/// and is for display only. `LogoClient.Client` keeps the two apart: the only image bytes it
/// ever returns come from a URL the API handed back, and for the CDN it builds a URL and
/// fetches nothing.
public enum LogoClient {
    /// Which of the two Logo.dev keys.
    public enum KeyKind: String, Sendable, CaseIterable {
        /// Calls the API. Its results may be stored. Starts with `sk_`.
        case secret
        /// Builds CDN preview URLs. Display only. Starts with `pk_`.
        case publishable

        var prefix: String {
            switch self {
            case .secret: "sk_"
            case .publishable: "pk_"
            }
        }
    }

    /// A Logo.dev key. Printing, interpolating, dumping or comparing in a failed test never
    /// shows the value.
    public struct Secret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
        CustomReflectable
    {
        let value: String

        /// Surrounding whitespace is dropped, since keys are pasted.
        public init(_ value: String) {
            self.value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        public var description: String { "<redacted>" }
        public var debugDescription: String { "<redacted>" }
        public var customMirror: Mirror { Mirror(self, children: []) }

        /// Throws unless this is a key of the given kind. Stops the secret key from being put
        /// where the publishable key goes, which would place it in a preview URL.
        func check(is kind: KeyKind) throws(LogoClient.Error) {
            guard value.hasPrefix(kind.prefix), value.count > kind.prefix.count,
                  value.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F })
            else { throw .wrongKey(kind) }
        }
    }

    /// Why a wrong or poor logo is being flagged; Logo.dev's own list.
    public enum FlagReason: String, Sendable, CaseIterable {
        case incorrectLogo = "incorrect_logo"
        case incorrectBrand = "incorrect_brand"
        case outdatedData = "outdated_data"
        case other
    }

    /// What the API says about a domain's logo.
    public struct Logo: Sendable, Equatable {
        /// The domain looked up, normalized.
        public let domain: String
        public let brandID: String
        /// Identifies the version of the logo. An unchanged etag needs no download
        /// (PRD § Logo pipeline 5).
        public let etag: String
        /// The source image Logo.dev holds, for the quality gate (PRD § Logo pipeline 2).
        public let sourceWidth: Int
        public let sourceHeight: Int
        /// Nil when Logo.dev does not know the source's format.
        public let sourceFormat: String?
        public let hasTransparency: Bool
        public let isVector: Bool
        /// When the download stops working, about 24 hours after the lookup.
        public let expiresAt: Date?
        /// What the lookup cost, when the response said.
        public let creditsCharged: Int?
        /// The temporary download URL. Not public: `Client.download` is the only reader, so the
        /// only URL an image is saved from is one the API returned.
        var downloadURL: URL { address.url }
        let address: DownloadAddress
    }

    /// A signed, temporary download address. It is a credential for about a day, so printing,
    /// interpolating or dumping it, or a `Logo` that holds it, never shows it.
    struct DownloadAddress: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
        CustomReflectable
    {
        let url: URL
        var description: String { "<redacted>" }
        var debugDescription: String { "<redacted>" }
        var customMirror: Mirror { Mirror(self, children: []) }
    }

    /// The outcome of a lookup that reached an answer.
    public enum Lookup: Sendable, Equatable {
        case logo(Logo)
        /// Logo.dev has no brand for the domain, or the brand has no logo. Nothing to write.
        case noLogo
    }

    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case invalidDomain(String)
        /// No key of this kind is stored.
        case missingKey(KeyKind)
        /// The stored or given value is not a key of this kind.
        case wrongKey(KeyKind)
        /// 401: the key is unknown or disabled.
        case unauthorized(message: String?)
        /// 403: the account or its plan does not allow the request.
        case forbidden(message: String?)
        /// 402: the month's credit is spent. The check stops here.
        case creditSpent
        /// Logo.dev was still indexing the brand when the retry limit ran out.
        case stillIndexing(waitedSeconds: Int)
        case rateLimited(resetSeconds: Int?)
        case unexpectedStatus(Int, requestID: String?)
        case unreadableResponse(reason: String)
        /// The API returned a download URL that is not an HTTPS URL on Logo.dev.
        case untrustedDownloadURL
        case downloadFailed(status: Int)
        /// The download was not a PNG, so it is not returned.
        case notAPNG
        case network(reason: String)
        case keychain(status: Int32)

        public var description: String {
            switch self {
            case .invalidDomain(let domain):
                "\"\(domain)\" is not a domain name."
            case .missingKey(let kind):
                "No Logo.dev \(kind.rawValue) key is stored in the Keychain."
            case .wrongKey(let kind):
                "That is not a Logo.dev \(kind.rawValue) key; one starts with \"\(kind.prefix)\"."
            case .unauthorized(let message):
                "Logo.dev did not accept the key" + Self.detail(message)
            case .forbidden(let message):
                "Logo.dev refused the request" + Self.detail(message)
            case .creditSpent:
                "This month's Logo.dev credit is spent. The logo check has stopped; it can resume when the credit renews."
            case .stillIndexing(let waited):
                "Logo.dev was still indexing the brand after \(waited) seconds."
            case .rateLimited(let reset):
                "Logo.dev's rate limit was reached" + (reset.map { "; it resets in \($0) seconds." } ?? ".")
            case .unexpectedStatus(let status, let requestID):
                "Logo.dev answered with status \(status)" + (requestID.map { " (request \($0))." } ?? ".")
            case .unreadableResponse(let reason):
                "Logo.dev's response could not be read: \(reason)."
            case .untrustedDownloadURL:
                "Logo.dev returned a download address that is not on Logo.dev. Nothing was downloaded."
            case .downloadFailed(let status):
                "The logo download failed with status \(status)."
            case .notAPNG:
                "The logo download was not a PNG image. Nothing was kept."
            case .network(let reason):
                "Logo.dev could not be reached: \(reason)."
            case .keychain(let status):
                "The Keychain returned error \(status)."
            }
        }

        private static func detail(_ message: String?) -> String {
            message.map { ": \($0)." } ?? "."
        }
    }

    /// The domain in the form sent to Logo.dev: lower case, no surrounding space. Throws unless
    /// it is a plain host name of two or more labels, so nothing else can reach a URL path.
    static func normalized(domain: String) throws(LogoClient.Error) -> String {
        let name = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        guard name.utf8.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.allSatisfy(allowed.contains)
                      && label.first != "-" && label.last != "-"
              })
        else { throw .invalidDomain(domain) }
        return name
    }
}
