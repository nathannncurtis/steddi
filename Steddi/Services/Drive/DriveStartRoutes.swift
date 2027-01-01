import Foundation
import CoreLocation
import MapKit

/// Finds the route a drive starts on: Apple's when it answers in time, else one found on the phone.
@MainActor
struct DriveStartRoutes {
    enum Answer {
        case route(DriveRouteChoice.Start)
        case missing(PhoneRouteGap, AppleMapsTrouble)
    }

    private enum Event {
        case apple(Result<[FetchedRoute], Error>?)
        case phone(PhoneRouteAnswer)
    }

    /// The fetcher gives up sooner by itself; this holds even if it does not.
    static let appleSeconds = 10.0
    static let detourSeconds = 8.0
    private static let movingSpeedMPS = 3.0

    let fetcher: RouteFetching
    let phone: PhoneRouteFinding
    var isOnline: @MainActor () -> Bool = { NetworkReturns.shared.isOnline }

    func find(
        from fix: CLLocation,
        to destination: CLLocationCoordinate2D,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService,
        alternates: Bool,
        insteadOf usual: [CLLocationCoordinate2D]? = nil,
        kept: DriveRouteChoice.Start? = nil,
        now: Date
    ) async -> Answer {
        let fetcher = self.fetcher
        let phone = self.phone
        let origin = fix.coordinate
        let live = Task { () -> Result<[FetchedRoute], Error>? in
            await TimeLimit.value(within: Self.appleSeconds) { () -> Result<[FetchedRoute], Error>? in
                do {
                    let routes = try await fetcher.routes(
                        from: origin, to: destination, preferences: preferences, alternates: alternates
                    )
                    return routes.isEmpty ? .failure(MKError(.directionsNotFound)) : .success(routes)
                } catch {
                    return .failure(error)
                }
            }
        }
        func choose(_ routes: [FetchedRoute]) async -> Answer {
            .route(await choice(
                routes, insteadOf: usual, from: origin, to: destination, preferences: preferences, zones: zones
            ))
        }
        if let routes = await TimeLimit.value(within: OffRouteRecoveryController.liveAnswerSeconds, of: {
            try? await live.value?.get()
        }) {
            return await choose(routes)
        }
        if var kept {
            live.cancel()
            kept.routes[0].phoneNotice = Self.noLiveTraffic
            return .route(kept)
        }

        let trip = PhoneTrip(
            from: origin, to: destination,
            heading: fix.speed >= Self.movingSpeedMPS && fix.course >= 0 ? fix.course : nil,
            context: CustomRouter.routingContext(
                preferences: preferences, zones: zones.zones, from: origin, to: destination, departing: now
            )
        )
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        let waits = [
            Task { _ = sink.yield(.apple(await live.value)) },
            Task { _ = sink.yield(.phone(await phone.route(for: trip))) },
        ]
        defer {
            live.cancel()
            waits.forEach { $0.cancel() }
        }
        var trouble: AppleMapsTrouble?
        var gap: PhoneRouteGap?
        for await event in events {
            switch event {
            case .apple(.success(let routes)?):
                return await choose(routes)
            case .phone(.found(let route)):
                var fetched = zones.marked([route.fetched], insteadOf: usual)[0]
                fetched.phoneNotice = Self.notice(for: route)
                return .route(DriveRouteChoice.Start(
                    routes: [fetched], warning: zones.validate(fetched.zoneCandidate).warning,
                    avoided: zones.avoided(by: fetched)
                ))
            case .apple(.failure(let error)?):
                trouble = AppleMapsTrouble(error, isOnline: isOnline())
            case .apple(nil):
                trouble = AppleMapsTrouble(nil, isOnline: isOnline())
            case .phone(.missing(let found)):
                gap = found
            }
            if let trouble, let gap { return .missing(gap, trouble) }
        }
        return .missing(gap ?? .tooSlow, trouble ?? AppleMapsTrouble(nil, isOnline: isOnline()))
    }

    /// Way around a zone from Apple, unless the signal goes while it is being asked for.
    func choice(
        _ routes: [FetchedRoute],
        insteadOf usual: [CLLocationCoordinate2D]?,
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        preferences: RoutePreferences,
        zones: ZoneAvoidanceService
    ) async -> DriveRouteChoice.Start {
        let fetcher = self.fetcher
        if let start = await TimeLimit.value(within: Self.detourSeconds, of: {
            await DriveRouteChoice.forStart(
                routes, insteadOf: usual, zones: zones, from: origin, to: destination,
                detour: { @MainActor points in try await fetcher.route(through: points, preferences: preferences) }
            )
        }) { return start }
        return await DriveRouteChoice.forStart(
            routes, insteadOf: usual, zones: zones, from: origin, to: destination,
            detour: { _ in throw CancellationError() }
        ) ?? DriveRouteChoice.Start(routes: routes)
    }

    private static let noLiveTraffic = "No live traffic"

    static func notice(for route: PhoneRoute) -> String {
        let notice = "\(noLiveTraffic). This route comes from the roads saved on your phone"
        guard route.metersShort > 300 else { return notice }
        return notice + ", and ends \(SpokenText.stretchPhrase(meters: route.metersShort)) short of your destination"
    }
}
