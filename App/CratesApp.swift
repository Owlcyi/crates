import CratesCore
import SwiftUI

@main
struct CratesApp: App {
    @State private var model = LibraryListModel(dataDirectory: CratesApp.dataDirectory())

    var body: some Scene {
        Window("Crates", id: "libraries") {
            LibraryListView(model: model)
                .frame(minWidth: 420, idealWidth: 560, minHeight: 320, idealHeight: 440)
        }
        // A `Window` scene otherwise sizes itself to its content and can't be resized.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 560, height: 440)

        // One window per library; opening the same library again brings its window forward.
        WindowGroup("Library", id: "library", for: UUID.self) { $libraryID in
            LibraryWindow(libraryID: libraryID, libraries: model)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 680, height: 480)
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
