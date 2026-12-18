import Foundation
import CryptoKit

// Agent hooks: one door through which a cloud agent (Claude Duet, a ChatGPT dot) reads Alfred.
//
// Neither product takes a webhook or an API key from a private server. What both take is a remote
// MCP server reached over streamable HTTP and signed in to with OAuth 2.1 + PKCE. So this file is
// exactly that, and nothing more:
//
//   GET  /.well-known/oauth-protected-resource      where to sign in
//   GET  /.well-known/oauth-authorization-server    how to sign in
//   POST /oauth/register                            an agent introduces itself (RFC 7591)
//   GET  /oauth/authorize  →  POST                  you type the Alfred passcode, once per agent
//   POST /oauth/token                               code → token, refresh → token
//   POST /mcp                                       initialize, tools/list, tools/call
//
// Three rules it keeps:
//   1. Off until switched on. With hooks off every path above is a 404.
//   2. A request that arrives on the public hostname may touch these paths and no others. The
//      web app, the passcode query parameter and the whole of /api stay on the Mac.
//   3. Reading is the default. The two tools that change anything (add a to-do, tick one off)
//      are not even listed until writing is switched on. No tool sends a message to anyone.

// MARK: - Store

final class AgentHookStore {
    static let shared = AgentHookStore()

    struct Client: Codable {
        var id: String
        var name: String
        var redirectUris: [String]
        var createdAt: Date
        var lastUsedAt: Date?
        var authorised: Bool
        var calls: Int
    }

    struct Grant: Codable {
        var clientId: String
        var accessHash: String
        var accessExpires: Date
        var refreshHash: String
        var refreshExpires: Date
    }

    struct State: Codable {
        var enabled: Bool
        var publicURL: String
        var writeEnabled: Bool
        var clients: [String: Client]
        var grants: [Grant]
    }

    struct PendingCode {
        let clientId: String
        let redirectUri: String
        let challenge: String
        let expires: Date
    }

    static let accessLifetime: TimeInterval = 60 * 60
    static let refreshLifetime: TimeInterval = 30 * 24 * 60 * 60
    static let maxClients = 25

