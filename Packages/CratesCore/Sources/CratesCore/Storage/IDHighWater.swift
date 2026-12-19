import Foundation
import GRDB

/// Ids that are never given out twice (ARCHITECTURE.md, S7 notes: id reuse).
///
/// Tags, roots and collections have `INTEGER PRIMARY KEY` ids without AUTOINCREMENT, so SQLite
/// gives a new row `MAX(id) + 1`: deleting the newest row frees its id for the next one. Anything
/// that keeps an id across changes (a saved search naming a tag, an Undo in another window) could
/// then reach a different row. The v2 schema can't change, so Crates keeps one mark per table in the
/// existing `meta` key-value table (`crates.next_<table>_id`), raised in the same transaction as
/// each insert, and inserts with an explicit id at or above it.
///
/// The mark only rises. Undo and Redo put back rows with the ids they had (all below the mark)
/// and never write the mark. Rows written by other tools (the legacy app adds roots) can still take
/// a freed id; what keeps ids for long also checks identity (S7.3).
enum IDHighWater {
    enum Table: String, CaseIterable, Sendable {
        case tags, roots, collections
    }

    static func key(_ table: Table) -> String { "crates.next_\(table.rawValue)_id" }

    /// The id for a new row of `table`: never one given out before by Crates (since the mark was
    /// started) and never one in use. Raises the mark past it. Call inside the inserting transaction.
    static func next(_ table: Table, _ db: Database) throws -> Int64 {
        let id = try floor(table, db)
        try store(id + 1, table, db)
        return id
    }

    /// Starts or raises the mark so that every id now in use is below it (for when ids are about
    /// to be kept: saving a search). Never lowers it.
    static func cover(_ table: Table, _ db: Database) throws {
        let floor = try floor(table, db)
        if try stored(table, db) != floor { try store(floor, table, db) }
    }

    /// The mark, or nil before Crates first started it in this library.
    static func stored(_ table: Table, _ db: Database) throws -> Int64? {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key(table)]).flatMap { Int64($0) }
    }

    private static func floor(_ table: Table, _ db: Database) throws -> Int64 {
        let highest = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(id), 0) FROM \(table.rawValue)") ?? 0
        return max(try stored(table, db) ?? 0, highest + 1)
    }

    private static func store(_ value: Int64, _ table: Table, _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """, arguments: [key(table), String(value)])
    }
}
