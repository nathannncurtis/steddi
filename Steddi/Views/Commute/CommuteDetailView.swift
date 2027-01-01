import SwiftUI
import SwiftData

struct CommuteDetailView: View {
    @Bindable var commute: Commute
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(RerouteDefaults.thresholdKey) private var defaultPercentage = RerouteDefaults.standardPercentage
    @AppStorage(RerouteDefaults.floorKey) private var defaultFloorMinutes = RerouteDefaults.standardFloorMinutes
    @AppStorage(RoutePreferenceDefaultsKey.avoidsTolls) private var defaultAvoidsTolls = false
    @AppStorage(RoutePreferenceDefaultsKey.avoidsHighways) private var defaultAvoidsHighways = false
    @AppStorage(CommuteNotificationService.globalEnabledKey) private var alertsEnabledInSettings = true

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(OfflineCacheService.self) private var offlineCacheService
    @Environment(CommuteNotificationService.self) private var notificationService: CommuteNotificationService?
    @Environment(DriveSession.self) private var session: DriveSession?
    @Environment(\.openURL) private var openURL

    @State private var commuteDeletion: DeletionRequest?
    @State private var routeDeletion: DeletionRequest?
    @State private var showAddRoute = false
    @State private var editingPlace: CommuteEnd?
    @State private var pickedPlace: PlaceChange?
    @State private var placeChange: PlaceChange?
    @State private var problem: String?
    /// Reading a commute after its delete is saved crashes, so the page stops drawing it first.
    @State private var isDeleted = false
    @State private var usualTimes: [UUID: UsualTime.Estimate] = [:]

    private struct PlaceChange {
        let endpoint: CommuteEnd
        let place: PickedPlace
    }

    var body: some View {
        let _ = accentColor
        if isDeleted {
            Color.clear
        } else {
            editor
        }
    }

