import Foundation

/// The chart's timeframes, named as the venue names them.
enum ChartInterval: String, CaseIterable, Identifiable, Sendable {
    case m1 = "1m", m5 = "5m", m15 = "15m", h1 = "1h", h4 = "4h", d1 = "1d"

    var id: Self { self }

    var seconds: TimeInterval {
        switch self {
        case .m1: 60
        case .m5: 300
        case .m15: 900
        case .h1: 3_600
        case .h4: 14_400
        case .d1: 86_400
        }
    }

    /// How often the snapshot reloads. The live mid moves the last candle in between.
    var refresh: Duration {
        switch self {
        case .m1: .seconds(10)
        case .m5: .seconds(20)
        case .m15, .h1: .seconds(30)
        case .h4, .d1: .seconds(60)
        }
    }

    var spoken: String {
        switch self {
        case .m1: "1 minute"
        case .m5: "5 minute"
        case .m15: "15 minute"
        case .h1: "1 hour"
        case .h4: "4 hour"
        case .d1: "1 day"
        }
    }
}
