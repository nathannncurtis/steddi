import AppIntents
import CoreLocation
import SwiftData

/// "Hey Siri, how's my drive to work?" — returns the current ETA without opening the app.
struct CheckCommuteETAIntent: AppIntent {
    static var title: LocalizedStringResource = "Check Commute ETA"
    static var description: IntentDescription = "Check how long your commute will take right now."

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        if let reply = await MainActor.run(body: { Self.runningDriveReply(session: DriveSession.shared, drive: NavigationStateManager.shared) }) {
            return respond(reply)
        }

        let container: ModelContainer
        do {
            container = try ModelStoreLocator.makeReadOnlySharedContainer()
        } catch ModelStoreLocator.StoreError.sharedStoreUnavailable {
            return respond("You haven't set up any commutes yet.")
        } catch {
            // A read-only store can't migrate; opening the app does.
            return respond("I couldn't read your commutes right now. Open Steddi once to finish updating, then try again.")
        }

        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Commute>(
            predicate: #Predicate { $0.isActive },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        // SwiftData can put the migration check off until the fetch.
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

        let problem = await MainActor.run { LocationProblem.access() }
        // An approximate position can be miles off, so it says nothing about direction or drive time.
        var currentLocation: CLLocation?
        if problem == nil { currentLocation = await OneShotLocation.current() }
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
            // The usual time covers the whole commute on the same roads, so it only compares with a time for that.
            let isWholeCommute = (answer.isPathAware || endpoints.savedLine == nil)
                && (currentLocation.map { snapshot.proximityDirection(currentLocation: $0) != nil } ?? true)
            return respond(Self.etaReply(
                destination: endpoints.destinationName,
                start: currentLocation == nil ? endpoints.startName : nil,
                seconds: eta,
                usualSeconds: isWholeCommute ? snapshot.usualSeconds(for: direction, now: Date()) : nil,
                arrivalTime: NavigationEngine.formatArrivalTime(eta),
                problem: problem
            ))
        } catch {
            return respond(Self.offlineReply(
                destination: endpoints.destinationName,
                usualSeconds: snapshot.usualSeconds(for: direction, now: Date()),
                savedSeconds: endpoints.typicalDurationSeconds
            ))
        }
    }

    // MARK: - Private

    private func respond(_ message: String) -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        .result(value: message, dialog: IntentDialog("\(message)"))
    }

    @MainActor
    static func runningDriveReply(session: DriveSession?, drive: NavigationStateManager) -> String? {
        // A drive that ended while iOS had the app suspended is still open; this closes it.
        session?.housekeep()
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

    /// `start` is named when the driver's own position is not known and the commute's start stands in for it.
    static func etaReply(
        destination: String, start: String? = nil, seconds: TimeInterval, usualSeconds: TimeInterval?,
        arrivalTime: String, problem: LocationProblem? = nil
    ) -> String {
        let minutes = NavigationAttributes.ContentState.minutes(seconds: seconds)
        var comparison = ""
        if let usualSeconds, usualSeconds > 0 {
            let difference = minutes - NavigationAttributes.ContentState.minutes(seconds: usualSeconds)
            if abs(difference) >= 5 {
                comparison = ", \(spokenDuration(minutes: abs(difference))) \(difference > 0 ? "longer" : "shorter") than usual"
            }
        }
        let from = start.map { " from \($0)" } ?? ""
        return "Your drive\(from) to \(destination) is about \(spokenDuration(minutes: minutes)) right now\(comparison). "
            + "Leave now and you'll arrive around \(arrivalTime)."
            + (problem.map { " \($0.message)" } ?? "")
    }

    /// "Usually" is kept for a time learned from traffic on earlier days.
    static func offlineReply(
        destination: String, usualSeconds: TimeInterval?, savedSeconds: TimeInterval?
    ) -> String {
        guard let seconds = usualSeconds ?? savedSeconds, seconds > 0 else {
            return "I couldn't calculate your commute ETA right now. Open Steddi for details."
        }
        let time = spokenDuration(minutes: NavigationAttributes.ContentState.minutes(seconds: seconds))
        return usualSeconds != nil
            ? "I couldn't get live traffic, but your drive to \(destination) usually takes about \(time) at this hour."
            : "I couldn't get live traffic. Your saved route to \(destination) takes about \(time)."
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

/// What the intent needs from a commute, copied out before the first `await` because the model
/// may only be read on its context's thread.
struct CommuteETASnapshot: Sendable {
    let commuteID: UUID
    let toDestinationRouteID: UUID?
    let toOriginRouteID: UUID?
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
        let startName: String
        let destinationCoordinate: CLLocationCoordinate2D
        let destinationName: String
        let typicalDurationSeconds: TimeInterval?
        let savedLine: String?
    }

    /// Nil when one of the commute's places is missing.
    init?(commute: Commute) {
        guard let origin = commute.origin, let destination = commute.destination else {
            return nil
        }
        let toDestination = commute.preferredRoute(for: .originToDestination)
        let toOrigin = commute.preferredRoute(for: .destinationToOrigin)
        self.commuteID = commute.id
        self.toDestinationRouteID = toDestination?.id
        self.toOriginRouteID = toOrigin?.id
        self.schedule = CommuteScheduleSnapshot(commute: commute)
        self.toDestinationLine = toDestination?.encodedPolyline
        self.toOriginLine = toOrigin?.encodedPolyline
        self.originCoordinate = origin.coordinate
        self.destinationCoordinate = destination.coordinate
        self.originName = origin.name
        self.destinationName = destination.name
        self.toDestinationTypicalSeconds = toDestination?.typicalDurationSeconds
        self.toOriginTypicalSeconds = toOrigin?.typicalDurationSeconds
    }

    /// Traffic on earlier days at this hour, the same numbers the leave alerts use.
    func usualSeconds(
        for direction: CommuteDirection, now: Date, baseline: CommuteETABaseline = CommuteETABaseline()
    ) -> TimeInterval? {
        let isOutbound = direction == .originToDestination
        return baseline.usualSeconds(
            commuteId: commuteID, direction: direction, route: isOutbound ? toDestinationRouteID : toOriginRouteID,
            from: isOutbound ? originCoordinate : destinationCoordinate,
            to: isOutbound ? destinationCoordinate : originCoordinate, now: now
        )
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
                startName: originName,
                destinationCoordinate: destinationCoordinate,
                destinationName: destinationName,
                typicalDurationSeconds: toDestinationTypicalSeconds,
                savedLine: toDestinationLine
            )
        case .destinationToOrigin:
            return DirectionEndpoints(
                startCoordinate: destinationCoordinate,
                startName: destinationName,
                destinationCoordinate: originCoordinate,
                destinationName: originName,
                typicalDurationSeconds: toOriginTypicalSeconds,
                savedLine: toOriginLine
            )
        }
    }
}

/// A commute's schedule rules, copied out of the model.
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

    /// The direction whose window is open at `now`.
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
