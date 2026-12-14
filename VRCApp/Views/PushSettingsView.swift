import SwiftUI

struct PushSettingsView: View {
    @State private var push = PushService.shared
    @State private var askSignIn = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                Toggle("Push Notifications", isOn: Binding(
                    get: { push.enabled },
                    set: { on in Task { on ? await push.turnOn() : await push.turnOff() } }
                ))
                if push.enabled, push.authorization == .denied {
                    Button("Allow notifications in Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                }
            } footer: {
                Text("Your push server stays connected to VRChat while the app is closed.")
            }

            Section {
                TextField("http://server.tailnet.ts.net:8787", text: $push.serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Server password", text: $push.serverPassword)
                statusRow
                if push.isConnected {
                    Button {
                        Task { await push.sync(); await push.sendTest() }
                    } label: {
                        Label("Send Test Notification", systemImage: "bell.badge")
                    }
                    .disabled(push.isBusy)
                    Button("Disconnect", role: .destructive) {
                        Task { await push.disconnect() }
                    }
                } else {
                    Button {
                        if Keychain.loadCredentials() != nil {
                            Task { await push.connectWithSavedSignIn() }
                        } else {
                            askSignIn = true
                        }
                    } label: {
                        Label("Connect VRChat Account", systemImage: "link")
                    }
                    .disabled(!push.isServerConfigured || push.isBusy)
                }
            } header: {
                Text("Server")
            } footer: {
                Text("The server signs in to VRChat itself. Your password is sent once and isn't stored.")
            }

            Section {
                ForEach(PushService.favoritePrefs) { toggle($0) }
            } header: {
                Text("Favorite friends")
            } footer: {
                Text("Friends you've added to a favorite group in VRChat.")
            }

            Section("Everyone") {
                ForEach(PushService.generalPrefs) { toggle($0) }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await push.refreshAuthorization()
            await push.loadStatus()
        }
        .onChange(of: push.prefs) { Task { await push.sync() } }
        .sheet(isPresented: $askSignIn) { PushSignInSheet() }
        .sheet(isPresented: Binding(
            get: { push.pendingTwoFactor != nil && !askSignIn },
            set: { if !$0 { push.cancelTwoFactor() } }
        )) { PushSignInSheet() }
    }

    private func toggle(_ pref: PushService.Pref) -> some View {
        Toggle(isOn: Binding(
            get: { push.prefs[pref.key] ?? false },
            set: { push.prefs[pref.key] = $0 }
        )) {
            Label(pref.title, systemImage: pref.icon)
        }
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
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
        if s.sessionValid == false { return .orange }
        return s.connected ? .green : .yellow
    }

    private var statusTitle: String {
        if let error = push.lastError { return error }
        if !push.isServerConfigured { return "Not set up" }
        guard push.isConnected else { return "Not connected" }
        guard let s = push.status else { return "Checking…" }
        if s.sessionValid == false { return "Server lost the VRChat session" }
        return s.connected ? "Connected as \(s.user ?? "you")" : "Connecting to VRChat…"
    }

    private var statusDetail: String? {
        guard push.isConnected, let s = push.status, push.lastError == nil else { return nil }
        var parts = ["\(s.favorites) favorite friends", "\(s.devices) device\(s.devices == 1 ? "" : "s")"]
        if s.apns != "live" { parts.append("APNs key not set (dry run)") }
        return parts.joined(separator: " · ")
    }
}

struct PushSignInSheet: View {
    @State private var push = PushService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var username = UserDefaults.standard.string(forKey: "lastUsername") ?? ""
    @State private var password = ""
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
                        Text(method == "emailOtp" ? "VRChat emailed you a code." : "VRChat asks for a code once because the server is a new device.")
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
                        Text("Sent to your push server to sign in to VRChat. It isn't stored.")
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
                                await push.connect(username: username, password: password)
                            }
                            if push.isConnected && push.pendingTwoFactor == nil { dismiss() }
                        }
                    } label: {
                        HStack {
                            Text(push.pendingTwoFactor != nil ? "Verify" : "Connect")
                            if push.isBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(push.isBusy || (push.pendingTwoFactor != nil ? code.isEmpty : username.isEmpty || password.isEmpty))
                }
            }
            .navigationTitle("Connect to Push Server")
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
