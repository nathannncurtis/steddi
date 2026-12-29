import Testing
import Foundation
import CoreLocation
@testable import Steddi

@MainActor
@Suite("Drive archive on disk")
struct FileDriveArchiveTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeArchive() -> (FileDriveArchive, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("drive-archive-\(UUID().uuidString)", isDirectory: true)
        return (FileDriveArchive(directory: directory), directory)
    }

    private func snapshot() -> DriveSnapshot {
        DriveSnapshot(
            driveID: UUID(), startedAt: now, lastFixAt: now,
            isSavedRoute: true, savedRouteID: UUID(),
            encodedPolyline: PolylineEncoder.encode(DriveTestRoad.line(lengthMeters: 1_000), precision: 6),
            steps: [SavedStep(
                instruction: "Turn left onto Street 1", distance: 500,
                coordinate: DriveTestRoad.point(east: 0), maneuverSymbol: "arrow.turn.up.left"
            )],
            expectedTravelTime: 90, commuteID: UUID(), directionRaw: "originToDestination",
            tripID: nil, destinationName: "Work",
            destinationLatitude: 40, destinationLongitude: -99.99
        )
    }

    private func points(_ range: Range<Int>) -> [GPSPoint] {
        range.map { GPSPoint(from: DriveTestRoad.fix(east: Double($0) * 13, at: now.addingTimeInterval(Double($0)))) }
    }

    @Test("A drive and its trace come back as written, in order")
    func roundTrip() {
        let (archive, directory) = makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = snapshot()
        archive.save(saved)
        archive.appendTrace(points(0..<10), lastFixAt: now.addingTimeInterval(10))
        archive.appendTrace(points(10..<25), lastFixAt: now.addingTimeInterval(25))

        let reopened = FileDriveArchive(directory: directory)
        let loaded = reopened.load()
        #expect(loaded?.snapshot.driveID == saved.driveID)
        #expect(loaded?.snapshot.steps.first?.instruction == "Turn left onto Street 1")
        #expect(loaded?.snapshot.lastFixAt == now.addingTimeInterval(25))
        #expect(loaded?.trace == points(0..<25))
    }

    @Test("Saving the route again after a reroute keeps the trace")
    func resaveKeepsTrace() {
        let (archive, directory) = makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        archive.save(snapshot())
        archive.appendTrace(points(0..<5), lastFixAt: now)
        archive.save(snapshot())
        #expect(archive.load()?.trace.count == 5)
    }

    @Test("A cleared or never-written archive has nothing to resume")
    func clearedArchiveIsEmpty() {
        let (archive, directory) = makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(archive.load() == nil)
        archive.save(snapshot())
        archive.appendTrace(points(0..<5), lastFixAt: now)
        archive.clear()
        #expect(archive.load() == nil)
    }

    @Test("A damaged file is ignored instead of resumed")
    func damagedSnapshotIsIgnored() throws {
        let (archive, directory) = makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a drive".utf8).write(to: directory.appendingPathComponent("drive.json"))
        #expect(archive.load() == nil)
    }
}

@MainActor
@Suite("Queued starts go stale")
struct PendingStartStalenessTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("A commute request is taken while fresh and dropped after two minutes")
    func commuteRequestExpires() {
        let store = PendingCommuteStartStore()
        store.request(.firstActive, at: now)
        #expect(store.consume(now: now.addingTimeInterval(5)) == .firstActive)

        store.request(.firstActive, at: now)
        #expect(store.consume(now: now.addingTimeInterval(121)) == nil)
        #expect(store.pending == nil)
    }

    @Test("The session takes navigation; the screen takes search and places")
    func uiRoutesAreSplit() {
        let store = PendingUIRouteStore()
        store.request(.search(query: "coffee"), at: now)
        #expect(store.consumeNavigation(now: now) == nil)
        #expect(store.consumePresentation() == .search(query: "coffee"))

        store.request(.navigate(name: "Depot", coordinate: DriveTestRoad.point(east: 500)), at: now)
        #expect(store.consumePresentation() == nil)
        #expect(store.consumeNavigation(now: now)?.name == "Depot")
        #expect(store.pending == nil)
    }
}
