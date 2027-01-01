import BackgroundTasks
import CoreLocation
import Foundation
import Network
import Observation
import SwiftData
import UIKit

/// Fetches the roads around and between the driver's saved places ahead of time, so that a new
/// trip can start with no signal. Works a piece at a time, off metered connections and never during a drive.
@MainActor
final class TripRoadKeeper {

    struct Dependencies {
        var needs: @MainActor () -> TripRoadNeeds
        /// A connection that costs nothing, and no drive.
        var isAllowed: @MainActor () -> Bool
        var findLine: @MainActor (TripRoadNeeds.Link) async -> [CLLocationCoordinate2D]?
        var keep: @MainActor (Set<RoadTile>) async -> Bool
        /// Gives up roads no one planned for until there is this much room. False when that is not enough.
        var makeRoom: @MainActor (Int) async -> Bool
        /// Requests to the public map servers so far. Many apps share them, so they are asked slowly and seldom.
        var serverRequests: @MainActor () -> Int
        var directory: URL
        var now: @MainActor () -> Date
        var rest: @MainActor (TimeInterval) async -> Void
    }

    /// The rest of the space is for the drive under way, so that it never has to push these out.
    static let maxBytes = RoadAheadCache.maxDiskBytes * 3 / 4
    static let requestsPerDay = 60
    static let restBetweenRequests: TimeInterval = 5
    static let waitAfterFailure: TimeInterval = 15 * 60
    nonisolated static let backgroundTask = "to.nathancurtis.steddi.roads"
    private static let settleSeconds: TimeInterval = 20
    private static let lineSeconds: TimeInterval = 15

    /// Routes between places, so Apple is asked for each only once, and today's requests.
    private struct Memory: Codable {
        var lines: [String: String] = [:]
        var day = Date.distantPast
        var requests = 0
    }

    private let dependencies: Dependencies
    private(set) var work: Task<Void, Never>?
    private var nextAttempt = Date.distantPast
    /// Pairs Apple gave no route for, not asked about again until the next launch.
    private var unanswered: Set<String> = []
    private var settling: Task<Void, Never>?
    private var watchers: [any NSObjectProtocol] = []
    private var monitor: NWPathMonitor?

    init(_ dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - When to work

    func wake() {
        guard work == nil, dependencies.isAllowed(), dependencies.now() >= nextAttempt else { return }
        work = Task { [weak self] in
            await self?.run()
            self?.work = nil
        }
    }

    func stop() {
        settling?.cancel()
        work?.cancel()
    }

    /// Ends the work, and returns once nothing more will be written.
    func stopAndWait() async {
        stop()
        let work = self.work
        _ = await TimeLimit.value(within: 5) { () -> Bool? in
            await work?.value
            return true
        }
    }

    private func wakeSoon() {
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.settleSeconds))
            if !Task.isCancelled { self?.wake() }
        }
    }

    // MARK: - The work

    private func run() async {
        let needs = dependencies.needs()
        var memory = readMemory()
        let keys = Set(needs.links.map(\.key))
        if memory.lines.keys.contains(where: { !keys.contains($0) }) {
            memory.lines = memory.lines.filter { keys.contains($0.key) }
            write(memory)
        }
        guard !needs.isEmpty else {
            return RoadShelf.Kept.forget(in: dependencies.directory)
        }
        var silent = 0
        for link in needs.links where memory.lines[link.key] == nil && !unanswered.contains(link.key) {
            guard goesOn else { return }
            guard let line = await dependencies.findLine(link), line.count >= 2 else {
                guard goesOn else { return }
                unanswered.insert(link.key)
                silent += 1
                // One may have no way there by road; two in a row is Apple not answering.
                if silent == 2 { break }
                continue
            }
            silent = 0
            // Checked again after every wait, so nothing is written behind an erase.
            guard goesOn else { return }
            memory.lines[link.key] = PolylineEncoder.encode(line, precision: 6)
            write(memory)
            await dependencies.rest(Self.restBetweenRequests)
        }

        let lines = needs.links.compactMap { memory.lines[$0.key] }
        let directory = dependencies.directory
        let start = dependencies.now()
        let (plan, held) = await Task.detached(priority: .utility) { () -> (TripRoadPlan, Set<RoadTile>) in
            let plan = TripRoadPlan(needs, lines: lines.map { PolylineEncoder.decode($0, precision: 6) })
            let files = RoadDataCache(directory: directory, maxFiles: nil).savedFiles()
            let fresh = files.filter { start.timeIntervalSince($0.fetchedAt) < RoadDataCache.timeToLive }
            return (plan, fresh.reduce(into: Set<RoadTile>()) { $0.formUnion($1.tiles) })
        }.value
        guard goesOn else { return }
        plan.kept.write(in: directory)

        for piece in plan.pieces {
            let missing = piece.subtracting(held)
            guard !missing.isEmpty else { continue }
            guard goesOn, await dependencies.makeRoom(Self.maxBytes), goesOn else { return }
            if !Calendar.current.isDate(memory.day, inSameDayAs: dependencies.now()) {
                memory.day = dependencies.now()
                memory.requests = 0
            }
            guard memory.requests < Self.requestsPerDay else { return }
            let before = dependencies.serverRequests()
            let arrived = await dependencies.keep(missing)
            let asked = dependencies.serverRequests() - before
            if asked > 0, !Task.isCancelled {
                memory.requests += asked
                write(memory)
            }
            guard arrived else {
                if !Task.isCancelled { nextAttempt = dependencies.now().addingTimeInterval(Self.waitAfterFailure) }
                return
            }
            if asked > 0 { await dependencies.rest(Self.restBetweenRequests) }
        }
    }

    private var goesOn: Bool { !Task.isCancelled && dependencies.isAllowed() }

    private var memoryURL: URL { dependencies.directory.appendingPathComponent("lines.json") }

    private func readMemory() -> Memory {
        (try? Data(contentsOf: memoryURL)).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } ?? Memory()
    }

    private func write(_ memory: Memory) {
        try? FileManager.default.createDirectory(at: dependencies.directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(memory) { try? data.write(to: memoryURL, options: .atomic) }
    }
}

