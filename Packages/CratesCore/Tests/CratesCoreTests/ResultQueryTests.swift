import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Result sets (`Library.resultSet(for:)`) and paged rows (`Library.files(ids:)`), on generated folders.
struct ResultQueryTests {
    private func names(_ fixture: ScanFixture, _ query: ResultQuery) async throws -> [String] {
        let set = try await fixture.library.resultSet(for: query)
        let rows = try await fixture.library.files(ids: set.ids)
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        return set.ids.map { byID[$0]!.name }
    }

    private func query(_ source: ResultSource, _ sort: ResultSort = .name, filter: String = "") -> ResultQuery {
        ResultQuery(source: source, sort: sort, nameFilter: filter)
    }

    @Test func allFilesListsEveryFileInEachOrder() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("b.txt", bytes: 30, modified: Date(timeIntervalSince1970: 1_000))
            try fixture.write("A.jpg", bytes: 10, modified: Date(timeIntervalSince1970: 3_000))
            try fixture.write("deep/c.md", bytes: 20, modified: Date(timeIntervalSince1970: 2_000))
            try fixture.write("deep/er/d.pdf", bytes: 20, modified: Date(timeIntervalSince1970: 2_000))
            try await fixture.scan()

            #expect(try await names(fixture, query(.allFiles)) == ["A.jpg", "b.txt", "c.md", "d.pdf"])
            #expect(try await names(fixture, query(.allFiles, ResultSort(.name, ascending: false))) == ["d.pdf", "c.md", "b.txt", "A.jpg"])
            #expect(try await names(fixture, query(.allFiles, .newestFirst)).first == "A.jpg")
            #expect(try await names(fixture, query(.allFiles, ResultSort(.dateModified, ascending: true))).first == "b.txt")
            // Equal sizes and dates are ordered by id, the same way every time.
            let bySize = try await names(fixture, query(.allFiles, ResultSort(.size, ascending: true)))
            #expect(bySize.first == "A.jpg" && bySize.last == "b.txt")
            #expect(try await names(fixture, query(.allFiles, ResultSort(.size, ascending: true))) == bySize)
        }
    }

    /// The index-only plan for large queries returns exactly what the general plan returns,
    /// including files without a size or date, equal values, and ignored files left out.
    @Test func theFastPlanMatchesTheGeneralPlan() async throws {
        try await ScanFixture.run { fixture in
            for index in 0..<40 {
                try fixture.write("f\(index % 7) \(index).txt", bytes: index % 5, modified: Date(timeIntervalSince1970: Double(1_000 * (index % 4))))
            }
            try await fixture.scan()
            try await fixture.library.database.write { db in
                try db.execute(sql: "UPDATE files SET mtime = NULL, size = NULL WHERE id % 6 = 0")
                try db.execute(sql: "UPDATE files SET added_at = 5 WHERE id % 4 = 0")
                try db.execute(sql: "UPDATE files SET status = 'ignored' WHERE id % 9 = 0")
            }
            let since = Date(timeIntervalSince1970: 1)
            var checked = 0
            for field in ResultSort.Field.allCases {
                for ascending in [true, false] {
                    for source in [ResultSource.allFiles, .recentlyAdded(since: since)] {
                        let query = ResultQuery(source: source, sort: ResultSort(field, ascending: ascending))
                        guard ResultQueryCompiler.indexScan(query) != nil else { continue }
                        let general = ResultQueryCompiler.compile(query)
                        let expected = try await fixture.library.database.read { db in
                            try Int64.fetchAll(db, sql: general.sql, arguments: general.arguments)
                        }
                        #expect(try await fixture.library.resultSet(for: query).ids == expected, "\(query)")
                        checked += 1
                    }
                }
            }
            #expect(checked == 10) // 4 orders × 2 directions for all files, date added × 2 for recently added
        }
    }

    @Test func kindOrderGroupsKindsAndSortsNamesInside() async throws {
        try await ScanFixture.run { fixture in
            for name in ["z.jpg", "a.jpg", "m.pdf", "b.mov"] { try fixture.write(name) }
            try await fixture.scan()
            let set = try await fixture.library.resultSet(for: query(.allFiles, ResultSort(.kind, ascending: true)))
            let rows = Dictionary(uniqueKeysWithValues: try await fixture.library.files(ids: set.ids).map { ($0.id, $0) })
            let kinds = set.ids.map { rows[$0]!.kind.rawValue }
            #expect(kinds == kinds.sorted())
            let images = set.ids.compactMap { rows[$0]!.kind == .image ? rows[$0]!.name : nil }
            #expect(images == ["a.jpg", "z.jpg"])
        }
    }

    @Test func aFolderShowsOnlyItsDirectFiles() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("top.txt")
            try fixture.write("Photos/a.jpg")
            try fixture.write("Photos/2024/b.jpg")
            for sibling in ["Photos 2", "Photos.old", "Photos0"] { try fixture.write("\(sibling)/x.jpg") }
            try await fixture.scan()

            let root = FolderLocation(rootID: fixture.rootID)
            #expect(try await names(fixture, query(.folder(root))) == ["top.txt"])
            #expect(try await names(fixture, query(.folder(root.appending("Photos")))) == ["a.jpg"])
            #expect(try await names(fixture, query(.folder(root.appending("Photos").appending("2024")))) == ["b.jpg"])
            #expect(try await names(fixture, query(.folder(root.appending("Nowhere")))).isEmpty)
            #expect(try await names(fixture, query(.folder(FolderLocation(rootID: fixture.rootID + 99)))).isEmpty)
        }
    }

    @Test func folderNamesAreMatchedByteForByte() async throws {
        try await ScanFixture.run { fixture in
            let nfc = "Caf\u{E9}", nfd = "Cafe\u{301}"
            // APFS treats the two spellings as one name in the same folder, so they live in different parents.
            try fixture.write("a/\(nfc)/one.txt")
            try fixture.write("b/\(nfd)/two.txt")
            try await fixture.scan()
            let root = FolderLocation(rootID: fixture.rootID)
            #expect(try await names(fixture, query(.folder(root.appending("a").appending(nfc)))) == ["one.txt"])
            #expect(try await names(fixture, query(.folder(root.appending("b").appending(nfd)))) == ["two.txt"])
            #expect(try await names(fixture, query(.folder(root.appending("b").appending(nfc)))).isEmpty)
        }
    }

    @Test func untaggedLeavesOutTaggedFiles() async throws {
        try await ScanFixture.run { fixture in
            for name in ["a.txt", "b.txt", "c.txt"] { try fixture.write(name) }
            try await fixture.scan()
            let b = try #require(try await fixture.rows().first { $0.name == "b.txt" })
            try await fixture.tag(b.id)
            #expect(try await names(fixture, query(.untagged)) == ["a.txt", "c.txt"])
        }
    }

    @Test func recentlyAddedUsesTheTimeFilesWereFirstIndexed() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("old.txt")
            try await fixture.scan()
            try await fixture.library.database.write { db in
                try db.execute(sql: "UPDATE files SET added_at = 1000")
            }
            try fixture.write("new.txt")
            try await fixture.scan()
            let since = Date.now.addingTimeInterval(-30 * 86_400)
            #expect(try await names(fixture, query(.recentlyAdded(since: since))) == ["new.txt"])
            #expect(try await names(fixture, query(.allFiles, .recentlyAddedFirst)) == ["new.txt", "old.txt"])
        }
    }

    @Test func unavailableListsMissingFilesAndAllFilesKeepsThem() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("kept.txt")
            try fixture.write("gone.txt")
            try await fixture.scan()
            try fixture.remove("gone.txt")
            try await fixture.scan()
            #expect(try await names(fixture, query(.unavailable)) == ["gone.txt"])
            #expect(try await names(fixture, query(.allFiles)) == ["gone.txt", "kept.txt"])
        }
    }

    @Test func ignoredFilesAreNeverListed() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("shown.txt")
            try fixture.write("hidden.txt")
            try await fixture.scan()
            try await fixture.library.database.write { db in
                try db.execute(sql: "UPDATE files SET status = 'ignored' WHERE name = 'hidden.txt'")
            }
            for source in [ResultSource.allFiles, .untagged, .folder(FolderLocation(rootID: fixture.rootID))] {
                #expect(try await names(fixture, query(source)) == ["shown.txt"])
            }
            let all = try await fixture.rows().map(\.id)
            #expect(try await names(fixture, query(.files(all))) == ["shown.txt"])
        }
    }

    @Test func aFixedListKeepsExistingIdsAndAppliesTheOrder() async throws {
        try await ScanFixture.run { fixture in
            for name in ["c.txt", "a.txt", "b.txt"] { try fixture.write(name) }
            try await fixture.scan()
            let rows = try await fixture.rows()
            let ids = rows.filter { $0.name != "b.txt" }.map(\.id) + [999_999]
            #expect(try await names(fixture, query(.files(ids))) == ["a.txt", "c.txt"])
            #expect(try await names(fixture, query(.files([]))).isEmpty)
        }
    }

    @Test func theNameFilterIgnoresCaseAndUnicodeForm() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("Beach Day.jpg")
            try fixture.write("beach-2.jpg")
            try fixture.write("Mountain.jpg")
            try fixture.write("\u{C9}COLE.txt")       // ÉCOLE, precomposed
            try fixture.write("Cafe\u{301} menu.txt") // café, decomposed
            try fixture.write("50% off.txt")
            try fixture.write("500 off.txt")
            try fixture.write("a_b.txt")
            try fixture.write("axb.txt")
            try await fixture.scan()

            #expect(try await names(fixture, query(.allFiles, filter: "BEACH")) == ["Beach Day.jpg", "beach-2.jpg"])
            #expect(try await names(fixture, query(.allFiles, filter: "  beach  ")).count == 2)
            #expect(try await names(fixture, query(.allFiles, filter: "école")) == ["\u{C9}COLE.txt"])
            #expect(try await names(fixture, query(.allFiles, filter: "caf\u{E9}")) == ["Cafe\u{301} menu.txt"])
            // Short text uses LIKE; its wildcards are taken literally.
            #expect(try await names(fixture, query(.allFiles, filter: "0%")) == ["50% off.txt"])
            #expect(try await names(fixture, query(.allFiles, filter: "_b")) == ["a_b.txt"])
            #expect(try await names(fixture, query(.allFiles, filter: "Mo")) == ["Mountain.jpg"])
            // Quotes and SQL in the text are only ever data.
            #expect(try await names(fixture, query(.allFiles, filter: "\"beach")).isEmpty)
            #expect(try await names(fixture, query(.allFiles, filter: "'; DROP TABLE files; --")).isEmpty)
            #expect(try await names(fixture, query(.allFiles)).count == 9)
            // Combined with a source.
            #expect(try await names(fixture, query(.folder(FolderLocation(rootID: fixture.rootID)), filter: "off")).count == 2)
        }
    }

    @Test func pagesOfRowsAndTotalsComeByID() async throws {
        try await ScanFixture.run { fixture in
            for index in 0..<50 { try fixture.write("f\(index).bin", bytes: index) }
            try await fixture.scan()
            let set = try await fixture.library.resultSet(for: query(.allFiles, ResultSort(.size, ascending: true)))
            #expect(set.count == 50)
            let page = Array(set.ids[10..<20])
            let rows = try await fixture.library.files(ids: page)
            #expect(Set(rows.map(\.id)) == Set(page))
            #expect(rows.allSatisfy { $0.size! >= 10 && $0.size! < 20 })
            #expect(try await fixture.library.files(ids: []).isEmpty)
            #expect(try await fixture.library.files(ids: [123_456]).isEmpty)
            #expect(try await fixture.library.totalSize(ids: set.ids) == (0..<50).reduce(0, +))
            #expect(try await fixture.library.totalSize(ids: []) == 0)
        }
    }

    /// A file keeps its id when it is renamed, so a selection made of ids survives a rescan.
    @Test func idsSurviveARenameAndARescan() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("before.txt", "same content")
            try await fixture.scan()
            let before = try await fixture.library.resultSet(for: query(.allFiles)).ids
            try fixture.move("before.txt", to: "moved/after.txt")
            try await fixture.scan()
            let after = try await fixture.library.resultSet(for: query(.allFiles)).ids
            #expect(after == before)
            #expect(try await fixture.library.files(ids: after).first?.relativePath == "moved/after.txt")
        }
    }

    @Test func urlsAreOnlyGivenForReachableFiles() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("here.txt")
            try fixture.write("gone.txt")
            try await fixture.scan()
            try fixture.remove("gone.txt")
            try await fixture.scan()
            let rows = try await fixture.library.files(ids: try await fixture.library.resultSet(for: query(.allFiles)).ids)
            let root = try #require(try await fixture.library.roots().first)
            let here = try #require(rows.first { $0.name == "here.txt" })
            let gone = try #require(rows.first { $0.name == "gone.txt" })
            let url = try #require(root.url(for: here))
            #expect(url.lastPathComponent == "here.txt" && FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
            #expect(root.url(for: gone) == nil)
            var offline = root
            offline.status = .offline
            #expect(offline.url(for: here) == nil)
        }
    }
}
