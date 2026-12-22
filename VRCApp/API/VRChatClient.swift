import Foundation

enum APIError: LocalizedError {
    case http(Int, String?)
    case notLoggedIn
    case decoding(Error)

    var errorDescription: String? {
        switch self {
        case .http(429, _): "Rate limited. Try again soon."
        case .http(let code, let message?): "\(message) (\(code))"
        case .http(let code, nil): "Request failed (\(code))"
        case .notLoggedIn: "Not signed in."
        case .decoding(let e): "Bad response: \(e.localizedDescription)"
        }
    }
}

enum LoginResult {
    case success(VRCUser)
    case needsTwoFactor([TwoFactorMethod])
}

enum TwoFactorMethod: String {
    case totp, otp, emailOtp

    var path: String { "auth/twofactorauth/\(rawValue.lowercased())/verify" }
}

final class VRChatClient {
    static let baseURL = URL(string: "https://api.vrchat.cloud/api/1/")!
    static let pipelineURL = "wss://pipeline.vrchat.cloud/"
    static let userAgent = "VRCApp/1.0 (personal iOS client)"

    let session: URLSession
    private var cookies: [String: String]
    private let decoder = JSONDecoder()

    init() {
        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
        config.urlCache = URLCache(memoryCapacity: 20 << 20, diskCapacity: 100 << 20)
        session = URLSession(configuration: config)
        cookies = Keychain.loadCookies()
    }

    var hasSession: Bool { cookies["auth"] != nil }

    func login(username: String, password: String) async throws -> LoginResult {
        reloginBlocked = false
        cookies = cookies.filter { $0.key == "twoFactorAuth" }
        Keychain.saveCookies(cookies)
        let raw = "\(Self.uriEncode(username)):\(Self.uriEncode(password))"
        let basic = "Basic " + Data(raw.utf8).base64EncodedString()
        let data = try await send("auth/user", headers: ["Authorization": basic])
        return try parseLogin(data)
    }

    func resume() async throws -> LoginResult? {
        guard hasSession else { return nil }
        do {
            return try parseLogin(try await send("auth/user"))
        } catch APIError.http(401, _) {
            dropAuth()
            return nil
        }
    }

    func verify(_ method: TwoFactorMethod, code: String) async throws -> VRCUser {
        struct Body: Encodable { let code: String }
        struct Verified: Decodable { let verified: Bool }
        let data = try await send(method.path, method: "POST", body: Body(code: code))
        guard try decoder.decode(Verified.self, from: data).verified else {
            throw APIError.http(400, "Wrong code")
        }
        return try await currentUser()
    }

    func logout() async {
        _ = try? await send("logout", method: "PUT")
        clearSession()
    }

    func clearSession() {
        cookies = [:]
        Keychain.saveCookies([:])
    }

    func dropAuth() {
        cookies["auth"] = nil
        Keychain.saveCookies(cookies)
    }

    private var relogin: Task<Bool, Never>?
    private var reloginBlocked = false

    private func reloginIfPossible() async -> Bool {
        if let relogin { return await relogin.value }
        guard !reloginBlocked, let saved = Keychain.loadCredentials() else { return false }
        let task = Task { () -> Bool in
            do {
                if case .success = try await self.login(username: saved.username, password: saved.password) { return true }
            } catch is URLError {
                return false
            } catch {}
            self.reloginBlocked = true
            return false
        }
        relogin = task
        let ok = await task.value
        relogin = nil
        #if DEBUG
        print("[API] automatic re-login \(ok ? "succeeded" : "failed")")
        #endif
        return ok
    }

    private func parseLogin(_ data: Data) throws -> LoginResult {
        struct TwoFactor: Decodable { let requiresTwoFactorAuth: [String] }
        if let tf = try? decoder.decode(TwoFactor.self, from: data) {
            return .needsTwoFactor(tf.requiresTwoFactorAuth.compactMap(TwoFactorMethod.init(rawValue:)))
        }
        return .success(try decode(VRCUser.self, data))
    }

    func currentUser() async throws -> VRCUser {
        try decode(VRCUser.self, try await send("auth/user"))
    }

    func myProfile(_ userId: String) async throws -> VRCProfile {
        try decode(VRCProfile.self, try await send("profile/\(userId)", query: ["asSelf": "true"]))
    }

    func setBio(_ bio: String, userId: String) async throws {
        _ = try await send("profile/\(userId)", method: "PUT", body: ["bio": bio])
    }

    func setStatus(_ status: String?, description: String?, userId: String) async throws -> VRCUser {
        struct Body: Encodable { let status, statusDescription: String? }
        return try decode(VRCUser.self, try await send("users/\(userId)", method: "PUT",
                                                      body: Body(status: status, statusDescription: description)))
    }

