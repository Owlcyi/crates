import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Times collection operations on a generated library in a temporary folder. Opt-in, release build:
///
///     CRATES_COLLECTIONS_BENCH=1 swift test -c release -Xswiftc -enable-testing \
///         --package-path Packages/CratesCore --filter CollectionBenchmarkTests
///
/// The library: 250 000 files; 500 collections holding about 905 000 memberships (three large ones
/// of 100 000, 50 000 and 20 000 files, the rest 10 to 3 000), from a fixed seed. Each measurement
/// goes through the public API (what the app calls), timed from the call to its return: the median
/// and the slowest of 7 runs, in milliseconds.
struct CollectionBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CRATES_COLLECTIONS_BENCH"] != nil))
    func collectionsOnALargeLibrary() async throws {
        try await TagFixture.run(files: 0) { fixture in
            let library = fixture.library
            let fileCount = 250_000
            let setup = ContinuousClock.now
            var random = SeededGenerator(seed: 7)
            let sizes = [100_000, 50_000, 20_000] + (0..<497).map { _ in Int.random(in: 10...3_000, using: &random) }
            let memberships = sizes.map { size in (0..<size).map { _ in Int64.random(in: 1...Int64(fileCount), using: &random) } }
            try await library.database.write { db in
                try db.execute(sql: """
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
                    INSERT INTO files (id, root_id, rel_path, name, kind, size, mtime, status, added_at)
                    SELECT i, 1, 'Folder ' || (i % 200) || '/file-' || i || '.dat', 'file-' || i || '.dat', 'image',
                           (i * 7919) % 20000000, 1700000000000 - (i * 104729) % 157680000000, 'ok', i
                    FROM n
                    """, arguments: [fileCount])
            }
            var ids: [Int64] = []
            for (index, files) in memberships.enumerated() {
                ids.append(try #require(try await library.createCollection(named: "Collection \(index)", files: files).collectionID))
            }
            let total = try await library.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM collection_items") ?? 0 }
            print("BENCH setup: \(fileCount) files, \(ids.count) collections, \(total) memberships in \(ms(since: setup)) ms")

            for (name, id) in [("100 000", ids[0]), ("2 000-ish", ids[10])] {
                var count = 0
                try await measure("open a collection of \(name) files, Collection Order") {
                    count = try await library.resultSet(for: ResultQuery(source: .collection(id), sort: .collectionOrder)).count
                }
                try await measure("open a collection of \(name) files, newest first") {
                    _ = try await library.resultSet(for: ResultQuery(source: .collection(id), sort: .newestFirst))
                }
                print("BENCH   files: \(count)")
            }
            try await measure("sidebar: every collection") { _ = try await library.collections() }
            try await measure("sidebar: file counts of every collection") { _ = try await library.collectionFileCounts() }
            var probe = SeededGenerator(seed: 11)
            try await measure("inspector: collections of one file") {
                _ = try await library.collectionCounts(forFiles: [Int64.random(in: 1...Int64(fileCount), using: &probe)])
            }
            let selection = (0..<200).map { _ in Int64.random(in: 1...Int64(fileCount), using: &probe) }
            try await measure("inspector: collections of 200 selected files") { _ = try await library.collectionCounts(forFiles: selection) }

            let batch = (0..<10_000).map { _ in Int64.random(in: 1...Int64(fileCount), using: &probe) }
            var added: CollectionChange?
            try await measure("add 10 000 files (and undo)", after: { try await library.restore(added!.undo) }) {
                added = try await library.addFiles(batch, to: ids[3])
            }
            var removed: CollectionChange?
            try await measure("remove 10 000 files (and undo)", after: { try await library.restore(removed!.undo) }) {
                removed = try await library.removeFiles(memberships[1].prefix(10_000).map { $0 }, from: ids[1])
            }
            var deleted: CollectionChange?
            try await measure("delete a collection of 100 000 files", after: { try await library.restore(deleted!.undo) }) {
                deleted = try await library.deleteCollection(ids[0])
            }
            deleted = try await library.deleteCollection(ids[0])
            try await measure("undo that deletion (and delete again)", after: { try await library.restore(deleted!.redo) }) {
                try await library.restore(deleted!.undo)
            }

            // Saved searches (S7.3): 50, each two tags (AND) within a folder of 1 250 files. Tag t is
            // on every file whose id / 200 is a multiple of t + 2 (from 125 000 files down to 42 000).
            var tags: [Int64] = []
            for index in 0..<5 { tags.append(try #require(try await library.createTag(named: "Tag \(index)").tagID)) }
            let tagIDs = tags
            try await library.database.write { db in
                for (index, tag) in tagIDs.enumerated() {
                    try db.execute(sql: "INSERT INTO file_tags (file_id, tag_id, added_at) SELECT id, ?, 0 FROM files WHERE (id / 200) % ? = 0",
                                   arguments: [tag, index + 2])
                }
            }
            var searches: [Int64] = []
            for index in 0..<50 {
                let search = LibrarySearch(includedTags: [tags[index % 5], tags[(index + 1) % 5]],
                                           location: FolderLocation(rootID: 1, path: "Folder \(index)"))
                searches.append(try #require(try await library.createSavedSearch(named: "Search \(index)", search: search).collectionID))
            }
            try await measure("sidebar: check 50 saved searches") { _ = try await library.resolvedSavedSearches() }
            var resolved = LibrarySearch()
            try await measure("read one saved search") { resolved = try await library.savedSearch(searches[7]).resolved.search }
            var found = 0
            try await measure("open a saved search (2 tags AND, in a folder)") {
                found = try await library.resultSet(for: ResultQuery(source: .search(resolved), sort: .newestFirst)).count
            }
            print("BENCH   files: \(found)")
            var missing = resolved
            missing.missing.includedTags = [SavedSearchQuery.TagReference(id: 999_999, created: 0, name: "Gone")]
            try await measure("open a saved search with a missing tag (matches nothing)") {
                found = try await library.resultSet(for: ResultQuery(source: .search(missing), sort: .newestFirst)).count
            }
            print("BENCH   files: \(found)")
            try await measure("save a saved search") {
                _ = try await library.updateSavedSearch(searches[7], search: resolved, description: "Bench", sort: .newestFirst)
            }
        }
    }

    private func ms(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        return String(format: "%.1f", Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    /// Times `body` only; `after` runs untimed after each run (to undo it).
    private func measure(_ name: String, runs: Int = 7, after: () async throws -> Void = {},
                         _ body: () async throws -> Void) async throws {
        var times: [Double] = []
        for _ in 0..<runs {
            let start = ContinuousClock.now
            try await body()
            let elapsed = ContinuousClock.now - start
            times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            try await after()
        }
        times.sort()
        print(String(format: "BENCH %@: median %.1f ms, max %.1f ms", name, times[times.count / 2], times.last!))
    }
}
