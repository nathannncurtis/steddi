import SwiftUI
import MapKit

extension RoutePreferences {
    /// What is true of one route. "Avoiding" needs the route to be known clear; pass nil when unknown.
    func labels(hasTolls: Bool?, hasHighways: Bool?) -> [String] {
        var labels: [String] = []
        if hasTolls == true {
            labels.append("Tolls")
        } else if avoidsTolls, hasTolls == false {
            labels.append("Avoiding tolls")
        }
        if hasHighways == true {
            labels.append("Highways")
        } else if avoidsHighways, hasHighways == false {
            labels.append("Avoiding highways")
        }
        return labels
    }

    /// Only Apple's own routes say whether they have tolls or highways. One found on the phone can
    /// name a toll road, but not promise there is none.
    func labels(for plan: RoutePlan?, lacksLiveTraffic: Bool) -> [String] {
        let hasTolls = plan?.mkRoute?.hasTolls ?? (plan?.lastTollMeters == nil ? nil : true)
        return (lacksLiveTraffic ? [SteddiRoutePrefBadge.noTraffic] : [])
            + [plan?.zoneNote].compactMap { $0 }.filter(\.isAvoided).map(\.label)
            + labels(hasTolls: hasTolls, hasHighways: plan?.mkRoute?.hasHighways)
    }
}

/// Traffic, toll and highway facts about the route being driven.
struct SteddiRoutePrefBadge: View {
    let labels: [String]
    var textScale: Double = 1
    var iconScale: Double = 1
    var highContrast: Bool = false

    var body: some View {
        if !labels.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                    if index > 0 {
                        Circle()
                            .fill(SteddiTheme.textMuted(highContrast: highContrast))
                            .frame(width: 3, height: 3)
                            .legibleOverMap()
                    }
                    pill(label)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityLabel)
        }
    }

    private func pill(_ label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: Self.symbol(for: label))
                .font(.system(size: 11 * iconScale, weight: .semibold))
                .foregroundStyle(SteddiTheme.accent)
            Text(label)
                .font(SteddiTheme.body(12 * textScale, highContrast: highContrast))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .legibleOverMap()
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .mapGlassScrim(in: Capsule())
        .steddiGlass(tint: nil, interactive: false, in: Capsule(), fallbackStrokeOpacity: 0.25)
        .overlay(
            Capsule()
                .stroke(SteddiTheme.accent.opacity(SteddiTheme.navStrokeOpacity(0.18, highContrast: highContrast)), lineWidth: 1)
        )
    }

    static let noTraffic = "No live traffic"

    static func symbol(for label: String) -> String {
        switch label {
        case noTraffic: return "wifi.slash"
        case "Tolls": return "dollarsign.circle.fill"
        case "Highways": return "road.lanes"
        case _ where label.hasPrefix("Goes through"): return "exclamationmark.triangle.fill"
        default: return "checkmark.shield.fill"
        }
    }

    private var accessibilityLabel: String {
        "This route: " + labels.joined(separator: ", ")
    }
}
