import Foundation
import OSLog
import UIKit

/// What Steddi last sent to the car, saved when CarPlay stops showing its cards and buttons. CarPlay does not
/// tell the app and leaves no crash file.
@MainActor
final class CarPlayReport {
    static let shared = CarPlayReport()
    nonisolated static let folder = URL.applicationSupportDirectory.appending(path: "CarPlayReport", directoryHint: .isDirectory)
    private static let callsKept = 80

    let file: URL
    private var connectedAt: Date?
    private var calls: [(at: Date, what: String)] = []
    private(set) var saving: Task<Void, Never>?

    init(folder: URL = CarPlayReport.folder) {
        file = folder.appending(path: "Steddi CarPlay report.txt")
    }

    var savedFile: URL? { FileManager.default.fileExists(atPath: file.path) ? file : nil }

    func connected() {
        connectedAt = Date()
        calls = []
    }

    /// Kinds of calls only, never a place or a street.
    func note(_ call: String) {
        calls.append((Date(), call))
        if calls.count > Self.callsKept { calls.removeFirst(calls.count - Self.callsKept) }
    }

    func save(_ problem: String, lastAnswer: Date? = nil) {
        let now = Date()
        let app = Bundle.main.infoDictionary
        let head = [
            problem,
            "Noticed: \(Self.time(now))",
            "CarPlay last answered: \(lastAnswer.map(Self.time) ?? "not since the trip began")",
            "Connected: \(connectedAt.map(Self.time) ?? "unknown")",
            "iOS \(UIDevice.current.systemVersion), Steddi \(app?["CFBundleShortVersionString"] ?? "?") (\(app?["CFBundleVersion"] ?? "?"))",
            "",
            "Sent to the car:",
        ]
        let sent = calls.map { "\(Self.time($0.at)) \($0.what)" }
        let file = file
        saving = Task.detached(priority: .utility) {
            let log = Self.carPlayLog(since: now.addingTimeInterval(-120))
            let text = (head + sent + ["", "CarPlay's log in Steddi:"] + log).joined(separator: "\n")
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    nonisolated private static func carPlayLog(since start: Date) -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let wanted = NSPredicate(format: "subsystem BEGINSWITH 'com.apple.carplay' OR subsystem CONTAINS 'xpc'")
            return try store.getEntries(at: store.position(date: start), matching: wanted)
                .suffix(200)
                .map(line)
        } catch {
            return ["not readable: \(error.localizedDescription)"]
        }
    }

    nonisolated private static func line(_ entry: OSLogEntry) -> String {
        // iOS cannot put some of its own messages together for an app. Their time and kind still count.
        let text = entry.composedMessage.hasPrefix("<compose failure") ? "(no text)" : entry.composedMessage
        let isError = (entry as? OSLogEntryLog).map { $0.level == .error || $0.level == .fault } ?? false
        let category = (entry as? OSLogEntryWithPayload)?.category ?? ""
        return "\(time(entry.date)) \(isError ? "ERROR " : "")\(category): \(text)"
    }

    nonisolated private static func time(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    }
}
