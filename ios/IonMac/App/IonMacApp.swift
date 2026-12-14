import SwiftUI

/// Ion on the Mac: the phone's wallet, models and crypto, in one trading window.
@main
struct IonMacApp: App {
    @State private var model: AppModel
    @State private var shield: ShieldModel
    @State private var stops: StopsModel
    @State private var ticket: OrderTicket
    @State private var window = WindowState()

    init() {
        let model = AppModel()
        let shield = ShieldModel(app: model)
        let stops = StopsModel(app: model, shield: shield)
        _model = State(initialValue: model)
        _shield = State(initialValue: shield)
        _stops = State(initialValue: stops)
        _ticket = State(initialValue: OrderTicket(model: model, shield: shield, stops: stops))
    }

    var body: some Scene {
        // One window: two would share one ticket and one trading session.
        Window("Ion", id: "trading") {
            MacRootView()
                .environment(model)
                .environment(shield)
                .environment(stops)
                .environment(ticket)
                .environment(window)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .task {
                    await model.launch()
                    shield.load()
                    stops.load()
                }
                #if DEBUG
                // Its own task: launch waits on the unlock prompt, which a screenshot run never answers.
                .task { await ScreenshotRun.apply(model: model, window: window, ticket: ticket) }
                #endif
                .modifier(TradingSession(model: model))
        }
        .defaultSize(width: 1440, height: 900)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .commands { IonCommands(window: window, model: model, ticket: ticket, stops: stops) }
    }
}
