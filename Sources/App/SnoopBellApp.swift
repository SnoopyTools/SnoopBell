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
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch model.phase {
            case .starting:
                VStack(spacing: 14) {
                    Image(systemName: "video.doorbell.fill").font(.system(size: 44)).foregroundStyle(Theme.accent)
                    ProgressView()
                }
            case .signedOut:
                LoginView()
            case .signedIn:
                DeviceListView()
            }
        }
        .tint(Theme.accent)
        .task { await model.start() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.autoSaveNewClips() } }
        }
    }
}
