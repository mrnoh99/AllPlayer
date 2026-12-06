import Foundation

// MARK: - AllPlayerRemote Control wire protocol
//
// This file defines the messages exchanged between an FWPlayer instance (the
// "player", which hosts a Bonjour `_allplayer._tcp` service) and an FWPlayerRemote
// controller app. It is intentionally self-contained and IDENTICAL in both the
// FWPlayer and FWPlayerRemote projects so the two sides stay in sync. If you
// change it here, copy the same change to the other repository.
//
// v2 pairing flow:
// 1. Player → Remote: `pairingRequired` (device name) immediately after TCP connect.
// 2. Remote → Player: `authenticate(pin:)` with the PIN shown on the player.
// 3. Player → Remote: `authResult` then `state` (PlaybackState) on success.
// 4. All other commands are rejected until step 3 succeeds.

/// Bonjour service type advertised by FWPlayer and browsed for by the remote.
let fwRemoteServiceType = "_allplayer._tcp"

/// A protocol version so the two sides can detect a mismatch.
let fwRemoteProtocolVersion = 14

/// The fixed id of the built-in Favorites playlist, so the remote can offer an
/// "Add to Favorites" action. Mirrors `PlaylistManager.favoritesID`.
let fwFavoritesPlaylistID = "FA000000-0000-0000-0000-000000000001"

/// The fixed id of the built-in Played playlist (every track played, oldest
/// first). Mirrors `PlaylistManager.playedID`; it can't be renamed or deleted.
let fwPlayedPlaylistID = "FA000000-0000-0000-0000-000000000002"

/// A track as exposed to the remote. A trimmed-down, transport-friendly mirror
/// of the player's internal `Track`.
struct RemoteTrack: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var artist: String?
    var album: String?
    /// Release year, e.g. "1986", if known.
    var year: String?
    /// Primary genre, e.g. "Jazz", if known (from the Apple Music Catalog).
    var genre: String?
    var duration: TimeInterval?
    /// Source + path the track came from, so the remote can "Locate File" it in
    /// the player's library. Optional for compatibility with older players.
    var sourceID: String?
    var path: String?
    /// Classical: composer and work from the file's tags. Optional for compatibility
    /// with older players (which don't send them).
    var composer: String?
    var work: String?

    /// Composer, work and performers on one line; nil when none is known. The work is
    /// left out when the title already says it.
    var artistLine: String? {
        var parts: [String] = []
        if let composer, !composer.isEmpty { parts.append(composer) }
        if let work, !work.isEmpty, !title.localizedCaseInsensitiveContains(work) { parts.append(work) }
        if let artist, !artist.isEmpty { parts.append(artist) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A full snapshot of the player's transport state, pushed to every connected
/// remote whenever anything changes.
struct PlaybackState: Codable, Hashable {
    var protocolVersion: Int = fwRemoteProtocolVersion
    var deviceName: String
    var isPlaying: Bool
    var isLoading: Bool
    var currentTime: TimeInterval
    var duration: TimeInterval
    var currentIndex: Int?
    var queue: [RemoteTrack]
    /// Recently played tracks, most recent first.
    var history: [RemoteTrack] = []
    var errorMessage: String?
    /// Current output format, e.g. "96 kHz · 24-bit · Stereo".
    var audioFormat: String?
    /// Whether shuffle is on.
    var isShuffled: Bool = false
    /// Repeat mode: 0 = off, 1 = all, 2 = one (mirrors `RepeatMode.rawValue`).
    var repeatMode: Int = 0
    /// Output volume, 0.0…1.0, so the remote can show and adjust the level.
    var volume: Double = 1.0
}

extension PlaybackState {
    /// Fields added after the first release take their defaults when an older player
    /// leaves them out, instead of failing the whole state.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? 0
        deviceName = try c.decode(String.self, forKey: .deviceName)
        isPlaying = try c.decode(Bool.self, forKey: .isPlaying)
        isLoading = try c.decode(Bool.self, forKey: .isLoading)
        currentTime = try c.decode(TimeInterval.self, forKey: .currentTime)
        duration = try c.decode(TimeInterval.self, forKey: .duration)
        currentIndex = try c.decodeIfPresent(Int.self, forKey: .currentIndex)
        queue = try c.decode([RemoteTrack].self, forKey: .queue)
        history = try c.decodeIfPresent([RemoteTrack].self, forKey: .history) ?? []
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        audioFormat = try c.decodeIfPresent(String.self, forKey: .audioFormat)
        isShuffled = try c.decodeIfPresent(Bool.self, forKey: .isShuffled) ?? false
        repeatMode = try c.decodeIfPresent(Int.self, forKey: .repeatMode) ?? 0
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
    }
}

/// Sent immediately after TCP connect; the remote must authenticate with the
/// PIN shown on the player before any other command is accepted.
struct PairingRequired: Codable, Hashable {
    var deviceName: String
}

/// Result of a PIN authentication attempt.
struct AuthResult: Codable, Hashable {
    var success: Bool
    var message: String?
}

/// A minimal description of a track the remote wants to enqueue. Carries exactly
/// the fields the player needs to rebuild an internal `Track` and resolve it back
/// to a playable file.
struct RemoteQueueTrack: Codable, Hashable {
    var sourceID: String
    var path: String
    var title: String
}

/// A browsable file location on the player (its on-device folder, an added
/// folder, or an SMB share).
struct RemoteSource: Codable, Hashable, Identifiable {
    var id: String
    var displayName: String
    var symbolName: String
}

/// A playlist on the player, with its full ordered track list so the remote can
/// queue it directly.
struct RemotePlaylist: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var tracks: [RemoteQueueTrack]
}

