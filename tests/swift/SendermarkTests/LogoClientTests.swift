import Foundation
import Testing
@testable import SendermarkCore

// No test here reaches the network: the client is given a transport that replays canned
// responses. The keys are made-up strings held in memory. One test uses the real Keychain,
// under a service name of its own, and runs only when SENDERMARK_KEYCHAIN_TESTS is set.

private let secretKey = "sk_test_Not4RealKey"
private let publishableKey = "pk_test_Not4RealKey"

private struct MemoryKeys: LogoClient.KeyStore {
    var stored: [LogoClient.KeyKind: String] = [.secret: secretKey, .publishable: publishableKey]
    func key(_ kind: LogoClient.KeyKind) throws -> LogoClient.Secret? { stored[kind].map(LogoClient.Secret.init) }
    func set(_ secret: LogoClient.Secret?, for kind: LogoClient.KeyKind) throws {}
}

private struct Reply {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Reply {
        Reply(status: status, headers: headers, body: Data(text.utf8))
    }
}

/// Replays replies in order, repeating the last one, and records what was asked.
private final class StubTransport: LogoClient.Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Reply]
    private var seen: [URLRequest] = []
    private var slept: [Duration] = []
    private var clock = ContinuousClock.now
    /// How long each request appears to take.
    var requestTime = Duration.zero
    /// How much longer than asked each sleep appears to last.
    var oversleep = Duration.zero

    init(_ replies: Reply...) { self.replies = replies }

    var requests: [URLRequest] { lock.withLock { seen } }
    var sleeps: [Duration] { lock.withLock { slept } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = lock.withLock {
            seen.append(request)
            clock = clock.advanced(by: requestTime)
            return replies.count > 1 ? replies.removeFirst() : replies[0]
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        return (reply.body, response)
    }

    func client(keys: MemoryKeys = MemoryKeys()) -> LogoClient.Client {
        LogoClient.Client(
            keys: keys, transport: self,
            sleep: { duration in
                self.lock.withLock {
                    self.slept.append(duration)
                    self.clock = self.clock.advanced(by: duration + self.oversleep)
                }
            },
            now: { self.lock.withLock { self.clock } })
    }
}

private struct FailingTransport: LogoClient.Transport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: request.url!])
    }
}

// The shape recorded from the one live call (PRD § What the API returned), with made-up values.
private let etag = String(repeating: "ab", count: 32)
private func found(url: String = "https://img.logo.dev/assets/opaque-token") -> Reply {
    .json(
        200,
        """
        {"data": {"object": "image", "kind": "logo", "brand_id": "brand_01ABCDEFGHJKMNPQRSTVWXYZ01",
          "status": "ready", "url": "\(url)", "etag": "\(etag)", "blurhash": "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
          "source": {"width": 200, "height": 200, "format": "jpg", "has_transparency": false, "is_vector": false},
          "last_updated_at": "2024-08-28T10:00:00+00:00", "expires_at": "2026-11-18T18:24:00Z"},
         "metadata": {"request_id": "request_01ABCDEFGHJKMNPQRSTVWXYZ01",
          "resolution": {"type": "domain", "value": "example.com", "method": "direct", "context": {}}}}
        """,
        headers: ["Credits-Charged": "1"])
}

private let indexing = Reply.json(
    202, #"{"data": {"object": "image", "status": "not_indexed"}, "metadata": {"pending": {"reason": "indexing"}}}"#,
    headers: ["Retry-After": "30"])

private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])

private func query(_ request: URLRequest) -> [String: String] {
    let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
}

private func foundLogo(_ transport: StubTransport) async throws -> LogoClient.Logo {
    guard case .logo(let logo) = try await transport.client().lookup(domain: "example.com") else {
        throw LogoClient.Error.unreadableResponse(reason: "expected a logo")
    }
    return logo
}

@Suite("Logo.dev client")
struct LogoClientTests {
    // MARK: Lookup

