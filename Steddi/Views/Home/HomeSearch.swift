import CoreLocation
import Foundation
import Observation

/// Home's search: the words, the results and the place that was tapped. Kept while the route screen
/// is up and while the phone turns.
@Observable
@MainActor
final class HomeSearch {
    /// How long a search nobody touches stays open.
    static let keepSeconds: TimeInterval = 10 * 60

    typealias Kept = @MainActor () -> [GeocodingResult]

    let places: PlaceSearch
    private(set) var isOpen = false
    private(set) var query = ""
    private(set) var picked: GeocodingResult?
    private(set) var touchedAt = Date.distantPast
    /// The first row in view.
    var topResult: GeocodingResult.ID?

    @ObservationIgnored private var isJustOpened = false
    @ObservationIgnored private let now: () -> Date

    init(places: PlaceSearch? = nil, now: @escaping () -> Date = { Date() }) {
        self.places = places ?? PlaceSearch()
        self.now = now
    }

    func open() {
        touch()
        guard !isOpen else { return }
        isOpen = true
        isJustOpened = true
    }

    /// Opens with words already typed, in place of any search that was there.
    func open(asking text: String, near: CLLocationCoordinate2D?, kept: @escaping Kept) {
        open()
        if !text.isEmpty { type(text, near: near, kept: kept) }
    }

    func type(_ text: String, near: CLLocationCoordinate2D?, kept: @escaping Kept) {
        // The field writes the same words again when the keyboard comes or goes.
        guard text != query else { return }
        touch()
        query = text
        picked = nil
        topResult = nil
        places.search(text, near: near, kept: kept)
    }

    func pick(_ result: GeocodingResult) {
        touch()
        picked = result
    }

    func putBack() {
        touch()
        picked = nil
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        isJustOpened = false
        query = ""
        picked = nil
        topResult = nil
        places.clear()
    }

    func touch() { touchedAt = now() }

    func closeIfUntouched() {
        if now().timeIntervalSince(touchedAt) >= Self.keepSeconds { close() }
    }

    /// The keyboard comes up for a new or empty search, not for one the driver comes back to.
    func takesKeyboard() -> Bool {
        defer { isJustOpened = false }
        return picked == nil && (isJustOpened || query.isEmpty)
    }
}
