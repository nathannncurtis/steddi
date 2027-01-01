import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("A stretch without GPS is rebuilt from how the car moved")
struct RoadReckoningTests {
    /// East along the frontage road, down the cross street to its end, back, and on east.
    private let spur: [(Double, Double)] = [(0, -30), (2000, -30), (2000, -530), (2000, -30), (4000, -30)]
    private let exitToCrossStreet: [(Double, Double)] = [
        (0, 0), (1000, 0), (1300, -15), (1600, -30), (2000, -30), (2000, -530),
    ]

    private func length(_ match: RoadMatch) -> Double {
        RouteGeometry.cumulativeDistances(match.line).last ?? 0
    }

    @Test("A side trip driven with no GPS is missed without motion, and the driver is asked")
    func sideTripWithoutMotion() throws {
        let fixes = RoadFixture.fixes(spur, speed: 13) { east, north in (east > 1500 && east < 2500) || north < -40 }
        let match = try #require(RoadMatcher.match(fixes, on: RoadFixture.graph))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.frontage])
        #expect(match.uncertainMeters > 0)
        let stretch = try #require(match.uncertainSpans.first)
        #expect(match.uncertainSpans.count == 1)
        #expect(abs(stretch.lowerBound - 1500) < 100)
        #expect(abs(stretch.upperBound - 2500) < 100)
    }

    @Test("The same side trip is drawn from the turns the phone felt, and nothing is asked")
    func sideTripWithMotion() throws {
        let fixes = RoadFixture.fixes(spur, speed: 13) { east, north in (east > 1500 && east < 2500) || north < -40 }
        let match = try #require(RoadMatcher.match(
            fixes, on: RoadFixture.graph, motion: RoadFixture.motion(spur, speed: 13)
        ))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.frontage, RoadFixture.crossStreet, RoadFixture.frontage])
        #expect(RoadFixture.furthest(match.line, from: spur) <= 3)
        #expect(abs(length(match) - 4988) < 150)
        #expect(match.filledMeters > 1500)
        #expect(match.uncertainMeters == 0)
    }

    @Test("Loose fixes 85 m off inside the gap do not pull the line off the roads the car turned onto")
    func looseFixesWeighButDoNotLead() throws {
        let inGap: (Double, Double) -> Bool = { east, north in (east > 1500 && east < 2500) || north < -40 }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let loose = RoadFixture.walk(spur, speed: 13).enumerated().compactMap { index, spot -> RoadFix? in
            guard inGap(spot.east, spot.north), index.isMultiple(of: 8) else { return nil }
            return RoadFix(
                coordinate: RoadFixture.at(spot.east + 60, spot.north + 60), accuracy: 120,
                timestamp: start.addingTimeInterval(spot.time)
            )
        }
        let match = try #require(RoadMatcher.match(
            RoadFixture.fixes(spur, speed: 13, skipping: inGap), on: RoadFixture.graph,
            motion: RoadFixture.motion(spur, speed: 13), coarse: loose
        ))
        #expect(loose.count > 10)
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.frontage, RoadFixture.crossStreet, RoadFixture.frontage])
        #expect(RoadFixture.furthest(match.line, from: spur) <= 3)
        #expect(match.uncertainMeters == 0)
    }

    @Test("An exit and a corner driven with no GPS follow the ramp and the corner the car turned at")
    func exitWithMotion() throws {
        let fixes = RoadFixture.fixes(exitToCrossStreet, speed: 20) { east, north in east > 600 && north > -300 }
        let match = try #require(RoadMatcher.match(
            fixes, on: RoadFixture.graph, motion: RoadFixture.motion(exitToCrossStreet, speed: 20)
        ))
        #expect(RoadFixture.wayIDs(of: match) == [
            RoadFixture.freeway, RoadFixture.exitRamp, RoadFixture.frontage, RoadFixture.crossStreet,
        ])
        #expect(RoadFixture.furthest(match.line, from: exitToCrossStreet) <= 3)
        #expect(match.uncertainMeters == 0)
    }

    @Test("Motion that stops before the gap ends is set aside and the gap is joined the plain way")
    func motionCutShort() throws {
        let fixes = RoadFixture.fixes(exitToCrossStreet, speed: 20) { east, north in east > 600 && north > -300 }
        let early = Array(RoadFixture.motion(exitToCrossStreet, speed: 20).prefix(40))
        let match = try #require(RoadMatcher.match(fixes, on: RoadFixture.graph, motion: early))
        #expect(RoadFixture.wayIDs(of: match) == [
            RoadFixture.freeway, RoadFixture.exitRamp, RoadFixture.frontage, RoadFixture.crossStreet,
        ])
    }

    @Test("Motion missing in the middle of the gap says nothing about the turns there, and the driver is asked")
    func motionWithAHole() throws {
        let fixes = RoadFixture.fixes(spur, speed: 13) { east, north in (east > 1500 && east < 2500) || north < -40 }
        let motion = RoadFixture.motion(spur, speed: 13)
        let start = try #require(motion.first?.timestamp)
        let holed = motion.filter { !(150...170).contains($0.timestamp.timeIntervalSince(start)) }
        #expect(holed.count < motion.count)
        let match = try #require(RoadMatcher.match(fixes, on: RoadFixture.graph, motion: holed))
        #expect(match.uncertainMeters > 0)
    }

    @Test("A saved route beside the road driven never pulls the line off the road the fixes are on")
    func hintNeverBeatsFixes() throws {
        let freeway: [(Double, Double)] = [(0, 0), (4000, 0)]
        let match = try #require(RoadMatcher.match(
            RoadFixture.fixes(freeway, speed: 28, north: -12), on: RoadFixture.graph,
            hints: [RoadFixture.line([(0, -30), (4000, -30)])]
        ))
        #expect(RoadFixture.wayIDs(of: match) == [RoadFixture.freeway])
    }

    @Test("Turning about the line straight down is counted; turning left counts down")
    func tallyCountsTurning() {
        var tally = MotionTally()
        var samples: [RoadMotion] = []
        for k in 0...50 {
            let found = tally.add(
                rotation: (0, 0, 0.2), gravity: (0, 0, -1), acceleration: (0.05, 0, 0),
                at: Double(k) / 10, date: Date(timeIntervalSince1970: 1_800_000_000 + Double(k) / 10)
            )
            if let found { samples.append(found) }
        }
        let last = samples.last
        #expect(samples.count >= 4)
        #expect((-58.5...(-44)).contains(last?.yawDegrees ?? 0))
        #expect(last?.isStopped == false)
        #expect(last?.isSteady == true)
    }

    @Test("A phone lying still reports a stop, and a phone being picked up reports that it was moved")
    func tallyStopsAndHandling() {
        var still = MotionTally()
        var moved = MotionTally()
        var stopped: RoadMotion?
        var handled: RoadMotion?
        for k in 0...40 {
            let time = Double(k) / 10
            let date = Date(timeIntervalSince1970: 1_800_000_000 + time)
            let quiet = still.add(rotation: (0, 0, 0), gravity: (0, 0, -1), acceleration: (0, 0, 0), at: time, date: date)
            let shaken = moved.add(rotation: (3, 0, 0), gravity: (0, 0, -1), acceleration: (0.3, 0, 0), at: time, date: date)
            stopped = quiet ?? stopped
            handled = shaken ?? handled
        }
        #expect(stopped?.isStopped == true)
        #expect(stopped?.isSteady == true)
        #expect(handled?.isSteady == false)
        #expect(handled?.isStopped == false)
    }
}

