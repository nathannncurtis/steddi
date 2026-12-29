import AppIntents
import CoreLocation
import SwiftData

/// "Hey Siri, how's my drive to work?" — returns the current ETA without opening the app.
struct CheckCommuteETAIntent: AppIntent {
    static var title: LocalizedStringResource = "Check Commute ETA"
    static var description: IntentDescription = "Check how long your commute will take right now."

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        if let reply = await MainActor.run(body: { Self.runningDriveReply() }) {
            return respond(reply)
        }

        let container: ModelContainer
        do {
            container = try ModelStoreLocator.makeReadOnlySharedContainer()
        } catch ModelStoreLocator.StoreError.sharedStoreUnavailable {
            // No store on disk yet — the user genuinely has no commutes.
            return respond("You haven't set up any commutes yet.")
        } catch {
            // The store exists but the read-only container couldn't OPEN it. The
            // migration-needed case surfaces here (the read-only store can't
            // migrate), so steer the user to open the app — the same copy the
            // fetch path uses — instead of falsely claiming they have no commutes.
            return respond("I couldn't read your commutes right now. Open Steddi once to finish updating, then try again.")
        }

        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Commute>(
            predicate: #Predicate { $0.isActive },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        // Guard the fetch the same way the open is guarded: a read-only
        // container can open fine but throw at fetch time when the on-disk
        // schema is behind (SwiftData defers the migration check, and a
        // read-only store can't migrate). Distinguish that failure from a
        // genuinely empty store so we don't tell a user with commutes that they
        // have none — steer them to open the app (which performs the migration).
        let commutes: [Commute]
        do {
            commutes = try context.fetch(descriptor)
        } catch {
            return respond("I couldn't read your commutes right now. Open Steddi once to finish updating, then try again.")
        }

        guard !commutes.isEmpty else {
            return respond("You haven't set up any commutes yet.")
        }

        // Models are tied to this context's thread, so everything is copied out before the first await.
        let snapshots = commutes.compactMap { CommuteETASnapshot(commute: $0) }
        guard let snapshot = Self.nextCommute(in: snapshots) else {
            return respond("Your commute isn't fully set up yet. Open Steddi to add its locations.")
        }

        let currentLocation = await OneShotLocation.current()
        let direction = Self.resolveDirection(snapshot: snapshot, currentLocation: currentLocation)

        let endpoints = snapshot.endpoints(for: direction)
        let startCoordinate = currentLocation?.coordinate ?? endpoints.startCoordinate

        do {
            let answer = try await DirectionsService().fetchCommuteETA(
                from: startCoordinate,
                to: endpoints.destinationCoordinate,
                savedLine: endpoints.savedLine
            )
            let eta = answer.duration
            // The usual time covers the whole saved route, so it only compares with a time for all of it.
            let isWholeCommute = answer.isPathAware
                && (currentLocation.map { snapshot.proximityDirection(currentLocation: $0) != nil } ?? true)
            return respond(Self.etaReply(
                destination: endpoints.destinationName,
                seconds: eta,
                typicalSeconds: isWholeCommute ? endpoints.typicalDurationSeconds : nil,
                arrivalTime: NavigationEngine.formatArrivalTime(eta)
            ))
        } catch {
            // Live traffic unavailable — fall back to the route's typical time.
            if let typical = endpoints.typicalDurationSeconds, typical > 0 {
                let minutes = max(1, Int((typical / 60).rounded()))
                return respond("I couldn't get live traffic, but your drive to \(endpoints.destinationName) is typically about \(Self.spokenDuration(minutes: minutes)).")
            }
            return respond("I couldn't calculate your commute ETA right now. Open Steddi for details.")
        }
    }

    // MARK: - Private

