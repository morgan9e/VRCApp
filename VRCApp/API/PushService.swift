import Foundation
import Observation
import UIKit
import UserNotifications

@Observable
final class PushService {
    static let shared = PushService()

    struct Pref: Identifiable {
        let key: String
        let title: String
        let icon: String
        var id: String { key }
    }

    static let favoritePrefs: [Pref] = [
        Pref(key: "vipOnline", title: "Comes online", icon: "circle.fill"),
        Pref(key: "vipOffline", title: "Goes offline", icon: "circle"),
        Pref(key: "vipJoining", title: "Joining your instance", icon: "figure.walk.arrival"),
        Pref(key: "vipLocation", title: "Changes world", icon: "location.fill"),
        Pref(key: "vipStatus", title: "Changes status", icon: "text.bubble"),
    ]
    static let generalPrefs: [Pref] = [
        Pref(key: "invite", title: "Invites", icon: "envelope.fill"),
        Pref(key: "requestInvite", title: "Invite requests", icon: "hand.raised.fill"),
        Pref(key: "inviteResponse", title: "Invite responses", icon: "arrowshape.turn.up.left.fill"),
        Pref(key: "boop", title: "Boops", icon: "hand.point.up.left.fill"),
        Pref(key: "friendRequest", title: "Friend requests", icon: "person.badge.plus"),
        Pref(key: "friendAddRemove", title: "Friend added / removed", icon: "person.2.fill"),
        Pref(key: "groups", title: "Group notices", icon: "person.3.fill"),
        Pref(key: "sessionExpired", title: "Session expired", icon: "exclamationmark.triangle.fill"),
    ]

    struct ServerStatus: Decodable {
        struct Source: Decodable {
            let user: String?
            let sessionValid: Bool
            let connected: Bool
        }
        struct Agent: Decodable, Identifiable {
            let id: String
            let name: String?
            let user: String?
            let online: Bool
            let lastSeen: Double?
        }
        let apns: String
        let lastPush: Double?
        let prefs: [String: Bool]
        let vrchat: Source?
        let agents: [Agent]
    }

    struct HistoryItem: Decodable, Identifiable {
        let id: Int
        let time: Double
        let kind: String
        let title: String
        let body: String
        let userId: String?

        var date: Date { Date(timeIntervalSince1970: time) }
        var icon: String { (favoritePrefs + generalPrefs).first { $0.key == kind }?.icon ?? "bell.fill" }
    }

    struct HistoryPage: Decodable {
        let items: [HistoryItem]
        let more: Bool
    }

    struct PendingTwoFactor: Equatable {
        let id: String
        let methods: [String]
    }

    var serverURL: String { didSet { defaults.set(serverURL, forKey: "push.server") } }
    var serverPassword: String { didSet { Keychain.saveString(serverPassword, account: "pushSecret") } }
    private(set) var deviceKey: String? { didSet { Keychain.saveString(deviceKey ?? "", account: "pushDeviceKey") } }
    private var enabled: Bool { didSet { defaults.set(enabled, forKey: "push.enabled") } }

    var authorization: UNAuthorizationStatus = .notDetermined
    var status: ServerStatus?
    var pendingTwoFactor: PendingTwoFactor?
    var lastError: String?
    var isBusy = false
    var receivedCount = 0

    @ObservationIgnored private var deviceToken: String?
    @ObservationIgnored private let defaults = UserDefaults.standard

    var isConnected: Bool { deviceKey != nil }
    var isServerConfigured: Bool { endpoint("status") != nil && !serverPassword.isEmpty }

    private init() {
        enabled = defaults.bool(forKey: "push.enabled")
        serverURL = defaults.string(forKey: "push.server") ?? ""
        serverPassword = Keychain.loadString("pushSecret") ?? ""
        deviceKey = Keychain.loadString("pushDeviceKey").flatMap { $0.isEmpty ? nil : $0 }
        #if DEBUG
        let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if let url = args["pushServer"] as? String {
            serverURL = url
            defaults.set(url, forKey: "push.server")
        }
        if let s = args["pushSecret"] as? String {
            serverPassword = s
            Keychain.saveString(s, account: "pushSecret")
        }
        #endif
    }

    func appBecameActive() async {
        await retryUnconfirmedLogouts()
        await refreshAuthorization()
        guard enabled, isAuthorized else { return }
        UIApplication.shared.registerForRemoteNotifications()
        await loadStatus()
    }

