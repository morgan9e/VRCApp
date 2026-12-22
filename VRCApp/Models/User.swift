import SwiftUI

struct VRCUser: Codable, Identifiable, Hashable {
    let id: String
    var displayName: String?
    var status: String?
    var statusDescription: String?
    var bio: String?
    var bioLinks: [String]?
    var pronouns: String?
    var tags: [String]?
    var location: String?
    var travelingToLocation: String?
    var platform: String?
    var last_platform: String?
    var last_login: String?
    var last_activity: String?
    var date_joined: String?
    var currentAvatarImageUrl: String?
    var currentAvatarThumbnailImageUrl: String?
    var profilePicOverride: String?
    var profilePicOverrideThumbnail: String?
    var userIcon: String?
    var iconUrl: String?
    var bannerUrl: String?
    var last_mobile: String?
    var note: String?
    var isFriend: Bool?
    var ageVerified: Bool?
    var badges: [Badge]?

    var onlineFriends: [String]?
    var activeFriends: [String]?
    var offlineFriends: [String]?

    struct Badge: Codable, Hashable, Identifiable {
        var badgeId: String
        var badgeName: String?
        var badgeImageUrl: String?
        var showcased: Bool?
        var id: String { badgeId }
    }

    func merged(with other: VRCUser) -> VRCUser {
        var u = self
        u.displayName = other.displayName ?? displayName
        u.status = other.status ?? status
        u.statusDescription = other.statusDescription ?? statusDescription
        u.bio = other.bio ?? bio
        u.bioLinks = other.bioLinks ?? bioLinks
        u.pronouns = other.pronouns ?? pronouns
        u.tags = other.tags ?? tags
        u.location = other.location.nonEmpty ?? location
        u.travelingToLocation = other.travelingToLocation ?? travelingToLocation
        u.platform = other.platform ?? platform
        u.last_platform = other.last_platform ?? last_platform
        u.last_login = other.last_login ?? last_login
        u.last_activity = other.last_activity ?? last_activity
        u.date_joined = other.date_joined ?? date_joined
        u.currentAvatarImageUrl = other.currentAvatarImageUrl ?? currentAvatarImageUrl
        u.currentAvatarThumbnailImageUrl = other.currentAvatarThumbnailImageUrl ?? currentAvatarThumbnailImageUrl
        u.profilePicOverride = other.profilePicOverride ?? profilePicOverride
        u.profilePicOverrideThumbnail = other.profilePicOverrideThumbnail ?? profilePicOverrideThumbnail
        u.userIcon = other.userIcon ?? userIcon
        u.iconUrl = other.iconUrl ?? iconUrl
        u.bannerUrl = other.bannerUrl ?? bannerUrl
        u.last_mobile = other.last_mobile ?? last_mobile
        u.note = other.note ?? note
        u.isFriend = other.isFriend ?? isFriend
        u.ageVerified = other.ageVerified ?? ageVerified
        u.badges = other.badges ?? badges
        u.onlineFriends = other.onlineFriends ?? onlineFriends
        u.activeFriends = other.activeFriends ?? activeFriends
        u.offlineFriends = other.offlineFriends ?? offlineFriends
        return u
    }

    var name: String { displayName ?? "Unknown" }

    var thumbnailURL: URL? {
        VRCImage.url(iconUrl.nonEmpty ?? userIcon.nonEmpty ?? profilePicOverrideThumbnail.nonEmpty
            ?? currentAvatarThumbnailImageUrl.nonEmpty ?? currentAvatarImageUrl, size: 256)
    }

    var bannerURL: URL? {
        VRCImage.url(bannerUrl.nonEmpty ?? profilePicOverride.nonEmpty ?? currentAvatarImageUrl, size: 1024)
    }

    var userStatus: UserStatus { UserStatus(rawValue: status ?? "") ?? .offline }
    var trustRank: TrustRank { TrustRank(tags: tags ?? []) }
    var parsedLocation: Location { Location(location ?? "") }
    var platformName: String? { Platform.name(platform.nonEmpty ?? last_platform) }

    var lastLogin: Date? { VRCDate.parse(last_login) }
    var lastActivity: Date? { VRCDate.parse(last_activity) }
    var dateJoined: Date? { VRCDate.parse(date_joined) }
}

struct VRCProfile: Decodable {
    var bio: String?
}

enum FriendState: String {
    case online
    case active
    case offline
}

enum UserStatus: String {
    case joinMe = "join me"
    case active
    case askMe = "ask me"
    case busy
    case offline

    var label: String {
        switch self {
        case .joinMe: "Join Me"
        case .active: "Online"
        case .askMe: "Ask Me"
        case .busy: "Do Not Disturb"
        case .offline: "Offline"
        }
    }

    var color: Color {
        switch self {
        case .joinMe: Color(red: 0.26, green: 0.75, blue: 1.0)
        case .active: Color(red: 0.32, green: 0.80, blue: 0.40)
        case .askMe: Color(red: 0.98, green: 0.60, blue: 0.20)
        case .busy: Color(red: 0.86, green: 0.20, blue: 0.20)
        case .offline: .gray
        }
    }
}

enum TrustRank {
    case visitor, newUser, user, known, trusted

    init(tags: [String]) {
        let t = Set(tags)
        if t.contains("system_trust_veteran") { self = .trusted }
        else if t.contains("system_trust_trusted") { self = .known }
        else if t.contains("system_trust_known") { self = .user }
        else if t.contains("system_trust_basic") { self = .newUser }
        else { self = .visitor }
    }

    var label: String {
        switch self {
        case .visitor: "Visitor"
        case .newUser: "New User"
        case .user: "User"
        case .known: "Known User"
        case .trusted: "Trusted User"
        }
    }

    var color: Color {
        switch self {
        case .visitor: Color(red: 0.80, green: 0.80, blue: 0.80)
        case .newUser: Color(red: 0.09, green: 0.47, blue: 1.0)
        case .user: Color(red: 0.17, green: 0.81, blue: 0.36)
        case .known: Color(red: 1.0, green: 0.48, blue: 0.26)
        case .trusted: Color(red: 0.51, green: 0.26, blue: 0.90)
        }
    }
}

enum Platform {
    static func name(_ raw: String?) -> String? {
        switch raw {
        case "standalonewindows": "PC"
        case "android": "Android / Quest"
        case "ios": "iOS"
        case "web": "Website"
        case nil, "": nil
        case let other?: other
        }
    }
}

enum VRCImage {
    static func url(_ raw: String?, size: Int) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        if let m = raw.firstMatch(of: /\/(?:image|file)\/(file_[A-Za-z0-9-]+)\/(\d+)/) {
            return URL(string: "https://api.vrchat.cloud/api/1/image/\(m.1)/\(m.2)/\(size)")
        }
        return URL(string: raw)
    }
}

enum VRCDate {
    nonisolated(unsafe) private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    static func parse(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        if let d = withFraction.date(from: s) ?? plain.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }
}

extension Optional where Wrapped == String {
    var nonEmpty: String? {
        switch self {
        case let s? where !s.isEmpty: s
        default: nil
        }
    }
}
