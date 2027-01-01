import SwiftUI
import CoreLocation
import UIKit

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

/// Whether Emergency is open during a drive. Kept outside the views, because CarPlay connecting or
/// disconnecting swaps the driving screen, and turning the car off must not close Emergency.
@MainActor
@Observable
final class DriveEmergencyScreen {
    static let shared = DriveEmergencyScreen()
    static let buttonHint = "Opens calls for help and your location. The drive keeps going."

    struct Visit: Identifiable, Equatable {
        let id = UUID()
        /// Opened while driving, so the turn card stays in view above it.
        var leavesTurnInView = false
    }

    /// Above this the car is moving, not rolling up to a stop.
    static let movingMPS = 2.24
    static let partHeight = 0.66

    private(set) var visit: Visit?

    /// `speed` is nil where no turn card is on this screen. The height is settled once, here.
    func open(speed: Double? = nil) {
        visit = Visit(leavesTurnInView: (speed ?? 0) > Self.movingMPS)
    }

    func close() { visit = nil }
}

struct EmergencyView: View {
    /// The second tap of a double tap on SOS would land on this screen, so it ignores touches while it slides in.
    private static let settleTime: Duration = .milliseconds(700)

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(LocationService.self) private var locationService: LocationService?
    @Environment(DriveSession.self) private var session: DriveSession?
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @State private var showContactSetup = false
    @State private var failedAction: FailedAction?
    @State private var acceptsTouches = false
    @State private var held: EmergencyPosition?

    private struct FailedAction {
        let message: String
    }

