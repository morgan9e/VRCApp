import SwiftUI

struct FriendDetailView: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var loadError: String?

    var body: some View {
        if let user = model.friends[id] {
            content(user)
        } else {
            ContentUnavailableView("Not a friend anymore", systemImage: "person.slash")
        }
    }

    private func content(_ user: VRCUser) -> some View {
        let state = model.states[id] ?? .offline
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ProfileHeader(user: user, state: state)

                SectionTitle("Now")
                now(user, state)

                if let bio = user.bio.nonEmpty {
                    SectionTitle("Bio")
                    Text(bio).font(.callout).textSelection(.enabled).card()
                }

                if let links = user.bioLinks?.compactMap(URL.init(string:)), !links.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(links, id: \.self) { url in
                            Link(destination: url) {
                                Chip(text: url.host() ?? url.absoluteString, systemImage: "link", tint: .accentColor)
                            }
                        }
                    }
                }

                SectionTitle("Info")
                VStack(spacing: 8) {
                    if let d = user.lastLogin {
                        InfoRow(label: "Last login", systemImage: "arrow.right.circle") {
                            Text(d, format: .relative(presentation: .named))
                        }
                    }
                    if let d = user.lastActivity {
                        InfoRow(label: "Last activity", systemImage: "clock") {
                            Text(d, format: .relative(presentation: .named))
                        }
                    }
                    if let p = Platform.name(user.last_platform) {
                        InfoRow(label: "Last platform", systemImage: "display") { Text(p) }
                    }
                    if let d = user.dateJoined {
                        InfoRow(label: "Joined VRChat", systemImage: "calendar") {
                            Text(d.formatted(date: .abbreviated, time: .omitted))
                        }
                    }
                    if user.ageVerified == true {
                        InfoRow(label: "Age verified", systemImage: "checkmark.seal") { Text("Yes") }
                    }
                }
                .card()

                if let note = user.note.nonEmpty {
                    SectionTitle("Your note")
                    Text(note).font(.callout).card()
                }

                if let badges = user.badges, !badges.isEmpty {
                    SectionTitle("Badges", count: badges.count)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(badges) { badge in
                                VStack(spacing: 6) {
                                    RemoteImage(url: URL(string: badge.badgeImageUrl ?? ""), placeholder: "rosette", contentMode: .fit)
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(badge.badgeName ?? "")
                                        .font(.caption2)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .frame(width: 76)
                                }
                            }
                        }
                        .padding(.horizontal, 4)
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
        .navigationTitle(user.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: id) {
            do { try await model.loadFullUser(id); loadError = nil }
            catch { loadError = error.localizedDescription }
        }
    }

    @ViewBuilder
    private func now(_ user: VRCUser, _ state: FriendState) -> some View {
        let loc = user.parsedLocation
        switch (state, loc.kind) {
        case (.online, .instance):
            PlaceCard(location: loc, friends: model.friends(at: loc.raw).filter { $0.id != user.id },
                      since: model.locationSince[user.id])
            InviteMeButton(location: loc.raw)
        case (.offline, _):
            nowRow("Offline", detail: (user.lastActivity ?? user.lastLogin).map {
                "Last seen \($0.formatted(.relative(presentation: .named)))"
            }, icon: "moon.zzz.fill", tint: .gray)
        case (.active, _):
            nowRow("On the website", detail: "Not in game", icon: "globe", tint: .blue)
        case (_, .traveling):
            nowRow("Traveling", detail: "Moving to another world", icon: "airplane", tint: .orange)
        default:
            nowRow("In a private world", detail: "Location is hidden", icon: "lock.fill", tint: .purple)
        }
    }

    private func nowRow(_ title: String, detail: String?, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .card()
    }
}
