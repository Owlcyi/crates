import Foundation
import GRDB
import Testing
@testable import CratesCore

/// A new library in a temporary folder with `fileCount` indexed files (ids 1…n), written directly:
/// tag tests need files to tag, not a scan.
struct TagFixture {
    let library: Library

    static func run(files fileCount: Int = 20, _ body: (TagFixture) async throws -> Void) async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder.appending(path: "data"))
            let summary = try registry.createLibrary(named: "Tag Test")
            let library = try registry.openLibrary(id: summary.id)
            try await library.database.write { db in
                try db.execute(sql: """
                    INSERT INTO volumes (id, uuid, label, last_mount_path) VALUES (1, 'vol', 'Disk', '/nonexistent');
                    INSERT INTO roots (id, volume_id, rel_path, display_name, status, added_at) VALUES (1, 1, 'Photos', 'Photos', 'online', 0);
                    """)
                try insertFiles(db, count: fileCount)
            }
            try await body(TagFixture(library: library))
        }
    }

    static func insertFiles(_ db: Database, count: Int) throws {
        guard count > 0 else { return }
        try db.execute(sql: """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
            INSERT INTO files (id, root_id, rel_path, name, kind, size, mtime, status, added_at)
            SELECT i, 1, 'f' || i || '.jpg', 'f' || i || '.jpg', 'image', i, i, 'ok', i FROM n
            """, arguments: [count])
    }

    func create(_ name: String, parent: Int64? = nil) async throws -> Int64 {
        try #require(try await library.createTag(named: name, parent: parent).tagID)
    }

    @discardableResult
    func assign(_ tags: [Int64], to files: [Int64]) async throws -> TagChange {
        try await library.assignTags(tags, to: files)
    }

    func execute(_ sql: String) async throws {
        try await library.database.write { db in try db.execute(sql: sql) }
    }

    func count(_ sql: String) async throws -> Int {
        try await library.database.read { db in try Int.fetchOne(db, sql: sql) ?? 0 }
    }

    /// Files whose result set for the tag (including subtags) contains them, by id.
    func filesWith(_ tag: Int64) async throws -> [Int64] {
        try await library.resultSet(for: ResultQuery(source: .tag(tag), sort: ResultSort(.dateAdded, ascending: true))).ids
    }

    /// Every row of every tag table, with each value's SQLite type: equal snapshots mean equal tables.
    func tagTables() async throws -> [String] {
        try await library.database.read { db in
            var rows: [String] = []
            for (table, order) in [("tags", "id"), ("tag_aliases", "tag_id, alias"), ("tag_edges", "parent_id, child_id"),
                                   ("tag_closure", "ancestor_id, descendant_id"), ("file_tags", "file_id, tag_id")] {
                for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(order)") {
                    let values = row.databaseValues.map { value -> String in
                        switch value.storage {
                        case .null: "NULL"
                        case .int64(let int): "i\(int)"
                        case .double(let double): "r\(double)"
                        case .string(let string): "t\(string.unicodeScalars.map { String($0.value, radix: 16) })"
                        case .blob(let data): "b\(data.base64EncodedString())"
                        }
                    }
                    rows.append("\(table): " + values.joined(separator: " "))
                }
            }
            return rows
        }
    }

    /// The closure as the parent links define it: compared with the stored one.
    func closureIsExact() async throws -> Bool {
        try await library.database.read { db in
            let stored = try Row.fetchAll(db, sql: "SELECT ancestor_id, descendant_id, depth FROM tag_closure ORDER BY 1, 2, 3")
            let expected = try Row.fetchAll(db, sql: """
                WITH RECURSIVE up(d, a, depth) AS (
                    SELECT id, id, 0 FROM tags
                    UNION SELECT up.d, e.parent_id, up.depth + 1 FROM up JOIN tag_edges e ON e.child_id = up.a
                )
                SELECT a AS ancestor_id, d AS descendant_id, MIN(depth) AS depth FROM up GROUP BY d, a ORDER BY 1, 2, 3
                """)
            return stored == expected
        }
    }
}

