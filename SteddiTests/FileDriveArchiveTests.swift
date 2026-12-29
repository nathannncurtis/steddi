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
        var step = SavedStep(
            instruction: "Turn left onto Street 1", distance: 500,
            coordinate: DriveTestRoad.point(east: 0), maneuverSymbol: "arrow.turn.up.left"
        )
        step.duration = 45
        return DriveSnapshot(
            driveID: UUID(), startedAt: now, lastFixAt: now,
            isSavedRoute: true, savedRouteID: UUID(),
            encodedPolyline: PolylineEncoder.encode(DriveTestRoad.line(lengthMeters: 1_000), precision: 6),
            steps: [step],
            expectedTravelTime: 90, commuteID: UUID(), directionRaw: "originToDestination",
            tripID: nil, destinationName: "Work",
            destinationLatitude: 40, destinationLongitude: -99.99
        )
    }

    @Test("A drive comes back as written, with the time of its last fix")
    func roundTrip() {
        let (archive, directory) = makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = snapshot()
        archive.save(saved)
        archive.touch(lastFixAt: now.addingTimeInterval(25))

        let loaded = FileDriveArchive(directory: directory).load()
        #expect(loaded?.driveID == saved.driveID)
        #expect(loaded?.steps.first?.instruction == "Turn left onto Street 1")
        #expect(loaded?.steps.first?.duration == 45)
        #expect(loaded?.lastFixAt == now.addingTimeInterval(25))
    }

    @Test("A cleared or never-written archive has nothing to resume")
    func clearedArchiveIsEmpty() {
        let (archive, directory) = makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(archive.load() == nil)
        archive.save(snapshot())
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
