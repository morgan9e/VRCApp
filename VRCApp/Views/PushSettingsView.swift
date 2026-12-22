import SwiftUI

struct PushSettingsView: View {
    @State private var push = PushService.shared
    @State private var askSignIn = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                TextField("http://server.tailnet.ts.net:8787", text: $push.serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(push.isConnected)
                SecureField("Server password", text: $push.serverPassword)
                    .disabled(push.isConnected)
                statusRow
                if push.authorization == .denied {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                }
                if push.isConnected {
                    Button {
                        Task { await push.sendTest() }
                    } label: {
                        Label("Send Test", systemImage: "bell.badge")
                    }
                    .disabled(push.isBusy)
                    Button("Disconnect", role: .destructive) {
                        Task { await push.disconnect() }
                    }
                } else {
                    Button {
                        Task { await push.connect() }
                    } label: {
                        Label("Connect", systemImage: "link")
                    }
                    .disabled(!push.isServerConfigured || push.isBusy)
                }
            } header: {
                Text("Push server")
            }

            if let status = push.status {
                sourcesSection(status)
                Section {
                    ForEach(PushService.favoritePrefs) { toggle($0, status) }
                } header: {
                    Text("Favorite friends")
                } footer: {
                    Text("Friends in your VRChat favorites.")
                }
                Section("Everyone") {
                    ForEach(PushService.generalPrefs) { toggle($0, status) }
                }
            }
        }
        .navigationTitle("Notification Settings")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await push.refreshAuthorization()
            await push.loadStatus()
        }
        .sheet(isPresented: $askSignIn, onDismiss: { push.cancelTwoFactor() }) { ServerSignInSheet() }
    }

    private func sourcesSection(_ status: PushService.ServerStatus) -> some View {
        Section {
            ForEach(status.agents) { agent in
                HStack(spacing: 10) {
                    dot(agent.online ? .green : .gray)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(agent.name ?? "PC").font(.subheadline)
                        Text(agentDetail(agent)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { Task { await push.removeAgent(agent.id) } }
                }
            }
            if let v = status.vrchat {
                HStack(spacing: 10) {
                    dot(!v.sessionValid ? .orange : v.connected ? .green : .yellow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Server").font(.subheadline)
                        Text(!v.sessionValid ? "Session expired" : v.connected ? v.user ?? "Connected" : "Connecting…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Sign Out", role: .destructive) { Task { await push.signOutServer() } }
                }
                if !v.sessionValid {
                    Button("Sign In Again") { askSignIn = true }
                }
            } else {
                Button {
                    askSignIn = true
                } label: {
                    Label("Sign In on Server", systemImage: "server.rack")
                }
            }
        } header: {
            Text("Watching VRChat")
        } footer: {
            Text("PC: agent.py with VRCX's session. Server: works while the PC is off.")
        }
    }

    private func agentDetail(_ agent: PushService.ServerStatus.Agent) -> String {
        if agent.online { return "\(agent.user ?? "Connected") via VRCX" }
        guard let seen = agent.lastSeen else { return "Never seen" }
        return "Last seen " + Date(timeIntervalSince1970: seen).formatted(.relative(presentation: .named))
    }

    private func toggle(_ pref: PushService.Pref, _ status: PushService.ServerStatus) -> some View {
        Toggle(isOn: Binding(
            get: { status.prefs[pref.key] ?? false },
            set: { on in Task { await push.setPref(pref.key, on) } }
        )) {
            Label(pref.title, systemImage: pref.icon)
        }
        .disabled(push.isBusy)
    }

    private func dot(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 9, height: 9)
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            dot(statusColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(statusTitle).font(.subheadline)
                if let detail = statusDetail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if push.isBusy { ProgressView() }
        }
    }

    private var statusColor: Color {
        if push.lastError != nil { return .red }
        guard push.isConnected, let s = push.status else { return .gray }
        return s.apns == "live" ? .green : .yellow
    }

    private var statusTitle: String {
        if let error = push.lastError { return error }
        if !push.isServerConfigured { return "Not set up" }
        guard push.isConnected else { return "Not connected" }
        return push.status == nil ? "Checking…" : "Connected"
    }

    private var statusDetail: String? {
        guard push.isConnected, let s = push.status, push.lastError == nil else { return nil }
        if s.apns != "live" { return "Dry run (no APNs key)" }
        guard let last = s.lastPush else { return "No pushes" }
        return "Last push " + Date(timeIntervalSince1970: last).formatted(.relative(presentation: .named))
    }
}

private struct ServerSignInSheet: View {
    @State private var push = PushService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var username = Keychain.loadCredentials()?.username ?? ""
    @State private var password = Keychain.loadCredentials()?.password ?? ""
    @State private var method = "totp"
    @State private var code = ""

    var body: some View {
        NavigationStack {
            Form {
                if let pending = push.pendingTwoFactor {
                    if pending.methods.contains("totp") && pending.methods.contains("otp") {
                        Picker("Method", selection: $method) {
                            Text("Authenticator").tag("totp")
                            Text("Recovery code").tag("otp")
                        }
                        .pickerStyle(.segmented)
                    }
                    Section {
                        TextField(method == "otp" ? "Recovery code" : "6-digit code", text: $code)
                            .textContentType(.oneTimeCode)
                            .keyboardType(method == "otp" ? .asciiCapable : .numberPad)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text(method == "emailOtp" ? "Check your email." : "Needed once for the server.")
                    }
                    .onAppear { method = pending.methods.contains("totp") ? "totp" : (pending.methods.first ?? "totp") }
                } else {
                    Section {
                        TextField("Username or email", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                    } footer: {
                        Text("Only the session is kept.")
                    }
                }
                if let error = push.lastError {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    Button {
                        Task {
                            if push.pendingTwoFactor != nil {
                                await push.verify(method: method, code: code.trimmingCharacters(in: .whitespaces))
                            } else {
                                await push.signInServer(username: username, password: password)
                            }
                            if push.lastError == nil && push.pendingTwoFactor == nil { dismiss() }
                        }
                    } label: {
                        HStack {
                            Text(push.pendingTwoFactor != nil ? "Verify" : "Sign In")
                            if push.isBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(push.isBusy || (push.pendingTwoFactor != nil ? code.isEmpty : username.isEmpty || password.isEmpty))
                }
            }
            .navigationTitle("Server Sign-In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        push.cancelTwoFactor()
                        dismiss()
                    }
                }
            }
        }
    }
}
