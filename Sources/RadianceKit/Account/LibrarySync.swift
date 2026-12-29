import Foundation
import Observation

/**
 * Liked Songs and playlists, the same on every device of your account (radiance-music #1757; the computer app's
 * engine/src/sync.rs, the same rules): what changed here goes up, then what changed elsewhere comes down; for each song
 * and playlist the last change wins. Nothing is ever taken out because the account doesn't have it: only an unlike or a
 * delete does that. Signing in puts both lists together; signing out leaves them here.
 */
@MainActor
@Observable
public final class LibrarySync {
    public enum State: Equatable, Sendable {
        case signedOut
        /** No internet: changes wait here. */
        case waiting
        case syncing
        case synced(Date)
        /** Why it didn't work, in plain words. It's tried again by itself. */
        case problem(String)
    }

    /** At most this many songs a request, and this many bytes (the server takes 1 MB). */
    static let mostRows = 500
    static let mostBytes = 900_000

    public private(set) var state: State = .signedOut
    public private(set) var account: Account?
    /** The account ended this iPhone's sign-in (or it was signed out elsewhere). */
    @ObservationIgnored public var onSignedOut: () -> Void = {}
    /** Songs liked on another device came in: to be saved. */
    @ObservationIgnored public var onAdded: ([Track]) -> Void = { _ in }
    /** A song as it's sent (the app adds which server a server's song is on). */
    @ObservationIgnored public var describe: (Track) -> Track = { $0 }

    @ObservationIgnored private let library: Library
    @ObservationIgnored private let playlists: Playlists
    @ObservationIgnored private let api: LibraryAPI
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let device: () -> Date
    /** The last change of the account's this iPhone has seen. */
    @ObservationIgnored private var rev: Int64 = 0
    /** The server's clock less this iPhone's, in ms. */
    @ObservationIgnored private(set) var offset: Int64 = 0
    /** Whose lists were last kept in step here (their email's hash, nothing readable). */
    @ObservationIgnored private var whose: String?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var again = false
    /** Rows the server refused, left out until the app opens again (they stay unsent). */
    @ObservationIgnored private var refused: Set<String> = []
    /** The same for playlists, each with the change that was refused: a newer one is tried. */
    @ObservationIgnored private var refusedLists: [String: Int64] = [:]

    public init(dir: URL, library: Library, playlists: Playlists, account: Account?, api: LibraryAPI = AdminAPI(),
                device: @escaping () -> Date = { Date() }) {
        self.library = library
        self.playlists = playlists
        self.api = api
        self.device = device
        self.account = account
        file = dir.appendingPathComponent("sync.json")
        let o = (try? Data(contentsOf: file)).flatMap { JSON.parse($0) }
        rev = library.lostSome ? 0 : o?["rev"]?.int64 ?? 0
        offset = o?["offset"]?.int64 ?? 0
        whose = o?["whose"]?.string
        if account != nil { state = .waiting }
        let now: () -> Int64 = { [weak self] in Int64(device().timeIntervalSince1970 * 1000) + (self?.offset ?? 0) }
        library.now = now
        playlists.now = now
    }

    // MARK: - signing in and out

    /** The one-time code the browser brought back, traded for this iPhone's token. The account to keep in the Keychain. */
    public func finish(_ signIn: SignIn, code: String) async throws -> Account {
        let a = try await api.trade(code: code, verifier: signIn.verifier)
        guard a.code == 200, let who = Account.from(a.body) else { throw Plain(LibrarySync.words(a), "HTTP \(a.code)") }
        learnClock(a)
        running?.cancel()
        await running?.value
        let hash = SHA256.hex(who.email.lowercased())
        if whose == nil, offset != 0 {
            // the first sign-in: until now, how far this iPhone's clock is off wasn't known
            library.shift(offset)
            playlists.shift(offset)
        }
        if whose != hash {
            // another account (or the first): everything here goes up to it, and everything there comes down
            library.startOver()
            playlists.startOver()
            whose = hash
        }
        rev = 0
        refused = []
        refusedLists = [:]
        account = who
        state = .waiting
        save()
        return who
    }

    /** Signed out here: the lists stay, and the token stops working on the server when it can be told. */
    public func signOut() async {
        guard let a = account else { return }
        forget()
        _ = try? await api.signOut(token: a.token)
    }

    private func forget() {
        account = nil
        state = .signedOut
        onSignedOut()
    }

    // MARK: - keeping in step

    /** Now (or once more, after the one running). [online]: the iPhone has internet. */
    public func sync(online: Bool = true) async {
        guard account != nil else { return }
        if !online {
            if running == nil { state = .waiting }
            return
        }
        if let running {
            again = true
            return await running.value
        }
        let t = Task { @MainActor in
            repeat {
                again = false
                await round()
            } while again && account != nil && !Task.isCancelled && !failed
            running = nil // here, not after the wait: a change made in between starts a new one
        }
        running = t
        await t.value
    }

    private var failed: Bool { if case .synced = state { return false }; return true }

    private struct Stop: Error { let words: String }

    private func round() async {
        guard let who = account else { return }
        state = .syncing
        do {
            let left = try await sendLikes(who) + sendPlaylists(who)
            try await take(who)
            guard account == who else { return }
            state = left == 0 ? .synced(device()) : .problem(left == 1 ? "One change couldn't be sent. The rest are up to date." : "\(left) changes couldn't be sent. The rest are up to date.")
        } catch {
            guard account == who else { return } // signed out meanwhile
            if let s = error as? Stop { state = .problem(s.words) }
            else if error is CancellationError || Errors.network(error) { state = .waiting }
            else { state = .problem(Errors.say(error)) }
        }
    }

