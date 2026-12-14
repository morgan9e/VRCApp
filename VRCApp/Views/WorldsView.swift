import SwiftUI

struct WorldsView: View {
    @Environment(AppModel.self) private var model
    @State private var error: String?
    @State private var search = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.red).card()
                    }

                    let active = activeWorlds
                    if !active.isEmpty && search.isEmpty {
                        SectionTitle("Friends are here", count: active.count)
                        LazyVGrid(columns: twoColumns, spacing: 10) {
                            ForEach(active) { WorldTile(world: $0) }
                        }
                    }

                    if !model.favoritesLoaded {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    } else {
                        ForEach(model.favoriteGroups) { group in
                            let worlds = favorites(in: group.name)
                            if !worlds.isEmpty || search.isEmpty {
                                SectionTitle(group.label, count: worlds.count)
                                if worlds.isEmpty {
                                    Text("No worlds yet. Tap ☆ on a world to add it.")
                                        .font(.subheadline).foregroundStyle(.secondary).card()
                                } else {
                                    LazyVGrid(columns: twoColumns, spacing: 10) {
                                        ForEach(worlds) { WorldTile(world: $0) }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Worlds")
            .searchable(text: $search, prompt: "Search favorites")
            .refreshable { await load(force: true) }
            .task { await load(force: false) }
            .navigationDestination(for: WorldRoute.self) { WorldView(id: $0.id) }
            .navigationDestination(for: PlaceRoute.self) { PlaceView(location: $0.location) }
            .navigationDestination(for: FriendRoute.self) { FriendDetailView(id: $0.id) }
        }
    }

    private var activeWorlds: [VRCWorld] {
        var counts: [String: Int] = [:]
        for f in model.friends(in: .online) {
            if let w = f.parsedLocation.worldId { counts[w, default: 0] += 1 }
        }
        return counts.sorted { $0.value > $1.value }.compactMap { model.worlds[$0.key] }
    }

    private func favorites(in group: String) -> [VRCWorld] {
        model.favoriteWorlds
            .filter { (model.favoriteGroupOf[$0.id] ?? $0.favoriteGroup) == group }
            .filter { search.isEmpty || ($0.name ?? "").localizedCaseInsensitiveContains(search) }
            .map { model.worlds[$0.id] ?? $0 }
    }

    private func load(force: Bool) async {
        do {
            try await model.loadFavorites(force: force)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
