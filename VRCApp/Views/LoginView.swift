import SwiftUI

struct LoginView: View {
    @Environment(AppModel.self) private var model
    @State private var username = UserDefaults.standard.string(forKey: "lastUsername") ?? ""
    @State private var password = ""
    @State private var remember = true
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Username or email", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .onSubmit(signIn)
                    Toggle("Stay signed in", isOn: $remember)
                } footer: {
                    Text(remember
                         ? "Your password is saved in the Keychain so the app can sign back in when VRChat ends the session."
                         : "Your password isn't saved. You'll need to sign in again when VRChat ends the session.")
                }
                if let error = model.error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    Button(action: signIn) {
                        HStack {
                            Text("Sign In")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || username.isEmpty || password.isEmpty)
                }
            }
            .navigationTitle("VRChat")
        }
    }

    private func signIn() {
        guard !busy, !username.isEmpty, !password.isEmpty else { return }
        busy = true
        Task {
            await model.login(username: username, password: password, remember: remember)
            password = ""
            busy = false
        }
    }
}

struct TwoFactorView: View {
    @Environment(AppModel.self) private var model
    let methods: [TwoFactorMethod]
    @State private var method: TwoFactorMethod = .totp
    @State private var code = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                if methods.contains(.totp) && methods.contains(.otp) {
                    Picker("Method", selection: $method) {
                        Text("Authenticator").tag(TwoFactorMethod.totp)
                        Text("Recovery code").tag(TwoFactorMethod.otp)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    TextField(method == .otp ? "Recovery code" : "6-digit code", text: $code)
                        .textContentType(.oneTimeCode)
                        .keyboardType(method == .otp ? .asciiCapable : .numberPad)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text(hint)
                }
                if let error = model.error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    Button(action: verify) {
                        HStack {
                            Text("Verify")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || code.isEmpty)
                    Button("Cancel", role: .cancel) { model.cancelTwoFactor() }
                }
            }
            .navigationTitle("Two-Factor")
            .onAppear {
                method = methods.contains(.totp) ? .totp : (methods.first ?? .totp)
            }
        }
    }

    private var hint: String {
        switch method {
        case .totp: "Enter the code from your authenticator app."
        case .otp: "Enter one of your VRChat recovery codes."
        case .emailOtp: "VRChat emailed you a code."
        }
    }

    private func verify() {
        busy = true
        Task {
            await model.verify(method, code: code.trimmingCharacters(in: .whitespaces))
            busy = false
        }
    }
}
