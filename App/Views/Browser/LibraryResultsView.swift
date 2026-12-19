import CratesCore
import SwiftUI

/// A library-wide place (All Files, Untagged, Recently Added, Missing & Offline, a tag, the search,
/// with its search bar on top): the results
/// component, a scan banner while scanning, and the status bar. What each place means is only in
/// its empty state; the results themselves come from the place's `ResultSource`.
struct LibraryResultsView: View {
    let browser: BrowserModel
    let place: SidebarItem

    private var library: LibraryModel { browser.library }

    var body: some View {
        VStack(spacing: 0) {
            ScanBanner(library: library)
            if place.isSearch {
                SearchBar(browser: browser)
            }
            ResultsView(model: browser.results) { empty }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ResultsStatusBar(model: browser.results)
        }
    }

    @ViewBuilder private var empty: some View {
        switch place {
        case .allFiles where library.roots.isEmpty:
            ContentUnavailableView {
                Label("No Folders Yet", systemImage: "folder.badge.plus")
            } description: {
                Text("Add folders or drives to “\(library.name)”. Crates indexes the files where they are and never moves them.")
            } actions: {
                Button("Add Folders…") { browser.isImportingFolders = true }
                    .buttonStyle(.borderedProminent)
            }
        case .allFiles:
            ContentUnavailableView {
                Label("No Files Yet", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Scan the library’s folders to see their files here.")
            } actions: {
                Button("Scan All Folders") { library.scanAll() }
                    .disabled(library.isScanning)
            }
        case .untagged:
            ContentUnavailableView("No Untagged Files", systemImage: "tag",
                                   description: Text("Every file in this library has at least one tag."))
        case .recentlyAdded:
            ContentUnavailableView("Nothing Added Recently", systemImage: "clock",
                                   description: Text("Files Crates found in the last \(SidebarItem.recentDays) days appear here."))
        case .unavailable:
            ContentUnavailableView("Every File Is Available", systemImage: "checkmark.circle",
                                   description: Text("Files that are missing, or on a drive that isn’t connected, appear here."))
        case .collection(let id):
            ContentUnavailableView {
                Label("“\(library.collections[id]?.name ?? "")” Is Empty", systemImage: "rectangle.stack")
            } description: {
                Text("Drag files onto the collection in the sidebar, or select files and choose Add to Collection.")
            }
        case .tag(let id):
            ContentUnavailableView {
                Label("No Files Tagged “\(library.tags.graph[id]?.name ?? "")”", systemImage: "tag")
            } description: {
                Text("Drag files onto the tag in the sidebar, or select files and choose Tags (⌘T).")
            }
        case .savedSearch:
            ContentUnavailableView {
                Label("No Matching Files", systemImage: "magnifyingglass")
            } description: {
                Text(browser.activeSearch.missing.isEmpty
                     ? "No file matches this saved search now. It runs again whenever you open it."
                     : "Something this search names can’t be found, so it matches no files. See above to fix it.")
            }
        case .search where browser.search.isEmpty && browser.filterText.isEmpty:
            ContentUnavailableView("No Files Yet", systemImage: "magnifyingglass",
                                   description: Text("Files appear here once the library’s folders are scanned."))
        case .search:
            ContentUnavailableView {
                Label("No Matching Files", systemImage: "magnifyingglass")
            } description: {
                Text(browser.search.tagMatch == .all && browser.search.includedTags.count > 1
                     ? "No file has all of these tags with these filters. Try Any, or remove a tag or filter."
                     : "No file matches every tag and filter. Remove one to see more.")
            } actions: {
                Button("Clear Search") { browser.clearSearch() }
            }
        default:
            ContentUnavailableView("No Files", systemImage: "doc")
        }
    }
}

/// While scans run: which folders, how far, and a way to stop them.
struct ScanBanner: View {
    let library: LibraryModel

    var body: some View {
        if let (rootID, progress) = library.progress.min(by: { $0.key < $1.key }) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(text(rootID: rootID, progress: progress))
                        .font(.callout)
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    Button("Stop") { library.cancelAll() }
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
                Divider()
            }
        }
    }

    private func text(rootID: LibraryRoot.ID, progress: ScanProgress) -> String {
        let name = library.root(rootID)?.name ?? ""
        let others = library.progress.count - 1
        let more = others > 0 ? " " + inflected("and ^[\(others) other folder](inflect: true)") : ""
        return "“\(name)”\(more): \(progress.progressDescription)"
    }
}
