import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/** An answer of the account's API. */
public struct Answer: Sendable {
    public let code: Int
    public let body: JSON?
    /** The server's clock (its Date header). */
    public let date: Date?

    public init(code: Int, body: JSON?, date: Date? = nil) {
        self.code = code
        self.body = body
        self.date = date
    }
}

/** The account's API, as LibrarySync asks it (the tests put a small server of their own in its place). */
public protocol LibraryAPI: Sendable {
    /** GET /api/music/library: what changed after [since], a page at a time. */
    func pull(token: String, since: Int64, page: String?) async throws -> Answer
    /** POST /api/music/library: changes made here. */
    func push(token: String, _ body: JSON) async throws -> Answer
    /** POST /api/music/token: a sign-in's one-time code for this iPhone's token. */
    func trade(code: String, verifier: String) async throws -> Answer
    /** DELETE /api/music/token: this iPhone's token stops working. */
    func signOut(token: String) async throws -> Answer
}

/** admin.radianceph.com's (radianceph's MusicLibraryController and MusicAccountController). */
public struct AdminAPI: LibraryAPI {
    let base: String
    public init(_ base: String = Report.admin) { self.base = base }

    public func pull(token: String, since: Int64, page: String?) async throws -> Answer {
        var q = ["since": "\(since)"]
        if let page { q["page"] = page }
        return try await ask("GET", Http.url("\(base)/api/music/library", q), token: token)
    }

    public func push(token: String, _ body: JSON) async throws -> Answer {
        try await ask("POST", URL(string: "\(base)/api/music/library"), token: token, body)
    }

    public func trade(code: String, verifier: String) async throws -> Answer {
        try await ask("POST", URL(string: "\(base)/api/music/token"), token: nil, ["code": .string(code), "code_verifier": .string(verifier)])
    }

    public func signOut(token: String) async throws -> Answer {
        try await ask("DELETE", URL(string: "\(base)/api/music/token"), token: token)
    }

    private func ask(_ method: String, _ url: URL?, token: String?, _ body: JSON? = nil) async throws -> Answer {
        guard let url else { throw Plain(Errors.something, "bad address") }
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.httpMethod = method
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue("RadianceMusic-iOS", forHTTPHeaderField: "User-Agent")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.httpBody = body.data()
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, h) = try await Http.send(r)
        return Answer(code: h.statusCode, body: JSON.parse(data), date: h.value(forHTTPHeaderField: "Date").flatMap(AdminAPI.date))
    }

    /** "Tue, 29 Dec 2026 14:05:35 GMT" */
    static func date(_ header: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: header)
    }
}
