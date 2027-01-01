import Foundation

/// Why a drive with sound showed no song.
enum SongGap: String, CaseIterable {
    /// An app that shares no songs, with Spotify connected or not offered.
    case otherApp
    /// The same, while Spotify is not connected and could be what played.
    case spotifyNotConnected
    case musicNotAllowed
    case spotifyEnded
    case spotifyRefused
    case otherDevice
    case noAnswer
    case noRoom

    var text: String {
        switch self {
        case .otherApp:
            return "The sound on your last drive came from an app that doesn't share its songs. Apple Music and Spotify do."
        case .spotifyNotConnected:
            return "The sound on your last drive came from an app that doesn't share its songs. Apple Music does, and Spotify once you connect it."
        case .musicNotAllowed:
            return "If Apple Music played on your last drive, Steddi needs your permission to show its songs."
        case .spotifyEnded:
            return "Spotify was disconnected on your last drive. Connect it again to see its songs."
        case .spotifyRefused:
            return "Spotify didn't share this account's songs on your last drive."
        case .otherDevice:
            return "On your last drive, Spotify was playing on another device, not on this iPhone."
        case .noAnswer:
            return "Spotify couldn't be reached for most of your last drive."
        case .noRoom:
            return "Your car's screen had no room for the song on your last drive."
        }
    }
}

/// Counts the seconds of one drive with sound, with and without a song on screen.
struct SongTally {
    private var heard = 0
    private var shown = 0
    private var gaps: [SongGap: Int] = [:]

    mutating func showed() {
        heard += 1
        shown += 1
    }

    mutating func missed(_ gap: SongGap?) {
        heard += 1
        if let gap { gaps[gap, default: 0] += 1 }
    }

    /// What lasted longest, or nil when a song showed for at least half the time sound was heard.
    var verdict: SongGap? {
        guard heard > 0, shown * 2 < heard else { return nil }
        return SongGap.allCases.filter { gaps[$0] != nil }.max { gaps[$0, default: 0] < gaps[$1, default: 0] }
    }
}
