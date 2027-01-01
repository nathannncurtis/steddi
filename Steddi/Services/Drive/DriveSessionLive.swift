import AVFoundation
import Foundation
import CoreLocation
import MapKit
import SwiftData
import UIKit

@MainActor
final class MKRouteFetcher: RouteFetching {

    typealias Ask = @MainActor (MKDirections.Request) async throws -> [MKRoute]

    /// A request in a dead zone can hang; past this it counts as failed.
    static let timeout: Duration = .seconds(8)

    private let budget: AppleRequestBudget
    private let ask: Ask

    init(budget: AppleRequestBudget = .shared, ask: @escaping Ask = MKRouteFetcher.askApple) {
        self.budget = budget
        self.ask = ask
    }

    func routes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        preferences: RoutePreferences,
        alternates: Bool
    ) async throws -> [FetchedRoute] {
        let request = MKDirections.Request()
        request.source = MKMapItem(
            location: CLLocation(latitude: origin.latitude, longitude: origin.longitude), address: nil
        )
        request.destination = MKMapItem(
            location: CLLocation(latitude: destination.latitude, longitude: destination.longitude), address: nil
        )
        request.transportType = .automobile
        request.requestsAlternateRoutes = alternates
        preferences.apply(to: request)

        await budget.count()
        do {
            return try await ask(request).map(Self.fetched)
        } catch {
            await budget.rest(after: error)
            throw error
        }
    }

    static func askApple(_ request: MKDirections.Request) async throws -> [MKRoute] {
        let directions = MKDirections(request: request)
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: Self.timeout)
            if !Task.isCancelled { directions.cancel() }
        }
        defer { watchdog.cancel() }

        return try await directions.calculate().routes
    }

    func route(
        through points: [CLLocationCoordinate2D],
        preferences: RoutePreferences
    ) async throws -> DirectionsRoute {
        try await DirectionsService().fetchChainedRoute(through: points, preferences: preferences)
    }

    static func fetched(_ route: MKRoute) -> FetchedRoute {
        FetchedRoute(
            polyline: NavigationEngine.extractCoordinates(from: route.polyline),
            steps: NavigationEngine.convertMKRouteToSteps(route),
            expectedTravelTime: route.expectedTravelTime,
            distance: route.distance,
            name: route.name,
            mkRoute: route
        )
    }
}

/// Hooks speed limits, cameras and remembered road conditions into an engine
/// and keeps their corridor data warm for the route being driven.
@MainActor
final class LiveEngineWiring: DriveEngineWiring {

    private let container: ModelContainer
    private var conditions: [RoadConditionSnapshot] = []
    private var speedLimitPrefetch: Task<Void, Never>?
    private var cameraPrefetch: Task<Void, Never>?
    private let cameraSounds = CameraSoundPlayer()

    init(container: ModelContainer) {
        self.container = container
    }

    func wire(_ engine: NavigationEngine, savedRouteID: UUID?) {
        engine.speedLimitProvider = { coordinate, heading, directionAware in
            OSMSpeedLimitService.shared.speedLimit(
                at: coordinate, heading: heading, directionAware: directionAware
            )
        }
        engine.roadLimitProvider = { OSMSpeedLimitService.shared.speedLimit(of: $0) }
        if engine.motionSource == nil { engine.motionSource = DriveMotionRecorder() }
        engine.speedCameraProvider = { coordinate, heading in
            SpeedCameraService.shared.camerasAhead(currentCoord: coordinate, heading: heading)
        }
        engine.onSpeedCameraApproaching = { [weak engine, cameraSounds] alert in
            guard let engine, let car = engine.cameraCar,
                  alert.alertClass == .speak || alert.alertClass == .tone else { return }
            cameraSounds.play(
                alert, car: car,
                along: engine.guidanceState == .onRoute ? engine.navPose?.distanceAlongRoute : nil
            )
        }
        engine.isFamiliarCamera = { CameraHistory().isFamiliar($0, bearing: $1, now: Date()) }
        engine.onSpeedCameraPassed = { CameraHistory().notePassed($0, bearing: $1, now: Date()) }
        engine.onRoadConditionApproaching = { snapshot in
            guard snapshot.alertClass != .iconOnly else { return }
            HapticService.shared.fire(.roadConditionAlert)
            if snapshot.alertClass == .speak {
                VoiceGuidanceService.shared.speak("\(snapshot.kind.spokenName) ahead", priority: .roadAlert)
            }
        }
        if let destination = engine.destinationPin ?? engine.routePolylineCoordinates.last {
            Task { [weak engine] in
                let zone = await PlaceTimeZones.shared.zone(at: destination)
                engine?.destinationZone = zone
            }
        }
        engine.isHeardInCar = {
            NavigationStateManager.shared.isCarPlayActive
                || AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
        }
        // Value copies: the route can be deleted under the drive.
        conditions = savedRouteID
            .flatMap { NavigationStateManager.fetchLiveRoute(id: $0, in: container.mainContext) }
            .map { RoadConditionService.conditionSnapshots(on: $0) } ?? []
        rewarm(engine)
    }

