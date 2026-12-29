import SwiftUI
import SwiftData
import CoreLocation
import MapKit

/// A place the driver chose. A searched address joins the saved places only through `savedPlace(in:)`.
struct PickedPlace {
    static let sameSpotMeters: CLLocationDistance = 30

    let name: String
    let address: String?
    let coordinate: CLLocationCoordinate2D
    private let saved: PinnedLocation?

    init(_ place: PinnedLocation) {
        name = place.name
        address = place.address
        coordinate = place.coordinate
        saved = place
    }

    private init(new result: GeocodingResult) {
        name = result.name
        address = result.address
        coordinate = result.coordinate
        saved = nil
    }

    /// The saved place this result already is, or the result itself.
    static func found(_ result: GeocodingResult, among places: [PinnedLocation]) -> PickedPlace {
        let picked = PickedPlace(new: result)
        return places.first(where: { picked.isSame(as: $0) }).map { PickedPlace($0) } ?? picked
    }

    func isSameSpot(as other: CLLocationCoordinate2D) -> Bool {
        RouteGeometry.haversineDistance(from: coordinate, to: other) <= Self.sameSpotMeters
    }

    /// Neighbors in one building share a spot, so the name has to match too. A plain street address
    /// matches the place saved at it under any name, such as Home.
    private func isSame(as place: PinnedLocation) -> Bool {
        guard isSameSpot(as: place.coordinate) else { return false }
        if place.name.caseInsensitiveCompare(name) == .orderedSame { return true }
        guard let address, let savedAddress = place.address,
              address.lowercased().hasPrefix(name.lowercased()) else { return false }
        return savedAddress.lowercased().hasPrefix(name.lowercased())
    }

    /// Call when the thing using the place is saved, never when it is only picked.
    func savedPlace(in context: ModelContext) -> PinnedLocation {
        if let saved { return saved }
        let places = (try? context.fetch(FetchDescriptor<PinnedLocation>())) ?? []
        if let match = places.first(where: { isSame(as: $0) }) { return match }
        let place = PinnedLocation(
            name: name, latitude: coordinate.latitude, longitude: coordinate.longitude, address: address
        )
        context.insert(place)
        return place
    }
}

/// Saved places, plus a search ranked near the driver.
struct LocationPickerView: View {
    let title: String
    let onSelect: (PickedPlace) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(LocationService.self) private var locationService: LocationService?
    @Query(sort: \PinnedLocation.sortOrder) private var places: [PinnedLocation]
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @State private var query = ""
    @State private var results: [GeocodingResult] = []
    @State private var status: Status = .idle

    private enum Status { case idle, searching, empty, failed }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor
        NavigationStack {
            List {
                if query.isEmpty {
                    if !places.isEmpty {
                        Section("Saved places") {
                            ForEach(places) { place in
                                row(PickedPlace(place), icon: place.icon)
                            }
                        }
                    }
                } else {
                    switch status {
                    case .searching where results.isEmpty: ProgressView()
                    case .empty: Text("No places found").foregroundStyle(.secondary)
                    case .failed: Text("Search failed. Check your connection.").foregroundStyle(.secondary)
                    default: EmptyView()
                    }
                    ForEach(results) { result in
                        row(PickedPlace.found(result, among: places), icon: "mappin")
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search an address")
            .autocorrectionDisabled()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: query) { await search() }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func row(_ place: PickedPlace, icon: String) -> some View {
        Button {
            onSelect(place)
            dismiss()
        } label: {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name)
                        .foregroundStyle(.primary)
                    if let address = place.address, !address.isEmpty, address != place.name {
                        Text(address)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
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
                proximity: locationService?.currentLocation?.coordinate
            )
            guard !Task.isCancelled else { return }
            results = found
            status = found.isEmpty ? .empty : .idle
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            status = (error as? MKError)?.code == .placemarkNotFound ? .empty : .failed
        }
    }
}
