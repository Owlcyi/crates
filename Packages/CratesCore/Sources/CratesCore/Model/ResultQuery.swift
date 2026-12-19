import Foundation

/// Which files a list of results shows. Views never interpret a source: they ask the library for
/// the result set of a `ResultQuery` and display it, so a new source (a tag, a search, a collection)
/// needs no change to the grid or the list.
public enum ResultSource: Hashable, Sendable {
    /// Every indexed file in the library.
    case allFiles
    /// Files with no tag.
    case untagged
    /// Files first indexed at or after a moment.
    case recentlyAdded(since: Date)
    /// Files that are missing or on a drive that isn't connected.
    case unavailable
    /// The files directly inside one folder (not those in its subfolders).
    case folder(FolderLocation)
    /// A fixed set of files, by id (a selection, a drop). Ids that no longer exist are left out.
    case files([Int64])
    /// Files with this tag or any tag below it (D6: a parent finds its descendants' files).
    case tag(Int64)
    /// Files matching a search by tags (AND / OR / NOT, with descendants), kind, location and date.
    case search(LibrarySearch)
    /// The files in a manual collection (S7).
    case collection(Int64)
}

/// How a result set is ordered. Ties are broken by file id, so an order is always total and stable.
public struct ResultSort: Hashable, Sendable, Codable {
    public enum Field: String, Hashable, Sendable, Codable, CaseIterable {
        case name
        case kind
        case size
        case dateModified
        case dateAdded
        /// The order files were added to a collection (`collection_items.position`); only a
        /// collection's results have it, other sources order by date added instead.
        case collectionOrder
    }

    public var field: Field
    public var ascending: Bool

    public init(_ field: Field, ascending: Bool) {
        self.field = field
        self.ascending = ascending
    }

    public static let name = ResultSort(.name, ascending: true)
    public static let newestFirst = ResultSort(.dateModified, ascending: false)
    public static let recentlyAddedFirst = ResultSort(.dateAdded, ascending: false)
    public static let collectionOrder = ResultSort(.collectionOrder, ascending: true)
}

/// A source, an order and an optional name filter: everything that decides a result set.
public struct ResultQuery: Hashable, Sendable {
    public var source: ResultSource
    public var sort: ResultSort
    /// Keeps files whose name contains this text, ignoring case. Empty or blank: no filter.
    public var nameFilter: String

    public init(source: ResultSource, sort: ResultSort, nameFilter: String = "") {
        self.source = source
        self.sort = sort
        self.nameFilter = nameFilter
    }
}

/// The files a query matched, in order, as ids only. Row details are fetched separately, a page
/// at a time (`Library.files(ids:)`), so a result set of a whole library stays small
/// (8 bytes per file) and quick to compute.
public struct ResultSet: Sendable {
    public let query: ResultQuery
    public let ids: [Int64]

    public init(query: ResultQuery, ids: [Int64]) {
        self.query = query
        self.ids = ids
    }

    public var count: Int { ids.count }
}
