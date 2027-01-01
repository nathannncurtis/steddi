import ActivityKit
import WidgetKit
import SwiftUI

/// Foregrounds the app, which already shows the running drive.
private let navReentryURL = URL(string: "steddi://navigate")

struct SteddiNavigationActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NavigationAttributes.self) { context in
            NavigationActivityView(display: context.state.display(isStale: context.isStale))
                .widgetURL(navReentryURL)
                .activityBackgroundTint(SharedAccent.background)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let display = context.state.display(isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: display.symbol)
                        .font(.system(size: 32, weight: .bold))
                        .foregroundStyle(SharedAccent.color)
                        .accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    TripSummary(display: display)
                        .dynamicTypeSize(.large)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(display.headline)
                            .font(.system(size: 22, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text(display.detail)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        FooterText(display: display)
                            .dynamicTypeSize(.large)
                        Spacer()
                        if let arrival = display.arrival {
                            Text(arrival)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: display.symbol)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(SharedAccent.color)
                    .accessibilityLabel(display.detail)
            } compactTrailing: {
                Text(display.compact)
                    .font(.system(size: 14, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } minimal: {
                Image(systemName: display.symbol)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(SharedAccent.color)
                    .accessibilityLabel("\(display.headline), \(display.detail)")
            }
            .widgetURL(navReentryURL)
            .keylineTint(SharedAccent.color)
        }
        .supplementalActivityFamilies([.small])
    }
}

private struct NavigationActivityView: View {
    @Environment(\.activityFamily) private var family
    let display: NavigationAttributes.ContentState.Display

    var body: some View {
        if family == .small {
            SmallView(display: display)
        } else {
            LockScreenView(display: display)
                .fitsFixedCard()
        }
    }
}

/// CarPlay Dashboard and the Watch Smart Stack.
private struct SmallView: View {
    let display: NavigationAttributes.ContentState.Display

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: display.symbol)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(SharedAccent.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(display.headline)
                    .font(.system(size: 17, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text(display.isTurnNear ? display.detail : display.arrival ?? display.detail)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
        }
        .padding(8)
    }
}

private struct LockScreenView: View {
    let display: NavigationAttributes.ContentState.Display

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: display.symbol)
                    .growingFont(36, .bold)
                    .foregroundStyle(SharedAccent.color)
                    .frame(width: 48)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(display.headline)
                        .growingFont(26, .bold)
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(display.detail)
                        .growingFont(16, .medium)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                }

                Spacer(minLength: 8)
                TripSummary(display: display)
            }

            if display.arrival != nil || display.leg != nil || display.road != nil || display.nextSymbol != nil {
                HStack {
                    FooterText(display: display)
                    Spacer()
                    if let arrival = display.arrival {
                        Text(arrival)
                            .growingFont(14, .semibold)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
            }
        }
        .padding(16)
    }
}

private struct TripSummary: View {
    let display: NavigationAttributes.ContentState.Display

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if let duration = display.duration {
                Text(duration)
                    .growingFont(17, .bold)
                    .foregroundStyle(.white)
            }
            if let distance = display.distance {
                Text(distance)
                    .growingFont(13)
                    .foregroundStyle(.white.opacity(0.7))
            }
            if let delta = display.delta {
                Text(delta)
                    .growingFont(13, .medium)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

/// The turn after this one, then the trip leg or the road.
private struct FooterText: View {
    let display: NavigationAttributes.ContentState.Display

    var body: some View {
        HStack(spacing: 6) {
            if let nextSymbol = display.nextSymbol {
                Text("Then")
                Image(systemName: nextSymbol)
                    .fontWeight(.bold)
                    .foregroundStyle(.white)
            }
            if let context = display.leg ?? display.road {
                Text(context)
                    .lineLimit(1)
            }
        }
        .growingFont(13)
        .foregroundStyle(.white.opacity(0.7))
    }
}
