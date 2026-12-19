import SwiftUI

@main
struct SnoopBellApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .starting:
                ProgressView("Signing in…")
            case .signedOut:
                LoginView()
            case .signedIn:
                DeviceListView()
            }
        }
        .task { await model.start() }
    }
}
