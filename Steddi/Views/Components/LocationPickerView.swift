import SwiftUI
import SwiftData
import CoreLocation

/// Reusable location picker — shows pinned locations + search for new ones.
/// Selecting a search result auto-pins it and returns the PinnedLocation.
struct LocationPickerView: View {
    let title: String
    let onSelect: (PinnedLocation) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PinnedLocation.sortOrder) private var pinnedLocations: [PinnedLocation]
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @State private var query = ""
    @State private var search = PlaceSearch()

    private var searchResults: [GeocodingResult] { search.results }

    /// A presented sheet gets its own presentation context and does not reliably
    /// inherit the presenter's `.preferredColorScheme`, so pin the app theme here
    /// too — otherwise this picker's grouped List/accent glyphs render in the
    /// device appearance and mismatch the rest of Steddi when the chosen theme
    /// differs from the device.
    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        NavigationStack {
            List {
                // Search field
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(SteddiTheme.accent)
                        TextField("Search an address", text: $query)
                            .autocorrectionDisabled()
                            .onChange(of: query) { _, newValue in
                                search.search(newValue, near: nil)
                            }
                        if !query.isEmpty {
                            Button {
                                query = ""
                                search.clear()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if search.status == .searching, searchResults.isEmpty {
                    ProgressView()
                } else if search.status == .unreachable {
                    Text("Searching for new places needs a connection.").foregroundStyle(.secondary)
                } else if let message = search.message {
                    Text(message).foregroundStyle(.secondary)
                }

                // Search results
                if !searchResults.isEmpty {
                    Section("Results") {
                        ForEach(searchResults) { result in
                            Button {
                                selectSearchResult(result)
                            } label: {
                                HStack {
                                    Image(systemName: "mappin")
                                        .foregroundStyle(SteddiTheme.accent)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.name)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        if !result.address.isEmpty && result.address != result.name {
                                            Text(result.address)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // Pinned locations
                if !pinnedLocations.isEmpty {
                    Section("Pinned Locations") {
                        ForEach(pinnedLocations) { location in
                            Button {
                                onSelect(location)
                                dismiss()
                            } label: {
                                HStack {
                                    Image(systemName: location.icon)
                                        .foregroundStyle(SteddiTheme.accent)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(location.name)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        if let address = location.address, !address.isEmpty {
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
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func selectSearchResult(_ result: GeocodingResult) {
        // Auto-pin the search result
        let location = PinnedLocation(
            name: result.name,
            latitude: result.coordinate.latitude,
            longitude: result.coordinate.longitude,
            address: result.address
        )
        modelContext.insert(location)
        try? modelContext.save()
        onSelect(location)
        dismiss()
    }
}