/// The player's library: the sources you can browse and the playlists you can
/// queue. Sent in response to `requestLibrary`.
struct RemoteLibrary: Codable, Hashable {
    var sources: [RemoteSource]
    var playlists: [RemotePlaylist]
}

/// A single entry inside a browsed folder.
struct RemoteFileItem: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case directory, audio }
    var path: String
    var name: String
    var kind: Kind
    var size: Int64?

    var id: String { path }
}

/// The contents of one folder within a source. Sent in response to `browse`.
struct RemoteListing: Codable, Hashable {
    var sourceID: String
    var path: String
    var items: [RemoteFileItem]
    var error: String?
}

/// One source's matches in a library search.
struct RemoteSearchGroup: Codable, Hashable, Identifiable {
    var sourceID: String
    var sourceName: String
    var items: [RemoteFileItem]

    var id: String { sourceID }
}

/// The answer to a `search` command: folders and files whose names match, per source. `query`
/// echoes what was asked so the remote can tell a late answer from the current one.
struct RemoteSearchResults: Codable, Hashable {
    var query: String
    var groups: [RemoteSearchGroup]
}

/// A command sent from the remote to the player.
enum RemoteCommand: Codable, Hashable {
    /// Must be sent first with the PIN shown on the player screen.
    case authenticate(pin: String)
    // Transport.
    case requestState
    case togglePlayPause
    case play
    case pause
    case next
    case previous
    case seek(time: TimeInterval)
    case playIndex(index: Int)
    case stop
    /// Give up on a track that is still loading (e.g. the music server can't be reached),
    /// keeping the queue and the selected track.
    case cancelLoading
    /// The remote opened its Now Playing screen: bring the player's Now Playing screen up too.
    case showNowPlaying
    /// Find folders and files by name across every source; answered with `searchResults`.
    case search(query: String)
    /// Ask for small covers of these files (list rows); answered with `thumbnails`. Files with no
    /// readable cover (e.g. on a network share) are simply left out of the answer.
    case requestThumbnails(tracks: [RemoteQueueTrack])
    /// Toggle shuffle on/off.
    case toggleShuffle
    /// Cycle repeat: off → all → one → off.
    case cycleRepeat
    /// Set the output volume, 0.0…1.0.
    case setVolume(volume: Double)
    // Library browsing & queue construction.
    case requestLibrary
    case browse(sourceID: String, path: String)
    /// Replace the queue with `tracks` and start playing at `startAt`.
    case setQueue(tracks: [RemoteQueueTrack], startAt: Int, playlistID: String? = nil)
    /// Append `tracks` to the end of the current queue.
    case enqueue(tracks: [RemoteQueueTrack])
    /// Insert `tracks` right after the current track so they play next.
    case playNext(tracks: [RemoteQueueTrack])
    /// Remove tracks at the given zero-based indices from the current queue.
    case removeFromQueue(at: [Int])
    /// Remove every track from the queue.
    case clearQueue
    /// Move the tracks at `from` (zero-based) to before index `to`.
    case moveQueue(from: [Int], to: Int)
    /// Play every audio file under a folder, optionally including subfolders.
    /// `placement` decides what happens to the current queue: nil replaces it (old remotes), "now" puts the folder
    /// at the front and pushes the current track and the rest after it, "next" inserts after the current track,
    /// "later" appends. The queue is never cleared except by an explicit clear.
    case playFolder(sourceID: String, path: String, recursive: Bool, placement: String? = nil)
    /// Create a new playlist named `name` (empty names become "New Playlist"),
    /// optionally seeded with `tracks`.
    case createPlaylist(name: String, tracks: [RemoteQueueTrack])
    /// Rename a playlist (the built-in Favorites playlist is left alone).
    case renamePlaylist(playlistID: String, name: String)
    /// Delete a playlist (the built-in Favorites playlist can't be deleted).
    case deletePlaylist(playlistID: String)
    /// Remove every track from a playlist (the playlist itself stays).
    case clearPlaylist(playlistID: String)
    /// Append `tracks` to the playlist with the given id.
    case addToPlaylist(playlistID: String, tracks: [RemoteQueueTrack])
    /// Move the playlist entries at `from` (zero-based) to before index `to`.
    case movePlaylistEntry(playlistID: String, from: [Int], to: Int)
    /// Remove the playlist entries at the given zero-based indices.
    case removePlaylistEntry(playlistID: String, at: [Int])
    /// Toggle a track's membership in the built-in Favorites playlist.
    case toggleFavorite(track: RemoteQueueTrack)
    /// Replace the "play next, after the current queue" list. When the playing engine's queue finishes,
    /// the first run starts on its engine (files or Apple Music), then the next run, and so on. Empty clears it.
    case setChain(runs: [RemoteChainRun])
    // The player owns the "after the current queue" list (the remote only shows it and sends these edits). Every change is
    // broadcast back as `RemoteMessage.chain`. `placement` is "next" (right after the current track) or "later" (the very end).
    case chainAdd(items: [RemoteChainItem], placement: String)
    /// Play these now: they go to the front, the current track and the rest of its queue are pushed behind them.
    case chainPlayNow(items: [RemoteChainItem])
    case chainRemove(ids: [String])
    /// Move one item so it ends up at `toIndex` in the list.
    case chainMove(id: String, toIndex: Int)
    case chainClear
    /// Play a listed item now (`fromHere`: and the items after it of the same engine; earlier ones are dropped).
    case chainPlay(id: String, fromHere: Bool)
}