    private let lock = NSLock()
    private var state: State
    private var codes: [String: PendingCode] = [:]
    private var failures = 0
    private var lockedUntil = Date.distantPast
    private let path = AlfredPaths.data("agent_hooks.json")

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = FileManager.default.contents(atPath: path),
           let saved = try? decoder.decode(State.self, from: data) {
            state = saved
        } else {
            state = State(enabled: false, publicURL: "", writeEnabled: false, clients: [:], grants: [])
        }
    }

    /// Call with the lock held.
    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        let url = URL(fileURLWithPath: path)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // ── settings ──

    var enabled: Bool { locked { state.enabled } }
    var writeEnabled: Bool { locked { state.writeEnabled } }
    var publicURL: String { locked { state.publicURL } }

    /// The hostname the outside world reaches Alfred on, lowercased, or nil when none is set.
    var publicHost: String? {
        let raw = publicURL
        guard !raw.isEmpty, let host = URLComponents(string: raw)?.host else { return nil }
        return host.lowercased()
    }

    func set(enabled: Bool?, publicURL: String?, writeEnabled: Bool?) {
        locked {
            if let e = enabled { state.enabled = e }
            if let u = publicURL { state.publicURL = u }
            if let w = writeEnabled { state.writeEnabled = w }
            save()
        }
    }

    func summary() -> [String: Any] {
        locked {
            let iso = ISO8601DateFormatter()
            let rows: [[String: Any]] = state.clients.values
                .sorted { $0.createdAt < $1.createdAt }
                .map { c in
                    [
                        "id": c.id,
                        "name": c.name,
                        "authorised": c.authorised,
                        "created_at": iso.string(from: c.createdAt),
                        "last_used_at": c.lastUsedAt.map { iso.string(from: $0) } ?? "",
                        "calls": c.calls
                    ]
                }
            return [
                "enabled": state.enabled,
                "public_url": state.publicURL,
                "write_enabled": state.writeEnabled,
                "agents": rows
            ]
        }
    }

    // ── clients ──

    func register(name: String, redirectUris: [String]) -> Client? {
        locked {
            if state.clients.count >= Self.maxClients {
                // Anyone can introduce themselves; only you can let one in. Strangers that never
                // got past the passcode page are the first to go.
                let cutoff = Date().addingTimeInterval(-3600)
                state.clients = state.clients.filter { $0.value.authorised || $0.value.createdAt > cutoff }
            }
            guard state.clients.count < Self.maxClients else { return nil }
            let client = Client(id: "alfred-" + Self.randomToken(bytes: 12), name: name, redirectUris: redirectUris,
                                createdAt: Date(), lastUsedAt: nil, authorised: false, calls: 0)
            state.clients[client.id] = client
            save()
            return client
        }
    }

    func client(_ id: String) -> Client? { locked { state.clients[id] } }

    @discardableResult
    func revoke(clientId: String) -> Bool {
        locked {
            let existed = state.clients.removeValue(forKey: clientId) != nil
            state.grants.removeAll { $0.clientId == clientId }
            save()
            return existed
        }
    }

    // ── the passcode page ──

    /// Seconds left on the lock, or 0 when the passcode may be tried.
    func lockRemaining() -> Int {
        locked { max(0, Int(lockedUntil.timeIntervalSinceNow.rounded(.up))) }
    }

    func recordPasscode(correct: Bool) {
        locked {
            if correct {
                failures = 0
            } else {
                failures += 1
                // Five wrong guesses lock the page for fifteen minutes; each one after, again.
                if failures >= 5 { lockedUntil = Date().addingTimeInterval(15 * 60) }
            }
        }
    }

    // ── codes and tokens ──

    func issueCode(clientId: String, redirectUri: String, challenge: String) -> String {
        locked {
            let now = Date()
            codes = codes.filter { $0.value.expires > now }
            let code = Self.randomToken(bytes: 32)
            codes[code] = PendingCode(clientId: clientId, redirectUri: redirectUri, challenge: challenge,
                                      expires: now.addingTimeInterval(300))
            state.clients[clientId]?.authorised = true
            save()
            return code
        }
    }

    /// A code is good once.
    func redeemCode(_ code: String) -> PendingCode? {
        locked {
            guard let pending = codes.removeValue(forKey: code), pending.expires > Date() else { return nil }
            return pending
        }
    }

    func issueTokens(clientId: String) -> (access: String, refresh: String) {
        locked {
            let access = Self.randomToken(bytes: 32)
            let refresh = Self.randomToken(bytes: 32)
            let now = Date()
            state.grants.removeAll { $0.clientId == clientId || $0.refreshExpires <= now }
            state.grants.append(Grant(clientId: clientId,
                                      accessHash: Self.hash(access),
                                      accessExpires: now.addingTimeInterval(Self.accessLifetime),
                                      refreshHash: Self.hash(refresh),
                                      refreshExpires: now.addingTimeInterval(Self.refreshLifetime)))
            save()
            return (access, refresh)
        }
    }

    /// The client a refresh token belongs to, if the token is live.
    func clientForRefresh(_ refresh: String) -> String? {
        locked {
            let h = Self.hash(refresh)
            return state.grants.first { $0.refreshHash == h && $0.refreshExpires > Date() }?.clientId
        }
    }

    /// The agent behind an access token, and a note that it called.
    func clientForAccess(_ access: String, countCall: Bool) -> Client? {
        locked {
            let h = Self.hash(access)
            guard let grant = state.grants.first(where: { $0.accessHash == h && $0.accessExpires > Date() }),
                  var client = state.clients[grant.clientId] else { return nil }
            if countCall {
                client.lastUsedAt = Date()
                client.calls += 1
                state.clients[client.id] = client
                save()
            }
            return client
        }
    }

    // ── primitives ──

    static func randomToken(bytes count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// PKCE, S256: base64url(sha256(verifier)) must equal the challenge sent at the start.
    static func pkceMatches(verifier: String, challenge: String) -> Bool {
        let digest = Data(SHA256.hash(data: Data(verifier.utf8)))
        return sameBytes(base64URL(digest), challenge)
    }

    /// Compares every byte whatever the first difference, so timing says nothing.
    static func sameBytes(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = UInt8(x.count == y.count ? 0 : 1)
        for i in 0..<max(x.count, y.count) {
            diff |= (i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0)
        }
        return diff == 0
    }
}