    @Test("a 200 returns the logo with its etag, and the request carries the secret key to the API")
    func lookupFound() async throws {
        let transport = StubTransport(found())
        let logo = try await foundLogo(transport)

        #expect(logo.domain == "example.com")
        #expect(logo.etag == etag)
        #expect(logo.brandID == "brand_01ABCDEFGHJKMNPQRSTVWXYZ01")
        #expect(logo.sourceWidth == 200 && logo.sourceHeight == 200 && logo.sourceFormat == "jpg")
        #expect(!logo.hasTransparency && !logo.isVector)
        #expect(logo.creditsCharged == 1)
        #expect(logo.expiresAt == ISO8601DateFormatter().date(from: "2026-11-18T18:24:00Z"))

        let request = try #require(transport.requests.first)
        #expect(transport.requests.count == 1)
        #expect(request.url?.absoluteString == "https://api.logo.dev/v2/brands/logo?domain=example.com")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(secretKey)")
        #expect(transport.sleeps.isEmpty)
    }

    @Test("the domain is trimmed and lower-cased before it is sent")
    func lookupNormalizes() async throws {
        let transport = StubTransport(found())
        _ = try await transport.client().lookup(domain: "  Example.COM\n")
        #expect(query(try #require(transport.requests.first))["domain"] == "example.com")
    }

    @Test("a 202 is retried after 30 seconds and the 200 that follows is returned")
    func lookupIndexingThenFound() async throws {
        let transport = StubTransport(indexing, indexing, found())
        let logo = try await foundLogo(transport)
        #expect(logo.etag == etag)
        #expect(transport.requests.count == 3)
        #expect(transport.sleeps == [.seconds(30), .seconds(30)])
    }

