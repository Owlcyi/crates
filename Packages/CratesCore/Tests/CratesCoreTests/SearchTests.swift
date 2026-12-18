import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Tag search (S6): AND / OR / NOT through the hierarchy, combined with kind, location and dates.
///
/// The fixture's tree and files (ids 1–20, added and modified at time i, all images in root 1):
///
///     Animals ⊃ Cat ⊃ Kitten        f1 Cat           f6 Kitten, Dog       f11–f20 untagged
///     Animals ⊃ Dog                 f2 Kitten        f7 Paris
///     Places ⊃ Paris                f3 Dog           f8 Places, Archived
///     Archived                      f4 Animals       f9 Cat, Archived
///                                   f5 Cat, Paris    f10 Kitten, Paris, Archived
struct SearchFixture {
    let fixture: TagFixture
    let animals, cat, kitten, dog, places, paris, archived: Int64
    var library: Library { fixture.library }

    static func run(_ body: (SearchFixture) async throws -> Void) async throws {
        try await TagFixture.run(files: 20) { fixture in
            let animals = try await fixture.create("Animals")
            let cat = try await fixture.create("Cat", parent: animals)
            let kitten = try await fixture.create("Kitten", parent: cat)
            let dog = try await fixture.create("Dog", parent: animals)
            let places = try await fixture.create("Places")
            let paris = try await fixture.create("Paris", parent: places)
            let archived = try await fixture.create("Archived")
            let assignments: [(Int64, [Int64])] = [
                (cat, [1, 5, 9]), (kitten, [2, 6, 10]), (dog, [3, 6]), (animals, [4]),
                (paris, [5, 7, 10]), (places, [8]), (archived, [8, 9, 10]),
            ]
            for (tag, files) in assignments { try await fixture.assign([tag], to: files) }
            try await body(SearchFixture(fixture: fixture, animals: animals, cat: cat, kitten: kitten, dog: dog,
                                         places: places, paris: paris, archived: archived))
        }
    }

    /// The ids a search finds, in date-added order (= id order here).
    func find(_ search: LibrarySearch, sort: ResultSort = ResultSort(.dateAdded, ascending: true),
              name: String = "") async throws -> [Int64] {
        try await library.resultSet(for: ResultQuery(source: .search(search), sort: sort, nameFilter: name)).ids
    }

    static let everyFile = Array(Int64(1)...20)
}

struct SearchTests {
    // MARK: - Single tags and descendants

