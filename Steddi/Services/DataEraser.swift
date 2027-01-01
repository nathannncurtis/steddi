import Foundation
import SwiftData
import UIKit
import WidgetKit
import os

private let eraseLog = Logger(subsystem: "to.nathancurtis.steddi", category: "DataEraser")

/// Removes everything Steddi has stored about the driver. Preferences such as units and theme stay.
@MainActor
struct DataEraser {
    enum Failure: Equatable {
        case savedData
        case files
        case emergencyContact
        case spotify

        var description: String {
            switch self {
            case .savedData: return "some commutes, places or drives"
            case .files: return "some downloaded or cached files"
            case .emergencyContact: return "the emergency contact"
            case .spotify: return "the Spotify connection"
            }
        }
    }

    static let personalKeys = [
        "steddi.commuteNotificationLastSchedule",
        PendingRouteSaveStore.key,
        UnfinishedDrive.key,
        RouteSaveAnswers.key,
        PlaceTimeZones.key,
        ZoneLineMemory.key,
        RouteStays.key,
        CameraHistory.key
    ]
    static let personalKeyPrefixes = [
        "steddi.lastCommuteNotificationTime.",
        CommuteAlertHistory.keyPrefix,
        DepartureLog.keyPrefix,
        CommuteETABaseline.keyPrefix,
        "steddi.learnedWeights."
    ]
    static let widgetKeys = [
        NavigationStateManager.kCommuteName,
        NavigationStateManager.kDestinationName,
        NavigationStateManager.kDestinationZone,
        NavigationStateManager.kIsNavigating,
        NavigationStateManager.kETAMinutes,
        NavigationStateManager.kETAUpdatedAt,
        NavigationStateManager.kETAIsSaved,
        NavigationStateManager.kLeavingFrom,
        NavigationStateManager.kLeavingUntil
    ]

    let context: ModelContext
    /// Emptied but kept: the services that own these folders only create them at launch.
    let folders: [URL]
    let files: [URL]
    let defaults: UserDefaults
    let widgetDefaults: UserDefaults?
    let emergencyContact: EmergencyContactStore
    let spotify: SpotifyAccount
    let clearLiveState: @MainActor () async -> Void
    /// Runs first, so that nothing writes behind the erase.
    var stopWork: @MainActor () async -> Void = {}

    static func live(context: ModelContext) -> DataEraser {
        let caches = URL.cachesDirectory
        return DataEraser(
            context: context,
            folders: [
                URL.documentsDirectory.appending(path: "DownloadedRoutes"),
                DriveTraceStore.folder,
                RoadAheadCache.folder,
                SunPlace.folder,
                StoredPosition.folder,
                CarPlayReport.folder,
                caches.appending(path: "RoadFiles"),
                caches.appending(path: "SteadyRouteCache"),
                caches.appending(path: "SpeedLimits"),
                caches.appending(path: "SpeedCameras"),
                caches.appending(path: "RoadGraphs"),
                URL.applicationSupportDirectory.appending(path: "ActiveDrive")
            ],
            files: ModelStoreLocator.unusedStoreFiles(activeStores: context.container.configurations.map(\.url)),
            defaults: .standard,
            widgetDefaults: UserDefaults(suiteName: ModelStoreLocator.appGroupIdentifier),
            emergencyContact: .shared,
            spotify: .shared,
            clearLiveState: {
                await RoadAheadCache.shared.forget()
                await RoadFiles.shared?.forget()
                ArrivalNotificationService.shared.cancelPending()
                await CommuteNotificationCenter.shared.cancelAllCommuteAlerts()
                _ = PendingCommuteStartStore.shared.consume()
                _ = PendingUIRouteStore.shared.consume()
                _ = PendingRouteSaveStore.shared.consume()
                SpeedCameraService.shared.loadOSMCameras([], routeKey: "")
                // The addresses of saved web answers hold the places that were asked about.
                URLCache.shared.removeAllCachedResponses()
                WidgetCenter.shared.reloadAllTimelines()
            },
            stopWork: { await (UIApplication.shared.delegate as? AppDelegate)?.tripRoads.stopAndWait() }
        )
    }

    /// Runs every step even when one fails, and returns what could not be deleted.
    func eraseAll() async -> [Failure] {
        await stopWork()
        var failures: [Failure] = []
        if !eraseSavedData() { failures.append(.savedData) }
        if !eraseFiles() { failures.append(.files) }
        if !emergencyContact.save("") { failures.append(.emergencyContact) }
        if !spotify.disconnect() { failures.append(.spotify) }
        erasePersonalDefaults()
        await clearLiveState()
        return failures
    }

    private func eraseSavedData() -> Bool {
        do {
            for type in SteddiSchema.models {
                try deleteRows(of: type)
            }
            try context.save()
            let check = ModelContext(context.container)
            var rowsLeft = 0
            for type in SteddiSchema.models {
                rowsLeft += try countRows(of: type, in: check)
            }
            if rowsLeft > 0 { eraseLog.error("\(rowsLeft) rows left after erase") }
            return rowsLeft == 0
        } catch {
            eraseLog.error("erase failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // Batch deletes skip relationship rules and can throw on linked rows, so rows go one by one.
    private func deleteRows<Model: PersistentModel>(of type: Model.Type) throws {
        for row in try context.fetch(FetchDescriptor<Model>()) {
            context.delete(row)
        }
    }

    private func countRows<Model: PersistentModel>(of type: Model.Type, in context: ModelContext) throws -> Int {
        try context.fetchCount(FetchDescriptor<Model>())
    }

    private func eraseFiles() -> Bool {
        let fileManager = FileManager.default
        var targets = files
        for folder in folders where fileManager.fileExists(atPath: folder.path) {
            do {
                targets += try fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            } catch {
                eraseLog.error("can't list \(folder.lastPathComponent, privacy: .public)")
                return false
            }
        }
        var complete = true
        for target in targets where fileManager.fileExists(atPath: target.path) {
            do {
                try fileManager.removeItem(at: target)
            } catch {
                eraseLog.error("can't delete \(target.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                complete = false
            }
        }
        return complete
    }

    private func erasePersonalDefaults() {
        let keys = defaults.dictionaryRepresentation().keys.filter { key in
            Self.personalKeys.contains(key) || Self.personalKeyPrefixes.contains { key.hasPrefix($0) }
        }
        keys.forEach(defaults.removeObject(forKey:))
        Self.widgetKeys.forEach { widgetDefaults?.removeObject(forKey: $0) }
    }
}
