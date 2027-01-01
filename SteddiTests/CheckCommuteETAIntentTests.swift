import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

/// Tests for `CheckCommuteETAIntent`'s `Sendable` snapshot + value-only direction
/// resolution. Snapshots are built synchronously on the `ModelContext`'s executor
/// (no `@Model` access after the intent's `await`s); these tests exercise that
/// seam directly so the post-`await` selection logic is verified without a live
/// Siri/location stack.
private func makeScheduledCommute() throws -> (ModelContainer, Commute) {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
    let context = ModelContext(container)

    let home = PinnedLocation(name: "Home", latitude: 34.05, longitude: -118.25)
    let work = PinnedLocation(name: "Work", latitude: 34.10, longitude: -118.40)
    let commute = Commute(name: "Work Commute", origin: home, destination: work)
    commute.scheduleToDestDays = "2,3,4,5,6"
    commute.scheduleToDestStartHour = 6
    commute.scheduleToDestEndHour = 10
    commute.scheduleToOriginDays = "2,3,4,5,6"
    commute.scheduleToOriginStartHour = 15
    commute.scheduleToOriginEndHour = 19

    // Preferred routes per direction with distinct typical durations.
    let toWork = Route(rank: 0, encodedPolyline: "out", typicalDurationSeconds: 1200, direction: .originToDestination)  // 20 min
    let toHome = Route(rank: 0, encodedPolyline: "back", typicalDurationSeconds: 1800, direction: .destinationToOrigin)  // 30 min
    commute.routes = [toWork, toHome]

    context.insert(commute)
    return (container, commute)
}

private func date(year: Int = 2026, month: Int = 6, day: Int, hour: Int) throws -> Date {
    let comps = DateComponents(year: year, month: month, day: day, hour: hour)
    return try #require(Calendar.current.date(from: comps))
}

@Suite("CommuteETASnapshot")
struct CommuteETASnapshotTests {

    @Test("Captures both endpoints, names, and per-direction typical durations")
    func capturesEndpointsAndDurations() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))

        #expect(snapshot.originName == "Home")
        #expect(snapshot.destinationName == "Work")
        #expect(snapshot.originCoordinate.latitude == 34.05)
        #expect(snapshot.destinationCoordinate.latitude == 34.10)
        #expect(snapshot.toDestinationTypicalSeconds == 1200)
        #expect(snapshot.toOriginTypicalSeconds == 1800)
    }

    @Test("Returns nil when the commute has no endpoints")
    func nilWithoutEndpoints() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
        let context = ModelContext(container)
        let commute = Commute(name: "Incomplete")
        context.insert(commute)
        _ = container

        #expect(CommuteETASnapshot(commute: commute) == nil)
    }

    @Test("Endpoints for to-destination use the destination + its typical duration")
    func endpointsToDestination() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let ep = snapshot.endpoints(for: .originToDestination)

        #expect(ep.destinationName == "Work")
        #expect(ep.startCoordinate.latitude == 34.05)
        #expect(ep.destinationCoordinate.latitude == 34.10)
        #expect(ep.typicalDurationSeconds == 1200)
        #expect(ep.savedLine == "out")
    }

    @Test("Endpoints for to-origin flip start/destination and use the to-home duration")
    func endpointsToOrigin() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let ep = snapshot.endpoints(for: .destinationToOrigin)

        #expect(ep.destinationName == "Home")
        #expect(ep.startCoordinate.latitude == 34.10)
        #expect(ep.destinationCoordinate.latitude == 34.05)
        #expect(ep.typicalDurationSeconds == 1800)
        #expect(ep.savedLine == "back")
    }
}

@Suite("CheckCommuteETAIntent.resolveDirection")
struct ETAResolveDirectionTests {

