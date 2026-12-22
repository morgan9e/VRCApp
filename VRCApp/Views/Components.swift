import SwiftUI

struct Avatar: View {
    let user: VRCUser
    var state: FriendState = .online
    var size: CGFloat = 44
    var background = Color(.secondarySystemGroupedBackground)

    var body: some View {
        RemoteImage(url: user.thumbnailURL, placeholder: "person.fill")
            .frame(width: size, height: size)
            .clipShape(Circle())
            .saturation(state == .offline ? 0 : 1)
            .opacity(state == .offline ? 0.55 : 1)
            .overlay(alignment: .bottomTrailing) {
                if state != .offline {
                    let dot = max(10, size * 0.28)
                    Circle()
                        .fill(state == .active ? UserStatus.offline.color : user.userStatus.color)
                        .frame(width: dot, height: dot)
                        .overlay(Circle().stroke(background, lineWidth: max(2, size * 0.05)))
                        .offset(x: size * 0.02, y: size * 0.02)
                }
            }
    }
}

struct Chip: View {
    let text: String
    var systemImage: String?
    var tint: Color = .secondary
    var onImage = false
    var isMenu = false

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            Text(text).lineLimit(1)
            if isMenu { Image(systemName: "chevron.down").imageScale(.small).opacity(0.7) }
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundStyle(onImage ? .white : tint)
        .background {
            if onImage { Capsule().fill(.ultraThinMaterial) }
            else { Capsule().fill(tint.opacity(0.15)) }
        }
        .environment(\.colorScheme, onImage ? .dark : colorScheme)
    }

    @Environment(\.colorScheme) private var colorScheme
}

struct StatusChip: View {
    let user: VRCUser
    let state: FriendState

    var body: some View {
        switch state {
        case .online: Chip(text: user.userStatus.label, systemImage: "circle.fill", tint: user.userStatus.color)
        case .active: Chip(text: "Website", systemImage: "globe", tint: .blue)
        case .offline: Chip(text: "Offline", systemImage: "moon.fill", tint: .gray)
        }
    }
}

extension Location.Access {
    var icon: String {
        switch self {
        case .public: "globe"
        case .friendsPlus, .friends: "person.2.fill"
        case .invitePlus, .invite: "envelope.fill"
        case .groupPublic, .groupPlus, .group: "person.3.fill"
        }
    }
}

extension View {
    func card(padding: CGFloat = 14) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct SectionTitle<Trailing: View>: View {
    let title: String
    var count: Int?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.weight(.bold))
            if let count { Text("\(count)").font(.title3.weight(.semibold)).foregroundStyle(.secondary) }
            Spacer()
            trailing
        }
        .padding(.top, 8)
        .padding(.horizontal, 4)
    }
}

extension SectionTitle where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil) {
        self.init(title: title, count: count) { EmptyView() }
    }
}

struct StatTile: View {
    let value: String
    let label: String
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.weight(.bold)).foregroundStyle(tint).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .card(padding: 12)
    }
}

struct InfoRow<Value: View>: View {
    let label: String
    let systemImage: String
    @ViewBuilder var value: Value

    var body: some View {
        HStack {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            value.multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .padding(.vertical, 2)
    }
}

struct FriendRow: View {
    @Environment(AppModel.self) private var model
    let user: VRCUser
    var showPlace = true

    private var state: FriendState { model.states[user.id] ?? .offline }

