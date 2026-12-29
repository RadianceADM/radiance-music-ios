import Foundation
import XCTest
@testable import RadianceKit

/**
 * The account's side of the sync, small: the rules of radianceph's ApplyLibraryChanges and LibrarySince (last change
 * wins, unlikes kept, pages, 2 KB a song, a batch refused whole). One account a server.
 */
final class FakeAdmin: LibraryAPI, @unchecked Sendable {
    var clock: Int64 = 1_000_000
    var offline = false
    var token = "rmu_1"
    var refuse: Set<String> = []
    var answer: Answer?
    var pageSize = 1000
    /** Runs once a push is in, before its answer is back. */
    var meanwhile: (@MainActor () -> Void)?
    /** The push is in, but its answer never comes back. */
    var losesAnswer = false
    private(set) var pushes = 0
    private(set) var biggest = 0
    private var rev: Int64 = 0
    private var likes: [String: (LikeRow, Int64)] = [:]
    private var lists: [String: (PlaylistRow, Int64)] = [:]

    var likedKeys: Set<String> { Set(likes.values.filter { $0.0.isLiked }.map { $0.0.key }) }
    func track(_ key: String) -> JSON? { likes[key]?.0.track }

    private func reply(_ code: Int, _ body: JSON?) -> Answer { Answer(code: code, body: body, date: Date(timeIntervalSince1970: Double(clock) / 1000)) }

    private func check(_ t: String) throws -> Answer? {
        if offline { throw URLError(.notConnectedToInternet) }
        if let answer { return answer }
        return t == token ? nil : reply(401, ["error": "unauthenticated"])
    }

    func trade(code: String, verifier: String) async throws -> Answer {
        if offline { throw URLError(.notConnectedToInternet) }
        return code == "good" ? reply(200, ["token": .string(token), "name": "Ana", "email": "ana@example.com"])
            : reply(400, ["error": "invalid_grant", "message": "This sign-in code is wrong, used or expired. Sign in again."])
    }

    func signOut(token: String) async throws -> Answer { reply(200, ["ok": true]) }

    func push(token t: String, _ body: JSON) async throws -> Answer {
        if let a = try check(t) { return a }
        pushes += 1
        biggest = max(biggest, body.data().count)
        let ls = body["likes"]!.array!.map { LikeRow.from($0)! }
        let ps = body["playlists"]!.array!.map { PlaylistRow.from($0)! }
        if body.data().count > 1_048_576 { return reply(413, ["error": "too_big", "message": "Too big."]) }
        let bad = ls.contains { refuse.contains($0.key) || $0.key.count > 700 || Wired.size($0.track) > 2048 || $0.track["file"] != nil }
            || ps.contains { $0.songs.contains { refuse.contains($0.key) } }
        if bad { return reply(422, ["message": "A song’s details are too long."]) }
        let next = rev + 1
        var changed = false
        for var r in ls {
            r.likedAt = min(r.likedAt, clock + 60_000)
            r.goneAt = r.goneAt.map { min($0, clock + 60_000) }
            let m = LikeRow.merge(likes[r.key]?.0, r)
            if m != likes[r.key]?.0 { likes[r.key] = (m, next); changed = true }
        }
        for var r in ps {
            r.changedAt = min(r.changedAt, clock + 60_000)
            let m = PlaylistRow.merge(lists[r.uid]?.0, r)
            if m != lists[r.uid]?.0 { lists[r.uid] = (m, next); changed = true }
        }
        if changed { rev = next }
        if let m = meanwhile { meanwhile = nil; await m() }
        if losesAnswer { throw URLError(.timedOut) }
        return reply(200, ["rev": .number(Double(rev))])
    }

    func pull(token t: String, since: Int64, page: String?) async throws -> Answer {
        if let a = try check(t) { return a }
        let from = page.flatMap(Int.init) ?? 0
        let rows = likes.values.filter { $0.1 > since }.sorted { ($0.1, $0.0.key) < ($1.1, $1.0.key) }.map(\.0.json)
        let end = min(from + pageSize, rows.count)
        if end < rows.count { return reply(200, ["rev": .number(Double(rev)), "likes": .array(Array(rows[from..<end])), "playlists": [], "next": .string("\(end)")]) }
        let ps = lists.values.filter { $0.1 > since }.map(\.0.json)
        return reply(200, ["rev": .number(Double(rev)), "likes": .array(Array(rows[from..<end])), "playlists": .array(ps), "next": .null])
    }
}

