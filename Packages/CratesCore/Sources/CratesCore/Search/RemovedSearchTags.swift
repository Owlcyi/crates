import Foundation

/// Tags a search lost because they were deleted, remembered so the app can say so and put them
/// back if they return (Undo of the deletion restores a tag with its id).
///
/// The search semantics don't change: the removed tags are gone from the search, which matches
/// accordingly (with no tags or filters left, every file). This only records what was removed and
/// where, for the notice. Any other change to the search (an edit) ends it: `isCurrent(for:)`.
public struct RemovedSearchTags: Hashable, Sendable {
    public struct Tag: Hashable, Sendable {
        public let id: Int64
        /// The name when it was removed (a deleted tag's name is no longer in the graph).
        public let name: String
        /// Whether it was an excluded tag (NOT) rather than an included one.
        public let excluded: Bool
        /// Its index in its list when it was removed.
        public let position: Int

        public init(id: Int64, name: String, excluded: Bool, position: Int) {
            self.id = id
            self.name = name
            self.excluded = excluded
            self.position = position
        }
    }

    /// In the order they were removed. Putting them back in reverse order (the last removed first)
    /// returns each to its position.
    public private(set) var tags: [Tag]
    /// The search as the removal left it.
    public private(set) var search: LibrarySearch

    /// The notice after a pruning that removed `removed` (maybe none) and left `search`: the earlier
    /// notice with these added, or nil when there is nothing to tell.
    public static func updating(_ notice: RemovedSearchTags?, removing removed: [Tag], leaving search: LibrarySearch) -> RemovedSearchTags? {
        let tags = (notice?.tags ?? []) + removed
        return tags.isEmpty ? nil : RemovedSearchTags(tags: tags, search: search)
    }

    /// Whether the notice still describes `search`: it hasn't been edited since.
    public func isCurrent(for search: LibrarySearch) -> Bool {
        search == self.search
    }

    /// The removed tags that exist again.
    public func restorable(exists: (Int64) -> Bool) -> [Tag] {
        tags.filter { exists($0.id) }
    }

    /// Puts the removed tags that exist again back where they were, keeping every other constraint.
    /// Returns the search and what is left of the notice (nil once every tag is back).
    public func restore(into search: LibrarySearch, exists: (Int64) -> Bool) -> (LibrarySearch, RemovedSearchTags?) {
        var search = search
        var remaining: [Tag] = []
        for tag in tags.reversed() {
            guard exists(tag.id) else {
                remaining.insert(tag, at: 0)
                continue
            }
            if tag.excluded {
                guard !search.excludedTags.contains(tag.id), !search.includedTags.contains(tag.id) else { continue }
                search.excludedTags.insert(tag.id, at: min(tag.position, search.excludedTags.count))
            } else {
                guard !search.includedTags.contains(tag.id), !search.excludedTags.contains(tag.id) else { continue }
                search.includedTags.insert(tag.id, at: min(tag.position, search.includedTags.count))
            }
        }
        return (search, remaining.isEmpty ? nil : RemovedSearchTags(tags: remaining, search: search))
    }
}

extension LibrarySearch {
    /// `removeUnknown`, also returning the tags removed, with their names (from `names`) and
    /// positions, in an order `RemovedSearchTags.restore` reverses exactly.
    public mutating func removeDeletedTags(known: (Int64) -> Bool, roots: Set<Int64>,
                                           names: [Int64: String]) -> [RemovedSearchTags.Tag] {
        var removed: [RemovedSearchTags.Tag] = []
        // Back to front, so each position is the one it had when the ones after it were already gone.
        for (excluded, list) in [(false, includedTags), (true, excludedTags)] {
            for index in list.indices.reversed() where !known(list[index]) {
                removed.append(.init(id: list[index], name: names[list[index]] ?? "", excluded: excluded, position: index))
            }
        }
        removeUnknown(tags: known, roots: roots)
        return removed
    }
}
