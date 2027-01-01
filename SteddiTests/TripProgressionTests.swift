import Testing
import Foundation
import SwiftData
@testable import Steddi

// MARK: - TripProgression State Machine

@Suite("TripProgression")
struct TripProgressionTests {

    private func ids(_ count: Int) -> [UUID] {
        (0..<count).map { _ in UUID() }
    }

    // MARK: Position Resolution

    @Test("Unstarted trip resolves to index 0")
    func unstartedResolvesToZero() {
        let stops = ids(3)
        let progression = TripProgression(stopIds: stops, currentStopId: nil)
        #expect(progression.currentIndex == 0)
    }

    @Test("Dangling current id resolves to index 0")
    func danglingIdResolvesToZero() {
        let progression = TripProgression(stopIds: ids(3), currentStopId: UUID())
        #expect(progression.currentIndex == 0)
    }

    @Test("Current index follows the stop's ordinal")
    func currentIndexFollowsOrdinal() {
        let stops = ids(4)
        let progression = TripProgression(stopIds: stops, visited: [stops[0], stops[1]], currentStopId: stops[2])
        #expect(progression.currentIndex == 2)
        #expect(progression.remainingStopIds == [stops[3]])
    }

    @Test("Nothing comes after the last stop")
    func finalLegDetection() {
        let stops = ids(3)
        let progression = TripProgression(stopIds: stops, visited: [stops[0], stops[1]], currentStopId: stops[2])
        #expect(progression.currentIndex == 2)
        #expect(!progression.remainingStopIds.contains(stops[2]))
    }

    @Test("An empty trip has nothing to come")
    func emptyTripNoFinalLeg() {
        let progression = TripProgression(stopIds: [], currentStopId: nil)
        #expect(progression.remainingStopIds.isEmpty)
    }

    // MARK: Advancement

    @Test("Advance steps through every leg then completes")
    func advanceWalksAllLegs() {
        let stops = ids(3)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[0])

        #expect(progression.advance() == .nextLeg(stops[1]))
        #expect(progression.currentStopId == stops[1])

        #expect(progression.advance() == .nextLeg(stops[2]))
        #expect(progression.currentStopId == stops[2])