    private func respond(_ message: String) -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        .result(value: message, dialog: IntentDialog("\(message)"))
    }

    @MainActor
    private static func runningDriveReply() -> String? {
        let drive = NavigationStateManager.shared
        guard drive.isNavigating else { return nil }
        let destination = UserDefaults(suiteName: ModelStoreLocator.appGroupIdentifier)?
            .string(forKey: NavigationStateManager.kDestinationName)
        return liveReply(
            destination: destination, etaMinutes: drive.etaMinutes,
            arrivalTime: drive.arrivalTime, hasArrived: drive.hasArrived
        )
    }

    /// Nil when the running drive has nothing to say yet.
    static func liveReply(
        destination: String?, etaMinutes: Int, arrivalTime: String, hasArrived: Bool
    ) -> String? {
        let place = destination ?? "your destination"
        if hasArrived { return "You've arrived at \(place)." }
        guard etaMinutes > 0 else { return nil }
        let arrival = arrivalTime.isEmpty ? "" : ", arriving around \(arrivalTime)"
        return "You're \(spokenDuration(minutes: etaMinutes)) from \(place)\(arrival)."
    }

    static func etaReply(
        destination: String, seconds: TimeInterval, typicalSeconds: TimeInterval?, arrivalTime: String
    ) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        var comparison = ""
        if let typicalSeconds, typicalSeconds > 0 {
            let difference = minutes - Int((typicalSeconds / 60).rounded())
            if abs(difference) >= 5 {
                comparison = ", \(spokenDuration(minutes: abs(difference))) \(difference > 0 ? "longer" : "shorter") than usual"
            }
        }
        return "Your drive to \(destination) is about \(spokenDuration(minutes: minutes)) right now\(comparison). "
            + "Leave now and you'll arrive around \(arrivalTime)."
    }

    static func spokenDuration(minutes: Int) -> String {
        func count(_ value: Int, _ unit: String) -> String { "\(value) \(unit)\(value == 1 ? "" : "s")" }
        guard minutes >= 60 else { return count(minutes, "minute") }
        let rest = minutes % 60
        return count(minutes / 60, "hour") + (rest == 0 ? "" : " \(count(rest, "minute"))")
    }

    /// The commute whose window is open now, else the one that starts soonest, else the first.
    static func nextCommute(in snapshots: [CommuteETASnapshot], now: Date = Date()) -> CommuteETASnapshot? {
        if let current = snapshots.first(where: { $0.schedule.scheduledDirection(now: now) != nil }) {
            return current
        }
        let upcoming = snapshots.compactMap { snapshot in
            snapshot.schedule.nextScheduledWindow(now: now).map { (snapshot: snapshot, start: $0.start) }
        }
        return upcoming.min { $0.start < $1.start }?.snapshot ?? snapshots.first
    }

    /// Where the driver is standing decides, then the open window, then the next one.
    static func resolveDirection(
        snapshot: CommuteETASnapshot,
        currentLocation: CLLocation?,
        now: Date = Date()
    ) -> CommuteDirection {
        if let currentLocation,
           let proximity = snapshot.proximityDirection(currentLocation: currentLocation) {
            return proximity
        }
        if let scheduled = snapshot.schedule.scheduledDirection(now: now) {
            return scheduled
        }
        if let next = snapshot.schedule.nextScheduledDirection(now: now) {
            return next
        }
        return .originToDestination
    }
}

/// A plain, `Sendable` snapshot of everything `CheckCommuteETAIntent` needs from
/// a `@Model Commute` (its endpoints, schedule, and both directions' preferred
/// route durations). Built synchronously on the `ModelContext`'s executor before
/// any `await`, so the async ETA work never re-touches the non-`Sendable` model
/// or its lazily-faulted relationships off a resumed cooperative-pool thread.
/// Mirrors `CommuteNotificationService.CommuteSnapshot`.
struct CommuteETASnapshot: Sendable {
    /// Captured schedule rules (proximity-independent direction resolution).
    let schedule: CommuteScheduleSnapshot
    let toDestinationLine: String?
    let toOriginLine: String?
    let originCoordinate: CLLocationCoordinate2D
    let destinationCoordinate: CLLocationCoordinate2D
    let originName: String
    let destinationName: String
    /// Preferred-route typical duration (seconds) heading origin → destination.
    let toDestinationTypicalSeconds: TimeInterval?
    /// Preferred-route typical duration (seconds) heading destination → origin.
    let toOriginTypicalSeconds: TimeInterval?

    /// The resolved start/destination endpoints for a given travel direction.
    struct DirectionEndpoints {
        let startCoordinate: CLLocationCoordinate2D
        let destinationCoordinate: CLLocationCoordinate2D
        let destinationName: String
        let typicalDurationSeconds: TimeInterval?
        let savedLine: String?
    }

    /// Build the snapshot by reading every needed `@Model` property while still
    /// pinned to the context's executor. Returns nil if the commute has no
    /// origin/destination. MUST be called before any `await`.
    init?(commute: Commute) {
        guard let origin = commute.origin, let destination = commute.destination else {
            return nil
        }
        self.schedule = CommuteScheduleSnapshot(commute: commute)
        self.toDestinationLine = commute.preferredRoute(for: .originToDestination)?.encodedPolyline
        self.toOriginLine = commute.preferredRoute(for: .destinationToOrigin)?.encodedPolyline
        self.originCoordinate = origin.coordinate
        self.destinationCoordinate = destination.coordinate
        self.originName = origin.name
        self.destinationName = destination.name
        self.toDestinationTypicalSeconds = commute.preferredRoute(for: .originToDestination)?.typicalDurationSeconds
        self.toOriginTypicalSeconds = commute.preferredRoute(for: .destinationToOrigin)?.typicalDurationSeconds
    }

    /// Same rule as `CommuteDirectionResolver`: at one end, or within 600 m of it with the other
    /// end more than four times as far.
    func proximityDirection(currentLocation: CLLocation) -> CommuteDirection? {
        let atEnd: Double = 152
        let nearEnd: Double = 600
        let toOrigin = currentLocation.distance(
            from: CLLocation(latitude: originCoordinate.latitude, longitude: originCoordinate.longitude)
        )
        let toDestination = currentLocation.distance(
            from: CLLocation(latitude: destinationCoordinate.latitude, longitude: destinationCoordinate.longitude)
        )
        let near = min(toOrigin, toDestination), far = max(toOrigin, toDestination)
        guard far >= atEnd, near < atEnd || (near < nearEnd && far > near * 4) else { return nil }
        return toOrigin < toDestination ? .originToDestination : .destinationToOrigin
    }

