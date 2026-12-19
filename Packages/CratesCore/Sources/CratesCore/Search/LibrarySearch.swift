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
///
/// Saved searches (S7) never widen instead: they set `strictTags` and carry what they name that
/// can't be found (`missing`). Then a missing included tag makes an All search match nothing, an
/// Any search matches nothing once none of its included tags is left, a missing excluded tag is
/// ignored, and a missing folder matches nothing. Only an explicit repair, saved, changes that.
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

    /// A range relative to today, worked out again each time the search runs: "Last 7 Days" saved
    /// on Monday still means the last seven days on Friday. Each starts at the beginning of a day
    /// and stays open-ended.
    public enum DatePreset: String, Hashable, Sendable, CaseIterable, Codable {
        case today, last7Days, last30Days, last12Months, thisYear

        public func start(now: Date = .now, calendar: Calendar = .current) -> Date {
            let today = calendar.startOfDay(for: now)
            return switch self {
            case .today: today
            case .last7Days: calendar.date(byAdding: .day, value: -6, to: today)!
            case .last30Days: calendar.date(byAdding: .day, value: -29, to: today)!
            case .last12Months: calendar.date(byAdding: .month, value: -12, to: today)!
            case .thisYear: calendar.dateInterval(of: .year, for: now)!.start
            }
        }
    }

    /// Files whose date is at or after `start` and before `end`; nil leaves that side open. With a
    /// `preset`, the bounds come from it when the search runs, and `start` and `end` are unused.
    public struct DateRange: Hashable, Sendable {
        public var field: DateField
        public var start: Date?
        public var end: Date?
        public var preset: DatePreset?

        public init(field: DateField, start: Date? = nil, end: Date? = nil) {
            self.field = field
            self.start = start
            self.end = end
        }

        public init(field: DateField, preset: DatePreset) {
            self.field = field
            self.preset = preset
        }

        /// The bounds to search between, now.
        public func bounds(now: Date = .now, calendar: Calendar = .current) -> (start: Date?, end: Date?) {
            if let preset { return (preset.start(now: now, calendar: calendar), nil) }
            return (start, end)
        }

        var isOpen: Bool { preset == nil && start == nil && end == nil }
    }

    /// What a saved search names that can no longer be found (by identity: see `SavedSearchQuery`).
    /// Kept so it shows, is saved again unchanged, and keeps the search from widening.
    public struct Missing: Hashable, Sendable {
        public var includedTags: [SavedSearchQuery.TagReference] = []
        public var excludedTags: [SavedSearchQuery.TagReference] = []
        /// The saved folder, when it isn't where it was (see `SavedSearchQuery.LocationState`).
        public var location: UnresolvedLocation?

        public init(includedTags: [SavedSearchQuery.TagReference] = [], excludedTags: [SavedSearchQuery.TagReference] = [],
                    location: UnresolvedLocation? = nil) {
            self.includedTags = includedTags
            self.excludedTags = excludedTags
            self.location = location
        }

        public var isEmpty: Bool { includedTags.isEmpty && excludedTags.isEmpty && location == nil }
    }

    public struct UnresolvedLocation: Hashable, Sendable {
        public var reference: SavedSearchQuery.LocationReference
        public var state: SavedSearchQuery.LocationState

        public init(reference: SavedSearchQuery.LocationReference, state: SavedSearchQuery.LocationState) {
            self.reference = reference
            self.state = state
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
    /// Included tags that stop existing make the search match less, never more (saved searches);
    /// otherwise they are left out (S6 window searches).
    public var strictTags = false
    public var missing = Missing()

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
            && (dateRange?.isOpen ?? true) && missing.isEmpty
    }

    /// Whether something it names is missing in a way that leaves it matching nothing (see the
    /// rules above): `liveIncluded` of its included tags exist now, out of the ones it lists.
    func matchesNothing(liveIncluded: Int) -> Bool {
        if missing.location != nil { return true }
        let named = includedTags.count + missing.includedTags.count
        guard named > 0 else { return false }
        let lost = (strictTags ? includedTags.count - liveIncluded : 0) + missing.includedTags.count
        guard lost > 0 else { return false }
        return tagMatch == .all || named == 1 || liveIncluded == 0
    }

    /// How many constraints are set (each tag counts once), for "N filters" summaries.
    public var constraintCount: Int {
        includedTags.count + excludedTags.count + (kinds.isEmpty ? 0 : 1)
            + (location == nil && missing.location == nil ? 0 : 1) + (dateRange == nil ? 0 : 1)
            + missing.includedTags.count + missing.excludedTags.count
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