    func rewarm(_ engine: NavigationEngine) {
        cameraSounds.startNewRoad()
        let corridor = engine.routePolylineCoordinates
        guard corridor.count >= 2 else { return }
        if conditions.isEmpty {
            engine.roadConditionProvider = nil
        } else {
            let lookahead = RoadConditionLookahead(snapshots: conditions, along: corridor)
            engine.roadConditionProvider = { lookahead.conditions(ahead: $0, speedMPS: $1) }
        }
        let key = "\(corridor.count)-" + String(
            format: "%.5f,%.5f-%.5f,%.5f",
            corridor[0].latitude, corridor[0].longitude,
            corridor[corridor.count - 1].latitude, corridor[corridor.count - 1].longitude
        )
        speedLimitPrefetch?.cancel()
        speedLimitPrefetch = Task {
            await OSMSpeedLimitService.shared.prefetch(for: corridor, routeKey: key)
        }
        cameraPrefetch?.cancel()
        cameraPrefetch = Task {
            await SpeedCameraService.shared.prefetchOSMCameras(for: corridor, routeKey: key)
        }
    }

    func cancel() {
        speedLimitPrefetch?.cancel()
        speedLimitPrefetch = nil
        cameraPrefetch?.cancel()
        cameraPrefetch = nil
        cameraSounds.cancel()
    }
}

extension LocationService: DriveLocationSource {}

/// Records through the crash-safe trace store into the app's main context.
@MainActor
final class DriveRecorder: DriveRecording {

    private let trace: DriveTraceStore
    private let context: ModelContext
    private let storeIsTemporary: Bool

    /// With a temporary store the recordings stay on disk, for a launch that opens the saved data.
    init(trace: DriveTraceStore, container: ModelContainer, storeIsTemporary: Bool) {
        self.trace = trace
        self.storeIsTemporary = storeIsTemporary
        context = container.mainContext
    }

    var points: [GPSPoint] { trace.current?.kept.points ?? [] }

    func begin(id: UUID, commuteID: UUID?, direction: CommuteDirection?, routeID: UUID?, at date: Date) {
        trace.begin(id: id, commuteID: commuteID, direction: direction, routeID: routeID, at: date)
    }

    func resume(id: UUID) { trace.resume(id: id) }
    func append(_ fix: CLLocation) { trace.append(fix) }
    func setPlace(_ place: DrivePlace) { trace.setPlace(place) }
    func markArrived(at date: Date) { trace.markArrived(at: date) }
    func trim(to date: Date) { trace.trim(to: date) }
    func reopen() { trace.reopen() }

    func finish() -> UUID? {
        if storeIsTemporary {
            trace.setAside()
            return nil
        }
        do {
            return try trace.finish(in: context)?.id
        } catch {
            // The trace file stays and is stored at the next launch.
            print("[STEDDI-NAV] failed to save drive record: \(error.localizedDescription)")
            return nil
        }
    }

    func recoverInterrupted() {
        guard !storeIsTemporary else { return }
        do {
            try trace.recoverInterrupted(in: context)
        } catch {
            print("[STEDDI-NAV] failed to recover drives: \(error.localizedDescription)")
        }
    }
}

