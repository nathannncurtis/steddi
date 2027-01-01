import Testing
import Foundation
import CoreLocation
@testable import Steddi

private func fix(
    _ latitude: Double = 40, accuracy: Double = 5, at date: Date
) -> CLLocation {
    CLLocation(
        coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -100),
        altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
        course: 0, speed: 10, timestamp: date
    )
}

@Suite("Location fixes")
@MainActor
struct LocationServiceTests {

    @Test("The way the car last drove counts only where it stopped, and only from a moving fix")
    func lastCourse() {
        func driven(_ speed: Double) -> CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 40, longitude: -100), altitude: 0, horizontalAccuracy: 5,
                verticalAccuracy: 5, course: 200, courseAccuracy: 5, speed: speed, speedAccuracy: 1, timestamp: Date()
            )
        }
        let near = CLLocationCoordinate2D(latitude: 40.0005, longitude: -100)
        #expect(LocationService.lastCourse(of: driven(8), near: near) == 200)
        #expect(LocationService.lastCourse(of: driven(1), near: near) == nil)
        #expect(LocationService.lastCourse(
            of: driven(8), near: CLLocationCoordinate2D(latitude: 40.002, longitude: -100)
        ) == nil)
    }
    private let service = LocationService(refreshWeather: { _ in }, refreshColors: {})

    @Test("Outside a drive, Emergency gets the phone's best position, and only while it is open")
    func emergencyAccuracy() {
        #expect(service.desiredAccuracy == kCLLocationAccuracyHundredMeters)
        service.wantsBestPosition = true
        #expect(service.desiredAccuracy == kCLLocationAccuracyBest)
        service.wantsBestPosition = false
        #expect(service.desiredAccuracy == kCLLocationAccuracyHundredMeters)
    }
    private let now = Date()

    @Test("Every fix of a batch arrives in order")
    func batchIsDelivered() {
        let batch = [3.0, 2, 1].map { fix(40 + (3 - $0) * 0.001, at: now.addingTimeInterval(-$0)) }
        var delivered: [Date] = []
        service.onFix = { delivered.append($0.timestamp) }
        service.ingest(batch, now: now)

        #expect(delivered == batch.map(\.timestamp))
        #expect(service.currentLocation?.timestamp == batch.last?.timestamp)
    }

    @Test("A drive does not start from where the app was hours ago")
    func staleFixIsRejected() async {
        service.ingest([fix(at: now.addingTimeInterval(-8 * 3600))], now: now)
        #expect(service.currentLocation == nil)
        #expect(await service.freshLocation(timeout: 0) == nil)

        service.ingest([fix(41, at: now)], now: now)
        #expect(await service.freshLocation(timeout: 0)?.coordinate.latitude == 41)
    }

    @Test("Invalid and out-of-order fixes are rejected, weak ones are kept")
    func unusableFixes() {
        service.ingest([fix(accuracy: -1, at: now)], now: now)
        #expect(service.currentLocation == nil)

        service.ingest([fix(40, at: now)], now: now)
        service.ingest([fix(50, at: now.addingTimeInterval(-2))], now: now)
        #expect(service.currentLocation?.coordinate.latitude == 40)

        service.ingest([fix(42, accuracy: 500, at: now.addingTimeInterval(1))], now: now.addingTimeInterval(1))
        #expect(service.currentLocation?.coordinate.latitude == 42)
    }

    @Test("Fixes through weak signal are all delivered, with their accuracy")
    func weakFixesAreDelivered() {
        var accuracies: [Double] = []
        service.onFix = { accuracies.append($0.horizontalAccuracy) }
        service.ingest([fix(at: now.addingTimeInterval(-1)), fix(accuracy: 90, at: now)], now: now)
        #expect(accuracies == [5, 90])
    }

    @Test("Fixes held back during a drive are kept, a cached one from before it is not")
    func heldBackFixes() {
        let batch = [600.0, 60, 30, 0].map { fix(at: now.addingTimeInterval(-$0)) }
        let usable = LocationService.usableFixes(
            in: batch, after: nil, updatingSince: now.addingTimeInterval(-120), now: now
        )
        #expect(usable.map(\.timestamp) == batch.dropFirst().map(\.timestamp))
    }

    @Test("A clock set back does not stop new fixes")
    func clockCorrection() {
        let usable = LocationService.usableFixes(
            in: [fix(at: now)], after: now.addingTimeInterval(3600), updatingSince: nil, now: now
        )
        #expect(usable.count == 1)
    }

    @Test("A commute check ignores a position from this morning")
    func recentCoordinate() {
        let morning = fix(at: now.addingTimeInterval(-9 * 3600))
        #expect(LocationService.recentCoordinate(of: morning, now: now) == nil)
        #expect(LocationService.recentCoordinate(of: fix(at: now), now: now)?.latitude == 40)
    }

    @Test("Health names the worst problem")
    func health() {
        func health(
            _ status: CLAuthorizationStatus = .authorizedWhenInUse, reduced: Bool = false,
            accuracy: Double? = 5, age: TimeInterval? = 1, waiting: TimeInterval = 100
        ) -> LocationHealth {
            LocationHealth.evaluate(
                authorization: status, isReducedAccuracy: reduced, lastFixAccuracy: accuracy,
                lastFixAt: age.map { now.addingTimeInterval(-$0) },
                waitingSince: now.addingTimeInterval(-waiting), now: now
            )
        }
        #expect(health() == .ok)
        #expect(health(accuracy: 200) == .weak)
        #expect(health(age: 11) == .lost)
        #expect(health(accuracy: nil, age: nil) == .lost)
        #expect(health(accuracy: nil, age: nil, waiting: 2) == .ok)
        #expect(health(reduced: true) == .reduced)
        #expect(health(.denied, reduced: true, age: 11) == .denied)
    }

    @Test("Waiting for an answer to a permission question ends with the answer, or at its limit")
    func waitsForAnswer() async {
        var looks = 0
        await LocationService.wait(atMost: 30) {
            looks += 1
            return looks < 3
        }
        #expect(looks == 3)

        let start = Date()
        await LocationService.wait(atMost: 0.2) { true }
        #expect(Date().timeIntervalSince(start) >= 0.2)
    }

    @MainActor
    private final class Access {
        var status = CLAuthorizationStatus.authorizedWhenInUse
        var isReduced = true
        var allowsPrecise = true
        private(set) var questions = 0

        var asLocationAccess: LocationAccess {
            LocationAccess(
                authorization: { self.status },
                isReducedAccuracy: { self.isReduced },
                isAppActive: { true },
                requestFullAccuracy: {
                    self.questions += 1
                    if self.allowsPrecise { self.isReduced = false }
                }
            )
        }
    }

    @Test("Precise Location off: a start asks for it first, and goes ahead when it is allowed")
    func asksForPreciseLocation() async {
        let access = Access()
        let service = LocationService(refreshWeather: { _ in }, refreshColors: {}, access: access.asLocationAccess)
        service.ingest([fix(at: Date())])
        let position = await service.freshLocation(timeout: 0)
        #expect(position != nil)
        #expect(access.questions == 1)
        #expect(!service.isReducedAccuracy)
    }

    @Test("Precise Location refused: the start ends at once, and the question is not repeated straight away")
    func preciseLocationRefused() async {
        let access = Access()
        access.allowsPrecise = false
        let service = LocationService(refreshWeather: { _ in }, refreshColors: {}, access: access.asLocationAccess)
        let began = Date()
        let first = await service.freshLocation(timeout: 30)
        let second = await service.freshLocation(timeout: 30)
        #expect(first == nil && second == nil)
        #expect(access.questions == 1)
        #expect(Date().timeIntervalSince(began) < 15)
    }

    @Test("Location refused altogether: precise location is not asked for")
    func noPreciseQuestionWithoutAccess() async {
        let access = Access()
        access.status = .denied
        let service = LocationService(refreshWeather: { _ in }, refreshColors: {}, access: access.asLocationAccess)
        let position = await service.freshLocation(timeout: 0)
        #expect(position == nil)
        #expect(access.questions == 0)
    }
}
