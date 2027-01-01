import UIKit
import Observation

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
    /// Measured on a car's screen: where CarPlay's cards end on any screen at least this wide.
    static let wideScreen: CGFloat = 640
    static let wideColumn: CGFloat = 275

    static func hasSidebarOnRight(in bounds: CGRect, safeArea: UIEdgeInsets) -> Bool {
        guard safeArea.right >= 40 else { return false }
        return bounds.width < wideScreen || (sidebar + narrowest..<wideColumn - 20).contains(safeArea.left)
    }

    /// Where CarPlay's cards end. Some cars leave them out of the safe area.
    static func columnEnd(in bounds: CGRect, safeArea: UIEdgeInsets) -> CGFloat {
        bounds.width >= wideScreen && safeArea.left < sidebar + narrowest ? wideColumn : safeArea.left
    }

    /// Nil when the card would touch one of CarPlay's own.
    static func placement(in bounds: CGRect, safeArea: UIEdgeInsets, room: Room) -> Placement? {
        guard room.isFree else { return nil }
        // The sidebar is on the driver's side, so it can be on the right.
        let left = hasSidebarOnRight(in: bounds, safeArea: safeArea) ? edge : sidebar
        let right = columnEnd(in: bounds, safeArea: safeArea) - 2
        let width = min(widest, right - left)
        guard width >= narrowest else { return nil }

        // The bar with the End button counts in the safe area but does not push the cards down on a wide screen.
        let top = bounds.width >= wideScreen && bounds.height >= 280 ? min(safeArea.top, 12) : safeArea.top
        let turnCardEnd = bounds.minY + top + turnCard + (room.hasFollowOnTurn ? followOnTurn : 0)
        let bottom = bounds.maxY - safeArea.bottom - arrivalCard - gap
        guard bottom - height >= turnCardEnd + gap else { return nil }
        return Placement(
            frame: CGRect(x: bounds.minX + left, y: bottom - height, width: width, height: height),
            showsArtwork: width >= narrowestWithArtwork
        )
    }
}

/// What the driver hears, with nothing to tap. Dark day and night, like the turn card above it.
/// Plain UIKit, because SwiftUI may not redraw inside the car's window.
final class CarPlaySongCardView: UIView {
    /// Hidden while there is no song, so no empty card shows.
    let card = UIView()
    let title = UILabel()
    let artist = UILabel()
    let artwork = UIImageView()
    let bar = CarPlaySongBar()
    /// Spotify asks for its mark beside its song names, with half its height kept clear.
    let spotifyMark = UIImageView(image: UIImage(named: "SpotifyIconWhite"))

    private static let padding: CGFloat = 8
    private static let artworkSize: CGFloat = 40
    private static let markHeight: CGFloat = 21
    private static let barHeight: CGFloat = 3
    private static let barGap: CGFloat = 4

    private var cover: UIImage?

    var showsArtwork = true {
        didSet {
            guard showsArtwork != oldValue else { return }
            artwork.isHidden = !showsArtwork
            setNeedsLayout()
        }
    }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let colors = ThemePalette.dark

        card.backgroundColor = CarPlayScreen.cardColor.uiColor
        card.layer.cornerRadius = SteddiTheme.radiusMedium
        card.layer.cornerCurve = .continuous
        card.isHidden = true
        addSubview(card)

        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = colors.textPrimary.uiColor
        title.adjustsFontSizeToFitWidth = true
        title.minimumScaleFactor = 0.85
        artist.font = .systemFont(ofSize: 12)
        artist.textColor = colors.textSecondary.uiColor
        artist.adjustsFontSizeToFitWidth = true
        artist.minimumScaleFactor = 0.9

        artwork.tintColor = colors.textMuted.uiColor
        artwork.layer.cornerRadius = 4
        artwork.clipsToBounds = true
        showCover(nil)
        spotifyMark.contentMode = .scaleAspectFit

        for part: UIView in [artwork, title, artist, bar, spotifyMark] { card.addSubview(part) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ song: CardSong?, at now: Date) {
        guard let song else {
            card.isHidden = true
            return
        }
        card.isHidden = false
        if title.text != song.title { title.text = song.title }
        if artist.text != song.artist { artist.text = song.artist }
        if cover !== song.artwork { showCover(song.artwork) }
        let progress = song.progress(at: now)
        bar.isHidden = progress == nil
        bar.progress = progress ?? 0
        spotifyMark.isHidden = song.source != .spotify
        setNeedsLayout()
    }