        #expect(progression.advance() == .completed)
        #expect(progression.currentStopId == nil)
    }

    @Test("Advance on a single-stop trip completes immediately")
    func singleStopCompletes() {
        let stops = ids(1)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[0])
        #expect(progression.advance() == .completed)
    }

    @Test("Advance from an unstarted trip moves to the second stop")
    func advanceFromUnstarted() {
        let stops = ids(2)
        var progression = TripProgression(stopIds: stops, currentStopId: nil)
        #expect(progression.advance() == .nextLeg(stops[1]))
    }

    // MARK: Stop Deletion

    @Test("Deleting a stop after the current one leaves position alone")
    func deleteAfterCurrentNoChange() {
        let stops = ids(4)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[1])
        progression.removeStop(id: stops[3])
        #expect(progression.currentStopId == stops[1])
        #expect(progression.currentIndex == 1)
        #expect(progression.stopIds == [stops[0], stops[1], stops[2]])
    }

    @Test("Deleting a stop before the current one keeps identity, shifts ordinal")
    func deleteBeforeCurrentShiftsOrdinal() {
        let stops = ids(4)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[2])
        progression.removeStop(id: stops[0])
        #expect(progression.currentStopId == stops[2])
        #expect(progression.currentIndex == 1)
    }

    @Test("Deleting the next stop goes on to the one after it, not back to one already visited")
    func deleteCurrentMovesOn() {
        let stops = ids(4)
        var progression = TripProgression(stopIds: stops, visited: [stops[0], stops[1]], currentStopId: stops[2])
        progression.removeStop(id: stops[2])
        #expect(progression.currentStopId == stops[3])
        #expect(progression.currentIndex == 2)
    }

    @Test("Deleting the last stop left ends the trip")
    func deleteLastLeft() {
        let stops = ids(2)
        var progression = TripProgression(stopIds: stops, visited: [stops[0]], currentStopId: stops[1])
        progression.removeStop(id: stops[1])
        #expect(progression.currentStopId == nil)
    }

    @Test("Deleting the current first stop clamps to the new first stop")
    func deleteCurrentFirstClamps() {
        let stops = ids(3)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[0])
        progression.removeStop(id: stops[0])
        #expect(progression.currentStopId == stops[1])
        #expect(progression.currentIndex == 0)
    }

    @Test("Deleting the only stop clears the position")
    func deleteOnlyStopClears() {
        let stops = ids(1)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[0])
        progression.removeStop(id: stops[0])
        #expect(progression.currentStopId == nil)
        #expect(progression.stopIds.isEmpty)
    }

    @Test("Deleting an unknown id is a no-op")
    func deleteUnknownIdNoOp() {
        let stops = ids(2)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[1])
        progression.removeStop(id: UUID())
        #expect(progression.stopIds == stops)
        #expect(progression.currentStopId == stops[1])
    }

    // MARK: Reordering

    @Test("The stop being driven to stays the target when the list is reordered")
    func reorderWhileDriving() {
        let stops = ids(4)
        var progression = TripProgression(stopIds: stops, visited: [stops[0], stops[1]], currentStopId: stops[2])
        progression.reorder(to: [stops[1], stops[3], stops[2], stops[0]], isDriving: true)
        #expect(progression.currentStopId == stops[2])
        #expect(progression.remainingStopIds == [stops[3]])
        #expect(progression.advance() == .nextLeg(stops[3]))
        #expect(progression.advance() == .completed)
    }

    @Test("A waiting trip goes to the first stop not visited, and a visited one moved down is not driven to again")
    func reorderWhileWaiting() {
        let stops = ids(4)
        var progression = TripProgression(stopIds: stops, visited: [stops[0]], currentStopId: stops[1])
        progression.reorder(to: [stops[3], stops[1], stops[0], stops[2]], isDriving: false)
        #expect(progression.currentStopId == stops[3])
        #expect(progression.advance() == .nextLeg(stops[1]))
        #expect(progression.advance() == .nextLeg(stops[2]))
        #expect(progression.advance() == .completed)
    }

    @Test("A stop moved ahead of the current one is still driven to")
    func movedAheadIsNotDropped() {
        let stops = ids(3)
        var progression = TripProgression(stopIds: stops, currentStopId: stops[0])
        progression.reorder(to: [stops[2], stops[0], stops[1]], isDriving: true)
        #expect(progression.advance() == .nextLeg(stops[2]))
    }
}

// MARK: - Trip-Aware ETA Summation

@Suite("TripProgression ETA")
struct TripProgressionETATests {

    @Test("Saved duration wins over distance fallback")
    func savedDurationWins() {
        let leg = TripProgression.LegEstimate(savedDurationSeconds: 600, straightLineMeters: 100_000)
        #expect(TripProgression.estimatedSeconds(for: leg) == 600)
    }

    private func estimate(miles: Double, saved: Double? = nil) -> TimeInterval {
        TripProgression.estimatedSeconds(for: .init(
            savedDurationSeconds: saved, straightLineMeters: miles * 1_609.344
        ))
    }

    @Test("A short leg is guessed at town speed and a long one at freeway speed", arguments: [
        (3.0, 7.8), (5.0, 13.0), (27.5, 44.0), (50.0, 60.0), (300.0, 360.0),
    ])
    func guess(miles: Double, minutes: Double) {
        #expect(abs(estimate(miles: miles) / 60 - minutes) < 0.1)
    }

    @Test("Zero saved duration is treated as missing")
    func zeroSavedDurationFallsBack() {
        #expect(estimate(miles: 3, saved: 0) == estimate(miles: 3))
    }

    @Test("Remaining trip seconds sums current leg plus all remaining legs")
    func remainingTripSums() {
        let legs = [
            TripProgression.LegEstimate(savedDurationSeconds: 300, straightLineMeters: 0),
            TripProgression.LegEstimate(savedDurationSeconds: nil, straightLineMeters: 3 * 1_609.344)
        ]
        let total = TripProgression.remainingTripSeconds(currentLegSeconds: 120, remainingLegs: legs)
        #expect(abs(total - (120 + 300 + estimate(miles: 3))) < 0.001)
    }