    /// Endpoints (start, destination, name, typical duration) for a direction.
    func endpoints(for direction: CommuteDirection) -> DirectionEndpoints {
        switch direction {
        case .originToDestination:
            return DirectionEndpoints(
                startCoordinate: originCoordinate,
                destinationCoordinate: destinationCoordinate,
                destinationName: destinationName,
                typicalDurationSeconds: toDestinationTypicalSeconds,
                savedLine: toDestinationLine
            )
        case .destinationToOrigin:
            return DirectionEndpoints(
                startCoordinate: destinationCoordinate,
                destinationCoordinate: originCoordinate,
                destinationName: originName,
                typicalDurationSeconds: toOriginTypicalSeconds,
                savedLine: toOriginLine
            )
        }
    }
}

/// `Sendable` copy of a commute's schedule rules. Direction resolution by
/// schedule is pure logic over these captured strings/hours, so it runs safely
/// after an `await`. Mirrors `CommuteDirectionResolver.scheduledDirection` /
/// `nextScheduledDirection`, which read these same fields off the `@Model`.
struct CommuteScheduleSnapshot: Sendable {
    let toDestDays: String?
    let toDestStartHour: Int?
    let toDestEndHour: Int?
    let toOriginDays: String?
    let toOriginStartHour: Int?
    let toOriginEndHour: Int?

    init(commute: Commute) {
        self.toDestDays = commute.scheduleToDestDays
        self.toDestStartHour = commute.scheduleToDestStartHour
        self.toDestEndHour = commute.scheduleToDestEndHour
        self.toOriginDays = commute.scheduleToOriginDays
        self.toOriginStartHour = commute.scheduleToOriginStartHour
        self.toOriginEndHour = commute.scheduleToOriginEndHour
    }

    /// Direction whose schedule window is active at `now`, else nil.
    /// Value-copy mirror of `CommuteDirectionResolver.scheduledDirection`.
    ///
    /// Delegates the window test to the canonical
    /// `CommuteDirectionResolver.windowActive` (a same-module static over plain
    /// values) so the Siri path and the in-app path can never diverge. The
    /// previous in-line copy gated BOTH portions of a window on
    /// `days.contains(currentDay)`, which mis-resolved wrapping windows that span
    /// midnight (start > end, e.g. 22:00–06:00): `windowActive` attributes the
    /// morning portion (hour < end) to the PREVIOUS weekday, so a Monday-only
    /// 22→6 schedule is correctly active at Tuesday 02:00.
    func scheduledDirection(now: Date = Date()) -> CommuteDirection? {
        let cal = Calendar.current
        let currentDay = cal.component(.weekday, from: now)
        let currentHour = cal.component(.hour, from: now)

        if let daysStr = toDestDays, let startHour = toDestStartHour, let endHour = toDestEndHour {
            let days = Set(daysStr.split(separator: ",").compactMap { Int($0) })
            if CommuteDirectionResolver.windowActive(
                day: currentDay, hour: currentHour, days: days, start: startHour, end: endHour
            ) {
                return .originToDestination
            }
        }
        if let daysStr = toOriginDays, let startHour = toOriginStartHour, let endHour = toOriginEndHour {
            let days = Set(daysStr.split(separator: ",").compactMap { Int($0) })
            if CommuteDirectionResolver.windowActive(
                day: currentDay, hour: currentHour, days: days, start: startHour, end: endHour
            ) {
                return .destinationToOrigin
            }
        }
        return nil
    }

    func nextScheduledDirection(now: Date = Date()) -> CommuteDirection? {
        nextScheduledWindow(now: now)?.direction
    }

    /// Value-copy mirror of `CommuteDirectionResolver.nextScheduledDirection`.
    func nextScheduledWindow(now: Date = Date()) -> (start: Date, direction: CommuteDirection)? {
        let cal = Calendar.current
        let rules: [(days: String?, startHour: Int?, direction: CommuteDirection)] = [
            (toDestDays, toDestStartHour, .originToDestination),
            (toOriginDays, toOriginStartHour, .destinationToOrigin)
        ]

        var best: (start: Date, direction: CommuteDirection)?

        for rule in rules {
            guard let daysStr = rule.days, let startHour = rule.startHour else { continue }
            let days = Set(daysStr.split(separator: ",").compactMap { Int($0) })
            guard !days.isEmpty else { continue }

            for dayOffset in 0...7 {
                guard let day = cal.date(byAdding: .day, value: dayOffset, to: now),
                      days.contains(cal.component(.weekday, from: day)),
                      let start = cal.date(bySettingHour: startHour, minute: 0, second: 0, of: day),
                      start > now else { continue }
                if let current = best {
                    if start < current.start { best = (start, rule.direction) }
                } else {
                    best = (start, rule.direction)
                }
                break
            }
        }
        return best
    }
}
