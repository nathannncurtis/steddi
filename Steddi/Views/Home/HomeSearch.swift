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

    /// A tap this soon after the rows changed was meant for the row that was there before.
    static let settleSeconds: TimeInterval = 0.35
    /// A finger resting on the list holds new rows back no longer than this.
    static let longestHold: TimeInterval = 2

    typealias Kept = @MainActor () -> [GeocodingResult]

    let places: PlaceSearch
    private(set) var isOpen = false
    private(set) var query = ""
    /// The answers as the list shows them, which do not change under a finger.
    private(set) var rows: [GeocodingResult] = []
    private(set) var picked: GeocodingResult?
    /// Opened to save a place, so a tapped result goes straight to the form.
    private(set) var isForSaving = false
    private(set) var touchedAt = Date.distantPast
    /// The first row in view.
    var topResult: GeocodingResult.ID?

    @ObservationIgnored private var isJustOpened = false
    @ObservationIgnored private var rowsBefore: [GeocodingResult] = []
    @ObservationIgnored private var rowsChangedAt = Date.distantPast
    @ObservationIgnored private var heldSince: Date?
    @ObservationIgnored private var hasWaitingAnswer = false
    @ObservationIgnored private(set) var releaseTask: Task<Void, Never>?
    @ObservationIgnored private let now: () -> Date

    init(places: PlaceSearch? = nil, now: @escaping () -> Date = { Date() }) {
        self.places = places ?? PlaceSearch()
        self.now = now
        self.places.onAnswer = { [weak self] in self?.answerCame() }
    }

    func open(toSave: Bool = false) {
        touch()
        guard !isOpen else { return }
        isForSaving = toSave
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
        if places.status == .idle { show([]) }
    }

    private func answerCame() {
        if let heldSince, now().timeIntervalSince(heldSince) < Self.longestHold {
            hasWaitingAnswer = true
        } else {
            show(places.results)
        }
    }

    private func show(_ new: [GeocodingResult]) {
        hasWaitingAnswer = false
        guard new != rows else { return }
        rowsBefore = rows
        rows = new
        rowsChangedAt = now()
    }

    func listTouched(_ isDown: Bool) {
        guard isDown else {
            releaseTask?.cancel()
            heldSince = nil
            if hasWaitingAnswer { show(places.results) }
            return
        }
        touch()
        guard heldSince == nil else { return }
        heldSince = now()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.longestHold))
            guard let self, !Task.isCancelled, self.hasWaitingAnswer else { return }
            self.show(self.places.results)
        }
    }

    /// The place a tap on a row means. `isListed` is false for a place shown above the answers as saved.
    func place(
        at index: Int, tapped: GeocodingResult, isListed: (GeocodingResult) -> Bool = { _ in true }
    ) -> GeocodingResult {
        guard now().timeIntervalSince(rowsChangedAt) < Self.settleSeconds else { return tapped }
        let before = rowsBefore.filter(isListed)
        return before.indices.contains(index) ? before[index] : tapped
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
        isForSaving = false
        releaseTask?.cancel()
        heldSince = nil
        query = ""
        picked = nil
        topResult = nil
        places.clear()
        show([])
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

/// The driver's own places in the list, above what Apple finds.
extension HomeSearch {
    static let mostSavedMatches = 3
    static let mostSavedPlaces = 5
    private static let addressLetters = 3

    /// Places with a word that starts with what was typed. With nothing typed, the first ones in the driver's order.
    static func savedPlaces(for text: String, in places: [PinnedLocation]) -> [PinnedLocation] {
        let typed = folded(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !typed.isEmpty else { return Array(places.prefix(mostSavedPlaces)) }
        return Array(places.filter { place in
            startsWord(of: place.name, typed)
                || (typed.count >= addressLetters && startsWord(of: place.address ?? "", typed))
        }.prefix(mostSavedMatches))
    }

    private static func startsWord(of text: String, _ typed: String) -> Bool {
        let text = folded(text)
        return text.indices.contains { index in
            (index == text.startIndex || !isInWord(text[text.index(before: index)]))
                && text[index...].hasPrefix(typed)
        }
    }

    private static func isInWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
