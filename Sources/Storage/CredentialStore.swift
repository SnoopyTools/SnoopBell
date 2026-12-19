import Foundation
import Security

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown"
        return "Keychain error \(status): \(detail)"
    }
}

/// Minimal generic-password Keychain wrapper. Items are only readable after
/// the first unlock and never leave this device (no iCloud Keychain sync).
enum Keychain {
    static let service = "com.snoopytools.snoopbell"

    private static func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func set(_ value: String, for account: String) throws {
        let data = Data(value.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery(account) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(account)
            add.merge(update) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func get(_ account: String) throws -> String? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }
}

/// Stores the account email + password (the API has no refresh token, so the
/// password is needed to sign in again) and a stable per-install app serial.
struct CredentialStore {
    private enum Account {
        static let email = "email"
        static let password = "password"
        static let appSn = "appSn"
    }

    func loadLogin() throws -> (email: String, password: String)? {
        guard let email = try Keychain.get(Account.email),
              let password = try Keychain.get(Account.password),
              !email.isEmpty, !password.isEmpty else { return nil }
        return (email, password)
    }

    func saveLogin(email: String, password: String) throws {
        try Keychain.set(email, for: Account.email)
        try Keychain.set(password, for: Account.password)
    }

    func deleteLogin() {
        Keychain.delete(Account.email)
        Keychain.delete(Account.password)
    }

    func loadOrCreateAppSn() throws -> String {
        if let existing = try Keychain.get(Account.appSn), !existing.isEmpty {
            return existing
        }
        let fresh = "APK_" + UUID().uuidString.lowercased()
        try Keychain.set(fresh, for: Account.appSn)
        return fresh
    }
}
