import Foundation

extension LogoClient {
    /// Talks to Logo.dev. It writes nothing to disk: a download is returned as bytes, and a
    /// preview is returned as a URL that the client itself never fetches.
    public struct Client: Sendable {
        /// A 202 is retried after this long (PRD § Logo pipeline 1).
        static let retryIntervalSeconds = 30
        /// ...for at most this long in total.
        static let retryLimitSeconds = 300
        /// What every saved logo is downloaded as (PRD § Logo pipeline 3).
        static let downloadSize = 800

        private static let api = "https://api.logo.dev/v2"
        private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

        private let keys: any KeyStore
        private let transport: any Transport
        private let sleep: @Sendable (Duration) async throws -> Void
        private let now: @Sendable () -> ContinuousClock.Instant

        public init(keys: any KeyStore = KeychainKeyStore(), transport: any Transport = URLSessionTransport()) {
            self.init(keys: keys, transport: transport, sleep: { try await Task.sleep(for: $0) }, now: { .now })
        }

        init(
            keys: any KeyStore, transport: any Transport,
            sleep: @escaping @Sendable (Duration) async throws -> Void,
            now: @escaping @Sendable () -> ContinuousClock.Instant
        ) {
            self.keys = keys
            self.transport = transport
            self.sleep = sleep
            self.now = now
        }

        // MARK: The API: saved logos