    private func showCover(_ image: UIImage?) {
        cover = image
        artwork.contentMode = image == nil ? .center : .scaleAspectFit
        artwork.image = image ?? UIImage(
            systemName: "music.note", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        card.frame = bounds
        let space = card.bounds.insetBy(dx: Self.padding, dy: Self.padding)
        var left = space.minX
        var right = space.maxX
        if showsArtwork {
            artwork.frame = CGRect(
                x: left, y: space.midY - Self.artworkSize / 2, width: Self.artworkSize, height: Self.artworkSize
            )
            left = artwork.frame.maxX + 8
        }
        if !spotifyMark.isHidden, let size = spotifyMark.image?.size, size.height > 0 {
            let width = Self.markHeight * size.width / size.height
            spotifyMark.frame = CGRect(
                x: right - 3 - width, y: space.midY - Self.markHeight / 2, width: width, height: Self.markHeight
            )
            right = spotifyMark.frame.minX - 11
        }

        let width = max(0, right - left)
        let titleHeight = title.font.lineHeight.rounded(.up)
        let artistHeight = artist.text?.isEmpty == false ? artist.font.lineHeight.rounded(.up) : 0
        let barRoom = bar.isHidden ? 0 : Self.barGap + Self.barHeight
        var top = space.midY - (titleHeight + artistHeight + barRoom) / 2
        title.frame = CGRect(x: left, y: top, width: width, height: titleHeight)
        top += titleHeight
        artist.frame = CGRect(x: left, y: top, width: width, height: artistHeight)
        top += artistHeight + Self.barGap
        bar.frame = CGRect(x: left, y: top, width: width, height: Self.barHeight)
    }
}

final class CarPlaySongBar: UIView {
    let fill = UIView()

    var progress = 0.0 {
        didSet { if progress != oldValue { setNeedsLayout() } }
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = .white.withAlphaComponent(0.25)
        fill.backgroundColor = .white.withAlphaComponent(0.9)
        clipsToBounds = true
        addSubview(fill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * min(1, max(0, progress)), height: bounds.height)
    }
}

/// Holds the card on the car's map and gives it a place, or none.
@MainActor
final class CarPlaySongCardSlot {
    static let fade: TimeInterval = 0.25

    let view = CarPlaySongCardView()
    private let songs: SongCardService
    private let now: () -> Date
    private var isDriving = false
    private var hasRoom = false
    private var ticking: Task<Void, Never>?
    /// Changes with every start and stop, so an older watch ends.
    private var watch = 0

    init(songs: SongCardService, in parent: UIView, now: @escaping () -> Date = { Date() }) {
        self.songs = songs
        self.now = now
        view.isHidden = true
        view.alpha = 0
        parent.addSubview(view)
    }

    deinit { ticking?.cancel() }

    func start(isOnScreen: @escaping @MainActor () -> Bool) {
        isDriving = true
        view.isHidden = false
        songs.start(isOnScreen: isOnScreen)
        watch += 1
        observe(watch)
        ticking?.cancel()
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if isOnScreen() { self.refresh() }
            }
        }
    }

    func stop() {
        isDriving = false
        watch += 1
        ticking?.cancel()
        ticking = nil
        view.isHidden = true
        songs.stop()
    }

    private func observe(_ id: Int) {
        guard id == watch, isDriving else { return }
        withObservationTracking {
            refresh()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe(id) }
        }
    }

    func refresh() { view.show(songs.song, at: now()) }

    private static func noRoom(_ size: CGSize, safeArea: UIEdgeInsets) -> String {
        let numbers = [size.width, size.height, safeArea.left, safeArea.top].map { "\(Int($0))" }
        return "The car's screen had no room for the song (\(numbers.joined(separator: ", ")))."
    }

    func layout(in container: UIView, room: SongCardLayout.Room) {
        let placement = SongCardLayout.placement(
            in: container.bounds, safeArea: container.safeAreaInsets, room: room
        )
        if isDriving, room.isFree {
            songs.noteCarRoom(
                placement == nil ? Self.noRoom(container.bounds.size, safeArea: container.safeAreaInsets) : nil
            )
        }
        if let placement {
            if view.frame != placement.frame { view.frame = placement.frame }
            view.showsArtwork = placement.showsArtwork
        }
        setRoom(placement != nil)
    }

    private func setRoom(_ has: Bool) {
        guard has != hasRoom else { return }
        hasRoom = has
        UIView.animate(withDuration: Self.fade, delay: 0, options: .beginFromCurrentState) {
            self.view.alpha = has ? 1 : 0
        }
    }
}
