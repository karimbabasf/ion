import SwiftUI

@main
struct IonApp: App {
    @State private var model: AppModel
    @State private var shield: ShieldModel
    @State private var stops: StopsModel

    init() {
        let model = AppModel()
        let shield = ShieldModel(app: model)
        _model = State(initialValue: model)
        _shield = State(initialValue: shield)
        _stops = State(initialValue: StopsModel(app: model, shield: shield))
    }
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(shield)
                .environment(stops)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .task {
                    await model.launch()
                    shield.load()
                    stops.load()
                }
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
            case .switching(let next):
                SwitchingView(next: next).transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.3), value: model.phase)
    }
}

struct MainTabs: View {
    var body: some View {
        TabView {
            Tab("Trade", systemImage: "bolt") { TradeView().networkBanner() }
            Tab("Positions", systemImage: "list.bullet") { PositionsView().networkBanner() }
            Tab("Wallet", systemImage: "key") { WalletView().networkBanner() }
        }
    }
}
