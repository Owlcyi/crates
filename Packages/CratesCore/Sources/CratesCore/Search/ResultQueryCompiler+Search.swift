import Foundation
import GRDB

/// The SQL of a `LibrarySearch`: conditions on `files f`, ANDed with the rest of the query.
/// Every value is bound; lists of ids travel as one JSON array each (`json_each`), so the SQL
/// text depends only on which constraints are set and on the plan, never on the values.
///
/// Each tag term expands through `tag_closure` to the tag and its descendants. Its own id is added
/// too, so a missing self row in data written by other tools changes nothing. Files are kept once
/// however many of their tags match.
///
/// Two plans for a set of terms (measured at 250 000 files; see ARCHITECTURE.md, S6 notes):
/// - **Set** (`f.id IN (SELECT file_id FROM file_tags WHERE tag_id IN …)`): reads only the
///   matching assignments through `file_tags_by_tag`. Its cost grows with them: 0.1 ms for a leaf,
///   23 ms for a tag on 41 000 files, 256 ms for tags on 900 000 assignments.
/// - **Per file** (`EXISTS (… file_id = f.id AND +tag_id IN …)`): checks each file's own few tags
///   against the set of tags. Close to constant, 60–130 ms, so it wins only for very broad terms.
///   The `+` stops SQLite from probing the primary key once per tag (seconds for thousands).
/// `SearchPlan.prepare` chooses per search from a capped count of the matching assignments.
extension ResultQueryCompiler {
    /// How a search's tag terms are evaluated, decided by `prepare` (or forced, in tests).
    struct SearchPlan: Hashable, Sendable {
        var includedPerFile = false
        var excludedPerFile = false
        /// Something the search names is missing and it must not widen: it matches no file.
        var matchesNothing = false

        static let sets = SearchPlan()
        static let perFile = SearchPlan(includedPerFile: true, excludedPerFile: true)

        /// The per-file plan is chosen when the terms' subtrees hold more assignments than this
        /// many per file in the library (measured crossover: about 2).
        static let perFileThreshold = 2

        /// Leaves out tags that no longer exist (so they constrain nothing, as `LibrarySearch`
        /// promises), then chooses each term set's plan. A few milliseconds at most: each count
        /// stops at the threshold.
        static func prepare(_ search: LibrarySearch, _ db: Database) throws -> (LibrarySearch, SearchPlan) {
            var search = search
            var plan = SearchPlan()
            let mentioned = search.includedTags + search.excludedTags
            var existing = Set<Int64>()
            if !mentioned.isEmpty {
                existing = try Set(Int64.fetchAll(db, sql: "SELECT id FROM tags WHERE id IN (SELECT value FROM json_each(?))",
                                                  arguments: [jsonArray(mentioned)]))
            }
            let live = unique(search.includedTags).filter(existing.contains)
            var counted = search
            counted.includedTags = unique(search.includedTags)
            if counted.matchesNothing(liveIncluded: live.count) {
                plan.matchesNothing = true
                return (search, plan)
            }
            guard !mentioned.isEmpty else { return (search, plan) }
            search.includedTags = live
            search.excludedTags = unique(search.excludedTags.filter(existing.contains))

            let files = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(id), 0) FROM files") ?? 0
            let limit = max(files * perFileThreshold, 1)
            func isBroad(_ tags: [Int64]) throws -> Bool {
                let ids = jsonArray(tags)
                let count = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM (SELECT 1 FROM file_tags WHERE tag_id IN (\(subtrees)) LIMIT ?)
                    """, arguments: [ids, ids, limit + 1]) ?? 0
                return count > limit
            }
            // AND of several terms has its own plan (below); a single term or an OR is one set.
            if !search.includedTags.isEmpty && (search.includedTags.count == 1 || search.tagMatch == .any) {
                plan.includedPerFile = try isBroad(search.includedTags)
            }
            if !search.excludedTags.isEmpty {
                plan.excludedPerFile = try isBroad(search.excludedTags)
            }
            return (search, plan)
        }
    }

    /// The conditions for a prepared search: its tag ids exist and are unique (see `prepare`).
    static func searchConditions(_ search: LibrarySearch, plan: SearchPlan) -> [(condition: String, arguments: StatementArguments)] {
        var conditions: [(String, StatementArguments)] = []
        if plan.matchesNothing { return [("0", [])] }

        let included = search.includedTags
        if !included.isEmpty {
            let ids = jsonArray(included)
            if included.count == 1 || search.tagMatch == .any {
                // OR (or a single tag): files with any tag in the union of the terms' subtrees.
                conditions.append((plan.includedPerFile ? "EXISTS (\(perFile))" : "f.id IN (\(fileSet))", [ids, ids]))
            } else {
                // AND: a file must reach every term. Assignments in the terms' subtrees are grouped
                // by file, and the file is kept when they reach every term; a tag below two terms
                // (a child chosen with its parent) counts for both.
                conditions.append(("""
                    f.id IN (SELECT ft.file_id FROM file_tags ft
                             JOIN (SELECT ancestor_id AS term, descendant_id AS tag FROM tag_closure
                                   WHERE ancestor_id IN (SELECT value FROM json_each(?))
                                   UNION SELECT value, value FROM json_each(?)) t
                               ON t.tag = ft.tag_id
                             GROUP BY ft.file_id
                             HAVING COUNT(DISTINCT t.term) = ?)
                    """, [ids, ids, included.count]))
            }
        }

        let excluded = search.excludedTags
        if !excluded.isEmpty {
            let ids = jsonArray(excluded)
            conditions.append((plan.excludedPerFile ? "NOT EXISTS (\(perFile))" : "f.id NOT IN (\(fileSet))", [ids, ids]))
        }

        if !search.kinds.isEmpty {
            let kinds = "[" + search.kinds.map(\.rawValue).sorted().map { "\"\($0)\"" }.joined(separator: ",") + "]"
            conditions.append(("COALESCE(f.kind, 'other') IN (SELECT value FROM json_each(?))", [kinds]))
        }

        if let location = search.location {
            // The folder and everything below it: "P/…" sorts between "P/" and "P0" byte for byte.
            if location.isRoot {
                conditions.append(("f.root_id = ?", [location.rootID]))
            } else {
                conditions.append(("f.root_id = ? AND f.rel_path >= ? AND f.rel_path < ?",
                                   [location.rootID, location.path + "/", location.path + "0"]))
            }
        }

        if let range = search.dateRange {
            let column = switch range.field {
            case .modified: "f.mtime"
            case .created: "f.btime"
            case .added: "f.added_at"
            }
            let (start, end) = range.bounds()
            if let start { conditions.append(("\(column) >= ?", [start.unixMilliseconds])) }
            if let end { conditions.append(("\(column) < ?", [end.unixMilliseconds])) }
        }
        return conditions
    }

    /// The tags in the subtrees of the ids in a JSON array (bound twice).
    private static let subtrees = """
        SELECT descendant_id FROM tag_closure WHERE ancestor_id IN (SELECT value FROM json_each(?)) \
        UNION SELECT value FROM json_each(?)
        """
    private static let fileSet = "SELECT file_id FROM file_tags WHERE tag_id IN (\(subtrees))"
    private static let perFile = "SELECT 1 FROM file_tags ft WHERE ft.file_id = f.id AND +ft.tag_id IN (\(subtrees))"

    static func unique(_ ids: [Int64]) -> [Int64] {
        var seen = Set<Int64>()
        return ids.filter { seen.insert($0).inserted }
    }
}
