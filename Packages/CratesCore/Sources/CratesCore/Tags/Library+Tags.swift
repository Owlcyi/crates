import Foundation
import GRDB

/// What deleting a tag would do, for the confirmation dialog.
public struct TagDeletionImpact: Sendable, Equatable {
    public let name: String
    /// The tag's direct children, in sibling order: they move up and keep their files.
    public let childNames: [String]
    /// Where the children go: the tag's parent, or nil for the top level.
    public let newParentName: String?
    /// Files that have the tag itself (not through a subtag).
    public let fileCount: Int
    /// Of those, the files that will have no tag left.
    public let filesLeftUntagged: Int
}

/// Tags: the single write path for tags, aliases, hierarchy and assignments (ARCHITECTURE.md, Tag
/// data model). Each change is one write transaction that checks the naming and hierarchy rules
/// before writing anything, and returns exact Undo and Redo states (`TagChange`). A refused change
/// throws a `TagError` and writes nothing; a failure part-way rolls the whole transaction back.
///
/// The first change of a session backs the library up first, like any other change
/// (`DeferredWriteDatabase`); tag changes make no backups of their own.
extension Library {
    // MARK: - Reading

    /// Every tag with its aliases and parent links.
    public func tagGraph() async throws -> TagGraph {
        try await database.read(TagGraph.load)
    }

