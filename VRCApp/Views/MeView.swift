import SwiftUI

struct MeView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let me = model.me {
                        ProfileHeader(user: me, state: .online)

                        HStack(spacing: 10) {
                            StatTile(value: "\(model.friends.count)", label: "Friends")
                            StatTile(value: "\(model.friends(in: .online).count)", label: "In game", tint: .green)
                            StatTile(value: "\(model.friends(in: .active).count)", label: "Website", tint: .blue)
                        }

                        if let bio = me.bio.nonEmpty {
                            SectionTitle("Bio")
                            Text(bio).font(.callout).card()
                        }
                    }

                    SectionTitle("Notifications", count: model.notifications.count)
                    if model.notifications.isEmpty {
                        Label("Nothing pending", systemImage: "bell.slash")
                            .foregroundStyle(.secondary)
                            .card()
                    } else {
                        RowsCard(items: model.notifications) { NotificationRow(notification: $0) }
                    }

                    if let d = model.me?.dateJoined {
                        Text("On VRChat since \(d.formatted(date: .long, time: .omitted))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 8)
                    }

                    NavigationLink {
                        PushSettingsView()
                    } label: {
                        HStack {
                            Label("Notifications", systemImage: "bell.badge.fill")
                            Spacer()
                            Text(PushService.shared.isConnected ? "On" : "Off").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                        .card()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)

                    Button(role: .destructive) {
                        confirmSignOut = true
                    } label: {
                        Text("Sign Out").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Me")
            .refreshable { await model.refresh(force: true) }
            .confirmationDialog("Sign out of VRChat?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
            }
        }
    }
}

struct NotificationRow: View {
    let notification: VRCNotification

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(notification.typeLabel).font(.subheadline.weight(.semibold))
                    Spacer()
                    if let d = notification.createdAt {
                        Text(d, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let sender = notification.senderUsername { Text(sender).font(.footnote) }
                if let message = notification.message.nonEmpty {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var icon: String {
        switch notification.type {
        case "friendRequest": "person.badge.plus"
        case "invite", "requestInvite": "envelope.fill"
        default: "bell.fill"
        }
    }
}
