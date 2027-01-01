import SwiftUI

/// Card for one trip on the home sheet's Trips tab — mirrors the commute
/// card: name header, next-stop row with distance, and a progress badge.
/// Tap begins navigation (or resumes mid-trip); context menu manages the trip.
struct TripCardView: View {
    let trip: Trip
    /// Formatted distance from the current location to the next stop.
    let distanceToNextStop: String?
    /// A drive to the next stop is being looked for.
    var isWorking = false
    let onTap: () -> Void
    var onEdit: () -> Void = {}
    var onArchive: () -> Void = {}
    var onDelete: () -> Void = {}

    private var totalStops: Int { trip.orderedStops.count }

    /// "2/5 stops" while in progress, "5 stops" before starting.
    private var progressBadge: String {
        if trip.isInProgress {
            return "\(trip.currentStopIndex + 1)/\(totalStops) stops"
        }
        return "\(totalStops) stop\(totalStops == 1 ? "" : "s")"
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 0) {
                // Trip name header + progress badge
                HStack(spacing: 8) {
                    Text(trip.name)
                        .font(SteddiTheme.heading(15))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .lineLimit(1)

                    Spacer()

                    Text(progressBadge)
                        .font(SteddiTheme.mono(11))
                        // In-progress badge keeps the accent identity but as a
                        // solid accentBrand fill with onAccent text (the legible
                        // on-fill pairing) — never accent-on-accentSubtle, which
                        // fails AA for this small label. Resting badge is body-
                        // size metadata: textSecondary clears 4.5:1 on near-black.
                        .foregroundStyle(trip.isInProgress ? SteddiTheme.onAccent : SteddiTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (trip.isInProgress ? SteddiTheme.accentBrand : SteddiTheme.surfaceElevated.opacity(0.6)),
                            in: Capsule()
                        )

                    if isWorking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "location.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(SteddiTheme.accent)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 6)

                // Next stop row
                if let nextStop = trip.currentStop {
                    HStack(spacing: 6) {
                        Image(systemName: trip.isInProgress ? "location.fill" : "arrow.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(SteddiTheme.accent)

                        Text(trip.isInProgress ? "Resume to \(nextStop.name)" : nextStop.name)
                            .font(SteddiTheme.body(13))
                            .foregroundStyle(SteddiTheme.textSecondary)
                            .lineLimit(1)

                        Spacer()

                        if let distanceToNextStop {
                            Text(distanceToNextStop)
                                .font(SteddiTheme.mono(13))
                                .foregroundStyle(SteddiTheme.sageText)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 3)
                    .padding(.bottom, 10)
                } else {
                    Spacer().frame(height: 10)
                }
            }
            .background {
                RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                    .fill(SteddiTheme.surfaceSecondary.opacity(0.6))
                    .overlay(
                        RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                            .stroke(
                                trip.isInProgress
                                    ? SteddiTheme.accent.opacity(0.25)
                                    : SteddiTheme.accent.opacity(0.06),
                                lineWidth: 1
                            )
                    )
            }
        }
        .buttonStyle(.steddiPress)
        .contextMenu {
            Button { onEdit() } label: {
                Label("Edit", systemImage: "pencil")
            }
            Button { onArchive() } label: {
                Label("Archive", systemImage: "archivebox")
            }
            Button(role: .destructive) { onDelete() } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}
