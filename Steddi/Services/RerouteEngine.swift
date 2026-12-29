import Foundation

/// The reroute sensitivity set in Settings, used by every commute without its own.
struct RerouteDefaults: Equatable, Sendable {
    static let thresholdKey = "steddi.defaultThresholdPercentage"
    static let floorKey = "steddi.defaultHardMinuteFloor"
    static let standardPercentage = 0.20
    static let standardFloorMinutes = 10
    /// Stored as a commute's `thresholdPercentage` when it follows Settings.
    static let followsSettings = 0.0

    var percentage: Double
    var floorMinutes: Int

    static func stored(in defaults: UserDefaults = .standard) -> RerouteDefaults {
        let percentage = defaults.object(forKey: thresholdKey) as? Double ?? standardPercentage
        let floor = defaults.object(forKey: floorKey) as? Int ?? standardFloorMinutes
        return RerouteDefaults(
            percentage: percentage > 0 ? percentage : standardPercentage,
            floorMinutes: floor > 0 ? floor : standardFloorMinutes
        )
    }
}

/// Decides whether a saved alternate is worth suggesting mid-drive.
struct RerouteEngine {

    // A high percentage of a tiny remaining ETA is only seconds, so the percentage rule also needs a real saving.
    static let minPercentageSavingsSeconds: TimeInterval = 90

    static let minRemainingForRerouteSeconds: TimeInterval = 180

    /// Suggest when the saving meets the scaled percentage OR the minute floor.
    /// A `basePercentage` of zero means the commute follows `defaults` for both values.
    static func evaluate(
        remainingETASeconds: TimeInterval,
        fallbackETASeconds: TimeInterval,
        basePercentage: Double,
        hardMinuteFloor: Int?,
        defaults: RerouteDefaults = .stored()
    ) -> RerouteDecision {
        let followsSettings = basePercentage <= RerouteDefaults.followsSettings
        let base = followsSettings ? defaults.percentage : basePercentage
        let floor = followsSettings ? defaults.floorMinutes : hardMinuteFloor

        let savingsSeconds = remainingETASeconds - fallbackETASeconds
        guard savingsSeconds > 0 else {
            return RerouteDecision(shouldReroute: false, savingsSeconds: savingsSeconds, reason: .noSavings)
        }

        guard remainingETASeconds >= minRemainingForRerouteSeconds else {
            return RerouteDecision(
                shouldReroute: false,
                savingsSeconds: savingsSeconds,
                reason: .belowAbsoluteFloor(savingsSeconds: savingsSeconds)
            )
        }

        let savingsMinutes = savingsSeconds / 60.0
        let threshold = scaledThreshold(basePercentage: base, remainingMinutes: remainingETASeconds / 60.0)
        let actualPercentage = savingsSeconds / remainingETASeconds

        if actualPercentage >= threshold {
            guard savingsSeconds >= minPercentageSavingsSeconds else {
                return RerouteDecision(
                    shouldReroute: false,
                    savingsSeconds: savingsSeconds,
                    reason: .belowAbsoluteFloor(savingsSeconds: savingsSeconds)
                )
            }
            return RerouteDecision(
                shouldReroute: true,
                savingsSeconds: savingsSeconds,
                reason: .percentageThresholdMet(actual: actualPercentage, threshold: threshold)
            )
        }

        if let floor, savingsMinutes >= Double(floor) {
            return RerouteDecision(
                shouldReroute: true,
                savingsSeconds: savingsSeconds,
                reason: .hardFloorMet(savingsMinutes: savingsMinutes, floor: Double(floor))
            )
        }

        return RerouteDecision(
            shouldReroute: false,
            savingsSeconds: savingsSeconds,
            reason: .belowThreshold(actual: actualPercentage, threshold: threshold)
        )
    }

    /// Smooth curve: about 1.3x the base near arrival, 1x at 30 minutes left, 0.5x on long drives.
    static func scaledThreshold(basePercentage: Double, remainingMinutes: Double) -> Double {
        let midpoint: Double = 30.0
        let steepness: Double = 0.06
        let sigmoid = 1.0 / (1.0 + exp(steepness * (remainingMinutes - midpoint)))
        return min(basePercentage * (0.5 + sigmoid), 0.80)
    }

    /// Whole minutes an alternate must save to be suggested with `remainingMinutes` left.
    static func smallestSuggestedSaving(remainingMinutes: Int, settings: RerouteDefaults) -> Int? {
        let remaining = TimeInterval(remainingMinutes * 60)
        guard remainingMinutes > 0 else { return nil }
        return (1...remainingMinutes).first { saving in
            evaluate(
                remainingETASeconds: remaining,
                fallbackETASeconds: remaining - TimeInterval(saving * 60),
                basePercentage: settings.percentage,
                hardMinuteFloor: settings.floorMinutes,
                defaults: settings
            ).shouldReroute
        }
    }
}

struct RerouteDecision {
    let shouldReroute: Bool
    let savingsSeconds: TimeInterval
    let reason: RerouteReason

    var savingsMinutes: Double { savingsSeconds / 60.0 }
}

enum RerouteReason {
    case noSavings
    case percentageThresholdMet(actual: Double, threshold: Double)
    case hardFloorMet(savingsMinutes: Double, floor: Double)
    case belowThreshold(actual: Double, threshold: Double)
    case belowAbsoluteFloor(savingsSeconds: TimeInterval)
}
