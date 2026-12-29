import Foundation
import Observation

/**
 * Your playlists on this iPhone (the computer app's: make, rename, delete, add, take out, move). Each change is kept
 * with its time and "not sent yet", for the account (LibrarySync). A deleted one stays as a mark until the account
 * knows. Kept in playlists.json.
 */
@MainActor
@Observable
public final class Playlists {
    nonisolated static let mostSongs = 5_000
    nonisolated static let most = 500
    nonisolated static let mostName = 100

    struct Kept: Equatable {
        var row: PlaylistRow
        var sent = false
        /** The account has heard of it, or may have (one that can't have needs no mark when it's deleted). */
        var known = false
    }

    @ObservationIgnored let file: URL
    private var kept: [Kept]
    /** A change was made here (the sync sends it). */
    @ObservationIgnored public var onChange: () -> Void = {}
    /** Now, in the server's time (LibrarySync keeps the difference). */
    @ObservationIgnored public var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    public init(dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("playlists.json")
        kept = ((try? Data(contentsOf: file)).flatMap { JSON.parse($0)?.array } ?? []).compactMap { o in
            PlaylistRow.from(o).map { Kept(row: $0, sent: o["sent"]?.bool ?? false, known: o["known"]?.bool ?? false) }
        }
    }

    /** The playlists, by name (the same order on every device). */
    public var list: [PlaylistRow] {
        kept.map(\.row).filter(\.isHere).sorted { a, b in
            let x = Library.fileKey(a.name), y = Library.fileKey(b.name)
            return (x.0, x.1, a.uid) < (y.0, y.1, b.uid)
        }
    }

    public func byId(_ uid: String) -> PlaylistRow? { kept.first { $0.row.uid == uid && $0.row.isHere }?.row }

    /** A name as it's kept: one line, no spaces around it, at most 100 letters; nil when nothing's left. */
    public nonisolated static func tidy(_ name: String) -> String? {
        let one = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let s = Wired.short(one, mostName).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    /** Makes one, with [songs] in it. Nil: no name, or there are too many playlists already. */
    @discardableResult
    public func create(_ name: String, _ songs: [Track] = []) -> String? {
        guard let n = Playlists.tidy(name), list.count < Playlists.most else { return nil }
        let row = PlaylistRow(uid: UUID().uuidString, name: n, songs: songs.map { PlaylistSong($0) }, changedAt: now())
        kept.append(Kept(row: row))
        changed()
        return row.uid
    }

    public func rename(_ uid: String, _ name: String) {
        guard let n = Playlists.tidy(name) else { return }
        edit(uid) { $0.name = n }
    }

    /** Adds a song at the end, once (as the computer does). True: it's added. */
    @discardableResult
    public func add(_ t: Track, to uid: String) -> Bool {
        guard let p = byId(uid), p.songs.count < Playlists.mostSongs, !p.songs.contains(where: { $0.key == t.key }) else { return false }
        edit(uid) { $0.songs.append(PlaylistSong(t)) }
        return true
    }

    public func remove(_ keys: Set<String>, from uid: String) {
        edit(uid) { $0.songs.removeAll { keys.contains($0.key) } }
    }

    /**
     * Moves the shown songs at [from] to stand before the shown one at [to] (a list's onMove). Songs this app can't
     * show keep their places among the others.
     */
    public func move(_ uid: String, from: IndexSet, to: Int) {
        edit(uid) { p in
            let shown = p.songs.filter { $0.track != nil }
            let moving = from.filter { shown.indices.contains($0) }.map { shown[$0] }
            let staying = shown.enumerated().filter { !from.contains($0.offset) }
            var order = staying.map(\.element)
            order.insert(contentsOf: moving, at: staying.filter { $0.offset < to }.count)
            var next = order.makeIterator()
            p.songs = p.songs.map { $0.track == nil ? $0 : next.next()! }
        }
    }

    public func delete(_ uid: String) {
        guard let i = kept.firstIndex(where: { $0.row.uid == uid && $0.row.isHere }) else { return }
        if kept[i].known {
            kept[i].row.goneAt = max(now(), kept[i].row.changedAt)
            kept[i].row.songs = []
            kept[i].sent = false
        } else {
            kept.remove(at: i)
        }
        changed()
    }

    private func edit(_ uid: String, _ change: (inout PlaylistRow) -> Void) {
        guard let i = kept.firstIndex(where: { $0.row.uid == uid && $0.row.isHere }) else { return }
        var row = kept[i].row
        change(&row)
        guard row != kept[i].row else { return }
        row.changedAt = max(now(), row.changedAt + 1, (row.goneAt ?? 0) + 1)
        kept[i].row = row
        kept[i].sent = false
        changed()
    }

    // MARK: - the account's side

    func unsent() -> [PlaylistRow] { kept.filter { !$0.sent }.map(\.row) }

    /** It's on its way up: from here the account may have it, even if its answer is lost. */
    func sending(_ uid: String) {
        guard let i = kept.firstIndex(where: { $0.row.uid == uid && !$0.known }) else { return }
        kept[i].known = true
        save()
    }

    /** The account has these: unless changed here meanwhile, nothing's left to send of them. */
    func markSent(_ rows: [PlaylistRow]) {
        for r in rows {
            guard let i = kept.firstIndex(where: { $0.row.uid == r.uid }) else { continue }
            kept[i].known = true
            if kept[i].row == r { kept[i].sent = true }
        }
        save()
    }

    /** What changed on another device. */
    func apply(_ rows: [PlaylistRow]) {
        if rows.isEmpty { return }
        for r in rows {
            if let i = kept.firstIndex(where: { $0.row.uid == r.uid }) {
                var m = PlaylistRow.merge(kept[i].row, r)
                // changed on two devices in the same moment: the account's is kept, as on every other device
                if r.changedAt == kept[i].row.changedAt, !r.says(kept[i].row) { m.name = r.name; m.songs = r.songs }
                kept[i].known = true
                if m.changedAt == r.changedAt && m.goneAt == r.goneAt { kept[i].sent = true }
                if m != kept[i].row { kept[i].row = m }
            } else {
                kept.append(Kept(row: r, sent: true, known: true))
            }
        }
        save()
    }

    /** What waits to be sent was timed by a clock [ms] behind the server's: its times are put right. */
    func shift(_ ms: Int64) {
        for i in kept.indices where !kept[i].sent {
            kept[i].row.changedAt += ms
            kept[i].row.goneAt = kept[i].row.goneAt.map { $0 + ms }
        }
        save()
    }

    /** Another account signs in: everything here goes up to it; what was deleted before isn't its business. */
    func startOver() {
        kept = kept.filter(\.row.isHere).map { Kept(row: $0.row) }
        save()
    }

    private func changed() { save(); onChange() }

    private func save() {
        let a: [JSON] = kept.map { k in
            guard case .object(var o) = k.row.json else { return .null }
            o["sent"] = .bool(k.sent)
            o["known"] = .bool(k.known)
            return .object(o)
        }
        try? JSON.array(a).data().write(to: file, options: .atomic)
    }
}
