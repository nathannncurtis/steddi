import CoreLocation
import Foundation

/// A trip while it is being planned.
struct TripDraft {
    struct Stop: Identifiable, Equatable {
        let id: UUID
        let coordinate: CLLocationCoordinate2D
        /// What the driver typed. It is never replaced.
        var typedName: String?
        var found: PlaceLookup.Found?
        var wasLookedUp = false

        init(coordinate: CLLocationCoordinate2D) {
            id = UUID()
            self.coordinate = coordinate
        }

        static func == (lhs: Stop, rhs: Stop) -> Bool {
            lhs.id == rhs.id && lhs.typedName == rhs.typedName && lhs.found == rhs.found
                && lhs.wasLookedUp == rhs.wasLookedUp
        }
    }

    var name = ""
    private(set) var stops: [Stop] = []
    var flowMode = TripFlowMode.continuous
    var avoidsTolls = false
    var avoidsHighways = false
    private(set) var hasOwnPreferences = false

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    var canSave: Bool { !trimmedName.isEmpty && !stops.isEmpty }
    /// Two stops are work worth asking about before they are thrown away.
    var isWorthKeeping: Bool { stops.count >= 2 }

    /// The trip's own choices start the way Settings has them.
    mutating func setOwnPreferences(_ isOn: Bool, defaults: RoutePreferences = .resolve()) {
        guard isOn != hasOwnPreferences else { return }
        hasOwnPreferences = isOn
        guard isOn else { return }
        avoidsTolls = defaults.avoidsTolls
        avoidsHighways = defaults.avoidsHighways
    }

    mutating func add(_ coordinate: CLLocationCoordinate2D) {
        stops.append(Stop(coordinate: coordinate))
    }

    mutating func remove(_ id: UUID) {
        stops.removeAll { $0.id == id }
    }

    mutating func move(from source: IndexSet, to destination: Int) {
        var ids = Array(stops.indices)
        let moving = source.map { ids[$0] }
        let before = ids[..<destination].filter { !source.contains($0) }
        let after = ids[destination...].filter { !source.contains($0) }
        ids = before + moving + after
        stops = ids.map { stops[$0] }
    }

    mutating func type(_ name: String, for id: UUID) {
        guard let index = stops.firstIndex(where: { $0.id == id }), name != self.name(at: index) else { return }
        stops[index].typedName = name
    }

    /// The next stop to ask Apple about, one at a time.
    var unnamed: Stop? { stops.first { !$0.wasLookedUp && $0.typedName == nil } }

    mutating func answer(_ found: PlaceLookup.Found?, for id: UUID) {
        guard let index = stops.firstIndex(where: { $0.id == id }) else { return }
        stops[index].found = found
        stops[index].wasLookedUp = true
    }

    /// A stop Apple has no name for is called by its place in the list.
    func name(at index: Int) -> String {
        let stop = stops[index]
        return stop.typedName ?? stop.found?.name ?? TripStop.placeholder(at: index)
    }

    func makeTrip() -> (trip: Trip, stops: [TripStop]) {
        let trip = Trip(name: trimmedName, flowMode: flowMode)
        if hasOwnPreferences {
            trip.avoidsTolls = avoidsTolls
            trip.avoidsHighways = avoidsHighways
        }
        let made = stops.enumerated().map { index, draft in
            let typed = draft.typedName?.trimmingCharacters(in: .whitespaces) ?? ""
            let stop = TripStop(
                order: index,
                name: typed.isEmpty ? draft.found?.name ?? TripStop.placeholder(at: index) : typed,
                latitude: draft.coordinate.latitude,
                longitude: draft.coordinate.longitude,
                address: draft.found?.address
            )
            if typed.isEmpty, draft.found == nil { stop.needsName = true }
            return stop
        }
        return (trip, made)
    }
}
