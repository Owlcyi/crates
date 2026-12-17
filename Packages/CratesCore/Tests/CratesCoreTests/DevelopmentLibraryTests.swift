import Foundation
import Testing
@testable import CratesCore

/// Builds a scratch data directory with one library over a generated folder, for running the app
/// and the benchmarks on large libraries. Opt-in:
///
///     CRATES_DEV_DATA=<new folder> CRATES_DEV_CONTENT=<generated folder> \
///         swift test -c release --package-path Packages/CratesCore --filter buildsADevelopmentLibrary
///
/// Refuses a data folder that already exists or lies inside ~/Library (where real data lives).
struct DevelopmentLibraryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CRATES_DEV_DATA"] != nil))
    func buildsADevelopmentLibrary() async throws {
        let environment = ProcessInfo.processInfo.environment
        let data = URL(filePath: try #require(environment["CRATES_DEV_DATA"]), directoryHint: .isDirectory)
        let content = URL(filePath: try #require(environment["CRATES_DEV_CONTENT"]), directoryHint: .isDirectory)
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library").standardizedFileURL.path
        try #require(!data.standardizedFileURL.path.hasPrefix(library), "Use a scratch folder outside ~/Library")
        try #require(!FileManager.default.fileExists(atPath: data.path), "Give a folder that doesn't exist yet")

        let registry = try LibraryRegistry(dataDirectory: data)
        let summary = try registry.createLibrary(named: environment["CRATES_DEV_NAME"] ?? "Development Library")
        let opened = try registry.openLibrary(id: summary.id)
        let root = try await opened.addRoot(at: content)
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await opened.indexer.scan(rootID: root.id)
        print("DEVLIB id=\(summary.id.storageString) files=\(result.filesSeen) scan=\(clock.now - start)")
    }
}
