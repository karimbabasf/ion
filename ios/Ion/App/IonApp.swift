import SwiftUI

@main
struct IonApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .task { await model.launch() }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active: model.sceneActive()
                    case .background: model.sceneBackground()
                    default: break
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Theme.ground.ignoresSafeArea()
            switch model.phase {
            case .launching:
                ProgressView().tint(Theme.secondary)
            case .onboarding:
                OnboardingView().transition(.opacity)
            case .ready:
                MainTabs().transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.3), value: model.phase)
    }
}

struct MainTabs: View {
    var body: some View {
        TabView {
            Tab("Trade", systemImage: "bolt") { TradeView() }
            Tab("Positions", systemImage: "list.bullet") { PositionsView() }
            Tab("Wallet", systemImage: "key") { WalletView() }
        }
    }
}
