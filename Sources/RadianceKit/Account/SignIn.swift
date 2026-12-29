import Foundation

/**
 * Signing in to your Radiance account in the browser, as the computer app does (engine/src/feedback.rs): the admin's
 * /music/sign-in goes on to Google and comes back to radiancemusic://signed-in with a one-time code, traded here for
 * this iPhone's token. PKCE: only this app can trade the code. The state: only an answer to this sign-in is taken.
 */
public struct SignIn: Equatable, Sendable {
    public static let scheme = "radiancemusic"
    static let address = "radiancemusic://signed-in"

    let verifier: String
    let state: String

    public init() {
        self.init(verifier: SignIn.random(64), state: SignIn.random(43))
    }

    init(verifier: String, state: String) {
        self.verifier = verifier
        self.state = state
    }

    /** The page to open. */
    public func url(_ base: String = Report.admin) -> URL? {
        Http.url("\(base)/music/sign-in", ["code_challenge": SignIn.challenge(verifier), "code_challenge_method": "S256",
                                           "state": state, "redirect_uri": SignIn.address])
    }

    /** The one-time code in the address the browser came back to. Nil: the person cancelled. */
    public func code(from back: URL) throws -> String? {
        let items = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        guard back.absoluteString.hasPrefix(SignIn.address), value("state") == state else {
            throw Plain("That sign-in wasn't the one this app started. Try again.", "wrong state")
        }
        if let error = value("error") {
            let why = value("error_description")
            // "Sign-in was cancelled." is the person's own doing; a refusal has its own words
            if error == "access_denied", why == nil || why == "Sign-in was cancelled." { return nil }
            throw Plain(why ?? "The sign-in didn't finish. Try again.", error)
        }
        guard let code = value("code") else { throw Plain("The sign-in didn't finish. Try again.", "no code") }
        return code
    }

    static func challenge(_ verifier: String) -> String {
        Data(SHA256.digest(Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /** Letters and digits from the system's secure random numbers. */
    static func random(_ n: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var g = SystemRandomNumberGenerator()
        return String((0..<n).map { _ in letters.randomElement(using: &g)! })
    }
}

/** Who is signed in on this iPhone, with its token (kept in the Keychain, never in a log or a report). */
public struct Account: Equatable, Sendable, CustomStringConvertible {
    public let token: String
    public let name: String
    public let email: String

    public init(token: String, name: String, email: String) {
        self.token = token
        self.name = name
        self.email = email
    }

    /** Without the token, so it can't end up in a log. */
    public var description: String { "Account" }

    public var json: JSON { ["token": .string(token), "name": .string(name), "email": .string(email)] }

    public static func from(_ o: JSON?) -> Account? {
        guard let t = o?["token"]?.string, !t.isEmpty else { return nil }
        return Account(token: t, name: o?["name"]?.string ?? "", email: o?["email"]?.string ?? "")
    }
}
