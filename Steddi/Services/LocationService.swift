import Foundation
import CoreLocation
import Observation
import UIKit
import os

/// How far the current position can be trusted, worst condition first.
enum LocationHealth: Equatable {
    case denied
    case reduced
    case lost
    case weak
    case ok

    static let weakAccuracyMeters: CLLocationAccuracy = 50
    static let lostAfterSeconds: TimeInterval = 10

    /// `waitingSince` is when updates started, so a drive that never gets a first fix still becomes `lost`.
    static func evaluate(
        authorization: CLAuthorizationStatus,
        isReducedAccuracy: Bool,
        lastFixAccuracy: CLLocationAccuracy?,
        lastFixAt: Date?,
        waitingSince: Date?,
        now: Date
    ) -> LocationHealth {
        if authorization == .denied || authorization == .restricted { return .denied }
        if isReducedAccuracy { return .reduced }
        if let reference = [lastFixAt, waitingSince].compactMap({ $0 }).max(),
           now.timeIntervalSince(reference) > lostAfterSeconds {
            return .lost
        }
        if let lastFixAccuracy, lastFixAccuracy > weakAccuracyMeters { return .weak }
        return .ok
    }
}

/// What iOS allows Steddi to know about the position, and the question that can change it.
@MainActor
struct LocationAccess {
    var authorization: @MainActor () -> CLAuthorizationStatus
    var isReducedAccuracy: @MainActor () -> Bool
    var isAppActive: @MainActor () -> Bool
    var requestFullAccuracy: @MainActor () async -> Void

    static func live(_ manager: CLLocationManager) -> LocationAccess {
        LocationAccess(
            authorization: { manager.authorizationStatus },
            isReducedAccuracy: { manager.accuracyAuthorization == .reducedAccuracy },
            isAppActive: { UIApplication.shared.applicationState == .active },
            requestFullAccuracy: {
                try? await manager.requestTemporaryFullAccuracyAuthorization(
                    withPurposeKey: LocationService.temporaryAccuracyPurposeKey
                )
            }
        )
    }
}

/// Manages location permissions and continuous location updates.
@Observable
@MainActor
final class LocationService {
    nonisolated static let maxFixAge: TimeInterval = 10
    nonisolated static let commuteFixMaxAge: TimeInterval = 15 * 60
    static let temporaryAccuracyPurposeKey = "Navigation"
    /// Approximate positions are never this good.
    nonisolated static let preciseMeters: CLLocationAccuracy = 100
    private static let answerSeconds: TimeInterval = 60

    var currentLocation: CLLocation?
    var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private(set) var isReducedAccuracy = false
    private(set) var updatingSince: Date?

    var lastFixAt: Date? { currentLocation?.timestamp }

    /// Called once per accepted fix, oldest first, before the call that delivered the batch returns.
    @ObservationIgnored var onFix: ((CLLocation) -> Void)?

    private let delegate: LocationDelegate
    private let refreshWeather: @MainActor (CLLocation) -> Void
    private let refreshColors: @MainActor () -> Void
    @ObservationIgnored private var sunPlace: SunPlace?
    @ObservationIgnored private var positionSavedAt: Date?
    private let locationManager: CLLocationManager
    private let access: LocationAccess
    @ObservationIgnored private var isNavigationMode = false
    @ObservationIgnored private var backgroundActivity: CLBackgroundActivitySession?
    @ObservationIgnored private var liveUpdates: Task<Void, Never>?
    /// The position is being read out to someone, so outside a drive it has to be good too.
    @ObservationIgnored var wantsBestPosition = false {
        didSet { if !isNavigationMode { locationManager.desiredAccuracy = restingAccuracy } }
    }
    private var restingAccuracy: CLLocationAccuracy {
        wantsBestPosition || freshRequests > 0 ? kCLLocationAccuracyBest : kCLLocationAccuracyHundredMeters
    }
    var desiredAccuracy: CLLocationAccuracy { locationManager.desiredAccuracy }
    /// Callers waiting for a good position. One that is done must not lower the accuracy for the others.
    @ObservationIgnored private var freshRequests = 0
    @ObservationIgnored private var hasAskedPermission = false
    @ObservationIgnored private var askedForFullAccuracyAt: Date?

    /// Readable off the main actor, for the background commute check.
    nonisolated private static let latestFix = OSAllocatedUnfairLock<CLLocation?>(initialState: nil)
    nonisolated private static let latestDrivenFix = OSAllocatedUnfairLock<CLLocation?>(initialState: nil)
    nonisolated private static let parkedMeters: Double = 100

