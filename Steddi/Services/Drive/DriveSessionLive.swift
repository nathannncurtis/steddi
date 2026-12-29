import Foundation
import CoreLocation
import MapKit
import SwiftData
import UIKit
import Observation

@MainActor
final class MKRouteFetcher: RouteFetching {

    /// A request in a dead zone can hang; past this it counts as failed.
    static let timeout: Duration = .seconds(8)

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

        let directions = MKDirections(request: request)
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: Self.timeout)
            if !Task.isCancelled { directions.cancel() }
        }
        defer { watchdog.cancel() }

        let response = try await directions.calculate()
        return response.routes.map(Self.fetched)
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
    private var speedLimitPrefetch: Task<Void, Never>?
    private var cameraPrefetch: Task<Void, Never>?

    init(container: ModelContainer) {
        self.container = container
    }

    func wire(_ engine: NavigationEngine, savedRouteID: UUID?) {
        engine.speedLimitProvider = { coordinate, heading, directionAware in
            OSMSpeedLimitService.shared.speedLimit(
                at: coordinate, heading: heading, directionAware: directionAware
            )
        }
        engine.speedCameraProvider = { coordinate, heading in
            SpeedCameraService.shared.checkProximity(currentCoord: coordinate, heading: heading)
        }
        engine.onSpeedCameraApproaching = { alert in
            SpeedCameraAlertTone.shared.play()
            HapticService.shared.fire(.speedCameraAlert)
            VoiceGuidanceService.shared.speak("\(alert.kind.spokenName) ahead")
        }
        wireRoadConditions(engine, savedRouteID: savedRouteID)
        rewarm(engine)
    }

    func rewarm(_ engine: NavigationEngine) {
        let corridor = engine.routePolylineCoordinates
        guard corridor.count >= 2 else { return }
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
    }

    private func wireRoadConditions(_ engine: NavigationEngine, savedRouteID: UUID?) {
        guard let savedRouteID,
              let route = NavigationStateManager.fetchLiveRoute(id: savedRouteID, in: container.mainContext)
        else { return }
        // Value snapshots: the engine holds these closures for the whole drive
        // and the route can be deleted under it.
        let snapshots = RoadConditionService.conditionSnapshots(on: route)
        guard !snapshots.isEmpty else { return }

        engine.roadConditionProvider = { coordinate in
            RoadConditionService.checkProximityToConditions(
                currentCoord: coordinate,
                routeConditions: snapshots,
                proximityThresholdMeters: 100
            )
        }
        engine.onRoadConditionApproaching = { snapshot in
            HapticService.shared.fire(.roadConditionAlert)
            VoiceGuidanceService.shared.speak("\(snapshot.kind.spokenName) ahead")
        }
    }
}

extension LocationService: DriveLocationSource {
    func observeFixes(_ handler: @escaping (CLLocation) -> Void) {
        withObservationTracking {
            _ = currentLocation
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let fix = self.currentLocation { handler(fix) }
                self.observeFixes(handler)
            }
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
            update: { engine, _ in
                LiveActivityService.shared.updateActivity(engine: engine)
            },
            end: { reason in
                switch reason {
                case .arrived:
                    LiveActivityService.shared.endActivity()
                case .cancelled, .legHandoff:
                    LiveActivityService.shared.endActivity(immediate: true)
                }
            }
        )
    }
}

extension DriveEffects {
    static var live: DriveEffects {
        DriveEffects(
            speak: { VoiceGuidanceService.shared.speak($0) },
            haptic: { HapticService.shared.fire($0) },
            keepScreenAwake: { UIApplication.shared.isIdleTimerDisabled = $0 },
            scheduleRouteSavePrompt: { commuteName, destinationName in
                ArrivalNotificationService.shared.scheduleRoutePrompt(
                    commuteName: commuteName, destinationName: destinationName
                )
            },
            now: { Date() },
            sleep: { try? await Task.sleep(for: $0) }
        )
    }
}

extension DriveSession {
    static func live(container: ModelContainer, location: LocationService) -> DriveSession {
        DriveSession(Dependencies(
            location: location,
            fetcher: MKRouteFetcher(),
            store: SwiftDataDriveStore(container: container),
            wiring: LiveEngineWiring(container: container),
            archive: FileDriveArchive(),
            activity: .live,
            effects: .live,
            mirror: .shared,
            commuteStarts: .shared,
            uiRoutes: .shared
        ))
    }

    /// The app's one session, for callers with no view or scene (intents).
    static var shared: DriveSession? {
        (UIApplication.shared.delegate as? AppDelegate)?.driveSession
    }
}
