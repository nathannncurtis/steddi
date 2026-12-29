import SwiftUI
import CoreLocation

/// Opens the emergency screen in one tap. Drop it into any toolbar, menu or overlay.
struct EmergencyButton: View {
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Label("Emergency", systemImage: "sos")
        }
        .accessibilityHint("Share your location or call for help.")
        .sheet(isPresented: $isPresented) {
            EmergencyView()
        }
    }
}

struct EmergencyView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(LocationService.self) private var locationService: LocationService?
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @State private var showContactSetup = false
    @State private var failedAction: FailedAction?

    private struct FailedAction {
        let message: String
    }

    private let contactStore = EmergencyContactStore.shared
    private var emergencyContact: String { contactStore.phone }
    private var location: CLLocation? { locationService?.currentLocation }
    private var coordinate: CLLocationCoordinate2D? { location?.coordinate ?? LastKnownLocation.current }
    private var helpMessage: String {
        EmergencyActions.helpMessage(coordinate: coordinate, measuredAt: location?.timestamp)
    }
    private var servicesNumber: String {
        EmergencyActions.servicesNumber(region: Locale.current.region?.identifier)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    servicesButton
                    locationCard
                    contactSection
                    nearbyServicesCard
                    roadsideButton
                }
                .padding()
            }
            .background(SteddiTheme.surfacePrimary)
            .navigationTitle("Emergency")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(SteddiTheme.accent)
                }
            }
            .navigationDestination(isPresented: $showContactSetup) {
                EmergencyContactView()
            }
            .alert(
                "That didn't open",
                isPresented: Binding(get: { failedAction != nil }, set: { if !$0 { failedAction = nil } }),
                presenting: failedAction
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { action in
                Text(action.message)
            }
        }
        .onAppear { contactStore.reload() }
        .preferredColorScheme((ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme)
    }

    // MARK: - Emergency services

    private var servicesButton: some View {
        Button {
            call(servicesNumber)
        } label: {
            actionLabel("Call \(servicesNumber)", icon: "sos")
        }
        .buttonStyle(.steddiDestructive)
        .accessibilityLabel("Call emergency services")
        .accessibilityHint("Dials \(servicesNumber).")
    }

    // MARK: - Location

    private var locationCard: some View {
        VStack(spacing: 14) {
            if let coordinate {
                VStack(spacing: 6) {
                    Text("Your location")
                        .font(SteddiTheme.heading(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Text(EmergencyActions.coordinateText(coordinate))
                        .font(SteddiTheme.mono(17))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .textSelection(.enabled)
                    if let measuredAt = location?.timestamp {
                        Text("Measured at \(measuredAt.formatted(date: .omitted, time: .shortened))")
                            .font(SteddiTheme.body(13))
                            .foregroundStyle(SteddiTheme.textSecondary)
                    }
                }
            } else {
                VStack(spacing: 6) {
                    Text("Looking for your location")
                        .font(SteddiTheme.heading(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Text("Calls and texts work now. Your location is added to the message once it's found.")
                        .font(SteddiTheme.body(13))
                        .foregroundStyle(SteddiTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
            }

            Button {
                text(emergencyContact)
            } label: {
                actionLabel(
                    emergencyContact.isEmpty ? "Text My Location" : "Text My Location to Contact",
                    icon: "message.fill"
                )
            }
            .buttonStyle(.steddiPrimary)
            .accessibilityHint("Opens a text with your coordinates. A text can go out where data doesn't work.")

            ShareLink(item: helpMessage) {
                Label("Share Another Way", systemImage: "square.and.arrow.up")
                    .font(.body.weight(.medium))
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusCard))
    }

    // MARK: - Contact

    @ViewBuilder
    private var contactSection: some View {
        if emergencyContact.isEmpty {
            Button {
                showContactSetup = true
            } label: {
                secondaryLabel("Add Emergency Contact", icon: "person.crop.circle.badge.plus")
            }
            .buttonStyle(.steddiPress)
        } else {
            HStack(spacing: 8) {
                Button {
                    call(emergencyContact)
                } label: {
                    secondaryLabel("Call \(emergencyContact)", icon: "phone.fill")
                }
                .accessibilityLabel("Call your emergency contact")

                Button {
                    showContactSetup = true
                } label: {
                    Image(systemName: "pencil")
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(width: 52, height: 60)
                        .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityLabel("Change emergency contact")
            }
            .buttonStyle(.steddiPress)
        }
    }

    // MARK: - Nearby services

    private var nearbyServicesCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Nearby")
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
                .padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)

            nearbyRow(icon: "cross.fill", label: "Hospitals", query: "hospital")
            rowDivider
            nearbyRow(icon: "wrench.and.screwdriver.fill", label: "Auto repair", query: "auto repair")
            rowDivider
            nearbyRow(icon: "fuelpump.fill", label: "Gas stations", query: "gas station")
            rowDivider
            nearbyRow(icon: "cup.and.saucer.fill", label: "Rest stops", query: "rest area")
        }
        .padding(20)
        .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusCard))
    }

    private var rowDivider: some View {
        Divider()
            .overlay(SteddiTheme.textMuted.opacity(0.15))
            .padding(.leading, 40)
    }

    private func nearbyRow(icon: String, label: String, query: String) -> some View {
        Button {
            open(
                EmergencyActions.nearbyURL(query, coordinate: coordinate),
                orSay: "Steddi couldn't open Apple Maps."
            )
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                Text(label)
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.caption)
                    .foregroundStyle(SteddiTheme.textMuted)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Find \(label.lowercased()) nearby")
        .accessibilityHint("Opens Apple Maps.")
    }

    private var roadsideButton: some View {
        Button {
            call(EmergencyActions.roadsideNumber)
        } label: {
            secondaryLabel("Call AAA Roadside Assistance", icon: "car.side.fill")
        }
        .buttonStyle(.steddiPress)
    }

    // MARK: - Labels

    private func actionLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 28)
            .padding(.vertical, 16)
    }

    private func secondaryLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.body.weight(.medium))
            .foregroundStyle(SteddiTheme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 28)
            .padding(.vertical, 16)
            .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Actions

    private func call(_ phone: String) {
        open(EmergencyActions.callURL(phone), orSay: "This device can't make calls. The number is \(phone).")
    }

    private func text(_ phone: String) {
        open(
            EmergencyActions.textURL(to: phone, message: helpMessage),
            orSay: "This device can't send texts. Use Share Another Way."
        )
    }

    private func open(_ url: URL?, orSay message: String) {
        guard let url else {
            failedAction = FailedAction(message: message)
            return
        }
        HapticService.shared.notify(.warning)
        openURL(url) { accepted in
            if !accepted { failedAction = FailedAction(message: message) }
        }
    }
}