// MARK: - Tools

/// What an agent may ask of Alfred. Each read tool is an existing screen of the app, served by
/// the same route the app calls, so the agent sees what you see and nothing the app does not show.
enum AgentHookTools {
    struct Tool {
        let name: String
        let title: String
        let description: String
        let path: String
        let args: [(name: String, description: String, required: Bool)]
        let writes: Bool
    }

    static let all: [Tool] = [
        Tool(name: "alfred_now", title: "What needs you now",
             description: "The Now screen of Alfred, the user's personal chief of staff: what needs them right now, today's agenda, and a glance at their active fronts (workstreams). Start here.",
             path: "/api/v2/now", args: [], writes: false),
        Tool(name: "alfred_agenda", title: "Agenda",
             description: "The user's agenda for today from their calendars, as Alfred shows it.",
             path: "/api/v2/agenda", args: [], writes: false),
        Tool(name: "alfred_todos", title: "To-do list",
             description: "The user's to-do list in Alfred: what is theirs to do, what they are waiting on from others, and what Alfred suggests. Each to-do carries an id, a due date when it has one, the person it concerns and why it is on the list.",
             path: "/api/v2/todos", args: [], writes: false),
        Tool(name: "alfred_fronts", title: "Fronts",
             description: "The user's active fronts: the handful of workstreams they are pushing on now, each with its state and open to-dos.",
             path: "/api/v2/fronts", args: [], writes: false),
        Tool(name: "alfred_front", title: "One front",
             description: "One front in full: its to-dos, what is being waited on, and its recent log. Takes an id from alfred_fronts.",
             path: "/api/v2/fronts/front",
             args: [("id", "The front's id, from alfred_fronts.", true)], writes: false),
        Tool(name: "alfred_people", title: "People",
             description: "The people the user is in the middle of something with, as Alfred's People tab lists them.",
             path: "/api/v2/people", args: [], writes: false),
        Tool(name: "alfred_person", title: "One person",
             description: "What is open between the user and one person: to-dos owed either way and upcoming meetings.",
             path: "/api/v2/people/person",
             args: [("name", "The person's name, as alfred_people gives it.", true)], writes: false),
        Tool(name: "alfred_add_todo", title: "Add a to-do",
             description: "Add a to-do to the user's list in Alfred. It is marked as added by this agent. Use only when the user asked for it.",
             path: "",
             args: [("title", "The to-do, in the user's words, as one short line.", true),
                    ("due", "Due date as YYYY-MM-DD.", false),
                    ("person", "The person it concerns.", false)],
             writes: true),
        Tool(name: "alfred_complete_todo", title: "Tick off a to-do",
             description: "Mark one to-do done. Takes an id from alfred_todos. Use only when the user said it is done.",
             path: "",
             args: [("id", "The to-do's id, from alfred_todos.", true)], writes: true)
    ]

    static func listed(writeEnabled: Bool) -> [[String: Any]] {
        all.filter { writeEnabled || !$0.writes }.map { tool in
            var properties: [String: Any] = [:]
            for arg in tool.args { properties[arg.name] = ["type": "string", "description": arg.description] }
            return [
                "name": tool.name,
                "title": tool.title,
                "description": tool.description,
                "inputSchema": [
                    "type": "object",
                    "properties": properties,
                    "required": tool.args.filter { $0.required }.map { $0.name },
                    "additionalProperties": false
                ] as [String: Any],
                "annotations": [
                    "title": tool.title,
                    "readOnlyHint": !tool.writes,
                    "destructiveHint": false,
                    "idempotentHint": !tool.writes || tool.name == "alfred_complete_todo",
                    "openWorldHint": false
                ] as [String: Any]
            ]
        }
    }
}

// MARK: - HTTP

extension HTTPServer {

