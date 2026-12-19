import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Manual collections (S7.1): creating, naming, ordering, adding and removing files, deleting,
/// exact Undo and Redo, id high-water marks, and collection results.
struct CollectionTests {
    /// Every row of the collection tables, for exact comparisons.
    static func dump(_ library: Library) async throws -> [String] {
        try await library.database.read { db in
            try String.fetchAll(db, sql: """
                SELECT 'c|' || id || '|' || name || '|' || quote(parent_id) || '|' || kind || '|' || quote(query) || '|'
                       || quote(sort) || '|' || quote(icon) || '|' || quote(color) || '|' || quote(position)
                FROM collections
                UNION ALL SELECT 'i|' || collection_id || '|' || file_id || '|' || quote(position) FROM collection_items
                ORDER BY 1
                """)
        }
    }

    static func mark(_ library: Library) async throws -> Int64? {
        try await library.database.read { try IDHighWater.stored(.collections, $0) }
    }

    /// Restores `undo`, checks the state equals `before`, restores `redo`, checks it equals `after`.
    static func checkUndoRedo(_ library: Library, _ change: CollectionChange, before: [String], after: [String]) async throws {
        try await library.restore(change.undo)
        #expect(try await dump(library) == before)
        try await library.restore(change.redo)
        #expect(try await dump(library) == after)
    }

    func ids(_ library: Library, _ id: Int64, sort: ResultSort = .collectionOrder, name: String = "") async throws -> [Int64] {
        try await library.resultSet(for: ResultQuery(source: .collection(id), sort: sort, nameFilter: name)).ids
    }

    @Test func createRenameAndOrder() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let empty = try await Self.dump(lib)
            let created = try await lib.createCollection(named: "  Trip   Ideas ")
            let a = try #require(created.collectionID)
            try await Self.checkUndoRedo(lib, created, before: empty, after: try await Self.dump(lib))
            let b = try #require(try await lib.createCollection(named: "Best").collectionID)
            let c = try #require(try await lib.createCollection(named: "Later").collectionID)
            var list = try await lib.collections()
            #expect(list.map(\.name) == ["Trip Ideas", "Best", "Later"])
            #expect(list.allSatisfy { $0.kind == .collection })

            let beforeMove = try await Self.dump(lib)
            let moved = try await lib.moveCollection(c, to: 0)
            list = try await lib.collections()
            #expect(list.map(\.id) == [c, a, b])
            try await Self.checkUndoRedo(lib, moved, before: beforeMove, after: try await Self.dump(lib))

