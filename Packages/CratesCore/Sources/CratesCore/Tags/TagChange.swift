import Foundation
import GRDB

/// Why a tag change was refused. Nothing was written.
public enum TagError: Error, Equatable, Sendable {
    case notFound(Int64)
    case invalidName(TagName.Problem)
    /// Another tag (same disambiguation) already has this name. It can be merged into.
    case duplicateName(name: String, existing: Int64, existingName: String)
    /// The name is an alias of another tag. That tag can be merged into.
    case nameIsAlias(name: String, of: Int64, tagName: String)
    /// An alias is the name of another tag.
    case aliasIsName(alias: String, of: Int64, tagName: String)
    /// An alias is already an alias of another tag.
    case aliasIsAlias(alias: String, of: Int64, tagName: String)
    /// The tag would end up inside itself.
    case cycle(tag: String, parent: String)
    /// Deleting the tag would leave two tags with the same name it told apart.
    case disambiguationConflict(name: String)
    case invalidColor(String)

    /// The tag the user may merge into instead, when the change collided with one.
    public var mergeCandidate: Int64? {
        switch self {
        case .duplicateName(_, let existing, _): existing
        case .nameIsAlias(_, let of, _): of
        default: nil
        }
    }
}

extension TagError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound:
            String(localized: "The tag no longer exists.")
        case .invalidName(let problem):
            problem.errorDescription
        case .duplicateName(let name, _, let existingName):
            existingName == name
                ? String(localized: "There is already a tag named “\(existingName)”.")
                : String(localized: "“\(name)” is the same name as the tag “\(existingName)”.")
        case .nameIsAlias(let name, _, let tagName):
            String(localized: "“\(name)” is already another name (an alias) of the tag “\(tagName)”.")
        case .aliasIsName(let alias, _, let tagName):
            String(localized: "The alias “\(alias)” is the name of the tag “\(tagName)”.")
        case .aliasIsAlias(let alias, _, let tagName):
            String(localized: "“\(alias)” is already an alias of the tag “\(tagName)”.")
        case .cycle(let tag, let parent):
            String(localized: "“\(tag)” can’t be placed inside “\(parent)”, which is inside it.")
        case .disambiguationConflict(let name):
            String(localized: "Deleting this tag would leave two tags named “\(name)” that it tells apart. Rename one of them first.")
        case .invalidColor(let color):
            String(localized: "“\(color)” isn’t a tag colour.")
        }
    }
}

/// The result of a tag change: the states to return to for Undo and for Redo, both exact.
public struct TagChange: Sendable {
    /// Restores the state before the change.
    public let undo: TagRestorePoint
    /// Restores the state after the change.
    public let redo: TagRestorePoint
    /// The tag the change created or acted on, when there is one.
    public let tagID: Int64?
    /// Assignments added or removed (0 for changes that don't touch files).
    public let changedAssignments: Int

    /// Whether files' tags may differ afterwards, so result sets and the inspector must reload.
    public var affectsFiles: Bool { undo.touchesAssignments }
}

extension TagRestorePoint {
    /// Every tag whose rows, links or assignments the point covers: with their ancestors, the tags
    /// whose file counts restoring it (or making the change) can alter.
    public var touchedTags: Set<Int64> {
        Set(tagIDs).union(structureIDs).union(assignmentTags).union(edges.map(\.parent))
    }
}

/// The exact rows of one part of the tag tables, captured inside a write transaction. Restoring it
/// puts those rows back as they were (same ids, names, dates, links and assignments) and touches
/// nothing outside its scope.
///
/// The scope is three sets: tags whose rows and aliases are kept (`tagIDs`); tags whose parent
/// links and closure rows are kept (`structureIDs`, always closed downwards: a subtree with all its
/// descendants); and assignments, of some tags, to all files or to some files.
public struct TagRestorePoint: Sendable {
    struct Edge: Sendable, Hashable { let parent: Int64; let child: Int64 }
    struct ClosureRow: Sendable, Hashable { let ancestor: Int64; let descendant: Int64; let depth: Int64 }
    struct Alias: Sendable, Hashable { let tag: Int64; let alias: String }
    struct Assignment: Sendable, Hashable { let file: Int64; let tag: Int64; let addedAt: Int64 }

    var tagIDs: [Int64] = []
    /// Rows of the tags in `tagIDs` that existed; the others did not.
    var tagRows: [[DatabaseValue]] = []
    var aliases: [Alias] = []
    var structureIDs: [Int64] = []
    var edges: [Edge] = []
    var closure: [ClosureRow] = []
    var assignmentTags: [Int64] = []
    /// nil: every file.
    var assignmentFiles: [Int64]?
    var assignments: [Assignment] = []

    var touchesAssignments: Bool { !assignmentTags.isEmpty }

    /// What a captured scope looks like.
    struct Scope {
        var tags: [Int64] = []
        var structure: [Int64] = []
        var assignmentTags: [Int64] = []
        var assignmentFiles: [Int64]?
    }