// MARK: - In the app

extension TripRoadKeeper {
    static func live(container: ModelContainer, session: DriveSession) -> TripRoadKeeper {
        let monitor = NWPathMonitor()
        let keeper = TripRoadKeeper(Dependencies(
            needs: { TripRoadNeeds(in: container.mainContext) },
            isAllowed: { [weak session] in
                let path = monitor.currentPath
                return path.status == .satisfied && !path.isExpensive && !path.isConstrained
                    && !ProcessInfo.processInfo.isLowPowerModeEnabled && session?.phase == .idle
            },
            findLine: { link in
                await TimeLimit.value(within: lineSeconds) {
                    guard let route = try? await DirectionsService().fetchRoute(
                        from: link.from, to: link.to, preferences: link.preferences
                    ) else { return nil }
                    return PolylineEncoder.decode(route.encodedPolyline, precision: 6)
                }
            },
            keep: { await RoadAheadCache.shared.keep($0) },
            makeRoom: { await RoadAheadCache.shared.makeRoom(under: $0) },
            serverRequests: { RoadAheadCache.shared.serverRequests },
            directory: RoadAheadCache.folder,
            now: { Date() },
            rest: { try? await Task.sleep(for: .seconds($0)) }
        ))
        keeper.monitor = monitor
        monitor.pathUpdateHandler = { [weak keeper] path in
            let isFree = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor [weak keeper] in isFree ? keeper?.wake() : keeper?.stop() }
        }
        monitor.start(queue: .main)
        keeper.watch(session)
        keeper.watchSaves()
        return keeper
    }

    /// A drive's own downloads share the queue, so this gets out of their way at once.
    private func watch(_ session: DriveSession) {
        let phase = withObservationTracking {
            session.phase
        } onChange: { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                if let session { self?.watch(session) }
            }
        }
        if phase == .idle { wakeSoon() } else { stop() }
    }

    private func watchSaves() {
        let center = NotificationCenter.default
        watchers = [
            center.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.wakeSoon() }
            },
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in Self.schedule() }
            },
        ]
    }

    /// Call before the app finishes launching.
    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backgroundTask, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self else { return task.setTaskCompleted(success: false) }
                Self.schedule()
                self.wake()
                let work = self.work
                // Stopping ends the work, which completes the task below.
                task.expirationHandler = { Task { @MainActor [weak self] in self?.stop() } }
                Task { @MainActor in
                    await work?.value
                    task.setTaskCompleted(success: true)
                }
            }
        }
    }

    private static func schedule() {
        let request = BGProcessingTaskRequest(identifier: backgroundTask)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        try? BGTaskScheduler.shared.submit(request)
    }
}
