import Foundation
import CoreLocation
import SwiftData

struct DriveTrace {
    struct Header: Codable, Equatable {
        let id: UUID
        let startedAt: Date
        let commuteID: UUID?
        let direction: CommuteDirection?
        let routeID: UUID?
    }

    let header: Header
    var points: [GPSPoint] = []
    var arrivedAt: Date?
    /// The car was parked from here on, so what came after is not part of the drive.
    var parkedAt: Date?
    /// Nil once the drive has used more than one route.
    var routeID: UUID?
    var place: DrivePlace?
    /// Fixes too loose to draw a line through, kept because they still say roughly where the car was.
    var coarse: [GPSPoint] = []
    var motion: [RoadMotion] = []

    /// The drive without the time it stood parked at the end.
    var kept: DriveTrace {
        guard let parkedAt else { return self }
        var kept = self
        kept.points.removeAll { $0.timestamp > parkedAt }
        kept.coarse.removeAll { $0.timestamp > parkedAt }
        kept.motion.removeAll { $0.timestamp > parkedAt }
        return kept
    }

    mutating func moveTimes(by seconds: TimeInterval) {
        points = points.map { $0.moved(by: seconds) }
        coarse = coarse.map { $0.moved(by: seconds) }
        for index in motion.indices { motion[index].timestamp.addTimeInterval(seconds) }
        arrivedAt = arrivedAt?.addingTimeInterval(seconds)
        parkedAt = parkedAt?.addingTimeInterval(seconds)
    }
}

private extension GPSPoint {
    func moved(by seconds: TimeInterval) -> GPSPoint {
        GPSPoint(
            latitude: latitude, longitude: longitude, altitude: altitude, horizontalAccuracy: horizontalAccuracy,
            timestamp: timestamp.addingTimeInterval(seconds), speed: speed
        )
    }
}

/// What a drive recorded besides its good fixes, kept for building its road line later.
struct DriveEvidence: Codable, Equatable {
    var motion: [RoadMotion] = []
    var coarse: [GPSPoint] = []

    var isEmpty: Bool { motion.isEmpty && coarse.isEmpty }
}

/// Writes a drive to disk one fix at a time, so a crash or a kill keeps everything up to the last fix.
@MainActor
final class DriveTraceStore {
    static let shared = DriveTraceStore()

    /// Loose fixes are kept with their accuracy; route building weighs them by it.
    static let maximumAccuracy: CLLocationAccuracy = 50
    static let coarseAccuracy: CLLocationAccuracy = 200
    static let evidenceLife: TimeInterval = 60 * 24 * 3600
    static let evidenceFiles = 60

    static let folder = URL.applicationSupportDirectory.appending(path: "DriveTraces", directoryHint: .isDirectory)

    private(set) var current: DriveTrace?

    private let directory: URL
    private let motionSource: (any DriveMotionSource)?
    private var handle: FileHandle?
    private var motionStartsOver = false

    private struct Entry: Codable {
        var point: GPSPoint?
        var arrivedAt: Date?
        var parkedAt: Date?
        var reopened: Bool?
        var switchedRoute: Bool?
        var place: DrivePlace?
        var coarse: GPSPoint?
        var motion: RoadMotion?
        /// The phone's clock was set back, and every time before this line moves by as much.
        var clockChange: TimeInterval?
    }

    init(directory: URL? = nil, motionSource: (any DriveMotionSource)? = nil) {
        self.directory = directory
            ?? Self.folder
        if let motionSource {
            self.motionSource = motionSource
        } else if directory == nil {
            self.motionSource = DriveMotionRecorder()
        } else {
            self.motionSource = nil
        }
    }

