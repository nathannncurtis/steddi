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
        killed.begin(id: UUID(), commuteID: commute.id, direction: .originToDestination, routeID: routeID)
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

    @Test("The first finished drive gives a route without a time its time, and a later one leaves it")
    func firstDriveSetsTheTime() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let route = addRoute(road.line, to: commute, in: context)
        try context.save()
        func drive(to end: Double? = nil) throws {
            let store = DriveTraceStore(directory: temporaryDirectory())
            store.begin(id: UUID(), commuteID: commute.id, direction: .originToDestination, routeID: route.id)
            feed(end.map { road.drive(to: $0) } ?? road.drive(), to: store)
            _ = try store.finish(in: context)
        }
        try drive(to: 5000)
        #expect(route.typicalDurationSeconds == nil)
        try drive()
        #expect((route.typicalDurationSeconds ?? 0) > 60)
        route.typicalDurationSeconds = 42
        try drive()
        #expect(route.typicalDurationSeconds == 42)
    }

    @Test("A reroute keeps the trace but no longer counts for one route")
    func rerouteKeepsTrace() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        try context.save()
        let store = DriveTraceStore(directory: temporaryDirectory())
        let id = UUID()
        store.begin(id: id, commuteID: commute.id, direction: .originToDestination, routeID: UUID())
        feed(road.drive(to: 5000), to: store)
        store.begin(id: id, commuteID: commute.id, direction: .originToDestination, routeID: UUID())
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
        store.begin(id: UUID(), commuteID: commute.id, direction: .originToDestination, routeID: UUID())
        feed(road.drive(to: 4000), to: store)
        let record = try #require(try store.finish(in: context))
        #expect(record.completed == false)
        #expect(UsualTime.Drive(record) == nil)
    }

    @Test("A drive is titled by where it went, also after the commute is gone", arguments: [true, false])
    func titles(finishes: Bool) throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        let name = try #require(commute.destination?.name)
        try context.save()
        let store = DriveTraceStore(directory: temporaryDirectory())
        store.begin(id: UUID(), commuteID: commute.id, direction: .originToDestination, routeID: nil)
        feed(finishes ? road.drive() : road.drive(to: 4000), to: store)
        let record = try #require(try store.finish(in: context))
        context.delete(commute)
        try context.save()
        #expect(record.title == (finishes ? "To \(name)" : "Toward \(name)"))
        #expect(record.endedEarly == !finishes)
    }

    @Test("An errand keeps its place through a killed app")
    func errandTitle() throws {
        let context = try inMemoryContext()
        let folder = temporaryDirectory()
        let points = road.drive()
        let end = try #require(points.last?.coordinate)
        let killed = DriveTraceStore(directory: folder)
        killed.begin(id: UUID(), commuteID: nil, direction: nil, routeID: nil)
        killed.setPlace(DrivePlace(name: "Dentist", latitude: end.latitude, longitude: end.longitude))
        feed(points, to: killed)
        let record = try #require(try DriveTraceStore(directory: folder).recoverInterrupted(in: context).first)
        #expect(record.title == "To Dentist")
    }

    @Test("Nothing is recorded after arrival")
    func arrivalStopsRecording() throws {
        let store = DriveTraceStore(directory: temporaryDirectory())
        store.begin(id: UUID(), commuteID: nil, direction: nil, routeID: nil)
        let points = road.drive()
        feed(Array(points.prefix(100)), to: store)
        store.markArrived()
        feed(Array(points.dropFirst(100)), to: store)
        #expect(store.current?.points.count == 100)
    }

    @Test("App killed mid-drive and reopened: the same recording goes on and is stored once")
    func resumedDriveIsStoredOnce() throws {
        let context = try inMemoryContext()
        let commute = roadCommute(in: context)
        try context.save()
        let folder = temporaryDirectory()
        let id = UUID()
        let points = road.drive()

        let killed = DriveTraceStore(directory: folder)
        killed.begin(id: id, commuteID: commute.id, direction: .originToDestination, routeID: nil)
        feed(Array(points.prefix(150)), to: killed)
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"point\":{\"lat".utf8))
        try handle.close()

        let relaunched = DriveTraceStore(directory: folder)
        #expect(relaunched.resume(id: id))
        #expect(try relaunched.recoverInterrupted(in: context).isEmpty)
        feed(Array(points.dropFirst(150)), to: relaunched)

        // Killed a second time: the file alone must hold the whole drive.
        let again = DriveTraceStore(directory: folder)
        #expect(again.resume(id: id))
        #expect(again.current?.points.count == points.count)
        let record = try #require(try again.finish(in: context))
        #expect(record.id == id)
        #expect(record.completed == true)
        #expect(try context.fetchCount(FetchDescriptor<DriveRecord>()) == 1)
        #expect(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).isEmpty)
    }

    @Test("A trace written before drives could resume still becomes a stored drive")
    func olderTraceLoads() throws {
        let context = try inMemoryContext()
        let folder = temporaryDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let lines = [
            #"{"id":"\#(id.uuidString)","startedAt":800000000}"#,
            #"{"point":{"latitude":38.5,"longitude":-98.5,"altitude":0,"horizontalAccuracy":5,"timestamp":800000000,"speed":15}}"#,
            #"{"point":{"latitude":38.501,"longitude":-98.5,"altitude":0,"horizontalAccuracy":5,"timestamp":800000008,"speed":15}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: folder.appending(path: "\(id.uuidString).jsonl"))

        let record = try #require(try DriveTraceStore(directory: folder).recoverInterrupted(in: context).first)
        #expect(record.id == id)
        #expect(record.rawGPSPoints.count == 2)
    }
}
