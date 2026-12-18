import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Times tag operations on a generated library in a temporary folder: 250 000 files, a tree of
/// about 5 000 tags, and about a million assignments. Opt-in, release build:
///
///     CRATES_TAG_BENCH=1 swift test -c release -Xswiftc -enable-testing \
///         --package-path Packages/CratesCore --filter TagBenchmarkTests
///
/// Prints one line per measurement: the median and the slowest of several runs, in milliseconds.
struct TagBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CRATES_TAG_BENCH"] != nil))
    func tagOperationsOnALargeLibrary() async throws {
        try await TagFixture.run(files: 0) { fixture in
            let library = fixture.library
            let fileCount = 250_000
            var clock = ContinuousClock.now
            try await library.database.write { db in try TagFixture.insertFiles(db, count: fileCount) }
            print("BENCH setup files=\(fileCount) in \(ms(since: clock)) ms")

            // 20 roots × 10 children × 24 grandchildren = 5 020 tags, written as stored data.
            clock = .now
            let (roots, children, leaves) = try await library.database.write { db -> ([Int64], [Int64], [Int64]) in
                var leaves: [Int64] = []
                var children: [Int64] = []
                var roots: [Int64] = []
                var next: Int64 = 1
                func tag(_ name: String, parent: Int64?) throws -> Int64 {
                    let id = next
                    next += 1
                    try db.execute(sql: "INSERT INTO tags (id, name, created_at) VALUES (?, ?, 0)", arguments: [id, name])
                    if let parent { try db.execute(sql: "INSERT INTO tag_edges VALUES (?, ?)", arguments: [parent, id]) }
                    return id
                }
                for r in 0..<20 {
                    let root = try tag("Root \(r)", parent: nil)
                    roots.append(root)
                    for c in 0..<10 {
                        let child = try tag("Child \(r).\(c)", parent: root)
                        children.append(child)
                        for g in 0..<24 { leaves.append(try tag("Leaf \(r).\(c).\(g)", parent: child)) }
                    }
                }
                try Library.rebuildClosure(of: Array(1..<next), db)
                // ~1 000 000 assignments: each file gets 4 leaves, spread so each leaf has ~200 files,
                // plus one "Big" leaf on 100 000 files.
                try db.execute(sql: """
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
                    INSERT OR IGNORE INTO file_tags (file_id, tag_id, added_at)
                    SELECT i, ? + ((i * k.m) % ?), 0 FROM n, (SELECT 1 AS m UNION ALL SELECT 7 UNION ALL SELECT 13 UNION ALL SELECT 31) AS k
                    """, arguments: [fileCount, leaves[0], leaves.count])
                return (roots, children, leaves)
            }
            let big = try #require(try await library.createTag(named: "Big").tagID)
            let bigFiles = Array(Int64(1)...100_000)
            _ = try await library.assignTags([big], to: bigFiles)
            let assignments = try await fixture.count("SELECT COUNT(*) FROM file_tags")
            print("BENCH setup tags=\(try await library.tagGraph().count) assignments=\(assignments) in \(ms(since: clock)) ms")

            // Reading
            try await measure("tag graph (5 021 tags)") { _ = try await library.tagGraph() }
            try await measure("sidebar counts (all tags)", runs: 3) { _ = try await library.tagFileCounts() }
            try await measure("sidebar counts after a change (leaf, its parent and root)") {
                _ = try await library.tagFileCounts(only: [leaves[0], children[0], roots[0]])
            }
            try await measure("sidebar counts after a change to the 100 000-file tag") {
                _ = try await library.tagFileCounts(only: [big])
            }
            try await measure("results: root tag (12 000 files via 240 descendants)") {
                _ = try await library.resultSet(for: ResultQuery(source: .tag(roots[0]), sort: .newestFirst))
            }
            try await measure("results: leaf tag (~200 files)") {
                _ = try await library.resultSet(for: ResultQuery(source: .tag(leaves[5]), sort: .newestFirst))
            }
            try await measure("results: tag on 100 000 files, by name") {
                _ = try await library.resultSet(for: ResultQuery(source: .tag(big), sort: .name))
            }
            try await measure("results: untagged") {
                _ = try await library.resultSet(for: ResultQuery(source: .untagged, sort: .newestFirst))
            }
            let shuffled = Array(Int64(1)...Int64(fileCount)).shuffled()
            for size in [1, 1_000, 100_000] {
                let ids = Array(shuffled.prefix(size))
                try await measure("inspector: tags of \(size) selected files") { _ = try await library.tagCounts(forFiles: ids) }
            }
            let graph = try await library.tagGraph()
            try await measure("autocomplete search (\"leaf 1\")") { _ = graph.search("leaf 1", limit: 8) }
            try await measure("live name check") { _ = graph.problem(withName: "Leaf 3.4.5", for: nil, namespace: nil) }

            // Writing (each followed by its undo, so every run starts from the same state)
            let target = try #require(try await library.createTag(named: "Bulk").tagID)
            for size in [10_000, 100_000] {
                let ids = Array(shuffled.prefix(size))
                var undo: TagChange?
                try await measure("assign 1 tag to \(size) files", runs: 3, after: { try await library.restore(undo!.undo) }) {
                    undo = try await library.assignTags([target], to: ids)
                }
                _ = try await library.assignTags([target], to: ids)
                try await measure("remove 1 tag from \(size) files", runs: 3, after: { try await library.restore(undo!.undo) }) {
                    undo = try await library.removeTags([target], from: ids)
                }
                try await measure("undo: restore \(size) assignments", runs: 3, before: {
                    undo = try await library.removeTags([target], from: ids)
                }) {
                    try await library.restore(undo!.undo)
                }
                _ = try await library.removeTags([target], from: ids)
            }
            var deletion: TagChange?
            try await measure("delete tag with 100 000 files", runs: 3, after: { try await library.restore(deletion!.undo) }) {
                deletion = try await library.deleteTag(big)
            }
            try await measure("undo delete of tag with 100 000 files", runs: 3, before: {
                deletion = try await library.deleteTag(big)
            }) {
                try await library.restore(deletion!.undo)
            }
            try await measure("delete root with 10 children, 240 leaves, ~4 000 files", runs: 3, after: { try await library.restore(deletion!.undo) }) {
                deletion = try await library.deleteTag(roots[1])
            }
            var move: TagChange?
            try await measure("move subtree of 25 tags", runs: 5, after: { try await library.restore(move!.undo) }) {
                move = try await library.moveTag(children[0], to: roots[2])
            }
            try await measure("move root subtree of 251 tags", runs: 5, after: { try await library.restore(move!.undo) }) {
                move = try await library.moveTag(roots[3], to: leaves.last!)
            }
            var created: TagChange?
            try await measure("create tag (name checked against 5 000)", runs: 5, after: { try await library.restore(created!.undo) }) {
                created = try await library.createTag(named: "Fresh", parent: children[3])
            }
            try await measure("rename tag", runs: 5, after: { try await library.restore(created!.undo) }) {
                created = try await library.renameTag(leaves[9], to: "Renamed")
            }
            #expect(try await fixture.closureIsExact())
        }
    }

    private func ms(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        return String(format: "%.1f", Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    private func measure(_ name: String, runs: Int = 7,
                         before: () async throws -> Void = {}, after: () async throws -> Void = {},
                         _ body: () async throws -> Void) async throws {
        var times: [Double] = []
        for _ in 0..<runs {
            try await before()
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
