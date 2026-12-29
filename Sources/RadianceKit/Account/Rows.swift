import Foundation

/**
 * A liked song as the account keeps it (radiance-music #1757; the admin's music_likes): when it was last liked and last
 * unliked, in ms of the server's time. The later one says whether it's liked now.
 */
public struct LikeRow: Equatable, Sendable {
    public var key: String
    /** The song's details, as JSON: one from a newer app, that this one can't read, is kept and passed on whole. */
    public var track: JSON
    public var likedAt: Int64
    public var goneAt: Int64?

    public init(key: String, track: JSON, likedAt: Int64, goneAt: Int64? = nil) {
        self.key = key
        self.track = track
        self.likedAt = likedAt
        self.goneAt = goneAt
    }

    public var isLiked: Bool { goneAt.map { likedAt > $0 } ?? true }

    /** The same rule as the server's: each time at its latest, the details from the newer like. */
    public static func merge(_ here: LikeRow?, _ there: LikeRow) -> LikeRow {
        guard let here else { return there }
        return LikeRow(key: here.key, track: there.likedAt > here.likedAt ? there.track : here.track,
                       likedAt: max(here.likedAt, there.likedAt), goneAt: later(here.goneAt, there.goneAt))
    }

    var json: JSON {
        ["key": .string(key), "track": track, "liked_at_ms": .number(Double(likedAt)), "gone_at_ms": goneAt.map { .number(Double($0)) } ?? .null]
    }

    static func from(_ o: JSON) -> LikeRow? {
        guard let key = o["key"]?.string, !key.isEmpty, let at = o["liked_at_ms"]?.int64 else { return nil }
        return LikeRow(key: key, track: o["track"] ?? .null, likedAt: at, goneAt: o["gone_at_ms"]?.int64)
    }
}

/** A song in a playlist: its key and details as they came, and the song itself when this app can read it. */
public struct PlaylistSong: Equatable, Sendable {
    public let key: String
    public let json: JSON
    public let track: Track?

    public init(key: String, json: JSON) {
        self.key = key
        self.json = json
        track = Track.from(json: json)
    }

    /** [t] as a playlist keeps it: without its place on this iPhone. */
    public init(_ t: Track) {
        self.init(key: t.key, json: Wired.details(t.json))
    }
}

/** A playlist as the account keeps it (the admin's music_playlists): its name and whole song list are one value. */
public struct PlaylistRow: Equatable, Sendable, Identifiable {
    /** Made on the device that made the playlist (a UUID, small letters). */
    public let uid: String
    public var name: String
    public var songs: [PlaylistSong]
    public var changedAt: Int64
    public var goneAt: Int64?

    public init(uid: String, name: String, songs: [PlaylistSong], changedAt: Int64, goneAt: Int64? = nil) {
        self.uid = uid.lowercased()
        self.name = name
        self.songs = songs
        self.changedAt = changedAt
        self.goneAt = goneAt
    }

    public var id: String { uid }
    public var isHere: Bool { goneAt.map { changedAt > $0 } ?? true }
    /** Its songs this app can show and play. */
    public var tracks: [Track] { songs.compactMap(\.track) }

    /** The same name and songs, as far as the account can keep them (their details may be cut to fit there). */
    func says(_ other: PlaylistRow) -> Bool {
        name == other.name && songs.map(\.key).filter(Wired.takes) == other.songs.map(\.key).filter(Wired.takes)
    }

    /** The same rule as the server's: the newer change's name and songs; once deleted, gone unless changed after. */
    public static func merge(_ here: PlaylistRow?, _ there: PlaylistRow) -> PlaylistRow {
        guard let here else { return there }
        var out = there.changedAt > here.changedAt ? there : here
        out.goneAt = later(here.goneAt, there.goneAt)
        return out
    }

    var json: JSON {
        ["uid": .string(uid), "name": .string(name), "songs": .array(songs.map { ["key": .string($0.key), "track": $0.json] }),
         "changed_at_ms": .number(Double(changedAt)), "gone_at_ms": goneAt.map { .number(Double($0)) } ?? .null]
    }

    static func from(_ o: JSON) -> PlaylistRow? {
        guard let uid = o["uid"]?.string, !uid.isEmpty, let at = o["changed_at_ms"]?.int64 else { return nil }
        let songs = (o["songs"]?.array ?? []).compactMap { s in s["key"]?.string.map { PlaylistSong(key: $0, json: s["track"] ?? .null) } }
        return PlaylistRow(uid: uid, name: o["name"]?.string ?? "", songs: songs, changedAt: at, goneAt: o["gone_at_ms"]?.int64)
    }
}

func later(_ a: Int64?, _ b: Int64?) -> Int64? {
    guard let a else { return b }
    return b.map { max(a, $0) } ?? a
}

/** What of a song goes to the account, and how big the server will say it is. */
public enum Wired {
    /** The most a song's details may take there (LibraryChangesDTO), and the longest key it keeps. */
    static let mostTrack = 2048
    static let mostKey = 700

    /** Whether the account can keep a song with this key. */
    static func takes(_ key: String) -> Bool { key.unicodeScalars.count <= mostKey }

    /** A song's details without what only means something on this iPhone (its file), nor empty places. */
    static func details(_ track: JSON) -> JSON {
        guard case .object(let o) = track else { return track }
        return .object(o.filter { $0.key != "file" && !$0.value.isNull })
    }

    /** Cut to fit: its genres go first, then its cover's address and album (looked up again), then long names. */
    static func fit(_ track: JSON, most: Int = mostTrack) -> JSON {
        guard case .object(var o) = details(track) else { return track }
        for k in ["genres", "art", "album"] {
            if size(.object(o)) <= most { return .object(o) }
            o[k] = nil
        }
        if size(.object(o)) > most {
            for k in ["title", "artist"] { if let s = o[k]?.string { o[k] = .string(short(s, 80)) } }
        }
        return .object(o)
    }

    /**
     * How many bytes PHP's json_encode writes for [v], which is what the server counts: a letter outside ASCII is
     * \uXXXX (6, or 12 for an emoji), and a slash is \/.
     */
    static func size(_ v: JSON) -> Int {
        switch v {
        case .object(let o): return 2 + max(o.count - 1, 0) + o.reduce(0) { $0 + size(.string($1.key)) + 1 + size($1.value) }
        case .array(let a): return 2 + max(a.count - 1, 0) + a.reduce(0) { $0 + size($1) }
        case .string(let s):
            return 2 + s.utf16.reduce(0) { n, u in
                switch u {
                case 0x22, 0x2F, 0x5C, 0x08, 0x09, 0x0A, 0x0C, 0x0D: return n + 2
                case 0x20..<0x7F, 0x7F: return n + 1
                default: return n + 6
                }
            }
        default: return v.data().count
        }
    }

    /** The first [most] letters as the server counts them. */
    static func short(_ s: String, _ most: Int) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.prefix(most)))
    }
}
