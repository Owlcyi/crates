import Foundation
import GRDB

/// Runs `body` with a new, empty folder under the system temporary directory, then deletes the folder.
/// Databases opened inside `body` must not outlive it.
func withTemporaryFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
    let folder = FileManager.default.temporaryDirectory.appending(path: "CratesTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try await body(folder)
}

/// User tables and virtual tables, without SQLite's internal tables or FTS5's shadow tables.
func tableNames(_ db: Database) throws -> Set<String> {
    try Set(String.fetchAll(db, sql: """
        SELECT name FROM pragma_table_list
        WHERE schema = 'main' AND type IN ('table', 'virtual') AND name NOT LIKE 'sqlite_%'
        """))
}

/// Every object in the schema with its SQL, for comparing two databases' structure.
func schemaObjects(_ db: Database) throws -> [String] {
    try String.fetchAll(db, sql: """
        SELECT type || ' ' || name || ': ' || COALESCE(sql, '') FROM sqlite_master ORDER BY type, name
        """)
}