    @Test("A guess over an hour is given to the quarter hour, and a known time to the minute")
    func words() {
        let known = TripProgression.LegEstimate(savedDurationSeconds: 300, straightLineMeters: 0)
        let guessed = TripProgression.LegEstimate(savedDurationSeconds: nil, straightLineMeters: 1_000)
        #expect(TripProgression.remainingText(seconds: 32_200, legs: [known, guessed]) == "About 9 hr")
        #expect(TripProgression.remainingText(seconds: 2_400, legs: [guessed]) == "About 40 min")
        #expect(TripProgression.remainingText(seconds: 4_200, legs: [known]) == "1 hr 10 min")
    }

    @Test("No remaining legs returns just the current leg ETA")
    func finalLegOnlyCurrentETA() {
        let total = TripProgression.remainingTripSeconds(currentLegSeconds: 480, remainingLegs: [])
        #expect(total == 480)
    }

    @Test("Negative current leg ETA clamps to zero")
    func negativeCurrentClamps() {
        let legs = [TripProgression.LegEstimate(savedDurationSeconds: 60, straightLineMeters: 0)]
        let total = TripProgression.remainingTripSeconds(currentLegSeconds: -10, remainingLegs: legs)
        #expect(total == 60)
    }
}

// MARK: - Trip Model Lifecycle (SwiftData)

@MainActor
@Suite("Trip model lifecycle")
struct TripModelLifecycleTests {

    /// In-memory container with a trip of `count` stops, inserted and saved.
    /// The context is returned so callers keep mutating the same registration.
    private func makeTrip(
        stopCount: Int,
        flowMode: TripFlowMode = .continuous
    ) throws -> (container: ModelContainer, context: ModelContext, trip: Trip) {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
        let context = ModelContext(container)

        let trip = Trip(name: "Coast Run", flowMode: flowMode)
        context.insert(trip)
        for i in 0..<stopCount {
            let stop = TripStop(
                order: i,
                name: "Stop \(i)",
                latitude: 34.0 + Double(i) * 0.1,
                longitude: -118.0 - Double(i) * 0.1
            )
            context.insert(stop)
            stop.trip = trip
        }
        try context.save()
        return (container, context, trip)
    }

    @Test("Ordered stops sort by order regardless of insertion")
    func orderedStopsSorted() throws {
        let (_, context, trip) = try makeTrip(stopCount: 0)
        for order in [2, 0, 1] {
            let stop = TripStop(order: order, name: "Stop \(order)", latitude: 34, longitude: -118)
            context.insert(stop)
            stop.trip = trip
        }
        try context.save()
        #expect(trip.orderedStops.map(\.order) == [0, 1, 2])
        #expect(trip.orderedStops.map(\.name) == ["Stop 0", "Stop 1", "Stop 2"])
    }

    @Test("Start pins position to the first stop")
    func startPinsFirstStop() throws {
        let (_, _, trip) = try makeTrip(stopCount: 3)
        #expect(!trip.isInProgress)
        trip.start()
        #expect(trip.isInProgress)
        #expect(trip.currentStopIndex == 0)
        #expect(trip.currentStop?.name == "Stop 0")
        #expect(trip.remainingStops.count == 2)
    }

    @Test("Arrival advances position and completion archives the trip")
    func arrivalAdvancesAndCompletes() throws {
        let (_, _, trip) = try makeTrip(stopCount: 2)
        trip.start()

        let first = trip.advanceAfterArrival()
        #expect(first == .nextLeg(trip.orderedStops[1].id))
        #expect(trip.currentStopIndex == 1)
        #expect(trip.completedAt == nil)

        let second = trip.advanceAfterArrival()
        #expect(second == .completed)
        #expect(trip.completedAt != nil)
        #expect(trip.isArchived)
        #expect(trip.currentStopId == nil)
        #expect(!trip.isInProgress)
    }

    @Test("Deleting the next stop mid-trip goes on to the one after it and renumbers")
    func deleteCurrentStopMovesOn() throws {
        let (_, _, trip) = try makeTrip(stopCount: 4)
        trip.start()
        trip.advanceAfterArrival()
        trip.advanceAfterArrival()
        let current = try #require(trip.currentStop)
        #expect(current.name == "Stop 2")
        trip.removeStop(current)

        #expect(trip.currentStop?.name == "Stop 3")
        #expect(trip.legNumber == 3)
        #expect(trip.orderedStops.map(\.order) == [0, 1, 2])
        #expect(trip.orderedStops.map(\.name) == ["Stop 0", "Stop 1", "Stop 3"])

        trip.removeStop(trip.orderedStops[2])
        #expect(!trip.isInProgress)
        #expect(trip.isArchived)
    }

