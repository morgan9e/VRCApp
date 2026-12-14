import Foundation

enum PipelineEvent {
    case friendOnline(userId: String, location: String?, platform: String?, user: VRCUser?)
    case friendActive(userId: String, platform: String?, user: VRCUser?)
    case friendOffline(userId: String)
    case friendLocation(userId: String, location: String?, travelingTo: String?, user: VRCUser?)
    case friendUpdate(VRCUser)
    case friendAdd(userId: String, user: VRCUser?)
    case friendDelete(userId: String)
    case userUpdate(VRCUser)
    case notification
}

final class Pipeline {
    private let client: VRChatClient
    private var task: URLSessionWebSocketTask?
    private var loop: Task<Void, Never>?
    private let onEvent: (PipelineEvent) -> Void
    private let onConnectionChange: (Bool) -> Void
    private let onAuthFailure: () -> Void

    init(client: VRChatClient, onEvent: @escaping (PipelineEvent) -> Void,
         onConnectionChange: @escaping (Bool) -> Void, onAuthFailure: @escaping () -> Void) {
        self.client = client
        self.onEvent = onEvent
        self.onConnectionChange = onConnectionChange
        self.onAuthFailure = onAuthFailure
    }

    private enum Outcome { case received, failed, authFailed }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            var delay = Duration.seconds(5)
            while !Task.isCancelled {
                guard let outcome = await self?.runOnce() else { return }
                self?.onConnectionChange(false)
                if outcome == .authFailed {
                    self?.loop = nil
                    self?.onAuthFailure()
                    return
                }
                if outcome == .received { delay = .seconds(5) }
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(300))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        onConnectionChange(false)
    }

    private func runOnce() async -> Outcome {
        let token: String
        do {
            token = try await client.pipelineToken()
        } catch APIError.http(401, _), APIError.notLoggedIn {
            return .authFailed
        } catch {
            return .failed
        }
        guard !Task.isCancelled else { return .failed }
        var components = URLComponents(string: VRChatClient.pipelineURL)!
        components.queryItems = [URLQueryItem(name: "auth", value: token)]
        var req = URLRequest(url: components.url!)
        req.setValue(VRChatClient.userAgent, forHTTPHeaderField: "User-Agent")
        let ws = client.session.webSocketTask(with: req)
        task = ws
        ws.resume()
        #if DEBUG
        print("[WS] connecting")
        #endif
        onConnectionChange(true)
        var received = false
        while !Task.isCancelled {
            guard let message = try? await ws.receive() else { break }
            received = true
            let text: String? = switch message {
            case .string(let s): s
            case .data(let d): String(data: d, encoding: .utf8)
            @unknown default: nil
            }
            if let text, let event = Self.parse(text) {
                #if DEBUG
                print("[WS] \(String(describing: event).prefix(40))")
                #endif
                onEvent(event)
            }
        }
        #if DEBUG
        print("[WS] closed \(ws.closeCode.rawValue)")
        #endif
        ws.cancel()
        if task === ws { task = nil }
        return received ? .received : .failed
    }

    static func parse(_ text: String) -> PipelineEvent? {
        struct Envelope: Decodable { let type: String; let content: String? }
        struct Content: Decodable {
            var userId: String?
            var location: String?
            var travelingToLocation: String?
            var platform: String?
            var user: VRCUser?
        }
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: Data(text.utf8)) else { return nil }
        let c = envelope.content.flatMap { try? decoder.decode(Content.self, from: Data($0.utf8)) } ?? Content()
        let userId = c.userId ?? c.user?.id

        switch envelope.type {
        case "friend-online":
            return userId.map { .friendOnline(userId: $0, location: c.location, platform: c.platform, user: c.user) }
        case "friend-active":
            return userId.map { .friendActive(userId: $0, platform: c.platform, user: c.user) }
        case "friend-offline":
            return userId.map { .friendOffline(userId: $0) }
        case "friend-location":
            return userId.map { .friendLocation(userId: $0, location: c.location, travelingTo: c.travelingToLocation, user: c.user) }
        case "friend-update":
            return c.user.map { .friendUpdate($0) }
        case "friend-add":
            return userId.map { .friendAdd(userId: $0, user: c.user) }
        case "friend-delete":
            return userId.map { .friendDelete(userId: $0) }
        case "user-update":
            return c.user.map { .userUpdate($0) }
        case "notification", "notification-v2":
            return .notification
        default:
            return nil
        }
    }
}