    init(
        refreshWeather: @escaping @MainActor (CLLocation) -> Void = LocationService.fetchWeather,
        refreshColors: @escaping @MainActor () -> Void = { ThemeEngine.shared.updateThemeState() },
        access: LocationAccess? = nil
    ) {
        self.refreshWeather = refreshWeather
        self.refreshColors = refreshColors
        let manager = CLLocationManager()
        locationManager = manager
        self.access = access ?? .live(manager)
        delegate = LocationDelegate()
        locationManager.delegate = delegate
        locationManager.activityType = .automotiveNavigation
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.pausesLocationUpdatesAutomatically = false
        readAccess()

        delegate.onLocations = { [weak self] locations in
            self?.ingest(locations)
        }
        delegate.onAuthChange = { [weak self] in self?.accessChanged() }
    }

    /// Location turned on again, maybe mid-drive, has to bring the positions back.
    private func accessChanged() {
        let wasAllowed = isAllowed
        readAccess()
        guard isAllowed, !wasAllowed, updatingSince != nil else { return }
        updatingSince = Date()
        locationManager.startUpdatingLocation()
    }

    private func readAccess() {
        authorizationStatus = access.authorization()
        isReducedAccuracy = access.isReducedAccuracy()
    }

    /// What keeps the precise position from Steddi, or nil when it may be used.
    var accessProblem: LocationProblem? {
        LocationProblem.access(authorizationStatus, isReducedAccuracy: isReducedAccuracy)
    }

    var wasNeverAsked: Bool { authorizationStatus == .notDetermined }

    private var isAllowed: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    func requestPermission() {
        hasAskedPermission = true
        locationManager.requestWhenInUseAuthorization()
    }

    func startUpdating() {
        if updatingSince == nil { updatingSince = Date() }
        locationManager.startUpdatingLocation()
    }

    /// Enable high-accuracy background location for active navigation.
    func enableNavigationMode() {
        isNavigationMode = true
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.allowsBackgroundLocationUpdates = true
        askForRelaunch()
        // Only updates started while background updates are allowed keep the app running behind a locked phone.
        startUpdating()
        Task { await askForFullAccuracy() }
    }

    /// With these two running, iOS starts the app again when it closes mid-drive. The positions
    /// themselves still come from the location manager.
    private func askForRelaunch() {
        guard backgroundActivity == nil else { return }
        backgroundActivity = CLBackgroundActivitySession()
        liveUpdates = Task {
            do {
                for try await _ in CLLocationUpdate.liveUpdates(.automotiveNavigation) {}
            } catch {}
        }
    }

    /// Approximate positions are off by kilometers. One start asks once, however many steps need a position.
    private func askForFullAccuracy() async {
        guard isAllowed, isReducedAccuracy, access.isAppActive(),
              askedForFullAccuracyAt.map({ Date().timeIntervalSince($0) > Self.answerSeconds }) ?? true else { return }
        askedForFullAccuracyAt = Date()
        let access = self.access
        _ = await TimeLimit.value(within: Self.answerSeconds) { () -> Bool? in
            await access.requestFullAccuracy()
            return true
        }
        askedForFullAccuracyAt = Date()
        readAccess()
    }

