import AuthenticationServices
import SwiftUI

/// Spotify ends every connection after half a year. The parked phone asks once to connect again.
struct SpotifyReconnectQuestion: ViewModifier {
    static let askedKey = "steddi.askedSpotifyReconnect"

    /// Something else is on screen, or the car moves.
    let isBlocked: @MainActor () -> Bool
    var account: SpotifyAccount = .shared
    var songs: SongCardService = .shared

    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @AppStorage(SpotifyReconnectQuestion.askedKey) private var hasAsked = false
    @State private var isAsking = false

    static func isDue(gap: SongGap?, status: SpotifyAccount.Status, hasAsked: Bool) -> Bool {
        gap == .spotifyEnded && status == .accessLost && !hasAsked
    }

    func body(content: Content) -> some View {
        content
            .task(id: Self.isDue(gap: songs.lastGap, status: account.status, hasAsked: hasAsked)) {
                while !Task.isCancelled, Self.isDue(gap: songs.lastGap, status: account.status, hasAsked: hasAsked) {
                    // Coming off a drive, the arrival page needs a moment to appear first.
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    if !isBlocked() {
                        isAsking = true
                        hasAsked = true
                    }
                }
            }
            .onChange(of: account.status) { _, status in
                if status == .connected { hasAsked = false }
            }
            .alert("Spotify disconnected", isPresented: $isAsking) {
                Button("Connect Again") { Task { await account.connect(with: webAuthenticationSession) } }
                Button("Not Now", role: .cancel) {}
            } message: {
                Text("Connect again to see your songs while you drive.")
            }
    }
}
