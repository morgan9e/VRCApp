import Foundation

struct VRCWorld: Codable, Identifiable, Hashable {
    let id: String
    var name: String?
    var description: String?
    var authorId: String?
    var authorName: String?
    var imageUrl: String?
    var thumbnailImageUrl: String?
    var capacity: Int?
    var recommendedCapacity: Int?
    var visits: Int?
    var favorites: Int?
    var occupants: Int?
    var tags: [String]?
    var created_at: String?
    var updated_at: String?
    var publicOccupants: Int?
    var privateOccupants: Int?
    var instances: [InstanceRef]?
    var favoriteGroup: String?

    struct InstanceRef: Codable, Hashable, Identifiable {
        let instanceId: String
        let userCount: Int
        var id: String { instanceId }

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            instanceId = try c.decode(String.self)
            userCount = (try? c.decode(Int.self)) ?? 0
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(instanceId)
            try c.encode(userCount)
        }
    }

    var thumbnailURL: URL? { URL(string: thumbnailImageUrl ?? imageUrl ?? "") }
    var imageURL: URL? { URL(string: imageUrl ?? thumbnailImageUrl ?? "") }
    var createdAt: Date? { VRCDate.parse(created_at) }
    var updatedAt: Date? { VRCDate.parse(updated_at) }

    var authorTags: [String] {
        (tags ?? []).compactMap { $0.hasPrefix("author_tag_") ? String($0.dropFirst("author_tag_".count)) : nil }
    }
}

struct FavoriteGroup: Codable, Hashable, Identifiable {
    let id: String
    var name: String
    var displayName: String?
    var type: String?
    var visibility: String?

    var label: String { displayName.nonEmpty ?? name }
}

struct VRCFavorite: Codable, Hashable, Identifiable {
    let id: String
    var favoriteId: String
    var type: String?
    var tags: [String]?
}

struct VRCInstance: Codable, Hashable {
    var id: String?
    var name: String?
    var n_users: Int?
    var userCount: Int?
    var capacity: Int?
    var platforms: [String: Int]?
    var full: Bool?
    var closedAt: String?

    var playerCount: Int? { userCount ?? n_users }
}

struct VRCNotification: Codable, Identifiable, Hashable {
    let id: String
    var type: String?
    var senderUserId: String?
    var senderUsername: String?
    var message: String?
    var created_at: String?
    var seen: Bool?

    var createdAt: Date? { VRCDate.parse(created_at) }

    var typeLabel: String {
        switch type {
        case "friendRequest": "Friend request"
        case "invite": "Invite"
        case "requestInvite": "Invite request"
        case "inviteResponse", "requestInviteResponse": "Invite response"
        case "votetokick": "Vote to kick"
        case let t?: t
        case nil: "Notification"
        }
    }
}