    /// Returns once `isAsking` is false, or the limit passes.
    static func wait(atMost seconds: TimeInterval, while isAsking: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while isAsking(), Date() < end, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The coarser settings come without a speed, and the speed is what tells that the car drives off.
    func easeNavigationMode() {
        isNavigationMode = true
        locationManager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        locationManager.allowsBackgroundLocationUpdates = true
    }

    /// Foreground-only, lower accuracy: enough for the map dot when not navigating.
    func disableNavigationMode() {
        isNavigationMode = false
        locationManager.desiredAccuracy = restingAccuracy
        locationManager.allowsBackgroundLocationUpdates = false
        liveUpdates?.cancel()
        liveUpdates = nil
        backgroundActivity?.invalidate()
        backgroundActivity = nil
    }

    // MARK: - Fix Quality

    func health(now: Date = Date()) -> LocationHealth {
        LocationHealth.evaluate(
            authorization: authorizationStatus,
            isReducedAccuracy: isReducedAccuracy,
            lastFixAccuracy: currentLocation?.horizontalAccuracy,
            lastFixAt: lastFixAt,
            waitingSince: updatingSince,
            now: now
        )
    }

    /// A position good enough to start a drive from, or nil when permission is refused or none arrives in time.
    func freshLocation(
        maxAge: TimeInterval = LocationService.maxFixAge,
        maxAccuracy: CLLocationAccuracy = LocationService.preciseMeters,
        timeout: TimeInterval = 10
    ) async -> CLLocation? {
        startUpdating()
        freshRequests += 1
        if !isNavigationMode { locationManager.desiredAccuracy = restingAccuracy }
        defer {
            freshRequests -= 1
            if !isNavigationMode { locationManager.desiredAccuracy = restingAccuracy }
        }

        // Time the driver spends reading a permission question is not time spent waiting for a position.
        await Self.wait(atMost: Self.answerSeconds) {
            hasAskedPermission && authorizationStatus == .notDetermined
                && UIApplication.shared.applicationState != .background
        }
        if isAllowed, isReducedAccuracy, maxAccuracy <= Self.preciseMeters {
            await askForFullAccuracy()
            if isReducedAccuracy { return nil }
        }

        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled {
            if authorizationStatus == .denied || authorizationStatus == .restricted { return nil }
            if let location = currentLocation,
               location.horizontalAccuracy <= maxAccuracy,
               Date().timeIntervalSince(location.timestamp) <= maxAge {
                return location
            }
            if Date() >= deadline { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // MARK: - Fix Delivery

    /// The fixes in a delivery that are real, new and in time order. Fixes held back while the
    /// app was suspended are kept when the same delivery ends in a live one.
    nonisolated static func usableFixes(
        in batch: [CLLocation],
        after lastAccepted: Date?,
        updatingSince: Date?,
        now: Date
    ) -> [CLLocation] {
        let valid = batch.filter {
            $0.horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid($0.coordinate)
        }
        func isLive(_ fix: CLLocation) -> Bool { now.timeIntervalSince(fix.timestamp) <= maxFixAge }
        let endsLive = valid.last.map(isLive) ?? false

        // A clock corrected backwards would otherwise reject every later fix.
        var previous = lastAccepted.flatMap { $0 <= now ? $0 : nil }
        var accepted: [CLLocation] = []
        for fix in valid {
            let heldBack = endsLive && (updatingSince.map { fix.timestamp >= $0 } ?? false)
            guard isLive(fix) || heldBack else { continue }
            if let previous, fix.timestamp <= previous { continue }
            previous = fix.timestamp
            accepted.append(fix)
        }
        return accepted
    }

    func ingest(_ batch: [CLLocation], now: Date = Date()) {
        let fixes = Self.usableFixes(
            in: batch, after: lastFixAt, updatingSince: updatingSince, now: now
        )
        guard let newest = fixes.last else { return }

        for fix in fixes {
            currentLocation = fix
            TunnelDetectionService.shared.updateLocation(fix)
            onFix?(fix)
        }

        LastKnownLocation.update(newest.coordinate)
        storePosition(newest)
        Self.latestFix.withLock { $0 = newest }
        if let driven = fixes.last(where: Self.showsDirection) { Self.latestDrivenFix.withLock { $0 = driven } }
        rememberForSunset(newest.coordinate)
        refreshWeather(newest)
    }

    private func storePosition(_ fix: CLLocation) {
        if let saved = positionSavedAt,
           abs(fix.timestamp.timeIntervalSince(saved)) < StoredPosition.saveSeconds { return }
        positionSavedAt = fix.timestamp
        StoredPosition(fix.coordinate, at: fix.timestamp).save()
    }

    /// Once per launch and again after a long way, because whole degrees are all the sun needs.
    private func rememberForSunset(_ coordinate: CLLocationCoordinate2D) {
        let place = SunPlace(coordinate)
        guard place != sunPlace else { return }
        sunPlace = place
        place.save()
        refreshColors()
    }

    static func fetchWeather(at location: CLLocation) {
        Task { await WeatherKitService.shared.refresh(at: location) }
    }

    nonisolated private static func showsDirection(_ fix: CLLocation) -> Bool {
        fix.speed > NavigationEngine.courseMinimumSpeedMPS && fix.course >= 0 && fix.courseAccuracy >= 0
    }

    /// The way the car last drove, when it still stands where it stopped.
    nonisolated static func lastCourse(near coordinate: CLLocationCoordinate2D) -> Double? {
        lastCourse(of: latestDrivenFix.withLock { $0 }, near: coordinate)
    }

    nonisolated static func lastCourse(of fix: CLLocation?, near coordinate: CLLocationCoordinate2D) -> Double? {
        guard let fix, showsDirection(fix),
              RouteGeometry.haversineDistance(from: fix.coordinate, to: coordinate) <= parkedMeters else { return nil }
        return fix.course
    }

    /// Where a commute check may assume the driver is; nil once the last fix is too old to say.
    nonisolated static func recentCoordinate(now: Date = Date()) -> CLLocationCoordinate2D? {
        recentCoordinate(of: latestFix.withLock { $0 }, now: now)
    }

    nonisolated static func recentCoordinate(of fix: CLLocation?, now: Date) -> CLLocationCoordinate2D? {
        guard let fix, now.timeIntervalSince(fix.timestamp) <= commuteFixMaxAge else { return nil }
        return fix.coordinate
    }
}

/// Separate delegate class since CLLocationManagerDelegate requires NSObject,
/// which conflicts with @Observable. Core Location calls it on the main thread,
/// where the manager was created.
@MainActor
private final class LocationDelegate: NSObject, CLLocationManagerDelegate {
    var onLocations: (([CLLocation]) -> Void)?
    var onAuthChange: (() -> Void)?

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated { onLocations?(locations) }
    }

    /// Core Location requires this method, and goes on trying by itself.
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { onAuthChange?() }
    }
}