/// Add, change or remove the emergency contact. Used from Settings and the emergency screen.
struct EmergencyContactView: View {
    @State private var showPicker = false

    private let contactStore = EmergencyContactStore.shared
    private var emergencyContact: String { contactStore.phone }

    var body: some View {
        Form {
            Section {
                TextField("Phone number", text: Binding(get: { contactStore.phone }, set: { contactStore.save($0) }))
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                Button {
                    showPicker = true
                } label: {
                    Label("Choose from Contacts", systemImage: "person.crop.circle")
                }
            } footer: {
                if contactStore.hasUnsavedChange {
                    Text("Steddi couldn't save this change yet. It tries again when you open this screen.")
                } else if !emergencyContact.isEmpty, EmergencyActions.dialable(emergencyContact) == nil {
                    Text("Enter a phone number that can be dialed.")
                } else {
                    Text("Steddi calls or texts this number only when you tap it. It stays on this iPhone.")
                }
            }

            if !emergencyContact.isEmpty {
                Section {
                    Button("Remove Contact", role: .destructive) { contactStore.save("") }
                }
            }
        }
        .onAppear { contactStore.reload() }
        .navigationTitle("Emergency Contact")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            OnboardingContactPicker { phone in
                showPicker = false
                if let phone { contactStore.save(phone) }
            }
            .ignoresSafeArea()
        }
    }
}

#Preview {
    EmergencyView()
}
