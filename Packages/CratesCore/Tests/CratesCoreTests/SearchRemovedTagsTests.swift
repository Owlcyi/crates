import Foundation
import Testing
@testable import CratesCore

/// The notice about deleted tags in a search (`RemovedSearchTags`): what pruning records, when it
/// ends, and how Restore puts tags back. The search semantics are unchanged: a pruned search
/// matches as if the tags had never been chosen.
struct SearchRemovedTagsTests {
    private let names: [Int64: String] = [1: "Cat", 2: "Dog", 3: "Paris", 4: "Archived", 5: "Kitten"]
    private let roots: Set<Int64> = [1]

    /// Prunes as `BrowserModel.dropUnknownPlaces` does: the earlier notice plus what this removed.
    private func prune(_ search: inout LibrarySearch, deleted: Set<Int64>, notice: RemovedSearchTags?) -> RemovedSearchTags? {
        var pruned = search
        let removed = pruned.removeDeletedTags(known: { !deleted.contains($0) }, roots: roots, names: names)
        guard pruned != search else { return notice }
        search = pruned
        return RemovedSearchTags.updating(notice, removing: removed, leaving: pruned)
    }

    private var filters: LibrarySearch {
        LibrarySearch(kinds: [.image, .pdf], location: FolderLocation(rootID: 1, path: "Photos"),
                      dateRange: .init(field: .added, start: Date(timeIntervalSince1970: 1_700_000_000)))
    }

    @Test func deletingTheOnlyTagLeavesAnEmptySearchAndANotice() throws {
        var search = LibrarySearch(includedTags: [1])
        let notice = try #require(prune(&search, deleted: [1], notice: nil))
        #expect(search == LibrarySearch())
        #expect(search.isEmpty) // so it shows every file, as approved
        #expect(notice.tags == [.init(id: 1, name: "Cat", excluded: false, position: 0)])
        #expect(notice.isCurrent(for: search))
        // Not restorable while the tag is still deleted; restoring then changes nothing.
        #expect(notice.restorable(exists: { $0 != 1 }).isEmpty)
        let (unchanged, rest) = notice.restore(into: search, exists: { $0 != 1 })
        #expect(unchanged == search)
        #expect(rest == notice)
    }

    @Test func restoreAfterUndoReturnsTheSearchExactly() throws {
        var original = filters
        original.includedTags = [1, 2, 3]
        original.tagMatch = .any
        original.excludedTags = [4, 5]
        var search = original
        let notice = try #require(prune(&search, deleted: [2, 5], notice: nil))
        #expect(search.includedTags == [1, 3] && search.excludedTags == [4])
        #expect(search.kinds == original.kinds && search.location == original.location && search.dateRange == original.dateRange)
        #expect(Set(notice.tags.map(\.id)) == [2, 5])
        #expect(notice.tags.first { $0.id == 5 }?.excluded == true)

        // Undo brings both back (same ids).
        #expect(notice.restorable(exists: { _ in true }).count == 2)
        let (restored, rest) = notice.restore(into: search, exists: { _ in true })
        #expect(restored == original)
        #expect(rest == nil)
    }

    @Test func tagsDeletedOneAfterAnotherGoBackInPlace() throws {
        let original = LibrarySearch(includedTags: [1, 2, 3, 4])
        for order in [[2, 1], [1, 2], [4, 1, 3], [3, 4, 1, 2]] as [[Int64]] {
            var search = original
            var notice: RemovedSearchTags?
            var deleted: Set<Int64> = []
            for tag in order {
                deleted.insert(tag)
                notice = prune(&search, deleted: deleted, notice: notice)
            }
            let current = try #require(notice)
            #expect(current.tags.map(\.id) == order)
            #expect(current.isCurrent(for: search))
            #expect(current.restore(into: search, exists: { _ in true }).0 == original, "deleted in order \(order)")
        }
    }