/** One iPhone: its lists, and its sync with [admin], with its own clock [skew] ms off the server's. */
@MainActor
final class Phone {
    let p = scratch()
    let admin: FakeAdmin
    var library: Library
    var playlists: Playlists
    var sync: LibrarySync
    var skew: Int64
    var added: [Track] = []

    init(_ admin: FakeAdmin, skew: Int64 = 0, likes: [Track] = [], savedAt: @escaping (Track) -> Int64? = { _ in nil }) {
        self.admin = admin
        self.skew = skew
        try! Track.data(likes).write(to: p.support.appendingPathComponent("liked.json"))
        library = Library(dir: p.support, savedAt: savedAt)
        playlists = Playlists(dir: p.support)
        sync = LibrarySync(dir: p.support, library: library, playlists: playlists, account: nil, api: admin, device: { Date(timeIntervalSince1970: Double(admin.clock + skew) / 1000) })
        sync.onAdded = { [weak self] in self?.added += $0 }
    }

    /** The app closed and opened again. */
    func reopen() {
        let admin = admin, skew = skew
        library = Library(dir: p.support)
        playlists = Playlists(dir: p.support)
        sync = LibrarySync(dir: p.support, library: library, playlists: playlists, account: sync.account, api: admin, device: { Date(timeIntervalSince1970: Double(admin.clock + skew) / 1000) })
    }

    func signIn() async throws {
        _ = try await sync.finish(SignIn(), code: "good")
        await sync.sync()
    }

    var synced: Bool { if case .synced = sync.state { return true }; return false }
}

@MainActor
final class SyncTests: XCTestCase {
    private func same(_ a: Phone, _ b: Phone, _ line: UInt = #line) {
        XCTAssertEqual(a.library.newest.map(\.key), b.library.newest.map(\.key), line: line)
        XCTAssertEqual(a.playlists.list.map(\.name), b.playlists.list.map(\.name), line: line)
        XCTAssertEqual(a.playlists.list.map { $0.songs.map(\.key) }, b.playlists.list.map { $0.songs.map(\.key) }, line: line)
    }