    @Test("A trip from an earlier version counts the stops before its place as visited, once")
    func earlierVersion() throws {
        let (_, _, trip) = try makeTrip(stopCount: 4)
        trip.start()
        trip.currentStopId = trip.orderedStops[2].id
        trip.goesByChecks = nil
        trip.checkPassedStops()
        #expect(trip.orderedStops.map { $0.arrivalTime != nil } == [true, true, false, false])
        #expect(trip.legNumber == 3)
        let result = trip.advanceAfterArrival()
        #expect(result == .nextLeg(trip.orderedStops[3].id))
    }

    @Test("Driving a finished trip again clears the checks of the last time")
    func againFromTheStart() throws {
        let (_, _, trip) = try makeTrip(stopCount: 2)
        trip.start()
        trip.advanceAfterArrival()
        trip.advanceAfterArrival()
        trip.start()
        #expect(trip.legNumber == 1)
        #expect(trip.remainingStops.count == 1)
    }

    @Test("Resuming is offered for a week, and not after it was closed until the trip is driven again")
    func resumeOffer() throws {
        let (_, _, trip) = try makeTrip(stopCount: 3)
        #expect(!trip.offersResume())
        trip.start()
        let driven = Date()
        trip.lastNavigatedAt = driven
        #expect(trip.offersResume(now: driven.addingTimeInterval(6 * 86_400)))
        #expect(!trip.offersResume(now: driven.addingTimeInterval(8 * 86_400)))
        trip.resumeDismissedAt = driven.addingTimeInterval(60)
        #expect(!trip.offersResume(now: driven.addingTimeInterval(120)))
        trip.lastNavigatedAt = driven.addingTimeInterval(3_600)
        #expect(trip.offersResume(now: driven.addingTimeInterval(3_700)))
    }

    @Test("A trip not started yet shows its first stop")
    func firstStopOfANewTrip() throws {
        let (_, _, trip) = try makeTrip(stopCount: 2)
        #expect(trip.nextStop?.name == "Stop 0")
        #expect(trip.legNumber == 1)
    }

    @Test("Deleting a non-current stop keeps the navigation position")
    func deleteOtherStopKeepsPosition() throws {
        let (_, _, trip) = try makeTrip(stopCount: 3)
        trip.start()
        trip.advanceAfterArrival()
        let current = try #require(trip.currentStop)

        trip.removeStop(trip.orderedStops[2])
        #expect(trip.currentStop?.id == current.id)

        trip.removeStop(trip.orderedStops[0])
        #expect(trip.currentStop?.id == current.id)
        #expect(trip.currentStopIndex == 0)
        #expect(trip.orderedStops.map(\.order) == [0])
    }

    @Test("Reorder after partial completion keeps the current stop by identity")
    func reorderKeepsCurrentStop() throws {
        let (_, _, trip) = try makeTrip(stopCount: 4)
        trip.start()
        trip.advanceAfterArrival()
        trip.advanceAfterArrival()
        let current = try #require(trip.currentStop)
        #expect(current.name == "Stop 2")

        // Drag the current stop to the front.
        var newOrder = trip.orderedStops
        newOrder.removeAll { $0.id == current.id }
        newOrder.insert(current, at: 0)
        trip.reorderStops(newOrder, isDriving: true)

        #expect(trip.currentStop?.id == current.id)
        #expect(trip.currentStopIndex == 0)
        // The two visited stops now come after it and are not driven to again.
        #expect(trip.remainingStops.map(\.name) == ["Stop 3"])
        #expect(trip.lastUsedAt == trip.changedAt)
    }