    @Test("a 202 that never clears is given up on after five minutes")
    func lookupIndexingTimesOut() async throws {
        let transport = StubTransport(indexing)
        await #expect(throws: LogoClient.Error.stillIndexing(waitedSeconds: 300)) {
            try await transport.client().lookup(domain: "example.com")
        }
        #expect(transport.sleeps == Array(repeating: .seconds(30), count: 10))
        #expect(transport.requests.count == 11)
    }

    @Test("time spent waiting for answers counts against the five minutes")
    func lookupSlowAnswersCount() async throws {
        let transport = StubTransport(indexing)
        transport.requestTime = .seconds(10)
        // Requests end at 10, 50, 90 ... 290 seconds; a retry after 290 would start at 320.
        await #expect(throws: LogoClient.Error.stillIndexing(waitedSeconds: 290)) {
            try await transport.client().lookup(domain: "example.com")
        }
        #expect(transport.requests.count == 8)
        #expect(transport.sleeps.count == 7)
    }

    @Test("a sleep that runs past the five minutes is not followed by another request")
    func lookupOversleep() async throws {
        let transport = StubTransport(indexing)
        transport.oversleep = .seconds(240)
        // The first sleep ends at 270 seconds, which still allows a retry; the second ends at 540.
        await #expect(throws: LogoClient.Error.stillIndexing(waitedSeconds: 540)) {
            try await transport.client().lookup(domain: "example.com")
        }
        #expect(transport.requests.count == 2)
    }

    @Test("a logo whose source format Logo.dev does not state is still a logo")
    func lookupWithoutSourceFormat() async throws {
        var reply = found()
        reply.body = Data(String(decoding: reply.body, as: UTF8.self).replacingOccurrences(of: #""format": "jpg", "#, with: "").utf8)
        let logo = try await foundLogo(StubTransport(reply))
        #expect(logo.sourceFormat == nil && logo.sourceWidth == 200)
    }

    @Test("a 404 is reported as no logo")
    func lookupNoLogo() async throws {
        let transport = StubTransport(.json(404, #"{"data": {"object": "image", "status": "not_found"}}"#))
        #expect(try await transport.client().lookup(domain: "example.com") == .noLogo)
        #expect(transport.requests.count == 1)
    }

    @Test("a 402 stops the check and says the month's credit is spent")
    func lookupCreditSpent() async throws {
        let transport = StubTransport(.json(402, #"{"error": {"code": "insufficient_credits", "message": "out"}}"#))
        await #expect(throws: LogoClient.Error.creditSpent) {
            try await transport.client().lookup(domain: "example.com")
        }
        #expect(transport.requests.count == 1)
        #expect(LogoClient.Error.creditSpent.description.contains("credit is spent"))
    }

    @Test("other refusals are reported and not retried")
    func lookupRefusals() async throws {
        let unauthorized = StubTransport(.json(401, #"{"msg": "invalid api token"}"#))
        await #expect(throws: LogoClient.Error.unauthorized(message: "invalid api token")) {
            try await unauthorized.client().lookup(domain: "example.com")
        }
        let limited = StubTransport(.json(429, "{}", headers: ["RateLimit-Reset": "42"]))
        await #expect(throws: LogoClient.Error.rateLimited(resetSeconds: 42)) {
            try await limited.client().lookup(domain: "example.com")
        }
        let broken = StubTransport(.json(500, "{}", headers: ["Request-Id": "request_1"]))
        await #expect(throws: LogoClient.Error.unexpectedStatus(500, requestID: "request_1")) {
            try await broken.client().lookup(domain: "example.com")
        }
        #expect(unauthorized.requests.count == 1 && limited.requests.count == 1 && broken.requests.count == 1)
    }

    @Test("a response that is not a ready logo is an error, never a logo")
    func lookupUnreadable() async throws {
        await #expect(throws: LogoClient.Error.self) {
            try await StubTransport(.json(200, "<html>")).client().lookup(domain: "example.com")
        }
    }

    @Test(
        "a download address that is not HTTPS on Logo.dev is refused",
        arguments: [
            "http://img.logo.dev/assets/x", "https://img.logo.dev.example.com/assets/x", "https://example.com/x",
            "https://user@img.logo.dev/assets/x", "file:///etc/hosts", "",
        ])
    func lookupUntrustedURL(url: String) async throws {
        await #expect(throws: LogoClient.Error.untrustedDownloadURL) {
            try await StubTransport(found(url: url)).client().lookup(domain: "example.com")
        }
    }

    @Test(
        "anything that is not a plain domain name is refused before a request is made",
        arguments: ["", "example", "example.com/path", "exa mple.com", "example..com", "-a.com", "a.com?x=1", "../etc"])
    func invalidDomains(domain: String) async throws {
        let transport = StubTransport(found())
        await #expect(throws: LogoClient.Error.invalidDomain(domain)) {
            try await transport.client().lookup(domain: domain)
        }
        #expect(throws: LogoClient.Error.invalidDomain(domain)) { try transport.client().previewURL(domain: domain) }
        #expect(transport.requests.isEmpty)
    }

    // MARK: Download

    @Test("a download asks the address the API returned for an 800-pixel PNG, without the secret key")
    func download() async throws {
        let transport = StubTransport(found(), Reply(status: 200, body: png))
        let logo = try await foundLogo(transport)
        #expect(try await transport.client().download(logo) == png)

        let request = try #require(transport.requests.last)
        #expect(request.url?.absoluteString == "https://img.logo.dev/assets/opaque-token?size=800&format=png")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("a download keeps the address's own parameters and overrides any size or format")
    func downloadQuery() async throws {
        let transport = StubTransport(
            found(url: "https://img.logo.dev/assets/t?sig=abc&size=64&format=jpg"), Reply(status: 200, body: png))
        _ = try await transport.client().download(try await foundLogo(transport))
        #expect(query(try #require(transport.requests.last)) == ["sig": "abc", "size": "800", "format": "png"])
    }

    @Test("a download that fails or is not a PNG returns no image", arguments: [404, 403, 202, 500])
    func downloadFailure(status: Int) async throws {
        let transport = StubTransport(found(), Reply(status: status, body: png))
        let logo = try await foundLogo(transport)
        await #expect(throws: LogoClient.Error.downloadFailed(status: status)) {
            try await transport.client().download(logo)
        }
    }

    @Test("a 200 download that is not a PNG returns no image")
    func downloadNotAPNG() async throws {
        let transport = StubTransport(found(), Reply(status: 200, body: Data("<html>not found</html>".utf8)))
        let logo = try await foundLogo(transport)
        await #expect(throws: LogoClient.Error.notAPNG) { try await transport.client().download(logo) }
    }

    // MARK: Previews

    @Test("a preview address is built for the CDN with the publishable key and fallback=404, and nothing is fetched")
    func previewURL() throws {
        let transport = StubTransport(found())
        let url = try transport.client().previewURL(domain: "Example.com", size: 2000)
        #expect(
            url.absoluteString
                == "https://img.logo.dev/example.com?token=\(publishableKey)&size=800&format=png&fallback=404")
        #expect(!url.absoluteString.contains(secretKey))
        #expect(transport.requests.isEmpty)
    }

    @Test("a secret key stored where the publishable key belongs never reaches a preview address")
    func previewRefusesSecretKey() throws {
        let keys = MemoryKeys(stored: [.secret: secretKey, .publishable: secretKey])
        #expect(throws: LogoClient.Error.wrongKey(.publishable)) {
            try StubTransport(found()).client(keys: keys).previewURL(domain: "example.com")
        }
    }

    @Test("a missing key is reported by kind")
    func missingKeys() async throws {
        let client = StubTransport(found()).client(keys: MemoryKeys(stored: [:]))
        #expect(throws: LogoClient.Error.missingKey(.publishable)) { try client.previewURL(domain: "example.com") }
        await #expect(throws: LogoClient.Error.missingKey(.secret)) { try await client.lookup(domain: "example.com") }
    }

    // MARK: Flagging

    @Test("flagging posts the domain and reason to the flag endpoint with the secret key")
    func flag() async throws {
        let transport = StubTransport(.json(200, #"{"data": {"object": "flag"}}"#))
        try await transport.client().flag(domain: "Example.com", reason: .incorrectLogo, comment: "wrong company")

        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.logo.dev/v2/flag")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(secretKey)")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
        #expect(body?["domains"] as? [String] == ["example.com"])
        #expect(body?["reason"] as? String == "incorrect_logo")
        #expect(body?["comment"] as? String == "wrong company")
    }

    @Test("a plan that cannot flag is reported with Logo.dev's reason")
    func flagForbidden() async throws {
        let reason = "brand flagging requires the pro plan or above"
        let transport = StubTransport(.json(403, #"{"error": {"code": "forbidden", "message": "\#(reason)"}}"#))
        await #expect(throws: LogoClient.Error.forbidden(message: reason)) {
            try await transport.client().flag(domain: "example.com", reason: .other)
        }
    }

    // MARK: Keys stay out of sight

    @Test("a key never appears when it is printed, dumped or interpolated")
    func secretIsRedacted() {
        let secret = LogoClient.Secret("  \(secretKey)\n")
        var dumped = ""
        dump(secret, to: &dumped)
        for text in ["\(secret)", String(describing: secret), String(reflecting: secret), dumped] {
            #expect(!text.contains(secretKey))
        }
        #expect(secret == LogoClient.Secret(secretKey))
    }

    @Test("no error names a key or a download address, even when the server or the network echoes one")
    func errorsCarryNoSecrets() async throws {
        let echo = StubTransport(.json(401, #"{"msg": "bad token \#(secretKey)"}"#))
        var texts: [String] = []
        do {
            _ = try await echo.client().lookup(domain: "example.com")
        } catch {
            texts += ["\(error)", String(reflecting: error)]
        }

        let logo = try await foundLogo(StubTransport(found()))
        let offline = LogoClient.Client(
            keys: MemoryKeys(), transport: FailingTransport(), sleep: { _ in }, now: { .now })
        do {
            _ = try await offline.download(logo)
        } catch {
            texts += ["\(error)", String(reflecting: error)]
        }
        do {
            _ = try await offline.lookup(domain: "example.com")
        } catch {
            texts += ["\(error)", String(reflecting: error)]
        }

        #expect(texts.count == 6)
        for text in texts {
            #expect(!text.contains(secretKey))
            #expect(!text.contains("opaque-token"))
        }
        var dumped = ""
        dump(logo, to: &dumped)
        for text in ["\(logo)", String(reflecting: logo), dumped, "\(LogoClient.Lookup.logo(logo))"] {
            #expect(!text.contains("opaque-token"))
            #expect(text.contains("example.com"))
        }
    }

    @Test("a key of the wrong kind is refused", arguments: ["", "sk_", "pk_live_x", "sk_has space", "token"])
    func wrongKeys(value: String) {
        #expect(throws: LogoClient.Error.wrongKey(.secret)) { try LogoClient.Secret(value).check(is: .secret) }
    }

    // MARK: Keychain

    @Test(
        "both keys can be written to, read from and removed from the Keychain",
        .enabled(if: ProcessInfo.processInfo.environment["SENDERMARK_KEYCHAIN_TESTS"] != nil))
    func keychain() throws {
        let keys = LogoClient.KeychainKeyStore(service: "Sendermark tests \(UUID().uuidString)")
        defer { for kind in LogoClient.KeyKind.allCases { try? keys.set(nil, for: kind) } }

        #expect(try keys.key(.secret) == nil)
        try keys.set(LogoClient.Secret(secretKey), for: .secret)
        try keys.set(LogoClient.Secret(publishableKey), for: .publishable)
        #expect(try keys.key(.secret) == LogoClient.Secret(secretKey))
        #expect(try keys.key(.publishable) == LogoClient.Secret(publishableKey))

        try keys.set(LogoClient.Secret(secretKey + "2"), for: .secret)
        #expect(try keys.key(.secret) == LogoClient.Secret(secretKey + "2"))
        #expect(throws: LogoClient.Error.wrongKey(.publishable)) {
            try keys.set(LogoClient.Secret(secretKey), for: .publishable)
        }
        #expect(try keys.key(.publishable) == LogoClient.Secret(publishableKey))

        try keys.set(nil, for: .secret)
        try keys.set(nil, for: .secret)
        #expect(try keys.key(.secret) == nil)
    }

    // MARK: The live service, by hand

    /// The manual check #18 asks for. It runs only when SENDERMARK_LIVE_LOGO_DEV_DOMAIN names a
    /// domain, reads the real secret key from the Keychain, and spends one lookup's credit.
    /// What it prints holds no key and no download address.
    @Test(
        "live: one lookup and one download against Logo.dev",
        .enabled(if: ProcessInfo.processInfo.environment["SENDERMARK_LIVE_LOGO_DEV_DOMAIN"] != nil))
    func live() async throws {
        let domain = ProcessInfo.processInfo.environment["SENDERMARK_LIVE_LOGO_DEV_DOMAIN"] ?? ""
        let client = LogoClient.Client()
        switch try await client.lookup(domain: domain) {
        case .noLogo:
            print("live: \(domain): no logo (404)")
        case .logo(let logo):
            let image = try await client.download(logo)
            print(
                "live: \(domain): 200, etag of \(logo.etag.count) characters, source \(logo.sourceWidth)x\(logo.sourceHeight) "
                    + "\(logo.sourceFormat ?? "unknown format"), credits charged \(logo.creditsCharged.map(String.init) ?? "not stated"), "
                    + "downloaded a PNG of \(image.count) bytes")
            #expect(!image.isEmpty)
        }
    }
}
