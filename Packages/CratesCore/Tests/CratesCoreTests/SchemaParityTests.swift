import Foundation
import Testing
@testable import CratesCore

/// The Tauri app refuses a database whose `user_version` is higher than its own migration count.
/// Until it is retired, the Swift scripts must therefore be exactly the Rust ones: no edits, no additions.
/// This test reads the Rust source itself, so any drift on either side fails here.
struct SchemaParityTests {
    /// `legacy/tauri/crates/core/src/db/schema.rs`, found from this file's location in the repository.
    static let legacySchema = URL(filePath: #filePath)
        .deletingLastPathComponent() // CratesCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // CratesCore
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // repository root
        .appending(path: "legacy/tauri/crates/core/src/db/schema.rs")

    @Test func appScriptsMatchRustVerbatim() throws {
        let (app, _) = try Self.legacyMigrations()
        #expect(app.count == 1)
        #expect(Migrator.app.migrations == app)
    }

    @Test func libraryScriptsMatchRustVerbatim() throws {
        let (_, library) = try Self.legacyMigrations()
        #expect(library.count == 2)
        #expect(Migrator.library.migrations == library)
    }

    /// Each Rust migration is a raw string `r#"<newline>SQL<newline>"#`. Returns the SQL with its
    /// final newline, which is exactly what each `.sql` file holds.
    static func legacyMigrations() throws -> (app: [String], library: [String]) {
        let source = try String(contentsOf: legacySchema, encoding: .utf8)
        let parts = source.components(separatedBy: "pub const LIBRARY_MIGRATIONS")
        try #require(parts.count == 2, "schema.rs no longer has the expected layout")

        let rawString = try Regex(##"r#"\n(.*?)\n"#"##).dotMatchesNewlines()
        func scripts(in text: String) -> [String] {
            text.matches(of: rawString).compactMap { match in
                match.output[1].substring.map { String($0) + "\n" }
            }
        }
        return (scripts(in: parts[0]), scripts(in: parts[1]))
    }
}