    /** What was liked and unliked here goes up, some at a time. How many the server wouldn't take. */
    private func sendLikes(_ who: Account) async throws -> Int {
        let all = library.unsent().filter { Wired.takes($0.key) && !refused.contains($0.key) }
        for part in LibrarySync.parts(all.map { ($0, wire($0)) }) { try await sendLikes(who, part) }
        return library.unsent().filter { !Wired.takes($0.key) || refused.contains($0.key) }.count
    }

    private func sendLikes(_ who: Account, _ part: [(LikeRow, JSON)]) async throws {
        let a = try await post(who, ["likes": .array(part.map(\.1)), "playlists": []])
        if a.code == 422 {
            // one song the server won't take: found by halves, so the others still go
            if part.count == 1 { refused.insert(part[0].0.key); return }
            let half = part.count / 2
            try await sendLikes(who, Array(part[..<half]))
            try await sendLikes(who, Array(part[half...]))
            return
        }
        try good(a)
        library.markSent(part.map(\.0))
    }

    private func wire(_ r: LikeRow) -> JSON {
        var out = r
        if let t = Track.from(json: r.track), t.source == .server { out.track = describe(t).json }
        out.track = Wired.fit(out.track)
        return out.json
    }

    private func sendPlaylists(_ who: Account) async throws -> Int {
        // one at a time: each may be big
        for p in playlists.unsent() where !isRefused(p) {
            var out = p
            out.songs = p.songs.filter { Wired.takes($0.key) }.map { s in
                var json = s.json
                if let t = s.track, t.source == .server { json = describe(t).json }
                return PlaylistSong(key: s.key, json: Wired.fit(json))
            }
            var body = out.json
            if body.data().count > LibrarySync.mostBytes {
                // a very long playlist: what a song needs to be shown and found, no more
                out.songs = out.songs.map { s in
                    PlaylistSong(key: s.key, json: .object((s.json.object ?? [:]).filter { ["source", "id", "title", "artist", "seconds", "server"].contains($0.key) }))
                }
                body = out.json
            }
            playlists.sending(p.uid)
            let a = try await post(who, ["likes": [], "playlists": [body]])
            if a.code == 422 || a.code == 413 { refusedLists[p.uid] = max(p.changedAt, p.goneAt ?? 0); continue }
            try good(a)
            playlists.markSent([p])
        }
        // a song left out of a playlist is said too, for as long as it's in there
        let short = playlists.list.reduce(0) { n, p in n + p.songs.filter { !Wired.takes($0.key) }.count }
        return playlists.unsent().filter(isRefused).count + short
    }

    private func isRefused(_ p: PlaylistRow) -> Bool { refusedLists[p.uid] == max(p.changedAt, p.goneAt ?? 0) }

    /** What changed on the account since the last time, a page at a time; kept as seen only once it's all here. */
    private func take(_ who: Account) async throws {
        var page: String?
        var last = rev
        repeat {
            let a = try await api.pull(token: who.token, since: rev, page: page)
            try good(a)
            guard account == who else { throw CancellationError() }
            guard let b = a.body, let r = b["rev"]?.int64 else { throw Stop(words: LibrarySync.later) }
            let came = library.apply((b["likes"]?.array ?? []).compactMap(LikeRow.from))
            playlists.apply((b["playlists"]?.array ?? []).compactMap(PlaylistRow.from))
            if !came.added.isEmpty { onAdded(came.added) }
            last = r
            let next = b["next"].flatMap { $0.isNull ? nil : $0.string }
            if next != nil && next == page { throw Stop(words: LibrarySync.later) }
            page = next
        } while page != nil
        rev = last
        save()
    }

    private func post(_ who: Account, _ body: JSON) async throws -> Answer {
        try Task.checkCancellation()
        let a = try await api.push(token: who.token, body)
        guard account == who else { throw CancellationError() }
        return a
    }

    /** A good answer, or why it isn't. 401: this iPhone was signed out elsewhere; its lists stay. */
    private func good(_ a: Answer) throws {
        learnClock(a)
        if (200..<300).contains(a.code) { return }
        if a.code == 401 { forget(); throw CancellationError() }
        throw Stop(words: LibrarySync.words(a))
    }

    private static let later = "Radiance isn't answering right now. It's tried again by itself."

    /** What the server said no to, in plain words. */
    static func words(_ a: Answer) -> String {
        if a.code == 429 || a.code >= 500, a.code != 503 { return later }
        return a.body?["message"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? later
    }

    /** How far this iPhone's clock is off (a second or two is only the way here). */
    private func learnClock(_ a: Answer) {
        guard let d = a.date else { return }
        let off = Int64(d.timeIntervalSince(device()) * 1000)
        let new = abs(off) < 3000 ? 0 : off
        if abs(new - offset) >= 3000 || (new == 0 && offset != 0) { offset = new; save() }
    }

    private func save() {
        let o: JSON = ["rev": .number(Double(rev)), "offset": .number(Double(offset)), "whose": whose.map { .string($0) } ?? .null]
        try? o.data().write(to: file, options: .atomic)
    }

    /** [rows] in requests of at most [mostRows] and [mostBytes]. */
    static func parts(_ rows: [(LikeRow, JSON)]) -> [[(LikeRow, JSON)]] {
        var out: [[(LikeRow, JSON)]] = []
        var now: [(LikeRow, JSON)] = []
        var bytes = 0
        for r in rows {
            let n = r.1.data().count + 1
            if !now.isEmpty, now.count >= mostRows || bytes + n > mostBytes { out.append(now); now = []; bytes = 0 }
            now.append(r)
            bytes += n
        }
        if !now.isEmpty { out.append(now) }
        return out
    }
}
