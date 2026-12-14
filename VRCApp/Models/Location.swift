import Foundation

struct Location: Hashable {
    enum Kind: Hashable {
        case offline
        case hidden
        case traveling
        case instance
    }

    enum Access: String {
        case `public` = "Public"
        case friendsPlus = "Friends+"
        case friends = "Friends"
        case invitePlus = "Invite+"
        case invite = "Invite"
        case groupPublic = "Group Public"
        case groupPlus = "Group+"
        case group = "Group"
    }

    let raw: String
    let kind: Kind
    var worldId: String?
    var instanceName: String?
    var access: Access = .public
    var region: String?
    var ownerId: String?

    init(_ raw: String) {
        self.raw = raw
        switch raw {
        case "", "offline", "offline:offline":
            kind = .offline
            return
        case "private", "private:private":
            kind = .hidden
            return
        case "traveling", "traveling:traveling":
            kind = .traveling
            return
        default:
            break
        }
        guard raw.hasPrefix("wrld_"), let colon = raw.firstIndex(of: ":") else {
            kind = .hidden
            return
        }
        kind = .instance
        worldId = String(raw[..<colon])
        let rest = raw[raw.index(after: colon)...]
        let parts = rest.split(separator: "~").map(String.init)
        instanceName = parts.first

        var isPrivate = false, canRequestInvite = false
        var groupAccess: String?
        for part in parts.dropFirst() {
            let (key, value) = Location.split(part)
            switch key {
            case "hidden": access = .friendsPlus; ownerId = value
            case "friends": access = .friends; ownerId = value
            case "private": isPrivate = true; ownerId = value
            case "canRequestInvite": canRequestInvite = true
            case "group": ownerId = value
            case "groupAccessType": groupAccess = value
            case "region": region = value
            default: break
            }
        }
        if isPrivate { access = canRequestInvite ? .invitePlus : .invite }
        if let groupAccess {
            access = switch groupAccess {
            case "public": .groupPublic
            case "plus": .groupPlus
            default: .group
            }
        }
    }

    private static func split(_ part: String) -> (String, String?) {
        guard let open = part.firstIndex(of: "("), part.hasSuffix(")") else { return (part, nil) }
        let key = String(part[..<open])
        let value = String(part[part.index(after: open)..<part.index(before: part.endIndex)])
        return (key, value)
    }

    var regionLabel: String? {
        switch region {
        case nil, "us": "US West"
        case "use": "US East"
        case "eu": "Europe"
        case "jp": "Japan"
        case let r?: r.uppercased()
        }
    }

    var shortLabel: String {
        switch kind {
        case .offline: "Offline"
        case .hidden: "Private"
        case .traveling: "Traveling"
        case .instance: "#\(instanceName ?? "?")"
        }
    }
}
