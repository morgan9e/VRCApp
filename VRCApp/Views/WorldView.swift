import SwiftUI

struct WorldView: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var loadError: String?
    @State private var loading = false

    private var world: VRCWorld? { model.worlds[id] }

    private var instanceRows: [(location: Location, count: Int?, friends: [VRCUser])] {
        let friendGroups = model.inGameGroups().filter { $0.location.worldId == id }
        var seen = Set(friendGroups.map { $0.location.instanceName ?? "" })
        var rows = friendGroups.map { group in
            (location: group.location,
             count: world?.instances?.first { Location("\(id):\($0.instanceId)").instanceName == group.location.instanceName }?.userCount,
             friends: group.friends)
        }
        for ref in (world?.instances ?? []).sorted(by: { $0.userCount > $1.userCount }) {
            let loc = Location("\(id):\(ref.instanceId)")
            guard seen.insert(loc.instanceName ?? "").inserted else { continue }
            rows.append((location: loc, count: ref.userCount, friends: []))
        }
        return rows
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RemoteImage(url: world?.imageURL, placeholder: "globe")
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text(world?.name ?? "Loading…").font(.title2.weight(.bold))
                    if let author = world?.authorName {
                        Text("by \(author)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let group = model.favoriteGroupOf[id] {
                        let label = model.favoriteGroups.first { $0.name == group }?.label ?? group
                        Chip(text: "In \(label)", systemImage: "star.fill", tint: .yellow)
                    }
                }
                .padding(.horizontal, 4)

                HStack(spacing: 10) {
                    StatTile(value: world?.occupants.map { $0.formatted() } ?? "–", label: "Here now", tint: .green)
                    StatTile(value: world?.visits.map { $0.formatted(.number.notation(.compactName)) } ?? "–", label: "Visits")
                    StatTile(value: world?.favorites.map { $0.formatted(.number.notation(.compactName)) } ?? "–", label: "Favorites")
                }

                let rows = instanceRows
                if !rows.isEmpty {
                    SectionTitle("Instances", count: rows.count)
                    VStack(spacing: 10) {
                        ForEach(rows, id: \.location.raw) { row in
                            InstanceRow(location: row.location, count: row.count, capacity: world?.capacity, friends: row.friends)
                        }
                    }
                } else if world != nil {
                    Label("No open public instances", systemImage: "moon.zzz")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .card()
                }

                if let world {
                    if let description = world.description.nonEmpty {
                        SectionTitle("Description")
                        Text(description).font(.callout).textSelection(.enabled).card()
                    }

                    SectionTitle("Details")
                    VStack(spacing: 8) {
                        if let cap = world.capacity {
                            InfoRow(label: "Capacity", systemImage: "person.3") {
                                Text(world.recommendedCapacity.map { "\($0) rec. · \(cap) max" } ?? "\(cap)")
                            }
                        }
                        if let pub = world.publicOccupants, let priv = world.privateOccupants {
                            InfoRow(label: "Public / private", systemImage: "person.2") { Text("\(pub) / \(priv)") }
                        }
                        if let created = world.createdAt {
                            InfoRow(label: "Published", systemImage: "calendar") {
                                Text(created.formatted(date: .abbreviated, time: .omitted))
                            }
                        }
                        if let updated = world.updatedAt {
                            InfoRow(label: "Updated", systemImage: "arrow.triangle.2.circlepath") {
                                Text(updated.formatted(date: .abbreviated, time: .omitted))
                            }
                        }
                    }
                    .card()

                    if !world.authorTags.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(world.authorTags, id: \.self) { Chip(text: $0, systemImage: "tag") }
                        }
                    }
                }

                if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(world?.name ?? "World")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { FavoriteWorldButton(worldId: id) }
        }
        .refreshable { await load() }
        .task(id: id) { await load() }
    }

    private func load() async {
        do {
            try await model.reloadWorld(id)
            loadError = nil
        } catch {
            loadError = "Couldn't load the world: \(error.localizedDescription)"
        }
    }
}

struct InstanceRow: View {
    let location: Location
    let count: Int?
    let capacity: Int?
    let friends: [VRCUser]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                NavigationLink(value: PlaceRoute(location: location.raw)) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: location.access.icon).foregroundStyle(.tint)
                            Text(location.access.rawValue).font(.subheadline.weight(.semibold))
                            Text("#\(location.instanceName ?? "")").font(.subheadline).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 10) {
                            if let region = location.regionLabel {
                                Label(region, systemImage: "mappin.and.ellipse")
                            }
                            if let count {
                                Label(capacity.map { "\(count)/\($0)" } ?? "\(count)", systemImage: "person.fill")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                InviteMeButton(location: location.raw, compact: true)
            }
            if !friends.isEmpty {
                HStack(spacing: -8) {
                    ForEach(friends.prefix(6)) { Avatar(user: $0, state: .online, size: 28) }
                    Text(friends.count == 1 ? friends[0].name : "\(friends.count) friends")
                        .font(.caption.weight(.medium))
                        .padding(.leading, 14)
                        .lineLimit(1)
                }
            }
        }
        .card(padding: 12)
    }
}