    func testSigningInPutsBothListsTogether() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        a.library.like(song("A", "one")); admin.clock += 1000
        b.library.like(song("B", "two")); admin.clock += 1000
        a.library.like(song("C", "both")); admin.clock += 1000
        b.library.like(song("C", "both"))
        try await a.signIn()
        try await b.signIn()
        await a.sync.sync()
        XCTAssertEqual(a.library.newest.map(\.title), ["both", "two", "one"])
        same(a, b)
        XCTAssertEqual(a.added.map(\.title), ["two"]) // to be saved here
    }

    func testAnUnlikeFollowsAndItsFileStays() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        a.library.like(song("A", "one"))
        try await a.signIn(); try await b.signIn()
        b.library.update(song("A", "one").with(file: "Radiance Music/A - one.m4a"))
        admin.clock += 1000
        a.library.unlike(song("A", "one"))
        await a.sync.sync(); await b.sync.sync()
        XCTAssertTrue(b.library.liked.isEmpty)
        XCTAssertEqual(b.library.unlikedFiles(), ["Radiance Music/A - one.m4a"]) // so Found doesn't bring it back
        // liked again there: it plays the file still here
        admin.clock += 1000
        a.library.like(song("A", "one"))
        await a.sync.sync(); await b.sync.sync()
        XCTAssertEqual(b.library.liked.first?.file, "Radiance Music/A - one.m4a")
        XCTAssertEqual(b.library.unlikedFiles(), [])
    }

    func testOfflineChangesGoUpLaterAndTheLastOneWins() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        a.library.like(song("A", "one")); a.library.like(song("A", "two"))
        try await a.signIn(); try await b.signIn()
        admin.offline = true
        admin.clock += 1000
        a.library.unlike(song("A", "one")); b.library.unlike(song("A", "two"))
        admin.clock += 1000
        b.library.unlike(song("A", "one"))
        admin.clock += 1000
        a.library.unlike(song("A", "two")); admin.clock += 1000; a.library.like(song("A", "two"))
        await a.sync.sync()
        XCTAssertEqual(a.sync.state, .waiting)
        a.reopen() // what waits is kept when the app closes
        admin.offline = false
        await b.sync.sync(); await a.sync.sync(); await b.sync.sync()
        XCTAssertEqual(a.library.newest.map(\.title), ["two"])
        same(a, b)
        let sent = admin.pushes
        await a.sync.sync(); await b.sync.sync()
        XCTAssertEqual(admin.pushes, sent) // nothing left to send
    }

    func testAWrongClockDoesntWin() async throws {
        let admin = FakeAdmin()
        // a day behind, a day ahead
        let a = Phone(admin, skew: -86_400_000), b = Phone(admin, skew: 86_400_000)
        try await a.signIn(); try await b.signIn()
        b.library.like(song("A", "one"))
        await b.sync.sync(); await a.sync.sync()
        admin.clock += 5000
        a.library.unlike(song("A", "one")) // later, though its clock says a day before
        await a.sync.sync(); await b.sync.sync()
        XCTAssertTrue(b.library.liked.isEmpty)
        admin.clock += 5000
        a.library.like(song("A", "one"))
        await a.sync.sync(); await b.sync.sync()
        same(a, b)
        XCTAssertEqual(b.library.liked.count, 1)
    }

    func testWhatWasDoneBeforeTheFirstSignInHasTheRightTimeToo() async throws {
        let admin = FakeAdmin()
        admin.clock = 1_000_000_000
        // a day behind, a day ahead; the clock's error isn't known until they sign in
        let a = Phone(admin, skew: -86_400_000), b = Phone(admin, skew: 86_400_000)
        b.library.like(song("A", "one")); b.library.like(song("A", "two"))
        let mix = b.playlists.create("Mix", [song("A", "one")])!
        admin.clock += 60_000
        a.library.like(song("A", "three"))
        try await a.signIn(); try await b.signIn(); await a.sync.sync()
        XCTAssertEqual(a.library.newest.first?.title, "three")
        same(a, b)
        admin.clock += 5000
        a.library.unlike(song("A", "one")); a.playlists.rename(mix, "Mixed")
        await a.sync.sync(); await b.sync.sync()
        XCTAssertEqual(b.library.newest.map(\.title), ["three", "two"])
        XCTAssertEqual(b.playlists.list.map(\.name), ["Mixed"])
    }

    func testARefusedPlaylistGoesOnceItsChanged() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin)
        try await a.signIn()
        admin.refuse = [song("A", "bad").key]
        let mix = a.playlists.create("Mix", [song("A", "one"), song("A", "bad")])!
        await a.sync.sync()
        XCTAssertFalse(a.synced)
        let tried = admin.pushes
        await a.sync.sync()
        XCTAssertEqual(admin.pushes, tried) // not again and again as it is
        admin.clock += 1000
        a.playlists.remove([song("A", "bad").key], from: mix)
        await a.sync.sync()
        XCTAssertTrue(a.synced)
        let b = Phone(admin)
        try await b.signIn()
        same(a, b)
    }

    func testARefusedPlaylistDeletedInTheSameMomentIsGoneEverywhere() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        try await a.signIn(); try await b.signIn()
        let mix = a.playlists.create("Mix", [song("A", "one")])!
        await a.sync.sync(); await b.sync.sync()
        admin.refuse = [song("A", "bad").key]
        a.playlists.add(song("A", "bad"), to: mix)
        await a.sync.sync()
        a.playlists.delete(mix)
        await a.sync.sync(); await b.sync.sync()
        XCTAssertTrue(a.synced)
        XCTAssertTrue(b.playlists.list.isEmpty)
    }

    func testPlaylistsFollow() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        try await a.signIn(); try await b.signIn()
        let road = a.playlists.create("  Road\n trip ", [song("A", "one"), song("A", "two"), song("A", "three")])!
        await a.sync.sync(); await b.sync.sync()
        XCTAssertEqual(b.playlists.list.map(\.name), ["Road trip"])
        admin.clock += 1000
        b.playlists.move(road, from: [2], to: 0)
        XCTAssertFalse(b.playlists.add(song("A", "two"), to: road)) // once
        b.playlists.rename(road, "Drive")
        await b.sync.sync(); await a.sync.sync()
        XCTAssertEqual(a.playlists.list.first?.tracks.map(\.title), ["three", "one", "two"])
        same(a, b)
        admin.clock += 1000
        a.playlists.delete(road)
        await a.sync.sync(); await b.sync.sync()
        XCTAssertTrue(b.playlists.list.isEmpty)
        same(a, b)
    }

    func testAPlaylistDeletedWhileItIsFirstSentStaysDeleted() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        try await a.signIn(); try await b.signIn()
        let road = a.playlists.create("Road", [song("A", "one")])!
        admin.meanwhile = { admin.clock += 1000; a.playlists.delete(road) }
        await a.sync.sync(); await a.sync.sync(); await b.sync.sync()
        XCTAssertTrue(a.playlists.list.isEmpty)
        same(a, b)
        // the same when the answer is lost, and the app closes before it's deleted
        let drive = a.playlists.create("Drive", [song("A", "one")])!
        admin.losesAnswer = true
        await a.sync.sync()
        admin.losesAnswer = false
        a.reopen()
        admin.clock += 1000
        a.playlists.delete(drive)
        await a.sync.sync(); await b.sync.sync()
        XCTAssertTrue(a.playlists.list.isEmpty)
        same(a, b)
    }

    func testAPlaylistChangedInTheSameMomentEndsUpTheSame() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        try await a.signIn(); try await b.signIn()
        let road = a.playlists.create("Road", [song("A", "one")])!
        await a.sync.sync(); await b.sync.sync()
        admin.clock += 1000
        a.playlists.rename(road, "By car")
        b.playlists.add(song("A", "two"), to: road)
        await a.sync.sync(); await b.sync.sync(); await a.sync.sync(); await b.sync.sync()
        XCTAssertEqual(a.playlists.list.map(\.name), ["By car"])
        same(a, b)
    }

    func testASongTooLongToSendIsSaid() async throws {
        let admin = FakeAdmin()
        let long = Track(source: .archive, id: String(repeating: "x", count: 800), title: "long", artist: "A")
        let a = Phone(admin)
        try await a.signIn()
        a.library.like(long)
        await a.sync.sync()
        XCTAssertEqual(a.sync.state, .problem("One change couldn't be sent. The rest are up to date."))
        a.library.unlike(long)
        let b = Phone(admin)
        try await b.signIn()
        b.playlists.create("Road", [long, song("A", "one")])
        await b.sync.sync(); await b.sync.sync() // said each time, not only the first
        XCTAssertFalse(b.synced)
        XCTAssertEqual(b.playlists.list.first?.songs.count, 2)
    }

    func testABigLibraryGoesInPartsAndComesInPages() async throws {
        let admin = FakeAdmin()
        admin.pageSize = 400
        let a = Phone(admin, likes: (0..<1201).map { song("A", "song \($0)") }), b = Phone(admin)
        try await a.signIn(); try await b.signIn()
        XCTAssertEqual(admin.pushes, 3)
        XCTAssertEqual(b.library.liked.count, 1201)
        same(a, b)
    }

    func testOneSongTheServerRefusesDoesntStopTheRest() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin, likes: (0..<20).map { song("A", "song \($0)") })
        admin.refuse = [song("A", "song 7").key]
        try await a.signIn()
        XCTAssertEqual(admin.likedKeys.count, 19)
        XCTAssertEqual(a.library.liked.count, 20)
        XCTAssertEqual(a.sync.state, .problem("One change couldn't be sent. The rest are up to date."))
        admin.refuse = []
        a.reopen()
        await a.sync.sync()
        XCTAssertEqual(admin.likedKeys.count, 20)
        XCTAssertTrue(a.synced)
    }

    func testALongSongIsCutToFit() async throws {
        let admin = FakeAdmin()
        var t = Track(source: .youtube, id: "abc", title: String(repeating: "歌", count: 300), artist: "アーティスト", genres: ["Pop"])
        t.art = "https://example.com/" + String(repeating: "a/", count: 400)
        t.file = "Radiance Music/x.m4a"
        let archive = Track(source: .archive, id: "https://archive.org/download/gd77/" + String(repeating: "a%20", count: 100) + ".flac", title: "Live", artist: "B")
        let a = Phone(admin, likes: [t, archive])
        try await a.signIn()
        XCTAssertTrue(a.synced)
        XCTAssertEqual(admin.likedKeys, [t.key, archive.key])
        XCTAssertEqual(a.library.liked.first { $0.key == t.key }?.title.count, 300) // whole here
    }

    func testSignedOutElsewhereKeepsTheLists() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin, likes: [song("A", "one")])
        try await a.signIn()
        var told = false
        a.sync.onSignedOut = { told = true }
        admin.token = "another"
        await a.sync.sync()
        XCTAssertEqual(a.sync.state, .signedOut)
        XCTAssertNil(a.sync.account)
        XCTAssertTrue(told)
        XCTAssertEqual(a.library.liked.count, 1)
    }

    func testAFullAccountSaysSoAndLosesNothing() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin, likes: [song("A", "one")])
        try await a.signIn()
        admin.answer = Answer(code: 413, body: ["error": "too_big", "message": "Your library is bigger than Radiance Music keeps."])
        a.library.like(song("A", "two"))
        await a.sync.sync()
        XCTAssertEqual(a.sync.state, .problem("Your library is bigger than Radiance Music keeps."))
        XCTAssertEqual(a.library.liked.count, 2)
        admin.answer = nil
        await a.sync.sync()
        XCTAssertEqual(admin.likedKeys.count, 2)
    }

    func testAnUnlikeFromBeforeSigningInIsntSent() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin), b = Phone(admin)
        a.library.like(song("A", "one"))
        try await a.signIn()
        admin.clock += 1000
        b.library.like(song("A", "one")); admin.clock += 1000; b.library.unlike(song("A", "one"))
        try await b.signIn()
        await a.sync.sync()
        XCTAssertEqual(a.library.liked.count, 1)
        same(a, b)
    }

    func testChangedWhileSyncingIsSentToo() async throws {
        let admin = FakeAdmin()
        let a = Phone(admin, likes: [song("A", "one")])
        try await a.signIn()
        a.library.like(song("A", "two"))
        async let first: Void = a.sync.sync()
        async let second: Void = { @MainActor in a.library.like(song("A", "three")); await a.sync.sync() }()
        _ = await (first, second)
        XCTAssertEqual(admin.likedKeys.count, 3)
        XCTAssertTrue(a.synced)
    }

    func testAWrongCodeSaysWhy() async throws {
        let a = Phone(FakeAdmin())
        do { _ = try await a.sync.finish(SignIn(), code: "bad"); XCTFail("took it") } catch {
            XCTAssertEqual((error as? Plain)?.words, "This sign-in code is wrong, used or expired. Sign in again.")
        }
        XCTAssertNil(a.sync.account)
    }
}

