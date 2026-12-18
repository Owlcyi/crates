import Foundation

/// A search of the whole library by tags and file attributes: one `ResultSource` (`.search`), so its
/// results show in the same grid and list as every other place.
///
/// Semantics (S6, approved):
/// - A tag term matches files tagged with that tag **or any tag below it** (D6), each file once.
/// - Included tags combine with `tagMatch`: `.all` (AND, the default) keeps files matching every
///   included tag; `.any` (OR) keeps files matching at least one.
/// - Excluded tags (NOT) remove files matching any of them, again including their descendants.
///   Exclusion wins: a tag both included and excluded leaves nothing to match.
/// - Kinds match any of the chosen kinds; location keeps a folder and everything below it; the date
///   range keeps files whose chosen date lies in it (files without that date don't match).
/// - Every constraint that is set must hold (they combine with AND). A search with nothing set
///   matches every file, like All Files.
/// - Tags that no longer exist (deleted since the search was made) are left out, as if they had
///   never been chosen. The app also removes them from what it shows.
public struct LibrarySearch: Hashable, Sendable {
    public enum TagMatch: String, Hashable, Sendable, CaseIterable {
        /// AND: every included tag.
        case all
        /// OR: at least one included tag.
        case any
    }

    /// Which of a file's dates a date range applies to.
    public enum DateField: String, Hashable, Sendable, CaseIterable {
        /// `files.mtime`: when the file's content last changed.
        case modified
        /// `files.btime`: when the file was created on disk (unknown for some files).
        case created
        /// `files.added_at`: when Crates first indexed the file.
        case added
    }

    /// Files whose date is at or after `start` and before `end`; nil leaves that side open.
    public struct DateRange: Hashable, Sendable {
        public var field: DateField
        public var start: Date?
        public var end: Date?

        public init(field: DateField, start: Date? = nil, end: Date? = nil) {
            self.field = field
            self.start = start
            self.end = end
        }
    }

    public var includedTags: [Int64]
    public var tagMatch: TagMatch
    public var excludedTags: [Int64]
    /// Any of these kinds; empty: every kind. Files without a stored kind count as `.other`.
    public var kinds: Set<FileKind>
    /// A folder (or a whole root) and everything below it; nil: anywhere.
    public var location: FolderLocation?
    public var dateRange: DateRange?

    public init(includedTags: [Int64] = [], tagMatch: TagMatch = .all, excludedTags: [Int64] = [],
                kinds: Set<FileKind> = [], location: FolderLocation? = nil, dateRange: DateRange? = nil) {
        self.includedTags = includedTags
        self.tagMatch = tagMatch
        self.excludedTags = excludedTags
        self.kinds = kinds
        self.location = location
        self.dateRange = dateRange
    }

    /// Whether nothing narrows the search (it matches every file).
    public var isEmpty: Bool {
        includedTags.isEmpty && excludedTags.isEmpty && kinds.isEmpty && location == nil
            && (dateRange.map { $0.start == nil && $0.end == nil } ?? true)
    }

    /// How many constraints are set (each tag counts once), for "N filters" summaries.
    public var constraintCount: Int {
        includedTags.count + excludedTags.count + (kinds.isEmpty ? 0 : 1) + (location == nil ? 0 : 1)
            + (dateRange == nil ? 0 : 1)
    }

    // MARK: - Editing

    /// Includes a tag (moving it out of the excluded tags if it was there).
    public mutating func include(_ tag: Int64) {
        excludedTags.removeAll { $0 == tag }
        if !includedTags.contains(tag) { includedTags.append(tag) }
    }

    /// Excludes a tag (moving it out of the included tags if it was there).
    public mutating func exclude(_ tag: Int64) {
        includedTags.removeAll { $0 == tag }
        if !excludedTags.contains(tag) { excludedTags.append(tag) }
    }

    public mutating func remove(_ tag: Int64) {
        includedTags.removeAll { $0 == tag }
        excludedTags.removeAll { $0 == tag }
    }

    /// Leaves out tags and locations that no longer exist. Returns whether anything changed.
    @discardableResult
    public mutating func removeUnknown(tags known: (Int64) -> Bool, roots: Set<Int64>) -> Bool {
        let before = self
        includedTags.removeAll { !known($0) }
        excludedTags.removeAll { !known($0) }
        if let location, !roots.contains(location.rootID) { self.location = nil }
        return self != before
    }
}