    func connect() async {
        enabled = true
        if authorization == .notDetermined {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
        await refreshAuthorization()
        guard isAuthorized else {
            lastError = "Notifications are off."
            return
        }
        if deviceToken == nil {
            UIApplication.shared.registerForRemoteNotifications()
        } else {
            await register()
        }
    }

    func disconnect() async {
        enabled = false
        if let deviceKey, !(await logout(key: deviceKey)) {
            unconfirmedLogouts.append(deviceKey)
        }
        deviceKey = nil
        status = nil
        pendingTwoFactor = nil
        lastError = nil
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private var isAuthorized: Bool { authorization == .authorized || authorization == .provisional }

    func didRegister(token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        guard hex != deviceToken else { return }
        deviceToken = hex
        Task { await register() }
    }

    func didFailToRegister(_ error: Error) {
        lastError = "Push registration failed: \(error.localizedDescription)"
    }

    private func register() async {
        guard enabled, let deviceToken else { return }
        struct Body: Encodable { let serverPassword: String; let key: String?; let deviceToken, environment: String }
        struct Reply: Decodable { let key: String; let status: ServerStatus }
        await perform {
            let body = Body(serverPassword: self.serverPassword, key: self.deviceKey, deviceToken: deviceToken,
                            environment: Self.apnsEnvironment)
            let reply: Reply = try await self.call("register", method: "POST", body: body, authorized: false)
            self.deviceKey = reply.key
            self.status = reply.status
        }
    }

    func loadStatus() async {
        guard isConnected else { return }
        await perform { self.status = try await self.call("status", method: "GET", body: Optional<String>.none) }
    }

    func sendTest() async {
        await perform { self.status = try await self.call("test", method: "POST", body: [String: String]()) }
    }

    func history(before: Int? = nil) async throws -> HistoryPage {
        let query = before.map { [URLQueryItem(name: "before", value: String($0))] } ?? []
        let data = try await raw("history", method: "GET", query: query, body: Optional<String>.none)
        return try JSONDecoder().decode(HistoryPage.self, from: data)
    }

    func clearHistory() async throws {
        _ = try await raw("history", method: "DELETE", body: Optional<String>.none)
    }

    func setPref(_ key: String, _ on: Bool) async {
        guard var prefs = status?.prefs else { return }
        prefs[key] = on
        await perform { self.status = try await self.call("prefs", method: "PUT", body: ["prefs": prefs]) }
    }

    func signInServer(username: String, password: String) async {
        struct Body: Encodable { let username, password: String }
        await signIn("vrchat/login", Body(username: username, password: password))
    }

    func verify(method: String, code: String) async {
        guard let pending = pendingTwoFactor else { return }
        struct Body: Encodable { let pending, method, code: String }
        await signIn("vrchat/verify", Body(pending: pending.id, method: method, code: code))
    }

    func cancelTwoFactor() {
        pendingTwoFactor = nil
    }

    func signOutServer() async {
        await perform { self.status = try await self.call("vrchat/logout", method: "POST", body: [String: String]()) }
    }

    func removeAgent(_ id: String) async {
        await perform { self.status = try await self.call("agents/remove", method: "POST", body: ["id": id]) }
    }

    private func signIn(_ path: String, _ body: some Encodable) async {
        await perform {
            let data: Data = try await self.raw(path, method: "POST", body: body)
            let reply = try JSONDecoder().decode(SignInReply.self, from: data)
            if let pending = reply.pending {
                self.pendingTwoFactor = PendingTwoFactor(id: pending, methods: reply.twoFactor ?? ["totp"])
            } else {
                self.pendingTwoFactor = nil
                self.status = try JSONDecoder().decode(ServerStatus.self, from: data)
            }
        }
    }

    private func perform(_ work: () async throws -> Void) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await work()
            lastError = nil
        } catch PushError.notSignedIn {
            deviceKey = nil
            status = nil
            await register()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private var unconfirmedLogouts: [String] {
        get { Keychain.loadString("pushUnconfirmedLogouts")?.split(separator: "\n").map(String.init) ?? [] }
        set { Keychain.saveString(newValue.joined(separator: "\n"), account: "pushUnconfirmedLogouts") }
    }

    func retryUnconfirmedLogouts() async {
        for key in unconfirmedLogouts {
            if await logout(key: key) { unconfirmedLogouts.removeAll { $0 == key } }
        }
    }

    private func logout(key: String) async -> Bool {
        do {
            _ = try await raw("logout", method: "POST", body: [String: String](), key: key)
            return true
        } catch PushError.notSignedIn {
            return true
        } catch {
            return false
        }
    }

    private static var apnsEnvironment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    private func endpoint(_ path: String) -> URL? {
        let base = serverURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: base), url.scheme?.hasPrefix("http") == true, url.host != nil else { return nil }
        return url.appending(path: path)
    }

    private func call<T: Decodable>(_ path: String, method: String, body: (some Encodable)?,
                                    authorized: Bool = true) async throws -> T {
        try JSONDecoder().decode(T.self, from: await raw(path, method: method, body: body, authorized: authorized))
    }

    private func raw(_ path: String, method: String, query: [URLQueryItem] = [], body: (some Encodable)?,
                     authorized: Bool = true, key: String? = nil) async throws -> Data {
        guard var url = endpoint(path) else { throw PushError.message("No server address.") }
        if !query.isEmpty { url.append(queryItems: query) }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        if authorized, let key = key ?? deviceKey { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            if code == 401, authorized, path != "vrchat/login", path != "vrchat/verify" { throw PushError.notSignedIn }
            throw PushError.message((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Server error \(code).")
        }
        return data
    }

    private struct SignInReply: Decodable { let pending: String?; let twoFactor: [String]? }
    private struct Failure: Decodable { let error: String }

    enum PushError: LocalizedError {
        case message(String)
        case notSignedIn
        var errorDescription: String? {
            switch self {
            case .message(let m): m
            case .notSignedIn: "Not connected."
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushService.shared.didRegister(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushService.shared.didFailToRegister(error)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await MainActor.run { PushService.shared.receivedCount += 1 }
        return [.banner, .list, .sound]
    }
}
