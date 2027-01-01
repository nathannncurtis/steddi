import Foundation
import BackgroundTasks
import CoreLocation
import SwiftData
import UIKit
import UserNotifications
import os

private let serviceLog = Logger(subsystem: "to.nathancurtis.steddi", category: "CommuteNotificationService")

/// What the widget shows between drives.
struct IdleCommuteETA: Equatable, Sendable {
    let commuteName: String
    let destinationName: String
    let etaMinutes: Int
    /// False when traffic gave no answer and this is the saved route's own time.
    let isLive: Bool
    /// When "leave now" is worth saying; nil when nobody knows when the driver leaves.
    let leaving: DateInterval?
}

/// On-device commute alerts and the idle ETA widget: works out when each commute
/// is usually driven, checks traffic and weather shortly before, and alerts when
/// `CommuteNotificationDecisionEngine` says it is worth it.
@Observable
final class CommuteNotificationService {

    typealias ETAFetch = (
        _ start: CLLocationCoordinate2D, _ end: CLLocationCoordinate2D, _ savedLine: String?
    ) async throws -> RouteETA
    typealias WeatherFetch = (_ place: CLLocationCoordinate2D, _ until: Date) async -> WeatherCondition

    /// Must also be in Info.plist BGTaskSchedulerPermittedIdentifiers.
    static let backgroundTaskIdentifier = "to.nathancurtis.steddi.commutecheck"
    static let globalEnabledKey = "steddi.commuteNotificationsGlobalEnabled"
    static let weatherSensitivityKey = "steddi.weatherAlertThreshold"

    /// Trips needed before a learned departure time replaces the schedule.
    static let learnedConfidenceMinTrips = 5
    /// Departures further apart than this are separate habits.
    static let learnedClusterGapMinutes = 90
    static let learnedHistoryDays = 42
    /// After a schedule change, older drives count only this close to the chosen hours.
    static let learnedNearScheduleMinutes = 60
    static let recheckSeconds: TimeInterval = 15 * 60
    /// Further than this from the start of a commute, the driver isn't about to drive it.
    static let nearStartMeters: CLLocationDistance = 2_000
    /// Further than this from both ends, the driver is away.
    static let awayMeters: CLLocationDistance = 50_000
    static let awayPositionMaxAge: TimeInterval = 48 * 60 * 60
    /// "Leave now" shows this long before a departure, and this long after one that has an exact time.
    static let leavingSeconds: TimeInterval = 60 * 60

    // MARK: Dependencies

    private let modelContainer: ModelContainer
    private let notificationCenter: CommuteNotificationCenter
    private let fetchETA: ETAFetch
    private let fetchWeather: WeatherFetch
    // Runs off the main actor, so it returns a plain coordinate rather than reading LocationService.
    private let locationProvider: @Sendable () -> CLLocationCoordinate2D?
    private let storedPosition: @Sendable () -> StoredPosition?
    private let defaults: UserDefaults
    private let baseline: CommuteETABaseline
    private let departureLog: DepartureLog
    private let isNavigating: @MainActor @Sendable () -> Bool
    private let closeFinishedDrive: @MainActor @Sendable () -> Void
    /// Nil clears the widget: there is no commute left to show.
    private let idleETASink: @MainActor @Sendable (IdleCommuteETA?) -> Void
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?

    // MARK: Observable State

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    init(
        modelContainer: ModelContainer,
        notificationCenter: CommuteNotificationCenter = .shared,
        fetchETA: ETAFetch? = nil,
        fetchWeather: WeatherFetch? = nil,
        locationProvider: @escaping @Sendable () -> CLLocationCoordinate2D? = { nil },
        storedPosition: @escaping @Sendable () -> StoredPosition? = { StoredPosition.load() },
        defaults: UserDefaults = .standard,
        isNavigating: @escaping @MainActor @Sendable () -> Bool = {
            NavigationStateManager.shared.isNavigating
        },
        closeFinishedDrive: @escaping @MainActor @Sendable () -> Void = { DriveSession.shared?.housekeep() },
        idleETASink: @escaping @MainActor @Sendable (IdleCommuteETA?) -> Void = {
            NavigationStateManager.shared.updateIdleCommuteETA($0)
        }
    ) {
        self.modelContainer = modelContainer
        self.notificationCenter = notificationCenter
        if let fetchETA {
            self.fetchETA = fetchETA
        } else {
            let directions = DirectionsService()
            self.fetchETA = { try await directions.fetchCommuteETA(from: $0, to: $1, savedLine: $2) }
        }
        if let fetchWeather {
            self.fetchWeather = fetchWeather
        } else {
            let weather = CommuteWeatherService()
            self.fetchWeather = { await weather.condition(for: $0, until: $1) }
        }
        self.locationProvider = locationProvider
        self.storedPosition = storedPosition
        self.defaults = defaults
        self.baseline = CommuteETABaseline(defaults: defaults)
        self.departureLog = DepartureLog(defaults: defaults)
        self.isNavigating = isNavigating
        self.closeFinishedDrive = closeFinishedDrive
        self.idleETASink = idleETASink
    }