    /// For each tag with files, how many indexed files it finds: its own files and its subtags'
    /// files, each counted once (what selecting the tag shows). Ignored files aren't counted.
    ///
    /// Counting every tag reads every assignment (about 1.3 s for a million on an M-series Mac), so
    /// it is meant for opening a library; after a change, count only the tags it touched and their
    /// ancestors (`only`), which returns those tags with 0 for the ones without files.
    public func tagFileCounts(only ids: Set<Int64>? = nil) async throws -> [Int64: Int] {
        try await database.read { db in
            let ignored = try Int.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM files WHERE status = 'ignored')") == 1
            let join = ignored ? "JOIN files f ON f.id = ft.file_id AND f.status <> 'ignored'" : ""
            let parents = try Set(Int64.fetchAll(db, sql: "SELECT DISTINCT parent_id FROM tag_edges"))
            let subtree = try db.makeStatement(sql: """
                SELECT COUNT(DISTINCT ft.file_id) FROM file_tags ft \(join)
                WHERE ft.tag_id = ?1 OR ft.tag_id IN (SELECT descendant_id FROM tag_closure WHERE ancestor_id = ?1)
                """)
            var counts: [Int64: Int] = [:]
            if let ids {
                let direct = try db.makeStatement(sql: "SELECT COUNT(*) FROM file_tags ft \(join) WHERE ft.tag_id = ?")
                for id in ids {
                    counts[id] = try Int.fetchOne(parents.contains(id) ? subtree : direct, arguments: [id]) ?? 0
                }
                return counts
            }
            // Direct counts in one pass over the tag index; a tag with subtags is then counted over the
            // union of its subtree's files. Leaf tags, the most common, cost nothing more.
            for row in try Row.fetchAll(db, sql: "SELECT ft.tag_id, COUNT(*) FROM file_tags ft \(join) GROUP BY ft.tag_id") {
                counts[row[0]] = row[1]
            }
            for parent in parents {
                counts[parent] = try Int.fetchOne(subtree, arguments: [parent]) ?? 0
            }
            return counts.filter { $0.value > 0 }
        }
    }

    /// For each tag on any of the given files, how many of them have it (directly). One query,
    /// through the `(file_id, tag_id)` primary key, whatever the number of files.
    public func tagCounts(forFiles ids: [Int64]) async throws -> [Int64: Int] {
        guard !ids.isEmpty else { return [:] }
        let json = TagRestorePoint.json(ids)
        return try await database.read { db in
            var counts: [Int64: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT tag_id, COUNT(*) FROM file_tags WHERE file_id IN (SELECT value FROM json_each(?)) GROUP BY tag_id
                """, arguments: [json]) {
                counts[row[0]] = row[1]
            }
            return counts
        }
    }

    /// The ids of indexed files at these locations (files dropped from the Finder or the results).
    /// Locations that aren't indexed files of this library are skipped.
    public func fileIDs(at urls: [URL]) async throws -> [Int64] {
        let roots = try await roots().filter { $0.status == .online }
        var pairs: [(Int64, String)] = []
        for url in urls {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            for root in roots {
                let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
                if path.hasPrefix(base) {
                    pairs.append((root.id, String(path.dropFirst(base.count))))
                    break
                }
            }
        }
        guard !pairs.isEmpty else { return [] }
        let candidates = pairs
        return try await database.read { db in
            let statement = try db.makeStatement(sql: "SELECT id FROM files WHERE root_id = ? AND rel_path = ? AND status <> 'ignored'")
            return try candidates.compactMap { try Int64.fetchOne(statement, arguments: [$0.0, $0.1]) }
        }
    }

    /// What `deleteTag` would do.
    public func tagDeletionImpact(_ id: Int64) async throws -> TagDeletionImpact {
        try await database.read { db in
            let graph = try TagGraph.load(db)
            guard let tag = graph[id] else { throw TagError.notFound(id) }
            let counts = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS files,
                       COALESCE(SUM(NOT EXISTS (SELECT 1 FROM file_tags o WHERE o.file_id = ft.file_id AND o.tag_id <> ft.tag_id)), 0) AS alone
                FROM file_tags ft WHERE ft.tag_id = ?
                """, arguments: [id])!
            return TagDeletionImpact(
                name: tag.name,
                childNames: (graph.children[id] ?? []).compactMap { graph[$0]?.name },
                newParentName: graph.primaryParent(of: id).flatMap { graph[$0]?.name },
                fileCount: counts["files"],
                filesLeftUntagged: counts["alone"]
            )
        }
    }

    // MARK: - Creating and editing

    /// Creates a tag, at the top level or under `parent`. Its name must be unique among the tags with
    /// the same `disambiguatedBy` (nil: among all tags that aren't disambiguated), names and aliases
    /// alike.
    public func createTag(named name: String, parent: Int64? = nil, color: String? = nil,
                          disambiguatedBy: Int64? = nil) async throws -> TagChange {
        let name = try Self.normalizedName(name)
        try Self.checkColor(color)
        return try await database.write { db in
            if let parent { try Self.requireTag(parent, db) }
            if let disambiguatedBy { try Self.requireTag(disambiguatedBy, db) }
            try Self.checkName(name, for: nil, namespace: disambiguatedBy, db)
            // An explicit id from the high-water mark: never one a deleted tag had (saved searches
            // may still name it), even after Undo removed the tag again.
            let id = try IDHighWater.next(.tags, db)
            try db.execute(sql: """
                INSERT INTO tags (id, name, color, disambig_parent_id, created_at) VALUES (?, ?, ?, ?, ?)
                """, arguments: [id, name, color, disambiguatedBy, Date.now.unixMilliseconds])
            try db.execute(sql: "INSERT INTO tag_closure (ancestor_id, descendant_id, depth) VALUES (?, ?, 0)", arguments: [id, id])
            if let parent {
                try db.execute(sql: "INSERT INTO tag_edges (parent_id, child_id) VALUES (?, ?)", arguments: [parent, id])
                try Self.rebuildClosure(of: [id], db)
            }
            // Before, the tag didn't exist: nothing referred to it.
            let before = TagRestorePoint(tagIDs: [id], structureIDs: [id])
            let after = try TagRestorePoint.capture(.init(tags: [id], structure: [id]), in: db)
            return TagChange(undo: before, redo: after, tagID: id, changedAssignments: 0)
        }
    }

    /// Renames a tag. Renaming onto another tag's name or alias is refused with that tag as the
    /// merge candidate. A new name equal to one of the tag's own aliases drops that alias.
    public func renameTag(_ id: Int64, to name: String) async throws -> TagChange {
        let name = try Self.normalizedName(name)
        return try await change(scope: { _ in .init(tags: [id]) }) { db in
            let namespace = try Self.requireTag(id, db).disambig
            try Self.checkName(name, for: id, namespace: namespace, db)
            try db.execute(sql: "UPDATE tags SET name = ? WHERE id = ?", arguments: [name, id])
            let key = TagName.key(name)
            for alias in try String.fetchAll(db, sql: "SELECT alias FROM tag_aliases WHERE tag_id = ?", arguments: [id])
            where TagName.key(alias) == key {
                try db.execute(sql: "DELETE FROM tag_aliases WHERE tag_id = ? AND alias = ?", arguments: [id, alias])
            }
            return (id, 0)
        }
    }

    /// Sets or clears a tag's colour (a `TagColor` name).
    public func setTagColor(_ id: Int64, to color: String?) async throws -> TagChange {
        try Self.checkColor(color)
        return try await change(scope: { _ in .init(tags: [id]) }) { db in
            try Self.requireTag(id, db)
            try db.execute(sql: "UPDATE tags SET color = ? WHERE id = ?", arguments: [color, id])
            return (id, 0)
        }
    }

    /// Replaces a tag's aliases. Each is normalised like a name; one equal to the tag's own name is
    /// left out, as are repeats. One equal to another tag's name or alias is refused.
    public func setTagAliases(_ id: Int64, to aliases: [String]) async throws -> TagChange {
        let normalized = try aliases.map(Self.normalizedName)
        return try await change(scope: { _ in .init(tags: [id]) }) { db in
            let (name, namespace) = try Self.requireTag(id, db)
            let kept = try Self.checkAliases(normalized, for: id, name: name, namespace: namespace, db)
            try db.execute(sql: "DELETE FROM tag_aliases WHERE tag_id = ?", arguments: [id])
            for alias in kept {
                try db.execute(sql: "INSERT INTO tag_aliases (tag_id, alias) VALUES (?, ?)", arguments: [id, alias])
            }
            return (id, 0)
        }
    }

    // MARK: - Hierarchy

    /// Moves a tag under `parent`, or to the top level (nil), optionally to a position among its new
    /// siblings (`index`, in the tree's order); without one, it keeps its sort order.
    ///
    /// A move replaces one parent link: the one from `replacing`, or the tag's primary parent.
    /// A tag stored with several parents keeps its other ones; moving it to the top level removes
    /// them all. A move that would put a tag inside itself is refused.
    public func moveTag(_ id: Int64, to parent: Int64?, at index: Int? = nil, replacing oldParent: Int64? = nil) async throws -> TagChange {
        try await change(scope: { db in
            let graph = try TagGraph.load(db)
            var tags: [Int64] = [id]
            if index != nil { tags += graph.siblings(under: parent) }
            return .init(tags: tags, structure: Array(try Self.subtree(of: id, db)))
        }) { db in
            let graph = try TagGraph.load(db)
            guard let tag = graph[id] else { throw TagError.notFound(id) }
            if let parent {
                guard let parentTag = graph[parent] else { throw TagError.notFound(parent) }
                if try parent == id || Self.subtree(of: id, db).contains(parent) {
                    throw TagError.cycle(tag: tag.name, parent: parentTag.name)
                }
            }
            let currentParents = graph.parents[id] ?? []
            if let parent {
                if !currentParents.contains(parent) {
                    if let replaced = oldParent ?? currentParents.first {
                        try db.execute(sql: "DELETE FROM tag_edges WHERE parent_id = ? AND child_id = ?", arguments: [replaced, id])
                    }
                    try db.execute(sql: "INSERT INTO tag_edges (parent_id, child_id) VALUES (?, ?)", arguments: [parent, id])
                } else if let replaced = oldParent, replaced != parent {
                    // Already also under the new parent: only the link it was moved from goes.
                    try db.execute(sql: "DELETE FROM tag_edges WHERE parent_id = ? AND child_id = ?", arguments: [replaced, id])
                }
            } else {
                try db.execute(sql: "DELETE FROM tag_edges WHERE child_id = ?", arguments: [id])
            }
            try Self.rebuildClosure(of: Self.subtree(of: id, db), db)
            if let index {
                // Number the new siblings 1, 2, 3… in the requested order.
                let after = try TagGraph.load(db)
                var order = after.siblings(under: parent).filter { $0 != id }
                order.insert(id, at: min(max(index, 0), order.count))
                let update = try db.makeStatement(sql: "UPDATE tags SET sort_order = ? WHERE id = ? AND sort_order IS NOT ?")
                for (position, sibling) in order.enumerated() {
                    try update.execute(arguments: [Double(position + 1), sibling, Double(position + 1)])
                }
            }
            return (id, 0)
        }
    }

    // MARK: - Deleting and merging

    /// Deletes a tag (D7): only its own assignments go; its children move to its parent (or the top
    /// level) with their files; files are never given another tag. One transaction.
    ///
    /// Tags told apart by this one (`disambiguatedBy`) are told apart by its parent instead, or by
    /// nothing at the top level; if that would leave two with the same name, the delete is refused.
    public func deleteTag(_ id: Int64) async throws -> TagChange {
        try await deleteTag(id, beforeCommit: { _ in })
    }

    /// `deleteTag`, with a hook that runs after the delete and before the commit (tests use it to
    /// fail part-way).
    func deleteTag(_ id: Int64, beforeCommit: @escaping @Sendable (Database) throws -> Void) async throws -> TagChange {
        try await change(scope: { db in
            let graph = try TagGraph.load(db)
            let pointing = graph.tags.values.filter { $0.disambiguationParentID == id }.map(\.id)
            return .init(tags: [id] + (graph.children[id] ?? []) + pointing,
                         structure: Array(try Self.subtree(of: id, db)),
                         assignmentTags: [id])
        }) { db in
            let graph = try TagGraph.load(db)
            guard graph[id] != nil else { throw TagError.notFound(id) }
            let newParent = graph.primaryParent(of: id)
            try Self.repointDisambiguation(from: id, to: newParent, graph: graph, db)
            let children = graph.children[id] ?? []
            for child in children {
                // A child the deleted tag's parent already has, or that has other parents, keeps them.
                if let newParent, newParent != child {
                    try db.execute(sql: "INSERT OR IGNORE INTO tag_edges (parent_id, child_id) VALUES (?, ?)", arguments: [newParent, child])
                }
            }
            let subtree = try Self.subtree(of: id, db).subtracting([id])
            let assignments = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file_tags WHERE tag_id = ?", arguments: [id]) ?? 0
            // The schema's cascades remove the tag's aliases, links, closure rows and assignments.
            try db.execute(sql: "DELETE FROM tags WHERE id = ?", arguments: [id])
            try Self.rebuildClosure(of: subtree, db)
            try beforeCommit(db)
            return (nil, assignments)
        }
    }

    /// Merges `source` into `target`: the target gets the source's files (keeping when each was
    /// tagged), children and aliases, and the source's name as an alias; then the source is deleted.
    /// Aliases the target already has, or that would collide with another tag, are dropped.
    public func mergeTag(_ source: Int64, into target: Int64) async throws -> TagChange {
        try await change(scope: { db in
            let graph = try TagGraph.load(db)
            let pointing = graph.tags.values.filter { $0.disambiguationParentID == source }.map(\.id)
            return .init(tags: [source, target] + (graph.children[source] ?? []) + pointing,
                         structure: Array(try Self.subtree(of: source, db)),
                         assignmentTags: [source, target])
        }) { db in
            let graph = try TagGraph.load(db)
            guard let sourceTag = graph[source] else { throw TagError.notFound(source) }
            guard let targetTag = graph[target], source != target else { throw TagError.notFound(target) }
            if try Self.subtree(of: source, db).contains(target) {
                throw TagError.cycle(tag: sourceTag.name, parent: targetTag.name)
            }
            try Self.repointDisambiguation(from: source, to: target, graph: graph, db)
            try db.execute(sql: """
                INSERT OR IGNORE INTO file_tags (file_id, tag_id, added_at)
                SELECT file_id, ?, added_at FROM file_tags WHERE tag_id = ?
                """, arguments: [target, source])
            let moved = db.changesCount
            for child in graph.children[source] ?? [] {
                try db.execute(sql: "INSERT OR IGNORE INTO tag_edges (parent_id, child_id) VALUES (?, ?)", arguments: [target, child])
            }
            // The source's name and aliases become the target's aliases, where they are free.
            var aliases = targetTag.aliases
            var keys = Set([TagName.key(targetTag.name)] + aliases.map(TagName.key))
            let others = try Self.namespaceEntries(targetTag.disambiguationParentID, excluding: [source, target], db)
            for alias in [sourceTag.name] + sourceTag.aliases {
                let key = TagName.key(alias)
                guard !keys.contains(key), others[key] == nil else { continue }
                keys.insert(key)
                aliases.append(alias)
            }
            let subtree = try Self.subtree(of: source, db).subtracting([source])
            try db.execute(sql: "DELETE FROM tags WHERE id = ?", arguments: [source])
            try db.execute(sql: "DELETE FROM tag_aliases WHERE tag_id = ?", arguments: [target])
            for alias in aliases {
                try db.execute(sql: "INSERT INTO tag_aliases (tag_id, alias) VALUES (?, ?)", arguments: [target, alias])
            }
            try Self.rebuildClosure(of: subtree, db)
            return (target, moved)
        }
    }

    // MARK: - Assigning

    /// Gives every file every tag. Files that already have a tag keep it (and when it was added);
    /// ids of files no longer in the library are skipped. Returns the number of assignments added.
    public func assignTags(_ tagIDs: [Int64], to fileIDs: [Int64]) async throws -> TagChange {
        let tags = Array(Set(tagIDs)).sorted()
        let files = Array(Set(fileIDs)).sorted()
        return try await change(scope: { _ in .init(assignmentTags: tags, assignmentFiles: files) }) { db in
            for tag in tags { try Self.requireTag(tag, db) }
            try db.execute(sql: """
                INSERT OR IGNORE INTO file_tags (file_id, tag_id, added_at)
                SELECT f.id, t.value, ? FROM json_each(?) AS t CROSS JOIN files AS f
                WHERE f.id IN (SELECT value FROM json_each(?))
                """, arguments: [Date.now.unixMilliseconds, TagRestorePoint.json(tags), TagRestorePoint.json(files)])
            return (tags.count == 1 ? tags[0] : nil, db.changesCount)
        }
    }

    /// Removes the tags from the files. Only those assignments go. Returns the number removed.
    public func removeTags(_ tagIDs: [Int64], from fileIDs: [Int64]) async throws -> TagChange {
        let tags = Array(Set(tagIDs)).sorted()
        let files = Array(Set(fileIDs)).sorted()
        return try await change(scope: { _ in .init(assignmentTags: tags, assignmentFiles: files) }) { db in
            try db.execute(sql: """
                DELETE FROM file_tags
                WHERE tag_id IN (SELECT value FROM json_each(?)) AND file_id IN (SELECT value FROM json_each(?))
                """, arguments: [TagRestorePoint.json(tags), TagRestorePoint.json(files)])
            return (tags.count == 1 ? tags[0] : nil, db.changesCount)
        }
    }

    // MARK: - Undo

    /// Puts back a state captured by a change (its `undo` or `redo`), in one transaction.
    public func restore(_ point: TagRestorePoint) async throws {
        try await database.write { db in try point.restore(in: db) }
    }

    // MARK: - Implementation

    /// Runs a change in one write transaction: captures its scope, makes the change, captures the
    /// scope again. `body` returns the tag acted on and the number of assignments changed.
    private func change(scope: @escaping @Sendable (Database) throws -> TagRestorePoint.Scope,
                        _ body: @escaping @Sendable (Database) throws -> (Int64?, Int)) async throws -> TagChange {
        try await database.write { db in
            let scope = try scope(db)
            let before = try TagRestorePoint.capture(scope, in: db)
            let (tag, changed) = try body(db)
            let after = try TagRestorePoint.capture(scope, in: db)
            return TagChange(undo: before, redo: after, tagID: tag, changedAssignments: changed)
        }
    }

    private static func normalizedName(_ raw: String) throws -> String {
        do { return try TagName.normalize(raw) } catch { throw TagError.invalidName(error) }
    }

    private static func checkColor(_ color: String?) throws {
        if let color, TagColor(rawValue: color) == nil { throw TagError.invalidColor(color) }
    }

    /// The tag's name and disambiguation, or `notFound`.
    @discardableResult
    private static func requireTag(_ id: Int64, _ db: Database) throws -> (name: String, disambig: Int64?) {
        guard let row = try Row.fetchOne(db, sql: "SELECT name, disambig_parent_id FROM tags WHERE id = ?", arguments: [id]) else {
            throw TagError.notFound(id)
        }
        return (row["name"], row["disambig_parent_id"])
    }

    /// The names and aliases in a namespace (tags with this disambiguation), by key. Names win over
    /// aliases for the same key; among existing duplicates, the lowest id is reported.
    private static func namespaceEntries(_ namespace: Int64?, excluding: Set<Int64>, _ db: Database)
        throws -> [String: (tag: Int64, tagName: String, isAlias: Bool)] {
        var entries: [String: (tag: Int64, tagName: String, isAlias: Bool)] = [:]
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.id, t.name, NULL AS alias FROM tags t WHERE t.disambig_parent_id IS ?1
            UNION ALL
            SELECT t.id, t.name, a.alias FROM tags t JOIN tag_aliases a ON a.tag_id = t.id WHERE t.disambig_parent_id IS ?1
            ORDER BY 1
            """, arguments: [namespace])
        for row in rows {
            let id: Int64 = row["id"]
            guard !excluding.contains(id) else { continue }
            let alias: String? = row["alias"]
            let key = TagName.key(alias ?? row["name"])
            if let current = entries[key], !(current.isAlias && alias == nil) { continue }
            entries[key] = (id, row["name"], alias != nil)
        }
        return entries
    }

    private static func checkName(_ name: String, for id: Int64?, namespace: Int64?, _ db: Database) throws {
        let entries = try namespaceEntries(namespace, excluding: id.map { [$0] } ?? [], db)
        guard let clash = entries[TagName.key(name)] else { return }
        throw clash.isAlias
            ? TagError.nameIsAlias(name: name, of: clash.tag, tagName: clash.tagName)
            : TagError.duplicateName(name: name, existing: clash.tag, existingName: clash.tagName)
    }

    /// The aliases to store: valid, distinct, not the tag's own name, not taken in the namespace.
    private static func checkAliases(_ aliases: [String], for id: Int64, name: String, namespace: Int64?, _ db: Database) throws -> [String] {
        let entries = try namespaceEntries(namespace, excluding: [id], db)
        var keys: Set<String> = [TagName.key(name)]
        var kept: [String] = []
        for alias in aliases {
            let key = TagName.key(alias)
            if let clash = entries[key] {
                throw clash.isAlias
                    ? TagError.aliasIsAlias(alias: alias, of: clash.tag, tagName: clash.tagName)
                    : TagError.aliasIsName(alias: alias, of: clash.tag, tagName: clash.tagName)
            }
            if keys.insert(key).inserted { kept.append(alias) }
        }
        return kept
    }

    /// Tags told apart by `old` are told apart by `new` instead; refused when two of them, or one of
    /// them and a tag already in that namespace, would then have the same name.
    private static func repointDisambiguation(from old: Int64, to new: Int64?, graph: TagGraph, _ db: Database) throws {
        let moving = graph.tags.values.filter { $0.disambiguationParentID == old }.sorted { $0.id < $1.id }
        guard !moving.isEmpty else { return }
        var entries = try namespaceEntries(new, excluding: [old], db)
        for tag in moving {
            for key in Set(([tag.name] + tag.aliases).map(TagName.key)) {
                if entries[key] != nil { throw TagError.disambiguationConflict(name: tag.name) }
                entries[key] = (tag.id, tag.name, false)
            }
        }
        try db.execute(sql: "UPDATE tags SET disambig_parent_id = ? WHERE disambig_parent_id = ?", arguments: [new, old])
    }

    /// The tag and every tag below it, through the stored parent links.
    static func subtree(of id: Int64, _ db: Database) throws -> Set<Int64> {
        try Set(Int64.fetchAll(db, sql: """
            WITH RECURSIVE down(id) AS (
                SELECT ?
                UNION
                SELECT e.child_id FROM tag_edges e JOIN down ON e.parent_id = down.id
            )
            SELECT id FROM down
            """, arguments: [id]))
    }

    /// Recomputes the closure rows of these tags (each must come with its descendants) from the
    /// parent links: every ancestor at its shortest distance, and the tag itself at 0. Closure rows
    /// of other tags are not touched.
    static func rebuildClosure(of ids: some Collection<Int64>, _ db: Database) throws {
        guard !ids.isEmpty else { return }
        let json = TagRestorePoint.json(ids)
        try db.execute(sql: "DELETE FROM tag_closure WHERE descendant_id IN (SELECT value FROM json_each(?))", arguments: [json])
        try db.execute(sql: """
            WITH RECURSIVE up(descendant, ancestor, depth) AS (
                SELECT value, value, 0 FROM json_each(?)
                UNION
                SELECT up.descendant, e.parent_id, up.depth + 1
                FROM up JOIN tag_edges e ON e.child_id = up.ancestor
                WHERE up.depth < 10000
            )
            INSERT INTO tag_closure (ancestor_id, descendant_id, depth)
            SELECT ancestor, descendant, MIN(depth) FROM up GROUP BY descendant, ancestor
            """, arguments: [json])
    }
}
