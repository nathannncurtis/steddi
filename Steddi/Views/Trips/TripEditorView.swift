import SwiftUI
import SwiftData
import CoreLocation

struct TripEditorView: View {
    @Bindable var trip: Trip
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @State private var showDeleteInProgressConfirm = false

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        Form {
            Section("Trip") {
                TextField("Trip name", text: $trip.name)

                Picker("Between stops", selection: $trip.flowMode) {
                    Text("Continuous — auto-start next leg").tag(TripFlowMode.continuous)
                    Text("Manual — confirm each leg").tag(TripFlowMode.manual)
                }
                .pickerStyle(.menu)
            }

            Section("Stops") {
                ForEach(trip.orderedStops) { stop in
                    NavigationLink {
                        TripStopEditorView(stop: stop)
                    } label: {
                        stopRow(stop)
                    }
                }
                .onMove(perform: moveStops)
                .onDelete(perform: deleteStops)
            }

            Section("Route Preferences") {
                AvoidancePicker(title: "Tolls", choice: $trip.avoidsTolls, inherited: "Use Settings")
                AvoidancePicker(title: "Highways", choice: $trip.avoidsHighways, inherited: "Use Settings")
            }

            Section {
                if trip.isInProgress {
                    Button("Start Over") {
                        trip.resetProgress()
                    }
                }
                Button(trip.isArchived ? "Unarchive Trip" : "Archive Trip") {
                    trip.isArchived.toggle()
                    if !trip.isArchived { trip.completedAt = nil }
                }
                Button("Delete Trip", role: .destructive) {
                    if trip.isInProgress {
                        showDeleteInProgressConfirm = true
                    } else {
                        deleteTrip()
                    }
                }
            }
        }
        .navigationTitle(trip.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .alert("Delete trip in progress?", isPresented: $showDeleteInProgressConfirm) {
            Button("Delete", role: .destructive) { deleteTrip() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This trip is being navigated. Deleting it will end the active trip session.")
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    private func deleteTrip() {
        let navState = NavigationStateManager.shared
        if navState.activeTrip?.id == trip.id {
            navState.endActiveTripSession()
        }
        modelContext.delete(trip)
        dismiss()
    }

    private func stopRow(_ stop: TripStop) -> some View {
        let isCurrent = stop.id == trip.currentStopId
        return HStack(spacing: 10) {
            Text("\(stop.order + 1)")
                .font(.caption.weight(.bold).monospaced())
                .foregroundStyle(isCurrent
                    ? SteddiTheme.onAccent
                    : SteddiTheme.contrastingForeground(on: ThemeEngine.snapshot.textMuted))
                .frame(width: 22, height: 22)
                .background(
                    isCurrent ? SteddiTheme.accentBrand : SteddiTheme.textMuted,
                    in: Circle()
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(stop.name)
                    .font(.body)
                if let notes = stop.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if stop.arrivalTime != nil {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(SteddiTheme.sageText)
                    .accessibilityLabel("Visited")
            }
        }
    }

    private func moveStops(from source: IndexSet, to destination: Int) {
        var ordered = trip.orderedStops
        ordered.move(fromOffsets: source, toOffset: destination)
        trip.reorderStops(ordered)
    }

    private func deleteStops(at offsets: IndexSet) {
        let ordered = trip.orderedStops
        for index in offsets {
            let stop = ordered[index]
            trip.removeStop(stop)       // rolls back mid-trip position if needed
            modelContext.delete(stop)
        }
    }
}

/// Avoid, allow, or follow the level above. A plain toggle could not say "allow" when Settings avoids.
struct AvoidancePicker: View {
    let title: String
    @Binding var choice: Bool?
    let inherited: String

    var body: some View {
        Picker(title, selection: $choice) {
            Text(inherited).tag(Bool?.none)
            Text("Avoid").tag(Bool?.some(true))
            Text("Allow").tag(Bool?.some(false))
        }
        .pickerStyle(.menu)
    }
}

// MARK: - Stop Editor

/// Edit one stop: name, address, notes, and per-leg toll/highway overrides.
struct TripStopEditorView: View {
    @Bindable var stop: TripStop
    @State private var showPlacePicker = false

    var body: some View {
        Form {
            Section("Stop") {
                TextField("Name", text: $stop.name)
                Button {
                    showPlacePicker = true
                } label: {
                    HStack {
                        Text(stop.address ?? "Pinned on the map")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("Change")
                            .foregroundStyle(SteddiTheme.accent)
                    }
                }
                TextField("Notes (e.g. lunch spot, photo op)", text: Binding(
                    get: { stop.notes ?? "" },
                    set: { stop.notes = $0.isEmpty ? nil : $0 }
                ), axis: .vertical)
            }

            Section("This Leg") {
                AvoidancePicker(title: "Tolls", choice: $stop.avoidsTolls, inherited: "Same as trip")
                AvoidancePicker(title: "Highways", choice: $stop.avoidsHighways, inherited: "Same as trip")

                if let route = stop.savedRoute {
                    HStack {
                        Label(route.name ?? "Saved route", systemImage: "road.lanes")
                        Spacer()
                        Button("Remove", role: .destructive) {
                            stop.savedRoute = nil
                        }
                        .font(.caption)
                    }
                } else {
                    Text("No saved route — live routing is used for this leg")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let arrivalTime = stop.arrivalTime {
                Section {
                    Text("Arrived \(arrivalTime.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(stop.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPlacePicker) {
            TripStopPlacePicker { name, address, coordinate in
                stop.move(to: name, address: address, coordinate: coordinate)
            }
        }
    }
}

/// Finds a new place for a stop without adding it to the driver's saved places.
struct TripStopPlacePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocationService.self) private var locationService
    @Query(sort: \PinnedLocation.sortOrder) private var places: [PinnedLocation]

    let onSelect: (_ name: String, _ address: String?, _ coordinate: CLLocationCoordinate2D) -> Void

    @State private var query = ""
    @State private var results: [GeocodingResult] = []
    @State private var status: Status = .idle

    private enum Status { case idle, searching, empty, failed }

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section("Saved places") {
                        ForEach(places) { place in
                            row(place.name, place.address, place.coordinate)
                        }
                    }
                } else {
                    switch status {
                    case .searching where results.isEmpty: ProgressView()
                    case .empty: Text("No places found").foregroundStyle(.secondary)
                    case .failed: Text("Search failed. Check your connection.").foregroundStyle(.secondary)
                    default: EmptyView()
                    }
                    ForEach(results) { row($0.name, $0.address, $0.coordinate) }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search an address")
            .autocorrectionDisabled()
            .navigationTitle("Change stop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: query) { await search() }
        }
    }

    private func row(_ name: String, _ address: String?, _ coordinate: CLLocationCoordinate2D) -> some View {
        Button {
            onSelect(name, address, coordinate)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .foregroundStyle(.primary)
                if let address, !address.isEmpty, address != name {
                    Text(address)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func search() async {
        guard !query.isEmpty else {
            results = []
            status = .idle
            return
        }
        status = .searching
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        do {
            let found = try await GeocodingService().search(
                query: query,
                proximity: locationService.currentLocation?.coordinate
            )
            guard !Task.isCancelled else { return }
            results = found
            status = found.isEmpty ? .empty : .idle
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            status = .failed
        }
    }
}