/// One entry of the player-owned list: exactly one of `file` / `music` is set. `id` is assigned by the player.
struct RemoteChainItem: Codable, Hashable, Identifiable {
    var id: String = ""
    var file: RemoteQueueTrack? = nil
    var music: RemoteChainMusic? = nil
}

/// One Apple Music song inside a chain run.
struct RemoteChainMusic: Codable, Hashable {
    var id: String
    var title: String
    var artist: String? = nil
    var storeID: String? = nil
}

/// A run of consecutive songs for one engine: exactly one of `files` / `music` is set.
struct RemoteChainRun: Codable, Hashable {
    var files: [RemoteQueueTrack]? = nil
    var music: [RemoteChainMusic]? = nil
}

/// Album artwork for one track, sent player → remote (separately from the
/// frequent state push so the image isn't re-sent on every update). The JPEG is
/// Base64-encoded and downscaled.
struct RemoteArtwork: Codable, Hashable {
    var trackID: String
    var jpegBase64: String
}

/// A small cover for one file in a list (not necessarily the playing track). `trackID` is
/// `sourceID::path`, the same id the remote derives from a queue track.
struct RemoteThumbnail: Codable, Hashable {
    var trackID: String
    var jpegBase64: String
}

/// Rich details for the current track (Apple Music Catalog metadata resolved by
/// the player via MusicKit, plus any lyrics embedded in the file). Sent player →
/// remote separately from the frequent state push (like artwork) and shown in
/// the remote's collapsible details section. All fields optional for forward
/// compatibility.
struct RemoteCatalogInfo: Codable, Hashable {
    var trackID: String
    var albumTitle: String?
    var artistName: String?
    var genre: String?
    var year: String?
    /// Localized release date, pre-formatted by the player.
    var releaseDate: String?
    var trackCount: Int?
    var recordLabel: String?
    var contentRating: String?
    var editorialNotes: String?
    var copyright: String?
    var lyrics: String?
    /// Where the metadata came from: "Apple Music", "iTunes", or "file tags".
    var source: String?
    /// The lyrics line by line with start times, when known, so the remote can follow
    /// playback. Optional: older players don't send it and older remotes ignore it.
    var syncedLyrics: [RemoteLyricLine]?
}

/// One line of time-synced lyrics: `text` starts `time` seconds into the track.
struct RemoteLyricLine: Codable, Hashable {
    var time: TimeInterval
    var text: String
}

extension Array where Element == RemoteLyricLine {
    /// The line being sung at `time`: the last one starting at or before it.
    func lineIndex(at time: TimeInterval) -> Int? {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }
}

/// The envelope exchanged over the wire. Commands flow remote → player; state,
/// library, folder listings, and artwork flow player → remote.
enum RemoteMessage: Codable {
    case command(RemoteCommand)
    case pairingRequired(PairingRequired)
    case authResult(AuthResult)
    case state(PlaybackState)
    case library(RemoteLibrary)
    case listing(RemoteListing)
    case artwork(RemoteArtwork)
    case catalogInfo(RemoteCatalogInfo)
    case searchResults(RemoteSearchResults)
    case thumbnails([RemoteThumbnail])
    /// The player-owned "play after the current queue" list, sent whenever it changes (and on connect).
    case chain([RemoteChainItem])
}
