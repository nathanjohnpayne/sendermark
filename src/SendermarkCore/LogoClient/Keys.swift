import Foundation
import Security

extension LogoClient {
    /// Where the two Logo.dev keys are kept.
    public protocol KeyStore: Sendable {
        /// The stored key, or nil when none is stored.
        func key(_ kind: KeyKind) throws -> Secret?
        /// Stores the key, replacing any there; nil removes it.
        func set(_ secret: Secret?, for kind: KeyKind) throws
    }

    /// The Keychain, the only place the keys are stored (PRD § Architecture, Secrets). Each key
    /// is a generic password in the login keychain under one service name.
    public struct KeychainKeyStore: KeyStore {
        public let service: String

        public init(service: String = "Sendermark") {
            self.service = service
        }

        public func key(_ kind: KeyKind) throws -> Secret? {
            var query = item(kind)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw LogoClient.Error.keychain(status: status) }
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
                throw LogoClient.Error.wrongKey(kind)
            }
            return Secret(value)
        }

        public func set(_ secret: Secret?, for kind: KeyKind) throws {
            guard let secret else {
                let status = SecItemDelete(item(kind) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw LogoClient.Error.keychain(status: status)
                }
                return
            }
            try secret.check(is: kind)
            let data = Data(secret.value.utf8)
            var status = SecItemUpdate(item(kind) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var new = item(kind)
                new[kSecValueData as String] = data
                new[kSecAttrLabel as String] = "Sendermark: Logo.dev \(kind.rawValue) key"
                status = SecItemAdd(new as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw LogoClient.Error.keychain(status: status) }
        }

        private func item(_ kind: KeyKind) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "logo.dev-\(kind.rawValue)-key",
            ]
        }
    }
}
