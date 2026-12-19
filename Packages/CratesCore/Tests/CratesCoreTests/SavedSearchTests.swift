import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Saved searches (S7.3): stored criteria, identity of tags and folders, never widening, location
/// states, relative dates, Save and Undo, and the id high-water marks for tags and roots.
///
/// Uses `SearchFixture` (see SearchTests). Files f1–f5 are moved into "Trips/Paris", f6–f10 into
/// "Trips/Rome"; the rest stay at the root of "Photos".
struct SavedSearchTests {
    static func placeFiles(_ s: SearchFixture) async throws {
        try await s.fixture.execute("""
            UPDATE files SET rel_path = 'Trips/Paris/' || name WHERE id BETWEEN 1 AND 5;
            UPDATE files SET rel_path = 'Trips/Rome/' || name WHERE id BETWEEN 6 AND 10;
            """)
    }

    /// Saves a search and reads it back as the app will.
    func roundTrip(_ s: SearchFixture, _ search: LibrarySearch, name: String = "Saved") async throws -> (Int64, LibrarySearch) {
        let id = try #require(try await s.library.createSavedSearch(named: name, search: search).collectionID)
        return (id, try await s.library.savedSearch(id).resolved.search)
    }

    // MARK: - Round trip

    @Test func aSavedSearchReadsBackAsTheSameSearch() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            var search = LibrarySearch(includedTags: [s.animals, s.places], tagMatch: .any, excludedTags: [s.archived],
                                       kinds: [.image], location: FolderLocation(rootID: 1, path: "Trips"))
            search.dateRange = LibrarySearch.DateRange(field: .modified, start: Date(unixMilliseconds: 2), end: Date(unixMilliseconds: 9))
            let (id, read) = try await roundTrip(s, search)
            #expect(read.includedTags == search.includedTags)
            #expect(read.excludedTags == search.excludedTags)
            #expect(read.tagMatch == .any)
            #expect(read.kinds == [.image])
            #expect(read.location == search.location)
            #expect(read.dateRange == search.dateRange)
            #expect(read.strictTags)
            #expect(read.missing.isEmpty)
            #expect(try await s.find(read) == s.find(search))
            #expect(try await s.find(read) == [2, 3, 4, 5, 6, 7])

