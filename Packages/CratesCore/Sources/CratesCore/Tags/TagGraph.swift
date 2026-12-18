import Foundation
import GRDB

/// A tag as the library stores it.
public struct Tag: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var name: String
    /// A palette token (`TagColor`), or nil for no colour. Other stored values are kept but shown
    /// without a colour.
    public var color: String?
    /// Another tag whose name tells two tags of the same name apart ("Mercury (Planets)"). Names
    /// must be unique among the tags with the same value here.
    public var disambiguationParentID: Int64?
    /// The tag's place among its siblings; nil sorts after numbered siblings, by name.
    public var sortOrder: Double?
    public var createdAt: Date
    public var aliases: [String]
    /// Columns the app keeps but doesn't edit yet.
    public var shortName: String?
    public var icon: String?
    public var isCategory: Bool
    public var isHidden: Bool
}

/// The tag colours: Apple's system palette names, as the legacy app stores them.
public enum TagColor: String, CaseIterable, Sendable {
    case red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray
}

/// A snapshot of every tag, alias and parent link: small enough (a few hundred bytes a tag) to load
/// whole after each tag change, and what the sidebar tree, autocomplete and the editors' live
/// validation read. Files and assignments are never part of it.
///
/// Hierarchy is read as stored: a tag with several parents (written by another app or an older
/// version) is shown once, under its *primary* parent (its first parent in sibling order), and its
/// other parents are listed as "also under". New changes only ever give a tag one parent.
public struct TagGraph: Sendable {
    public let tags: [Int64: Tag]
    /// Each tag's parents, primary first. Tags without parents are absent.
    public let parents: [Int64: [Int64]]
    /// Each tag's children in sibling order, including those shown under another parent.
    public let children: [Int64: [Int64]]
    /// Tags without a parent, in sibling order.
    public let roots: [Int64]
    /// Each tag's name and aliases folded for searching (`TagName.searchKey`), computed once.
    private let searchKeys: [Int64: [String]]

    public static let empty = TagGraph(tags: [:], edges: [])

    public var isEmpty: Bool { tags.isEmpty }
    public var count: Int { tags.count }

    init(tags: [Int64: Tag], edges: [(parent: Int64, child: Int64)]) {
        self.tags = tags
        let order = Self.siblingOrder(tags)
        var parents: [Int64: [Int64]] = [:]
        var children: [Int64: [Int64]] = [:]
        for edge in edges where tags[edge.parent] != nil && tags[edge.child] != nil {
            parents[edge.child, default: []].append(edge.parent)
            children[edge.parent, default: []].append(edge.child)
        }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        for key in parents.keys { parents[key]!.sort { rank[$0]! < rank[$1]! } }
        for key in children.keys { children[key]!.sort { rank[$0]! < rank[$1]! } }
        self.parents = parents
        self.children = children
        roots = order.filter { parents[$0] == nil }
        searchKeys = tags.mapValues { ([$0.name] + $0.aliases).map(TagName.searchKey) }
    }

