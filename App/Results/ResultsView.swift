import CratesCore
import SwiftUI

/// The reusable results component: a grid or a list of a `ResultsModel`, with loading and error
/// states. The host supplies what to say when there are no results (it knows what the source
/// means), and puts its own bars around it (a path bar, subfolders).
struct ResultsView<Empty: View>: View {
    let model: ResultsModel
    @ViewBuilder let empty: () -> Empty

    var body: some View {
        switch model.state {
        case .idle, .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("Can’t Show These Files", systemImage: "exclamationmark.triangle", description: Text(message))
        case .loaded:
            if model.count == 0 {
                if let filter = model.query?.nameFilter, !filter.trimmingCharacters(in: .whitespaces).isEmpty {
                    ContentUnavailableView.search(text: filter)
                } else {
                    empty()
                }
            } else {
                switch model.viewMode {
                case .grid: ResultsGridView(model: model)
                case .list: ResultsListView(model: model)
                }
            }
        }
    }
}

/// Below the results: how many there are and how many are selected, and the grid's cell size.
/// Hosts can put their own content on the leading side (the folder path bar does).
struct ResultsStatusBar<Leading: View>: View {
    @Bindable var model: ResultsModel
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                leading()
                Spacer(minLength: 8)
                Text(summary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                if model.viewMode == .grid && model.count > 0 {
                    Slider(value: $model.gridItemWidth, in: ResultsModel.gridItemWidths) {
                        Text("Thumbnail Size")
                    } minimumValueLabel: {
                        Image(systemName: "square.grid.3x3").imageScale(.small)
                    } maximumValueLabel: {
                        Image(systemName: "square.grid.2x2").imageScale(.small)
                    }
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 110)
                    .help("Change the size of the thumbnails")
                }
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .frame(height: 28)
        }
        .background(.bar)
    }

    private var summary: String {
        guard model.state == .loaded else { return "" }
        let total = inflected("^[\(model.count) file](inflect: true)")
        guard !model.selection.isEmpty else { return total }
        return String(localized: "\(model.selection.count.formatted()) of \(total) selected")
    }
}

extension ResultsStatusBar where Leading == EmptyView {
    init(model: ResultsModel) {
        self.init(model: model) { EmptyView() }
    }
}