    @Test("Resume after relaunch resolves the persisted stop id")
    func resumeResolvesPersistedId() throws {
        let (container, context, trip) = try makeTrip(stopCount: 3)
        trip.start()
        trip.advanceAfterArrival()
        let savedId = try #require(trip.currentStopId)
        try context.save()

        // Fresh context = relaunch. Position survives by UUID.
        let fetched = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        let revived = try #require(fetched.first)
        #expect(revived.currentStopId == savedId)
        #expect(revived.currentStopIndex == 1)
        #expect(revived.isInProgress)
        #expect(revived.currentStop?.name == "Stop 1")
    }

    @Test("Reset progress clears position, completion, and arrival times")
    func resetProgressClears() throws {
        let (_, _, trip) = try makeTrip(stopCount: 2)
        trip.start()
        trip.orderedStops[0].arrivalTime = Date()
        trip.advanceAfterArrival()
        trip.advanceAfterArrival()
        #expect(trip.isArchived)

        trip.resetProgress()
        #expect(trip.currentStopId == nil)
        #expect(trip.completedAt == nil)
        #expect(!trip.isArchived)
        #expect(trip.orderedStops.allSatisfy { $0.arrivalTime == nil })
    }

    @Test("Current stop survives a stop deleted outside removeStop")
    func currentStopSurvivesExternalDeletion() throws {
        let (_, context, trip) = try makeTrip(stopCount: 4)
        trip.start()
        trip.advanceAfterArrival()
        trip.advanceAfterArrival()
        let current = try #require(trip.currentStop)
        #expect(current.name == "Stop 2")

        // Delete a stop AFTER the current one straight through the context,
        // bypassing Trip.removeStop entirely (the external-mutation path).
        context.delete(trip.orderedStops[3])
        try context.save()

        // Position resolves by id, unaffected by the desynced ordinals.
        #expect(trip.currentStop?.id == current.id)
        #expect(trip.currentStopIndex == 2)
        #expect(trip.remainingStops.isEmpty)
    }

    @Test("When the next stop was deleted elsewhere, the trip goes to the first one not visited")
    func orphanedCurrentId() throws {
        let (_, context, trip) = try makeTrip(stopCount: 4)
        trip.start()
        trip.advanceAfterArrival()
        context.delete(trip.orderedStops[1])
        try context.save()

        #expect(trip.orderedStops.count == 3)
        #expect(trip.currentStop?.name == "Stop 2")
        #expect(trip.remainingStops.map(\.name) == ["Stop 3"])
    }

    @Test("Deleting a trip cascades to its stops")
    func deleteCascadesToStops() throws {
        let (_, context, trip) = try makeTrip(stopCount: 3)
        context.delete(trip)
        try context.save()

        #expect(try context.fetch(FetchDescriptor<Trip>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<TripStop>()).isEmpty)
    }

    @Test("Saved route on a stop persists duration for ETA summation")
    func savedRoutePersistsDuration() throws {
        let (container, context, trip) = try makeTrip(stopCount: 2)
        let route = Route(rank: 0, encodedPolyline: "abc", typicalDurationSeconds: 540, source: .recorded)
        context.insert(route)
        trip.orderedStops[1].savedRoute = route
        try context.save()

        let fetched = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        let revived = try #require(fetched.first)
        #expect(revived.orderedStops[1].savedRoute?.typicalDurationSeconds == 540)
        #expect(revived.orderedStops[0].savedRoute == nil)
    }

    @Test("Per-stop preferences override trip, trip overrides defaults")
    func routePreferenceLayering() throws {
        let (_, _, trip) = try makeTrip(stopCount: 2)
        UserDefaults.standard.removeObject(forKey: "steddi.defaultAvoidsTolls")
        UserDefaults.standard.removeObject(forKey: "steddi.defaultAvoidsHighways")

        // Global defaults (false) when nothing is set.
        #expect(trip.routePreferences(for: trip.orderedStops[0]).avoidsTolls == false)

        // Trip-level override.
        trip.avoidsTolls = true
        #expect(trip.routePreferences(for: trip.orderedStops[0]).avoidsTolls == true)

        // Stop-level override beats the trip.
        trip.orderedStops[0].avoidsTolls = false
        #expect(trip.routePreferences(for: trip.orderedStops[0]).avoidsTolls == false)
        // Other stops still inherit the trip override.
        #expect(trip.routePreferences(for: trip.orderedStops[1]).avoidsTolls == true)
    }
}