/** Likes with their times, kept on the iPhone. */
@MainActor
final class LikeTimesTests: XCTestCase {
    func testOldLikesTakeTheirFilesDatesAndKeepThem() {
        let p = scratch()
        let old = song("A", "zebra"), older = song("A", "alpha"), unsaved = song("A", "beta")
        try! Track.data([older, unsaved, old]).write(to: p.support.appendingPathComponent("liked.json"))
        let lib = Library(dir: p.support, savedAt: { $0.key == old.key ? 5_000 : $0.key == older.key ? 1_000 : nil })
        XCTAssertEqual(lib.newest.map(\.title), ["beta", "zebra", "alpha"])
        XCTAssertEqual(Library(dir: p.support).newest.map(\.title), ["beta", "zebra", "alpha"])
        XCTAssertEqual(lib.unsent().count, 3)
    }

    func testAnUnlikeTheAppDidntFinishIsFinished() throws {
        let p = scratch()
        let lib = Library(dir: p.support)
        lib.like(song("A", "one"))
        let list = p.support.appendingPathComponent("liked.json")
        let before = try Data(contentsOf: list)
        lib.unlike(song("A", "one"))
        try before.write(to: list) // stopped between the two files
        XCTAssertFalse(Library(dir: p.support).isLiked(song("A", "one").key))
    }

