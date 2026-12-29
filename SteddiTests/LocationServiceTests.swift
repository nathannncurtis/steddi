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
    private let service = LocationService(refreshWeather: { _ in })
    private let now = Date()

    @Test("Every fix of a batch arrives in order and is recorded")
    func batchIsDelivered() {
        let batch = [3.0, 2, 1].map { fix(40 + (3 - $0) * 0.001, at: now.addingTimeInterval(-$0)) }
        var delivered: [Date] = []
        service.onFix = { delivered.append($0.timestamp) }
        service.startRecording()
        service.ingest(batch, now: now)

        #expect(delivered == batch.map(\.timestamp))
        #expect(service.stopRecording().map(\.timestamp) == batch.map(\.timestamp))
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

    @Test("A drive through weak signal is recorded whole, with each point's accuracy")
    func weakFixesAreRecorded() {
        service.startRecording()
        service.ingest([fix(at: now.addingTimeInterval(-1)), fix(accuracy: 90, at: now)], now: now)
        #expect(service.recordedPoints.map(\.horizontalAccuracy) == [5, 90])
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

    @Test("Switching routes keeps the first half of the drive")
    func recordingContinues() {
        service.startRecording()
        service.ingest([fix(at: now.addingTimeInterval(-1))], now: now)
        service.startRecording()
        service.ingest([fix(at: now)], now: now)
        #expect(service.stopRecording().count == 2)

        service.startRecording()
        #expect(service.recordedPoints.isEmpty)
    }

    @Test("A resumed drive keeps its saved points")
    func recordingResumes() {
        service.startRecording(continuing: [GPSPoint(from: fix(at: now.addingTimeInterval(-60)))])
        service.ingest([fix(at: now)], now: now)
        #expect(service.recordedPoints.count == 2)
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
}