    /// Starts a recording. A route switch on the same drive keeps the one already running.
    func begin(
        id: UUID, commuteID: UUID?, direction: CommuteDirection?, routeID: UUID?, at date: Date = Date()
    ) {
        if let current, current.arrivedAt == nil, current.header.id == id {
            if current.routeID != nil, current.routeID != routeID {
                self.current?.routeID = nil
                write(Entry(switchedRoute: true))
            }
            return
        }
        try? handle?.close()
        handle = nil

        let header = DriveTrace.Header(id: id, startedAt: date, commuteID: commuteID, direction: direction, routeID: routeID)
        current = DriveTrace(header: header, routeID: routeID)

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(header.id)
        // The phone is usually locked mid-drive, so the file must stay writable then.
        FileManager.default.createFile(
            atPath: url.path, contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        handle = try? FileHandle(forWritingTo: url)
        write(header)
        recordMotion()
    }

    /// Reopens the recording a killed app left behind, so the drive goes on in the same file.
    @discardableResult
    func resume(id: UUID) -> Bool {
        guard current == nil, let trace = read(fileURL(id)), trace.arrivedAt == nil,
              let handle = try? FileHandle(forWritingTo: fileURL(id)) else { return false }
        _ = try? handle.seekToEnd()
        // A kill can cut the last line short; the next one must not join it.
        try? handle.write(contentsOf: Data("\n".utf8))
        self.handle = handle
        current = trace
        recordMotion()
        return true
    }

    /// The count of turning starts over with each launch, which reads as the phone having been moved.
    private func recordMotion() {
        motionStartsOver = current?.motion.isEmpty == false
        motionSource?.start { [weak self] sample in
            guard let self else { return }
            var sample = sample
            if self.motionStartsOver { sample.isSteady = false }
            self.motionStartsOver = false
            self.append(sample)
        }
    }

    /// Keeps the recording in order when the phone's clock is set back, with the next entry a second later.
    private func noteClock(from last: Date?, to time: Date) {
        guard let change = ClockChange.seconds(from: last, to: time) else { return }
        current?.moveTimes(by: change - 1)
        write(Entry(clockChange: change - 1))
    }

    func append(_ location: CLLocation) {
        guard current != nil, current?.arrivedAt == nil,
              location.horizontalAccuracy >= 0, location.horizontalAccuracy <= Self.coarseAccuracy else { return }
        let point = GPSPoint(from: location)
        if location.horizontalAccuracy > Self.maximumAccuracy {
            noteClock(from: current?.coarse.last?.timestamp, to: location.timestamp)
            if let last = current?.coarse.last, location.timestamp <= last.timestamp { return }
            current?.coarse.append(point)
            write(Entry(coarse: point))
            return
        }
        noteClock(from: current?.points.last?.timestamp, to: location.timestamp)
        if let last = current?.points.last, location.timestamp <= last.timestamp { return }
        current?.points.append(point)
        write(Entry(point: point))
    }

    /// One second of turning and standing still, kept through the whole drive so that a stretch
    /// without GPS can be rebuilt from how the car moved.
    func append(_ sample: RoadMotion) {
        guard current != nil, current?.arrivedAt == nil else { return }
        noteClock(from: current?.motion.last?.timestamp, to: sample.timestamp)
        if let last = current?.motion.last, sample.timestamp <= last.timestamp { return }
        current?.motion.append(sample)
        write(Entry(motion: sample))
    }

    /// Turning, stops and loose fixes recorded over the same time as these fixes, if any were kept.
    func evidence(for points: [GPSPoint]) -> DriveEvidence? {
        guard let first = points.first?.timestamp, let last = points.last?.timestamp else { return nil }
        if let trace = current, let start = trace.points.first?.timestamp, start <= last,
           (trace.points.last?.timestamp ?? start) >= first {
            let found = DriveEvidence(motion: trace.motion, coarse: trace.coarse)
            return found.isEmpty ? nil : found
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: evidenceDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in files {
            guard let span = Self.span(of: url), span.lowerBound <= last, span.upperBound >= first,
                  let data = try? Data(contentsOf: url),
                  let found = try? JSONDecoder().decode(DriveEvidence.self, from: data) else { continue }
            return found
        }
        return nil
    }

    /// Ends the recording at the destination, so parking and walking stay out of it.
    func markArrived(at date: Date = Date()) {
        guard current != nil, current?.arrivedAt == nil else { return }
        current?.arrivedAt = date
        write(Entry(arrivedAt: date))
        motionSource?.stop()
    }

    func setPlace(_ place: DrivePlace) {
        guard current != nil, current?.place != place else { return }
        current?.place = place
        write(Entry(place: place))
    }

    func trim(to date: Date) {
        guard current != nil else { return }
        current?.parkedAt = date
        write(Entry(parkedAt: date))
    }

    /// The car drove on after it was taken for parked, so the same recording goes on.
    func reopen() {
        guard let trace = current, trace.arrivedAt != nil || trace.parkedAt != nil else { return }
        current?.arrivedAt = nil
        current?.parkedAt = nil
        write(Entry(reopened: true))
        if trace.arrivedAt != nil { recordMotion() }
    }

    /// Stores the running drive. The file is removed only after the record is safely saved.
    @discardableResult
    func finish(in context: ModelContext) throws -> DriveRecord? {
        guard let trace = current else { return nil }
        motionSource?.stop()
        close()
        return try store(trace, in: context)
    }

    /// Ends the running drive and keeps its file, to be stored by a later launch.
    func setAside() {
        guard current != nil else { return }
        motionSource?.stop()
        close()
    }

    /// Turns recordings left behind by a crash or a kill into stored drives.
    @discardableResult
    func recoverInterrupted(in context: ModelContext) throws -> [DriveRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var recovered: [DriveRecord] = []
        for url in files where url.pathExtension == "jsonl" {
            if url.deletingPathExtension().lastPathComponent == current?.header.id.uuidString { continue }
            guard let trace = read(url) else {
                // After a restart of the phone nothing can be read until it is unlocked once.
                if (try? Data(contentsOf: url)) != nil { try? FileManager.default.removeItem(at: url) }
                continue
            }
            if let record = try store(trace, in: context) { recovered.append(record) }
        }
        return recovered
    }

    // MARK: - Private

    private func store(_ whole: DriveTrace, in context: ModelContext) throws -> DriveRecord? {
        let trace = whole.kept
        let id = trace.header.id
        guard trace.points.count >= 2, let first = trace.points.first, let last = trace.points.last else {
            try? FileManager.default.removeItem(at: fileURL(id))
            return nil
        }

        let stored = try context.fetch(FetchDescriptor<DriveRecord>(predicate: #Predicate { $0.id == id })).first
        let record: DriveRecord
        if let stored {
            record = stored
        } else {
            record = DriveRecord(startedAt: first.timestamp)
            record.id = id
            record.rawGPSPoints = trace.points
            record.endedAt = last.timestamp
            record.finalizeSummary()
            context.insert(record)
            if let commuteID = trace.header.commuteID {
                record.associatedCommute = try context.fetch(
                    FetchDescriptor<Commute>(predicate: #Predicate { $0.id == commuteID })
                ).first
            }
            record.recordOutcome(
                commute: record.associatedCommute,
                direction: trace.header.direction,
                routeID: trace.routeID,
                arrived: trace.arrivedAt != nil,
                place: trace.place
            )
            try setFirstTime(from: record, in: context)
        }
        try context.save()
        keepEvidence(of: trace, from: first.timestamp, to: last.timestamp)
        try? FileManager.default.removeItem(at: fileURL(id))
        return record
    }

    /// A route planned with no traffic answer has no time until it has been driven.
    private func setFirstTime(from record: DriveRecord, in context: ModelContext) throws {
        guard record.completed == true, let routeID = record.routeID,
              let seconds = record.movingDurationSeconds, seconds > 0,
              let route = try context.fetch(FetchDescriptor<Route>(predicate: #Predicate { $0.id == routeID })).first,
              route.typicalDurationSeconds == nil else { return }
        route.typicalDurationSeconds = seconds
    }

    private var evidenceDirectory: URL {
        directory.appending(path: "Evidence", directoryHint: .isDirectory)
    }

    private static func span(of url: URL) -> ClosedRange<Date>? {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
        guard parts.count == 3, let start = Double(parts[0]), let end = Double(parts[1]), start <= end else { return nil }
        return Date(timeIntervalSince1970: start)...Date(timeIntervalSince1970: end)
    }

    /// A deleted drive takes what it felt and its loose fixes with it.
    func forgetEvidence(of id: UUID) {
        let files = (try? FileManager.default.contentsOfDirectory(at: evidenceDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.deletingPathExtension().lastPathComponent.hasSuffix(id.uuidString) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func keepEvidence(of trace: DriveTrace, from start: Date, to end: Date) {
        let evidence = DriveEvidence(motion: trace.motion, coarse: trace.coarse)
        guard !evidence.isEmpty, let data = try? JSONEncoder().encode(evidence) else { return }
        try? FileManager.default.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)
        let name = "\(Int(start.timeIntervalSince1970))_\(Int(end.timeIntervalSince1970.rounded(.up)))_\(trace.header.id.uuidString).json"
        try? data.write(to: evidenceDirectory.appending(path: name), options: .atomic)

        let files = (try? FileManager.default.contentsOfDirectory(at: evidenceDirectory, includingPropertiesForKeys: nil)) ?? []
        let dated = files.compactMap { url in Self.span(of: url).map { (url: url, end: $0.upperBound) } }
            .sorted { $0.end > $1.end }
        for (index, file) in dated.enumerated()
        where index >= Self.evidenceFiles || end.timeIntervalSince(file.end) > Self.evidenceLife {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    private func read(_ url: URL) -> DriveTrace? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let lines = data.split(separator: UInt8(ascii: "\n"))
        let decoder = JSONDecoder()
        guard let head = lines.first, let header = try? decoder.decode(DriveTrace.Header.self, from: Data(head)) else { return nil }
        var trace = DriveTrace(header: header, routeID: header.routeID)
        for line in lines.dropFirst() {
            guard let entry = try? decoder.decode(Entry.self, from: Data(line)) else { continue }
            if let change = entry.clockChange { trace.moveTimes(by: change) }
            if let point = entry.point { trace.points.append(point) }
            if let coarse = entry.coarse { trace.coarse.append(coarse) }
            if let motion = entry.motion { trace.motion.append(motion) }
            if let arrivedAt = entry.arrivedAt { trace.arrivedAt = arrivedAt }
            if let parkedAt = entry.parkedAt { trace.parkedAt = parkedAt }
            if entry.reopened == true {
                trace.arrivedAt = nil
                trace.parkedAt = nil
            }
            if entry.switchedRoute == true { trace.routeID = nil }
            if let place = entry.place { trace.place = place }
        }
        return trace
    }

    private func write<T: Encodable>(_ value: T) {
        guard let handle, var line = try? JSONEncoder().encode(value) else { return }
        line.append(UInt8(ascii: "\n"))
        try? handle.write(contentsOf: line)
    }

    private func close() {
        try? handle?.close()
        handle = nil
        current = nil
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).jsonl")
    }
}
