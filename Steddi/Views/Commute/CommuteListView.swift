import SwiftUI
import SwiftData

struct CommuteListView: View {
    /// A sheet can't always be swiped away in landscape.
    var showsDone = true

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Commute.createdAt, order: .reverse) private var commutes: [Commute]
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @Environment(CommuteNotificationService.self) private var notificationService: CommuteNotificationService?
    @Environment(OfflineCacheService.self) private var offlineCacheService
    @Environment(DriveSession.self) private var session: DriveSession?
    @State private var showNewCommute = false
    @State private var deletion: DeletionRequest?
    @State private var deleteFailed = false

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        Group {
            if commutes.isEmpty {
                ContentUnavailableView(
                    "No commutes yet",
                    systemImage: "arrow.triangle.swap",
                    description: Text("Add the drive you make most. Steddi learns when you leave and watches its traffic.")
                )
            } else {
                SteddiList {
                    ForEach(commutes) { commute in
                        NavigationLink {
                            CommuteDetailView(commute: commute)
                        } label: {
                            commuteRow(commute)
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete") {
                                deletion = CommuteEditing.deletionRequest(
                                    for: commute, isDriving: session?.drive?.context.commuteID == commute.id
                                )
                            }
                            .tint(.red)
                        }
                    }
                }
            }
        }
        .navigationTitle("Commutes")
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showNewCommute = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New commute")
            }
        }
        .sheet(isPresented: $showNewCommute) {
            NewCommuteSheet()
                .keepsPageOpen()
        }
        .confirmsDeletion(of: $deletion, delete: deleteCommute)
        .alert("The commute wasn't deleted", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Steddi couldn't save the change. Try again.")
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func commuteRow(_ commute: Commute) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(commute.name)
                    .font(.body.weight(.semibold))
                if !commute.isActive {
                    Text("Paused")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !commute.hasAutomaticName || commute.needsPlace {
                HStack(spacing: 4) {
                    Text(commute.origin?.name ?? "Origin")
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                    Text(commute.destination?.name ?? "Destination")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }

            preferredRow(commute, direction: .originToDestination, end: commute.destination)
            preferredRow(commute, direction: .destinationToOrigin, end: commute.origin)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func preferredRow(_ commute: Commute, direction: CommuteDirection, end: PinnedLocation?) -> some View {
        if let route = commute.preferredRoute(for: direction) {
            Label {
                Text("To \(end?.name ?? "destination"): \(route.label)")
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "star.fill")
                    .foregroundStyle(SteddiTheme.amberText)
                    .accessibilityLabel("Preferred")
            }
            .font(.caption)
        }
    }

    private func deleteCommute(_ id: UUID) {
        guard let commute = commutes.first(where: { $0.id == id }) else { return }
        do {
            try CommuteEditing.delete(
                commute, context: modelContext, downloads: offlineCacheService, session: session
            )
        } catch {
            deleteFailed = true
        }
        notificationService?.commutesChanged()
    }
}

// MARK: - New Commute Sheet

struct NewCommuteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @Environment(CommuteNotificationService.self) private var notificationService: CommuteNotificationService?
    @AppStorage(CommuteNotificationService.globalEnabledKey) private var alertsEnabledInSettings = true
    @State private var name = ""
    @State private var origin: PickedPlace?
    @State private var destination: PickedPlace?
    @State private var picking: CommuteEnd?
    @State private var saveFailed = false

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        NavigationStack {
            SteddiForm {
                Section {
                    TextField(origin == nil || destination == nil ? "Commute name" : defaultName, text: $name)
                }

                Section {
                    placeRow("Origin", place: origin, end: .origin)
                    placeRow("Destination", place: destination, end: .destination)
                } footer: {
                    if endsMatch {
                        Text("Both ends are the same place. Pick a different one.")
                    } else if asksForAlerts {
                        Text("Next, allow notifications so Steddi can tell you when traffic means leaving early.")
                    }
                }
            }
            .navigationTitle("New Commute")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create", action: createCommute)
                        .fontWeight(.semibold)
                        .disabled(origin == nil || destination == nil || endsMatch)
                }
            }
            .sheet(item: $picking) { end in
                LocationPickerView(title: end.pickerTitle) { place in
                    switch end {
                    case .origin: origin = place
                    case .destination: destination = place
                    }
                }
            }
            .alert("The commute wasn't created", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Steddi couldn't save it. Try again.")
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func placeRow(_ title: String, place: PickedPlace?, end: CommuteEnd) -> some View {
        Button {
            picking = end
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                Text(place?.name ?? "Search or pick")
                    .foregroundStyle(place != nil ? SteddiTheme.accent : .secondary)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var endsMatch: Bool {
        guard let origin, let destination else { return false }
        return origin.isSameSpot(as: destination.coordinate)
    }

    private var defaultName: String {
        Commute.automaticName(origin?.name, destination?.name)
    }

    private func createCommute() {
        guard let origin, let destination else { return }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let commute = Commute(
            name: typed.isEmpty ? defaultName : typed,
            origin: origin.savedPlace(in: modelContext),
            destination: destination.savedPlace(in: modelContext),
            thresholdPercentage: RerouteDefaults.followsSettings,
            hardMinuteFloor: nil
        )
        modelContext.insert(commute)
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            saveFailed = true
            return
        }
        notificationService?.commutesChanged()
        guard asksForAlerts, let notificationService else {
            dismiss()
            return
        }
        Task {
            await notificationService.requestAuthorization()
            dismiss()
        }
    }

    private var asksForAlerts: Bool {
        CommuteEditing.shouldAskPermission(
            alertsOn: true, onInSettings: alertsEnabledInSettings,
            permission: notificationService?.authorizationStatus
        )
    }
}

#Preview {
    NavigationStack {
        CommuteListView()
    }
    .modelContainer(for: Commute.self, inMemory: true)
    .environment(OfflineCacheService())
}