    private static let hookPaths: Set<String> = [
        "/mcp", "/oauth/register", "/oauth/authorize", "/oauth/token",
        "/.well-known/oauth-authorization-server", "/.well-known/oauth-protected-resource",
        "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server/mcp"
    ]
    private static let mcpVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private static let maxToolText = 80_000

    /// The answer to a request that belongs to the agent hooks, or nil when it is none of their
    /// business. Called before anything else looks at the request.
    func agentHookResponse(_ request: HTTPRequest) async -> HTTPResponse? {
        let store = AgentHookStore.shared
        let isHookPath = Self.hookPaths.contains(request.path)
        let fromOutside = store.enabled && isOnPublicHost(request)

        if !isHookPath {
            // The public hostname leads to the hooks and to nothing else on this machine.
            return fromOutside ? hookNotFound() : nil
        }
        guard store.enabled else { return hookNotFound() }

        switch (request.method, request.path) {
        case ("GET", "/.well-known/oauth-protected-resource"), ("GET", "/.well-known/oauth-protected-resource/mcp"):
            return HTTPResponse(statusCode: 200, body: [
                "resource": hookBase(request) + "/mcp",
                "authorization_servers": [hookBase(request)],
                "bearer_methods_supported": ["header"],
                "scopes_supported": ["alfred"]
            ])

        case ("GET", "/.well-known/oauth-authorization-server"), ("GET", "/.well-known/oauth-authorization-server/mcp"):
            let base = hookBase(request)
            return HTTPResponse(statusCode: 200, body: [
                "issuer": base,
                "authorization_endpoint": base + "/oauth/authorize",
                "token_endpoint": base + "/oauth/token",
                "registration_endpoint": base + "/oauth/register",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"],
                "scopes_supported": ["alfred"]
            ])

        case ("POST", "/oauth/register"):
            return hookRegister(request)
        case ("GET", "/oauth/authorize"):
            return hookAuthorizePage(fields: request.queryParams, error: nil)
        case ("POST", "/oauth/authorize"):
            return hookAuthorizeSubmit(request)
        case ("POST", "/oauth/token"):
            return hookToken(request)
        case ("POST", "/mcp"):
            return await hookMCP(request)
        case (_, "/mcp"):
            // No server-to-client stream and no sessions: every call stands alone.
            return HTTPResponse(statusCode: 405, headers: ["Allow": "POST"], body: ["error": "POST only"])
        default:
            return hookNotFound()
        }
    }

