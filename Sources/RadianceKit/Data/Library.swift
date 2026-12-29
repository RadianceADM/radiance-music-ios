import Foundation
import Observation

/**
 * What's yours on this iPhone (Android's data/Library.kt): Liked Songs (always A to Z), the songs played (newest
 * first) and where you left off. Kept as small JSON files, the same as Android's; the songs themselves are in
 * Documents/Radiance Music. When each song was liked or unliked is kept beside them (likes.json), for your account
 * (LibrarySync): the later of the two wins, on every device.
 */
@MainActor
@Observable
public final class Library {
    @ObservationIgnored let dir: URL

    public private(set) var liked: [Track]
    public private(set) var history: [Track]
    /**
     * Saved songs you unliked (their files, which stay in Documents/Radiance Music): the songs saved on the phone
     * come back by themselves (Found), but not these.
     */
    @ObservationIgnored private var unliked: Set<String>

    /** When a song was liked and unliked (the server's time), and whether the account knows. */
    struct Mark: Equatable {
        var likedAt: Int64
        var goneAt: Int64?
        var sent = false
        /** The song's details while it isn't in [liked] (unliked, or one this app can't read). */
        var track: JSON?
        var isLiked: Bool { goneAt.map { likedAt > $0 } ?? true }
    }

    private var marks: [String: Mark] = [:]
    /** Songs were missing from the list at the start: the account is asked for everything again. */
    @ObservationIgnored private(set) var lostSome = false
    /** A song was liked or unliked here (the sync sends it). */
    @ObservationIgnored public var onChange: () -> Void = {}
    /** Now, in the server's time (LibrarySync keeps the difference). */
    @ObservationIgnored public var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    /** [savedAt]: when a song liked before likes had times was saved here (its file's date), if that's known. */
    public init(dir: URL, savedAt: (Track) -> Int64? = { _ in nil }) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        liked = Library.sortedByTitle(Library.load(dir, "liked.json"))
        history = Library.load(dir, "history.json")
        let u = (try? Data(contentsOf: dir.appendingPathComponent("unliked.json"))).flatMap { JSON.parse($0)?.array } ?? []
        unliked = Set(u.compactMap { $0.string })
        readMarks(savedAt)
    }

    private func readMarks(_ savedAt: (Track) -> Int64?) {
        let o = (try? Data(contentsOf: dir.appendingPathComponent("likes.json"))).flatMap { JSON.parse($0)?.object } ?? [:]
        let before = o.compactMapValues { m -> Mark? in
            guard let at = m["liked"]?.int64 else { return nil }
            return Mark(likedAt: at, goneAt: m["gone"]?.int64, sent: m["sent"]?.bool ?? false, track: m["track"])
        }
        marks = before
        // the app stopped between the two files: an unlike is written here first, so it's finished now
        let finished = liked.filter { marks[$0.key]?.isLiked == false }
        if !finished.isEmpty {
            liked.removeAll { t in finished.contains { $0.key == t.key } }
            save("liked.json", liked)
        }
        let here = Set(liked.map(\.key))
        for (k, m) in marks where m.isLiked && m.track == nil && !here.contains(k) { marks[k] = nil; lostSome = true }
        // liked before likes had times: when it was saved, else now, in the order they are
        let start = now()
        for (i, t) in liked.enumerated() where marks[t.key] == nil {
            marks[t.key] = Mark(likedAt: min(savedAt(t) ?? start, start) - Int64(i))
        }
        if marks != before { saveMarks() }
    }

    /** Liked Songs, the newest like first: the same order on every device. */
    public var newest: [Track] {
        liked.map { ($0, marks[$0.key]?.likedAt ?? 0) }.sorted { ($1.1, $0.0.key) < ($0.1, $1.0.key) }.map(\.0)
    }

    public func isLiked(_ key: String) -> Bool { liked.contains { $0.key == key } }

    public func unlikedFiles() -> Set<String> { unliked }

    public func like(_ t: Track) {
        if isLiked(t.key) { return }
        let m = marks[t.key]
        put(t, Mark(likedAt: max(now(), (m?.goneAt ?? 0) + 1, m?.likedAt ?? 0), goneAt: m?.goneAt))
    }

    /**
     * A song whose file was found here (Found, Import), liked as of [at], when the file came. One unliked after that,
     * here or on another device, stays unliked. True: it's in Liked Songs.
     */
    @discardableResult
    public func bringBack(_ t: Track, at: Int64?) -> Bool {
        if isLiked(t.key) { return true }
        let gone = marks[t.key]?.goneAt
        let came = at.map { min($0, now()) }
        if let came, let gone, gone >= came {
            if let f = t.file { keepUnliked(unliked.union([f])) }
            return false
        }
        put(t, Mark(likedAt: came ?? max(now(), (gone ?? 0) + 1), goneAt: gone))
        return true
    }

    private func put(_ t: Track, _ m: Mark) {
        liked = Library.sortedByTitle(liked + [t])
        save("liked.json", liked)
        marks[t.key] = m
        saveMarks()
        if let f = t.file, unliked.contains(f) { keepUnliked(unliked.subtracting([f])) }
        onChange()
    }

    public func unlike(_ t: Track) {
        guard let had = liked.first(where: { $0.key == t.key }) else { return }
        goneNow(had, keeping: had.file)
        if let f = had.file { keepUnliked(unliked.union([f])) }
        onChange()
    }

    /** Out of Liked Songs, marked first (readMarks finishes it if the app stops here). [keeping]: its file, still here. */
    private func goneNow(_ had: Track, keeping: String?) {
        let was = marks[had.key]?.likedAt ?? 0
        marks[had.key] = Mark(likedAt: was, goneAt: max(now(), was), track: had.with(file: keeping).json)
        saveMarks()
        liked = liked.filter { $0.key != had.key }
        save("liked.json", liked)
    }

    /** Out of Liked Songs with its files gone (Remove from library): nothing of it is kept to find again. */
    public func remove(_ t: Track) {
        let had = liked.first { $0.key == t.key }
        if let had { goneNow(had, keeping: nil) }
        if let f = had?.file ?? t.file, unliked.contains(f) { keepUnliked(unliked.subtracting([f])) }
        if had != nil { onChange() }
    }

    // MARK: - the account's side

    /** The likes and unlikes the account hasn't heard of. */
    func unsent() -> [LikeRow] {
        let tracks = Dictionary(liked.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return marks.filter { !$0.value.sent }.compactMap { k, m in
            guard let details = tracks[k]?.json ?? m.track else { return nil }
            return LikeRow(key: k, track: details, likedAt: m.likedAt, goneAt: m.goneAt)
        }.sorted { ($0.likedAt, $0.key) < ($1.likedAt, $1.key) }
    }

    /** The account has these: unless liked or unliked again meanwhile, nothing's left to send of them. */
    func markSent(_ rows: [LikeRow]) {
        for r in rows where marks[r.key]?.likedAt == r.likedAt && marks[r.key]?.goneAt == r.goneAt { marks[r.key]?.sent = true }
        saveMarks()
    }

    /**
     * What was liked and unliked on another device. A song unliked there leaves Liked Songs as if unliked here: its
     * file stays in Files. A song liked there comes in without a file (it's saved next), or with the one still here.
     */
    @discardableResult
    func apply(_ rows: [LikeRow]) -> (added: [Track], removed: [Track]) {
        if rows.isEmpty { return ([], []) }
        var here = Dictionary(liked.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var files = unliked
        var added: [Track] = [], removed: [Track] = []
        for r in rows {
            let m = marks[r.key]
            let mine = m.map { LikeRow(key: r.key, track: here[r.key]?.json ?? $0.track ?? .null, likedAt: $0.likedAt, goneAt: $0.goneAt) }
            let now = LikeRow.merge(mine, r)
            let same = now.likedAt == r.likedAt && now.goneAt == r.goneAt
            var next = Mark(likedAt: now.likedAt, goneAt: now.goneAt, sent: same || (m?.sent ?? false))
            if now.isLiked, here[r.key] == nil {
                if var t = Track.from(json: now.track), t.key == r.key {
                    t.file = m?.track?["file"]?.string.flatMap { files.contains($0) ? $0 : nil }
                    if let f = t.file { files.remove(f) }
                    here[r.key] = t
                    added.append(t)
                } else {
                    next.track = now.track
                }
            } else if !now.isLiked {
                next.track = now.track
                if let had = here.removeValue(forKey: r.key) {
                    next.track = had.json
                    if let f = had.file { files.insert(f) }
                    removed.append(had)
                }
            }
            marks[r.key] = next
        }
        saveMarks()
        if !added.isEmpty || !removed.isEmpty {
            let gone = Set(removed.map(\.key))
            liked = Library.sortedByTitle(liked.filter { !gone.contains($0.key) } + added.filter { here[$0.key] != nil })
            save("liked.json", liked)
        }
        if files != unliked { keepUnliked(files) }
        return (added, removed)
    }

    /** What waits to be sent was timed by a clock [ms] behind the server's: its times are put right. */
    func shift(_ ms: Int64) {
        for (k, m) in marks where !m.sent {
            marks[k]?.likedAt = m.likedAt + ms
            marks[k]?.goneAt = m.goneAt.map { $0 + ms }
        }
        saveMarks()
    }

    /** Another account signs in: every like here goes up to it; what was unliked before isn't its business. */
    func startOver() {
        marks = marks.filter(\.value.isLiked).mapValues { m in
            var m = m
            m.sent = false
            m.goneAt = nil
            return m
        }
        saveMarks()
    }

    private func saveMarks() {
        write("likes.json", JSON.object(marks.mapValues { m in
            var o: [String: JSON] = ["liked": .number(Double(m.likedAt)), "sent": .bool(m.sent)]
            if let g = m.goneAt { o["gone"] = .number(Double(g)) }
            if let t = m.track { o["track"] = t }
            return .object(o)
        }).data())
    }

    private func keepUnliked(_ files: Set<String>) {
        unliked = files
        write("unliked.json", JSON.array(files.sorted().map { .string($0) }).data())
    }

    /**
     * A liked song again, now with its saved copy, or its genres and album (Genres): what one side found isn't lost to
     * the other, and a copy that came without a cover's address keeps the one it had (android#41: an import from the
     * computer blanked them).
     */
    public func update(_ t: Track) {
        guard isLiked(t.key) else { return }
        liked = liked.map { old in
            guard old.key == t.key else { return old }
            var n = t
            n.genres = t.genres ?? old.genres
            n.album = t.album.isEmpty ? old.album : t.album
            n.art = t.art.isEmpty ? old.art : t.art
            n.file = t.file ?? old.file
            return n
        }
        save("liked.json", liked)
    }

    /** The liked copy of a song when there is one (it has the saved file). */
    public func best(_ t: Track) -> Track { liked.first { $0.key == t.key } ?? t }

    public func played(_ t: Track) {
        if history.first?.key == t.key { return }
        history = Array(([t] + history).prefix(300))
        save("history.json", history)
    }

    /** The queue, the song playing and where in it: kept when the app closes. */
    public func saveSession(queue: [Track], index: Int, positionMs: Int64) {
        let o: JSON = ["queue": .array(queue.map(\.json)), "index": .number(Double(index)), "position": .number(Double(positionMs))]
        write("session.json", o.data())
    }

    public func session() -> (queue: [Track], index: Int, positionMs: Int64)? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("session.json")), let o = JSON.parse(d) else { return nil }
        let q = (o["queue"]?.array ?? []).compactMap(Track.from(json:)).map(best)
        if q.isEmpty { return nil }
        return (q, o["index"]?.int ?? 0, o["position"]?.int64 ?? 0)
    }

    static func load(_ dir: URL, _ name: String) -> [Track] {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return [] }
        return Track.list(d)
    }

    private func save(_ name: String, _ tracks: [Track]) {
        write(name, Track.data(tracks))
    }

    /** Written whole, then put in place (a stop halfway never leaves half a list). */
    private func write(_ name: String, _ data: Data) {
        try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    // MARK: - A to Z

    /** A to Z as filed: accents, case and leading quotes or symbols aside; letters first. */
    public static func sortedByTitle(_ tracks: [Track]) -> [Track] {
        tracks.enumerated().sorted { a, b in
            let ka = fileKey(a.element.title), kb = fileKey(b.element.title)
            if ka.0 != kb.0 { return ka.0 < kb.0 }
            if ka.1 != kb.1 { return ka.1.utf16.lexicographicallyPrecedes(kb.1.utf16) } // Kotlin compares UTF-16 units
            return a.offset < b.offset // the same title: as they were (a stable sort, as Kotlin's)
        }.map(\.element)
    }

    /** The A to Z rail's letters, in the order songs are filed (as the computer's). */
    public static let rail: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ#")

    /** A song's letter on the rail: its title's first letter as filed, or # for anything else. */
    public static func letter(_ t: Track) -> Character {
        guard let c = fileKey(t.title).1.unicodeScalars.first, ("a"..."z").contains(c) else { return "#" }
        return Character(String(c).uppercased())
    }

    /** Where each letter's songs start in a list filed A to Z (letters with no songs are left out). */
    public static func firsts(_ tracks: [Track]) -> [Character: Int] {
        var m: [Character: Int] = [:]
        for (i, t) in tracks.enumerated() where m[letter(t)] == nil { m[letter(t)] = i }
        return m
    }

    /** The song to jump to for the rail's letter at `i`: that letter's first song, or the next letter's with songs. */
    public static func jump(_ firsts: [Character: Int], _ i: Int) -> Int? {
        guard rail.indices.contains(i) else { return nil }
        return rail[i...].lazy.compactMap { firsts[$0] }.first
    }

    public static func fileKey(_ title: String) -> (Int, String) {
        let low = fold(title).lowercased()
        let key = String(String.UnicodeScalarView(low.unicodeScalars.drop { !$0.isLetterOrDigit }))
        let first = key.unicodeScalars.first
        let letter = first.map { ("a"..."z").contains($0) } ?? false
        return (letter ? 0 : 1, key)
    }
}
