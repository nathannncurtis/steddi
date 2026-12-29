import SwiftUI

/// Says why a start that no screen was waiting for did not happen.
struct UnattendedStartAlert: ViewModifier {
    @Environment(DriveSession.self) private var session
    var isHidden = false
    var retry: (DriveStartRequest) -> Void = { _ in }

    func body(content: Content) -> some View {
        content.alert(
            "Couldn’t Start Navigation",
            isPresented: Binding(
                get: { session.unattendedFailure != nil && !isHidden },
                set: { if !$0 { session.dismissUnattendedFailure() } }
            ),
            presenting: session.unattendedFailure
        ) { failed in
            if let request = failed.retry {
                Button("Retry") { retry(request) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { failed in
            Text(failed.failure.message)
        }
    }
}
