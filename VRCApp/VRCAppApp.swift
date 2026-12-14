import SwiftUI

@main
struct VRCAppApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.start() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: Task { await model.didBecomeActive() }
            case .background: model.didEnterBackground()
            default: break
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var tab: Int = {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("me") ? 2 : args.contains("worlds") ? 1 : 0
    }()

    var body: some View {
        switch model.phase {
        case .starting:
            ProgressView()
        case .signedOut:
            LoginView()
        case .twoFactor(let methods):
            TwoFactorView(methods: methods)
        case .signedIn:
            TabView(selection: $tab) {
                Tab("Friends", systemImage: "person.2.fill", value: 0) { FriendsView() }
                Tab("Worlds", systemImage: "globe.americas.fill", value: 1) { WorldsView() }
                Tab("Me", systemImage: "person.crop.circle", value: 2) { MeView() }
            }
        }
    }
}