        /// Looks the domain's logo up through the secret-key API. This is the call that spends
        /// credit. A brand still being indexed is retried every 30 seconds for up to five
        /// minutes; a spent month's credit throws `Error.creditSpent`.
        public func lookup(domain: String) async throws -> Lookup {
            let domain = try LogoClient.normalized(domain: domain)
            let key = try storedKey(.secret)
            var components = URLComponents(string: Self.api + "/brands/logo")!
            components.queryItems = [URLQueryItem(name: "domain", value: domain)]
            var request = URLRequest(url: components.url!)
            request.setValue("Bearer \(key.value)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            // The limit is on time since the lookup began, so slow answers count against it:
            // no retry is sent later than five minutes in.
            let start = now()
            while true {
                let (data, response) = try await send(request)
                switch response.statusCode {
                case 200:
                    return .logo(try Self.logo(from: data, response: response, domain: domain))
                case 404:
                    return .noLogo
                case 202:
                    let elapsed = start.duration(to: now())
                    guard elapsed + .seconds(Self.retryIntervalSeconds) <= .seconds(Self.retryLimitSeconds) else {
                        throw Error.stillIndexing(waitedSeconds: Int(elapsed.components.seconds))
                    }
                    try await sleep(.seconds(Self.retryIntervalSeconds))
                    // A sleep can run long, so the limit is checked again before the retry.
                    let resumed = start.duration(to: now())
                    guard resumed <= .seconds(Self.retryLimitSeconds) else {
                        throw Error.stillIndexing(waitedSeconds: Int(resumed.components.seconds))
                    }
                default:
                    throw Self.failure(response, data, key: key)
                }
            }
        }

        /// Downloads the logo a lookup returned, as an 800-pixel PNG. Taking a `Logo` and not a
        /// URL is the point: the only address this can fetch is one the API returned. Throws
        /// unless the answer is a 200 carrying a PNG, so no error page or placeholder is ever
        /// handed on as a logo.
        public func download(_ logo: Logo) async throws -> Data {
            var components = URLComponents(url: logo.downloadURL, resolvingAgainstBaseURL: false)!
            components.queryItems = (components.queryItems ?? []).filter { $0.name != "size" && $0.name != "format" } + [
                URLQueryItem(name: "size", value: String(Self.downloadSize)),
                URLQueryItem(name: "format", value: "png"),
            ]
            // No Authorization header: the address is already signed, and the secret key goes
            // to the API host only.
            let (data, response) = try await send(URLRequest(url: components.url!))
            guard response.statusCode == 200 else { throw Error.downloadFailed(status: response.statusCode) }
            guard data.starts(with: Self.pngSignature) else { throw Error.notAPNG }
            return data
        }

        /// Flags a wrong or poor logo to Logo.dev (PRD § Logo pipeline 8). Costs no credit.
        /// Logo.dev answers 403 on a plan below Pro, which throws `Error.forbidden`.
        public func flag(domain: String, reason: FlagReason, comment: String? = nil) async throws {
            let domain = try LogoClient.normalized(domain: domain)
            let key = try storedKey(.secret)
            var body: [String: Any] = ["domains": [domain], "reason": reason.rawValue]
            if let comment { body["comment"] = comment }
            var request = URLRequest(url: URL(string: Self.api + "/flag")!)
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            request.setValue("Bearer \(key.value)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await send(request)
            guard response.statusCode == 200 else { throw Self.failure(response, data, key: key) }
        }

        // MARK: The CDN: previews

        /// The address of a preview image on the CDN, for display only. Nothing is fetched
        /// here, and what it points to must never be saved (PRD § Decisions 7). An unknown
        /// domain answers 404 there, never a generated monogram. The address carries the
        /// publishable key, so it is not for logs.
        public func previewURL(domain: String, size: Int = 128) throws -> URL {
            let domain = try LogoClient.normalized(domain: domain)
            let key = try storedKey(.publishable)
            var components = URLComponents(string: "https://img.logo.dev/" + domain)!
            components.queryItems = [
                URLQueryItem(name: "token", value: key.value),
                URLQueryItem(name: "size", value: String(min(max(size, 1), Self.downloadSize))),
                URLQueryItem(name: "format", value: "png"),
                URLQueryItem(name: "fallback", value: "404"),
            ]
            return components.url!
        }

        // MARK: Internals

        private func storedKey(_ kind: KeyKind) throws -> Secret {
            guard let key = try keys.key(kind) else { throw Error.missingKey(kind) }
            try key.check(is: kind)
            return key
        }

        /// A transport failure is reported by its kind only. The underlying error can carry
        /// the request's address, and a download address is a signed, temporary credential.
        private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            do {
                return try await transport.send(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError {
                throw Error.network(reason: "URL error \(error.code.rawValue)")
            } catch {
                throw Error.network(reason: "the request failed")
            }
        }

        private struct Envelope: Decodable {
            struct Body: Decodable {
                struct Source: Decodable {
                    let width: Int
                    let height: Int
                    let format: String?
                    let has_transparency: Bool
                    let is_vector: Bool
                }
                let brand_id: String
                let status: String
                let url: String
                let etag: String
                let source: Source
                let expires_at: String?
            }
            let data: Body
        }

        private static func logo(from data: Data, response: HTTPURLResponse, domain: String) throws -> Logo {
            let body: Envelope.Body
            do {
                body = try JSONDecoder().decode(Envelope.self, from: data).data
            } catch {
                throw Error.unreadableResponse(reason: "it is not the expected JSON")
            }
            guard body.status == "ready", !body.etag.isEmpty else {
                throw Error.unreadableResponse(reason: "the logo is not marked ready")
            }
            guard let url = URLComponents(string: body.url), url.scheme == "https", let host = url.host?.lowercased(),
                  host == "img.logo.dev" || host.hasSuffix(".logo.dev"),
                  url.user == nil, url.password == nil, url.port == nil, let downloadURL = url.url
            else { throw Error.untrustedDownloadURL }
            return Logo(
                domain: domain, brandID: body.brand_id, etag: body.etag,
                sourceWidth: body.source.width, sourceHeight: body.source.height,
                sourceFormat: body.source.format, hasTransparency: body.source.has_transparency,
                isVector: body.source.is_vector, expiresAt: body.expires_at.flatMap(date),
                creditsCharged: response.value(forHTTPHeaderField: "Credits-Charged").flatMap(Int.init),
                address: DownloadAddress(url: downloadURL)
            )
        }

        private static func date(_ text: String) -> Date? {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: text)
        }

        private static func failure(_ response: HTTPURLResponse, _ data: Data, key: Secret) -> Error {
            switch response.statusCode {
            case 401: .unauthorized(message: message(in: data, key: key))
            case 402: .creditSpent
            case 403: .forbidden(message: message(in: data, key: key))
            case 429: .rateLimited(resetSeconds: response.value(forHTTPHeaderField: "RateLimit-Reset").flatMap(Int.init))
            default: .unexpectedStatus(response.statusCode, requestID: response.value(forHTTPHeaderField: "Request-Id"))
            }
        }

        /// Logo.dev's own explanation, shortened, and with the key removed should the server
        /// ever echo it.
        private static func message(in data: Data, key: Secret) -> String? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let text = (object["error"] as? [String: Any])?["message"] as? String ?? object["msg"] as? String
            guard let text, !text.isEmpty else { return nil }
            return String(text.replacingOccurrences(of: key.value, with: "<redacted>").prefix(200))
        }
    }
}