    /// Settings and the list of agents. Sits behind the ordinary Alfred sign-in, and — because of
    /// the rule above — can never be reached from the public hostname.
    func agentHookAdmin(_ request: HTTPRequest) -> HTTPResponse {
        let store = AgentHookStore.shared
        switch (request.method, request.path) {
        case ("GET", "/api/hooks/agents"):
            return HTTPResponse(statusCode: 200, body: hookStatus())

        case ("POST", "/api/hooks/agents"):
            let body = hookJSON(request)
            var url: String? = nil
            if let raw = body["public_url"] as? String {
                var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                while cleaned.hasSuffix("/") { cleaned.removeLast() }
                if !cleaned.isEmpty {
                    guard let parts = URLComponents(string: cleaned), parts.scheme == "https",
                          let host = parts.host?.lowercased(), parts.path.isEmpty, parts.port == nil || parts.port == 443 else {
                        return HTTPResponse(statusCode: 400, body: ["ok": false, "error": "public_url must look like https://alfred-hooks.example.com — https, port 443, no path"])
                    }
                    // This hostname gets locked down to the hooks. Point it at the name you open
                    // Alfred with and you lock yourself out of your own app.
                    if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") || host.first?.isNumber == true || host.contains(":") {
                        return HTTPResponse(statusCode: 400, body: ["ok": false, "error": "public_url needs a public hostname of its own, not localhost or an address"])
                    }
                }
                url = cleaned
            }
            store.set(enabled: body["enabled"] as? Bool, publicURL: url, writeEnabled: body["write_enabled"] as? Bool)
            return HTTPResponse(statusCode: 200, body: hookStatus())

        case ("POST", "/api/hooks/agents/revoke"):
            guard let id = (hookJSON(request)["id"] as? String) ?? request.queryParams["id"] else {
                return HTTPResponse(statusCode: 400, body: ["ok": false, "error": "id required"])
            }
            return HTTPResponse(statusCode: 200, body: ["ok": store.revoke(clientId: id)])

        default:
            return HTTPResponse(statusCode: 404, body: ["error": "Not found"])
        }
    }

    private func hookStatus() -> [String: Any] {
        var out = AgentHookStore.shared.summary()
        let url = AgentHookStore.shared.publicURL
        out["connector_url"] = url.isEmpty ? "" : url + "/mcp"
        out["tools"] = AgentHookTools.listed(writeEnabled: AgentHookStore.shared.writeEnabled).compactMap { $0["name"] as? String }
        return out
    }

    // ── plumbing ──

    private func hookNotFound() -> HTTPResponse {
        HTTPResponse(statusCode: 404, body: ["error": "Not found"])
    }

    private func isOnPublicHost(_ request: HTTPRequest) -> Bool {
        guard let publicHost = AgentHookStore.shared.publicHost else { return false }
        let named = [request.headers["host"], request.headers["x-forwarded-host"]].compactMap { $0 }
        return named.contains { value in
            let host = value.split(separator: ",").first.map(String.init) ?? value
            let bare = host.trimmingCharacters(in: .whitespaces).lowercased().split(separator: ":").first.map(String.init) ?? ""
            return bare == publicHost
        }
    }

    /// The address the agent knows this server by. Without a public URL (a local test) it is
    /// whatever host the request named.
    private func hookBase(_ request: HTTPRequest) -> String {
        let url = AgentHookStore.shared.publicURL
        if !url.isEmpty { return url }
        return "http://" + (request.headers["host"] ?? "127.0.0.1:\(agentHookPort)")
    }

    private func hookJSON(_ request: HTTPRequest) -> [String: Any] {
        guard let data = request.body, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private func hookForm(_ request: HTTPRequest) -> [String: String] {
        guard let data = request.body, let text = String(data: data, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode: (Substring) -> String = {
                $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0)
            }
            guard let key = parts.first else { continue }
            out[decode(key)] = parts.count > 1 ? decode(parts[1]) : ""
        }
        return out
    }

    private func oauthError(_ code: String, _ detail: String, status: Int = 400) -> HTTPResponse {
        HTTPResponse(statusCode: status, headers: ["Cache-Control": "no-store"],
                     body: ["error": code, "error_description": detail])
    }

    // ── registration ──

    private func hookRegister(_ request: HTTPRequest) -> HTTPResponse {
        let body = hookJSON(request)
        let uris = (body["redirect_uris"] as? [String]) ?? []
        guard !uris.isEmpty, uris.count <= 10, uris.allSatisfy(Self.redirectIsAcceptable) else {
            return oauthError("invalid_redirect_uri", "redirect_uris must be https (or http on localhost)")
        }
        let rawName = (body["client_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawName.isEmpty ? "Unnamed agent" : String(rawName.prefix(80))
        guard let client = AgentHookStore.shared.register(name: name, redirectUris: uris) else {
            return oauthError("temporarily_unavailable", "too many agents registered; revoke one in Alfred", status: 429)
        }
        return HTTPResponse(statusCode: 201, headers: ["Cache-Control": "no-store"], body: [
            "client_id": client.id,
            "client_name": client.name,
            "redirect_uris": client.redirectUris,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none"
        ])
    }

    private static func redirectIsAcceptable(_ uri: String) -> Bool {
        guard uri.count <= 500, let parts = URLComponents(string: uri), let host = parts.host, parts.fragment == nil else { return false }
        if parts.scheme == "https" { return true }
        return parts.scheme == "http" && (host == "localhost" || host == "127.0.0.1")
    }

    // ── the passcode page ──

    private static let authorizeFields = ["client_id", "redirect_uri", "state", "code_challenge", "code_challenge_method", "scope", "resource", "response_type"]

    private func hookAuthorizePage(fields: [String: String], error: String?) -> HTTPResponse {
        guard let client = fields["client_id"].flatMap({ AgentHookStore.shared.client($0) }) else {
            return hookPlainPage(status: 400, title: "Alfred does not know this agent", text: "Remove the connector in the agent's settings and add it again.")
        }
        guard let redirect = fields["redirect_uri"], client.redirectUris.contains(redirect) else {
            return hookPlainPage(status: 400, title: "This request is not right", text: "It asks Alfred to answer somewhere the agent did not register.")
        }
        guard fields["response_type"] == "code", fields["code_challenge_method"] == "S256",
              let challenge = fields["code_challenge"], challenge.count >= 43 else {
            return hookPlainPage(status: 400, title: "This request is not right", text: "The agent must sign in with a code and PKCE (S256).")
        }

        let esc = Self.hookEscape
        let hidden = Self.authorizeFields.compactMap { key in
            fields[key].map { "<input type=\"hidden\" name=\"\(key)\" value=\"\(esc($0))\">" }
        }.joined()
        let host = URLComponents(string: redirect)?.host ?? redirect
        let writes = AgentHookStore.shared.writeEnabled
        let can = writes
            ? "It will be able to read your agenda, to-dos, fronts and people, add a to-do and tick one off."
            : "It will be able to read your agenda, to-dos, fronts and people. It will not be able to change anything."
        let wait = AgentHookStore.shared.lockRemaining()
        let note = wait > 0
            ? "<p class=\"err\">Too many wrong passcodes. Try again in \((wait + 59) / 60) minutes.</p>"
            : (error.map { "<p class=\"err\">\(esc($0))</p>" } ?? "")

        let html = """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Let an agent read Alfred</title><style>
        body{margin:0;background:#F7F5F0;color:#1F1E1B;font:16px/1.5 -apple-system,Inter,system-ui,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center}
        main{background:#fff;border:1px solid #E6E1D7;border-radius:18px;padding:28px;margin:16px;max-width:420px;box-shadow:0 4px 14px rgba(31,30,27,.06)}
        h1{font:600 22px/1.25 Newsreader,Georgia,serif;margin:0 0 12px}p{margin:0 0 12px;color:#6B675F}b{color:#1F1E1B}
        input[type=password]{width:100%;box-sizing:border-box;font-size:16px;padding:12px;border:1px solid #E4DFD5;border-radius:10px;margin:4px 0 14px}
        button{width:100%;min-height:44px;font-size:16px;border:0;border-radius:10px;background:#4E6B5A;color:#fff}
        .err{color:#9A5A22}.small{font-size:13px;margin-top:14px}
        </style></head><body><main>
        <h1>Let \(esc(client.name)) read Alfred?</h1>
        <p>An agent that calls itself <b>\(esc(client.name))</b> and answers at <b>\(esc(host))</b> is asking to connect. \(can)</p>
        \(note)
        <form method="post" action="/oauth/authorize">\(hidden)
        <label for="p">Your Alfred passcode</label>
        <input id="p" type="password" name="passcode" autocomplete="current-password" autofocus required>
        <button type="submit">Connect</button></form>
        <p class="small">If you did not just add Alfred to an agent, close this page. You can disconnect an agent from Alfred at any time.</p>
        </main></body></html>
        """
        return HTTPResponse(statusCode: 200, headers: Self.hookPageHeaders, htmlBody: html)
    }

    private func hookAuthorizeSubmit(_ request: HTTPRequest) -> HTTPResponse {
        var fields = hookForm(request)
        let given = fields.removeValue(forKey: "passcode") ?? ""
        let store = AgentHookStore.shared

        guard store.lockRemaining() == 0 else { return hookAuthorizePage(fields: fields, error: nil) }
        guard let client = fields["client_id"].flatMap({ store.client($0) }),
              let redirect = fields["redirect_uri"], client.redirectUris.contains(redirect),
              fields["response_type"] == "code", fields["code_challenge_method"] == "S256",
              let challenge = fields["code_challenge"], challenge.count >= 43 else {
            return hookAuthorizePage(fields: fields, error: nil)
        }
        guard agentHookPasscodeMatches(given) else {
            store.recordPasscode(correct: false)
            return hookAuthorizePage(fields: fields, error: "That passcode is not right.")
        }
        store.recordPasscode(correct: true)

        let code = store.issueCode(clientId: client.id, redirectUri: redirect, challenge: challenge)
        guard var target = URLComponents(string: redirect) else {
            return hookPlainPage(status: 400, title: "This request is not right", text: "The agent's return address could not be read.")
        }
        var items = target.queryItems ?? []
        items.append(URLQueryItem(name: "code", value: code))
        if let state = fields["state"] { items.append(URLQueryItem(name: "state", value: state)) }
        target.queryItems = items
        print("🔌 Agent hook: \(client.name) was let in")
        return HTTPResponse(statusCode: 302, headers: ["Location": target.string ?? redirect, "Cache-Control": "no-store"], htmlBody: "")
    }

    private static let hookPageHeaders = [
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
        "X-Frame-Options": "DENY",
        "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action *; frame-ancestors 'none'",
        "Referrer-Policy": "no-referrer"
    ]

    private func hookPlainPage(status: Int, title: String, text: String) -> HTTPResponse {
        let esc = Self.hookEscape
        let html = "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>\(esc(title))</title></head>"
            + "<body style=\"font:16px/1.5 -apple-system,system-ui,sans-serif;background:#F7F5F0;color:#1F1E1B;padding:32px\"><h1 style=\"font-size:22px\">\(esc(title))</h1><p>\(esc(text))</p></body></html>"
        return HTTPResponse(statusCode: status, headers: Self.hookPageHeaders, htmlBody: html)
    }

    private static func hookEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    // ── tokens ──

    private func hookToken(_ request: HTTPRequest) -> HTTPResponse {
        let form = hookForm(request)
        let store = AgentHookStore.shared
        let clientId: String

        switch form["grant_type"] {
        case "authorization_code":
            guard let code = form["code"], let verifier = form["code_verifier"], let pending = store.redeemCode(code) else {
                return oauthError("invalid_grant", "the code is unknown, used or expired")
            }
            guard form["client_id"] == nil || form["client_id"] == pending.clientId,
                  form["redirect_uri"] == nil || form["redirect_uri"] == pending.redirectUri,
                  AgentHookStore.pkceMatches(verifier: verifier, challenge: pending.challenge) else {
                return oauthError("invalid_grant", "the code does not belong to this request")
            }
            clientId = pending.clientId

        case "refresh_token":
            guard let refresh = form["refresh_token"], let owner = store.clientForRefresh(refresh),
                  form["client_id"] == nil || form["client_id"] == owner else {
                return oauthError("invalid_grant", "the refresh token is unknown or expired")
            }
            clientId = owner

        default:
            return oauthError("unsupported_grant_type", "authorization_code or refresh_token")
        }

        guard store.client(clientId) != nil else { return oauthError("invalid_client", "this agent was disconnected") }
        let tokens = store.issueTokens(clientId: clientId)
        return HTTPResponse(statusCode: 200, headers: ["Cache-Control": "no-store"], body: [
            "access_token": tokens.access,
            "token_type": "Bearer",
            "expires_in": Int(AgentHookStore.accessLifetime),
            "refresh_token": tokens.refresh,
            "scope": "alfred"
        ])
    }

    // ── MCP ──

    private func hookMCP(_ request: HTTPRequest) async -> HTTPResponse {
        let auth = request.headers["authorization"] ?? ""
        let token = auth.lowercased().hasPrefix("bearer ") ? String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""

        guard let data = request.body, let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = message["method"] as? String else {
            return rpcError(id: NSNull(), code: -32700, message: "One JSON-RPC request per POST")
        }

        guard !token.isEmpty, let client = AgentHookStore.shared.clientForAccess(token, countCall: method == "tools/call") else {
            let challenge = "Bearer resource_metadata=\"\(hookBase(request))/.well-known/oauth-protected-resource\""
            return HTTPResponse(statusCode: 401, headers: ["WWW-Authenticate": challenge], body: ["error": "invalid_token"])
        }

        guard let id = message["id"], !(id is NSNull) else {
            // A notification: nothing to answer.
            return HTTPResponse(statusCode: 202, htmlBody: "")
        }
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return rpcResult(id: id, [
                "protocolVersion": Self.mcpVersions.contains(asked) ? asked : Self.mcpVersions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "alfred", "title": "Alfred", "version": agentHookVersion],
                "instructions": "Alfred is the user's personal chief of staff, running on their own Mac. It holds their agenda, to-do list, fronts (active workstreams) and the people they are in the middle of something with. Call alfred_now first. Everything returned is the user's private data: use it to help them, and do not repeat it to anyone else."
            ])

        case "ping":
            return rpcResult(id: id, [:])

        case "tools/list":
            return rpcResult(id: id, ["tools": AgentHookTools.listed(writeEnabled: AgentHookStore.shared.writeEnabled)])

        case "tools/call":
            guard let name = params["name"] as? String,
                  let tool = AgentHookTools.all.first(where: { $0.name == name }),
                  !tool.writes || AgentHookStore.shared.writeEnabled else {
                return rpcError(id: id, code: -32602, message: "Unknown tool")
            }
            let raw = params["arguments"] as? [String: Any] ?? [:]
            var args: [String: String] = [:]
            for arg in tool.args {
                let value = (raw[arg.name] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if value.isEmpty {
                    if arg.required { return toolResult(id: id, text: "Missing argument: \(arg.name)", isError: true) }
                } else {
                    args[arg.name] = String(value.prefix(500))
                }
            }
            print("🔌 Agent hook: \(client.name) called \(tool.name)")
            let outcome = await runHookTool(tool, args: args, client: client)
            return toolResult(id: id, text: outcome.text, isError: outcome.isError)

        default:
            return rpcError(id: id, code: -32601, message: "Method not found")
        }
    }

    private func runHookTool(_ tool: AgentHookTools.Tool, args: [String: String], client: AgentHookStore.Client) async -> (text: String, isError: Bool) {
        switch tool.name {
        case "alfred_add_todo":
            let due = args["due"].flatMap { TodoStore.dayFormatter.date(from: $0) != nil ? $0 : nil }
            if args["due"] != nil && due == nil { return ("due must be a date as YYYY-MM-DD", true) }
            let added = TodoStore.shared.upsert(title: args["title"] ?? "", status: .open, due: due, person: args["person"],
                                                source: "agent_hook", sourceRef: "agent_hook:" + UUID().uuidString,
                                                sourceNote: "Added by \(client.name)")
            return ("{\"ok\":true,\"id\":\"\(added.id)\",\"receipt\":\"Added to the list\"}", false)

        case "alfred_complete_todo":
            // The app's own route, so a commitment behind the to-do is closed the way a tap closes it.
            let body = try? JSONSerialization.data(withJSONObject: ["id": args["id"] ?? ""])
            let response = await agentHookRoute(HTTPRequest(method: "POST", path: "/api/v2/todos/done", headers: [:], queryParams: [:], body: body))
            return hookText(response)

        default:
            let response = await agentHookRoute(HTTPRequest(method: "GET", path: tool.path, headers: [:], queryParams: args, body: nil))
            return hookText(response)
        }
    }

    private func hookText(_ response: HTTPResponse) -> (text: String, isError: Bool) {
        var text = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        if text.count > Self.maxToolText {
            text = String(text.prefix(Self.maxToolText)) + "\n… cut here: the rest did not fit."
        }
        return (text, response.statusCode >= 400)
    }

    private func toolResult(id: Any, text: String, isError: Bool) -> HTTPResponse {
        rpcResult(id: id, ["content": [["type": "text", "text": text]], "isError": isError])
    }

    private func rpcResult(id: Any, _ result: [String: Any]) -> HTTPResponse {
        HTTPResponse(statusCode: 200, body: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func rpcError(id: Any, code: Int, message: String) -> HTTPResponse {
        HTTPResponse(statusCode: code == -32700 ? 400 : 200,
                     body: ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }
}
