import CratesCore
import SwiftUI

extension TagColor {
    /// The system colour the token names: adapts to Light and Dark and to Increase Contrast.
    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .mint: .mint
        case .teal: .teal
        case .cyan: .cyan
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .brown: .brown
        case .gray: .gray
        }
    }

    var title: String {
        switch self {
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .yellow: String(localized: "Yellow")
        case .green: String(localized: "Green")
        case .mint: String(localized: "Mint")
        case .teal: String(localized: "Teal")
        case .cyan: String(localized: "Cyan")
        case .blue: String(localized: "Blue")
        case .indigo: String(localized: "Indigo")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        case .brown: String(localized: "Brown")
        case .gray: String(localized: "Gray")
        }
    }
}

extension CratesCore.Tag {
    /// The tag's colour, or nil when it has none (or one this app doesn't know).
    var tint: Color? { color.flatMap(TagColor.init(rawValue:))?.color }
}

/// The tag symbol in the tag's colour (secondary when it has none).
struct TagIcon: View {
    let tag: CratesCore.Tag?

    var body: some View {
        Image(systemName: "tag.fill")
            .foregroundStyle(tag?.tint ?? Color.secondary)
            .accessibilityHidden(true)
    }
}

/// A tag as a small capsule: its colour, its name, and optional trailing content.
struct TagChip<Trailing: View>: View {
    let tag: CratesCore.Tag
    var isDimmed = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tag.tint ?? Color.secondary)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(tag.name)
                .lineLimit(1)
                .truncationMode(.middle)
            trailing
        }
        .font(.callout)
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(isDimmed ? 0.4 : 1), in: .capsule)
        .opacity(isDimmed ? 0.6 : 1)
    }
}

/// Lays its views out in rows, wrapping like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indexes {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indexes: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.indexes.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.indexes.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indexes.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indexes.append(index)
        }
        if !row.indexes.isEmpty { rows.append(row) }
        return rows
    }
}

/// Text describing a deletion, as the confirmation shows it (D7).
enum TagDeletionText {
    static func message(_ impact: TagDeletionImpact) -> String {
        var parts: [String] = []
        if !impact.childNames.isEmpty {
            // Up to four names; past that, three and how many more ("A, B, C and 7 more").
            let shown = impact.childNames.count > 4 ? Array(impact.childNames.prefix(3)) : impact.childNames
            let rest = impact.childNames.count - shown.count
            let names = ListFormatter.localizedString(
                byJoining: shown + (rest > 0 ? [String(localized: "\(rest) more")] : []))
            let destination = impact.newParentName.map { String(localized: "move into “\($0)”") }
                ?? String(localized: "move to the top level")
            // Spelled out: automatic inflection doesn't agree a count followed by an interpolated list.
            parts.append(impact.childNames.count == 1
                ? String(localized: "Its subtag “\(names)” will \(destination) and keep its files.")
                : String(localized: "Its \(impact.childNames.count) subtags, \(names), will \(destination) and keep their files."))
        }
        if impact.fileCount == 0 {
            parts.append(String(localized: "No files have this tag."))
        } else {
            var files = inflected("^[\(impact.fileCount) file](inflect: true) will lose the tag “\(impact.name)”")
            if impact.filesLeftUntagged > 0 {
                files += String(localized: "; \(impact.filesLeftUntagged.formatted()) of them will have no tags left")
            }
            parts.append(files + ".")
        }
        parts.append(String(localized: "You can undo this."))
        return parts.joined(separator: " ")
    }
}