@MainActor
final class RoadFixtureMotionSource: DriveMotionSource {
    var onSample: (@MainActor (RoadMotion) -> Void)?
    var isRunning = false

    func start(_ onSample: @escaping @MainActor (RoadMotion) -> Void) {
        self.onSample = onSample
        isRunning = true
    }

    func stop() {
        isRunning = false
    }
}

@Suite("A drive keeps what it felt and its loose fixes", .serialized)
@MainActor
struct DriveEvidenceTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func location(_ seconds: Double, accuracy: Double) -> CLLocation {
        CLLocation(
            coordinate: RoadFixture.at(seconds * 15, 0), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
            course: 90, speed: 15, timestamp: start.addingTimeInterval(seconds)
        )
    }

    private func turn(_ seconds: Double) -> RoadMotion {
        RoadMotion(timestamp: start.addingTimeInterval(seconds), yawDegrees: seconds, isStopped: false, isSteady: true)
    }

    @Test("Loose fixes and motion are kept beside the good fixes, and worse than 200 m is dropped")
    func keptWhileDriving() {
        let source = RoadFixtureMotionSource()
        let store = DriveTraceStore(directory: temporaryDirectory(), motionSource: source)
        store.begin(id: UUID(), commuteID: nil, direction: nil, routeID: nil, at: start)
        #expect(source.isRunning)
        store.append(location(0, accuracy: 10))
        store.append(location(1, accuracy: 120))
        store.append(location(2, accuracy: 400))
        store.append(location(3, accuracy: 10))
        source.onSample?(turn(1))
        source.onSample?(turn(2))

        #expect(store.current?.points.count == 2)
        #expect(store.current?.coarse.count == 1)
        #expect(store.current?.motion.count == 2)
        let evidence = store.evidence(for: store.current?.points ?? [])
        #expect(evidence?.motion.count == 2)
        #expect(evidence?.coarse.count == 1)
    }

    @Test("After the drive is stored its motion and loose fixes can still be found by its fixes")
    func keptAfterFinish() throws {
        let folder = temporaryDirectory()
        let context = try inMemoryContext()
        let source = RoadFixtureMotionSource()
        let store = DriveTraceStore(directory: folder, motionSource: source)
        store.begin(id: UUID(), commuteID: nil, direction: nil, routeID: nil, at: start)
        for second in 0..<30 {
            store.append(location(Double(second), accuracy: second == 10 ? 150 : 10))
            source.onSample?(turn(Double(second)))
        }
        let stored = try store.finish(in: context)
        let record = try #require(stored)
        #expect(!source.isRunning)
        #expect(record.rawGPSPoints.count == 29)

        let later = DriveTraceStore(directory: folder)
        let evidence = try #require(later.evidence(for: record.rawGPSPoints))
        #expect(evidence.motion.count == 30)
        #expect(evidence.coarse.count == 1)
        #expect(later.evidence(for: TestRoad.bend.drive(startingAt: start.addingTimeInterval(86_400))) == nil)
    }

    @Test("A killed app that reopens goes on feeling the drive, and counts the restart as the phone being moved")
    func motionGoesOnAfterRelaunch() {
        let folder = temporaryDirectory()
        let id = UUID()
        let killed = RoadFixtureMotionSource()
        let first = DriveTraceStore(directory: folder, motionSource: killed)
        first.begin(id: id, commuteID: nil, direction: nil, routeID: nil, at: start)
        first.append(location(0, accuracy: 10))
        killed.onSample?(turn(1))

        let source = RoadFixtureMotionSource()
        let store = DriveTraceStore(directory: folder, motionSource: source)
        let resumed = store.resume(id: id)
        #expect(resumed)
        #expect(source.isRunning)
        source.onSample?(turn(20))
        source.onSample?(turn(21))
        #expect(store.current?.motion.map(\.isSteady) == [true, false, true])
        store.markArrived(at: start.addingTimeInterval(22))
        #expect(!source.isRunning)
    }

    @Test("Deleting a drive deletes what it felt, and leaves other drives' alone")
    func deletedWithTheDrive() throws {
        let folder = temporaryDirectory()
        let context = try inMemoryContext()
        let source = RoadFixtureMotionSource()
        let store = DriveTraceStore(directory: folder, motionSource: source)
        var records: [DriveRecord] = []
        for offset in [0.0, 1_000] {
            store.begin(id: UUID(), commuteID: nil, direction: nil, routeID: nil, at: start.addingTimeInterval(offset))
            for second in 0..<5 {
                store.append(location(offset + Double(second), accuracy: 10))
                source.onSample?(turn(offset + Double(second)))
            }
            let stored = try store.finish(in: context)
            records.append(try #require(stored))
        }
        store.forgetEvidence(of: records[0].id)
        #expect(store.evidence(for: records[0].rawGPSPoints) == nil)
        #expect(store.evidence(for: records[1].rawGPSPoints) != nil)
    }

    @Test("A recording written before motion was kept still loads")
    func oldRecordingLoads() throws {
        struct OldEntry: Encodable {
            let point: GPSPoint
        }
        let folder = temporaryDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let header = DriveTrace.Header(id: id, startedAt: start, commuteID: nil, direction: nil, routeID: nil)
        var lines = [try JSONEncoder().encode(header)]
        for point in TestRoad.bend.drive(to: 600, startingAt: start) {
            lines.append(try JSONEncoder().encode(OldEntry(point: point)))
        }
        var file = Data()
        for line in lines {
            file.append(line)
            file.append(UInt8(ascii: "\n"))
        }
        try file.write(to: folder.appending(path: "\(id.uuidString).jsonl"))

        let context = try inMemoryContext()
        let recovered = try DriveTraceStore(directory: folder).recoverInterrupted(in: context)
        #expect(recovered.count == 1)
        #expect(recovered.first?.rawGPSPoints.count == 21)
    }
}