struct TagStoreTests {
    // MARK: - Create, rename, colour

    @Test func createsRenamesAndColoursTags() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let id = try await fixture.create("Beach")
            var graph = try await library.tagGraph()
            #expect(graph[id]?.name == "Beach")
            #expect(graph.roots == [id])
            _ = try await library.renameTag(id, to: "Seaside")
            _ = try await library.setTagColor(id, to: "blue")
            graph = try await library.tagGraph()
            #expect(graph[id]?.name == "Seaside")
            #expect(graph[id]?.color == "blue")
            await #expect(throws: TagError.invalidColor("ultraviolet")) { try await library.setTagColor(id, to: "ultraviolet") }
            await #expect(throws: TagError.notFound(999)) { try await library.renameTag(999, to: "X") }
            #expect(try await fixture.closureIsExact())
        }
    }

    @Test func duplicateNamesAreRefusedWithTheExistingTag() async throws {
        try await TagFixture.run { fixture in
            let beach = try await fixture.create("Beach")
            await #expect(throws: TagError.duplicateName(name: "beach", existing: beach, existingName: "Beach")) {
                try await fixture.library.createTag(named: " beach ")
            }
            // A subtag shares the namespace unless it is disambiguated.
            let holiday = try await fixture.create("Holiday")
            await #expect(throws: TagError.duplicateName(name: "Beach", existing: beach, existingName: "Beach")) {
                try await fixture.library.createTag(named: "Beach", parent: holiday)
            }
            // Renaming a tag to its own name in another case is allowed.
            _ = try await fixture.library.renameTag(beach, to: "BEACH")
            #expect(try await fixture.library.tagGraph()[beach]?.name == "BEACH")
            #expect(try await fixture.count("SELECT COUNT(*) FROM tags") == 2)
        }
    }

    @Test func theGraphPredictsTheStoresNamingErrors() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let beach = try await fixture.create("Beach")
            let coast = try await fixture.create("Coast")
            _ = try await library.setTagAliases(beach, to: ["Shore"])
            let graph = try await library.tagGraph()
            let cases: [(String, Int64?)] = [("beach", nil), ("SHORE", coast), ("Ca\u{200B}t", nil), ("", coast), ("Beach", beach), ("New", nil)]
            for (name, id) in cases {
                var stored: TagError?
                do {
                    if let id { _ = try await library.renameTag(id, to: name) } else { _ = try await library.createTag(named: name) }
                } catch let error as TagError {
                    stored = error
                }
                #expect(graph.problem(withName: name, for: id, namespace: nil) == stored, "\(name)")
            }
        }
    }

    @Test func renamingToAnOwnAliasDropsTheAlias() async throws {
        try await TagFixture.run { fixture in
            let beach = try await fixture.create("Beach")
            _ = try await fixture.library.setTagAliases(beach, to: ["Shore", "Coast"])
            _ = try await fixture.library.renameTag(beach, to: "shore")
            #expect(try await fixture.library.tagGraph()[beach]?.aliases == ["Coast"])
        }
    }

    // MARK: - Hierarchy

    @Test func createsChildrenAndKeepsAnExactClosure() async throws {
        try await TagFixture.run { fixture in
            let places = try await fixture.create("Places")
            let europe = try await fixture.create("Europe", parent: places)
            let france = try await fixture.create("France", parent: europe)
            let paris = try await fixture.create("Paris", parent: france)
            let graph = try await fixture.library.tagGraph()
            #expect(graph.path(to: paris) == [places, europe, france, paris])
            #expect(graph.pathDescription(of: paris) == "Places › Europe › France › Paris")
            #expect(graph.descendants(of: places) == [europe, france, paris])
            #expect(try await fixture.count("SELECT depth FROM tag_closure WHERE ancestor_id = \(places) AND descendant_id = \(paris)") == 3)
            #expect(try await fixture.closureIsExact())
        }
    }

    @Test func aParentFindsItsDescendantsFiles() async throws {
        try await TagFixture.run { fixture in
            let holiday = try await fixture.create("Holiday")
            let beach = try await fixture.create("Beach", parent: holiday)
            let sand = try await fixture.create("Sand", parent: beach)
            try await fixture.assign([holiday], to: [1])
            try await fixture.assign([beach], to: [2, 3])
            try await fixture.assign([sand], to: [3, 4])
            #expect(try await fixture.filesWith(holiday) == [1, 2, 3, 4])
            #expect(try await fixture.filesWith(beach) == [2, 3, 4])
            #expect(try await fixture.filesWith(sand) == [3, 4])
            let counts = try await fixture.library.tagFileCounts()
            #expect(counts == [holiday: 4, beach: 3, sand: 2])
            // Untagged leaves out every tagged file.
            let untagged = try await fixture.library.resultSet(for: ResultQuery(source: .untagged, sort: .name))
            #expect(untagged.count == 16)
        }
    }

    /// What the sidebar does after a change: count again only the touched tags and their ancestors
    /// (before and after), and merge. It must always agree with counting everything.
    @Test func recountingTouchedTagsMatchesAFullCount() async throws {
        try await TagFixture.run(files: 60) { fixture in
            let library = fixture.library
            let a = try await fixture.create("A")
            let b = try await fixture.create("B", parent: a)
            let c = try await fixture.create("C", parent: b)
            let d = try await fixture.create("D")
            try await fixture.assign([c], to: Array(1...20))
            try await fixture.assign([b], to: Array(15...30))
            try await fixture.assign([d], to: Array(25...40))
            var counts = try await library.tagFileCounts()
            var graph = try await library.tagGraph()
            let changes: [@Sendable () async throws -> TagChange] = [
                { try await library.assignTags([c], to: Array(41...50)) },
                { try await library.removeTags([b], from: Array(15...20)) },
                { try await library.moveTag(c, to: d) },
                { try await library.mergeTag(d, into: a) },
                { try await library.deleteTag(b) },
                { try await library.createTag(named: "E", parent: c) },
            ]
            for make in changes {
                let change = try await make()
                // The change itself, then its Undo, then its Redo.
                for point in [nil, change.undo, change.redo] {
                    if let point { try await library.restore(point) }
                    let after = try await library.tagGraph()
                    var touched = change.undo.touchedTags
                    for tag in touched { touched.formUnion(graph.ancestors(of: tag)); touched.formUnion(after.ancestors(of: tag)) }
                    for (tag, count) in try await library.tagFileCounts(only: touched) { counts[tag] = count > 0 ? count : nil }
                    graph = after
                    #expect(counts == (try await library.tagFileCounts()))
                }
            }
        }
    }

    @Test func movesTagsBetweenParentsAndToTheTopLevel() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let a = try await fixture.create("A")
            let b = try await fixture.create("B")
            let child = try await fixture.create("Child", parent: a)
            let grandchild = try await fixture.create("Grandchild", parent: child)
            try await fixture.assign([grandchild], to: [5])
            _ = try await library.moveTag(child, to: b)
            var graph = try await library.tagGraph()
            #expect(graph.parents[child] == [b])
            #expect(graph.path(to: grandchild) == [b, child, grandchild])
            #expect(try await fixture.filesWith(b) == [5])
            #expect(try await fixture.filesWith(a) == [])
            #expect(try await fixture.closureIsExact())
            _ = try await library.moveTag(child, to: nil)
            graph = try await library.tagGraph()
            #expect(graph.parents[child] == nil)
            #expect(graph.roots.contains(child))
            #expect(try await fixture.closureIsExact())
            // Assignments are untouched by moves.
            #expect(try await fixture.count("SELECT COUNT(*) FROM file_tags") == 1)
        }
    }

    @Test func refusesCycles() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let a = try await fixture.create("A")
            let b = try await fixture.create("B", parent: a)
            let c = try await fixture.create("C", parent: b)
            let before = try await fixture.tagTables()
            await #expect(throws: TagError.cycle(tag: "A", parent: "A")) { try await library.moveTag(a, to: a) }
            await #expect(throws: TagError.cycle(tag: "A", parent: "C")) { try await library.moveTag(a, to: c) }
            await #expect(throws: TagError.cycle(tag: "A", parent: "B")) { try await library.moveTag(a, to: b) }
            await #expect(throws: TagError.cycle(tag: "A", parent: "C")) { try await library.mergeTag(a, into: c) }
            #expect(try await fixture.tagTables() == before)
            let graph = try await library.tagGraph()
            #expect(!graph.canMove(a, under: c))
            #expect(graph.canMove(c, under: nil))
        }
    }

    @Test func reordersSiblings() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let parent = try await fixture.create("Parent")
            let x = try await fixture.create("X", parent: parent)
            let y = try await fixture.create("Y", parent: parent)
            let z = try await fixture.create("Z", parent: parent)
            #expect(try await library.tagGraph().displayedChildren(of: parent) == [x, y, z]) // by name
            _ = try await library.moveTag(z, to: parent, at: 0)
            #expect(try await library.tagGraph().displayedChildren(of: parent) == [z, x, y])
            _ = try await library.moveTag(z, to: parent, at: 2)
            #expect(try await library.tagGraph().displayedChildren(of: parent) == [x, y, z])
            // Top level too.
            let other = try await fixture.create("Another")
            _ = try await library.moveTag(other, to: nil, at: 1)
            #expect(try await library.tagGraph().roots == [parent, other])
        }
    }

    @Test func readsAndPreservesTagsWithSeveralParents() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let animals = try await fixture.create("Animals")
            let pets = try await fixture.create("Pets")
            let dogs = try await fixture.create("Dogs", parent: animals)
            let puppy = try await fixture.create("Puppy", parent: dogs)
            // A second parent, as an older app could have written it.
            try await fixture.execute("INSERT INTO tag_edges VALUES (\(pets), \(dogs))")
            try await fixture.execute("INSERT INTO tag_closure VALUES (\(pets), \(dogs), 1), (\(pets), \(puppy), 2)")
            try await fixture.assign([puppy], to: [7])
            var graph = try await library.tagGraph()
            #expect(graph.primaryParent(of: dogs) == animals)
            #expect(graph.otherParents(of: dogs) == [pets])
            #expect(graph.displayedChildren(of: pets) == []) // shown once, under Animals
            #expect(graph.flattened().filter { $0.tag.id == dogs }.count == 1)
            #expect(try await fixture.filesWith(pets) == [7])
            // Changes elsewhere leave both links alone.
            _ = try await library.renameTag(dogs, to: "Hounds")
            _ = try await library.moveTag(puppy, to: nil)
            _ = try await library.moveTag(puppy, to: dogs)
            graph = try await library.tagGraph()
            #expect(Set(graph.parents[dogs] ?? []) == [animals, pets])
            // A move replaces only the link it moves from; the other parent stays.
            let zoo = try await fixture.create("Zoo")
            _ = try await library.moveTag(dogs, to: zoo, replacing: animals)
            graph = try await library.tagGraph()
            #expect(Set(graph.parents[dogs] ?? []) == [zoo, pets])
            #expect(try await fixture.closureIsExact())
            // To the top level: no parent at all.
            _ = try await library.moveTag(dogs, to: nil)
            #expect(try await library.tagGraph().parents[dogs] == nil)
            #expect(try await fixture.closureIsExact())
        }
    }

    // MARK: - Assignment

    @Test func assignsAndRemovesSeveralTagsOnSeveralFiles() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let a = try await fixture.create("A")
            let b = try await fixture.create("B")
            let change = try await library.assignTags([a, b], to: [1, 2, 3, 999])
            #expect(change.changedAssignments == 6) // 999 doesn't exist and is skipped
            #expect(try await library.tagCounts(forFiles: [1, 2, 3, 4]) == [a: 3, b: 3])
            let again = try await library.assignTags([a], to: [1, 2, 3, 4])
            #expect(again.changedAssignments == 1)
            let removal = try await library.removeTags([b], from: [2, 3])
            #expect(removal.changedAssignments == 2)
            #expect(try await library.tagCounts(forFiles: [1, 2, 3, 4]) == [a: 4, b: 1])
            await #expect(throws: TagError.notFound(42)) { try await library.assignTags([42], to: [1]) }
        }
    }

    @Test func reassigningKeepsTheOriginalDate() async throws {
        try await TagFixture.run { fixture in
            let a = try await fixture.create("A")
            try await fixture.execute("INSERT INTO file_tags VALUES (1, \(a), 1234)")
            try await fixture.assign([a], to: [1, 2])
            #expect(try await fixture.count("SELECT added_at FROM file_tags WHERE file_id = 1") == 1234)
        }
    }

    @Test func bulkAssignmentIsOneUndoableTransaction() async throws {
        try await TagFixture.run(files: 10_000) { fixture in
            let library = fixture.library
            let tag = try await fixture.create("Ten thousand")
            let before = try await fixture.tagTables()
            let ids = Array(Int64(1)...10_000)
            let change = try await library.assignTags([tag], to: ids)
            #expect(change.changedAssignments == 10_000)
            #expect(try await fixture.filesWith(tag).count == 10_000)
            try await library.restore(change.undo)
            #expect(try await fixture.tagTables() == before)
            try await library.restore(change.redo)
            #expect(try await fixture.count("SELECT COUNT(*) FROM file_tags") == 10_000)
            let removal = try await library.removeTags([tag], from: ids)
            #expect(removal.changedAssignments == 10_000)
            try await library.restore(removal.undo)
            #expect(try await fixture.count("SELECT COUNT(*) FROM file_tags") == 10_000)
        }
    }

    // MARK: - Deletion and undo

    @Test func deletingALeafTagRemovesOnlyItsAssignments() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let a = try await fixture.create("A")
            let b = try await fixture.create("B")
            try await fixture.assign([a, b], to: [1, 2])
            try await fixture.assign([a], to: [3])
            let impact = try await library.tagDeletionImpact(a)
            #expect(impact == TagDeletionImpact(name: "A", childNames: [], newParentName: nil, fileCount: 3, filesLeftUntagged: 1))
            let before = try await fixture.tagTables()
            let change = try await library.deleteTag(a)
            #expect(change.changedAssignments == 3)
            #expect(try await library.tagGraph()[a] == nil)
            #expect(try await library.tagCounts(forFiles: [1, 2, 3]) == [b: 2])
            try await library.restore(change.undo)
            #expect(try await fixture.tagTables() == before)
        }
    }

    @Test func deletingATagWithChildrenMovesThemUpWithTheirFiles() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let places = try await fixture.create("Places")
            let nature = try await fixture.create("Nature", parent: places)
            let mountains = try await fixture.create("Mountains", parent: nature)
            let forests = try await fixture.create("Forests", parent: nature)
            let pines = try await fixture.create("Pines", parent: forests)
            _ = try await library.setTagColor(nature, to: "green")
            _ = try await library.setTagAliases(nature, to: ["Outdoors"])
            _ = try await library.moveTag(forests, to: nature, at: 0)
            try await fixture.assign([nature], to: [1, 2, 3])
            try await fixture.assign([mountains], to: [3, 4])
            try await fixture.assign([pines], to: [5])
            let impact = try await library.tagDeletionImpact(nature)
            #expect(impact.childNames == ["Forests", "Mountains"])
            #expect(impact.newParentName == "Places")
            #expect(impact.fileCount == 3)
            #expect(impact.filesLeftUntagged == 2)

            let before = try await fixture.tagTables()
            let change = try await library.deleteTag(nature)
            let graph = try await library.tagGraph()
            #expect(graph[nature] == nil)
            #expect(Set(graph.displayedChildren(of: places)) == [mountains, forests])
            #expect(graph.path(to: pines) == [places, forests, pines])
            #expect(try await fixture.filesWith(mountains) == [3, 4])   // children keep their files
            #expect(try await fixture.filesWith(places) == [3, 4, 5])   // nothing re-tagged with Places
            #expect(try await fixture.count("SELECT COUNT(*) FROM file_tags WHERE tag_id = \(places)") == 0)
            #expect(try await fixture.closureIsExact())

            // Undo: every tag table is exactly as it was (ids, names, colour, alias, links, dates).
            try await library.restore(change.undo)
            #expect(try await fixture.tagTables() == before)
            #expect(try await fixture.closureIsExact())
            // Redo, then undo again.
            try await library.restore(change.redo)
            #expect(try await library.tagGraph()[nature] == nil)
            try await library.restore(change.undo)
            #expect(try await fixture.tagTables() == before)
        }
    }

    @Test func deletingATopLevelTagMakesItsChildrenTopLevel() async throws {
        try await TagFixture.run { fixture in
            let top = try await fixture.create("Top")
            let child = try await fixture.create("Child", parent: top)
            _ = try await fixture.library.deleteTag(top)
            let graph = try await fixture.library.tagGraph()
            #expect(graph.roots == [child])
            #expect(try await fixture.closureIsExact())
        }
    }

    @Test func undoOfDeletionRestoresTheIdAndNoNewTagTakesIt() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            _ = try await fixture.create("First")
            let last = try await fixture.create("Last")
            try await fixture.assign([last], to: [1])
            let before = try await fixture.tagTables()
            let deletion = try await library.deleteTag(last)
            // SQLite alone would give the next new tag the deleted tag's id (no AUTOINCREMENT); the
            // high-water mark (S7) gives it a fresh one, so saved searches never reach the wrong tag.
            let newcomer = try await fixture.create("Newcomer")
            #expect(newcomer == last + 1)
            // Undo in stack order: the creation, then the deletion.
            let creation = TagChange(undo: TagRestorePoint(tagIDs: [newcomer], structureIDs: [newcomer]),
                                     redo: TagRestorePoint(), tagID: newcomer, changedAssignments: 0)
            try await library.restore(creation.undo)
            try await library.restore(deletion.undo)
            #expect(try await fixture.tagTables() == before)
        }
    }

    @Test func deletingRepointsDisambiguatedTagsOrRefuses() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let science = try await fixture.create("Science")
            let planets = try await fixture.create("Planets", parent: science)
            let elements = try await fixture.create("Elements", parent: science)
            let mercuryPlanet = try await library.createTag(named: "Mercury", parent: planets, disambiguatedBy: planets).tagID!
            let mercuryElement = try await library.createTag(named: "Mercury", parent: elements, disambiguatedBy: elements).tagID!
            _ = try await library.createTag(named: "Venus", parent: planets, disambiguatedBy: planets)
            // Deleting Planets would put "Mercury" and "Venus" in Science's namespace: fine.
            let before = try await fixture.tagTables()
            let change = try await library.deleteTag(planets)
            #expect(try await library.tagGraph()[mercuryPlanet]?.disambiguationParentID == science)
            try await library.restore(change.undo)
            #expect(try await fixture.tagTables() == before)
            // Elements's Mercury next to Planets's Mercury in Science: refused, nothing changed.
            _ = try await library.deleteTag(planets)
            await #expect(throws: TagError.disambiguationConflict(name: "Mercury")) { try await library.deleteTag(elements) }
            #expect(try await library.tagGraph()[mercuryElement]?.disambiguationParentID == elements)
        }
    }

    @Test func aFailedDeletionRollsBackCompletely() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let parent = try await fixture.create("Parent")
            let doomed = try await fixture.create("Doomed", parent: parent)
            _ = try await fixture.create("Child", parent: doomed)
            try await fixture.assign([doomed], to: [1, 2, 3])
            let before = try await fixture.tagTables()
            struct Failure: Error {}
            await #expect(throws: Failure.self) {
                try await library.deleteTag(doomed, beforeCommit: { _ in throw Failure() })
            }
            #expect(try await fixture.tagTables() == before)
        }
    }

    @Test func everyChangeHasAnExactUndoAndRedo() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let a = try await fixture.create("A")
            let b = try await fixture.create("B", parent: a)
            let c = try await fixture.create("C")
            try await fixture.assign([b], to: [1, 2])
            let changes: [@Sendable () async throws -> TagChange] = [
                { try await library.createTag(named: "D", parent: b, color: "red") },
                { try await library.renameTag(a, to: "Alpha") },
                { try await library.setTagColor(c, to: "teal") },
                { try await library.setTagAliases(a, to: ["First", "Initial"]) },
                { try await library.moveTag(b, to: c) },
                { try await library.moveTag(c, to: nil, at: 0) },
                { try await library.assignTags([a, c], to: [3, 4, 5]) },
                { try await library.removeTags([b], from: [1]) },
                { try await library.mergeTag(c, into: a) },
                { try await library.deleteTag(a) },
            ]
            for make in changes {
                let before = try await fixture.tagTables()
                let change = try await make()
                let after = try await fixture.tagTables()
                #expect(before != after)
                try await library.restore(change.undo)
                #expect(try await fixture.tagTables() == before)
                try await library.restore(change.redo)
                #expect(try await fixture.tagTables() == after)
                #expect(try await fixture.closureIsExact())
            }
        }
    }

    @Test func mergeMovesFilesChildrenAndKeepsDates() async throws {
        try await TagFixture.run { fixture in
            let library = fixture.library
            let beach = try await fixture.create("Beach")
            let seaside = try await fixture.create("Seaside")
            let waves = try await fixture.create("Waves", parent: seaside)
            try await fixture.execute("INSERT INTO file_tags VALUES (1, \(seaside), 111), (2, \(seaside), 222), (2, \(beach), 5)")
            let change = try await library.mergeTag(seaside, into: beach)
            #expect(change.changedAssignments == 1)
            #expect(try await fixture.count("SELECT added_at FROM file_tags WHERE file_id = 1 AND tag_id = \(beach)") == 111)
            #expect(try await fixture.count("SELECT added_at FROM file_tags WHERE file_id = 2 AND tag_id = \(beach)") == 5)
            let graph = try await library.tagGraph()
            #expect(graph.parents[waves] == [beach])
            #expect(graph[beach]?.aliases == ["Seaside"])
            #expect(try await fixture.closureIsExact())
        }
    }

    // MARK: - Concurrency and scale

    @Test func concurrentChangesAreSerialisedAndAllApply() async throws {
        try await TagFixture.run(files: 500) { fixture in
            let library = fixture.library
            let tags = try await withThrowingTaskGroup(of: Int64.self) { group in
                for index in 0..<20 {
                    group.addTask { try #require(try await library.createTag(named: "Tag \(index)").tagID) }
                }
                return try await group.reduce(into: [Int64]()) { $0.append($1) }
            }
            #expect(Set(tags).count == 20)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, tag) in tags.enumerated() {
                    group.addTask {
                        _ = try await library.assignTags([tag], to: Array(Int64(index * 25 + 1)...Int64(index * 25 + 25)))
                    }
                    group.addTask { _ = try await library.assignTags([tags[0]], to: [Int64(index + 1)]) }
                }
                try await group.waitForAll()
            }
            #expect(try await fixture.count("SELECT COUNT(DISTINCT file_id) FROM file_tags") == 500)
            // The same name created twice at once: exactly one wins.
            let results = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<8 { group.addTask { (try? await library.createTag(named: "Race")) != nil } }
                return await group.reduce(into: [Bool]()) { $0.append($1) }
            }
            #expect(results.filter { $0 }.count == 1)
            #expect(try await fixture.closureIsExact())
        }
    }

    @Test func manyAssignmentsAndALargeTree() async throws {
        try await TagFixture.run(files: 50_000) { fixture in
            let library = fixture.library
            // 1 000 tags: 10 roots × 10 children × 9 grandchildren (+ the roots' 100 children).
            var leaves: [Int64] = []
            var roots: [Int64] = []
            for r in 0..<10 {
                let root = try await fixture.create("Root \(r)")
                roots.append(root)
                for c in 0..<10 {
                    let child = try await fixture.create("Child \(r)-\(c)", parent: root)
                    for g in 0..<8 { leaves.append(try await fixture.create("Leaf \(r)-\(c)-\(g)", parent: child)) }
                }
            }
            #expect(try await library.tagGraph().count == 10 + 100 + 800)
            // Every file gets 3 leaf tags: 150 000 assignments, a tag at a time over all files.
            for (index, leaf) in leaves.prefix(3).enumerated() {
                let files = Array(stride(from: Int64(index + 1), through: 50_000, by: 1))
                _ = try await library.assignTags([leaf], to: files)
            }
            #expect(try await fixture.count("SELECT COUNT(*) FROM file_tags") >= 149_990)
            #expect(try await fixture.filesWith(roots[0]).count == 50_000)
            let change = try await library.deleteTag(roots[0])
            try await library.restore(change.undo)
            #expect(try await fixture.filesWith(roots[0]).count == 50_000)
            #expect(try await fixture.closureIsExact())
        }
    }
}

