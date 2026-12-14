import SwiftUI

struct MacRootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Theme.ground.ignoresSafeArea()
            switch model.phase {
            case .launching:
                ProgressView().tint(Theme.secondary)
            case .onboarding:
                OnboardingView()
                    .frame(maxWidth: 480, maxHeight: 640)
                    .transition(.opacity)
            case .ready:
                TradingWindow().transition(.opacity)
            case .switching(let next):
                SwitchingView(next: next)
                    .frame(maxWidth: 560, maxHeight: 520)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 1120, minHeight: 700)
        // Fields draw their own well; the Mac's default bezel would draw a box inside it.
        .textFieldStyle(.plain)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.phase)
    }
}