            // Stored as versioned JSON naming tags by identity, with anchors for the folder.
            let stored = try #require(try await s.library.collections().first { $0.id == id }?.query)
            let query = try SavedSearchQuery.decode(stored).get()
            #expect(query.version == 1)
            #expect(query.includedTags.map(\.name) == ["Animals", "Places"])
            #expect(query.location?.anchors.count == 10)
            #expect(query.location?.anchors.first == SavedSearchQuery.Anchor(file: 1, path: "Paris/f1.jpg"))
            #expect(query.location?.root.volume == "vol")
        }
    }

    @Test func descriptionAndSortAreStored() async throws {
        try await SearchFixture.run { s in
            let id = try #require(try await s.library.createSavedSearch(
                named: "Cats", search: LibrarySearch(includedTags: [s.cat]), description: "  Every cat  ",
                sort: ResultSort(.name, ascending: true)).collectionID)
            let (collection, resolved) = try await s.library.savedSearch(id)
            #expect(resolved.description == "  Every cat  ")
            #expect(collection.sort == ResultSort(.name, ascending: true))
            #expect(collection.kind == .savedSearch)
            // A blank description isn't stored.
            _ = try await s.library.updateSavedSearch(id, search: resolved.search, description: "  \n", sort: nil)
            #expect(try await s.library.savedSearch(id).resolved.description == nil)
            #expect(try await s.library.savedSearch(id).collection.sort == nil)
        }
    }

    // MARK: - Missing tags never widen

    @Test func aMissingIncludedTagInAnAllSearchMatchesNothing() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat, s.archived]))
            _ = try await s.library.deleteTag(s.archived)
            let read = try await s.library.savedSearch(id).resolved.search
            #expect(read.includedTags == [s.cat])
            #expect(read.missing.includedTags.map(\.name) == ["Archived"])
            #expect(try await s.find(read) == [])
            // The S6 window search is unchanged: a deleted tag is left out.
            #expect(try await s.find(LibrarySearch(includedTags: [s.cat, s.archived])) == [1, 2, 5, 6, 9, 10])
        }
    }

    @Test func inAnAnySearchAMissingTagContributesNothing() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.dog, s.paris], tagMatch: .any))
            _ = try await s.library.deleteTag(s.paris)
            let read = try await s.library.savedSearch(id).resolved.search
            #expect(try await s.find(read) == [3, 6])
        }
    }

    @Test func anAnySearchWithEveryIncludedTagMissingMatchesNothing() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.dog, s.paris], tagMatch: .any, kinds: [.image]))
            _ = try await s.library.deleteTag(s.paris)
            _ = try await s.library.deleteTag(s.dog)
            let read = try await s.library.savedSearch(id).resolved.search
            #expect(read.includedTags.isEmpty)
            #expect(!read.isEmpty)
            #expect(try await s.find(read) == [])
        }
    }

    @Test func aMissingExcludedTagIsIgnored() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat], excludedTags: [s.archived]))
            _ = try await s.library.deleteTag(s.archived)
            let read = try await s.library.savedSearch(id).resolved.search
            #expect(read.missing.excludedTags.map(\.name) == ["Archived"])
            #expect(try await s.find(read) == [1, 2, 5, 6, 9, 10])
            // An exclusion alone, missing, leaves every file.
            let (other, _) = try await roundTrip(s, LibrarySearch(excludedTags: [s.places]), name: "Not places")
            _ = try await s.library.deleteTag(s.places)
            #expect(try await s.find(try await s.library.savedSearch(other).resolved.search) == SearchFixture.everyFile)
        }
    }

    @Test func aTagDeletedWhileTheSearchIsOpenNeverWidensIt() async throws {
        try await SearchFixture.run { s in
            // The window holds the resolved search; a tag is deleted before it runs again.
            let (_, read) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat, s.archived]))
            _ = try await s.library.deleteTag(s.archived)
            #expect(try await s.find(read) == [])
            var any = read
            any.tagMatch = .any
            #expect(try await s.find(any) == [1, 2, 5, 6, 9, 10])
            _ = try await s.library.deleteTag(s.cat)
            #expect(try await s.find(any) == [])
        }
    }

    @Test func undoingTheTagDeletionBringsTheTagBack() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.archived]))
            let deletion = try await s.library.deleteTag(s.archived)
            #expect(try await s.find(try await s.library.savedSearch(id).resolved.search) == [])
            try await s.library.restore(deletion.undo)
            let read = try await s.library.savedSearch(id).resolved.search
            #expect(read.missing.isEmpty)
            #expect(try await s.find(read) == [8, 9, 10])
        }
    }

    @Test func aRenameKeepsTheTagButAReusedIdDoesNot() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.paris]))
            _ = try await s.library.renameTag(s.paris, to: "Paris, France")
            #expect(try await s.find(try await s.library.savedSearch(id).resolved.search) == [5, 7, 10])

            // Another tool deletes the tag and gives its id to a new one (Crates itself never does).
            try await s.fixture.execute("""
                DELETE FROM tags WHERE id = \(s.paris);
                INSERT INTO tags (id, name, created_at) VALUES (\(s.paris), 'Impostor', 999999999999);
                INSERT INTO tag_closure (ancestor_id, descendant_id, depth) VALUES (\(s.paris), \(s.paris), 0);
                INSERT INTO file_tags (file_id, tag_id, added_at) VALUES (1, \(s.paris), 0);
                """)
            let read = try await s.library.savedSearch(id).resolved.search
            #expect(read.includedTags.isEmpty)
            #expect(read.missing.includedTags.map(\.name) == ["Paris"])
            #expect(try await s.find(read) == [])
        }
    }

    @Test func savingKeepsMissingTagsAndRemovingThemIsExplicit() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat, s.archived]))
            _ = try await s.library.deleteTag(s.archived)
            var read = try await s.library.savedSearch(id).resolved.search
            // An unrelated edit, saved: the missing tag stays, so the search still matches nothing.
            read.kinds = [.image]
            _ = try await s.library.updateSavedSearch(id, search: read, description: nil, sort: nil)
            read = try await s.library.savedSearch(id).resolved.search
            #expect(read.missing.includedTags.map(\.name) == ["Archived"])
            #expect(try await s.find(read) == [])

            // Removing missing tags is the person's choice, and then it widens.
            read.removeMissingTags()
            _ = try await s.library.updateSavedSearch(id, search: read, description: nil, sort: nil)
            read = try await s.library.savedSearch(id).resolved.search
            #expect(read.missing.isEmpty)
            #expect(try await s.find(read) == [1, 2, 5, 6, 9, 10])
        }
    }

    @Test func savingATagDeletedDuringTheSessionKeepsItMissing() async throws {
        try await SearchFixture.run { s in
            let (id, read) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat]))
            var edited = read
            let temporary = try await s.fixture.create("Temporary")
            edited.include(temporary)
            _ = try await s.library.deleteTag(temporary)
            _ = try await s.library.updateSavedSearch(id, search: edited, description: nil, sort: nil)
            let saved = try await s.library.savedSearch(id).resolved.search
            #expect(saved.missing.includedTags.count == 1)
            #expect(try await s.find(saved) == [])
        }
    }

    // MARK: - Folders

    func state(_ s: SearchFixture, _ id: Int64) async throws -> SavedSearchQuery.LocationState? {
        let search = try await s.library.savedSearch(id).resolved.search
        if let folder = search.location { return .found(folder) }
        return search.missing.location?.state
    }

    @Test func aFolderStillThereIsFound() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            let paris = FolderLocation(rootID: 1, path: "Trips/Paris")
            let (id, _) = try await roundTrip(s, LibrarySearch(location: paris))
            // One anchor left is enough.
            try await s.fixture.execute("UPDATE files SET rel_path = 'Elsewhere/' || name WHERE id BETWEEN 1 AND 4")
            #expect(try await state(s, id) == .found(paris))
            #expect(try await s.find(try await s.library.savedSearch(id).resolved.search) == [5])
        }
    }

    @Test func aRenamedFolderIsFoundButNeedsAnExplicitUpdate() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            let paris = FolderLocation(rootID: 1, path: "Trips/Paris")
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat], location: paris))
            // The folder is renamed: its files keep their ids (S2) under the new path.
            try await s.fixture.execute("UPDATE files SET rel_path = replace(rel_path, 'Trips/Paris/', 'Trips/Paris 2024/') WHERE id BETWEEN 1 AND 5")
            let moved = FolderLocation(rootID: 1, path: "Trips/Paris 2024")
            #expect(try await state(s, id) == .moved(from: paris, to: moved))
            var read = try await s.library.savedSearch(id).resolved.search
            #expect(try await s.find(read) == [])

            read.setLocation(moved)
            #expect(try await s.find(read) == [1, 2, 5])
            _ = try await s.library.updateSavedSearch(id, search: read, description: nil, sort: nil)
            #expect(try await state(s, id) == .found(moved))
        }
    }

    @Test func aFolderNowHoldingOtherFilesIsReplaced() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            let paris = FolderLocation(rootID: 1, path: "Trips/Paris")
            let (id, _) = try await roundTrip(s, LibrarySearch(location: paris))
            // Its files are scattered, and other files now have its path.
            try await s.fixture.execute("""
                UPDATE files SET rel_path = 'A/' || name WHERE id IN (1, 2);
                UPDATE files SET rel_path = 'B/' || name WHERE id IN (3, 4, 5);
                UPDATE files SET rel_path = 'Trips/Paris/' || name WHERE id IN (11, 12);
                """)
            #expect(try await state(s, id) == .replaced(paris))
            #expect(try await s.find(try await s.library.savedSearch(id).resolved.search) == [])
        }
    }

    @Test func aFolderWithNothingLeftIsNotFound() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            let paris = FolderLocation(rootID: 1, path: "Trips/Paris")
            let (id, _) = try await roundTrip(s, LibrarySearch(location: paris))
            // Deleted on disk: the files stay in the library, marked missing.
            try await s.fixture.execute("UPDATE files SET status = 'missing' WHERE id BETWEEN 1 AND 5")
            #expect(try await state(s, id) == .notFound(paris))
            #expect(try await s.find(try await s.library.savedSearch(id).resolved.search) == [])
        }
    }

    @Test func aRemovedOrReplacedRootIsMissing() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            let (folder, _) = try await roundTrip(s, LibrarySearch(location: FolderLocation(rootID: 1, path: "Trips")), name: "Trips")
            let (whole, _) = try await roundTrip(s, LibrarySearch(location: FolderLocation(rootID: 1)), name: "Photos")
            #expect(try await state(s, whole) == .found(FolderLocation(rootID: 1)))
            // The same id, but added at another time: another folder.
            try await s.fixture.execute("UPDATE roots SET added_at = 5 WHERE id = 1")
            #expect(try await state(s, folder) == .rootMissing)
            #expect(try await state(s, whole) == .rootMissing)
            #expect(try await s.find(try await s.library.savedSearch(whole).resolved.search) == [])
            try await s.fixture.execute("UPDATE roots SET added_at = 0 WHERE id = 1")
            #expect(try await state(s, whole) == .found(FolderLocation(rootID: 1)))
            try await s.fixture.execute("DELETE FROM roots WHERE id = 1")
            #expect(try await state(s, whole) == .rootMissing)
        }
    }

    @Test func savingKeepsAnUnresolvedFolder() async throws {
        try await SearchFixture.run { s in
            try await Self.placeFiles(s)
            let (id, _) = try await roundTrip(s, LibrarySearch(location: FolderLocation(rootID: 1, path: "Trips/Rome")))
            try await s.fixture.execute("UPDATE files SET status = 'missing' WHERE id BETWEEN 6 AND 10")
            var read = try await s.library.savedSearch(id).resolved.search
            read.kinds = [.image]
            _ = try await s.library.updateSavedSearch(id, search: read, description: nil, sort: nil)
            // The files come back: the stored folder (with its anchors) was kept, so it is found again.
            try await s.fixture.execute("UPDATE files SET status = 'ok' WHERE id BETWEEN 6 AND 10")
            #expect(try await state(s, id) == .found(FolderLocation(rootID: 1, path: "Trips/Rome")))
        }
    }

    // MARK: - Dates

    @Test func datePresetsStayRelative() async throws {
        try await SearchFixture.run { s in
            let now = Date.now
            let day: Int64 = 86_400_000
            try await s.fixture.execute("""
                UPDATE files SET mtime = \(now.unixMilliseconds) WHERE id = 1;
                UPDATE files SET mtime = \(now.unixMilliseconds - 3 * day) WHERE id = 2;
                UPDATE files SET mtime = \(now.unixMilliseconds - 20 * day) WHERE id = 3;
                """)
            let search = LibrarySearch(dateRange: LibrarySearch.DateRange(field: .modified, preset: .last7Days))
            let (id, read) = try await roundTrip(s, search)
            #expect(read.dateRange?.preset == .last7Days)
            #expect(try await s.find(read) == [1, 2])
            let stored = try #require(try await s.library.collections().first { $0.id == id }?.query)
            let date = try #require(try SavedSearchQuery.decode(stored).get().date)
            #expect(date.preset == .last7Days && date.start == nil && date.end == nil)

            // Worked out from the day it runs.
            let calendar = Calendar(identifier: .gregorian)
            let monday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 15))!
            let friday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 9))!
            let range = try #require(read.dateRange)
            #expect(range.bounds(now: monday, calendar: calendar).start == calendar.date(from: DateComponents(year: 2026, month: 12, day: 8)))
            #expect(range.bounds(now: friday, calendar: calendar).start == calendar.date(from: DateComponents(year: 2026, month: 12, day: 12)))
        }
    }

    @Test func presetsAtMidnightAcrossDaylightSavingAndTheTurnOfTheYear() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }
        typealias Preset = LibrarySearch.DatePreset
        // At midnight exactly, Today starts then.
        #expect(Preset.today.start(now: day(2026, 3, 29), calendar: calendar) == day(2026, 3, 29))
        // Clocks go forward on 29 March 2026: seven calendar days back is still local midnight.
        #expect(Preset.last7Days.start(now: day(2026, 3, 30, hour: 10), calendar: calendar) == day(2026, 3, 24))
        #expect(Preset.last30Days.start(now: day(2026, 3, 30, hour: 10), calendar: calendar) == day(2026, 3, 1))
        // And back on 25 October.
        #expect(Preset.last7Days.start(now: day(2026, 10, 26, hour: 1), calendar: calendar) == day(2026, 10, 20))
        // Across the turn of the year.
        #expect(Preset.thisYear.start(now: day(2027, 1, 2, hour: 9), calendar: calendar) == day(2027, 1, 1))
        #expect(Preset.last7Days.start(now: day(2027, 1, 2, hour: 9), calendar: calendar) == day(2026, 12, 27))
        #expect(Preset.last12Months.start(now: day(2027, 1, 2, hour: 9), calendar: calendar) == day(2026, 1, 2))
        #expect(Preset.thisYear.start(now: day(2026, 12, 31, hour: 23), calendar: calendar) == day(2026, 1, 1))
    }

    // MARK: - Stored format

    @Test func criteriaFromANewerVersionMatchNothing() async throws {
        try await SearchFixture.run { s in
            let change = try await s.library.createCollection(named: "Future", kind: .savedSearch, query: #"{"version": 2, "anything": true}"#)
            let id = try #require(change.collectionID)
            let resolved = try await s.library.savedSearch(id).resolved
            #expect(resolved.problem == .newerVersion(2))
            #expect(try await s.find(resolved.search) == [])
            let broken = try #require(try await s.library.createCollection(named: "Broken", kind: .savedSearch, query: "{not json").collectionID)
            #expect(try await s.library.savedSearch(broken).resolved.problem == .unreadable)
        }
    }

    @Test func savedSearchesHaveNoFilesAndAreSeparateFromCollections() async throws {
        try await SearchFixture.run { s in
            let (id, _) = try await roundTrip(s, LibrarySearch(includedTags: [s.cat]), name: "Mixed")
            // A collection may share the name: the names are unique per kind.
            _ = try await s.library.createCollection(named: "mixed")
            await #expect(throws: CollectionError.self) { try await s.library.createSavedSearch(named: "MIXED", search: LibrarySearch()) }
            await #expect(throws: CollectionError.self) { try await s.library.addFiles([1], to: id) }
            #expect(try await s.library.collectionCounts(forFiles: [1]).isEmpty)
        }
    }

    // MARK: - Save, duplicate and Undo

    @Test func saveDuplicateAndDeleteUndoExactly() async throws {
        try await SearchFixture.run { s in
            let lib = s.library
            let empty = try await CollectionTests.dump(lib)
            let created = try await lib.createSavedSearch(named: "Cats", search: LibrarySearch(includedTags: [s.cat]))
            let id = try #require(created.collectionID)
            let afterCreate = try await CollectionTests.dump(lib)
            try await CollectionTests.checkUndoRedo(lib, created, before: empty, after: afterCreate)

            let saved = try await lib.updateSavedSearch(id, search: LibrarySearch(includedTags: [s.cat], excludedTags: [s.archived]),
                                                        description: "No archive", sort: ResultSort(.name, ascending: true))
            try await CollectionTests.checkUndoRedo(lib, saved, before: afterCreate, after: try await CollectionTests.dump(lib))
            #expect(try await s.find(try await lib.savedSearch(id).resolved.search) == [1, 2, 5, 6])

            let beforeCopy = try await CollectionTests.dump(lib)
            #expect(try await lib.copyName(for: id) == "Cats copy")
            let copied = try await lib.duplicateSavedSearch(id, named: "Cats copy")
            let copy = try #require(copied.collectionID)
            #expect(try await lib.copyName(for: id) == "Cats copy 2")
            #expect(try await lib.savedSearch(copy).collection.query == lib.savedSearch(id).collection.query)
            try await CollectionTests.checkUndoRedo(lib, copied, before: beforeCopy, after: try await CollectionTests.dump(lib))

            let beforeDelete = try await CollectionTests.dump(lib)
            let deleted = try await lib.deleteCollection(id)
            try await CollectionTests.checkUndoRedo(lib, deleted, before: beforeDelete, after: try await CollectionTests.dump(lib))
        }
    }

    // MARK: - Id high-water marks for tags and roots

    static func tagMark(_ library: Library) async throws -> Int64? {
        try await library.database.read { try IDHighWater.stored(.tags, $0) }
    }

    @Test func tagIdsAreNeverReusedEvenAfterUndo() async throws {
        try await TagFixture.run { f in
            let a = try await f.create("A")
            let created = try await f.library.createTag(named: "B")
            let b = try #require(created.tagID)
            #expect(b == a + 1)
            #expect(try await Self.tagMark(f.library) == b + 1)
            // Undo the creation: the mark stays; Redo puts B back with its id.
            try await f.library.restore(created.undo)
            #expect(try await Self.tagMark(f.library) == b + 1)
            let c = try await f.create("C")
            #expect(c == b + 1)
            try await f.library.restore(created.redo)
            #expect(try await f.count("SELECT COUNT(*) FROM tags WHERE id = \(b) AND name = 'B'") == 1)
            #expect(try await Self.tagMark(f.library) == c + 1)
            // Deleting the newest tag doesn't free its id either.
            _ = try await f.library.deleteTag(c)
            #expect(try await f.create("D") == c + 1)
        }
    }

    @Test func savingCoversIdsMadeByOtherTools() async throws {
        try await SearchFixture.run { s in
            // Ids written before marks existed (or by another tool): saving a search starts the marks
            // above them, so deleting the newest tag can't free its id for the next.
            try await s.fixture.execute("DELETE FROM meta WHERE key LIKE 'crates.next_%'; INSERT INTO tags (id, name, created_at) VALUES (500, 'Old', 1)")
            _ = try await s.library.createSavedSearch(named: "Old", search: LibrarySearch(includedTags: [500]))
            #expect(try await Self.tagMark(s.library) == 501)
            #expect(try await s.library.database.read { try IDHighWater.stored(.roots, $0) } == 2)
            try await s.fixture.execute("DELETE FROM tags WHERE id = 500")
            #expect(try await s.fixture.create("New") == 501)
        }
    }

    @Test func rootIdsAreNeverReused() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder.appending(path: "data"))
            let library = try registry.openLibrary(id: try registry.createLibrary(named: "Roots").id)
            for name in ["One", "Two", "Three"] {
                try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
            }
            let one = try await library.addRoot(at: folder.appending(path: "One"))
            let two = try await library.addRoot(at: folder.appending(path: "Two"))
            #expect(two.id == one.id + 1)
            try await library.database.write { db in try db.execute(sql: "DELETE FROM roots WHERE id = ?", arguments: [two.id]) }
            let three = try await library.addRoot(at: folder.appending(path: "Three"))
            #expect(three.id == two.id + 1)
        }
    }
}