    @Test func onlyTagsThatExistAgainAreRestored() throws {
        let original = LibrarySearch(includedTags: [1, 2], excludedTags: [3])
        var search = original
        let notice = try #require(prune(&search, deleted: [1, 3], notice: nil))
        #expect(search == LibrarySearch(includedTags: [2]))

        // Only Cat (1) comes back.
        #expect(notice.restorable(exists: { $0 != 3 }).map(\.id) == [1])
        let (partly, rest) = notice.restore(into: search, exists: { $0 != 3 })
        #expect(partly == LibrarySearch(includedTags: [1, 2]))
        let remaining = try #require(rest)
        #expect(remaining.tags.map(\.id) == [3])
        #expect(remaining.isCurrent(for: partly))

        // Then Archived (3) too.
        let (all, none) = remaining.restore(into: partly, exists: { _ in true })
        #expect(all == original)
        #expect(none == nil)
    }

    @Test func anEditEndsTheNotice() throws {
        var search = LibrarySearch(includedTags: [1, 2])
        let notice = try #require(prune(&search, deleted: [1], notice: nil))
        var edited = search
        edited.kinds = [.video]
        #expect(!notice.isCurrent(for: edited))
        edited = search
        edited.include(3)
        #expect(!notice.isCurrent(for: edited))
        #expect(!notice.isCurrent(for: LibrarySearch()))
        #expect(notice.isCurrent(for: search))
    }

    @Test func nothingDeletedMeansNoNotice() {
        var search = LibrarySearch(includedTags: [1], excludedTags: [2])
        #expect(prune(&search, deleted: [7], notice: nil) == nil)
        #expect(search == LibrarySearch(includedTags: [1], excludedTags: [2]))
        // A removed folder alone is pruned without a notice about tags.
        var located = LibrarySearch(location: FolderLocation(rootID: 9))
        var removed = located
        let tags = removed.removeDeletedTags(known: { _ in true }, roots: roots, names: names)
        #expect(tags.isEmpty && removed.location == nil)
        #expect(RemovedSearchTags.updating(nil, removing: tags, leaving: removed) == nil)
        located.location = nil
        #expect(removed == located)
    }

    @Test func aRemovedFolderKeepsAnExistingNoticeCurrent() throws {
        var search = LibrarySearch(includedTags: [1], location: FolderLocation(rootID: 9))
        let notice = try #require(prune(&search, deleted: [1], notice: nil))
        #expect(search.location == nil) // root 9 isn't in the library
        #expect(notice.isCurrent(for: search))
    }

    @Test func restoreDoesNotDuplicateATagAlreadyBack() throws {
        var search = LibrarySearch(includedTags: [1, 2])
        let notice = try #require(prune(&search, deleted: [1], notice: nil))
        var added = search
        added.include(1)
        #expect(notice.restore(into: added, exists: { _ in true }).0.includedTags == [2, 1])
    }

    /// Against the database: delete the only tag of a search, prune, then Undo the deletion and
    /// Restore. Results follow the approved semantics at each step.
    @Test func deleteUndoAndRestoreInALibrary() async throws {
        try await SearchFixture.run { f in
            let original = LibrarySearch(includedTags: [f.cat], kinds: [])
            #expect(try await f.find(original) == [1, 2, 5, 6, 9, 10])

            let change = try await f.library.deleteTag(f.cat)
            var graph = try await f.library.tagGraph()
            var search = original
            let removed = search.removeDeletedTags(known: { graph[$0] != nil }, roots: [], names: [f.cat: "Cat"])
            let notice = try #require(RemovedSearchTags.updating(nil, removing: removed, leaving: search))
            #expect(search.isEmpty)
            #expect(try await f.find(search) == SearchFixture.everyFile)
            #expect(notice.restorable(exists: { graph[$0] != nil }).isEmpty)

            try await f.library.restore(change.undo)
            graph = try await f.library.tagGraph()
            #expect(notice.restorable(exists: { graph[$0] != nil }).map(\.id) == [f.cat])
            let (restored, rest) = notice.restore(into: search, exists: { graph[$0] != nil })
            #expect(restored == original && rest == nil)
            #expect(try await f.find(restored) == [1, 2, 5, 6, 9, 10])
        }
    }
}
