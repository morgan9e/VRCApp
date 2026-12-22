import SwiftUI

struct MeView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut = false
    @State private var editing: EditField?
    @State private var savingStatus: UserStatus?
    @State private var statusError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let me = model.me {
                        ProfileHeader(user: shown(me), state: .online, onStatus: setStatus, onMessage: { editing = .message })
                            .disabled(savingStatus != nil)

                        HStack(spacing: 10) {
                            StatTile(value: "\(model.friends.count)", label: "Friends")
                            StatTile(value: "\(model.friends(in: .online).count)", label: "In game", tint: .green)
                            StatTile(value: "\(model.friends(in: .active).count)", label: "Website", tint: .blue)
                        }

                        SectionTitle("Bio")
                        Button { editing = .bio } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Text(me.bio.nonEmpty ?? "Add a bio")
                                    .foregroundStyle(me.bio.nonEmpty == nil ? .secondary : .primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                Image(systemName: "pencil").imageScale(.small).foregroundStyle(.tertiary)
                            }
                            .font(.callout)
                            .contentShape(Rectangle())
                            .card()
                        }
                        .buttonStyle(.plain)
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
                        NotificationHistoryView()
                    } label: {
                        HStack {
                            Label("Notification History", systemImage: "clock.arrow.circlepath")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                        .card()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)

                    NavigationLink {
                        PushSettingsView()
                    } label: {
                        HStack {
                            Label("Notification Settings", systemImage: "bell.badge.fill")
                            Spacer()
                            Text(PushService.shared.isConnected ? "On" : "Off").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                        .card()
                    }
                    .buttonStyle(.plain)

                    Button("Sign Out", role: .destructive) { confirmSignOut = true }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Me")
            .sheet(item: $editing) { EditFieldView(field: $0) }
            .alert("Couldn't change status", isPresented: Binding(get: { statusError != nil }, set: { if !$0 { statusError = nil } })) {
                Button("OK") {}
            } message: {
                Text(statusError ?? "")
            }
            .navigationDestination(for: FriendRoute.self) { FriendDetailView(id: $0.id) }
            .navigationDestination(for: PlaceRoute.self) { PlaceView(location: $0.location) }
            .navigationDestination(for: WorldRoute.self) { WorldView(id: $0.id) }
            .refreshable { await model.refresh(force: true) }
            .confirmationDialog("Sign out of VRChat?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
            }
        }
    }

    private func shown(_ me: VRCUser) -> VRCUser {
        var user = me
        if let savingStatus { user.status = savingStatus.rawValue }
        return user
    }

    private func setStatus(_ status: UserStatus) {
        guard savingStatus == nil, status != model.me?.userStatus else { return }
        savingStatus = status
        Task {
            defer { savingStatus = nil }
            do { try await model.setStatus(status.rawValue, description: nil) }
            catch { statusError = error.localizedDescription }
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
