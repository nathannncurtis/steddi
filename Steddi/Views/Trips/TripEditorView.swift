import SwiftUI
import SwiftData
import CoreLocation

enum TripEditing {
    static func deletionRequest(for trip: Trip, isDriving: Bool) -> DeletionRequest {
        let loss = "Its stops are deleted too."
        let message: String
        if isDriving {
            message = "You're driving this trip now. Deleting it ends the directions. \(loss)"
        } else if trip.isInProgress {
            message = "It's paused on the way to stop \(trip.legNumber) of \(trip.orderedStops.count). \(loss)"
        } else {
            message = loss
        }
        return DeletionRequest(id: trip.id, title: "Delete \u{201C}\(trip.name)\u{201D}?", message: message)
    }

    /// A running trip ends first; its drive must not read a deleted trip.
    @MainActor
    static func delete(_ trip: Trip, context: ModelContext, session: DriveSession?) throws {
        if let session, session.activeTripID == trip.id { session.end(.tripDeleted) }
        context.delete(trip)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    /// The stop being driven to has to stay until the drive ends, and a trip needs at least one.
    static func canDelete(_ stop: TripStop, from trip: Trip, isDriving: Bool) -> Bool {
        trip.orderedStops.count > 1 && !(isDriving && stop.id == trip.currentStopId)
    }
}

struct TripEditorView: View {
    @Bindable var trip: Trip
    /// Set when the page is a sheet of its own, with no list to go back to.
    var showsDone = false

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(RoutePreferenceDefaultsKey.avoidsTolls) private var defaultAvoidsTolls = false
    @AppStorage(RoutePreferenceDefaultsKey.avoidsHighways) private var defaultAvoidsHighways = false
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @Environment(DriveSession.self) private var session: DriveSession?

    @State private var deletion: DeletionRequest?
    @State private var deleteFailed = false
    @State private var asksToStartOver = false
    /// Reading a trip after its delete is saved crashes, so the page stops drawing it first.
    @State private var isDeleted = false
    @State private var lastName = "Trip"

    private var isDriving: Bool { session?.activeTripID == trip.id }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        if isDeleted {
            Color.clear
        } else {
            editor
        }
    }

    private var editor: some View {
        SteddiForm {
            Section("Trip") {
                TextField("Trip name", text: $trip.name)

                Picker("Between stops", selection: $trip.flowMode) {
                    Text("Keep going").tag(TripFlowMode.continuous)
                    Text("Ask at each stop").tag(TripFlowMode.manual)
                }
                .pickerStyle(.menu)
            }

            Section {
                ForEach(trip.orderedStops) { stop in
                    NavigationLink {
                        TripStopEditorView(stop: stop)
                    } label: {
                        stopRow(stop)
                    }
                    .deleteDisabled(!TripEditing.canDelete(stop, from: trip, isDriving: isDriving))
                }
                .onMove(perform: moveStops)
                .onDelete(perform: deleteStops)
            } header: {
                Text("Stops")
            } footer: {
                if isDriving, let stop = trip.currentStop {
                    Text("You're driving to \(stop.name). End the drive to delete that stop or start the trip over.")
                }
            }

            Section("Route Preferences") {
                AvoidancePicker(
                    title: "Tolls", choice: $trip.avoidsTolls,
                    inherited: "Same as Settings (\(defaultAvoidsTolls ? "avoid" : "allow"))"
                )
                AvoidancePicker(
                    title: "Highways", choice: $trip.avoidsHighways,
                    inherited: "Same as Settings (\(defaultAvoidsHighways ? "avoid" : "allow"))"
                )
            }

            Section {
                if trip.isInProgress, !isDriving {
                    Button("Start Over") { asksToStartOver = true }
                }
                Button(trip.isArchived ? "Unarchive Trip" : "Archive Trip") {
                    trip.isArchived.toggle()
                    if !trip.isArchived { trip.completedAt = nil }
                }
                Button("Delete Trip", role: .destructive) {
                    deletion = TripEditing.deletionRequest(for: trip, isDriving: isDriving)
                }
                .foregroundStyle(SteddiTheme.warmRedText)
            }
        }
        .navigationTitle(trip.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
        }
        .confirmsDeletion(of: $deletion) { _ in deleteTrip() }
        .confirmationDialog(
            "Start \u{201C}\(trip.name)\u{201D} over?", isPresented: $asksToStartOver, titleVisibility: .visible
        ) {
            Button("Start Over", role: .destructive) { trip.resetProgress() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its visited stops are cleared and it begins at the first one again.")
        }
        .task { await nameStops() }
        .onAppear { if !Self.isBlank(trip.name) { lastName = trip.name } }
        .onDisappear { if !isDeleted, Self.isBlank(trip.name) { trip.name = lastName } }
        .alert("The trip wasn't deleted", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Steddi couldn't save the change. Try again.")
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    fileprivate static func isBlank(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Stops planned without a signal get their names the next time there is one.
    private func nameStops() async {
        for id in trip.orderedStops.filter({ $0.needsName == true }).map(\.id) {
            guard !isDeleted, let stop = trip.orderedStops.first(where: { $0.id == id }),
                  let found = await PlaceLookup.name(at: stop.coordinate),
                  !Task.isCancelled, !isDeleted else { return }
            trip.orderedStops.first { $0.id == id }?.take(found)
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    private func deleteTrip() {
        isDeleted = true
        do {
            try TripEditing.delete(trip, context: modelContext, session: session)
            dismiss()
        } catch {
            isDeleted = false
            deleteFailed = true
        }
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
        trip.reorderStops(ordered, isDriving: isDriving)
    }

    private func deleteStops(at offsets: IndexSet) {
        let ordered = trip.orderedStops
        for index in offsets {
            let stop = ordered[index]
            trip.removeStop(stop)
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
        SteddiForm {
            Section("Stop") {
                TextField("Name", text: Binding(get: { stop.name }, set: { stop.rename(to: $0) }))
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

            Section("The Drive to This Stop") {
                AvoidancePicker(title: "Tolls", choice: $stop.avoidsTolls, inherited: "Same as trip")
                AvoidancePicker(title: "Highways", choice: $stop.avoidsHighways, inherited: "Same as trip")

                if let route = stop.savedRoute {
                    HStack {
                        Label(route.name ?? "Saved route", systemImage: "road.lanes")
                        Spacer()
                        Button("Remove", role: .destructive) {
                            stop.savedRoute = nil
                            route.modelContext?.delete(route)
                        }
                        .font(.caption)
                        .foregroundStyle(SteddiTheme.warmRedText)
                    }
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
        .onDisappear {
            guard TripEditorView.isBlank(stop.name) else { return }
            stop.name = TripStop.placeholder(at: stop.order)
            stop.needsName = true
        }
        .sheet(isPresented: $showPlacePicker) {
            LocationPickerView(title: "Change Stop") { place in
                stop.move(to: place.name, address: place.address, coordinate: place.coordinate)
            }
        }
    }
}
