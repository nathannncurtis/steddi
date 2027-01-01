import SwiftUI

/// Both ways of a commute as two buttons. A place keeps its side whichever way was driven last.
struct CommuteWayButtons: View {
    struct Way: Identifiable {
        let direction: CommuteDirection
        let name: String
        let distance: String?
        var id: CommuteDirection { direction }
    }

    private static let gap: CGFloat = 8

    @Environment(\.dynamicTypeSize) private var typeSize

    let ways: [Way]
    let start: (CommuteDirection) -> Void

    /// Origin first, always.
    static func ways(of commute: Commute, distance: (PinnedLocation) -> String?) -> [Way] {
        [CommuteDirection.destinationToOrigin, .originToDestination].compactMap { direction in
            commute.targetPlace(for: direction).map {
                Way(direction: direction, name: $0.name, distance: distance($0))
            }
        }
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: Self.gap)) : AnyLayout(HStackLayout(spacing: Self.gap))
        layout {
            ForEach(ways) { way in
                Button {
                    HapticService.shared.fire(.uiToggle)
                    start(way.direction)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("To \(way.name)")
                            .font(SteddiTheme.heading(14))
                            .foregroundStyle(SteddiTheme.textPrimary)
                        if let distance = way.distance {
                            Text(distance)
                                .font(SteddiTheme.mono(13))
                                .foregroundStyle(SteddiTheme.sageText)
                        }
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .background(
                        SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.steddiPress)
            }
        }
    }
}
