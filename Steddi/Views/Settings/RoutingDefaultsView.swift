import SwiftUI
import SwiftData

/// Route choices every commute starts from. A commute can override any of them.
struct RoutingDefaultsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(filter: #Predicate<NoGoZone> { $0.isGlobal }) private var globalNoGoZones: [NoGoZone]
    @Query private var commutes: [Commute]

    @AppStorage(RerouteDefaults.thresholdKey) private var percentage = RerouteDefaults.standardPercentage
    @AppStorage(RerouteDefaults.floorKey) private var floorMinutes = RerouteDefaults.standardFloorMinutes
    @AppStorage(RoutePreferenceDefaultsKey.avoidsTolls) private var avoidsTolls = false
    @AppStorage(RoutePreferenceDefaultsKey.avoidsHighways) private var avoidsHighways = false

    @State private var showNoGoEditor = false
    @State private var editedZone: NoGoZone?
    @State private var deletion: DeletionRequest?
    @State private var deleteFailed = false
    @State private var showExplainer = false

    private var zonesByName: [NoGoZone] {
        globalNoGoZones.sorted {
            ($0.name ?? "").localizedStandardCompare($1.name ?? "") == .orderedAscending
        }
    }

    var body: some View {
        SteddiList {
            Section {
                Toggle("Avoid tolls", isOn: $avoidsTolls)
                Toggle("Avoid highways", isOn: $avoidsHighways)
            } footer: {
                Text(["A commute can choose differently on its own page.", SavedRouteNotes.avoidance(commutes)]
                    .compactMap { $0 }.joined(separator: " "))
            }

            Section {
                RerouteSensitivityControls(percentage: $percentage, floorMinutes: $floorMinutes)
                Button {
                    showExplainer = true
                } label: {
                    Label("How this works", systemImage: "questionmark.circle")
                }
            } header: {
                Text("Reroute Suggestions")
            } footer: {
                if let note = SavedRouteNotes.suggestions(commutes) { Text(note) }
            }

            Section {
                ForEach(zonesByName) { zone in
                    Button {
                        editedZone = zone
                    } label: {
                        VStack(alignment: .leading) {
                            Text(zone.name ?? "Unnamed zone")
                                .foregroundStyle(.primary)
                            Text(zone.displayLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the zone to change it")
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Delete") { deletion = .zone(zone) }
                            .tint(.red)
                    }
                }

                Button {
                    showNoGoEditor = true
                } label: {
                    Label("Add no-go zone", systemImage: "plus.circle")
                }
            } header: {
                Text("No-Go Zones")
            } footer: {
                Text("Steddi goes around these areas when it finds a way, and tells you when it can't. If a zone covers your start or destination, Steddi picks the way with the least of it, as long as that costs no more than 3 minutes. Tap a zone to change it, or swipe to delete it.")
            }
        }
        .navigationTitle("Routing Defaults")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showNoGoEditor) {
            NoGoZoneEditorView()
                .keepsPageOpen()
        }
        .sheet(item: $editedZone) { NoGoZoneEditorView(editing: $0) }
        .confirmsDeletion(of: $deletion, delete: deleteZone)
        .alert("The zone wasn't deleted", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Steddi couldn't save the change. Try again.")
        }
        .sheet(isPresented: $showExplainer) {
            ThresholdExplainerView(settings: RerouteDefaults(percentage: percentage, floorMinutes: floorMinutes))
                .presentationDetents([.medium, .large])
        }
    }
}

/// What the saved routes mean for these settings. Each line is there only while it is true.
@MainActor
enum SavedRouteNotes {
    static func avoidance(_ commutes: [Commute]) -> String? {
        commutes.contains { !$0.orderedRoutes.isEmpty } ? "Routes you saved are driven as saved." : nil
    }

    static func suggestions(_ commutes: [Commute]) -> String? {
        let canSuggest = commutes.contains { commute in
            [CommuteDirection.originToDestination, .destinationToOrigin].contains {
                commute.drivableRoutes(for: $0).count > 1
            }
        }
        return canSuggest
            ? nil : "Only other routes you saved for the same commute are suggested. None has a second one yet."
    }
}

private extension RoutingDefaultsView {
    func deleteZone(_ id: UUID) {
        guard let zone = globalNoGoZones.first(where: { $0.id == id }) else { return }
        modelContext.delete(zone)
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            deleteFailed = true
        }
    }
}

extension DeletionRequest {
    static func zone(_ zone: NoGoZone) -> DeletionRequest {
        DeletionRequest(
            id: zone.id,
            title: zone.name.map { "Delete \u{201C}\($0)\u{201D}?" } ?? "Delete this zone?",
            message: "Steddi stops going around it. You can't undo this."
        )
    }
}

#Preview {
    NavigationStack { RoutingDefaultsView() }
        .modelContainer(for: NoGoZone.self, inMemory: true)
}
