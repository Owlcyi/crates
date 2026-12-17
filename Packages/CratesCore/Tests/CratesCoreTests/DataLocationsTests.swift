import Foundation
import Testing
@testable import CratesCore

/// Only a distribution build may open the real data folder without being told to.
struct DataLocationsTests {
    @Test func aDevelopmentBuildUsesOnlyAFolderItIsGiven() {
        #expect(DataLocations.dataDirectory(argument: nil, isDistributionBuild: false) == nil)
        #expect(DataLocations.cacheDirectory(argument: nil, isDistributionBuild: false, bundleIdentifier: "dev.filelibrary.crates.dev") == nil)

        let data = DataLocations.dataDirectory(argument: "/tmp/scratch", isDistributionBuild: false)
        #expect(data == URL(filePath: "/tmp/scratch", directoryHint: .isDirectory))
        #expect(DataLocations.cacheDirectory(argument: "/tmp/scratch", isDistributionBuild: false, bundleIdentifier: "x")
                == URL(filePath: "/tmp/scratch/Caches", directoryHint: .isDirectory))
        #expect(DataLocations.dataDirectory(argument: "~/scratch", isDistributionBuild: false)?.path(percentEncoded: false)
                == NSHomeDirectory() + "/scratch/")
    }

    @Test func aDistributionBuildDefaultsToTheRealFolder() {
        #expect(DataLocations.dataDirectory(argument: nil, isDistributionBuild: true) == LibraryRegistry.defaultDataDirectory)
        #expect(DataLocations.cacheDirectory(argument: nil, isDistributionBuild: true, bundleIdentifier: "dev.filelibrary.crates")
                == URL.cachesDirectory.appending(path: "dev.filelibrary.crates", directoryHint: .isDirectory))
        // A folder on the command line still wins, caches included.
        #expect(DataLocations.dataDirectory(argument: "/tmp/other", isDistributionBuild: true)
                == URL(filePath: "/tmp/other", directoryHint: .isDirectory))
        #expect(DataLocations.cacheDirectory(argument: "/tmp/other", isDistributionBuild: true, bundleIdentifier: "x")
                == URL(filePath: "/tmp/other/Caches", directoryHint: .isDirectory))
    }
}
