import SwiftUI

struct FriendRoute: Hashable { let id: String }
struct PlaceRoute: Hashable { let location: String }

struct FriendsView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var showOffline = false
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .card()
                    }
                    if search.isEmpty {
                        summary
                        inGame
                        website
                        offline
                    } else {
                        searchResults
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Friends")
            .searchable(text: $search, prompt: "Search friends")
            .refreshable { await model.refresh(force: true) }
            .navigationDestination(for: FriendRoute.self) { FriendDetailView(id: $0.id) }
            .navigationDestination(for: PlaceRoute.self) { PlaceView(location: $0.location) }
            .navigationDestination(for: WorldRoute.self) { WorldView(id: $0.id) }
            .overlay {
                if model.friends.isEmpty && model.isRefreshing { ProgressView() }
            }
            #if DEBUG
            .onChange(of: model.friends.isEmpty, initial: true) { _, empty in
                guard !empty, path.isEmpty else { return }
                let args = ProcessInfo.processInfo.arguments
                guard let i = args.firstIndex(of: "-debugOpen"), i + 1 < args.count else { return }
                let group = model.inGameGroups().first
                switch args[i + 1] {
                case "friend": if let f = group?.friends.first { path.append(FriendRoute(id: f.id)) }
                case "place": if let g = group { path.append(PlaceRoute(location: g.location.raw)) }
                case "world": if let w = group?.location.worldId { path.append(WorldRoute(id: w)) }
                default: break
                }
            }
            #endif
        }
    }

    private var summary: some View {
        HStack(spacing: 10) {
            StatTile(value: "\(model.friends(in: .online).count)", label: "In game", tint: .green)
            StatTile(value: "\(model.friends(in: .active).count)", label: "Website", tint: .blue)
            StatTile(value: "\(model.friends(in: .offline).count)", label: "Offline", tint: .secondary)
        }
    }

    @ViewBuilder
    private var inGame: some View {
        let groups = model.inGameGroups()
        let hidden = model.hiddenInGame()
        if !groups.isEmpty || !hidden.isEmpty {
            SectionTitle(title: "In Game", count: model.friends(in: .online).count) {
                LiveLabel(isLive: model.isLive)
            }
            LazyVGrid(columns: twoColumns, alignment: .leading, spacing: 10) {
                ForEach(groups) { group in
                    PlaceTile(location: group.location, friends: group.friends)
                }
            }
            if !hidden.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Label("Private or traveling", systemImage: "lock.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                    RowsCard(items: hidden) { FriendRow(user: $0) }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var website: some View {
        let list = model.friends(in: .active)
        if !list.isEmpty {
            SectionTitle("Website", count: list.count)
            RowsCard(items: list) { FriendRow(user: $0) }
        }
    }

    @ViewBuilder
    private var offline: some View {
        let list = model.friends(in: .offline).sorted {
            ($0.lastActivity ?? $0.lastLogin ?? .distantPast) > ($1.lastActivity ?? $1.lastLogin ?? .distantPast)
        }
        if !list.isEmpty {
            SectionTitle(title: "Offline", count: list.count) {
                Button(showOffline ? "Hide" : "Show") {
                    withAnimation(.snappy) { showOffline.toggle() }
                }
                .font(.subheadline.weight(.semibold))
            }
            if showOffline {
                RowsCard(items: list) { FriendRow(user: $0) }
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        let matches = model.friends.values
            .filter { $0.name.localizedCaseInsensitiveContains(search) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if matches.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            RowsCard(items: matches) { FriendRow(user: $0) }
                .padding(.top, 8)
        }
    }
}

struct LiveLabel: View {
    let isLive: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(isLive ? .green : .gray).frame(width: 7, height: 7)
            Text(isLive ? "Live" : "Not live")
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }
}
