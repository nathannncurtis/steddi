import SwiftUI
import SwiftData

/// Route choices every commute starts from. A commute can override any of them.
struct RoutingDefaultsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(filter: #Predicate<NoGoZone> { $0.isGlobal }) private var globalNoGoZones: [NoGoZone]

    @AppStorage(RerouteDefaults.thresholdKey) private var percentage = RerouteDefaults.standardPercentage
    @AppStorage(RerouteDefaults.floorKey) private var floorMinutes = RerouteDefaults.standardFloorMinutes
    @AppStorage(RoutePreferenceDefaultsKey.avoidsTolls) private var avoidsTolls = false
    @AppStorage(RoutePreferenceDefaultsKey.avoidsHighways) private var avoidsHighways = false

    @State private var showNoGoEditor = false
    @State private var showExplainer = false

    var body: some View {
        List {
            Section {
                Toggle("Avoid tolls", isOn: $avoidsTolls)
                Toggle("Avoid highways", isOn: $avoidsHighways)
            } footer: {
                Text("A commute can choose differently on its own page.")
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
            }

            Section {
                ForEach(globalNoGoZones) { zone in
                    VStack(alignment: .leading) {
                        Text(zone.name ?? "Unnamed zone")
                        Text(zone.displayLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    for zone in offsets.map({ globalNoGoZones[$0] }) { modelContext.delete(zone) }
                }

                Button {
                    showNoGoEditor = true
                } label: {
                    Label("Add no-go zone", systemImage: "plus.circle")
                }
            } header: {
                Text("No-Go Zones")
            } footer: {
                Text("Steddi goes around these areas when it finds a way. If it can't, voice guidance says so when the drive starts. A zone around your start or destination doesn't count. Swipe a zone to delete it.")
            }
        }
        .navigationTitle("Routing Defaults")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showNoGoEditor) {
            NoGoZoneEditorView()
                .keepsPageOpen()
        }
        .sheet(isPresented: $showExplainer) {
            ThresholdExplainerView(settings: RerouteDefaults(percentage: percentage, floorMinutes: floorMinutes))
                .presentationDetents([.medium, .large])
        }
    }
}

#Preview {
    NavigationStack { RoutingDefaultsView() }
        .modelContainer(for: NoGoZone.self, inMemory: true)
}