/// The legacy app reads tags through `tag_closure` and `file_tags`: changes made here must keep both
/// as it expects them.
struct TagLegacyCompatibilityTests {
    @Test func readsTheLegacyFixtureTagsAndKeepsItsClosureExactAfterChanges() async throws {
        try await LegacyCompatibilityTests().withFixtureCopy { data in
            let registry = try LibraryRegistry(dataDirectory: data)
            let library = try registry.openLibrary(id: LegacyCompatibilityTests.photosID)
            let graph = try await library.tagGraph()
            let holiday = try #require(graph.tags.values.first { $0.name == "Holiday" })
            let beach = try #require(graph.tags.values.first { $0.name == "Beach" })
            #expect(graph.parents[beach.id] == [holiday.id])
            let holidayFiles = try await library.resultSet(for: ResultQuery(source: .tag(holiday.id), sort: .name))
            let beachFiles = try await library.resultSet(for: ResultQuery(source: .tag(beach.id), sort: .name))
            #expect(Set(beachFiles.ids).isSubset(of: Set(holidayFiles.ids)))
            #expect(holidayFiles.count > 0)

            // What the legacy app asks (library.rs): files of a tag through the closure.
            func legacyFiles(_ tag: Int64) async throws -> Set<Int64> {
                try await library.database.read { db in
                    try Set(Int64.fetchAll(db, sql: """
                        SELECT DISTINCT ft.file_id FROM file_tags ft JOIN tag_closure c ON c.descendant_id = ft.tag_id
                        WHERE c.ancestor_id = ?
                        """, arguments: [tag]))
                }
            }
            #expect(try await legacyFiles(holiday.id) == Set(holidayFiles.ids))

            let sunset = try #require(try await library.createTag(named: "Sunset", parent: beach.id).tagID)
            _ = try await library.assignTags([sunset], to: [holidayFiles.ids[0]])
            _ = try await library.moveTag(sunset, to: holiday.id)
            #expect(try await legacyFiles(holiday.id) == Set(try await library.resultSet(for: ResultQuery(source: .tag(holiday.id), sort: .name)).ids))
            let deletion = try await library.deleteTag(beach.id)
            try await library.restore(deletion.undo)
            #expect(try await legacyFiles(holiday.id) == Set(holidayFiles.ids))
        }
    }
}
