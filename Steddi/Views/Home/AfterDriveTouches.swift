import SwiftUI
import UIKit

/// Done sits where the home list appears, so an extra tap on it must not start a new drive.
struct AfterDriveHold: Equatable {
    static let seconds: TimeInterval = 0.7
    static let secondsPerTouch: TimeInterval = 0.4
    static let longestSeconds: TimeInterval = 2

    private(set) var until: Date?
    private var latest = Date.distantPast

    mutating func start(at now: Date) {
        until = now.addingTimeInterval(Self.seconds)
        latest = now.addingTimeInterval(Self.longestSeconds)
    }

    mutating func touch() { until = until.map { min($0.addingTimeInterval(Self.secondsPerTouch), latest) } }

    mutating func finish() { until = nil }
}

private struct AfterDriveTouches: ViewModifier {
    @Binding var hold: AfterDriveHold

    func body(content: Content) -> some View {
        content.overlay {
            if hold.until != nil {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { hold.touch() }
                    .accessibilityHidden(true)
            }
        }
    }
}

extension View {
    func ignoresTouchesAfterDrive(_ hold: Binding<AfterDriveHold>) -> some View {
        modifier(AfterDriveTouches(hold: hold))
    }
}
