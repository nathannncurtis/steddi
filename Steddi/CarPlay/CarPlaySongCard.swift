import SwiftUI
import UIKit

/// Where the song card goes: in CarPlay's own column, between the turn card and the arrival card.
///
/// CarPlay does not say where its cards are. The safe area begins right of them, and the heights here are
/// the tallest each one gets.
enum SongCardLayout {
    struct Room: Equatable {
        /// False while CarPlay shows something else in the column, or no drive.
        var isFree = false
        /// The turn card is taller while it also shows the turn after next.
        var hasFollowOnTurn = false
    }

    struct Placement: Equatable {
        var frame: CGRect
        var showsArtwork: Bool
    }

    static let height: CGFloat = 56
    static let gap: CGFloat = 5
    static let turnCard: CGFloat = 104
    static let followOnTurn: CGFloat = 26
    static let arrivalCard: CGFloat = 61
    static let sidebar: CGFloat = 53
    static let edge: CGFloat = 4
    static let widest: CGFloat = 220
    static let narrowestWithArtwork: CGFloat = 190
    static let narrowest: CGFloat = 150

    /// Nil when the card would touch one of CarPlay's own.
    static func placement(in bounds: CGRect, safeArea: UIEdgeInsets, room: Room) -> Placement? {
        guard room.isFree else { return nil }
        // The sidebar is on the driver's side, so it can be on the right.
        let left = safeArea.right >= 40 ? edge : sidebar
        let right = safeArea.left - 2
        let width = min(widest, right - left)
        guard width >= narrowest else { return nil }

        let turnCardEnd = bounds.minY + safeArea.top + turnCard + (room.hasFollowOnTurn ? followOnTurn : 0)
        let bottom = bounds.maxY - safeArea.bottom - arrivalCard - gap
        guard bottom - height >= turnCardEnd + gap else { return nil }
        return Placement(
            frame: CGRect(x: bounds.minX + left, y: bottom - height, width: width, height: height),
            showsArtwork: width >= narrowestWithArtwork
        )
    }
}

/// What the driver hears, with nothing to tap. Dark day and night, like the turn card above it.
struct CarPlaySongCard: View {
    let songs: SongCardService
    var showsArtwork = true

    private let text = ThemePalette.dark

    var body: some View {
        if let song = songs.song {
            HStack(spacing: 0) {
                if showsArtwork {
                    artwork(song)
                        .padding(.trailing, 8)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(song.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(text.textPrimary.color)
                        .minimumScaleFactor(0.85)
                    if !song.artist.isEmpty {
                        Text(song.artist)
                            .font(.system(size: 12))
                            .foregroundStyle(text.textSecondary.color)
                            .minimumScaleFactor(0.9)
                    }
                    if song.duration > 0 {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            bar(song.progress(at: Date()) ?? 0)
                        }
                        .padding(.top, 4)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                if song.source == .spotify {
                    // Spotify asks for its mark beside its song names, with half its height kept clear.
                    Image("SpotifyIconWhite")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 21)
                        .padding(.leading, 11)
                        .padding(.trailing, 3)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CarPlayScreen.cardColor.color, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium))
            .dynamicTypeSize(.large)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func artwork(_ song: CardSong) -> some View {
        Group {
            if let image = song.artwork {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(text.textMuted.color)
            }
        }
        .frame(width: 40, height: 40)
    }

    private func bar(_ progress: Double) -> some View {
        GeometryReader { space in
            Capsule()
                .fill(.white.opacity(0.25))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.white.opacity(0.9))
                        .frame(width: space.size.width * progress)
                }
                .clipShape(Capsule())
        }
        .frame(height: 3)
    }
}

/// Holds the card on the car's map and gives it a place, or none.
@MainActor
final class CarPlaySongCardSlot {
    let view: UIView
    private let songs: SongCardService
    private let host: UIHostingController<CarPlaySongCard>
    private var isDriving = false
    private var hasRoom = false

    init(songs: SongCardService, in parent: UIViewController) {
        let host = UIHostingController(rootView: CarPlaySongCard(songs: songs))
        host.safeAreaRegions = []
        self.songs = songs
        self.host = host
        view = host.view
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.isHidden = true
        parent.addChild(host)
        parent.view.addSubview(view)
        host.didMove(toParent: parent)
    }

    func start(isOnScreen: @escaping @MainActor () -> Bool) {
        isDriving = true
        view.isHidden = !hasRoom
        songs.start(isOnScreen: isOnScreen)
    }

    func stop() {
        isDriving = false
        view.isHidden = true
        songs.stop()
    }

    private static func noRoom(_ size: CGSize, safeArea: UIEdgeInsets) -> String {
        let numbers = [size.width, size.height, safeArea.left, safeArea.top].map { "\(Int($0))" }
        return "The car's screen had no room for the song (\(numbers.joined(separator: ", ")))."
    }

    func layout(in container: UIView, room: SongCardLayout.Room) {
        let placement = SongCardLayout.placement(
            in: container.bounds, safeArea: container.safeAreaInsets, room: room
        )
        hasRoom = placement != nil
        view.isHidden = !(isDriving && hasRoom)
        if isDriving, room.isFree {
            songs.noteCarRoom(hasRoom ? nil : Self.noRoom(container.bounds.size, safeArea: container.safeAreaInsets))
        }
        guard let placement else { return }
        if view.frame != placement.frame { view.frame = placement.frame }
        if host.rootView.showsArtwork != placement.showsArtwork {
            host.rootView = CarPlaySongCard(songs: songs, showsArtwork: placement.showsArtwork)
        }
    }
}
