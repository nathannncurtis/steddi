import SwiftUI

/// Says why a drive did not start, whoever asked for it.
struct FailedStartAlert: ViewModifier {
    @Environment(DriveSession.self) private var session
    /// While true the failure is kept for later, not dismissed.
    var isHidden: @MainActor () -> Bool = { false }
    var retry: (DriveStartRequest, DrivePreviewPolicy) -> Void = { _, _ in }

    func body(content: Content) -> some View {
        content.alert(
            "Couldn’t Start Navigation",
            isPresented: Binding(
                get: { session.failedStart != nil },
                set: { if !$0 { session.dismissFailedStart() } }
            ).waiting(while: isHidden),
            presenting: session.failedStart
        ) { failed in
            switch failed.failure.remedy(cause: .current()) {
            case .settings:
                Button("Open Settings") {
                    session.leaveForSettings(failed)
                    guard let settings = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(settings)
                }
                Button("Cancel", role: .cancel) {}
            case .retry:
                if let request = failed.request {
                    Button("Try Again") { retry(request, failed.preview) }
                    Button("Cancel", role: .cancel) {}
                } else {
                    Button("OK", role: .cancel) {}
                }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: { failed in
            Text(failed.failure.phoneMessage)
        }
    }
}
