import AuthenticationServices
import RadianceKit
import Security
import UIKit

/** The signed-in account, in this iPhone's Keychain (never in a file, a backup to another phone, or a log). */
enum AccountKeep {
    private static let place: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.radianceadm.music.account",
        kSecAttrAccount as String: "radiance",
    ]

    static func read() -> Account? {
        var q = place
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return Account.from(JSON.parse(d))
    }

    @discardableResult
    static func write(_ a: Account) -> Bool {
        SecItemDelete(place as CFDictionary)
        var q = place
        q[kSecValueData as String] = a.json.data()
        // readable while music plays with the screen locked, on this iPhone only
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func forget() { SecItemDelete(place as CFDictionary) }
}

/**
 * The sign-in page in the iPhone's own browser sheet (ASWebAuthenticationSession): it needs nothing from Apple's paid
 * programme, and hands radiancemusic://signed-in back to this app alone.
 */
@MainActor
final class SignInSheet: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    /** The address the browser came back to; nil: closed by the person. */
    func open(_ url: URL) async throws -> URL? {
        defer { session = nil }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL?, Error>) in
            // answered once: a session that can't start may say so both ways
            var waiting: CheckedContinuation<URL?, Error>? = cont
            func answer(_ r: Result<URL?, Error>) { waiting?.resume(with: r); waiting = nil }
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: SignIn.scheme) { back, error in
                DispatchQueue.main.async {
                    if let back { return answer(.success(back)) }
                    if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return answer(.success(nil)) }
                    answer(.failure(Plain("The sign-in page didn't open. Try again.", error.map { "\($0)" })))
                }
            }
            s.presentationContextProvider = self
            session = s
            if !s.start() { answer(.failure(Plain("The sign-in page didn't open. Try again.", "didn't start"))) }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}

// MARK: - keeping in step (AppModel's side of LibrarySync)

extension AppModel {
    /** Signs in with Google in the browser sheet, then both lists come together. */
    func signIn() async {
        guard !signingIn else { return }
        signingIn = true
        signInProblem = nil
        defer { signingIn = false }
        do {
            let s = SignIn()
            guard let page = s.url(), let back = try await signInSheet.open(page), let code = try s.code(from: back) else { return }
            let who = try await sync.finish(s, code: code)
            if !AccountKeep.write(who) { Log.say("account", "the Keychain didn't keep the sign-in") }
            Log.say("account", "signed in")
            await sync.sync(online: online)
        } catch {
            signInProblem = Errors.say(error, online: online)
            Log.say("account", "sign-in failed: \((error as? Plain)?.detail ?? "\(type(of: error))")")
        }
    }

    func signOut() async {
        await sync.signOut()
        tell("Signed out. Your Liked Songs and playlists stay on this iPhone.")
    }

    /** Asked to sync now; [soon]: 2 seconds after the last change, so a few go together. */
    func syncNow() { Task { await sync.sync(online: online) } }

    func syncSoon() {
        guard sync.account != nil else { return }
        syncing?.cancel()
        syncing = Task {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
            syncNow()
        }
    }

    /** While the app is open: at once, then every 5 minutes. */
    func keepSyncing() async {
        while !Task.isCancelled {
            if sync.account != nil { await sync.sync(online: online) }
            try? await Task.sleep(for: .seconds(300))
        }
    }

    /** A server's song from another device, whose server this iPhone hasn't joined: it can't play or be saved here. */
    func away(_ t: Track) -> Bool {
        guard t.source == .server, servers.of(t) == nil else { return false }
        return paths.file(t.file).map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
    }
}
