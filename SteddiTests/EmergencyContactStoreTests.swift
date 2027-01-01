import Contacts
import Foundation
import Security
import Testing
@testable import Steddi

final class MemoryVault: SecretVault {
    struct Refused: Error {}

    var value: String?
    var refusesChanges = false
    var isLocked = false
    var losesWrites = false

    func read() throws -> String? {
        if isLocked { throw Refused() }
        return value
    }

    func write(_ value: String) throws {
        if isLocked || refusesChanges { throw Refused() }
        if !losesWrites { self.value = value }
    }

    func remove() throws {
        if isLocked || refusesChanges { throw Refused() }
        value = nil
    }
}

@Suite("Emergency contact storage")
@MainActor
struct EmergencyContactStoreTests {
    private let vault = MemoryVault()
    private let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "contact.\(UUID().uuidString)"))
    }

    private var oldCopy: String? { defaults.string(forKey: EmergencyContactStore.legacyKey) }

    private func seedOldCopy(_ value: String) {
        defaults.set(value, forKey: EmergencyContactStore.legacyKey)
    }

    private func launch() -> EmergencyContactStore {
        EmergencyContactStore(vault: vault, defaults: defaults)
    }

    @Test("Updating the app moves the saved contact to the Keychain")
    func moves() {
        seedOldCopy("555-010-0199")
        #expect(launch().phone == "555-010-0199")
        #expect(vault.value == "555-010-0199")
        #expect(oldCopy == nil)
        #expect(launch().phone == "555-010-0199")
    }

    @Test("A failed move keeps the contact and is tried again")
    func moveFails() {
        seedOldCopy("555-010-0199")
        vault.refusesChanges = true
        let store = launch()
        #expect(store.phone == "555-010-0199")
        #expect(oldCopy == "555-010-0199")

        vault.refusesChanges = false
        store.reload()
        #expect(vault.value == "555-010-0199")
        #expect(oldCopy == nil)
    }

    @Test("The old copy stays when the Keychain doesn't give the number back")
    func moveNotConfirmed() {
        seedOldCopy("555-010-0199")
        vault.losesWrites = true
        #expect(launch().phone == "555-010-0199")
        #expect(oldCopy == "555-010-0199")
    }

    @Test("Opened before the first unlock, the contact shows up once the iPhone is unlocked")
    func lockedAtLaunch() {
        vault.value = "555-010-0199"
        vault.isLocked = true
        let store = launch()
        vault.isLocked = false
        store.reload()
        #expect(store.phone == "555-010-0199")
        vault.isLocked = true
        store.reload()
        #expect(store.phone == "555-010-0199")
    }

    @Test("A new number replaces both copies and never touches the preferences")
    func saves() {
        seedOldCopy("555-010-0100")
        vault.refusesChanges = true
        let store = launch()
        vault.refusesChanges = false
        #expect(store.save("555-010-0199"))
        #expect(vault.value == "555-010-0199")
        #expect(oldCopy == nil)
        #expect(launch().phone == "555-010-0199")
    }

    @Test("A number that couldn't be saved still works and is saved on the next try")
    func saveFails() {
        vault.value = "555-010-0100"
        let store = launch()
        vault.refusesChanges = true
        #expect(!store.save("555-010-0199"))
        #expect(store.phone == "555-010-0199")
        #expect(store.hasUnsavedChange)
        #expect(vault.value == "555-010-0100")
        #expect(oldCopy == nil)

        vault.refusesChanges = false
        store.reload()
        #expect(!store.hasUnsavedChange)
        #expect(vault.value == "555-010-0199")
    }

    @Test("A removed contact doesn't come back")
    func removes() {
        seedOldCopy("555-010-0199")
        let store = launch()
        #expect(store.save(""))
        #expect(vault.value == nil)
        #expect(oldCopy == nil)
        #expect(launch().phone.isEmpty)
    }

    @Test("A contact keeps its name and kind of number, and typing over the number drops both")
    func name() {
        let picked = EmergencyContact(phone: "(555) 010-0199", name: "Pat Example", label: "mobile")
        #expect(launch().save(picked))
        let store = launch()
        #expect(store.contact == picked)
        #expect(store.phone == "(555) 010-0199")
        #expect(store.contact.detail == "mobile (555) 010-0199")

        #expect(store.save("555-010-0100"))
        #expect(launch().contact == EmergencyContact(phone: "555-010-0100"))
        #expect(vault.value == "555-010-0100")
        #expect(store.contact.detail == nil)
    }

    @Test("A name that couldn't be saved is saved on the next try")
    func nameSavedLater() {
        let store = launch()
        vault.refusesChanges = true
        let picked = EmergencyContact(phone: "555-010-0199", name: "Pat Example", label: "home")
        #expect(!store.save(picked))
        vault.refusesChanges = false
        store.reload()
        #expect(launch().contact == picked)
    }

    @Test("With a home and a cell number, the one tapped is kept, and only a person with one number is picked at once")
    func picksTheTappedNumber() throws {
        let person = CNMutableContact()
        person.givenName = "Pat"
        person.familyName = "Example"
        person.phoneNumbers = [
            CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "555-010-0100")),
            CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "  555-010-0199 "))
        ]
        #expect(OnboardingContactPicker.hasANumber.evaluate(with: person))
        #expect(!OnboardingContactPicker.hasOneNumber.evaluate(with: person))

        let cell = person.phoneNumbers[1]
        let picked = try #require(OnboardingContactPicker.choice(cell.value, label: cell.label, of: person))
        #expect(picked.phone == "555-010-0199")
        #expect(picked.name?.contains("Pat") == true)
        #expect(picked.label == CNLabeledValue<NSString>.localizedString(forLabel: CNLabelPhoneNumberMobile))

        person.phoneNumbers = [cell]
        #expect(OnboardingContactPicker.hasOneNumber.evaluate(with: person))
        #expect(OnboardingContactPicker.choice(nil, label: nil, of: person) == nil)
    }

    @Test("The Keychain keeps, changes and removes a number, readable after the first unlock")
    func keychain() throws {
        let service = "steddi.tests.\(UUID().uuidString)"
        let keychain = KeychainVault(service: service, account: "phone")
        defer { try? keychain.remove() }
        #expect(try keychain.read() == nil)
        try keychain.write("555-010-0100")
        try keychain.write("555-010-0199")
        #expect(try keychain.read() == "555-010-0199")

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #expect(status == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        let access = attributes[kSecAttrAccessible as String] as? String
        let afterFirstUnlock = kSecAttrAccessibleAfterFirstUnlock as String
        #expect(access == afterFirstUnlock)

        try keychain.remove()
        #expect(try keychain.read() == nil)
        try keychain.remove()
    }
}
