import GRDB
import Testing

/// Guards the SQLite features the legacy schema depends on. GRDB links the SQLite that ships with macOS,
/// so these tests fail early if a supported macOS version ever ships one that is too old.
struct SQLiteCapabilityTests {
    @Test func sqliteIsNewEnoughForContentlessDelete() throws {
        let db = try DatabaseQueue() // in-memory database
        let version = try #require(try db.read { try String.fetchOne($0, sql: "SELECT sqlite_version()") })
        // `contentless_delete=1` on FTS5 tables arrived in SQLite 3.43.0.
        #expect(version.compare("3.43.0", options: .numeric) != .orderedAscending, "SQLite \(version) is older than 3.43.0")
    }

    @Test func fts5TrigramTableSupportsSubstringSearchAndDelete() throws {
        let db = try DatabaseQueue()
        try db.write { db in
            // Same definition as `fts_names` in the legacy schema.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE fts_names USING fts5(
                    name, rel_path, content='', contentless_delete=1, tokenize='trigram'
                );
                INSERT INTO fts_names(rowid, name, rel_path) VALUES (1, 'holiday-beach.jpg', 'trips/2024');
                INSERT INTO fts_names(rowid, name, rel_path) VALUES (2, 'Report Final.pdf', 'work');
                """)
            // Trigram search matches any substring of at least three characters, case-insensitively.
            #expect(try Int64.fetchAll(db, sql: "SELECT rowid FROM fts_names WHERE fts_names MATCH ?", arguments: ["\"beach\""]) == [1])
            #expect(try Int64.fetchAll(db, sql: "SELECT rowid FROM fts_names WHERE fts_names MATCH ?", arguments: ["\"report\""]) == [2])

            try db.execute(sql: "DELETE FROM fts_names WHERE rowid = 1")
            #expect(try Int64.fetchAll(db, sql: "SELECT rowid FROM fts_names WHERE fts_names MATCH ?", arguments: ["\"beach\""]).isEmpty)
        }
    }
}
