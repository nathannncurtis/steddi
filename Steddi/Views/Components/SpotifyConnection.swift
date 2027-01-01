import AuthenticationServices
import SwiftUI

extension SpotifyAccount {
    /// Shows Spotify's sign-in page over the app.
    func connect(with session: WebAuthenticationSession) async {
        await connect { url in
            do {
                return try await session.authenticate(
                    using: url, callback: .customScheme(SpotifyApp.callbackScheme),
                    preferredBrowserSession: nil, additionalHeaderFields: [:]
                )
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                return nil
            }
        }
    }
}

struct SpotifyLogo: View {
    var height: CGFloat = 24

    var body: some View {
        Image("SpotifyFullLogo")
            .resizable()
            .scaledToFit()
            .frame(height: height)
            .accessibilityLabel("Spotify")
    }
}

/// Spotify in Settings: connect, see that it is connected, and disconnect.
struct SpotifySettingsRows: View {
    var account: SpotifyAccount = .shared

    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var couldNotDisconnect = false
    @AppStorage("steddi.showNowPlayingBar") private var showsSongs = true
    @State private var asksToDisconnect = false

    var body: some View {
        HStack {
            SpotifyLogo()
            Spacer()
            Text(statusText)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)

        if let problem {
            Text(problem)
                .font(.subheadline)
                .foregroundStyle(SteddiTheme.warmRedText)
        }

        if account.status == .connected {
            Button("Disconnect Spotify", role: .destructive) { asksToDisconnect = true }
                .confirmationDialog(
                    "Disconnect Spotify?", isPresented: $asksToDisconnect, titleVisibility: .visible
                ) {
                    Button("Disconnect", role: .destructive) { couldNotDisconnect = !account.disconnect() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Your Spotify songs stop showing while you drive.")
                }
                .foregroundStyle(SteddiTheme.warmRedText)
        } else {
            Button(account.isConnecting ? "Connecting" : "Connect Spotify") {
                Task { await account.connect(with: webAuthenticationSession) }
            }
            .disabled(account.isConnecting)
        }
    }

    private var statusText: String {
        switch account.status {
        case .notConnected: return "Not connected"
        case .connected:
            guard showsSongs else { return "Connected, songs hidden" }
            return account.connectedUntil.map {
                "Connected until \($0.formatted(.dateTime.month(.wide).day()))"
            } ?? "Connected"
        case .accessLost: return "Connection ended"
        }
    }

    private var problem: String? {
        if account.status == .connected {
            return couldNotDisconnect ? "Spotify couldn't be disconnected. Try again." : nil
        }
        if let connectProblem = account.connectProblem { return connectProblem }
        return account.status == .accessLost ? "Connect again to see Spotify songs." : nil
    }
}