    func testAFoundFileDoesntBringBackASongUnlikedSince() {
        let p = scratch()
        let lib = Library(dir: p.support)
        var now: Int64 = 10_000
        lib.now = { now }
        let t = song("A", "one").with(file: "Radiance Music/A - one.m4a")
        lib.apply([LikeRow(key: t.key, track: t.with(file: nil).json, likedAt: 2_000, goneAt: 6_000)])
        XCTAssertFalse(lib.bringBack(t, at: 5_000))
        XCTAssertFalse(lib.isLiked(t.key))
        XCTAssertEqual(lib.unlikedFiles(), ["Radiance Music/A - one.m4a"]) // not looked up again
        XCTAssertTrue(lib.bringBack(t, at: 7_000)) // copied here after that
        now = 11_000
        lib.unlike(t)
        lib.like(t) // the heart always wins, in the same moment too
        XCTAssertTrue(Library(dir: p.support).isLiked(t.key))
    }

    func testASongThisAppCantReadIsKeptForTheOthers() {
        let p = scratch()
        let lib = Library(dir: p.support)
        lib.apply([LikeRow(key: "sc:1", track: ["source": "soundcloud", "id": "1"], likedAt: 5)])
        XCTAssertTrue(lib.liked.isEmpty)
        XCTAssertTrue(lib.unsent().isEmpty)
        XCTAssertFalse(Library(dir: p.support).lostSome)
        let lists = Playlists(dir: p.support)
        lists.apply([PlaylistRow(uid: "AB", name: "Mix", songs: [PlaylistSong(song("A", "1")), PlaylistSong(key: "sc:1", json: ["source": "soundcloud"]), PlaylistSong(song("A", "2"))], changedAt: 5)])
        lists.move("ab", from: [1], to: 0)
        XCTAssertEqual(Playlists(dir: p.support).byId("ab")?.songs.map(\.key), [song("A", "2").key, "sc:1", song("A", "1").key])
    }
}

