import Foundation

/// Where a build of the app keeps its libraries and caches.
///
/// Only a distribution build may default to the real data folder. Every other build (Debug, and
/// Release builds made for testing and benchmarks) uses only a folder named on the command line
/// (`-CratesDataDirectory <folder>`) and otherwise none at all. So no development launch reaches the
/// real libraries by accident: not a double-click, not Xcode's Run, not a crash dialog's "Reopen" or
/// window restoration, which relaunch without the original arguments.
public enum DataLocations {
    /// The data folder: the one given on the command line, else the real one (`LibraryRegistry
    /// .defaultDataDirectory`) for a distribution build, else nil (the app then refuses to open anything).
    public static func dataDirectory(argument: String?, isDistributionBuild: Bool) -> URL? {
        if let argument {
            return URL(filePath: (argument as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        }
        return isDistributionBuild ? LibraryRegistry.defaultDataDirectory : nil
    }

    /// The cache folder (thumbnails): inside a data folder given on the command line, so development
    /// leaves nothing elsewhere; else the app's own folder in `~/Library/Caches` for a distribution
    /// build; else nil.
    public static func cacheDirectory(argument: String?, isDistributionBuild: Bool, bundleIdentifier: String) -> URL? {
        if let data = dataDirectory(argument: argument, isDistributionBuild: false) {
            return data.appending(path: "Caches", directoryHint: .isDirectory)
        }
        guard isDistributionBuild else { return nil }
        return URL.cachesDirectory.appending(path: bundleIdentifier, directoryHint: .isDirectory)
    }
}
