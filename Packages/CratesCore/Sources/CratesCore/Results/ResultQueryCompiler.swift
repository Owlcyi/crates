import Foundation
import GRDB

/// Turns a `ResultQuery` into one parameterised SQL statement that returns the matching file ids
/// in order. Values are always bound, never spliced into the SQL text.
///
/// Choices backed by measurements at 250 000 files (see ARCHITECTURE.md, Search architecture):
/// - Orders use SQLite's sorter (`+0` stops the planner from walking an index row by row, which was
///   3.5× slower for whole-library date orders).
/// - Untagged is an `EXCEPT` (50 ms), not `NOT EXISTS` (408 ms).
/// - The name filter uses the trigram index `fts_names` for three characters or more; shorter text
///   (which a trigram index can't answer) falls back to `LIKE` on `files.name`.
enum ResultQueryCompiler {
    struct Statement {
        let sql: String
        let arguments: StatementArguments
    }

    /// A `.search` source must be prepared first (`SearchPlan.prepare`): its tag ids must exist.
    static func compile(_ query: ResultQuery, searchPlan: SearchPlan = .sets) -> Statement {
        var conditions = ["f.status <> 'ignored'"]
        var arguments = StatementArguments()
        // A collection's files come from its memberships (primary key range), which also give
        // Collection Order.
        var from = "files f"

        switch query.source {
        case .allFiles:
            break
        case .untagged:
            conditions.append("f.id IN (SELECT id FROM files WHERE status <> 'ignored' EXCEPT SELECT file_id FROM file_tags)")
        case .recentlyAdded(let since):
            conditions.append("f.added_at >= ?")
            arguments += [since.unixMilliseconds]
        case .unavailable:
            conditions.append("f.status IN ('missing', 'offline')")
        case .folder(let location):
            // Everything below "P/" sorts between "P/" and "P0" byte for byte ("0" follows "/"), which
            // the unique (root_id, rel_path) index answers as a range; then only direct children.
            conditions.append("f.root_id = ?")
            arguments += [location.rootID]
            if !location.isRoot {
                conditions.append("f.rel_path >= ? AND f.rel_path < ?")
                arguments += [location.path + "/", location.path + "0"]
            }
            // SQLite's substr and instr count characters (code points), not bytes.
            let start = location.isRoot ? 1 : location.path.unicodeScalars.count + 2
            conditions.append("instr(substr(f.rel_path, ?), '/') = 0")
            arguments += [start]
        case .files(let ids):
            conditions.append("f.id IN (SELECT value FROM json_each(?))")
            arguments += [jsonArray(ids)]
        case .tag(let id):
            // Through `file_tags_by_tag` for the tag and each descendant in `tag_closure` (whose
            // self row is not relied on: data written by other tools may lack it).
            conditions.append("""
                f.id IN (SELECT file_id FROM file_tags WHERE tag_id = ?
                         OR tag_id IN (SELECT descendant_id FROM tag_closure WHERE ancestor_id = ?))
                """)
            arguments += [id, id]
        case .search(let search):
            for (condition, values) in searchConditions(search, plan: searchPlan) {
                conditions.append(condition)
                arguments += values
            }
        case .collection(let id):
            from = "collection_items ci JOIN files f ON f.id = ci.file_id"
            conditions.insert("ci.collection_id = ?", at: 0)
            arguments = [id] + arguments
        }

        if let filter = nameFilter(query.nameFilter) {
            conditions.append(filter.condition)
            arguments += filter.arguments
        }

        let inCollection = if case .collection = query.source { true } else { false }
        let sql = "SELECT f.id FROM \(from) WHERE " + conditions.joined(separator: " AND ") + " ORDER BY "
            + order(query.sort, inCollection: inCollection)
        return Statement(sql: sql, arguments: arguments)
    }

