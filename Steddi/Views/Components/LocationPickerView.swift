import SwiftUI
import SwiftData
import CoreLocation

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

    var isSaved: Bool { saved != nil }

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
            name: name, latitude: coordinate.latitude, longitude: coordinate.longitude, address: address,
            sortOrder: PinnedLocation.nextSortOrder(in: context)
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
    @Environment(\.modelContext) private var modelContext
    @Environment(LocationService.self) private var locationService: LocationService?
    @Query(sort: PinnedLocation.listOrder) private var places: [PinnedLocation]
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @State private var query = ""
    @State private var search = PlaceSearch()

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor
        NavigationStack {
            SteddiList {
                if query.isEmpty {
                    if !places.isEmpty {
                        Section("Saved places") {
                            ForEach(places) { place in
                                row(PickedPlace(place), icon: place.icon)
                            }
                        }
                    }
                } else {
                    if search.status == .searching, search.results.isEmpty {
                        ProgressView()
                    } else if let message = search.message {
                        Text(message).foregroundStyle(.secondary)
                    }
                    ForEach(search.results) { result in
                        row(PickedPlace.found(result, among: places), icon: "mappin")
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search for a place or address")
            .autocorrectionDisabled()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onChange(of: query) { _, text in
                search.search(text, near: locationService?.currentLocation?.coordinate) {
                    PlaceSearch.kept(in: modelContext)
                }
            }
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
}