    var body: some View {
        NavigationLink(value: FriendRoute(id: user.id)) {
            HStack(spacing: 12) {
                Avatar(user: user, state: state, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(user.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(state == .offline ? .secondary : .primary)
                        .lineLimit(1)
                    subtitle
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var subtitle: some View {
        switch state {
        case .offline:
            if let seen = user.lastActivity ?? user.lastLogin {
                Text("Last seen \(seen, format: .relative(presentation: .named))")
            } else {
                Text("Offline")
            }
        case .active:
            Text(user.statusDescription.nonEmpty ?? "On the website")
        case .online:
            let loc = user.parsedLocation
            if loc.kind == .instance && showPlace {
                Text(model.placeName(loc))
            } else {
                Text(user.statusDescription.nonEmpty ?? (showPlace ? loc.shortLabel : user.userStatus.label))
            }
        }
    }
}

struct RowsCard<Item: Identifiable, Row: View>: View {
    let items: [Item]
    @ViewBuilder var row: (Item) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                row(item).padding(.vertical, 10)
                if index < items.count - 1 { Divider().padding(.leading, 54) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct PlaceCard: View {
    @Environment(AppModel.self) private var model
    let location: Location
    let friends: [VRCUser]
    var since: Date?

    private var world: VRCWorld? { location.worldId.flatMap { model.worlds[$0] } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: PlaceRoute(location: location.raw)) {
                ZStack(alignment: .bottomLeading) {
                    RemoteImage(url: world?.imageURL, placeholder: "globe")
                        .frame(height: 112)
                        .frame(maxWidth: .infinity)
                        .clipped()
                    LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.placeName(location))
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Chip(text: location.access.rawValue, systemImage: location.access.icon, onImage: true)
                            if let region = location.regionLabel { Chip(text: region, onImage: true) }
                            if let since {
                                Chip(text: since.formatted(.relative(presentation: .numeric, unitsStyle: .narrow)),
                                     systemImage: "clock", onImage: true)
                            }
                        }
                    }
                    .padding(12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if friends.count > 0 && friends.count <= 3 {
                VStack(spacing: 0) {
                    ForEach(Array(friends.enumerated()), id: \.element.id) { index, friend in
                        NavigationLink(value: FriendRoute(id: friend.id)) {
                            HStack(spacing: 10) {
                                Avatar(user: friend, state: .online, size: 34)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(friend.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    if let status = friend.statusDescription.nonEmpty {
                                        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if index < friends.count - 1 { Divider().padding(.leading, 44) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            } else if !friends.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(friends) { friend in
                            NavigationLink(value: FriendRoute(id: friend.id)) {
                                VStack(spacing: 6) {
                                    Avatar(user: friend, state: .online, size: 52)
                                    Text(friend.name)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .frame(width: 64)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onAppear { if let w = location.worldId { model.loadWorld(w) } }
    }
}

struct PlaceTile: View {
    @Environment(AppModel.self) private var model
    let location: Location
    let friends: [VRCUser]

    private var world: VRCWorld? { location.worldId.flatMap { model.worlds[$0] } }
    private let maxRows = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: PlaceRoute(location: location.raw)) {
                VStack(alignment: .leading, spacing: 0) {
                    RemoteImage(url: world?.thumbnailURL, placeholder: "globe")
                        .aspectRatio(16 / 10, contentMode: .fit)
                        .overlay(alignment: .topLeading) {
                            Chip(text: location.access.rawValue, systemImage: location.access.icon, onImage: true)
                                .padding(6)
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.placeName(location))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2, reservesSpace: true)
                            .multilineTextAlignment(.leading)
                        if let region = location.regionLabel {
                            Text(region).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(friends.prefix(maxRows)) { friend in
                    NavigationLink(value: FriendRoute(id: friend.id)) {
                        HStack(spacing: 7) {
                            Avatar(user: friend, state: .online, size: 26)
                            Text(friend.name).font(.caption.weight(.medium)).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if friends.count > maxRows {
                    NavigationLink(value: PlaceRoute(location: location.raw)) {
                        Text("+\(friends.count - maxRows) more")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear { if let w = location.worldId { model.loadWorld(w) } }
    }
}

struct ProfileHeader: View {
    let user: VRCUser
    let state: FriendState
    var onStatus: ((UserStatus) -> Void)?
    var onMessage: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RemoteImage(url: user.bannerURL, placeholder: "photo")
                .frame(height: 170)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    Avatar(user: user, state: state, size: 88, background: Color(.systemGroupedBackground))
                        .padding(4)
                        .background(Circle().fill(Color(.systemGroupedBackground)))
                        .offset(x: 14, y: 44)
                }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(user.name).font(.title2.weight(.bold)).lineLimit(2)
                    if let pronouns = user.pronouns.nonEmpty {
                        Text(pronouns).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                FlowLayout(spacing: 6) {
                    if let onStatus { statusMenu(onStatus) } else { StatusChip(user: user, state: state) }
                    Chip(text: user.trustRank.label, systemImage: "shield.fill", tint: user.trustRank.color)
                    if let platform = user.platformName, state != .offline {
                        Chip(text: platform, systemImage: "display")
                    }
                    if user.tags?.contains("system_supporter") == true {
                        Chip(text: "VRC+", systemImage: "star.fill", tint: .yellow)
                    }
                }
                if let onMessage {
                    Button(action: onMessage) {
                        HStack(spacing: 6) {
                            Text(user.statusDescription.nonEmpty ?? "Add a status message")
                                .foregroundStyle(user.statusDescription.nonEmpty == nil ? .tertiary : .secondary)
                            Image(systemName: "pencil").imageScale(.small).foregroundStyle(.tertiary)
                        }
                        .font(.callout)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if let status = user.statusDescription.nonEmpty {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 52)
            .padding(.horizontal, 4)
        }
    }

    private func statusMenu(_ onStatus: @escaping (UserStatus) -> Void) -> some View {
        Menu {
            Picker("Status", selection: Binding(get: { user.userStatus }, set: onStatus)) {
                ForEach([UserStatus.joinMe, .active, .askMe, .busy], id: \.self) { Text($0.label).tag($0) }
            }
        } label: {
            Chip(text: user.userStatus.label, systemImage: "circle.fill", tint: user.userStatus.color, isMenu: true)
                .contentShape(Rectangle().inset(by: -8))
        }
        .accessibilityLabel("Status: \(user.userStatus.label)")
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += lineHeight + spacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxX, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += lineHeight + spacing
                x = bounds.minX
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
