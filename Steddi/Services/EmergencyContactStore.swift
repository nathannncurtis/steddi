import Foundation
import Observation
import Security

protocol SecretVault {
    /// Nil means nothing is stored. Any other reason for having no value throws.
    func read() throws -> String?
    func write(_ value: String) throws
    func remove() throws
}

struct KeychainVault: SecretVault {
    struct Failure: Error {
        let status: OSStatus
    }

    let service: String
    let account: String

    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func read() throws -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw Failure(status: errSecDecode)
        }
        return value
    }

    func write(_ value: String) throws {
        // Readable on the lock screen once the iPhone has been unlocked after a restart, and kept in encrypted backups.
        let content: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        var status = SecItemUpdate(item as CFDictionary, content as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(content) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}

/// The one place the emergency contact's phone number is read, changed and removed.
@MainActor
@Observable
final class EmergencyContactStore {
    /// Where versions before the Keychain kept the number.
    static let legacyKey = "steddi.emergencyContact"

    static let shared = EmergencyContactStore(
        vault: KeychainVault(service: "to.nathancurtis.steddi.emergency-contact", account: "phone"),
        defaults: .standard
    )

    /// Empty when there is no contact.
    private(set) var phone = ""
    /// True while the last change is only in memory. The next `reload` tries it again.
    private(set) var hasUnsavedChange = false

    @ObservationIgnored private let vault: any SecretVault
    @ObservationIgnored private let defaults: UserDefaults

    init(vault: any SecretVault, defaults: UserDefaults) {
        self.vault = vault
        self.defaults = defaults
        reload()
    }

    func reload() {
        if hasUnsavedChange {
            save(phone)
            return
        }
        if let old = defaults.string(forKey: Self.legacyKey), !old.isEmpty {
            phone = old
            if store(old) { defaults.removeObject(forKey: Self.legacyKey) }
            return
        }
        // A locked Keychain throws. That is not the same as having no contact, so the known value stays.
        guard let stored = try? vault.read() ?? "" else { return }
        phone = stored
    }

    /// Saves the number, or removes the contact when it is empty. The old copy goes only once the new one is safe.
    @discardableResult
    func save(_ newPhone: String) -> Bool {
        phone = newPhone
        let saved = newPhone.isEmpty ? removeStored() : store(newPhone)
        if saved || newPhone.isEmpty { defaults.removeObject(forKey: Self.legacyKey) }
        hasUnsavedChange = !saved
        return saved
    }

    private func store(_ value: String) -> Bool {
        do {
            try vault.write(value)
            return try vault.read() == value
        } catch {
            return false
        }
    }

    private func removeStored() -> Bool {
        do {
            try vault.remove()
            return true
        } catch {
            return false
        }
    }
}
