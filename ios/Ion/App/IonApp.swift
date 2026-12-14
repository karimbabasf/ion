import SwiftUI

@main
struct IonApp: App {
    @State private var model: AppModel
    @State private var shield: ShieldModel
    @State private var stops: StopsModel
    @State private var ticket: OrderTicket

    init() {
        let model = AppModel()
        let shield = ShieldModel(app: model)
        let stops = StopsModel(app: model, shield: shield)
        _model = State(initialValue: model)
        _shield = State(initialValue: shield)
        _stops = State(initialValue: stops)
        _ticket = State(initialValue: OrderTicket(model: model, shield: shield, stops: stops))
    }
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(shield)
                .environment(stops)
                .environment(ticket)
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
    enum Section: Hashable { case trade, positions, wallet }

    @State private var section: Section = .trade

    var body: some View {
        TabView(selection: $section) {
            Tab("Trade", systemImage: "chart.line.uptrend.xyaxis", value: .trade) { TradeView().networkBanner() }
            Tab("Positions", systemImage: "list.bullet.rectangle", value: .positions) { PositionsView { section = $0 }.networkBanner() }
            Tab("Wallet", systemImage: "wallet.bifold", value: .wallet) { WalletView().networkBanner() }
        }
    }
}
