import RadianceKit
import SwiftUI

/** Which playlist to open. */
struct PlaylistPick: Hashable { let uid: String }

/** Asks for a playlist's name: a new one's, or another for one there is. */
struct AskName: ViewModifier {
    let title: String
    let done: String
    @Binding var shown: Bool
    @Binding var name: String
    let onDone: (String) -> Void

    func body(content: Content) -> some View {
        content.alert(title, isPresented: $shown) {
            // a name of your own making: nothing for the iPhone to fill in
            TextField("Name", text: $name).textInputAutocapitalization(.sentences).submitLabel(.done)
            Button(done) { onDone(name) }.disabled(Playlists.tidy(name) == nil)
            Button("Cancel", role: .cancel) {}
        }
    }
}

/** A playlist's picture: its first song's cover. */
struct PlaylistCover: View {
    let playlist: PlaylistRow
    var size: CGFloat = 52

    var body: some View {
        if let t = playlist.songs.lazy.compactMap(\.track).first {
            CoverView(track: t, size: size)
        } else {
            Image(systemName: "music.note.list").font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(Brand.dim)
                .frame(width: size, height: size)
                .background(Brand.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

/** Library → Playlists: make one, open one, hold one to rename or delete it. */
struct PlaylistList: View {
    @Environment(AppModel.self) private var app
    @State private var making = false
    @State private var name = ""
    @State private var renaming: PlaylistRow?
    @State private var deleting: PlaylistRow?

    var body: some View {
        let lists = app.playlists.list
        VStack(alignment: .leading, spacing: 4) {
            Button { name = ""; making = true } label: { Label("New playlist", systemImage: "plus").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.bottom, 8)
                .modifier(AskName(title: "New playlist", done: "Create", shown: $making, name: $name) { n in
                    if app.playlists.create(n) == nil { app.tell("You have as many playlists as Radiance Music keeps.") }
                })
            if lists.isEmpty {
                Note("Playlists you make show here. Hold a song and choose Add to playlist to put it in one.")
            }
            ForEach(lists) { p in
                NavigationLink(value: PlaylistPick(uid: p.uid)) {
                    HStack(spacing: 12) {
                        PlaylistCover(playlist: p)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                            Text(songCount(p.songs.count)).font(.system(size: 13)).foregroundStyle(Brand.dim)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Brand.dim)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button { name = p.name; renaming = p } label: { Label("Rename", systemImage: "pencil") }
                    Button(role: .destructive) { deleting = p } label: { Label("Delete playlist", systemImage: "trash") }
                }
            }
        }
        .modifier(AskName(title: "Rename playlist", done: "Rename", shown: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), name: $name) { n in
            if let p = renaming { app.playlists.rename(p.uid, n) }
        })
        .modifier(DeletePlaylist(asking: $deleting) {})
    }
}

/** "Delete this playlist?": its songs stay in Liked Songs. */
struct DeletePlaylist: ViewModifier {
    @Environment(AppModel.self) private var app
    @Binding var asking: PlaylistRow?
    let onDeleted: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Delete “\(asking?.name ?? "")”?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                                   titleVisibility: .visible, presenting: asking) { p in
            Button("Delete playlist", role: .destructive) { app.playlists.delete(p.uid); onDeleted() }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(app.sync.account == nil ? "The songs you liked stay in Liked Songs." : "It goes from your other devices too. The songs you liked stay in Liked Songs.")
        }
    }
}

/** One playlist: Play and Shuffle; Edit moves songs and takes them out. */
struct PlaylistView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let uid: String
    @State private var renaming = false
    @State private var name = ""
    @State private var deleting: PlaylistRow?

    var body: some View {
        let p = app.playlists.byId(uid)
        let songs = (p?.tracks ?? []).map(app.library.best)
        // a song on a server this iPhone hasn't joined is shown, and passed over when the list plays
        let playable = songs.filter { !app.away($0) }
        List {
            if let p {
                VStack(alignment: .leading, spacing: 12) {
                    PlaylistCover(playlist: p, size: 120)
                    Text(p.name).font(.system(size: 28, weight: .heavy)).foregroundStyle(.white)
                    Text(songCount(songs.count)).font(.system(size: 14)).foregroundStyle(Brand.dim)
                    if !playable.isEmpty {
                        HStack(spacing: 10) {
                            Button { app.player.play(playable, 0) } label: { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity) }
                                .buttonStyle(.borderedProminent)
                            Button { app.player.play(playable.shuffled(), 0) } label: { Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity) }
                                .buttonStyle(.bordered).tint(.white)
                        }
                        .controlSize(.large)
                    }
                }
                .listRowBackground(Brand.night).listRowSeparator(.hidden)
                if songs.isEmpty {
                    Note("No songs yet. Hold a song anywhere and choose Add to playlist.").listRowBackground(Brand.night).listRowSeparator(.hidden)
                }
                ForEach(songs, id: \.key) { t in
                    TrackRow(track: t, onPlay: { app.player.play(playable, playable.firstIndex { $0.key == t.key } ?? 0) }) { HeartButton(track: t) }
                        .listRowBackground(Brand.night)
                }
                .onMove { app.playlists.move(uid, from: $0, to: $1) }
                .onDelete { at in app.playlists.remove(Set(at.map { songs[$0].key }), from: uid) }
            } else {
                Note("This playlist was deleted.").listRowBackground(Brand.night).listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Brand.night)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let p {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !songs.isEmpty { EditButton() }
                    Menu {
                        Button { name = p.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) { deleting = p } label: { Label("Delete playlist", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Playlist options") }
                }
            }
        }
        .modifier(AskName(title: "Rename playlist", done: "Rename", shown: $renaming, name: $name) { app.playlists.rename(uid, $0) })
        .modifier(DeletePlaylist(asking: $deleting) { dismiss() })
    }
}

/** A song's menu → Add to playlist: pick one, or make a new one with the song in it. */
struct AddToPlaylist: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let track: Track
    @State private var making = false
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                Button { name = ""; making = true } label: { Label("New playlist", systemImage: "plus") }
                    .listRowBackground(Brand.sheet)
                ForEach(app.playlists.list) { p in
                    let has = p.songs.contains { $0.key == track.key }
                    Button { add(to: p) } label: {
                        HStack(spacing: 12) {
                            PlaylistCover(playlist: p, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                                Text(has ? "Already in it" : songCount(p.songs.count)).font(.system(size: 13)).foregroundStyle(Brand.dim)
                            }
                            Spacer(minLength: 4)
                            if has { Image(systemName: "checkmark").foregroundStyle(Brand.orange) }
                        }
                    }
                    .disabled(has)
                    .listRowBackground(Brand.sheet)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Brand.sheet)
            .navigationTitle("Add to playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { dismiss() } } }
            .modifier(AskName(title: "New playlist", done: "Create", shown: $making, name: $name) { n in
                if app.playlists.create(n, [track]) == nil { app.tell("You have as many playlists as Radiance Music keeps.") } else { said(n) }
                dismiss()
            })
        }
        .presentationDetents([.medium, .large])
    }

    private func add(to p: PlaylistRow) {
        if app.playlists.add(track, to: p.uid) { said(p.name) } else { app.tell("“\(p.name)” is full.") }
        dismiss()
    }

    private func said(_ list: String) { app.tell("Added “\(track.title)” to \(Playlists.tidy(list) ?? list).") }
}
