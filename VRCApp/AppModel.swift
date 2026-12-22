import Foundation
import Observation

@Observable
final class AppModel {
    enum Phase {
        case starting
        case signedOut
        case twoFactor([TwoFactorMethod])
        case signedIn
    }

    var phase: Phase = .starting
    var me: VRCUser?
    var friends: [String: VRCUser] = [:]
    var states: [String: FriendState] = [:]
    var locationSince: [String: Date] = [:]
    var worlds: [String: VRCWorld] = [:]
    var notifications: [VRCNotification] = []
    var isLive = false
    var isRefreshing = false
    var error: String?

    @ObservationIgnored let client = VRChatClient()
    @ObservationIgnored private var pipeline: Pipeline?
    @ObservationIgnored private var worldRequests: Set<String> = []
    @ObservationIgnored private var lastRefresh: Date?
    @ObservationIgnored private var pendingCredentials: Keychain.Credentials?

    init() {
        pipeline = Pipeline(
            client: client,
            onEvent: { [weak self] in self?.handle($0) },
            onConnectionChange: { [weak self] in self?.isLive = $0 },
            onAuthFailure: { [weak self] in self?.sessionExpired() }
        )
    }

    func start() async {
        do {
            switch try await client.resume() {
            case .success(let user)?: await signedIn(user)
            case .needsTwoFactor(let methods)?: phase = .twoFactor(methods)
            case nil:
                if let saved = Keychain.loadCredentials() {
                    await login(username: saved.username, password: saved.password, remember: true)
                } else {
                    phase = .signedOut
                }
            }
        } catch {
            self.error = error.localizedDescription
            if client.hasSession {
                phase = .signedIn
                await refresh(force: true)
            } else {
                phase = .signedOut
            }
        }
    }