    func friends(offline: Bool) async throws -> [VRCUser] {
        try await paged("auth/user/friends", ["offline": offline ? "true" : "false"])
    }

    func user(_ id: String) async throws -> VRCUser {
        try decode(VRCUser.self, try await send("users/\(id)"))
    }

    func world(_ id: String) async throws -> VRCWorld {
        try decode(VRCWorld.self, try await send("worlds/\(id)"))
    }

    func instance(_ location: String) async throws -> VRCInstance {
        try decode(VRCInstance.self, try await send("instances/\(Self.escapePath(location))"))
    }

    func notifications() async throws -> [VRCNotification] {
        try decode([VRCNotification].self, try await send("auth/user/notifications", query: ["n": "50"]))
    }

    func inviteSelf(to location: String) async throws {
        struct Empty: Encodable {}
        _ = try await send("invite/myself/to/\(Self.escapePath(location))", method: "POST", body: Empty())
    }

    func worldFavoriteGroups() async throws -> [FavoriteGroup] {
        try decode([FavoriteGroup].self, try await send("favorite/groups", query: ["type": "world", "n": "50"]))
    }

    func worldFavorites() async throws -> [VRCFavorite] {
        try await paged("favorites", ["type": "world"], limit: 1000)
    }

    func favoriteWorlds() async throws -> [VRCWorld] {
        try await paged("worlds/favorites", limit: 1000)
    }

    private func paged<T: Decodable>(_ path: String, _ query: [String: String] = [:], limit: Int = .max) async throws -> [T] {
        var all: [T] = []
        var offset = 0
        while offset < limit {
            let page = try decode([T].self, try await send(path, query: query.merging(["n": "100", "offset": "\(offset)"]) { $1 }))
            all += page
            if page.count < 100 { break }
            offset += 100
        }
        return all
    }

    func addFavorite(worldId: String, group: String) async throws -> VRCFavorite {
        struct Body: Encodable { let type = "world"; let favoriteId: String; let tags: [String] }
        return try decode(VRCFavorite.self, try await send("favorites", method: "POST",
                                                          body: Body(favoriteId: worldId, tags: [group])))
    }

    func removeFavorite(worldId: String) async throws {
        _ = try await send("favorites/\(worldId)", method: "DELETE")
    }

    func pipelineToken() async throws -> String {
        struct Auth: Decodable { let ok: Bool; let token: String? }
        let auth = try decode(Auth.self, try await send("auth"))
        guard auth.ok, let token = auth.token else { throw APIError.notLoggedIn }
        return token
    }

    func imageData(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        if url.host?.hasSuffix("vrchat.cloud") == true { req.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: req)
        let http = response as? HTTPURLResponse
        if let http, !(200..<300).contains(http.statusCode) {
            #if DEBUG
            print("[IMG] \(url.absoluteString.prefix(90)) → \(http.statusCode)")
            #endif
            throw APIError.http(http.statusCode, nil)
        }
        return data
    }

    private var cookieHeader: String {
        cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func send(
        _ path: String,
        method: String = "GET",
        query: [String: String] = [:],
        headers: [String: String] = [:],
        body: (some Encodable)? = Optional<String>.none,
        retry: Bool = true
    ) async throws -> Data {
        var components = URLComponents(url: URL(string: path, relativeTo: Self.baseURL)!, resolvingAgainstBaseURL: true)!
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var req = URLRequest(url: components.url!)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if !cookies.isEmpty { req.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = try JSONEncoder().encode(body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.http(0, nil) }
        #if DEBUG
        print("[API] \(method) \(path) → \(http.statusCode) (\(data.count) bytes)")
        #endif
        storeCookies(from: http)
        if http.statusCode == 401, retry, headers["Authorization"] == nil,
           !path.hasPrefix("auth/twofactorauth"), path != "logout", await reloginIfPossible() {
            return try await send(path, method: method, query: query, headers: headers, body: body, retry: false)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, Self.errorMessage(data))
        }
        return data
    }

    private func storeCookies(from response: HTTPURLResponse) {
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { dict, pair in
            if let k = pair.key as? String, let v = pair.value as? String { dict[k] = v }
        }
        let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: Self.baseURL)
        guard !received.isEmpty else { return }
        for cookie in received {
            if let expires = cookie.expiresDate, expires < .now {
                cookies[cookie.name] = nil
            } else {
                cookies[cookie.name] = cookie.value
            }
        }
        Keychain.saveCookies(cookies)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try decoder.decode(type, from: data) }
        catch { throw APIError.decoding(error) }
    }

    private static func errorMessage(_ data: Data) -> String? {
        struct Wrapper: Decodable { struct E: Decodable { let message: String? }; let error: E? }
        return (try? JSONDecoder().decode(Wrapper.self, from: data))?.error?.message
    }

    private static func escapePath(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? s
    }

    private static func uriEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
