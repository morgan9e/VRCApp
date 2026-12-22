import SwiftUI

struct NotificationHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var push = PushService.shared
    @State private var items: [PushService.HistoryItem] = []
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var loaded = false
    @State private var error: String?
    @State private var confirmClear = false

    var body: some View {
        List {
            if let error, !items.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            ForEach(days, id: \.day) { group in
                Section(title(for: group.day)) {
                    ForEach(group.items) { row($0) }
                }
            }
            if hasMore {
                Button("Load Older") { Task { await loadOlder() } }
                    .disabled(isLoading)
            }
        }
        .overlay { placeholder }
        .navigationTitle("Notification History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", role: .destructive) { confirmClear = true }
                        .confirmationDialog("Clear notification history?", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("Clear History", role: .destructive) { Task { await clear() } }
                        } message: {
                            Text("This deletes it from the push server and can't be undone.")
                        }
                }
            }
        }
        .task(id: push.isConnected) { await reload() }
        .refreshable { await reload() }
        .onChange(of: push.receivedCount) { Task { await reload() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await reload() } }
        }
    }

    // MARK: - Rows

    private var days: [(day: Date, items: [PushService.HistoryItem])] {
        Dictionary(grouping: items) { Calendar.current.startOfDay(for: $0.date) }
            .sorted { $0.key > $1.key }
            .map { (day: $0.key, items: $0.value) }
    }

    private func title(for day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month().day())
    }

    @ViewBuilder private func row(_ item: PushService.HistoryItem) -> some View {
        if let id = item.userId, model.friends[id] != nil {
            NavigationLink(value: FriendRoute(id: id)) { label(item) }
        } else {
            label(item)
        }
    }

    private func label(_ item: PushService.HistoryItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.icon)
                .font(.footnote)
                .foregroundStyle(.tint)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title).font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(item.date, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(.secondary)
                }
                Text(item.body).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var placeholder: some View {
        if items.isEmpty {
            if !push.isConnected {
                ContentUnavailableView("Not connected", systemImage: "bell.slash",
                                       description: Text("Set up the push server in Notification Settings."))
            } else if let error {
                ContentUnavailableView("Couldn't load history", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if loaded {
                ContentUnavailableView("No notifications yet", systemImage: "bell",
                                       description: Text("New ones show up here."))
            } else {
                ProgressView()
            }
        }
    }

    // MARK: - Loading

    private func reload() async {
        guard push.isConnected else {
            items = []
            hasMore = false
            return
        }
        await load {
            let page = try await push.history()
            items = page.items
            hasMore = page.more
            loaded = true
        }
    }

    private func loadOlder() async {
        guard !isLoading, let last = items.last else { return }
        await load {
            let page = try await push.history(before: last.id)
            guard items.last?.id == last.id else { return }
            items += page.items
            hasMore = page.more
        }
    }

    private func clear() async {
        await load {
            try await push.clearHistory()
            items = []
            hasMore = false
        }
    }

    private func load(_ work: () async throws -> Void) async {
        isLoading = true
        defer { isLoading = false }
        do {
            try await work()
            error = nil
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
