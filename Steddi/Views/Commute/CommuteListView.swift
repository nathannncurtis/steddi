import SwiftUI
import SwiftData

struct CommuteListView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Commute.createdAt, order: .reverse) private var commutes: [Commute]
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @Environment(CommuteNotificationService.self) private var notificationService: CommuteNotificationService?
    @State private var showNewCommute = false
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
                List {
                    ForEach(commutes) { commute in
                        NavigationLink {
                            CommuteDetailView(commute: commute)
                        } label: {
                            commuteRow(commute)
                        }
                    }
                    .onDelete(perform: deleteCommutes)
                }
            }
        }
        .navigationTitle("Commutes")
        .toolbar {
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
        }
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

            HStack(spacing: 4) {
                Text(commute.origin?.name ?? "Origin")
                Image(systemName: "arrow.right")
                    .font(.caption2)
                Text(commute.destination?.name ?? "Destination")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            preferredRow(commute, direction: .originToDestination, end: commute.destination)
            preferredRow(commute, direction: .destinationToOrigin, end: commute.origin)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func preferredRow(_ commute: Commute, direction: CommuteDirection, end: PinnedLocation?) -> some View {
        if let route = commute.preferredRoute(for: direction) {
            Label {
                Text("To \(end?.name ?? "destination"): \(route.name ?? "saved route")")
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "star.fill")
                    .foregroundStyle(SteddiTheme.amberText)
                    .accessibilityLabel("Preferred")
            }
            .font(.caption)
        }
    }

    private func deleteCommutes(at offsets: IndexSet) {
        do {
            for commute in offsets.map({ commutes[$0] }) {
                try CommuteEditing.delete(commute, context: modelContext)
            }
        } catch {
            deleteFailed = true
        }
        notificationService?.scheduleBackgroundRefresh()
    }
}

// MARK: - New Commute Sheet

private struct NewCommuteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @Environment(CommuteNotificationService.self) private var notificationService: CommuteNotificationService?
    @State private var name = ""
    @State private var origin: PinnedLocation?
    @State private var destination: PinnedLocation?
    @State private var showOriginPicker = false
    @State private var showDestinationPicker = false

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Commute name", text: $name)
                }

                Section {
                    // Origin
                    Button {
                        showOriginPicker = true
                    } label: {
                        HStack {
                            Text("Origin")
                                .foregroundStyle(.primary)
                            Spacer()
                            if let origin {
                                Text(origin.name)
                                    .foregroundStyle(SteddiTheme.accent)
                            } else {
                                Text("Search or pick")
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Destination
                    Button {
                        showDestinationPicker = true
                    } label: {
                        HStack {
                            Text("Destination")
                                .foregroundStyle(.primary)
                            Spacer()
                            if let destination {
                                Text(destination.name)
                                    .foregroundStyle(SteddiTheme.accent)
                            } else {
                                Text("Search or pick")
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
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
                    Button("Create") {
                        createCommute()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || origin == nil || destination == nil)
                }
            }
            .sheet(isPresented: $showOriginPicker) {
                LocationPickerView(title: "Pick Origin") { location in
                    origin = location
                }
            }
            .sheet(isPresented: $showDestinationPicker) {
                LocationPickerView(title: "Pick Destination") { location in
                    destination = location
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func createCommute() {
        let commute = Commute(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            origin: origin,
            destination: destination,
            thresholdPercentage: RerouteDefaults.followsSettings,
            hardMinuteFloor: nil
        )
        modelContext.insert(commute)
        try? modelContext.save()
        notificationService?.scheduleBackgroundRefresh()
    }
}

#Preview {
    NavigationStack {
        CommuteListView()
    }
    .modelContainer(for: Commute.self, inMemory: true)
}