    func login(username: String, password: String, remember: Bool) async {
        error = nil
        UserDefaults.standard.set(username, forKey: "lastUsername")
        pendingCredentials = remember ? Keychain.Credentials(username: username, password: password) : nil
        if !remember { Keychain.saveCredentials(nil) }
        do {
            switch try await client.login(username: username, password: password) {
            case .success(let user): await signedIn(user)
            case .needsTwoFactor(let methods): phase = .twoFactor(methods)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func verify(_ method: TwoFactorMethod, code: String) async {
        error = nil
        do {
            await signedIn(try await client.verify(method, code: code))
        } catch {
            self.error = error.localizedDescription
        }
    }

    func signOut() async {
        pipeline?.stop()
        Keychain.saveCredentials(nil)
        await client.logout()
        me = nil
        friends = [:]
        states = [:]
        locationSince = [:]
        notifications = []
        favoriteGroups = []
        favoriteGroupOf = [:]
        favoriteWorlds = []
        favoritesLoaded = false
        lastRefresh = nil
        phase = .signedOut
    }

    func cancelTwoFactor() {
        client.clearSession()
        phase = .signedOut
    }

    private func signedIn(_ user: VRCUser) async {
        if let pendingCredentials {
            Keychain.saveCredentials(pendingCredentials)
            self.pendingCredentials = nil
        }
        me = user
        phase = .signedIn
        await refresh(force: true)
        pipeline?.start()
    }

    func didBecomeActive() async {
        Task { await PushService.shared.appBecameActive() }
        guard case .signedIn = phase else { return }
        await refresh(force: false)
        pipeline?.start()
    }

    func didEnterBackground() {
        pipeline?.stop()
    }

    func refresh(force: Bool) async {
        if isRefreshing { return }
        if !force, let lastRefresh, Date.now.timeIntervalSince(lastRefresh) < 60 { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            var user = try await client.currentUser()
            if let bio = me?.bio.nonEmpty, user.bio.nonEmpty == nil { user.bio = bio }
            me = user
            async let profile = client.myProfile(user.id)
            async let onlineList = client.friends(offline: false)
            async let offlineList = client.friends(offline: true)
            async let notes = client.notifications()
            let all = try await onlineList + offlineList
            notifications = (try? await notes) ?? notifications
            if let bio = try? await profile.bio { me?.bio = bio }

            let online = Set(user.onlineFriends ?? [])
            let active = Set(user.activeFriends ?? [])
            var newFriends: [String: VRCUser] = [:]
            var newStates: [String: FriendState] = [:]
            for f in all {
                newFriends[f.id] = f
                newStates[f.id] = online.contains(f.id) ? .online
                    : active.contains(f.id) ? .active
                    : Self.guessState(f)
            }
            friends = newFriends
            states = newStates
            lastRefresh = .now
            error = nil
            for f in all { if let w = f.parsedLocation.worldId { loadWorld(w) } }
        } catch APIError.http(401, _) {
            sessionExpired()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func sessionExpired() {
        pipeline?.stop()
        client.dropAuth()
        phase = .signedOut
        error = "Session expired."
        if let saved = Keychain.loadCredentials() {
            Task { await self.login(username: saved.username, password: saved.password, remember: true) }
        }
    }

    private static func guessState(_ f: VRCUser) -> FriendState {
        switch f.parsedLocation.kind {
        case .instance, .hidden, .traveling: .online
        case .offline: f.platform == "web" ? .active : .offline
        }
    }

    func loadMyBio() async throws -> String {
        guard let id = me?.id else { throw APIError.notLoggedIn }
        let bio = try await client.myProfile(id).bio ?? ""
        me?.bio = bio
        return bio
    }

    func setBio(_ bio: String) async throws {
        guard let id = me?.id else { throw APIError.notLoggedIn }
        try await client.setBio(bio, userId: id)
        me?.bio = bio
    }

    func setStatus(_ status: String?, description: String?) async throws {
        guard let id = me?.id else { throw APIError.notLoggedIn }
        let user = try await client.setStatus(status, description: description, userId: id)
        me?.status = user.status ?? status ?? me?.status
        me?.statusDescription = user.statusDescription ?? description ?? me?.statusDescription
    }

    func loadWorld(_ id: String) {
        guard worlds[id] == nil, !worldRequests.contains(id) else { return }
        worldRequests.insert(id)
        Task {
            if let world = try? await client.world(id) { worlds[id] = world }
            worldRequests.remove(id)
        }
    }

    func loadFullUser(_ id: String) async throws {
        let user = try await client.user(id)
        if let existing = friends[id] {
            friends[id] = existing.merged(with: user)
        }
    }

    func reloadWorld(_ id: String) async throws {
        worlds[id] = try await client.world(id)
    }

    var favoriteGroups: [FavoriteGroup] = []
    var favoriteGroupOf: [String: String] = [:]
    var favoriteWorlds: [VRCWorld] = []
    var favoritesLoaded = false
    @ObservationIgnored private var loadingFavorites = false

    func loadFavorites(force: Bool = false) async throws {
        if loadingFavorites || (favoritesLoaded && !force) { return }
        loadingFavorites = true
        defer { loadingFavorites = false }
        async let groups = client.worldFavoriteGroups()
        async let entries = client.worldFavorites()
        async let worldList = client.favoriteWorlds()
        favoriteGroups = try await groups.sorted { $0.name < $1.name }
        favoriteGroupOf = Dictionary(try await entries.compactMap { fav in
            fav.tags?.first.map { (fav.favoriteId, $0) }
        }, uniquingKeysWith: { a, _ in a })
        favoriteWorlds = try await worldList
        for w in favoriteWorlds where worlds[w.id] == nil { worlds[w.id] = w }
        favoritesLoaded = true
    }

    func favoriteCount(in group: String) -> Int {
        favoriteGroupOf.values.count(where: { $0 == group })
    }

    func setFavorite(worldId: String, group: String?) async throws {
        if favoriteGroupOf[worldId] != nil {
            try await client.removeFavorite(worldId: worldId)
            favoriteGroupOf[worldId] = nil
            favoriteWorlds.removeAll { $0.id == worldId }
        }
        guard let group else { return }
        _ = try await client.addFavorite(worldId: worldId, group: group)
        favoriteGroupOf[worldId] = group
        var world = worlds[worldId] ?? VRCWorld(id: worldId)
        world.favoriteGroup = group
        favoriteWorlds.append(world)
    }

    func friends(in state: FriendState) -> [VRCUser] {
        Self.byName(friends.values.filter { (states[$0.id] ?? .offline) == state })
    }

    private static func byName(_ users: [VRCUser]) -> [VRCUser] {
        users.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    struct PlaceGroup: Identifiable {
        let location: Location
        let friends: [VRCUser]
        var id: String { location.raw }
    }

    func inGameGroups() -> [PlaceGroup] {
        let inGame = friends(in: .online).filter { $0.parsedLocation.kind == .instance }
        return Dictionary(grouping: inGame) { $0.location ?? "" }
            .map { PlaceGroup(location: Location($0.key), friends: $0.value) }
            .sorted {
                $0.friends.count != $1.friends.count
                    ? $0.friends.count > $1.friends.count
                    : placeName($0.location) < placeName($1.location)
            }
    }

    func hiddenInGame() -> [VRCUser] {
        friends(in: .online).filter { $0.parsedLocation.kind != .instance }
    }

    func friends(at location: String) -> [VRCUser] {
        Self.byName(friends.values.filter { $0.location == location })
    }

    func placeName(_ location: Location) -> String {
        if let id = location.worldId {
            return worlds[id]?.name ?? "Loading…"
        }
        return location.shortLabel
    }

    private func handle(_ event: PipelineEvent) {
        switch event {
        case .friendOnline(let id, let location, let platform, let user):
            update(id, user) { $0.platform = platform ?? $0.platform }
            states[id] = .online
            if let location { setLocation(id, location) }
        case .friendActive(let id, let platform, let user):
            update(id, user) { $0.platform = platform ?? "web" }
            states[id] = .active
            setLocation(id, "offline")
        case .friendOffline(let id):
            states[id] = .offline
            setLocation(id, "offline")
        case .friendLocation(let id, let location, let travelingTo, let user):
            update(id, user) { $0.travelingToLocation = travelingTo }
            states[id] = .online
            if let location { setLocation(id, location) }
        case .friendUpdate(let user):
            update(user.id, user) { _ in }
        case .friendAdd(let id, let user):
            friends[id] = friends[id] ?? user ?? VRCUser(id: id)
            states[id] = user.map(Self.guessState) ?? .offline
            if user == nil { Task { try? await loadFullUser(id) } }
        case .friendDelete(let id):
            friends[id] = nil
            states[id] = nil
            locationSince[id] = nil
        case .userUpdate(let user):
            var merged = me?.merged(with: user) ?? user
            if user.bio.nonEmpty == nil { merged.bio = me?.bio }
            me = merged
        case .notification:
            Task { notifications = (try? await client.notifications()) ?? notifications }
        }
    }

    private func update(_ id: String, _ user: VRCUser?, _ change: (inout VRCUser) -> Void) {
        var f = friends[id] ?? user ?? VRCUser(id: id)
        if let user { f = f.merged(with: user) }
        change(&f)
        friends[id] = f
    }

    private func setLocation(_ id: String, _ location: String) {
        guard var f = friends[id] else { return }
        if f.location != location { locationSince[id] = .now }
        f.location = location
        friends[id] = f
        if let w = Location(location).worldId { loadWorld(w) }
    }
}
