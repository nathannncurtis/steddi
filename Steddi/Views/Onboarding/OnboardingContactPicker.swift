import SwiftUI
import ContactsUI
import Contacts

/// iOS's contact picker. It needs no permission, because Steddi gets only what the driver taps.
/// A person with one number is picked at once; with several, the driver taps the right one.
struct OnboardingContactPicker: UIViewControllerRepresentable {
    /// Called with the choice, or `nil` on cancel.
    var onPicked: @MainActor (EmergencyContact?) -> Void

    static let hasANumber = NSPredicate(format: "phoneNumbers.@count > 0")
    static let hasOneNumber = NSPredicate(format: "phoneNumbers.@count == 1")

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = Self.hasANumber
        picker.predicateForSelectionOfContact = Self.hasOneNumber
        picker.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", CNContactPhoneNumbersKey)
        return picker
    }

    func updateUIViewController(_ uiViewController: CNContactPickerViewController, context: Context) {}

    nonisolated static func choice(_ number: CNPhoneNumber?, label: String?, of contact: CNContact) -> EmergencyContact? {
        let phone = (number?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phone.isEmpty else { return nil }
        let kind = label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) }
        return EmergencyContact(phone: phone, name: name(of: contact), label: kind?.isEmpty == false ? kind : nil)
    }

    /// Reading a field iOS did not hand over stops the app, so each is checked first.
    private nonisolated static func name(of contact: CNContact) -> String? {
        let fullName = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
        if contact.areKeysAvailable([fullName]),
           let name = CNContactFormatter.string(from: contact, style: .fullName), !name.isEmpty {
            return name
        }
        guard contact.isKeyAvailable(CNContactOrganizationNameKey), !contact.organizationName.isEmpty else { return nil }
        return contact.organizationName
    }

    /// Delegate callbacks arrive on the main thread from UIKit, but the protocol
    /// itself isn't main-actor-isolated, so the methods are `nonisolated` and hop
    /// onto the main actor before touching the SwiftUI-facing closure.
    final class Coordinator: NSObject, CNContactPickerDelegate {
        private let onPicked: @MainActor (EmergencyContact?) -> Void

        init(onPicked: @escaping @MainActor (EmergencyContact?) -> Void) {
            self.onPicked = onPicked
        }

        nonisolated func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let number = contact.phoneNumbers.first
            finish(OnboardingContactPicker.choice(number?.value, label: number?.label, of: contact))
        }

        nonisolated func contactPicker(
            _ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty
        ) {
            finish(OnboardingContactPicker.choice(
                contactProperty.value as? CNPhoneNumber, label: contactProperty.label, of: contactProperty.contact
            ))
        }

        nonisolated func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
            finish(nil)
        }

        private nonisolated func finish(_ contact: EmergencyContact?) {
            let cb = onPicked
            Task { @MainActor in cb(contact) }
        }
    }
}
