import MediaPlayer
import SwiftUI

/// Apple Music in Settings: ask once, then say how it stands.
struct AppleMusicSettingsRow: View {
    var service: NowPlayingService = .shared

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch AppleMusicStep(service.musicStatus) {
            case .ask:
                Button("Show Apple Music songs") {
                    Task { await service.askForMusic() }
                }
                .disabled(NavigationStateManager.shared.isNavigating)
            case .done:
                LabeledContent("Apple Music songs", value: "On")
            case .openSettings:
                Button("Turn on Apple Music in iPhone Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
        .onAppear { service.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { service.refresh() }
        }
    }
}

/// What the driver can do about Apple Music's songs.
enum AppleMusicStep: Equatable {
    case ask, done, openSettings

    init(_ status: MPMediaLibraryAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .ask
        case .authorized: self = .done
        default: self = .openSettings
        }
    }
}
