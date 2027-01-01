import Observation
import SwiftUI

/// Forms the driver has half filled in, somewhere under Settings or a list. A drive that starts
/// closes the page only once they are saved or canceled.
@Observable
@MainActor
final class OpenForms {
    static let shared = OpenForms()

    private var count = 0
    var isOpen: Bool { count > 0 }

    func opened() { count += 1 }
    func closed() { count = max(0, count - 1) }
}

extension View {
    /// Marks a page that loses work when it is closed from outside.
    func keepsPageOpen() -> some View {
        onAppear { OpenForms.shared.opened() }
            .onDisappear { OpenForms.shared.closed() }
    }
}

/// Clears the way when a drive, or a question about starting one, comes from somewhere else.
struct ClearsPagesForDrive: ViewModifier {
    @Environment(DriveSession.self) private var session
    let close: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: session.drive?.id) { old, new in
                if old == nil, new != nil { close() }
            }
            .onChange(of: session.directionQuestion?.id) { _, question in
                if question != nil { close() }
            }
            .onChange(of: session.failedStart?.isUnattended) { _, isUnattended in
                if isUnattended == true { close() }
            }
    }
}