    /// The scope's rows as they are now.
    static func capture(_ scope: Scope, in db: Database) throws -> TagRestorePoint {
        var point = TagRestorePoint()
        point.tagIDs = scope.tags
        point.structureIDs = scope.structure
        point.assignmentTags = scope.assignmentTags
        point.assignmentFiles = scope.assignmentFiles
        if !scope.tags.isEmpty {
            let ids = json(scope.tags)
            point.tagRows = try Row.fetchAll(db, sql: """
                SELECT \(Tag.columns) FROM tags WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id
                """, arguments: [ids]).map { row in row.databaseValues.map { $0 } }
            point.aliases = try Row.fetchAll(db, sql: """
                SELECT tag_id, alias FROM tag_aliases WHERE tag_id IN (SELECT value FROM json_each(?))
                """, arguments: [ids]).map { Alias(tag: $0["tag_id"], alias: $0["alias"]) }
        }
        if !scope.structure.isEmpty {
            let ids = json(scope.structure)
            point.edges = try Row.fetchAll(db, sql: """
                SELECT parent_id, child_id FROM tag_edges
                WHERE child_id IN (SELECT value FROM json_each(?1)) OR parent_id IN (SELECT value FROM json_each(?1))
                """, arguments: [ids]).map { Edge(parent: $0["parent_id"], child: $0["child_id"]) }
            point.closure = try Row.fetchAll(db, sql: """
                SELECT ancestor_id, descendant_id, depth FROM tag_closure
                WHERE descendant_id IN (SELECT value FROM json_each(?1)) OR ancestor_id IN (SELECT value FROM json_each(?1))
                """, arguments: [ids]).map { ClosureRow(ancestor: $0["ancestor_id"], descendant: $0["descendant_id"], depth: $0["depth"]) }
        }
        if !scope.assignmentTags.isEmpty {
            let tags = json(scope.assignmentTags)
            let rows: [Row]
            if let files = scope.assignmentFiles {
                rows = try Row.fetchAll(db, sql: """
                    SELECT file_id, tag_id, added_at FROM file_tags
                    WHERE file_id IN (SELECT value FROM json_each(?)) AND tag_id IN (SELECT value FROM json_each(?))
                    """, arguments: [json(files), tags])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT file_id, tag_id, added_at FROM file_tags WHERE tag_id IN (SELECT value FROM json_each(?))
                    """, arguments: [tags])
            }
            point.assignments = rows.map { Assignment(file: $0["file_id"], tag: $0["tag_id"], addedAt: $0["added_at"]) }
        }
        return point
    }

    /// Replaces the scope's current rows with the captured ones. Assignments to files that were
    /// removed from the library since are skipped.
    func restore(in db: Database) throws {
        // Rows are put back in any order; links are checked when the transaction commits.
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        let existing = Set(tagRows.compactMap { $0.first.flatMap { Int64.fromDatabaseValue($0) } })
        let absent = tagIDs.filter { !existing.contains($0) }
        if !absent.isEmpty {
            try db.execute(sql: "DELETE FROM tags WHERE id IN (SELECT value FROM json_each(?))", arguments: [Self.json(absent)])
        }
        // An upsert, not INSERT OR REPLACE: replacing would delete the row first, and the cascade would
        // take the tag's assignments and links with it.
        let upsert = try db.makeStatement(sql: """
            INSERT INTO tags (\(Tag.columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, short_name = excluded.short_name,
                color = excluded.color, icon = excluded.icon, is_category = excluded.is_category,
                is_hidden = excluded.is_hidden, disambig_parent_id = excluded.disambig_parent_id,
                sort_order = excluded.sort_order, created_at = excluded.created_at
            """)
        for row in tagRows {
            try upsert.execute(arguments: StatementArguments(row))
        }
        if !tagIDs.isEmpty {
            try db.execute(sql: "DELETE FROM tag_aliases WHERE tag_id IN (SELECT value FROM json_each(?))", arguments: [Self.json(tagIDs)])
            let insert = try db.makeStatement(sql: "INSERT INTO tag_aliases (tag_id, alias) VALUES (?, ?)")
            for alias in aliases { try insert.execute(arguments: [alias.tag, alias.alias]) }
        }
        if !structureIDs.isEmpty {
            let ids = Self.json(structureIDs)
            try db.execute(sql: """
                DELETE FROM tag_edges
                WHERE child_id IN (SELECT value FROM json_each(?1)) OR parent_id IN (SELECT value FROM json_each(?1))
                """, arguments: [ids])
            try db.execute(sql: """
                DELETE FROM tag_closure
                WHERE descendant_id IN (SELECT value FROM json_each(?1)) OR ancestor_id IN (SELECT value FROM json_each(?1))
                """, arguments: [ids])
            let edge = try db.makeStatement(sql: "INSERT INTO tag_edges (parent_id, child_id) VALUES (?, ?)")
            for row in edges { try edge.execute(arguments: [row.parent, row.child]) }
            let closureRow = try db.makeStatement(sql: "INSERT INTO tag_closure (ancestor_id, descendant_id, depth) VALUES (?, ?, ?)")
            for row in closure { try closureRow.execute(arguments: [row.ancestor, row.descendant, row.depth]) }
        }
        if !assignmentTags.isEmpty {
            let tags = Self.json(assignmentTags)
            if let files = assignmentFiles {
                try db.execute(sql: """
                    DELETE FROM file_tags
                    WHERE file_id IN (SELECT value FROM json_each(?)) AND tag_id IN (SELECT value FROM json_each(?))
                    """, arguments: [Self.json(files), tags])
            } else {
                try db.execute(sql: "DELETE FROM file_tags WHERE tag_id IN (SELECT value FROM json_each(?))", arguments: [tags])
            }
            let insert = try db.makeStatement(sql: """
                INSERT OR IGNORE INTO file_tags (file_id, tag_id, added_at)
                SELECT ?1, ?2, ?3 WHERE EXISTS (SELECT 1 FROM files WHERE id = ?1)
                """)
            for row in assignments { try insert.execute(arguments: [row.file, row.tag, row.addedAt]) }
        }
    }

    static func json(_ ids: some Sequence<Int64>) -> String {
        "[" + ids.map(String.init).joined(separator: ",") + "]"
    }
}
