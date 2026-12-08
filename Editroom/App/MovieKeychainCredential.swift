import Foundation
import Security

@MainActor
struct MovieKeychainCredential {
    struct Failure: Error {
        let status: OSStatus
    }

    let service: String
    let account: String

    private var selectionKey: String { "\(service).keychainAccount.\(account)" }
    private var selectedAccount: String { UserDefaults.standard.string(forKey: selectionKey) ?? account }

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    func read() throws -> Data? {
        var lookup = query(account: selectedAccount)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = Self.withoutPrompt { SecItemCopyMatching(lookup as CFDictionary, &value) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = value as? Data else { throw Failure(status: errSecDecode) }
        return data
    }

    func save(_ data: Data) throws {
        let previous = selectedAccount
        let target: String
        do {
            _ = try read()
            target = previous
        } catch let error as Failure {
            guard [errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed].contains(error.status)
            else { throw error }
            // A locally signed upgrade may lack access to an item created by its predecessor.
            target = "\(account):\(UUID().uuidString)"
        }
        let match = query(account: target)
        let values = [kSecValueData as String: data]
        let status = Self.withoutPrompt {
            if previous == target {
                let updated = SecItemUpdate(match as CFDictionary, values as CFDictionary)
                if updated != errSecItemNotFound { return updated }
            }
            return SecItemAdd(match.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
        if target != previous { UserDefaults.standard.set(target, forKey: selectionKey) }
    }

    func clear() {
        _ = Self.withoutPrompt { SecItemDelete(query(account: selectedAccount) as CFDictionary) }
    }

    private static func withoutPrompt(_ operation: () -> OSStatus) -> OSStatus {
        // The file-based login keychain reads this process setting for its ACL dialogs.
        var previous: DarwinBoolean = true
        let previousStatus = SecKeychainGetUserInteractionAllowed(&previous)
        guard previousStatus == errSecSuccess else { return previousStatus }
        let status = SecKeychainSetUserInteractionAllowed(false)
        guard status == errSecSuccess else { return status }
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return operation()
    }
}
