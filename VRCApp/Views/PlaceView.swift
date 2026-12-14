import SwiftUI

struct PlaceView: View {
    @Environment(AppModel.self) private var model
    let location: String
    @State private var instance: VRCInstance?
    @State private var loadError: String?

    private var loc: Location { Location(location) }
    private var world: VRCWorld? { loc.worldId.flatMap { model.worlds[$0] } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RemoteImage(url: world?.imageURL, placeholder: "globe")
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

                VStack(alignment: .leading, spacing: 8) {
                    Text(world?.name ?? "Loading…").font(.title2.weight(.bold))
                    if let author = world?.authorName {
                        Text("by \(author)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    FlowLayout(spacing: 6) {
                        Chip(text: loc.access.rawValue, systemImage: loc.access.icon, tint: .accentColor)
                        if let region = loc.regionLabel { Chip(text: region, systemImage: "mappin.and.ellipse") }
                        Chip(text: "#\(loc.instanceName ?? "?")", systemImage: "number")
                    }
                }
                .padding(.horizontal, 4)

                InviteMeButton(location: location)

                HStack(spacing: 10) {
                    StatTile(value: playersText, label: "Players here")
                    StatTile(value: world?.occupants.map { $0.formatted() } ?? "–", label: "In this world")
                }

                if let platforms = instance?.platforms?.filter({ $0.value > 0 }), platforms.count > 1 {
                    HStack(spacing: 10) {
                        ForEach(platforms.sorted(by: { $0.value > $1.value }), id: \.key) { key, count in
                            StatTile(value: "\(count)", label: Platform.name(key) ?? key)
                        }
                    }
                }

                let here = model.friends(at: location)
                if !here.isEmpty {
                    SectionTitle("Friends here", count: here.count)
                    RowsCard(items: here) { FriendRow(user: $0, showPlace: false) }
                }

                if let worldId = loc.worldId {
                    NavigationLink(value: WorldRoute(id: worldId)) {
                        HStack(spacing: 12) {
                            RemoteImage(url: world?.thumbnailURL, placeholder: "globe")
                                .frame(width: 64, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("World details").font(.subheadline.weight(.semibold))
                                Text("Description, other instances, favorites")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .card(padding: 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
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
            if let worldId = loc.worldId {
                ToolbarItem(placement: .topBarTrailing) { FavoriteWorldButton(worldId: worldId) }
            }
        }
        .refreshable { await load() }
        .task(id: location) { await load() }
    }

    private var playersText: String {
        guard let count = instance?.playerCount else { return loadError == nil ? "…" : "–" }
        if let cap = instance?.capacity ?? world?.capacity { return "\(count)/\(cap)" }
        return "\(count)"
    }

    private func load() async {
        if let w = loc.worldId { model.loadWorld(w) }
        do {
            instance = try await model.client.instance(location)
            loadError = nil
        } catch {
            loadError = "Couldn't load the instance: \(error.localizedDescription)"
        }
    }
}
