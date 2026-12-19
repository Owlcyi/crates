import CratesCore
import SwiftUI

@main
struct CratesApp: App {
    /// Asks before quitting with unsaved saved-search edits.
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var store = LibraryStore(dataDirectory: CratesApp.dataDirectory(), cacheDirectory: CratesApp.cacheDirectory())

    var body: some Scene {
        // One window per library. The window's value is the library it shows; switching library
        // changes it, and a window with no value shows the library picker. File ▸ New Window (⌘N)
        // opens another window, which starts on the most recently used library.
        WindowGroup("Crates", id: "main", for: UUID.self) { $libraryID in
            MainWindow(libraryID: $libraryID, store: store)
                .frame(minWidth: 820, minHeight: 480)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1180, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            SidebarCommands()
            ToolbarCommands()
            InspectorCommands()
            CratesCommands()
        }
    }

    /// Whether this is the shipping build: only the Distribution configuration (used by Archive)
    /// sets `CRATES_DISTRIBUTION`. Debug and Release are development builds, with their own bundle
    /// identifier (`dev.filelibrary.crates.dev`).
    static var isDistributionBuild: Bool {
        #if CRATES_DISTRIBUTION
        true
        #else
        false
        #endif
    }

    /// `-CratesDataDirectory <folder>` on the command line (read through the argument domain of
    /// `UserDefaults`), else the real data folder for a distribution build only; development builds,
    /// Debug or Release, then use nothing and say so. See `DataLocations`.
    private static func dataDirectory() -> URL? {
        DataLocations.dataDirectory(argument: UserDefaults.standard.string(forKey: "CratesDataDirectory"),
                                    isDistributionBuild: isDistributionBuild)
    }

    /// Thumbnails: inside a data folder given on the command line, else the app's own folder in
    /// ~/Library/Caches for a distribution build.
    private static func cacheDirectory() -> URL? {
        DataLocations.cacheDirectory(argument: UserDefaults.standard.string(forKey: "CratesDataDirectory"),
                                     isDistributionBuild: isDistributionBuild,
                                     bundleIdentifier: Bundle.main.bundleIdentifier ?? "dev.filelibrary.crates")
    }
}
