import RadianceKit
import SwiftUI

/** Settings → Account: sign in so Liked Songs and playlists are on every device; signed in, how the syncing goes. */
struct AccountSection: View {
    @Environment(AppModel.self) private var app
    @State private var leaving = false

    var body: some View {
        Section {
            if let who = app.sync.account {
                VStack(alignment: .leading, spacing: 3) {
                    Text(who.name.isEmpty ? who.email : who.name).font(.system(size: 16, weight: .semibold))
                    if !who.name.isEmpty { Text(who.email).font(.system(size: 13)).foregroundStyle(Brand.dim) }
                }
                // "2 minutes ago" stays right while Settings is open
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text(words).font(.system(size: 13)).foregroundStyle(problem ? Brand.heart : Brand.dim)
                }
                Button { app.syncNow() } label: {
                    HStack {
                        Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                        if app.sync.state == .syncing { Spacer(); ProgressView() }
                    }
                }
                .disabled(app.sync.state == .syncing || !app.online)
                Button(role: .destructive) { leaving = true } label: { Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right") }
                    .confirmationDialog("Sign out?", isPresented: $leaving, titleVisibility: .visible) {
                        Button("Sign out", role: .destructive) { Task { await app.signOut() } }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Your Liked Songs and playlists stay on this iPhone. They stop following your other devices.")
                    }
            } else {
                Button { Task { await app.signIn() } } label: {
                    HStack {
                        Label("Sign in with Google", systemImage: "person.crop.circle")
                        if app.signingIn { Spacer(); ProgressView() }
                    }
                }
                .disabled(app.signingIn || !app.online)
                if let p = app.signInProblem { Text(p).font(.system(size: 13)).foregroundStyle(Brand.heart) }
                if !app.online { Text(Errors.offline).font(.system(size: 13)).foregroundStyle(Brand.dim) }
            }
        } header: {
            Text("Account")
        } footer: {
            if app.sync.account == nil { Text("Sign in to keep your Liked Songs and playlists on every device.") }
        }
    }

    private var problem: Bool { if case .problem = app.sync.state { return true }; return false }

    private var words: String {
        switch app.sync.state {
        case .signedOut: return ""
        case .waiting: return app.online ? "Not synced yet" : "Waiting for internet"
        case .syncing: return "Syncing…"
        case .synced(let at): return Date().timeIntervalSince(at) < 60 ? "Synced just now" : "Synced \(at.formatted(.relative(presentation: .named)))"
        case .problem(let why): return why
        }
    }
}