    private let contactStore = EmergencyContactStore.shared
    /// A number too short to dial counts as none.
    private var emergencyContact: String {
        EmergencyActions.isComplete(contactStore.phone) ? contactStore.phone : ""
    }
    private var coordinate: CLLocationCoordinate2D? { held?.coordinate ?? LastKnownLocation.current }
    private var notice: EmergencyLocationNotice? {
        EmergencyLocationNotice.current(
            status: locationService?.authorizationStatus,
            isReducedAccuracy: locationService?.isReducedAccuracy ?? false,
            hasPosition: coordinate != nil
        )
    }
    private func helpMessage(now: Date) -> String {
        EmergencyActions.helpMessage(
            coordinate: coordinate, measuredAt: held?.measuredAt, accuracy: held?.accuracy,
            road: roadLine(now: now), now: now
        )
    }
    private func roadLine(now: Date) -> String? {
        EmergencyActions.roadLine(session?.roads.sighting, at: held?.coordinate, now: now)
    }
    private var servicesNumber: String {
        EmergencyActions.servicesNumber(region: Locale.current.region?.identifier)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    servicesButton
                    // A position goes stale when fixes stop, and nothing else redraws the card then.
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        locationCard(now: context.date)
                    }
                    contactSection
                    if EmergencyActions.offersRoadside(region: Locale.current.region?.identifier) { roadsideButton }
                    nearbyServicesCard
                }
                .padding()
                .allowsHitTesting(acceptsTouches)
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
        .onAppear {
            contactStore.reload()
            locationService?.wantsBestPosition = true
        }
        .onDisappear {
            locationService?.wantsBestPosition = false
            session?.endHush()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            session?.endHush()
        }
        .task {
            try? await Task.sleep(for: Self.settleTime)
            acceptsTouches = true
        }
        .onChange(of: locationService?.currentLocation, initial: true) { _, fix in
            guard let fix else { return }
            if held == nil { held = EmergencyPosition(fix) } else { held?.take(fix) }
        }
        .onChange(of: isLocationAllowed, initial: true) { _, isAllowed in
            if isAllowed { locationService?.startUpdating() }
        }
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

    private func locationCard(now: Date) -> some View {
        VStack(spacing: 14) {
            if let coordinate {
                VStack(spacing: 6) {
                    if let road = roadLine(now: now) {
                        Text(road)
                            .font(SteddiTheme.heading(20))
                            .foregroundStyle(SteddiTheme.textPrimary)
                            .multilineTextAlignment(.center)
                    }
                    Text(EmergencyActions.positionTitle(
                        measuredAt: held?.measuredAt, accuracy: held?.accuracy, now: now
                    ))
                        .font(SteddiTheme.heading(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Text(EmergencyActions.coordinateText(coordinate))
                        .font(SteddiTheme.mono(17))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .textSelection(.enabled)
                    if let held {
                        Text(EmergencyActions.closeness(held.accuracy))
                            .font(SteddiTheme.body(15))
                            .foregroundStyle(SteddiTheme.textPrimary)
                        Text("Measured at \(held.measuredAt.formatted(date: .omitted, time: .shortened))")
                            .font(SteddiTheme.body(13))
                            .foregroundStyle(SteddiTheme.textSecondary)
                    }
                }
            } else if isLocationAllowed {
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

            if let notice { noticeView(notice) }

            Button {
                text(emergencyContact)
            } label: {
                actionLabel(textTitle, icon: "message.fill")
            }
            .buttonStyle(.steddiPrimary)
            .accessibilityHint(
                coordinate == nil
                    ? "Opens a text that asks for help, without your coordinates."
                    : "Opens a text with your coordinates. A text can go out where data doesn't work."
            )

            ShareLink(item: helpMessage(now: now)) {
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

    private var isLocationAllowed: Bool {
        let status = locationService?.authorizationStatus
        return status == .authorizedWhenInUse || status == .authorizedAlways
    }

    private var textTitle: String {
        switch (coordinate == nil, emergencyContact.isEmpty) {
        case (true, true): return "Text for Help"
        case (true, false): return "Text \(contactStore.contact.name ?? "Contact") for Help"
        case (false, true): return "Text My Location"
        case (false, false):
            return contactStore.contact.name.map { "Text \($0) My Location" } ?? "Text My Location to Contact"
        }
    }

    private func noticeView(_ notice: EmergencyLocationNotice) -> some View {
        VStack(spacing: 8) {
            Label(notice.title, systemImage: "location.slash.fill")
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.warmRedText)
            Text(notice.detail)
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
            Button {
                fix(notice)
            } label: {
                Text(notice.buttonTitle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .multilineTextAlignment(.center)
    }

    // MARK: - Contact

    @ViewBuilder
    private var contactSection: some View {
        if emergencyContact.isEmpty {
            Button {
                showContactSetup = true
            } label: {
                Label("Add Emergency Contact", systemImage: "person.crop.circle.badge.plus")
                    .font(.body)
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            HStack(spacing: 20) {
                Button {
                    call(emergencyContact)
                } label: {
                    secondaryLabel(
                        "Call \(contactStore.contact.name ?? emergencyContact)", icon: "phone.fill",
                        detail: contactStore.contact.detail
                    )
                }
                .accessibilityLabel("Call \(contactStore.contact.name ?? "your emergency contact")")
                .accessibilityValue(contactStore.contact.detail ?? "")

                Button {
                    showContactSetup = true
                } label: {
                    Image(systemName: "pencil")
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(width: 52, height: 60)
                        .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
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
            session?.hushForMaps()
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

    private func secondaryLabel(_ title: String, icon: String, detail: String? = nil) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(SteddiTheme.textSecondary)
                }
            }
        } icon: {
            Image(systemName: icon)
        }
            .font(.body.weight(.medium))
            .foregroundStyle(SteddiTheme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 28)
            .padding(.vertical, 16)
            .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
    }

    // MARK: - Actions

    private func fix(_ notice: EmergencyLocationNotice) {
        switch notice.fix {
        case .askPermission:
            locationService?.requestPermission()
        case .openSettings:
            open(URL(string: UIApplication.openSettingsURLString), orSay: "Open the Settings app and find Steddi.")
        }
    }

    private func call(_ phone: String) {
        let url = EmergencyActions.callURL(phone)
        open(url, orSay: url == nil
            ? "\(phone) isn't a phone number. Change your emergency contact."
            : "This device can't make calls. The number is \(phone).")
    }

    private func text(_ phone: String) {
        open(
            EmergencyActions.textURL(to: phone, message: helpMessage(now: Date())),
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
            guard !accepted else { return }
            session?.endHush()
            failedAction = FailedAction(message: message)
        }
    }
}

/// Add, change or remove the emergency contact. Used from Settings and the emergency screen.
struct EmergencyContactView: View {
    @State private var showPicker = false

    private let contactStore = EmergencyContactStore.shared
    private var emergencyContact: String { contactStore.phone }

    var body: some View {
        SteddiForm {
            Section {
                if let name = contactStore.contact.name {
                    LabeledContent(name, value: contactStore.contact.label ?? "")
                }
                TextField("Phone number", text: Binding(
                    get: { contactStore.phone },
                    // The field also reports the number it already shows, which must not drop the name.
                    set: { if $0 != contactStore.phone { contactStore.save($0) } }
                ))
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
                } else if !emergencyContact.isEmpty, !EmergencyActions.isComplete(emergencyContact) {
                    Text("This number is too short to call. Enter at least \(EmergencyActions.leastDigits) digits.")
                } else {
                    Text("Steddi calls or texts this number only when you tap it, and sends it to no one.")
                }
            }

            if !emergencyContact.isEmpty {
                Section {
                    Button("Remove Contact", role: .destructive) { contactStore.save("") }
                        .foregroundStyle(SteddiTheme.warmRedText)
                }
            }
        }
        .onAppear { contactStore.reload() }
        .navigationTitle("Emergency Contact")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            OnboardingContactPicker { contact in
                showPicker = false
                if let contact { contactStore.save(contact) }
            }
            .ignoresSafeArea()
        }
    }
}

#Preview {
    EmergencyView()
}
