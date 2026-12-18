import Foundation
import Testing
@testable import CratesCore

/// Builds a scratch data directory with one library over a generated folder, for running the app
/// and the benchmarks on large libraries. Opt-in:
///
///     CRATES_DEV_DATA=<new folder> CRATES_DEV_CONTENT=<generated folder> \
///         swift test -c release --package-path Packages/CratesCore --filter buildsADevelopmentLibrary
///
/// `CRATES_DEV_TAGS=<count>` also adds sample tags (see `seedTags`).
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
        if let tagCount = environment["CRATES_DEV_TAGS"].flatMap(Int.init) {
            try await seedTags(opened, count: tagCount)
        }
    }

    /// Sample tags through the tag store: a small named tree with a few assignments, then generated
    /// groups of ten subtags up to `count` tags, each on a slice of the files.
    private func seedTags(_ library: Library, count: Int) async throws {
        let files = try await library.resultSet(for: ResultQuery(source: .allFiles, sort: .name)).ids
        func make(_ name: String, _ parent: Int64? = nil, color: String? = nil) async throws -> Int64 {
            try #require(try await library.createTag(named: name, parent: parent, color: color).tagID)
        }
        let places = try await make("Places", color: "blue")
        let europe = try await make("Europe", places)
        let france = try await make("France", europe, color: "indigo")
        _ = try await make("Paris", france)
        let nature = try await make("Nature", color: "green")
        let mountains = try await make("Mountains", nature)
        let forests = try await make("Forests", nature)
        let favourites = try await make("Favourites", color: "yellow")
        _ = try await library.setTagAliases(nature, to: ["Outdoors"])
        let slice = { (from: Int, length: Int) in Array(files.dropFirst(from).prefix(length)) }
        _ = try await library.assignTags([france], to: slice(0, max(files.count / 10, 1)))
        _ = try await library.assignTags([nature], to: slice(files.count / 5, max(files.count / 8, 1)))
        _ = try await library.assignTags([mountains], to: slice(files.count / 4, max(files.count / 10, 1)))
        _ = try await library.assignTags([forests], to: slice(files.count / 3, max(files.count / 20, 1)))
        _ = try await library.assignTags([favourites], to: slice(0, max(files.count / 50, 1)))
        var made = 9
        var group = 0
        while made < count {
            let parent = try await make("Group \(group)")
            made += 1
            for index in 0..<min(10, count - made) {
                let tag = try await make("Item \(group).\(index)", parent)
                _ = try await library.assignTags([tag], to: slice((group * 10 + index) * 37 % max(files.count, 1), 25))
                made += 1
            }
            group += 1
        }
        print("DEVLIB tags=\(try await library.tagGraph().count)")
    }
}
