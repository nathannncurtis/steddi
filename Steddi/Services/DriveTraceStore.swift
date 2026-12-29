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
    /// Nil once the drive has used more than one route.
    var routeID: UUID?
}

/// Writes a drive to disk one fix at a time, so a crash or a kill keeps everything up to the last fix.
@MainActor
final class DriveTraceStore {
    static let shared = DriveTraceStore()

    /// Loose fixes are kept with their accuracy; route building weighs them by it.
    static let maximumAccuracy: CLLocationAccuracy = 50

    private(set) var current: DriveTrace?

    private let directory: URL
    private var handle: FileHandle?

    private struct Entry: Codable {
        var point: GPSPoint?
        var arrivedAt: Date?
        var switchedRoute: Bool?
    }

    init(directory: URL? = nil) {
        self.directory = directory
            ?? URL.applicationSupportDirectory.appending(path: "DriveTraces", directoryHint: .isDirectory)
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
        return true
    }

    func append(_ location: CLLocation) {
        guard let trace = current, trace.arrivedAt == nil,
              location.horizontalAccuracy >= 0, location.horizontalAccuracy <= Self.maximumAccuracy else { return }
        if let last = trace.points.last, location.timestamp <= last.timestamp { return }
        let point = GPSPoint(from: location)
        current?.points.append(point)
        write(Entry(point: point))
    }

    /// Ends the recording at the destination, so parking and walking stay out of it.
    func markArrived(at date: Date = Date()) {
        guard current != nil, current?.arrivedAt == nil else { return }
        current?.arrivedAt = date
        write(Entry(arrivedAt: date))
    }

    /// Stores the running drive. The file is removed only after the record is safely saved.
    @discardableResult
    func finish(in context: ModelContext) throws -> DriveRecord? {
        guard let trace = current else { return nil }
        close()
        return try store(trace, in: context)
    }

    /// Turns recordings left behind by a crash or a kill into stored drives.
    @discardableResult
    func recoverInterrupted(in context: ModelContext) throws -> [DriveRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var recovered: [DriveRecord] = []
        for url in files where url.pathExtension == "jsonl" {
            if url.deletingPathExtension().lastPathComponent == current?.header.id.uuidString { continue }
            guard let trace = read(url) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            if let record = try store(trace, in: context) { recovered.append(record) }
        }
        return recovered
    }

    // MARK: - Private

    private func store(_ trace: DriveTrace, in context: ModelContext) throws -> DriveRecord? {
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
                arrived: trace.arrivedAt != nil
            )
        }
        try context.save()
        try? FileManager.default.removeItem(at: fileURL(id))
        return record
    }

    private func read(_ url: URL) -> DriveTrace? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let lines = data.split(separator: UInt8(ascii: "\n"))
        let decoder = JSONDecoder()
        guard let head = lines.first, let header = try? decoder.decode(DriveTrace.Header.self, from: Data(head)) else { return nil }
        var trace = DriveTrace(header: header, routeID: header.routeID)
        for line in lines.dropFirst() {
            guard let entry = try? decoder.decode(Entry.self, from: Data(line)) else { continue }
            if let point = entry.point { trace.points.append(point) }
            if let arrivedAt = entry.arrivedAt { trace.arrivedAt = arrivedAt }
            if entry.switchedRoute == true { trace.routeID = nil }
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
