import SwiftUI
import SwiftData

struct TripListView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Trip.createdAt, order: .reverse) private var trips: [Trip]
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @Environment(\.dismiss) private var dismiss
    @Environment(DriveSession.self) private var session: DriveSession?

    @State private var deletion: DeletionRequest?
    @State private var deleteFailed = false
    @State private var showPlanner = false
    @State private var showArchived = false

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    private var visibleTrips: [Trip] {
        trips.filter { $0.isArchived == showArchived }
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        Group {
            if trips.isEmpty {
                ContentUnavailableView(
                    "No trips yet",
                    systemImage: "map",
                    description: Text("Plan a drive with several stops. Tap them on the map in the order you'll visit them.")
                )
            } else {
                SteddiList {
                    Section {
                        Picker("Filter", selection: $showArchived) {
                            Text("Active").tag(false)
                            Text("Archived").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }

                    if visibleTrips.isEmpty {
                        Text(showArchived ? "No archived trips" : "No active trips")
                            .foregroundStyle(.secondary)
                    }

                    ForEach(visibleTrips) { trip in
                        NavigationLink {
                            TripEditorView(trip: trip)
                        } label: {
                            tripRow(trip)
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete") {
                                deletion = TripEditing.deletionRequest(
                                    for: trip, isDriving: session?.activeTripID == trip.id
                                )
                            }
                            .tint(.red)
                        }
                    }
                }
            }
        }
        .navigationTitle("Trips")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showPlanner = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New trip")
            }
        }
        .fullScreenCover(isPresented: $showPlanner) {
            TripPlannerView()
                .keepsPageOpen()
        }
        .confirmsDeletion(of: $deletion, delete: deleteTrip)
        .alert("The trip wasn't deleted", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Steddi couldn't save the change. Try again.")
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func tripRow(_ trip: Trip) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(trip.name)
                    .font(.body.weight(.semibold))
                if trip.isInProgress {
                    Text("Stop \(trip.currentStopIndex + 1) of \(trip.orderedStops.count)")
                        .font(.caption2.weight(.semibold).monospaced())
                        .foregroundStyle(SteddiTheme.accent)
                }
            }

            HStack(spacing: 4) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.caption2)
                Text("\(trip.orderedStops.count) stop\(trip.orderedStops.count == 1 ? "" : "s")")
                Text("·")
                Text(trip.flowMode == .continuous ? "Keep going" : "Ask at each stop")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if let completedAt = trip.completedAt {
                Text("Completed \(completedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func deleteTrip(_ id: UUID) {
        guard let trip = trips.first(where: { $0.id == id }) else { return }
        do {
            try TripEditing.delete(trip, context: modelContext, session: session)
        } catch {
            deleteFailed = true
        }
    }
}

#Preview {
    NavigationStack {
        TripListView()
    }
    .modelContainer(for: Trip.self, inMemory: true)
}