    private var editor: some View {
        Form {
            placesSection
            routesSection(.originToDestination)
            routesSection(.destinationToOrigin)
            planRouteSection
            preferencesSection
            rerouteSection
            scheduleSection
            alertsSection

            Section {
                Toggle("Active", isOn: $commute.isActive)
            } footer: {
                Text("Turn this off to pause a commute. It gets no alerts, and the widget, Siri and CarPlay skip it. Its routes stay saved.")
            }

            Section {
                Button("Delete Commute", role: .destructive) {
                    commuteDeletion = CommuteEditing.deletionRequest(
                        for: commute, isDriving: session?.drive?.context.commuteID == commute.id
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(commute.name)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: saveAndRearmAlerts)
        .onChange(of: commute.scheduleKey) { commute.scheduleChangedAt = Date() }
        .task(id: commute.orderedRoutes.map(\.id)) { findUsualTimes() }
        .task { await notificationService?.refreshAuthorizationStatus() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await notificationService?.refreshAuthorizationStatus() }
        }
        .confirmsDeletion(of: $commuteDeletion) { _ in deleteCommute() }
        .confirmsDeletion(of: $routeDeletion) { id in
            CommuteEditing.deleteRoute(id, from: commute, context: modelContext, downloads: offlineCacheService)
        }
        .confirmationDialog(
            "Your saved routes don't go to the new place",
            isPresented: Binding(get: { placeChange != nil }, set: { if !$0 { placeChange = nil } }),
            titleVisibility: .visible,
            presenting: placeChange
        ) { change in
            Button("Change Place and Delete Routes", role: .destructive) { apply(change, deletingRoutes: true) }
            Button("Change Place and Keep Routes") { apply(change, deletingRoutes: false) }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            Text("They lead to the old place. Keep them only if they still work for \(change.place.name).")
        }
        .alert(
            "That didn't work",
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
            presenting: problem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .sheet(isPresented: $showAddRoute) {
            RoutePlannerView(commute: commute)
        }
        .sheet(item: $editingPlace, onDismiss: reviewPickedPlace) { endpoint in
            LocationPickerView(title: endpoint.pickerTitle) { place in
                pickedPlace = PlaceChange(endpoint: endpoint, place: place)
            }
        }
    }

    // MARK: - Places

    private var placesSection: some View {
        Section {
            TextField("Name", text: $commute.name)
            placeRow("Origin", place: commute.origin, endpoint: .origin)
            placeRow("Destination", place: commute.destination, endpoint: .destination)
        } footer: {
            if commute.origin == nil || commute.destination == nil {
                Text("Pick both places to start this commute.")
            }
        }
    }

    private func placeRow(_ title: String, place: PinnedLocation?, endpoint: CommuteEnd) -> some View {
        Button {
            editingPlace = endpoint
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                Text(place?.name ?? "Select")
                    .foregroundStyle(place != nil ? SteddiTheme.accent : .secondary)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private func reviewPickedPlace() {
        guard let change = pickedPlace else { return }
        pickedPlace = nil
        if let other = commute.place(at: change.endpoint.other), change.place.isSameSpot(as: other.coordinate) {
            problem = "\(change.place.name) is already the other end of this commute. Pick a different place."
            return
        }
        let current = commute.place(at: change.endpoint)
        if CommuteEditing.routesLeftBehind(by: change.place.coordinate, replacing: current, in: commute).isEmpty {
            apply(change, deletingRoutes: false)
        } else {
            placeChange = change
        }
    }

    private func apply(_ change: PlaceChange, deletingRoutes: Bool) {
        if deletingRoutes {
            CommuteEditing.remove(
                commute.orderedRoutes, from: commute, context: modelContext, downloads: offlineCacheService
            )
        }
        commute.setPlace(change.place.savedPlace(in: modelContext), at: change.endpoint)
    }

    private func placeName(for direction: CommuteDirection) -> String {
        direction == .originToDestination
            ? commute.destination?.name ?? "Destination"
            : commute.origin?.name ?? "Origin"
    }

    // MARK: - Routes

    @ViewBuilder
    private func routesSection(_ direction: CommuteDirection) -> some View {
        let routes = commute.orderedRoutes(for: direction)
        Section {
            if routes.isEmpty {
                Text("No saved route. Steddi uses the fastest one.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(routes.enumerated()), id: \.element.id) { index, route in
                routeRow(route, position: index)
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Delete") {
                            routeDeletion = CommuteEditing.deletionRequest(
                                for: route, isDriving: session?.drive?.plan.savedRouteID == route.id
                            )
                        }
                        .tint(.red)
                    }
            }
            .onMove { source, destination in
                CommuteEditing.moveRoutes(in: commute, direction: direction, from: source, to: destination)
            }
        } header: {
            Text("Routes to \(placeName(for: direction))")
        } footer: {
            if routes.count > 1 {
                Text("Steddi drives the starred route and suggests the others when they save enough time. Drag to change the order.")
            }
        }
    }

    private var planRouteSection: some View {
        Section {
            Button {
                showAddRoute = true
            } label: {
                Label("Plan a route", systemImage: "map")
            }
        }
    }

    private func routeRow(_ route: Route, position: Int) -> some View {
        let isDownloaded = offlineCacheService.downloadedRouteIDs.contains(route.id)
        return HStack {
            Group {
                if position == 0 {
                    Image(systemName: "star.fill")
                        .foregroundStyle(SteddiTheme.amberText)
                        .accessibilityLabel("Preferred")
                } else {
                    Text("#\(position + 1)")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption.weight(.medium))
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(route.name ?? "Route \(position + 1)")
                    .font(.body)
                HStack(spacing: 8) {
                    badge(
                        route.source == .recorded ? "Recorded" : "Planned",
                        text: route.source == .recorded
                            ? SteddiTheme.contrastingForeground(on: SteddiTheme.sageRGB)
                            : SteddiTheme.onAccent,
                        fill: route.source == .recorded ? SteddiTheme.sage : SteddiTheme.accentBrand
                    )
                    if isDownloaded {
                        badge("Offline", text: SteddiTheme.onAccent, fill: SteddiTheme.accentBrand)
                    }
                    if let usual = usualTimes[route.id]?.text {
                        let sentence: String = usual.prefix(1).uppercased() + usual.dropFirst()
                        Text(sentence)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            Button {
                toggleDownload(route)
            } label: {
                Image(systemName: isDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(isDownloaded ? SteddiTheme.accent : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDownloaded ? "Remove offline copy" : "Save for offline use")
        }
    }

    private func findUsualTimes() {
        let now = Date()
        usualTimes = commute.orderedRoutes.reduce(into: [:]) { times, route in
            times[route.id] = UsualTime.estimate(for: route, in: modelContext, now: now)
        }
    }

    private func badge(_ label: String, text: Color, fill: Color) -> some View {
        Text(label)
            .font(.caption2)
            .foregroundStyle(text)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(fill, in: Capsule())
    }

    private func toggleDownload(_ route: Route) {
        if offlineCacheService.downloadedRouteIDs.contains(route.id) {
            offlineCacheService.deleteDownloadedRoute(route)
            return
        }
        do {
            try offlineCacheService.downloadRoute(route)
            Task { await SavedRouteTurns.live.update(route) }
        } catch {
            problem = "Steddi couldn't save this route for offline use. Check that your iPhone has free space."
        }
    }

    // MARK: - Route Preferences

    private var preferencesSection: some View {
        Section {
            avoidPicker("Tolls", selection: $commute.avoidsTolls, settingsValue: defaultAvoidsTolls)
            avoidPicker("Highways", selection: $commute.avoidsHighways, settingsValue: defaultAvoidsHighways)
            Toggle("Start without the route preview", isOn: Binding(
                get: { commute.skipRoutePreview ?? false },
                set: { commute.skipRoutePreview = $0 }
            ))
        } header: {
            Text("Route Preferences")
        } footer: {
            Text("Used when Steddi picks the route. A route you saved is driven as saved, and always starts right away.")
        }
    }

    private func avoidPicker(_ title: String, selection: Binding<Bool?>, settingsValue: Bool) -> some View {
        Picker(title, selection: selection) {
            Text("Same as Settings (\(settingsValue ? "avoid" : "allow"))").tag(Bool?.none)
            Text("Avoid").tag(Bool?.some(true))
            Text("Allow").tag(Bool?.some(false))
        }
    }

    // MARK: - Reroute Suggestions

    private var rerouteSection: some View {
        let settings = RerouteDefaults(percentage: defaultPercentage, floorMinutes: defaultFloorMinutes)
        return Section {
            Toggle("Same as Settings", isOn: Binding(
                get: { followsSettings },
                set: { follow in
                    commute.thresholdPercentage = follow ? RerouteDefaults.followsSettings : defaultPercentage
                    commute.hardMinuteFloor = follow ? nil : defaultFloorMinutes
                }
            ))
            if followsSettings {
                RerouteExamplesView(settings: settings)
            } else {
                RerouteSensitivityControls(
                    percentage: $commute.thresholdPercentage,
                    floorMinutes: Binding(
                        get: { commute.hardMinuteFloor ?? defaultFloorMinutes },
                        set: { commute.hardMinuteFloor = $0 }
                    )
                )
            }
        } header: {
            Text("Reroute Suggestions")
        }
    }

    private var followsSettings: Bool {
        commute.thresholdPercentage <= RerouteDefaults.followsSettings
    }

    // MARK: - Schedule

    private var usesSchedule: Binding<Bool> {
        Binding(
            get: { commute.scheduleToDestDays != nil || commute.scheduleToOriginDays != nil },
            set: { isOn in
                commute.scheduleToDestDays = isOn ? "2,3,4,5,6" : nil
                commute.scheduleToDestStartHour = isOn ? 6 : nil
                commute.scheduleToDestEndHour = isOn ? 10 : nil
                commute.scheduleToOriginDays = isOn ? "2,3,4,5,6" : nil
                commute.scheduleToOriginStartHour = isOn ? 15 : nil
                commute.scheduleToOriginEndHour = isOn ? 19 : nil
            }
        )
    }

    private var scheduleSection: some View {
        Section {
            Toggle("Use a schedule", isOn: usesSchedule.animation())
                .onChange(of: usesSchedule.wrappedValue) { _, isOn in
                    if isOn { askForAlertsIfNeeded() }
                }
            if usesSchedule.wrappedValue {
                scheduleRule(
                    .originToDestination,
                    days: $commute.scheduleToDestDays,
                    start: $commute.scheduleToDestStartHour,
                    end: $commute.scheduleToDestEndHour,
                    fallback: 6...10
                )
                scheduleRule(
                    .destinationToOrigin,
                    days: $commute.scheduleToOriginDays,
                    start: $commute.scheduleToOriginStartHour,
                    end: $commute.scheduleToOriginEndHour,
                    fallback: 15...19
                )
            }
        } header: {
            Text("Schedule")
        } footer: {
            Text("Tells Steddi which way you're going when you aren't near either place, and when to check traffic.")
        }
    }

    private func scheduleRule(
        _ direction: CommuteDirection,
        days: Binding<String?>,
        start: Binding<Int?>,
        end: Binding<Int?>,
        fallback: ClosedRange<Int>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("To \(placeName(for: direction))")
                .font(.subheadline.weight(.semibold))
            DaysOfWeekPicker(selected: Binding(
                get: { CommuteEditing.days(from: days.wrappedValue) },
                set: { days.wrappedValue = CommuteEditing.stored($0) }
            ))
            hourRange(start: start, end: end, fallback: fallback)
        }
        .padding(.vertical, 4)
    }

    /// The picker shows midnight as an end hour of 24, while commutes store hours 0 to 23.
    private func hourRange(
        start: Binding<Int?>, end: Binding<Int?>, fallback: ClosedRange<Int>
    ) -> some View {
        HourRangePicker(
            start: Binding(
                get: { start.wrappedValue ?? fallback.lowerBound },
                set: { newStart in
                    start.wrappedValue = newStart
                    if end.wrappedValue == newStart { end.wrappedValue = (newStart + 1) % 24 }
                }
            ),
            end: Binding(
                get: {
                    let hour = end.wrappedValue ?? fallback.upperBound
                    return hour == 0 ? 24 : hour
                },
                set: { newEnd in
                    let hour = newEnd % 24
                    let startHour = start.wrappedValue ?? fallback.lowerBound
                    start.wrappedValue = startHour
                    end.wrappedValue = hour == startHour ? (hour + 1) % 24 : hour
                }
            )
        )
    }

    // MARK: - Alerts

    private var alertsSection: some View {
        Section {
            Toggle("Leave-early alerts", isOn: $commute.notificationsEnabled)
                .onChange(of: commute.notificationsEnabled) { _, isOn in
                    if isOn { askForAlertsIfNeeded() }
                }

            if needsAlertPermission {
                Button("Allow Notifications", action: askForAlertsIfNeeded)
            } else if commute.notificationsEnabled, notificationService?.authorizationStatus == .denied {
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }

            if commute.notificationsEnabled {
                LabeledContent("Next departure", value: nextDepartureText ?? "Not known yet")

                Stepper(
                    "Check from \(commute.notificationLeadMinutes) min before",
                    value: $commute.notificationLeadMinutes,
                    in: 15...120,
                    step: 5
                )

                Toggle("Quiet hours", isOn: useQuietHours.animation())
                if useQuietHours.wrappedValue {
                    hourRange(start: $commute.quietHoursStart, end: $commute.quietHoursEnd, fallback: 7...22)
                }
            }
        } header: {
            Text("Alerts")
        } footer: {
            Text(alertsFooter)
        }
    }

    private var needsAlertPermission: Bool {
        CommuteEditing.shouldAskPermission(
            alertsOn: commute.notificationsEnabled,
            onInSettings: alertsEnabledInSettings,
            permission: notificationService?.authorizationStatus
        )
    }

    private func askForAlertsIfNeeded() {
        guard needsAlertPermission else { return }
        Task { await notificationService?.requestAuthorization() }
    }

    private var alertsFooter: String {
        CommuteEditing.alertsFooter(
            alertsOn: commute.notificationsEnabled,
            onInSettings: alertsEnabledInSettings,
            permission: notificationService?.authorizationStatus,
            knowsDeparture: nextDepartureText != nil,
            canCheckInBackground: UIApplication.shared.backgroundRefreshStatus == .available
        )
    }

    private var nextDepartureText: String? {
        guard let next = CommuteNotificationService.upcomingDeparture(
            of: commute, trips: commute.trips ?? [], now: Date()
        ) else { return nil }
        let day = next.window.opens.formatted(.dateTime.weekday(.abbreviated))
        let opens = next.window.opens.formatted(date: .omitted, time: .shortened)
        if next.window.isExact { return "\(day) \(opens)" }
        return "\(day) \(opens) to \(next.window.closes.formatted(date: .omitted, time: .shortened))"
    }

    private var useQuietHours: Binding<Bool> {
        Binding(
            get: { commute.quietHoursStart != nil && commute.quietHoursEnd != nil },
            set: { isOn in
                commute.quietHoursStart = isOn ? 22 : nil
                commute.quietHoursEnd = isOn ? 7 : nil
            }
        )
    }

    // MARK: - Saving

    private func saveAndRearmAlerts() {
        if !isDeleted, commute.name.trimmingCharacters(in: .whitespaces).isEmpty {
            commute.name = CommuteEditing.defaultName(from: commute.origin?.name, to: commute.destination?.name)
        }
        do {
            try modelContext.save()
        } catch {
            return
        }
        notificationService?.commutesChanged()
    }

    private func deleteCommute() {
        isDeleted = true
        do {
            try CommuteEditing.delete(
                commute, context: modelContext, downloads: offlineCacheService, session: session
            )
            dismiss()
        } catch {
            isDeleted = false
            problem = "Steddi couldn't delete this commute. Try again."
        }
    }
}

#Preview {
    NavigationStack {
        CommuteDetailView(commute: Commute(name: "Work Commute"))
    }
    .modelContainer(for: Commute.self, inMemory: true)
    .environment(OfflineCacheService())
}
