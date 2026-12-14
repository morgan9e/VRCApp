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
        Pref(key: "sessionExpired", title: "Server lost session", icon: "exclamationmark.triangle.fill"),
    ]
    private static let defaultPrefs: [String: Bool] = [
        "vipOnline": true, "vipOffline": true, "vipJoining": true, "vipLocation": false, "vipStatus": false,
        "invite": true, "requestInvite": true, "inviteResponse": true, "boop": true,
        "friendRequest": true, "friendAddRemove": true, "groups": true, "sessionExpired": true,
    ]

    struct ServerStatus: Decodable {
        let connected: Bool
        let sessionValid: Bool?
        let user: String?
        let favorites: Int
        let devices: Int
        let apns: String
    }

    struct PendingTwoFactor: Equatable {
        let id: String
        let methods: [String]
    }

    var enabled: Bool { didSet { defaults.set(enabled, forKey: "push.enabled") } }
    var serverURL: String { didSet { defaults.set(serverURL, forKey: "push.server") } }
    var serverPassword: String { didSet { Keychain.saveString(serverPassword, account: "pushSecret") } }
    var prefs: [String: Bool] { didSet { defaults.set(prefs, forKey: "push.prefs") } }
    private(set) var deviceKey: String? { didSet { Keychain.saveString(deviceKey ?? "", account: "pushDeviceKey") } }

    var authorization: UNAuthorizationStatus = .notDetermined
    var status: ServerStatus?
    var pendingTwoFactor: PendingTwoFactor?
    var lastError: String?
    var isBusy = false

    @ObservationIgnored private var deviceToken: String?
    @ObservationIgnored private let defaults = UserDefaults.standard

    var isConnected: Bool { deviceKey != nil }
    var isServerConfigured: Bool { endpoint("status") != nil && !serverPassword.isEmpty }

    private init() {
        enabled = defaults.bool(forKey: "push.enabled")
        serverURL = defaults.string(forKey: "push.server") ?? ""
        serverPassword = Keychain.loadString("pushSecret") ?? ""
        deviceKey = Keychain.loadString("pushDeviceKey")
        prefs = Self.defaultPrefs.merging(defaults.dictionary(forKey: "push.prefs") as? [String: Bool] ?? [:]) { $1 }
        #if DEBUG
        let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if let url = args["pushServer"] as? String, url != serverURL {
            serverURL = url
            defaults.set(url, forKey: "push.server")
            enabled = true
            defaults.set(true, forKey: "push.enabled")
            deviceKey = nil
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
        guard enabled else { return }
        if authorization == .notDetermined { return await turnOn() }
        registerWithAPNs()
        if isConnected {
            await sync()
            if status?.sessionValid == false { await connectWithSavedSignIn() }
        } else {
            await connectWithSavedSignIn()
        }
    }

    func turnOn() async {
        enabled = true
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            lastError = error.localizedDescription
        }
        await refreshAuthorization()
        registerWithAPNs()
        if isConnected { await sync() } else { await connectWithSavedSignIn() }
    }

    func turnOff() async {
        enabled = false
        await disconnect()
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func registerWithAPNs() {
        if authorization == .authorized || authorization == .provisional {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func didRegister(token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        guard hex != deviceToken else { return }
        deviceToken = hex
        Task { await sync() }
    }

    func didFailToRegister(_ error: Error) {
        lastError = "Couldn't register for push: \(error.localizedDescription)"
    }

    func connectWithSavedSignIn() async {
        guard isServerConfigured, let saved = Keychain.loadCredentials() else { return }
        await connect(username: saved.username, password: saved.password)
    }

    func connect(username: String, password: String) async {
        struct Body: Encodable { let serverPassword, username, password: String; let previousKey: String? }
        await signIn("login", Body(serverPassword: serverPassword, username: username, password: password, previousKey: deviceKey))
    }

    func verify(method: String, code: String) async {
        guard let pending = pendingTwoFactor else { return }
        struct Body: Encodable { let serverPassword, pending, method, code: String; let previousKey: String? }
        await signIn("verify", Body(serverPassword: serverPassword, pending: pending.id, method: method, code: code, previousKey: deviceKey))
    }

    func cancelTwoFactor() {
        pendingTwoFactor = nil
    }

    private func signIn(_ path: String, _ body: some Encodable) async {
        isBusy = true
        defer { isBusy = false }
        do {
            let reply: SignInReply = try await call(path, method: "POST", body: body, authorized: false)
            if let pending = reply.pending {
                pendingTwoFactor = PendingTwoFactor(id: pending, methods: reply.twoFactor ?? ["totp"])
            } else if let key = reply.deviceKey {
                deviceKey = key
                pendingTwoFactor = nil
                status = reply.status
                lastError = nil
                await sync()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func disconnect() async {
        if let deviceKey, !(await logout(key: deviceKey)) {
            unconfirmedLogouts.append(deviceKey)
        }
        deviceKey = nil
        status = nil
        pendingTwoFactor = nil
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
        struct OK: Decodable {}
        do {
            _ = try await call("logout", method: "POST", body: [String: String](), authorized: true, key: key) as OK
            return true
        } catch PushError.notSignedIn {
            return true
        } catch {
            return false
        }
    }

    func sync() async {
        guard enabled, isConnected else { return }
        struct Body: Encodable { let deviceToken: String?; let environment: String; let prefs: [String: Bool] }
        await run { try await self.call("register", method: "POST",
                                        body: Body(deviceToken: self.deviceToken, environment: Self.apnsEnvironment, prefs: self.prefs),
                                        authorized: true) }
    }

    func loadStatus() async {
        guard isConnected else { return }
        await run { try await self.call("status", method: "GET", body: Optional<String>.none, authorized: true) }
    }

    func sendTest() async {
        await run { try await self.call("test", method: "POST", body: [String: String](), authorized: true) }
    }

    private static var apnsEnvironment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    private func run(_ call: () async throws -> ServerStatus) async {
        isBusy = true
        defer { isBusy = false }
        do {
            status = try await call()
            lastError = nil
        } catch PushError.notSignedIn {
            deviceKey = nil
            status = nil
            await connectWithSavedSignIn()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func endpoint(_ path: String) -> URL? {
        let base = serverURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: base), url.scheme?.hasPrefix("http") == true, url.host != nil else { return nil }
        return url.appending(path: path)
    }

    private func call<T: Decodable>(_ path: String, method: String, body: (some Encodable)?, authorized: Bool,
                                    key: String? = nil) async throws -> T {
        guard let url = endpoint(path) else { throw PushError.message("Set the server address first.") }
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
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error
            if code == 401, authorized { throw PushError.notSignedIn }
            throw PushError.message(message ?? "Server error \(code).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct SignInReply: Decodable {
        let deviceKey: String?
        let pending: String?
        let twoFactor: [String]?
        let status: ServerStatus?
    }

    private struct Failure: Decodable { let error: String }

    enum PushError: LocalizedError {
        case message(String)
        case notSignedIn
        var errorDescription: String? {
            switch self {
            case .message(let m): m
            case .notSignedIn: "Not connected to push server."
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
        [.banner, .list, .sound]
    }
}
