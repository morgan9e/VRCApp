import SwiftUI

struct WorldRoute: Hashable { let id: String }

struct InviteMeButton: View {
    @Environment(AppModel.self) private var model
    let location: String
    var compact = false

    private enum Phase: Equatable { case idle, sending, sent, failed(String) }
    @State private var phase: Phase = .idle

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: send) {
                HStack(spacing: 6) {
                    switch phase {
                    case .sending: ProgressView().controlSize(.small)
                    case .sent: Image(systemName: "checkmark.circle.fill")
                    default: Image(systemName: "paperplane.fill")
                    }
                    Text(phase == .sent ? "Invite sent" : "Invite Me")
                }
                .font((compact ? Font.caption : .body).weight(.semibold))
                .frame(maxWidth: compact ? nil : .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(compact ? .small : .large)
            .tint(phase == .sent ? .green : .accentColor)
            .disabled(phase == .sending || phase == .sent)

            if case .failed(let message) = phase, !compact {
                Text(message).font(.caption).foregroundStyle(.red)
            } else if phase == .sent, !compact {
                Text("Check your invites in VRChat.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func send() {
        phase = .sending
        Task {
            do {
                try await model.client.inviteSelf(to: location)
                phase = .sent
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

struct FavoriteWorldButton: View {
    @Environment(AppModel.self) private var model
    let worldId: String
    @State private var busy = false
    @State private var error: String?

    private var current: String? { model.favoriteGroupOf[worldId] }

    var body: some View {
        Menu {
            Section(current == nil ? "Add to favorites" : "Move to") {
                ForEach(model.favoriteGroups) { group in
                    let count = model.favoriteCount(in: group.name)
                    Button {
                        change(to: group.name)
                    } label: {
                        if current == group.name {
                            Label("\(group.label) (\(count))", systemImage: "checkmark")
                        } else {
                            Text("\(group.label) (\(count)/100)")
                        }
                    }
                    .disabled(current == group.name || count >= 100)
                }
            }
            if current != nil {
                Button("Remove from favorites", systemImage: "star.slash", role: .destructive) { change(to: nil) }
            }
        } label: {
            Group {
                if busy { ProgressView().controlSize(.small) }
                else { Image(systemName: current == nil ? "star" : "star.fill") }
            }
            .foregroundStyle(current == nil ? Color.primary : .yellow)
        }
        .disabled(busy || !model.favoritesLoaded)
        .task { try? await model.loadFavorites() }
        .alert("Couldn't update favorites", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .accessibilityLabel(current == nil ? "Add to favorites" : "Favorite")
    }

    private func change(to group: String?) {
        busy = true
        Task {
            do { try await model.setFavorite(worldId: worldId, group: group) }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct WorldTile: View {
    @Environment(AppModel.self) private var model
    let world: VRCWorld

    private var friendsThere: Int {
        model.friends.values.count(where: { $0.parsedLocation.worldId == world.id })
    }

    var body: some View {
        NavigationLink(value: WorldRoute(id: world.id)) {
            VStack(alignment: .leading, spacing: 0) {
                RemoteImage(url: world.thumbnailURL, placeholder: "globe")
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .overlay(alignment: .topLeading) {
                        if friendsThere > 0 {
                            Chip(text: "\(friendsThere)", systemImage: "person.2.fill", onImage: true).padding(6)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(world.name ?? "World")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 4) {
                        Image(systemName: "person.fill")
                        Text("\(world.occupants ?? 0) now")
                        if let author = world.authorName {
                            Text("· \(author)").lineLimit(1)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

let twoColumns = [GridItem(.flexible(), spacing: 10, alignment: .top),
                  GridItem(.flexible(), spacing: 10, alignment: .top)]
