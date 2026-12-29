import Testing
import Foundation
import CoreLocation
import SwiftData
@testable import Steddi

@Suite("Recorded drives survive a crash")
@MainActor
struct DriveTraceStoreTests {
    private let road = TestRoad.bend

    private func feed(_ points: [GPSPoint], to store: DriveTraceStore) {
        for point in points {
            store.append(CLLocation(
                coordinate: point.coordinate, altitude: 0, horizontalAccuracy: point.horizontalAccuracy,
                verticalAccuracy: 5, course: 0, speed: point.speed, timestamp: point.timestamp
            ))
        }
    }

    @Test("A killed app gets the whole drive back, once")
    func recovers() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        try context.save()
        let folder = temporaryDirectory()
        let routeID = UUID()
        let points = road.drive()

        let killed = DriveTraceStore(directory: folder)
        killed.begin(commuteID: commute.id, direction: .originToDestination, routeID: routeID)
        feed(points, to: killed)
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"point\":{\"lat".utf8))
        try handle.close()

        let relaunched = DriveTraceStore(directory: folder)
        let record = try #require(try relaunched.recoverInterrupted(in: context).first)
        #expect(record.rawGPSPoints.count == points.count)
        #expect(record.associatedCommute?.id == commute.id)
        #expect(record.completed == true)
        #expect(record.routeID == routeID)
        #expect(record.direction == .originToDestination)
        #expect(try relaunched.recoverInterrupted(in: context).isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<DriveRecord>()) == 1)
    }

    @Test("A reroute keeps the trace but no longer counts for one route")
    func rerouteKeepsTrace() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        try context.save()
        let store = DriveTraceStore(directory: temporaryDirectory())
        store.begin(commuteID: commute.id, direction: .originToDestination, routeID: UUID())
        feed(road.drive(to: 5000), to: store)
        store.begin(commuteID: commute.id, direction: .originToDestination, routeID: UUID())
        feed(road.drive().filter { road.along($0.coordinate) > 5100 }, to: store)
        let record = try #require(try store.finish(in: context))
        #expect(record.completed == true)
        #expect(record.routeID == nil)
        #expect(record.rawGPSPoints.count > 300)
    }

    @Test("Ending early is stored as not completed")
    func endedEarly() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        try context.save()
        let store = DriveTraceStore(directory: temporaryDirectory())
        store.begin(commuteID: commute.id, direction: .originToDestination, routeID: UUID())
        feed(road.drive(to: 4000), to: store)
        let record = try #require(try store.finish(in: context))
        #expect(record.completed == false)
        #expect(UsualTime.Drive(record) == nil)
    }

    @Test("Nothing is recorded after arrival, and a discarded drive leaves no file")
    func arrivalAndDiscard() throws {
        let folder = temporaryDirectory()
        let store = DriveTraceStore(directory: folder)
        store.begin(commuteID: nil, direction: nil, routeID: nil)
        let points = road.drive()
        feed(Array(points.prefix(100)), to: store)
        store.markArrived()
        feed(Array(points.dropFirst(100)), to: store)
        #expect(store.current?.points.count == 100)
        store.discard()
        #expect(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).isEmpty)
    }
}