extension DriveActivity {
    static var live: DriveActivity {
        DriveActivity(
            start: { destinationName, engine, tripContext in
                LiveActivityService.shared.startActivity(
                    destinationName: destinationName, engine: engine, tripContext: tripContext
                )
            },
            update: { engine, usualDeltaMinutes in
                LiveActivityService.shared.updateActivity(
                    engine: engine, isOffRoute: engine.isOffRoute, usualDeltaMinutes: usualDeltaMinutes
                )
            },
            hold: { LiveActivityService.shared.holdForNextLeg(nextStop: $0) },
            end: { reason in
                switch reason {
                case .arrived:
                    LiveActivityService.shared.endActivity(reason: .arrived)
                case .cancelled:
                    LiveActivityService.shared.endActivity(reason: .cancelled)
                }
            },
            holdArrived: { LiveActivityService.shared.holdArrived(engine: $0) }
        )
    }
}

extension DriveEffects {
    static var live: DriveEffects {
        DriveEffects(
            speak: { VoiceGuidanceService.shared.speak($0) },
            haptic: { HapticService.shared.fire($0) },
            keepScreenAwake: { UIApplication.shared.isIdleTimerDisabled = $0 },
            scheduleRouteSavePrompt: { destinationName, recordID in
                ArrivalNotificationService.shared.scheduleRoutePrompt(
                    destinationName: destinationName, driveRecordID: recordID,
                    zoneNames: RouteSaveAnswers.shared.zoneNames(driveID: recordID)
                )
            },
            cancelRouteSavePrompt: { ArrivalNotificationService.shared.cancelPending() },
            clearCommuteAlerts: { CommuteNotificationCenter.shared.clearAlerts(commuteId: $0) },
            showWayBack: { commuteID, direction in
                let service = (UIApplication.shared.delegate as? AppDelegate)?.commuteNotificationService
                Task { await service?.showWayBack(commuteId: commuteID, after: direction) }
            },
            reportCamera: { kind, coordinate, heading in
                SpeedCameraService.shared
                    .reportCamera(kind: kind, coordinate: coordinate, heading: heading)
                    .map { "report-\($0.id.uuidString)" }
            },
            now: { Date() },
            sleep: { try? await Task.sleep(for: $0) },
            remindsVoiceIsOff: { VoiceGuidanceService.shared.remindsVoiceIsOff(onSavedCommute: $0) },
            isOnScreen: {
                UIApplication.shared.connectedScenes.contains {
                    $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
                }
            },
            isPhoneLocked: { !UIApplication.shared.isProtectedDataAvailable },
            isInTunnel: { TunnelDetectionService.shared.status == .inTunnel },
            hush: { VoiceGuidanceService.shared.isHushed = $0 },
            isCharging: {
                UIDevice.current.isBatteryMonitoringEnabled = true
                // Right after turning monitoring on the state is unknown, which counts as plugged in.
                return UIDevice.current.batteryState != .unplugged
            },
            emergencyIsOpen: { DriveEmergencyScreen.shared.visit != nil }
        )
    }
}

extension DriveSession {
    static func live(
        container: ModelContainer,
        storeIsTemporary: Bool,
        location: LocationService,
        offline: OfflineCacheService
    ) -> DriveSession {
        NavigationStateManager.shared.isOfferInView = {
            NavigationStateManager.shared.isCarPlayActive || UIApplication.shared.applicationState == .active
        }
        return DriveSession(Dependencies(
            location: location,
            fetcher: MKRouteFetcher(),
            store: SwiftDataDriveStore(container: container, offline: offline),
            wiring: LiveEngineWiring(container: container),
            archive: FileDriveArchive(),
            recorder: DriveRecorder(trace: .shared, container: container, storeIsTemporary: storeIsTemporary),
            activity: .live,
            effects: .live,
            mirror: .shared,
            commuteStarts: .shared,
            uiRoutes: .shared,
            roads: RoadAheadCache.shared,
            phoneRoutes: PhoneRouteFinder.shared,
            liveTime: { try await AppleDriveTimes.shared.seconds(from: $0, along: $1) },
            makeEngine: { NavigationEngine() },
            network: DriveNetwork(
                returns: { NetworkReturns.shared.count }, isConnected: { NetworkReturns.shared.isOnline }
            )
        ))
    }

    /// The app's one session, for callers with no view or scene (intents).
    static var shared: DriveSession? {
        (UIApplication.shared.delegate as? AppDelegate)?.driveSession
    }
}