    @Test("Location at origin resolves to-destination regardless of schedule")
    func proximityAtOrigin() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let atHome = CLLocation(latitude: 34.05, longitude: -118.25)
        // Noon: no active window, so only proximity drives this.
        let mondayNoon = try date(day: 8, hour: 12)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: atHome, now: mondayNoon
        )
        #expect(direction == .originToDestination)
    }

    @Test("No location, active morning window resolves to-destination")
    func scheduleMorning() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let monday8am = try date(day: 8, hour: 8)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: nil, now: monday8am
        )
        #expect(direction == .originToDestination)
    }

    @Test("No location, active afternoon window resolves to-origin")
    func scheduleAfternoon() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let monday4pm = try date(day: 8, hour: 16)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: nil, now: monday4pm
        )
        #expect(direction == .destinationToOrigin)
    }

    @Test("No location, midday between windows falls back to next window (afternoon)")
    func middayNextWindow() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let mondayNoon = try date(day: 8, hour: 12)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: nil, now: mondayNoon
        )
        #expect(direction == .destinationToOrigin)
    }

    @Test("Location away from endpoints with no active window uses the schedule")
    func awayFromEndpointsUsesSchedule() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let elsewhere = CLLocation(latitude: 33.90, longitude: -118.00)
        let monday8am = try date(day: 8, hour: 8)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: elsewhere, now: monday8am
        )
        #expect(direction == .originToDestination)
    }
}

// MARK: - Overnight / midnight-wrapping schedule windows

/// The intent's snapshot used to keep its OWN window-test (`hourInWindow`) that
/// gated BOTH portions of a wrapping window on `days.contains(today)`, diverging
/// from the canonical `CommuteDirectionResolver.windowActive` (which attributes
/// the post-midnight morning portion to the PREVIOUS weekday). That mis-resolved
/// the direction for any commute with an overnight window. These exercise a
/// night-shift commute whose to-destination window wraps past midnight.
@Suite("CheckCommuteETAIntent overnight schedule windows")
struct ETAOvernightWindowTests {

    /// Monday-only night-shift outbound: 22:00 → 06:00 to-destination. A Tuesday
    /// daytime to-origin window (09:00–17:00) exists so a wrong post-midnight
    /// resolution would be observable (it would fall through to the Tuesday
    /// to-origin window and speak the wrong direction).
    private func makeNightShiftCommute() throws -> (ModelContainer, Commute) {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
        let context = ModelContext(container)

        let home = PinnedLocation(name: "Home", latitude: 34.05, longitude: -118.25)
        let work = PinnedLocation(name: "Work", latitude: 34.10, longitude: -118.40)
        let commute = Commute(name: "Night Shift", origin: home, destination: work)
        // To-destination wraps midnight: Monday (weekday 2) 22:00 → 06:00.
        commute.scheduleToDestDays = "2"
        commute.scheduleToDestStartHour = 22
        commute.scheduleToDestEndHour = 6
        // Tuesday (weekday 3) daytime return: 09:00 → 17:00.
        commute.scheduleToOriginDays = "3"
        commute.scheduleToOriginStartHour = 9
        commute.scheduleToOriginEndHour = 17

        let toWork = Route(rank: 0, encodedPolyline: "", typicalDurationSeconds: 1200, direction: .originToDestination)
        let toHome = Route(rank: 0, encodedPolyline: "", typicalDurationSeconds: 1800, direction: .destinationToOrigin)
        commute.routes = [toWork, toHome]
        context.insert(commute)
        return (container, commute)
    }

