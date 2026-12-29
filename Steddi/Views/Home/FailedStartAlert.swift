import SwiftUI

/// Says why a drive did not start, whoever asked for it.
struct FailedStartAlert: ViewModifier {
    @Environment(DriveSession.self) private var session
    var isHidden = false
    var retry: (DriveStartRequest, DrivePreviewPolicy) -> Void = { _, _ in }

    func body(content: Content) -> some View {
        content.alert(
            "Couldn’t Start Navigation",
            isPresented: Binding(
                get: { session.failedStart != nil && !isHidden },
                set: { if !$0 { session.dismissFailedStart() } }
            ),
            presenting: session.failedStart
        ) { failed in
            if let request = failed.request {
                Button("Retry") { retry(request, failed.preview) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { failed in
            Text(failed.failure.message)
        }
    }
}
