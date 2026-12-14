import CratesCore
import SwiftUI

@main
struct CratesApp: App {
    @State private var store = LibraryStore(dataDirectory: CratesApp.dataDirectory())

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

    /// `-CratesDataDirectory <folder>` on the command line (read through the argument domain of
    /// `UserDefaults`) wins. Otherwise Release builds use the legacy app's folder and Debug builds
    /// use nothing, so development can never open the real libraries by accident.
    private static func dataDirectory() -> URL? {
        if let path = UserDefaults.standard.string(forKey: "CratesDataDirectory") {
            return URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        }
        #if DEBUG
        return nil
        #else
        return LibraryRegistry.defaultDataDirectory
        #endif
    }
}