    deinit {
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }

    // MARK: - Settings Accessors

    var globallyEnabled: Bool {
        defaults.object(forKey: Self.globalEnabledKey) as? Bool ?? true
    }

    var weatherSensitivity: WeatherSensitivity {
        WeatherSensitivity(rawValue: defaults.string(forKey: Self.weatherSensitivityKey) ?? "")
            ?? .harsh
    }

    /// Apply the Settings switch: off clears alerts that are already waiting.
    func globalSettingChanged() async {
        if !globallyEnabled { await notificationCenter.cancelAllCommuteAlerts() }
        scheduleBackgroundRefresh()
    }

    // MARK: - Permission

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let status = settings.authorizationStatus
        await MainActor.run { self.authorizationStatus = status }
    }

    /// Call after the driver has seen why we ask.
    @discardableResult
    func requestAuthorization() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            if granted {
                await notificationCenter.registerCategory()
                scheduleBackgroundRefresh()
            }
            return granted
        } catch {
            serviceLog.error("auth request failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Background Task

    /// Call once in didFinishLaunchingWithOptions, before the app finishes launching.
    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.backgroundTaskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let self, let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleBackgroundRefresh(refreshTask)
        }
        observeAppLifecycle()
    }

    // UIKit posts this in a scene-based app even though the app delegate callback never runs.
    private func observeAppLifecycle() {
        guard backgroundObserver == nil else { return }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.rearmAfterEdits() }
        }
    }

    /// Save pending commute edits, then plan the next check around them.
    func rearmAfterEdits() async {
        await MainActor.run {
            let context = modelContainer.mainContext
            guard context.hasChanges else { return }
            do {
                try context.save()
            } catch {
                serviceLog.error("couldn't save commute edits: \(error.localizedDescription, privacy: .public)")
            }
        }
        await refreshAuthorizationStatus()
        scheduleBackgroundRefresh()
    }

    /// A commute was added, edited, paused or deleted.
    func commutesChanged() {
        clearSilencedAlerts()
        scheduleBackgroundRefresh()
        Task { await refreshIdleCommuteETA() }
    }

    /// A reminder the driver asked for would still sound after the commute's alerts were turned off.
    private func clearSilencedAlerts() {
        let silenced = FetchDescriptor<Commute>(
            predicate: #Predicate { !$0.isActive || !$0.notificationsEnabled }
        )
        for commute in (try? ModelContext(modelContainer).fetch(silenced)) ?? [] {
            notificationCenter.clearAlerts(commuteId: commute.id)
        }
    }

    func scheduleBackgroundRefresh() {
        guard let wake = nextCheckDate(now: Date()) else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
            return
        }

        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.earliestBeginDate = wake
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            serviceLog.error("failed to submit BGAppRefreshTask: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func handleBackgroundRefresh(_ task: BGAppRefreshTask) {
        // Re-arm first so coverage continues even if this run is cut short.
        scheduleBackgroundRefresh()

        let completion = BGTaskCompletionGuard()
        let work = Task {
            await runNotificationPass()
            await completion.complete(task, success: true)
        }
        task.expirationHandler = {
            work.cancel()
            Task { await completion.complete(task, success: false) }
        }
    }

    // setTaskCompleted must be called exactly once, and finishing races expiring.
    private actor BGTaskCompletionGuard {
        private var completed = false
        func complete(_ task: BGAppRefreshTask, success: Bool) {
            guard !completed else { return }
            completed = true
            task.setTaskCompleted(success: success)
        }
    }

    // MARK: - Snapshots

    /// Everything the async work needs from one direction of a commute. Models belong to
    /// their context's thread, so they are read here before any await.
    private struct DirectionSnapshot: Sendable {
        let commuteId: UUID
        let name: String
        let notificationsEnabled: Bool
        let leadMinutes: Int
        let quietHoursStart: Int?
        let quietHoursEnd: Int?
        let direction: CommuteDirection
        let departures: [DepartureWindow]
        let start: CLLocationCoordinate2D?
        let end: CLLocationCoordinate2D?
        let destinationName: String
        let typicalDurationSeconds: TimeInterval?
        let savedRoute: SavedRoute?
    }

    private struct SavedRoute: Sendable {
        let id: UUID
        let line: String
    }

    private func snapshot(
        of commute: Commute, direction: CommuteDirection, departures: [DepartureWindow]
    ) -> DirectionSnapshot {
        let toDestination = direction == .originToDestination
        let start = toDestination ? commute.origin : commute.destination
        let end = toDestination ? commute.destination : commute.origin
        let route = commute.preferredRoute(for: direction)
        return DirectionSnapshot(
            commuteId: commute.id,
            name: commute.name,
            notificationsEnabled: commute.notificationsEnabled,
            leadMinutes: commute.notificationLeadMinutes,
            quietHoursStart: commute.quietHoursStart,
            quietHoursEnd: commute.quietHoursEnd,
            direction: direction,
            departures: departures,
            start: start?.coordinate,
            end: end?.coordinate,
            destinationName: end?.name ?? "your destination",
            typicalDurationSeconds: route?.typicalDurationSeconds,
            savedRoute: route.map { SavedRoute(id: $0.id, line: $0.encodedPolyline) }
        )
    }

    /// Nil when the store can't be read.
    private func activeCommutes(in context: ModelContext) -> (commutes: [Commute], trips: [CommuteTrip])? {
        do {
            let commutes = try context.fetch(
                FetchDescriptor<Commute>(predicate: #Predicate { $0.isActive })
            )
            return (commutes, try context.fetch(FetchDescriptor<CommuteTrip>()))
        } catch {
            serviceLog.error("failed to fetch commutes: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Alerts

    struct CommuteAlert: Equatable, Sendable {
        let commuteId: UUID
        let direction: CommuteDirection
        let delivery: CommuteAlertHistory.Delivery
        let told: CommuteAlertHistory.Told

        var title: String { told.words.text(at: told.checkedAt).title }
        var body: String { told.words.text(at: told.checkedAt).body }
    }

    func runNotificationPass(now: Date = Date()) async {
        await closeFinishedDrive()
        await refreshIdleCommuteETA(now: now)
        for alert in await alerts(now: now) {
            // An expired background task has already been reported as finished.
            if Task.isCancelled { return }
            guard await isStillActive(alert.commuteId) else { continue }
            await notificationCenter.deliver(alert, now: now)
        }
    }

    /// The alerts worth sending right now, at most one per commute.
    func alerts(now: Date) async -> [CommuteAlert] {
        guard globallyEnabled, await !isNavigating() else { return [] }

        let context = ModelContext(modelContainer)
        guard let (commutes, trips) = activeCommutes(in: context) else { return [] }
        var candidates: [DirectionSnapshot] = []
        for commute in commutes where commute.notificationsEnabled {
            for direction in Self.directions {
                let departures = Self.departureWindows(
                    commute: commute, trips: trips, direction: direction, around: now, dayOffsets: -1...1
                ).filter { !departureLog.isFinished($0, commuteId: commute.id, direction: direction) }
                let approaching = CommuteNotificationDecisionEngine.approachingDeparture(
                    now: now, departures: departures, leadMinutes: commute.notificationLeadMinutes
                )
                guard approaching != nil else { continue }
                candidates.append(snapshot(of: commute, direction: direction, departures: departures))
            }
        }

        var alerts: [CommuteAlert] = []
        for candidate in candidates
        where !alerts.contains(where: { $0.commuteId == candidate.commuteId && $0.delivery != .remove }) {
            if Task.isCancelled { return [] }
            guard isNearStart(of: candidate), !isAway(from: candidate, now: now) else { continue }
            if let alert = await alert(for: candidate, now: now) { alerts.append(alert) }
        }
        return Task.isCancelled ? [] : alerts
    }

    private func isNearStart(of snapshot: DirectionSnapshot) -> Bool {
        guard let here = locationProvider(), let start = snapshot.start else { return true }
        return CLLocation(latitude: here.latitude, longitude: here.longitude)
            .distance(from: CLLocation(latitude: start.latitude, longitude: start.longitude)) <= Self.nearStartMeters
    }

    /// The last position survives the app, so a check on a trip far from home knows about it.
    private func isAway(from snapshot: DirectionSnapshot, now: Date) -> Bool {
        guard let last = storedPosition(),
              now.timeIntervalSince(last.at) < Self.awayPositionMaxAge,
              let start = snapshot.start, let end = snapshot.end else { return false }
        let here = CLLocation(latitude: last.latitude, longitude: last.longitude)
        return [start, end].allSatisfy {
            here.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) > Self.awayMeters
        }
    }

    private func alert(for snapshot: DirectionSnapshot, now: Date) async -> CommuteAlert? {
        guard let departure = CommuteNotificationDecisionEngine.approachingDeparture(
            now: now, departures: snapshot.departures, leadMinutes: snapshot.leadMinutes
        ) else { return nil }
        // Apple's best time to the same place says nothing about the saved route's usual time.
        let answer = await currentETA(for: snapshot)
        guard await isStillActive(snapshot.commuteId) else { return nil }
        let current = answer.flatMap { $0.isPathAware || snapshot.savedRoute == nil ? $0.duration : nil }
        var usual: TimeInterval?
        if let start = snapshot.start, let end = snapshot.end {
            usual = baseline.usualSeconds(
                commuteId: snapshot.commuteId, direction: snapshot.direction, route: snapshot.savedRoute?.id,
                from: start, to: end, now: now
            )
            if let current {
                baseline.record(
                    seconds: current, commuteId: snapshot.commuteId, direction: snapshot.direction,
                    route: snapshot.savedRoute?.id, from: start, to: end, now: now
                )
            }
        }

        var weather = WeatherCondition.unavailable
        if let end = snapshot.end {
            let driveSeconds = answer?.duration ?? snapshot.typicalDurationSeconds ?? 0
            weather = await fetchWeather(end, max(departure.closes, now).addingTimeInterval(driveSeconds))
        }
        let earlier = notificationCenter.history.told(
            commuteId: snapshot.commuteId, direction: snapshot.direction, departure: departure
        )

        let decision = CommuteNotificationDecisionEngine.evaluate(.init(
            notificationsEnabled: snapshot.notificationsEnabled,
            globallyEnabled: globallyEnabled,
            leadMinutes: snapshot.leadMinutes,
            quietHoursStart: snapshot.quietHoursStart,
            quietHoursEnd: snapshot.quietHoursEnd,
            departures: snapshot.departures,
            currentETA: current,
            typicalDuration: usual ?? snapshot.typicalDurationSeconds,
            basis: usual == nil ? .saved : .usual,
            weather: weather,
            weatherSensitivity: weatherSensitivity,
            earlier: earlier.map { $0.isAboutTraffic ? .traffic : .weather },
            now: now,
            destinationName: snapshot.destinationName
        ))

        switch decision {
        case .skip(let reason):
            serviceLog.debug("skip \(snapshot.name, privacy: .private): \(reason, privacy: .public)")
            return nil
        case .eased:
            return earlier.map {
                CommuteAlert(
                    commuteId: snapshot.commuteId, direction: snapshot.direction, delivery: .remove, told: $0
                )
            }
        case .notify(let advice):
            guard let delivery = CommuteAlertHistory.delivery(delayMinutes: advice.delayMinutes, after: earlier)
            else { return nil }
            let isLoud = delivery == .sound
            return CommuteAlert(
                commuteId: snapshot.commuteId,
                direction: snapshot.direction,
                delivery: delivery,
                told: CommuteAlertHistory.Told(
                    departure: departure.opens,
                    departsBy: departure.closes,
                    words: advice.words,
                    checkedAt: now,
                    isAboutTraffic: advice.actionType != .harshWeather,
                    delayMinutes: advice.delayMinutes,
                    loudDelayMinutes: isLoud ? advice.delayMinutes : earlier?.loudDelayMinutes ?? 0,
                    sounds: (earlier?.sounds ?? 0) + (isLoud ? 1 : 0),
                    remindAt: earlier?.remindAt
                )
            )
        }
    }

    /// Drive time between the commute's own endpoints, so it doesn't depend on where the phone is.
    private func currentETA(for snapshot: DirectionSnapshot) async -> RouteETA? {
        guard let start = snapshot.start, let end = snapshot.end else { return nil }
        do {
            return try await fetchETA(start, end, snapshot.savedRoute?.line)
        } catch {
            serviceLog.notice("ETA fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Idle Widget

    /// Refresh the home-screen ETA for the next commute. It ignores the alert
    /// settings because the widget is a separate feature.
    func refreshIdleCommuteETA(now: Date = Date()) async {
        if await isNavigating() { return }
        let context = ModelContext(modelContainer)
        guard let (commutes, trips) = activeCommutes(in: context) else { return }
        guard let snapshot = nextCommuteSnapshot(
            commutes: commutes.filter { !$0.needsPlace }, trips: trips, now: now
        ) else {
            await idleETASink(nil)
            return
        }
        await showIdleETA(for: snapshot)
    }

    /// The driver just got there, so the widget turns to the drive back.
    func showWayBack(commuteId: UUID, after direction: CommuteDirection, now: Date = Date()) async {
        let context = ModelContext(modelContainer)
        guard let (commutes, trips) = activeCommutes(in: context),
              let commute = commutes.first(where: { $0.id == commuteId }), !commute.needsPlace else { return }
        let next = Self.departureWindows(
            commute: commute, trips: trips, direction: direction.opposite, around: now, dayOffsets: -1...7
        ).first { $0.closes > now }
        await showIdleETA(for: snapshot(
            of: commute, direction: direction.opposite, departures: next.map { [$0] } ?? []
        ))
    }

    private func showIdleETA(for snapshot: DirectionSnapshot) async {
        let answer = await currentETA(for: snapshot)
        let seconds = answer?.duration ?? snapshot.typicalDurationSeconds
        guard let seconds, seconds > 0 else { return }
        let eta = IdleCommuteETA(
            commuteName: snapshot.name,
            destinationName: snapshot.destinationName,
            etaMinutes: NavigationAttributes.ContentState.minutes(seconds: seconds),
            isLive: answer != nil,
            leaving: snapshot.departures.first.map {
                DateInterval(
                    start: $0.opens.addingTimeInterval(-Self.leavingSeconds),
                    end: $0.closes.addingTimeInterval(Self.lateSeconds(for: $0))
                )
            }
        )
        // Deletes run on the main actor too, so none can fall between the check and the write.
        await MainActor.run {
            if isStillActive(snapshot.commuteId) { idleETASink(eta) }
        }
    }

    /// The commute can be deleted or paused while the network is asked about it.
    @MainActor
    private func isStillActive(_ id: UUID) -> Bool {
        let commute = FetchDescriptor<Commute>(predicate: #Predicate { $0.id == id && $0.isActive })
        return ((try? ModelContext(modelContainer).fetchCount(commute)) ?? 0) > 0
    }

    private static func lateSeconds(for window: DepartureWindow) -> TimeInterval {
        window.isExact ? leavingSeconds : 0
    }

    private func nextCommuteSnapshot(commutes: [Commute], trips: [CommuteTrip], now: Date) -> DirectionSnapshot? {
        if let next = nextDeparture(commutes: commutes, trips: trips, now: now) {
            return snapshot(of: next.commute, direction: next.direction, departures: [next.window])
        }
        // No schedule and no habit yet: the oldest commute, from the end the phone is nearer to.
        guard let commute = commutes.min(by: { $0.createdAt < $1.createdAt }) else { return nil }
        let position = locationProvider().map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        let direction = position.flatMap {
            CommuteDirectionResolver.directionFromNearerEnd(commute: commute, location: $0)
        } ?? .originToDestination
        return snapshot(of: commute, direction: direction, departures: [])
    }

    // MARK: - Departure Times

    private static let directions: [CommuteDirection] = [.originToDestination, .destinationToOrigin]
    private static let weekdays = 2...6

    /// Usual departure times, in minutes after midnight, for one direction on `day`'s weekday.
    /// Once the driver has changed the schedule, older drives count only on the chosen days and
    /// near the chosen hours, until there are enough new ones to go by.
    static func learnedDepartureMinutes(
        commute: Commute,
        trips: [CommuteTrip],
        direction: CommuteDirection,
        day: Date,
        calendar: Calendar = .current
    ) -> [Int] {
        let weekday = calendar.component(.weekday, from: day)
        let oldest = calendar.date(
            byAdding: .day, value: -learnedHistoryDays, to: calendar.startOfDay(for: day)
        ) ?? .distantPast
        let own = trips.filter {
            $0.commute?.id == commute.id && $0.direction == direction && $0.timestamp >= oldest
        }
        let toDestination = direction == .originToDestination
        guard let changedAt = commute.scheduleChangedAt,
              let startHour = toDestination ? commute.scheduleToDestStartHour : commute.scheduleToOriginStartHour
        else { return habits(in: own, weekday: weekday, calendar: calendar) }

        let recent = own.filter { $0.timestamp > changedAt }
        let days = toDestination ? commute.scheduleToDestDays : commute.scheduleToOriginDays
        guard scheduleActive(days: days, on: weekday) else {
            return habits(in: recent.filter { $0.dayOfWeek == weekday }, weekday: weekday, calendar: calendar)
        }
        if recent.count >= learnedConfidenceMinTrips {
            let new = habits(in: recent, weekday: weekday, calendar: calendar)
            if !new.isEmpty { return new }
        }
        let endHour = (toDestination ? commute.scheduleToDestEndHour : commute.scheduleToOriginEndHour) ?? startHour
        let length = ((endHour - startHour + 24) % 24) * 60
        return habits(in: own, weekday: weekday, calendar: calendar).filter {
            let afterStart = ($0 - startHour * 60 + learnedNearScheduleMinutes + 2 * 1440) % 1440
            return afterStart <= length + 2 * learnedNearScheduleMinutes
        }
    }

    /// Uses that weekday's own trips when there are enough, otherwise all Monday to Friday
    /// trips as long as the commute has been driven on this weekday at least once.
    private static func habits(in trips: [CommuteTrip], weekday: Int, calendar: Calendar) -> [Int] {
        var relevant = trips.filter { $0.dayOfWeek == weekday }
        if relevant.count < learnedConfidenceMinTrips, !relevant.isEmpty, weekdays.contains(weekday) {
            relevant = trips.filter { weekdays.contains($0.dayOfWeek) }
        }
        guard relevant.count >= learnedConfidenceMinTrips else { return [] }

        let minutes = relevant
            .map { $0.hourOfDay * 60 + calendar.component(.minute, from: $0.timestamp) }
            .sorted()
        var clusters: [[Int]] = []
        for minute in minutes {
            if let last = clusters.last?.last, minute - last <= learnedClusterGapMinutes {
                clusters[clusters.count - 1].append(minute)
            } else {
                clusters.append([minute])
            }
        }
        // A one-off trip at an odd hour isn't a habit.
        return clusters
            .filter { $0.count >= 2 && Double($0.count) >= Double(minutes.count) * 0.2 }
            .map { $0[$0.count / 2] }
    }

    /// The schedule rule's range for one direction on `day`, if the rule covers that weekday.
    static func scheduledDeparture(
        commute: Commute,
        direction: CommuteDirection,
        day: Date,
        calendar: Calendar = .current
    ) -> DepartureWindow? {
        let toDestination = direction == .originToDestination
        let days = toDestination ? commute.scheduleToDestDays : commute.scheduleToOriginDays
        let startHour = toDestination ? commute.scheduleToDestStartHour : commute.scheduleToOriginStartHour
        let endHour = toDestination ? commute.scheduleToDestEndHour : commute.scheduleToOriginEndHour

        guard let startHour,
              scheduleActive(days: days, on: calendar.component(.weekday, from: day)),
              let opens = calendar.date(bySettingHour: startHour, minute: 0, second: 0, of: day)
        else { return nil }
        guard let endHour, endHour != startHour,
              let sameDayEnd = calendar.date(bySettingHour: endHour, minute: 0, second: 0, of: day)
        else { return .exactly(opens) }
        let closes = endHour > startHour
            ? sameDayEnd
            : calendar.date(byAdding: .day, value: 1, to: sameDayEnd) ?? sameDayEnd
        return DepartureWindow(opens: opens, closes: max(opens, closes))
    }

    /// `days` holds weekday numbers (Sunday is 1). No value means every day; an empty value means none.
    static func scheduleActive(days: String?, on weekday: Int) -> Bool {
        guard let days else { return true }
        return days.split(separator: ",").compactMap { Int($0) }.contains(weekday)
    }

    /// Departures for one direction on the days around `now`. Learned times win over the schedule.
    static func departureWindows(
        commute: Commute,
        trips: [CommuteTrip],
        direction: CommuteDirection,
        around now: Date,
        dayOffsets: ClosedRange<Int>,
        calendar: Calendar = .current
    ) -> [DepartureWindow] {
        dayOffsets.flatMap { offset -> [DepartureWindow] in
            guard let day = calendar.date(byAdding: .day, value: offset, to: now) else { return [] }
            let learned = learnedDepartureMinutes(
                commute: commute, trips: trips, direction: direction, day: day, calendar: calendar
            ).compactMap { minute in
                calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day)
            }
            if !learned.isEmpty { return learned.map(DepartureWindow.exactly) }
            return [scheduledDeparture(commute: commute, direction: direction, day: day, calendar: calendar)]
                .compactMap { $0 }
        }
    }

    /// When to wake next: as checks open for the soonest departure, then every
    /// 15 minutes until that departure window has passed.
    func nextCheckDate(now: Date) -> Date? {
        let context = ModelContext(modelContainer)
        guard let (commutes, trips) = activeCommutes(in: context) else { return nil }
        let recheck = now.addingTimeInterval(Self.recheckSeconds)
        var soonest: Date?
        for commute in commutes where !commute.needsPlace {
            for direction in Self.directions {
                let windows = Self.departureWindows(
                    commute: commute, trips: trips, direction: direction, around: now, dayOffsets: -1...7
                )
                for window in windows
                where !departureLog.isFinished(window, commuteId: commute.id, direction: direction) {
                    let checksBegin = CommuteNotificationDecisionEngine.checksBegin(
                        for: window, leadMinutes: commute.notificationLeadMinutes
                    )
                    let wake = max(recheck, checksBegin)
                    guard wake <= window.closes else { continue }
                    soonest = soonest.map { min($0, wake) } ?? wake
                }
            }
        }
        return soonest
    }

    /// The next time this commute is expected to be driven, learned or scheduled. A window that is open now counts.
    /// With `waitsForLate`, one with an exact time counts a while longer, until the driver has left.
    static func upcomingDeparture(
        of commute: Commute, trips: [CommuteTrip], now: Date,
        log: DepartureLog = DepartureLog(), waitsForLate: Bool = false,
        directions: [CommuteDirection] = [.originToDestination, .destinationToOrigin]
    ) -> (direction: CommuteDirection, window: DepartureWindow)? {
        var best: (direction: CommuteDirection, window: DepartureWindow)?
        for direction in directions {
            let windows = departureWindows(
                commute: commute, trips: trips, direction: direction, around: now, dayOffsets: -1...7
            )
            for window in windows {
                let late = waitsForLate ? lateSeconds(for: window) : 0
                guard window.closes.addingTimeInterval(late) > now,
                      !log.isFinished(window, commuteId: commute.id, direction: direction, late: late)
                else { continue }
                if let current = best, max(current.window.opens, now) <= max(window.opens, now) { continue }
                best = (direction, window)
            }
        }
        return best
    }

    private func nextDeparture(
        commutes: [Commute], trips: [CommuteTrip], now: Date
    ) -> (commute: Commute, direction: CommuteDirection, window: DepartureWindow)? {
        var best: (commute: Commute, direction: CommuteDirection, window: DepartureWindow)?
        for commute in commutes {
            guard let next = Self.upcomingDeparture(
                of: commute, trips: trips, now: now, log: departureLog, waitsForLate: true
            ) else { continue }
            if let current = best, max(current.window.opens, now) <= max(next.window.opens, now) { continue }
            best = (commute, next.direction, next.window)
        }
        return best
    }

    /// The commute whose departure comes soonest, which is the one the idle widget shows.
    func nextDepartureCommuteID(commutes: [Commute], trips: [CommuteTrip], now: Date) -> UUID? {
        nextDeparture(commutes: commutes, trips: trips, now: now)?.commute.id
    }
}
