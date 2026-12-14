import SwiftUI

/// Ion's tokens. Dark only. Surfaces separate by fill steps, never by outlines; the one color that
/// carries meaning is direction (long green, short red), and the one accent is reserved for
/// non-directional primary actions.
enum Theme {
    static let ground = Color(hex: 0x0A0B0D)
    /// Inset wells (text fields).
    static let well = Color(hex: 0x050607)
    /// One step up: cards and controls.
    static let surface = Color(hex: 0x15171B)
    /// Two steps up: selected segments, pressed controls.
    static let raised = Color(hex: 0x1F2228)

    static let text = Color(hex: 0xF2F3F5)
    static let secondary = Color(hex: 0x9298A2)
    /// 4.6:1 on surface, so 12 to 14 pt labels pass WCAG AA.
    static let tertiary = Color(hex: 0x7C828D)

    static let long = Color(hex: 0x3DDC8E)
    static let longFill = Color(hex: 0x12291D)
    static let short = Color(hex: 0xFF5C63)
    static let shortFill = Color(hex: 0x2F1416)
    static let accent = Color(hex: 0x8CC8FF)
    static let accentFill = Color(hex: 0x14243A)
    /// Amber: mainnet's real-money label, the trading key's "Not approved", backstop-only stops.
    static let warning = Color(hex: 0xF5C451)
    /// The fill under an amber label (the switch-to-mainnet button), like longFill under long.
    static let warningFill = Color(hex: 0x2B2410)
    /// Errors and rejections. Not red: red means short here, and a rejected Long must not read as one.
    static let error = Color(hex: 0xF5A35C)

    /// Concentric corners: a card of radius 24 with a 8 pt inset holds controls of radius 16 (on
    /// the Mac 16, 6 and 10).
    #if os(macOS)
    static let cardRadius: CGFloat = 16
    // Controls sit 12 pt inside 16 pt panels: past half the outer radius, so half of it.
    static let controlRadius: CGFloat = 8
    static let inset: CGFloat = 6
    #else
    static let cardRadius: CGFloat = 24
    static let controlRadius: CGFloat = 16
    static let inset: CGFloat = 8
    #endif

    /// A control height written for the phone's touch targets, as the platform draws it. The Mac
    /// is pointer driven: its controls run about 0.62 of the phone's (44 pt becomes 27).
    static func control(_ points: CGFloat) -> CGFloat {
        #if os(macOS)
        max(26, (points * 0.62).rounded())
        #else
        points
        #endif
    }

    /// Padding and corner radii written for the phone, as the platform draws them.
    static func space(_ points: CGFloat) -> CGFloat {
        #if os(macOS)
        (points * 0.66).rounded()
        #else
        points
        #endif
    }

    static func direction(_ isBuy: Bool) -> Color { isBuy ? long : short }
    static func directionFill(_ isBuy: Bool) -> Color { isBuy ? longFill : shortFill }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255)
    }
}

/// Geist for words, Geist Mono for every number (tabular, so digits never jump while they tick).
enum Typeface {
    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Geist", size: scaled(size), relativeTo: style).weight(weight)
    }

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Geist Mono", size: scaled(size), relativeTo: style).weight(weight)
    }

    /// Sizes are written in the phone's points. The Mac reads text closer and smaller: its 13 pt
    /// body is the phone's 17, and nothing drops under 11.
    private static func scaled(_ size: CGFloat) -> CGFloat {
        #if os(macOS)
        max(11, (size * 0.8).rounded())
        #else
        size
        #endif
    }
}

extension View {
    func card(padding: CGFloat = 16) -> some View {
        self.padding(Theme.space(padding))
            .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

/// A filled button: tinted fill, colored label, a small press scale. No outline, no glow.
struct FillButtonStyle: ButtonStyle {
    var fill: Color = Theme.raised
    var label: Color = Theme.text
    var height: CGFloat = 52
    var radius: CGFloat = Theme.controlRadius
    /// The fill when disabled. Surface by default; a chip inside a card keeps its well so it still
    /// reads as a control.
    var disabledFill: Color = Theme.surface

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// On the Mac every button sits inside a 16 pt panel or card, so it takes the control radius.
    private var shownRadius: CGFloat {
        #if os(macOS)
        Theme.controlRadius
        #else
        radius
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typeface.sans(17, .semibold, relativeTo: .headline))
            .foregroundStyle(isEnabled ? label : Theme.tertiary)
            .frame(maxWidth: .infinity, minHeight: Theme.control(height))
            .background(isEnabled ? fill : disabledFill, in: .rect(cornerRadius: shownRadius, style: .continuous))
            .contentShape(.rect(cornerRadius: shownRadius, style: .continuous))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// Formatting for numbers on screen. Wire strings come from HLWire; these are for people.
enum Fmt {
    /// For people: grouped digits. Wire strings keep POSIX in HLWire.
    static let display = Locale(identifier: "en_US")
    /// Shown while a value loads. A real ellipsis: Geist Mono turns three periods into a single
    /// ligature that reads as one dot.
    static let pending = "\u{2026}"

    static func price(_ d: Decimal?, szDecimals: Int) -> String {
        guard let d else { return pending }
        // Under a dollar the venue's own text is already the right precision.
        if abs(d) < 1 { return HLWire.string(d) }
        let decimals = min(HLWire.maxPriceDecimals(szDecimals: szDecimals), decimalsShown(d))
        return d.formatted(.number.precision(.fractionLength(decimals)).grouping(.automatic).locale(display))
    }

    static func usd(_ d: Decimal?, signed: Bool = false) -> String {
        guard let d else { return pending }
        let text = abs(d).formatted(.number.precision(.fractionLength(2)).grouping(.automatic).locale(display))
        let sign = d < 0 ? "-" : (signed && d > 0 ? "+" : "")
        return "\(sign)$\(text)"
    }

    static func percent(_ d: Decimal, fraction: Int = 2) -> String {
        let text = abs(d * 100).formatted(.number.precision(.fractionLength(fraction)).locale(display))
        return (d < 0 ? "-" : "+") + text + "%"
    }

    /// $12.3M, $840K, $950.
    static func compactUSD(_ d: Decimal) -> String {
        "$" + NSDecimalNumber(decimal: d).doubleValue.formatted(.number.notation(.compactName).precision(.significantDigits(3)).locale(display))
    }

    static func size(_ d: Decimal, szDecimals: Int) -> String {
        d.formatted(.number.precision(.fractionLength(0...szDecimals)).grouping(.automatic).locale(display))
    }

    static func shortAddress(_ a: String?) -> String {
        guard let a, a.count > 12 else { return a ?? pending }
        return "\(a.prefix(6))\(pending)\(a.suffix(4))"
    }

    /// Five significant figures, the venue's own precision.
    private static func decimalsShown(_ d: Decimal) -> Int {
        let whole = HLWire.string(HLWire.round(abs(d), scale: 0, mode: .down))
        let digits = whole == "0" ? 0 : whole.count
        return max(0, 5 - digits)
    }
}

/// A button label that keeps its text (and so its VoiceOver name and width) while busy, with a
/// spinner drawn over it.
struct BusyLabel: View {
    let text: String
    let busy: Bool
    var tint: Color = Theme.text

    var body: some View {
        Text(text)
            .opacity(busy ? 0 : 1)
            .overlay { if busy { ProgressView().tint(tint) } }
            .accessibilityLabel(text)
            .accessibilityValue(busy ? "In progress" : "")
    }
}
