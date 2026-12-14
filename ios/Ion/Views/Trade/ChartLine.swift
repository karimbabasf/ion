import Foundation

/// A level drawn across the chart: your entry, a hidden stop, or the stop on the order you are
/// about to send. Hidden stops are drawn only here, on your phone.
struct ChartLine: Identifiable, Hashable {
    enum Kind: Hashable { case entry, hiddenStop, pendingStop }

    let id: String
    let kind: Kind
    let price: Decimal
    let label: String
}