    @Test("Before midnight inside the wrapping window resolves to-destination")
    func beforeMidnightInWindow() throws {
        let (container, commute) = try makeNightShiftCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        // Monday (June 8) 23:00 — evening portion, day matches Monday.
        let mondayNight = try date(day: 8, hour: 23)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: nil, now: mondayNight
        )
        #expect(direction == .originToDestination)
    }

    @Test("After midnight inside the wrapping window still resolves to-destination (prev-day attribution)")
    func afterMidnightInWindow() throws {
        let (container, commute) = try makeNightShiftCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        // Tuesday (June 9) 02:00 — morning portion of Monday's 22→6 window.
        // The buggy copy checked days.contains(Tuesday)=false and fell through to
        // the Tuesday to-origin window, speaking the WRONG direction.
        let tuesdayEarly = try date(day: 9, hour: 2)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: nil, now: tuesdayEarly
        )
        #expect(direction == .originToDestination)
    }

    @Test("Outside the wrapping window falls through to the next scheduled direction")
    func outsideWindow() throws {
        let (container, commute) = try makeNightShiftCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        // Tuesday (June 9) 07:00 — past the 06:00 end, before the 09:00 to-origin
        // window. No active window, so the next scheduled (Tuesday to-origin) wins.
        let tuesdayMorning = try date(day: 9, hour: 7)

        let direction = CheckCommuteETAIntent.resolveDirection(
            snapshot: snapshot, currentLocation: nil, now: tuesdayMorning
        )
        #expect(direction == .destinationToOrigin)
    }

    @Test("Wrapping window is NOT active the night before its scheduled day")
    func notActiveWrongNight() throws {
        let (container, commute) = try makeNightShiftCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        // Monday (June 8) 02:00 — morning portion belongs to SUNDAY, not Monday,
        // so the Monday-only window must NOT be active here.
        let mondayEarly = try date(day: 8, hour: 2)

        let scheduled = snapshot.schedule.scheduledDirection(now: mondayEarly)
        #expect(scheduled == nil, "Monday-only 22→6 must not be active Monday 02:00")
    }
}

@Suite("CheckCommuteETAIntent replies")
struct CheckCommuteETAReplyTests {