            let beforeRename = try await Self.dump(lib)
            let renamed = try await lib.renameCollection(a, to: "Trips")
            #expect(try await lib.collections().first { $0.id == a }?.name == "Trips")
            try await Self.checkUndoRedo(lib, renamed, before: beforeRename, after: try await Self.dump(lib))
        }
    }

    @Test func namesAreUniqueWithinAKindIgnoringCaseAndWidth() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let id = try #require(try await lib.createCollection(named: "Café").collectionID)
            for clash in ["café", "CAFÉ", "Ｃａｆé"] {
                await #expect(throws: CollectionError.duplicateName(name: "Café", existing: id, kind: .collection)) {
                    try await lib.createCollection(named: clash)
                }
            }
            // Accents stay distinct; a saved search may share a collection's name.
            _ = try await lib.createCollection(named: "Cafe")
            _ = try await lib.createCollection(named: "Café", kind: .savedSearch, query: "{}")
            // Renaming to its own name in another case is allowed; to another's name isn't.
            _ = try await lib.renameCollection(id, to: "CAFÉ")
            let other = try #require(try await lib.createCollection(named: "Other").collectionID)
            await #expect(throws: CollectionError.duplicateName(name: "CAFÉ", existing: id, kind: .collection)) {
                try await lib.renameCollection(other, to: "café")
            }
            await #expect(throws: CollectionError.invalidName(.empty)) { try await lib.createCollection(named: "   ") }
            await #expect(throws: CollectionError.notFound(999)) { try await lib.renameCollection(999, to: "X") }
        }
    }

    @Test func addingKeepsOrderSkipsDuplicatesAndUnknownFiles() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let id = try #require(try await lib.createCollection(named: "Picks", files: [5, 3, 5, 9]).collectionID)
            #expect(try await ids(lib, id) == [5, 3, 9])

            let before = try await Self.dump(lib)
            let added = try await lib.addFiles([3, 12, 999, 1, 12], to: id)
            #expect(added.changedFiles == 2) // 3 is already in; 999 isn't a file
            #expect(try await ids(lib, id) == [5, 3, 9, 12, 1])
            try await Self.checkUndoRedo(lib, added, before: before, after: try await Self.dump(lib))

            // Undo of an add only removes what it added.
            try await lib.restore(added.undo)
            #expect(try await ids(lib, id) == [5, 3, 9])
            try await lib.restore(added.redo)

            // Adding only members changes nothing.
            let again = try await lib.addFiles([5, 1], to: id)
            #expect(again.changedFiles == 0)
            #expect(try await ids(lib, id) == [5, 3, 9, 12, 1])
        }
    }

    @Test func removingOnlyRemovesMembersAndUndoRestoresPositions() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let id = try #require(try await lib.createCollection(named: "Picks", files: [4, 8, 2, 6]).collectionID)
            let before = try await Self.dump(lib)
            let removed = try await lib.removeFiles([8, 6, 15], from: id)
            #expect(removed.changedFiles == 2)
            #expect(try await ids(lib, id) == [4, 2])
            try await Self.checkUndoRedo(lib, removed, before: before, after: try await Self.dump(lib))
            try await lib.restore(removed.undo)
            #expect(try await ids(lib, id) == [4, 8, 2, 6]) // back in their places
            // Files are never touched.
            #expect(try await lib.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM files") } == 20)
        }
    }

    @Test func savedSearchesDontTakeFiles() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let id = try #require(try await lib.createCollection(named: "S", kind: .savedSearch, files: [1], query: "{}").collectionID)
            #expect(try await lib.collectionFileCounts()[id] == nil)
            await #expect(throws: CollectionError.wrongKind(id)) { try await lib.addFiles([1], to: id) }
            await #expect(throws: CollectionError.wrongKind(id)) { try await lib.removeFiles([1], from: id) }
            let saved = try #require(try await lib.collections().first { $0.id == id })
            #expect(saved.kind == .savedSearch && saved.query == "{}")
        }
    }

    @Test func deletingTakesMembershipsAndUndoIsExact() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let keep = try #require(try await lib.createCollection(named: "Keep", files: [1, 2]).collectionID)
            let id = try #require(try await lib.createCollection(named: "Gone", files: Array(1...20).reversed()).collectionID)
            let before = try await Self.dump(lib)
            let deleted = try await lib.deleteCollection(id)
            #expect(deleted.changedFiles == 20)
            #expect(try await lib.collections().map(\.id) == [keep])
            #expect(try await lib.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM collection_items WHERE collection_id = ?", arguments: [id]) } == 0)
            try await Self.checkUndoRedo(lib, deleted, before: before, after: try await Self.dump(lib))
            try await lib.restore(deleted.undo)
            #expect(try await ids(lib, id) == Array(1...20).reversed())
        }
    }

    @Test func idsAreNeverReusedAndTheMarkOnlyRises() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let first = try #require(try await lib.createCollection(named: "A").collectionID)
            let newest = try #require(try await lib.createCollection(named: "B").collectionID)
            let deleted = try await lib.deleteCollection(newest)
            // SQLite alone would give the freed id again.
            let next = try #require(try await lib.createCollection(named: "C").collectionID)
            #expect(next > newest)
            let mark = try #require(try await Self.mark(lib))
            #expect(mark == next + 1)

            // Undo and Redo put back the old id and never move the mark.
            try await lib.restore(deleted.undo)
            #expect(try await lib.collections().map(\.id) == [first, newest, next])
            #expect(try await Self.mark(lib) == mark)
            try await lib.restore(deleted.redo)
            #expect(try await Self.mark(lib) == mark)

            // Undoing a creation removes the row, not the mark.
            let created = try await lib.createCollection(named: "D")
            let markAfter = try #require(try await Self.mark(lib))
            try await lib.restore(created.undo)
            #expect(try await Self.mark(lib) == markAfter)
            #expect(try #require(try await lib.createCollection(named: "E").collectionID) == markAfter)
        }
    }

    @Test func aWindowsUndoCantOverwriteAnotherCollection() async throws {
        // Window 1 deletes the newest collection; window 2 then creates one; window 1 undoes.
        try await TagFixture.run { f in
            let lib = f.library
            let old = try #require(try await lib.createCollection(named: "Old", files: [1]).collectionID)
            let deleted = try await lib.deleteCollection(old)
            let new = try #require(try await lib.createCollection(named: "New", files: [2]).collectionID)
            #expect(new != old)
            try await lib.restore(deleted.undo)
            let list = try await lib.collections()
            #expect(Set(list.map(\.name)) == ["Old", "New"])
            #expect(try await ids(lib, old) == [1])
            #expect(try await ids(lib, new) == [2])
        }
    }

    @Test func markStartsAboveRowsWrittenByOthers() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            try await f.execute("INSERT INTO collections (id, name, kind, position) VALUES (40, 'Legacy', 'manual', NULL)")
            let id = try #require(try await lib.createCollection(named: "New").collectionID)
            #expect(id == 41)
            // A row without a position comes after positioned ones.
            #expect(try await lib.collections().map(\.name) == ["New", "Legacy"])
        }
    }

    @Test func resultsSortPageAndFilter() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let id = try #require(try await lib.createCollection(named: "Picks", files: [7, 2, 19, 11, 4]).collectionID)
            #expect(try await ids(lib, id) == [7, 2, 19, 11, 4])
            #expect(try await ids(lib, id, sort: ResultSort(.collectionOrder, ascending: false)) == [4, 11, 19, 2, 7])
            // The fixture's sizes, dates and names follow the file id.
            #expect(try await ids(lib, id, sort: .newestFirst) == [19, 11, 7, 4, 2])
            #expect(try await ids(lib, id, sort: ResultSort(.size, ascending: true)) == [2, 4, 7, 11, 19])
            #expect(try await ids(lib, id, sort: .name) == [11, 19, 2, 4, 7]) // f11, f19, f2, f4, f7
            #expect(try await ids(lib, id, name: "f1") == [19, 11])
            // Pages of rows come from the same ids (`files(ids:)` returns them in no particular order).
            let rows = try await lib.files(ids: try await ids(lib, id))
            #expect(Set(rows.map(\.id)) == [7, 2, 19, 11, 4])
            // Ignored files are never shown; collection order elsewhere is date added.
            try await f.execute("UPDATE files SET status = 'ignored' WHERE id = 19")
            #expect(try await ids(lib, id) == [7, 2, 11, 4])
            #expect(try await lib.collectionFileCounts()[id] == 4)
            let all = try await lib.resultSet(for: ResultQuery(source: .allFiles, sort: .collectionOrder)).ids
            #expect(all.prefix(3) == [1, 2, 3])
            // Rows without a position (other tools) come last.
            try await f.execute("UPDATE collection_items SET position = NULL WHERE file_id = 7")
            #expect(try await ids(lib, id) == [2, 11, 4, 7])
        }
    }

    @Test func membershipForTheInspector() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let a = try #require(try await lib.createCollection(named: "A", files: [1, 2, 3]).collectionID)
            let b = try #require(try await lib.createCollection(named: "B", files: [3, 4]).collectionID)
            _ = try await lib.createCollection(named: "S", kind: .savedSearch, query: "{}")
            #expect(try await lib.collectionCounts(forFiles: [3]) == [a: 1, b: 1])
            #expect(try await lib.collectionCounts(forFiles: [1, 2, 4]) == [a: 2, b: 1])
            #expect(try await lib.collectionCounts(forFiles: [9]) == [:])
            #expect(try await lib.collectionCounts(forFiles: []) == [:])
            let plan = try await lib.database.read { db in
                try Row.fetchAll(db, sql: """
                    EXPLAIN QUERY PLAN SELECT collection_id AS id, COUNT(*) AS n FROM collection_items
                    WHERE collection_id IN (SELECT id FROM collections WHERE kind = 'manual')
                      AND file_id IN (SELECT value FROM json_each(?))
                    GROUP BY collection_id
                    """, arguments: ["[1]"]).map { $0["detail"] as String }.joined(separator: "\n")
            }
            #expect(plan.contains("PRIMARY KEY (collection_id=? AND file_id=?)"))
        }
    }

    @Test func removingARootTakesItsMembershipsAndUndoSkipsThem() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            let id = try #require(try await lib.createCollection(named: "Picks", files: [1, 2]).collectionID)
            let removed = try await lib.removeFiles([1, 2], from: id)
            try await f.execute("DELETE FROM files WHERE id = 2")
            try await lib.restore(removed.undo)
            #expect(try await ids(lib, id) == [1])
        }
    }

    @Test func legacyFolderRowsAreIgnored() async throws {
        try await TagFixture.run { f in
            let lib = f.library
            try await f.execute("""
                INSERT INTO collections (id, name, kind) VALUES (1, 'Group', 'folder');
                INSERT INTO collections (id, name, parent_id, kind, position) VALUES (2, 'Inside', 1, 'manual', 1);
                """)
            let list = try await lib.collections()
            #expect(list.map(\.name) == ["Inside"]) // shown flat
            await #expect(throws: CollectionError.notFound(1)) { try await lib.renameCollection(1, to: "X") }
        }
    }
}