    @Test func aParentFindsItsDescendantsFilesOnce() async throws {
        try await SearchFixture.run { s in
            let found = try await s.find(LibrarySearch(includedTags: [s.animals]))
            #expect(found == [1, 2, 3, 4, 5, 6, 9, 10])
            // f6 has two tags below Animals (Kitten and Dog) and is listed once.
            #expect(found.count == Set(found).count)
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat])); #expect(found == [1, 2, 5, 6, 9, 10]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.kitten])); #expect(found == [2, 6, 10]) }
            // The same files as the tag's own place (S5).
            let place = try await s.library.resultSet(for: ResultQuery(source: .tag(s.animals), sort: ResultSort(.dateAdded, ascending: true)))
            #expect(place.ids == found)
        }
    }

    // MARK: - AND

    @Test func allNeedsEveryTermIncludingThroughDescendants() async throws {
        try await SearchFixture.run { s in
            // Two parents: a file needs something under each.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals, s.places])); #expect(found == [5, 10]) }
            // Two siblings: only f6 has tags under both Cat (via Kitten) and Dog.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat, s.dog])); #expect(found == [6]) }
            // Three terms.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals, s.places, s.archived])); #expect(found == [10]) }
            // AND is the default.
            #expect(LibrarySearch(includedTags: [s.cat, s.dog]).tagMatch == .all)
        }
    }

    @Test func aParentWithItsOwnChildNarrowsToTheChild() async throws {
        try await SearchFixture.run { s in
            // Every file under Cat is also under Animals, so "Animals AND Cat" is Cat.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals, s.cat])); #expect(found == [1, 2, 5, 6, 9, 10]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat, s.kitten, s.animals])); #expect(found == [2, 6, 10]) }
            // The same tag twice counts once.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.kitten, s.kitten])); #expect(found == [2, 6, 10]) }
        }
    }

    // MARK: - OR

    @Test func anyNeedsOneTermAndListsEachFileOnce() async throws {
        try await SearchFixture.run { s in
            do { let found = try await s.find(LibrarySearch(includedTags: [s.dog, s.paris], tagMatch: .any)); #expect(found == [3, 5, 6, 7, 10]) }
            let parents = try await s.find(LibrarySearch(includedTags: [s.animals, s.places], tagMatch: .any))
            #expect(parents == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
            #expect(parents.count == Set(parents).count)
            // With one tag, Any and All agree.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat], tagMatch: .any)); #expect(found == [1, 2, 5, 6, 9, 10]) }
        }
    }

    // MARK: - NOT

    @Test func excludingATagRemovesItsDescendantsFilesToo() async throws {
        try await SearchFixture.run { s in
            do { let found = try await s.find(LibrarySearch(excludedTags: [s.archived])); let expected: [Int64] = SearchFixture.everyFile.filter { ![8, 9, 10].contains($0) }; #expect(found == expected) }
            // Excluding a parent removes files tagged only with its child (Paris under Places).
            do { let found = try await s.find(LibrarySearch(excludedTags: [s.places])); let expected: [Int64] = SearchFixture.everyFile.filter { ![5, 7, 8, 10].contains($0) }; #expect(found == expected) }
            // Several exclusions: any of them removes a file.
            let neither = try await s.find(LibrarySearch(excludedTags: [s.places, s.archived]))
            #expect(neither == SearchFixture.everyFile.filter { ![5, 7, 8, 9, 10].contains($0) })
        }
    }

    @Test func includedAndExcludedTermsCombine() async throws {
        try await SearchFixture.run { s in
            // Animals but not Cat: f6 has Kitten (under Cat), so it goes too.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals], excludedTags: [s.cat])); #expect(found == [3, 4]) }
            // (Animals OR Places) NOT Archived.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals, s.places], tagMatch: .any, excludedTags: [s.archived])); #expect(found == [1, 2, 3, 4, 5, 6, 7]) }
            // (Animals AND Places) NOT Archived.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals, s.places], excludedTags: [s.archived])); #expect(found == [5]) }
            // Excluding a child of an included parent.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.places], excludedTags: [s.paris])); #expect(found == [8]) }
        }
    }

    @Test func exclusionWinsAndEditingMovesATagBetweenLists() async throws {
        try await SearchFixture.run { s in
            do { let ok = try await s.find(LibrarySearch(includedTags: [s.cat], excludedTags: [s.cat])).isEmpty; #expect(ok) }
            // An excluded parent removes everything an included child finds.
            do { let ok = try await s.find(LibrarySearch(includedTags: [s.kitten], excludedTags: [s.animals])).isEmpty; #expect(ok) }

            var search = LibrarySearch()
            search.include(s.cat)
            search.include(s.dog)
            search.exclude(s.cat)
            #expect(search.includedTags == [s.dog] && search.excludedTags == [s.cat])
            search.include(s.cat)
            #expect(search.includedTags == [s.dog, s.cat] && search.excludedTags.isEmpty)
            search.remove(s.dog)
            #expect(search.includedTags == [s.cat])
        }
    }

    // MARK: - Other filters

    @Test func kindsCombineWithTags() async throws {
        try await SearchFixture.run { s in
            try await s.fixture.execute("UPDATE files SET kind = 'video' WHERE id IN (1, 12); UPDATE files SET kind = 'pdf' WHERE id = 2; UPDATE files SET kind = NULL WHERE id = 3")
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals], kinds: [.video])); #expect(found == [1]) }
            do { let found = try await s.find(LibrarySearch(kinds: [.video])); #expect(found == [1, 12]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat], kinds: [.video, .pdf])); #expect(found == [1, 2]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat], kinds: [.image])); #expect(found == [5, 6, 9, 10]) }
            // A file without a stored kind counts as Other.
            do { let found = try await s.find(LibrarySearch(kinds: [.other])); #expect(found == [3]) }
            do { let found = try await s.find(LibrarySearch(excludedTags: [s.animals], kinds: [.video])); #expect(found == [12]) }
        }
    }

    @Test func aLocationKeepsAFolderAndEverythingBelowIt() async throws {
        try await SearchFixture.run { s in
            try await s.fixture.execute("""
                INSERT INTO roots (id, volume_id, rel_path, display_name, status, added_at) VALUES (2, 1, 'Other', 'Other', 'online', 0);
                UPDATE files SET rel_path = 'Trips/f5.jpg' WHERE id = 5;
                UPDATE files SET rel_path = 'Trips/Paris/f7.jpg' WHERE id = 7;
                UPDATE files SET rel_path = 'Trips2/f10.jpg' WHERE id = 10;
                UPDATE files SET rel_path = 'Trips/f13.jpg' WHERE id = 13;
                UPDATE files SET root_id = 2 WHERE id IN (8, 20);
                """)
            let trips = FolderLocation(rootID: 1, path: "Trips")
            // Subfolders count; a sibling folder whose name starts the same ("Trips2") does not.
            do { let found = try await s.find(LibrarySearch(location: trips)); #expect(found == [5, 7, 13]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.places], location: trips)); #expect(found == [5, 7]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.places], location: FolderLocation(rootID: 2))); #expect(found == [8]) }
            do { let found = try await s.find(LibrarySearch(location: FolderLocation(rootID: 1))).count; #expect(found == 18) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.places], excludedTags: [s.archived], location: FolderLocation(rootID: 1, path: "Trips/Paris"))); #expect(found == [7]) }
        }
    }

    @Test func dateRangesUseTheChosenDateAndSkipFilesWithoutIt() async throws {
        try await SearchFixture.run { s in
            func at(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }
            // Fixture: mtime = added_at = id (milliseconds); btime unknown except for a few files.
            try await s.fixture.execute("UPDATE files SET btime = 100 + id WHERE id IN (2, 6, 9); UPDATE files SET added_at = 1000 + id WHERE id > 15")
            // [5, 8): modified at 5, 6 and 7.
            let modified = LibrarySearch.DateRange(field: .modified, start: at(5), end: at(8))
            do { let found = try await s.find(LibrarySearch(dateRange: modified)); #expect(found == [5, 6, 7]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals], dateRange: modified)); #expect(found == [5, 6]) }
            // Open-ended ranges.
            do { let found = try await s.find(LibrarySearch(dateRange: .init(field: .modified, end: at(3)))); #expect(found == [1, 2]) }
            do { let found = try await s.find(LibrarySearch(dateRange: .init(field: .added, start: at(1000)))); #expect(found == [16, 17, 18, 19, 20]) }
            // Created: files without a creation date never match a range on it.
            do { let found = try await s.find(LibrarySearch(dateRange: .init(field: .created, start: at(0)))); #expect(found == [2, 6, 9]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat], excludedTags: [s.archived], dateRange: .init(field: .created, end: at(107)))); #expect(found == [2, 6]) }
        }
    }

    @Test func everyConstraintTogether() async throws {
        try await SearchFixture.run { s in
            try await s.fixture.execute("""
                UPDATE files SET rel_path = 'Pets/' || name WHERE id IN (1, 2, 3, 6, 9);
                UPDATE files SET kind = 'video' WHERE id = 6;
                """)
            let search = LibrarySearch(includedTags: [s.cat, s.dog], tagMatch: .any, excludedTags: [s.archived],
                                       kinds: [.image], location: FolderLocation(rootID: 1, path: "Pets"),
                                       dateRange: .init(field: .modified, start: Date(timeIntervalSince1970: 0.002)))
            // Cat or Dog: 1, 2, 3, 5, 6, 9, 10; not Archived: 1, 2, 3, 5, 6; images: 1, 2, 3, 5; in Pets: 1, 2, 3;
            // modified at 2 ms or later: 2, 3.
            do { let found = try await s.find(search); #expect(found == [2, 3]) }
            #expect(search.constraintCount == 6)
            // And the name filter on top.
            do { let found = try await s.find(search, name: "f3"); #expect(found == [3]) }
        }
    }

    // MARK: - Empty, cleared and stale searches

    @Test func anEmptySearchFindsEveryFileLikeAllFiles() async throws {
        try await SearchFixture.run { s in
            #expect(LibrarySearch().isEmpty)
            #expect(LibrarySearch(dateRange: .init(field: .added)).isEmpty)
            for sort in [ResultSort.name, .newestFirst, ResultSort(.size, ascending: false), ResultSort(.kind, ascending: true)] {
                let all = try await s.library.resultSet(for: ResultQuery(source: .allFiles, sort: sort)).ids
                do { let found = try await s.find(LibrarySearch(), sort: sort); #expect(found == all) }
                // The general plan agrees with the fast one it takes when empty.
                let general = ResultQueryCompiler.compile(ResultQuery(source: .search(LibrarySearch()), sort: sort))
                let ids = try await s.library.database.read { db in try Int64.fetchAll(db, sql: general.sql, arguments: general.arguments) }
                #expect(ids == all)
            }
            // Clearing every constraint gives every file again.
            var search = LibrarySearch(includedTags: [s.cat], excludedTags: [s.archived], kinds: [.image])
            do { let found = try await s.find(search); #expect(found == [1, 2, 5, 6]) }
            search = LibrarySearch()
            do { let found = try await s.find(search); #expect(found == SearchFixture.everyFile) }
        }
    }

    @Test func deletedTagsAreLeftOutAndRenamedTagsKeepMatching() async throws {
        try await SearchFixture.run { s in
            let search = LibrarySearch(includedTags: [s.cat, s.dog])
            do { let found = try await s.find(search); #expect(found == [6]) }
            // Renaming changes nothing: searches hold ids.
            _ = try await s.library.renameTag(s.dog, to: "Hound")
            do { let found = try await s.find(search); #expect(found == [6]) }
            // A deleted tag is left out of the AND rather than making it match nothing.
            _ = try await s.library.deleteTag(s.dog)
            do { let found = try await s.find(search); #expect(found == [1, 2, 5, 6, 9, 10]) }
            // Unknown ids alone constrain nothing, included or excluded.
            do { let found = try await s.find(LibrarySearch(includedTags: [999])); #expect(found == SearchFixture.everyFile) }
            do { let found = try await s.find(LibrarySearch(includedTags: [999], tagMatch: .any)); #expect(found == SearchFixture.everyFile) }
            do { let found = try await s.find(LibrarySearch(excludedTags: [999])); #expect(found == SearchFixture.everyFile) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.kitten, 999], tagMatch: .any)); #expect(found == [2, 6, 10]) }

            // The app's pruning: unknown tags and roots leave the search.
            let graph = try await s.library.tagGraph()
            var stale = LibrarySearch(includedTags: [s.cat, s.dog], excludedTags: [s.dog, s.archived],
                                      location: FolderLocation(rootID: 7, path: "Gone"))
            let changed = stale.removeUnknown(tags: { graph[$0] != nil }, roots: [1])
            #expect(changed)
            #expect(stale == LibrarySearch(includedTags: [s.cat], excludedTags: [s.archived]))
            let changedAgain = stale.removeUnknown(tags: { graph[$0] != nil }, roots: [1])
            #expect(!changedAgain)
        }
    }

    @Test func movingATagChangesWhatItsNewParentFinds() async throws {
        try await SearchFixture.run { s in
            // Paris moves under Animals: searches by Animals now find Paris's files, Places no longer does.
            _ = try await s.library.moveTag(s.paris, to: s.animals)
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals])); #expect(found == [1, 2, 3, 4, 5, 6, 7, 9, 10]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.places])); #expect(found == [8]) }
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals], excludedTags: [s.paris])); #expect(found == [1, 2, 3, 4, 6, 9]) }
        }
    }

    @Test func ignoredFilesAreNeverFound() async throws {
        try await SearchFixture.run { s in
            try await s.fixture.execute("UPDATE files SET status = 'ignored' WHERE id IN (1, 11)")
            do { let found = try await s.find(LibrarySearch(includedTags: [s.cat])); #expect(found == [2, 5, 6, 9, 10]) }
            do { let ok = !(try await s.find(LibrarySearch())).contains(11); #expect(ok) }
            do { let ok = !(try await s.find(LibrarySearch(excludedTags: [s.archived]))).contains(11); #expect(ok) }
        }
    }

    // MARK: - Order and pages

    @Test func resultsFollowTheSortAndLoadInPages() async throws {
        try await SearchFixture.run { s in
            let search = LibrarySearch(includedTags: [s.animals, s.places], tagMatch: .any)
            // Fixture sizes equal ids.
            do { let found = try await s.find(search, sort: ResultSort(.size, ascending: false)); #expect(found == [10, 9, 8, 7, 6, 5, 4, 3, 2, 1]) }
            // Names sort as text: f1, f10, f2, …
            do { let found = try await s.find(search, sort: .name); #expect(found == [1, 10, 2, 3, 4, 5, 6, 7, 8, 9]) }
            do { let found = try await s.find(search, sort: .newestFirst); #expect(found == [10, 9, 8, 7, 6, 5, 4, 3, 2, 1]) }
            // Row details come a page at a time, by id.
            let ids = try await s.find(search, sort: .name)
            let page = try await s.library.files(ids: Array(ids.prefix(3)))
            #expect(Set(page.map(\.id)) == [1, 10, 2])
            do { let found = try await s.library.totalSize(ids: ids); #expect(found == 55) }
        }
    }

    // MARK: - Plans

    @Test func broadTermsAreCheckedPerFileAndNarrowOnesAsASet() async throws {
        try await SearchFixture.run { s in
            func plan(_ search: LibrarySearch) async throws -> ResultQueryCompiler.SearchPlan {
                try await s.library.database.read { db in try ResultQueryCompiler.SearchPlan.prepare(search, db).1 }
            }
            // 20 files: a set of terms is broad past 40 assignments. Kitten has 3.
            #expect(try await plan(LibrarySearch(includedTags: [s.kitten], excludedTags: [s.archived])) == .sets)
            try await s.fixture.assign([s.kitten], to: SearchFixture.everyFile)
            try await s.fixture.assign([s.dog], to: SearchFixture.everyFile)
            try await s.fixture.assign([s.archived], to: SearchFixture.everyFile)
            // Animals now reaches 3 + 20 + 20 + … assignments: per file; Archived (20) stays a set.
            #expect(try await plan(LibrarySearch(includedTags: [s.animals], excludedTags: [s.archived]))
                    == ResultQueryCompiler.SearchPlan(includedPerFile: true, excludedPerFile: false))
            #expect(try await plan(LibrarySearch(excludedTags: [s.animals])).excludedPerFile)
            // An AND of several terms keeps its grouping plan.
            #expect(try await plan(LibrarySearch(includedTags: [s.animals, s.places])) == .sets)
            // Whatever the plan, the files are the same.
            do { let found = try await s.find(LibrarySearch(includedTags: [s.animals], excludedTags: [s.places])); #expect(found == SearchFixture.everyFile.filter { ![5, 7, 8, 10].contains($0) }) }
        }
    }

    // MARK: - Safe SQL

    @Test func theSQLDependsOnlyOnWhichConstraintsAreSet() async throws {
        let a = ResultQueryCompiler.compile(ResultQuery(source: .search(LibrarySearch(
            includedTags: [1, 2], excludedTags: [3], kinds: [.image], location: FolderLocation(rootID: 1, path: "x"),
            dateRange: .init(field: .added, start: .distantPast))), sort: .name))
        let b = ResultQueryCompiler.compile(ResultQuery(source: .search(LibrarySearch(
            includedTags: [70, 80, 90], excludedTags: [4, 5], kinds: [.video, .pdf], location: FolderLocation(rootID: 9, path: "It's \"odd\"; DROP"),
            dateRange: .init(field: .added, start: .now))), sort: .name))
        #expect(a.sql == b.sql)
        #expect(!b.sql.contains("DROP") && !b.sql.contains("70"))
    }

    // MARK: - Against a plain evaluation

    /// Random trees, assignments and searches, each compared with a direct evaluation in Swift
    /// over the tag graph (not the closure table).
    @Test func randomSearchesMatchADirectEvaluation() async throws {
        try await TagFixture.run(files: 120) { fixture in
            var generator = SeededGenerator(seed: 6)
            var tags: [Int64] = []
            for index in 0..<25 {
                let parent = tags.isEmpty || index % 4 == 0 ? nil : tags.randomElement(using: &generator)
                tags.append(try await fixture.create("T\(index)", parent: parent))
            }
            var fileTags: [Int64: Set<Int64>] = [:]
            for file in Int64(1)...120 where file % 7 != 0 {
                for tag in tags.shuffled(using: &generator).prefix(Int.random(in: 1...3, using: &generator)) {
                    fileTags[file, default: []].insert(tag)
                }
            }
            for tag in tags {
                let files = fileTags.filter { $0.value.contains(tag) }.map(\.key)
                if !files.isEmpty { try await fixture.assign([tag], to: files) }
            }
            try await fixture.execute("UPDATE files SET kind = CASE id % 3 WHEN 0 THEN 'video' WHEN 1 THEN 'image' ELSE 'pdf' END")
            let graph = try await fixture.library.tagGraph()
            func reaches(_ file: Int64, _ term: Int64) -> Bool {
                let subtree = graph.descendants(of: term).union([term])
                return !(fileTags[file] ?? []).isDisjoint(with: subtree)
            }
            for _ in 0..<300 {
                let included = Array(tags.shuffled(using: &generator).prefix(Int.random(in: 0...3, using: &generator)))
                let excluded = Array(tags.shuffled(using: &generator).prefix(Int.random(in: 0...2, using: &generator)))
                let match: LibrarySearch.TagMatch = Bool.random(using: &generator) ? .all : .any
                let kinds: Set<FileKind> = Bool.random(using: &generator) ? [] : [[.video, .image, .pdf].randomElement(using: &generator)!]
                let search = LibrarySearch(includedTags: included, tagMatch: match, excludedTags: excluded, kinds: kinds)
                let expected = (Int64(1)...120).filter { file in
                    let kind: FileKind = file % 3 == 0 ? .video : file % 3 == 1 ? .image : .pdf
                    let tagsOK = included.isEmpty
                        || (match == .all ? included.allSatisfy { reaches(file, $0) } : included.contains { reaches(file, $0) })
                    return tagsOK && !excluded.contains { reaches(file, $0) } && (kinds.isEmpty || kinds.contains(kind))
                }
                let query = ResultQuery(source: .search(search), sort: ResultSort(.dateAdded, ascending: true))
                let found = try await fixture.library.resultSet(for: query).ids
                #expect(found == expected, "\(search)")
                // Both plans give the same files in the same order, whichever `prepare` would choose.
                for plan in [ResultQueryCompiler.SearchPlan.sets, .perFile] {
                    let forced = try await fixture.library.database.read { db in
                        let (prepared, _) = try ResultQueryCompiler.SearchPlan.prepare(search, db)
                        let statement = ResultQueryCompiler.compile(ResultQuery(source: .search(prepared), sort: query.sort), searchPlan: plan)
                        return try Int64.fetchAll(db, sql: statement.sql, arguments: statement.arguments)
                    }
                    #expect(forced == expected, "\(plan) \(search)")
                }
            }
        }
    }
}

/// The v2 fixture made by the legacy app: searches read its tags as they are.
struct SearchLegacyCompatibilityTests {
    @Test func searchesReadTheLegacyFixtureAsTheLegacyAppDoes() async throws {
        try await LegacyCompatibilityTests().withFixtureCopy { data in
            let registry = try LibraryRegistry(dataDirectory: data)
            let library = try registry.openLibrary(id: LegacyCompatibilityTests.photosID)
            let graph = try await library.tagGraph()
            let holiday = try #require(graph.tags.values.first { $0.name == "Holiday" })
            let beach = try #require(graph.tags.values.first { $0.name == "Beach" })
            func find(_ search: LibrarySearch) async throws -> Set<Int64> {
                Set(try await library.resultSet(for: ResultQuery(source: .search(search), sort: .name)).ids)
            }
            let legacy = try await library.database.read { db in
                try Set(Int64.fetchAll(db, sql: """
                    SELECT DISTINCT ft.file_id FROM file_tags ft JOIN tag_closure c ON c.descendant_id = ft.tag_id
                    WHERE c.ancestor_id = ?
                    """, arguments: [holiday.id]))
            }
            #expect(!legacy.isEmpty)
            do { let found = try await find(LibrarySearch(includedTags: [holiday.id])); #expect(found == legacy) }
            do { let found = try await find(LibrarySearch(includedTags: [holiday.id, beach.id])); #expect(found == (try await find(LibrarySearch(includedTags: [beach.id])))) }
            let all = try await find(LibrarySearch())
            do { let found = try await find(LibrarySearch(excludedTags: [holiday.id])); #expect(found == all.subtracting(legacy)) }
            // Searching only reads: the fixture's schema version and tag tables are unchanged.
            do { let found = try await library.database.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") }; #expect(found == 2) }
        }
    }
}

/// A small deterministic random number generator (SplitMix64), so random tests repeat exactly.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