/** The rules, whatever order changes come in (the same as radianceph's ApplyLibraryChangesTest). */
final class MergeTests: XCTestCase {
    func testTheLaterTimeWinsEitherWay() {
        let old = LikeRow(key: "yt:a", track: ["title": "old"], likedAt: 10, goneAt: 20), new = LikeRow(key: "yt:a", track: ["title": "new"], likedAt: 30)
        for m in [LikeRow.merge(old, new), LikeRow.merge(new, old)] {
            XCTAssertEqual(m, LikeRow(key: "yt:a", track: ["title": "new"], likedAt: 30, goneAt: 20))
            XCTAssertTrue(m.isLiked)
        }
        XCTAssertFalse(LikeRow(key: "yt:a", track: .null, likedAt: 20, goneAt: 20).isLiked)
    }

    func testAPlaylistsNewerChangeWinsAndADeletedOneStaysDeleted() {
        let a = PlaylistRow(uid: "u", name: "Old", songs: [], changedAt: 10), b = PlaylistRow(uid: "u", name: "New", songs: [], changedAt: 20)
        XCTAssertEqual(PlaylistRow.merge(a, b).name, "New")
        XCTAssertEqual(PlaylistRow.merge(b, a).name, "New")
        let gone = PlaylistRow(uid: "u", name: "Old", songs: [], changedAt: 10, goneAt: 30)
        XCTAssertFalse(PlaylistRow.merge(gone, b).isHere)
        XCTAssertFalse(PlaylistRow.merge(b, gone).isHere)
        XCTAssertTrue(PlaylistRow.merge(gone, PlaylistRow(uid: "u", name: "Back", songs: [], changedAt: 40)).isHere)
    }
}

final class SignInTests: XCTestCase {
    func testThePageAndTheWayBack() throws {
        // RFC 7636's own example
        XCTAssertEqual(SignIn.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let s = SignIn(verifier: String(repeating: "v", count: 64), state: "st")
        let u = try XCTUnwrap(s.url("https://admin.example")?.absoluteString)
        XCTAssertTrue(u.hasPrefix("https://admin.example/music/sign-in?code_challenge="))
        XCTAssertTrue(u.contains("redirect_uri=radiancemusic%3A%2F%2Fsigned-in"))
        XCTAssertFalse(u.contains(s.verifier))
        XCTAssertEqual(try s.code(from: URL(string: "radiancemusic://signed-in?code=abc&state=st")!), "abc")
        XCTAssertNil(try s.code(from: URL(string: "radiancemusic://signed-in?error=access_denied&error_description=Sign-in%20was%20cancelled.&state=st")!))
        XCTAssertThrowsError(try s.code(from: URL(string: "radiancemusic://signed-in?code=abc&state=other")!))
        XCTAssertThrowsError(try s.code(from: URL(string: "radiancemusic://signed-in?error=access_denied&error_description=Banned&state=st")!)) {
            XCTAssertEqual(($0 as? Plain)?.words, "Banned")
        }
        XCTAssertNotEqual(SignIn(), SignIn())
        XCTAssertEqual("\(Account(token: "rmu_secret", name: "Ana", email: "a@b.c"))", "Account")
    }

    func testSizesAsPhpCountsThem() {
        XCTAssertEqual(Wired.size(["a": "b/ñ"]), #"{"a":"b\/\u00f1"}"#.count)
        XCTAssertEqual(Wired.size(["n": 12, "l": ["x", true]]), #"{"n":12,"l":["x",true]}"#.count)
        XCTAssertEqual(Wired.size("🎵"), 14)
    }

    func testAServersNameTravels() {
        var t = Track(source: .server, id: "https://s.example/files/a.flac", title: "T", artist: "A")
        XCTAssertNil(t.json["server"])
        t.server = .init(id: "s1", name: "Bassi's server")
        XCTAssertEqual(Track.from(json: t.json)?.server, t.server)
    }
}