    @Test("Mid-drive, the answer is about the running drive")
    func liveDrive() {
        let reply = CheckCommuteETAIntent.liveReply(
            destination: "Office", etaMinutes: 12, arrivalTime: "8:42 AM", hasArrived: false
        )
        #expect(reply == "You're 12 minutes from Office, arriving around 8:42 AM.")
        #expect(CheckCommuteETAIntent.liveReply(
            destination: "Office", etaMinutes: 0, arrivalTime: "", hasArrived: false
        ) == nil)
    }

    @Test("Says when traffic is worse than usual, and only when it matters")
    func comparison() {
        func reply(usual: TimeInterval?) -> String {
            CheckCommuteETAIntent.etaReply(
                destination: "Office", seconds: 35 * 60, usualSeconds: usual, arrivalTime: "8:42 AM"
            )
        }
        #expect(reply(usual: 25 * 60).contains("35 minutes right now, 10 minutes longer than usual."))
        #expect(!reply(usual: 33 * 60).contains("usual"))
        #expect(!reply(usual: nil).contains("usual"))
        #expect(CheckCommuteETAIntent.spokenDuration(minutes: 1) == "1 minute")
        #expect(CheckCommuteETAIntent.spokenDuration(minutes: 61) == "1 hour 1 minute")
    }

    @Test("Siri compares with traffic on earlier days, and never calls the saved time usual")
    func usualComesFromEarlierDays() throws {
        let (container, commute) = try makeScheduledCommute()
        defer { withExtendedLifetime(container) {} }
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        let baseline = CommuteETABaseline(
            defaults: try #require(UserDefaults(suiteName: "siri.\(UUID().uuidString)"))
        )
        let now = try date(day: 8, hour: 8)
        func usual() -> TimeInterval? {
            snapshot.usualSeconds(for: .originToDestination, now: now, baseline: baseline)
        }
        #expect(usual() == nil)
        let ends = snapshot.endpoints(for: .originToDestination)
        for day in 1...3 {
            baseline.record(
                seconds: 2100, commuteId: commute.id, direction: .originToDestination,
                route: snapshot.toDestinationRouteID, from: ends.startCoordinate, to: ends.destinationCoordinate,
                now: now.addingTimeInterval(-86_400 * Double(day))
            )
        }
        #expect(usual() == 2100)

        let offline = CheckCommuteETAIntent.offlineReply(
            destination: "Work", usualSeconds: nil, savedSeconds: 1200
        )
        #expect(offline == "I couldn't get live traffic. Your saved route to Work takes about 20 minutes.")
    }

    @Test("Asked hours after arriving with the phone locked, Siri no longer talks about that drive")
    @MainActor
    func arrivalGoesOutOfDate() async {
        let h = DriveHarness()
        h.useSavedCommute(lengthMeters: 1_000)
        _ = await h.session.start(.commute(id: nil, direction: .originToDestination))
        h.drive(from: 0, to: 950)
        h.arrive(lengthMeters: 1_000)
        h.mirror.hasArrived = true

        h.clock.advance(60)
        let justArrived = CheckCommuteETAIntent.runningDriveReply(session: h.session, drive: h.mirror)
        #expect(justArrived?.hasPrefix("You've arrived at") == true)

        h.clock.advance(8 * 3600)
        #expect(CheckCommuteETAIntent.runningDriveReply(session: h.session, drive: h.mirror) == nil)
        #expect(h.session.phase == .idle)
    }

    @Test("With location off, the answer names where the drive is counted from and says what to turn on")
    func withoutLocation() {
        let reply = CheckCommuteETAIntent.etaReply(
            destination: "Office", start: "Home", seconds: 24.2 * 60, usualSeconds: nil,
            arrivalTime: "8:42 AM", problem: .off
        )
        #expect(reply == "Your drive from Home to Office is about 25 minutes right now. "
            + "Leave now and you'll arrive around 8:42 AM. " + LocationProblem.off.message)
    }

    @Test("Parked at the far side of a large lot still counts as being there")
    func nearbyEnd() throws {
        let (container, commute) = try makeScheduledCommute()
        _ = container
        let snapshot = try #require(CommuteETASnapshot(commute: commute))
        func direction(metersNorthOfWork meters: Double) -> CommuteDirection? {
            snapshot.proximityDirection(
                currentLocation: CLLocation(latitude: 34.10 + meters / 111_000, longitude: -118.40)
            )
        }
        #expect(direction(metersNorthOfWork: 100) == .destinationToOrigin)
        #expect(direction(metersNorthOfWork: 500) == .destinationToOrigin)
        #expect(direction(metersNorthOfWork: 700) == nil)
    }

    @Test("With several commutes, the next one to leave is the one answered")
    func picksNextCommute() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ModelStoreLocator.schema, configurations: [config])
        let context = ModelContext(container)
        func snapshot(_ name: String, start: Int?) throws -> CommuteETASnapshot {
            let commute = Commute(
                name: name,
                origin: PinnedLocation(name: "Home", latitude: 40, longitude: -100),
                destination: PinnedLocation(name: name, latitude: 41, longitude: -100)
            )
            if let start {
                commute.scheduleToDestDays = "1,2,3,4,5,6,7"
                commute.scheduleToDestStartHour = start
                commute.scheduleToDestEndHour = start + 2
            }
            context.insert(commute)
            return try #require(CommuteETASnapshot(commute: commute))
        }
        let unscheduled = try snapshot("Cabin", start: nil)
        let morning = try snapshot("Office", start: 7)
        let evening = try snapshot("Gym", start: 18)
        let all = [unscheduled, evening, morning]

        func pick(hour: Int) throws -> String? {
            CheckCommuteETAIntent.nextCommute(in: all, now: try date(day: 8, hour: hour))?.destinationName
        }
        #expect(try pick(hour: 5) == "Office")
        #expect(try pick(hour: 12) == "Gym")
        #expect(try pick(hour: 19) == "Gym")
        #expect(CheckCommuteETAIntent.nextCommute(in: [unscheduled])?.destinationName == "Cabin")
    }
}
