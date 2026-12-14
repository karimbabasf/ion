import SwiftUI

/// One column of a dense table: its header, its width (a minimum when it shares the spare room,
/// exact when fixed) and how its cells align. Headers and rows lay out from the same list, so the
/// columns line up without a grid line.
struct DenseColumn {
    let title: String
    let width: CGFloat
    var alignment: Alignment = .leading
    var fixed = false
}

extension View {
    func cell(_ column: DenseColumn) -> some View {
        Group {
            if column.fixed {
                frame(width: column.width, alignment: column.alignment)
            } else if column.title.isEmpty {
                frame(minWidth: column.width, maxWidth: .infinity, alignment: column.alignment)
            } else {
                // The header is hidden from VoiceOver, so each cell says its column: "Entry, 46,922".
                frame(minWidth: column.width, maxWidth: .infinity, alignment: column.alignment)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel { label in Text("\(column.title), "); label }
            }
        }
    }
}

/// A header and its rows at the panel's width, or scrolled sideways when the panel is narrower
/// than the columns need: a narrow window never clips a column.
struct DenseTable<Rows: View>: View {
    let columns: [DenseColumn]
    @ViewBuilder let rows: Rows

    private var minWidth: CGFloat {
        columns.reduce(0) { $0 + $1.width } + DenseRow<EmptyView>.spacing * CGFloat(columns.count - 1) + 28
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    DenseHeader(columns: columns)
                    ScrollView {
                        VStack(spacing: 0) { rows }
                    }
                }
                .padding(.horizontal, 4)
                .frame(width: max(proxy.size.width, minWidth), height: proxy.size.height, alignment: .top)
            }
            .scrollIndicators(.automatic)
        }
    }
}

struct DenseHeader: View {
    let columns: [DenseColumn]

    var body: some View {
        HStack(spacing: DenseRow<EmptyView>.spacing) {
            ForEach(columns.indices, id: \.self) { i in
                Text(columns[i].title)
                    .font(Typeface.sans(13))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                    .cell(columns[i])
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .accessibilityHidden(true)
    }
}

/// A table row: the hover fill is the only separation, rows never get divider lines.
struct DenseRow<Content: View>: View {
    static var spacing: CGFloat { 12 }
    @ViewBuilder let content: Content
    @State private var hovered = false

    var body: some View {
        HStack(spacing: Self.spacing) { content }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(hovered ? Theme.raised.opacity(0.6) : .clear, in: .rect(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
            .accessibilityElement(children: .contain)
    }
}

/// A small button for a table row.
struct RowButtonStyle: ButtonStyle {
    var fill: Color = Theme.raised
    var label: Color = Theme.text
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typeface.sans(14, .medium))
            .foregroundStyle(isEnabled ? label : Theme.tertiary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(fill.opacity(configuration.isPressed ? 0.7 : 1), in: .rect(cornerRadius: 6, style: .continuous))
            .contentShape(.rect)
    }
}

/// What an empty table says, and the one next step.
struct TableEmpty: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 4) {
            Text(title).font(Typeface.sans(16, .medium)).foregroundStyle(Theme.secondary)
            Text(detail)
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 12)
    }
}