    /// A faster plan for the commonest large queries, or nil when there is none: the whole library
    /// (or what was recently added, by date added), without a filter, in an order an index already
    /// holds. Reading only the index (`files_by_name`, `files_by_mtime`, `files_by_added`,
    /// `files_by_size`) takes 4–15 ms at 250 000 files, against 45–140 ms for the general plan,
    /// which must visit every row to check its status. The ids it returns include ignored files;
    /// the caller removes those (`ignoredIDs`, usually none). Same order as `compile`: an index
    /// puts NULLs first ascending and last descending, as the general plan's `COALESCE(…, -1)` does.
    static func indexScan(_ query: ResultQuery) -> Statement? {
        guard nameFilter(query.nameFilter) == nil else { return nil }
        let direction = query.sort.ascending ? "ASC" : "DESC"
        let index: String, order: String
        switch query.sort.field {
        case .name: (index, order) = ("files_by_name", "name COLLATE NOCASE \(direction), id \(direction)")
        case .dateModified: (index, order) = ("files_by_mtime", "mtime \(direction), id \(direction)")
        case .dateAdded: (index, order) = ("files_by_added", "added_at \(direction), id \(direction)")
        case .size: (index, order) = ("files_by_size", "size \(direction), id \(direction)")
        case .kind, .collectionOrder: return nil
        }
        switch query.source {
        case .allFiles:
            return Statement(sql: "SELECT id FROM files INDEXED BY \(index) ORDER BY \(order)", arguments: [])
        case .search(let search) where search.isEmpty:
            // An empty search matches every file: the same fast plan as All Files.
            return Statement(sql: "SELECT id FROM files INDEXED BY \(index) ORDER BY \(order)", arguments: [])
        case .recentlyAdded(let since) where query.sort.field == .dateAdded:
            return Statement(sql: "SELECT id FROM files INDEXED BY files_by_added WHERE added_at >= ? ORDER BY \(order)",
                             arguments: [since.unixMilliseconds])
        default:
            return nil
        }
    }

    static let ignoredIDs = "SELECT id FROM files WHERE status = 'ignored'"

    static func order(_ sort: ResultSort, inCollection: Bool = false) -> String {
        let direction = sort.ascending ? "ASC" : "DESC"
        return switch sort.field {
        // Rows without a position (written by other tools) come last, by file id.
        case .collectionOrder where inCollection:
            "ci.position IS NULL, ci.position \(direction), f.id \(direction)"
        case .collectionOrder: "f.added_at + 0 \(direction), f.id \(direction)"
        case .name: "f.name COLLATE NOCASE \(direction), f.id \(direction)"
        // Kind groups, then names in ascending order inside each group.
        case .kind: "COALESCE(f.kind, 'other') \(direction), f.name COLLATE NOCASE, f.id"
        // Files without a size or date sort as the smallest or oldest.
        case .size: "COALESCE(f.size, -1) + 0 \(direction), f.id \(direction)"
        case .dateModified: "COALESCE(f.mtime, -1) + 0 \(direction), f.id \(direction)"
        case .dateAdded: "f.added_at + 0 \(direction), f.id \(direction)"
        }
    }

    /// The filter condition, or nil for blank text.
    static func nameFilter(_ text: String) -> (condition: String, arguments: StatementArguments)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Names on disk can be precomposed (NFC) or decomposed (NFD); what is typed is usually NFC.
        // Compared as bytes: Swift's `==` calls the two forms equal, so a `Set` would keep only one.
        let nfc = trimmed.precomposedStringWithCanonicalMapping, nfd = trimmed.decomposedStringWithCanonicalMapping
        let forms = nfc.utf8.elementsEqual(nfd.utf8) ? [nfc] : [nfc, nfd]
        if trimmed.unicodeScalars.count >= 3 {
            // An FTS5 phrase: the text in double quotes, inner quotes doubled. A trigram phrase
            // matches any name containing the text, ignoring case (Unicode-aware).
            let phrase = forms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " OR ")
            return ("f.id IN (SELECT rowid FROM fts_names WHERE name MATCH ?)", [phrase])
        }
        let patterns = forms.map { "%" + escapeLike($0) + "%" }
        let condition = "(" + patterns.map { _ in "f.name LIKE ? ESCAPE '\\'" }.joined(separator: " OR ") + ")"
        return (condition, StatementArguments(patterns))
    }

    static func escapeLike(_ text: String) -> String {
        var result = ""
        for character in text {
            if character == "%" || character == "_" || character == "\\" { result.append("\\") }
            result.append(character)
        }
        return result
    }

    static func jsonArray(_ ids: [Int64]) -> String {
        "[" + ids.map(String.init).joined(separator: ",") + "]"
    }
}