    /// Sibling order: by sort order (unnumbered last), then by name as the Finder sorts, then by id.
    static func siblingOrder(_ tags: [Int64: Tag]) -> [Int64] {
        tags.values.sorted { a, b in
            switch (a.sortOrder, b.sortOrder) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                let names = a.name.localizedStandardCompare(b.name)
                return names == .orderedSame ? a.id < b.id : names == .orderedAscending
            }
        }.map(\.id)
    }

    public subscript(id: Int64) -> Tag? { tags[id] }

    /// The parent the tag is shown under; nil for a top-level tag.
    public func primaryParent(of id: Int64) -> Int64? { parents[id]?.first }

    /// Parents other than the primary one, for tags stored with several parents.
    public func otherParents(of id: Int64) -> [Int64] { Array((parents[id] ?? []).dropFirst()) }

    /// The children shown under a tag in the tree (those whose primary parent it is).
    public func displayedChildren(of id: Int64?) -> [Int64] {
        guard let id else { return roots }
        return (children[id] ?? []).filter { primaryParent(of: $0) == id }
    }

    /// Siblings in the tree, for placing a tag among them.
    public func siblings(under parent: Int64?) -> [Int64] { displayedChildren(of: parent) }

    /// Every tag below this one, through any parent link.
    public func descendants(of id: Int64) -> Set<Int64> {
        var found: Set<Int64> = []
        var stack = children[id] ?? []
        while let next = stack.popLast() {
            if found.insert(next).inserted { stack += children[next] ?? [] }
        }
        return found
    }

    /// Every tag above this one, through any parent link.
    public func ancestors(of id: Int64) -> Set<Int64> {
        var found: Set<Int64> = []
        var stack = parents[id] ?? []
        while let next = stack.popLast() {
            if found.insert(next).inserted { stack += parents[next] ?? [] }
        }
        return found
    }

    /// The primary chain from the top level down to the tag, inclusive.
    public func path(to id: Int64) -> [Int64] {
        var path: [Int64] = []
        var current: Int64? = id
        var seen: Set<Int64> = []
        while let tag = current, seen.insert(tag).inserted {
            path.insert(tag, at: 0)
            current = primaryParent(of: tag)
        }
        return path
    }

    /// "Holiday › Beach": the primary path, for menus and help text.
    public func pathDescription(of id: Int64) -> String {
        path(to: id).compactMap { tags[$0]?.name }.joined(separator: " › ")
    }

    /// The name with its disambiguation, as it should be shown on its own: "Mercury (Planets)".
    public func displayName(of id: Int64) -> String {
        guard let tag = tags[id] else { return "" }
        if let parent = tag.disambiguationParentID, let other = tags[parent] {
            return "\(tag.name) (\(other.name))"
        }
        return tag.name
    }

    /// Whether `id` may be placed under `parent` (nil: the top level) without a cycle.
    public func canMove(_ id: Int64, under parent: Int64?) -> Bool {
        guard let parent else { return true }
        return parent != id && !descendants(of: id).contains(parent)
    }

    /// Tags whose name or an alias contains the text, ignoring case, width and accents. Names that
    /// start with the text come first, then the rest by name. Empty text: no results.
    public func search(_ text: String, limit: Int = .max) -> [Tag] {
        let query = TagName.searchKey(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !query.isEmpty else { return [] }
        var prefix: [Tag] = []
        var contains: [Tag] = []
        for tag in tags.values {
            let folded = searchKeys[tag.id] ?? []
            if folded.contains(where: { $0.hasPrefix(query) }) {
                prefix.append(tag)
            } else if folded.contains(where: { $0.contains(query) }) {
                contains.append(tag)
            }
        }
        let byName: (Tag, Tag) -> Bool = {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        return Array((prefix.sorted(by: byName) + contains.sorted(by: byName)).prefix(limit))
    }

    /// Tags whose name has exactly this key, ignoring disambiguation: for "Create “x”" in autocomplete.
    public func tags(named name: String) -> [Tag] {
        guard let normalized = try? TagName.normalize(name) else { return [] }
        let key = TagName.key(normalized)
        return tags.values.filter { TagName.key($0.name) == key }
    }

    /// The error `createTag` or `renameTag` would give for this name, checked against this snapshot,
    /// for live feedback while the user types (the store checks again when it writes).
    /// - Parameters:
    ///   - id: the tag being renamed, nil for a new tag.
    ///   - namespace: the tag's disambiguation (nil for most tags).
    public func problem(withName raw: String, for id: Int64?, namespace: Int64?) -> TagError? {
        let name: String
        do { name = try TagName.normalize(raw) } catch { return .invalidName(error) }
        let key = TagName.key(name)
        var aliasClash: Tag?
        for tag in tags.values.sorted(by: { $0.id < $1.id })
        where tag.id != id && tag.disambiguationParentID == namespace {
            if TagName.key(tag.name) == key {
                return .duplicateName(name: name, existing: tag.id, existingName: tag.name)
            }
            if aliasClash == nil, tag.aliases.contains(where: { TagName.key($0) == key }) { aliasClash = tag }
        }
        return aliasClash.map { .nameIsAlias(name: name, of: $0.id, tagName: $0.name) }
    }

    /// Every tag in tree order with its depth: the sidebar's rows, flattened (for menus and pickers).
    public func flattened() -> [(tag: Tag, depth: Int)] {
        var rows: [(Tag, Int)] = []
        var visited: Set<Int64> = []
        func visit(_ id: Int64, _ depth: Int) {
            guard let tag = tags[id], visited.insert(id).inserted else { return }
            rows.append((tag, depth))
            for child in displayedChildren(of: id) { visit(child, depth + 1) }
        }
        for root in roots { visit(root, 0) }
        // Tags only reachable through a cycle in stored data have no primary path to the top: list
        // them at the top level rather than lose them.
        for id in Self.siblingOrder(tags) where !visited.contains(id) { visit(id, 0) }
        return rows
    }
}

// MARK: - Loading

extension Tag {
    static let columns = "id, name, short_name, color, icon, is_category, is_hidden, disambig_parent_id, sort_order, created_at"

    init(row: Row, aliases: [String]) throws {
        self.init(
            id: try row.decode(forColumn: "id"),
            name: try row.decode(forColumn: "name"),
            color: try row.decode(forColumn: "color"),
            disambiguationParentID: try row.decode(forColumn: "disambig_parent_id"),
            sortOrder: try row.decode(forColumn: "sort_order"),
            createdAt: Date(unixMilliseconds: try row.decode(forColumn: "created_at")),
            aliases: aliases,
            shortName: try row.decode(forColumn: "short_name"),
            icon: try row.decode(forColumn: "icon"),
            isCategory: try row.decode(forColumn: "is_category"),
            isHidden: try row.decode(forColumn: "is_hidden")
        )
    }
}

extension TagGraph {
    /// Reads every tag, alias and edge: three queries, whatever the number of tags.
    static func load(_ db: Database) throws -> TagGraph {
        var aliases: [Int64: [String]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT tag_id, alias FROM tag_aliases ORDER BY tag_id, alias") {
            aliases[row["tag_id"], default: []].append(row["alias"])
        }
        var tags: [Int64: Tag] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT \(Tag.columns) FROM tags") {
            let id: Int64 = row["id"]
            tags[id] = try Tag(row: row, aliases: aliases[id] ?? [])
        }
        let edges = try Row.fetchAll(db, sql: "SELECT parent_id, child_id FROM tag_edges").map {
            (parent: $0["parent_id"] as Int64, child: $0["child_id"] as Int64)
        }
        return TagGraph(tags: tags, edges: edges)
    }
}
