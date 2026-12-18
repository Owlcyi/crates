import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Times tag searches on a generated library in a temporary folder. Opt-in, release build:
///
///     CRATES_SEARCH_BENCH=1 swift test -c release -Xswiftc -enable-testing \
///         --package-path Packages/CratesCore --filter SearchBenchmarkTests
///
/// The library: 250 000 files in 2 roots and 400 folders, with kinds, sizes and dates spread like a
/// mixed photo and document library (60 % images, 5 years of dates); a tree of 20 top-level tags ×
/// 10 children × 24 leaves (5 020 tags); 90 % of files carry 4 leaf tags, plus three broad tags
/// ("Photos" on 60 % of files, "Big" on 100 000, "Favourites" on 5 %): about 1.4 million assignments.
///
/// Each measurement is the full ordered list of matching ids, newest first (what the app asks for),
/// timed from the call to the returned ids: the median and the slowest of 7 runs, in milliseconds,
/// with the number of matches.
struct SearchBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CRATES_SEARCH_BENCH"] != nil))
    func searchesOnALargeLibrary() async throws {
        try await TagFixture.run(files: 0) { fixture in
            let library = fixture.library
            let fileCount = 250_000
            let now = Int64(Date.now.timeIntervalSince1970 * 1000)
            let day: Int64 = 86_400_000
            let setup = ContinuousClock.now
            let (roots, children, leaves, broad) = try await library.database.write { db -> ([Int64], [Int64], [Int64], [String: Int64]) in
                try db.execute(sql: "INSERT INTO roots (id, volume_id, rel_path, display_name, status, added_at) VALUES (2, 1, 'Work', 'Work', 'online', 0)")
                // Kinds by id: 60 % image, 10 % video, 10 % pdf, 10 % document, 5 % audio, 5 % other.
                try db.execute(sql: """
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
                    INSERT INTO files (id, root_id, rel_path, name, kind, size, mtime, btime, status, added_at)
                    SELECT i, 1 + (i % 5 = 0), 'Folder ' || (i % 200) || '/Sub ' || (i % 7) || '/file-' || i || '.dat',
                           'file-' || i || '.dat',
                           CASE WHEN i % 20 < 12 THEN 'image' WHEN i % 20 < 14 THEN 'video' WHEN i % 20 < 16 THEN 'pdf'
                                WHEN i % 20 < 18 THEN 'document' WHEN i % 20 = 18 THEN 'audio' ELSE 'other' END,
                           (i * 7919) % 20000000,
                           ? - ((i * 104729) % (5 * 365)) * ? - (i % 86400) * 1000,
                           CASE WHEN i % 10 = 0 THEN NULL ELSE ? - ((i * 15485863) % (6 * 365)) * ? END,
                           'ok', ? - ((i * 7) % 400) * ?
                    FROM n
                    """, arguments: [fileCount, now, day, now, day, now, day])
                var leaves: [Int64] = [], children: [Int64] = [], roots: [Int64] = []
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
                var broad: [String: Int64] = [:]
                for name in ["Photos", "Big", "Favourites"] { broad[name] = try tag(name, parent: nil) }
                try Library.rebuildClosure(of: Array(1..<next), db)
                // 4 leaves on 90 % of files (every tenth file is untagged).
                try db.execute(sql: """
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
                    INSERT OR IGNORE INTO file_tags (file_id, tag_id, added_at)
                    SELECT i, ? + ((i * k.m) % ?), 0 FROM n, (SELECT 1 AS m UNION ALL SELECT 7 UNION ALL SELECT 13 UNION ALL SELECT 31) AS k
                    WHERE i % 10 <> 3
                    """, arguments: [fileCount, leaves[0], leaves.count])
                try db.execute(sql: "INSERT INTO file_tags SELECT id, ?, 0 FROM files WHERE id % 10 < 6", arguments: [broad["Photos"]!])
                try db.execute(sql: "INSERT INTO file_tags SELECT id, ?, 0 FROM files WHERE id <= 100000", arguments: [broad["Big"]!])
                try db.execute(sql: "INSERT INTO file_tags SELECT id, ?, 0 FROM files WHERE id % 20 = 1", arguments: [broad["Favourites"]!])
                // The scanner keeps the trigram name index; files written directly need it filled.
                try db.execute(sql: "INSERT INTO fts_names (rowid, name) SELECT id, name FROM files")
                return (roots, children, leaves, broad)
            }
            let assignments = try await fixture.count("SELECT COUNT(*) FROM file_tags")
            print("BENCH setup: \(fileCount) files, \(try await library.tagGraph().count) tags, \(assignments) assignments in \(ms(since: setup)) ms")

            let photos = broad["Photos"]!, big = broad["Big"]!, favourites = broad["Favourites"]!
            func at(daysAgo days: Int64) -> Date { Date(timeIntervalSince1970: Double(now - days * day) / 1000) }
            let lastYear = LibrarySearch.DateRange(field: .modified, start: at(daysAgo: 365))
            let folder = FolderLocation(rootID: 1, path: "Folder 12")

            let typical: [(String, LibrarySearch)] = [
                ("one leaf tag", LibrarySearch(includedTags: [leaves[5]])),
                ("one top-level tag (240 descendants)", LibrarySearch(includedTags: [roots[0]])),
                ("two top-level tags, AND", LibrarySearch(includedTags: [roots[0], roots[1]])),
                ("top-level tag AND a leaf elsewhere", LibrarySearch(includedTags: [roots[0], leaves[1000]])),
                ("three leaves, AND", LibrarySearch(includedTags: [leaves[1], leaves[2], leaves[3]])),
                ("parent AND its own child", LibrarySearch(includedTags: [roots[2], children[25]])),
                ("Big (100 000) AND a top-level tag", LibrarySearch(includedTags: [big, roots[3]])),
                ("Photos (150 000) AND Favourites", LibrarySearch(includedTags: [photos, favourites])),
                ("top-level tag NOT Big", LibrarySearch(includedTags: [roots[4]], excludedTags: [big])),
                ("leaf NOT its parent's sibling", LibrarySearch(includedTags: [children[0]], excludedTags: [children[1]])),
                ("top-level tag, images, modified in the last year",
                 LibrarySearch(includedTags: [roots[5]], kinds: [.image], dateRange: lastYear)),
                ("Big AND images", LibrarySearch(includedTags: [big], kinds: [.image])),
                ("top-level tag in one folder and below", LibrarySearch(includedTags: [roots[6]], location: folder)),
                ("Favourites, videos or PDFs, NOT a top-level tag",
                 LibrarySearch(includedTags: [favourites], excludedTags: [roots[7]], kinds: [.video, .pdf])),
                ("two top-level tags, OR", LibrarySearch(includedTags: [roots[8], roots[9]], tagMatch: .any)),
            ]
            let broadSearches: [(String, LibrarySearch)] = [
                ("OR of 10 top-level tags", LibrarySearch(includedTags: Array(roots.prefix(10)), tagMatch: .any)),
                ("OR of all 20 top-level tags", LibrarySearch(includedTags: roots, tagMatch: .any)),
                ("Photos OR Big", LibrarySearch(includedTags: [photos, big], tagMatch: .any)),
                ("NOT Big", LibrarySearch(excludedTags: [big])),
                ("NOT Photos, NOT Favourites", LibrarySearch(excludedTags: [photos, favourites])),
                ("images only (no tags)", LibrarySearch(kinds: [.image])),
                ("added in the last 30 days (no tags)", LibrarySearch(dateRange: .init(field: .added, start: at(daysAgo: 30)))),
                ("Photos AND Big, NOT Favourites", LibrarySearch(includedTags: [photos, big], excludedTags: [favourites])),
                ("OR of 10 top-level tags, images, last year",
                 LibrarySearch(includedTags: Array(roots.prefix(10)), tagMatch: .any, kinds: [.image], dateRange: lastYear)),
                ("empty search (every file)", LibrarySearch()),
            ]
            for (title, searches) in [("typical", typical), ("broad", broadSearches)] {
                for (name, search) in searches {
                    var matches = 0
                    try await measure("\(title): \(name)") {
                        matches = try await library.resultSet(for: ResultQuery(source: .search(search), sort: .newestFirst)).count
                    }
                    print("BENCH   matches: \(matches)")
                }
            }
            // The same search in other orders.
            let sample = LibrarySearch(includedTags: [roots[0], photos])
            for sort in [ResultSort.name, ResultSort(.size, ascending: false), ResultSort(.kind, ascending: true)] {
                try await measure("sorted by \(sort.field.rawValue): top-level tag AND Photos") {
                    _ = try await library.resultSet(for: ResultQuery(source: .search(sample), sort: sort))
                }
            }
            // With the name filter on top (matches file-12, file-120…, file-12xxx).
            var named = 0
            try await measure("top-level tag AND Photos, name contains \"file-12\"") {
                named = try await library.resultSet(for: ResultQuery(source: .search(sample), sort: .newestFirst, nameFilter: "file-12")).count
            }
            print("BENCH   matches: \(named)")
            // Interactions in the search bar.
            let graph = try await library.tagGraph()
            try await measure("tag suggestions while typing (\"leaf 1\")") { _ = graph.search("leaf 1", limit: 8) }
            let page = Array(try await library.resultSet(for: ResultQuery(source: .search(sample), sort: .newestFirst)).ids.prefix(200))
            try await measure("first page of rows (200 files)") { _ = try await library.files(ids: page) }
        }
    }

    private func ms(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        return String(format: "%.1f", Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    private func measure(_ name: String, runs: Int = 7, _ body: () async throws -> Void) async throws {
        var times: [Double] = []
        for _ in 0..<runs {
            let start = ContinuousClock.now
            try await body()
            let elapsed = ContinuousClock.now - start
            times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        times.sort()
        print(String(format: "BENCH %@: median %.1f ms, max %.1f ms", name, times[times.count / 2], times.last!))
    }
}
