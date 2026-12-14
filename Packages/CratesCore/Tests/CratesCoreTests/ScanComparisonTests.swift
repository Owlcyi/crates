import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Entry points for `Tools/legacy-check/compare-scans.sh`, which scans the same generated folder
/// with the legacy Rust scanner and with this one and compares the rows. Off by default; each is
/// switched on by its environment variable and only touches the paths it is given.
struct ScanComparisonTests {
    static let environment = ProcessInfo.processInfo.environment

    /// `CRATES_SCAN_DB=<new library.db> CRATES_SCAN_CONTENT=<folder>`: makes a bare library database
    /// (as `legacy-check scan` does), adds the folder and scans it. Counters go to `<db>.report`.
    @Test(.enabled(if: environment["CRATES_SCAN_DB"] != nil && environment["CRATES_SCAN_CONTENT"] != nil))
    func scansAFolderIntoANewLibraryDatabase() async throws {
        let databaseURL = URL(filePath: Self.environment["CRATES_SCAN_DB"]!)
        try #require(!FileManager.default.fileExists(atPath: databaseURL.path), "Give a library.db that doesn't exist yet")
        let pool = try DatabaseFactory.openLibraryDatabase(at: databaseURL)
        try Migrator.library.migrate(pool)
        let library = Library(summary: Self.summary, database: pool)
        let root = try await library.addRoot(at: URL(filePath: Self.environment["CRATES_SCAN_CONTENT"]!, directoryHint: .isDirectory))
        let report = try await library.indexer.scan(rootID: root.id)
        try Self.write([report], next: databaseURL)
    }

    /// `CRATES_RESCAN_DB=<existing library.db>`: scans every root of a library database, for instance
    /// one the legacy scanner wrote. The database is backed up first, as the app would. Counters go to `<db>.report`.
    @Test(.enabled(if: environment["CRATES_RESCAN_DB"] != nil))
    func rescansAnExistingLibraryDatabase() async throws {
        let databaseURL = URL(filePath: Self.environment["CRATES_RESCAN_DB"]!)
        try #require(FileManager.default.fileExists(atPath: databaseURL.path))
        try DatabaseBackup.ensureRecentBackup(of: databaseURL, in: databaseURL.deletingLastPathComponent().appending(path: "backups"), prefix: "library")
        let pool = try DatabaseFactory.openLibraryDatabase(at: databaseURL)
        try Migrator.library.migrate(pool)
        let library = Library(summary: Self.summary, database: pool)
        var reports: [ScanProgress] = []
        for root in try await library.roots() {
            reports.append(try await library.indexer.scan(rootID: root.id))
        }
        try Self.write(reports, next: databaseURL)
    }

    static let summary = LibrarySummary(id: UUID(), name: "Comparison", createdAt: .now, lastOpenedAt: nil,
                                        status: .available(fileCount: 0, tagCount: 0))

    static func write(_ reports: [ScanProgress], next databaseURL: URL) throws {
        let lines = reports.map { report in
            "root=\(report.rootID) phase=\(report.phase) scanned=\(report.filesSeen) added=\(report.added) "
                + "updated=\(report.updated) relinked=\(report.relinked) missing=\(report.missing) "
                + "unreadable_folders=\(report.unreadableFolders) skipped=\(report.skippedEntries) "
                + "elapsed_ms=\(report.elapsed.components.seconds * 1000 + report.elapsed.components.attoseconds / 1_000_000_000_000_000)"
        }
        try (lines.joined(separator: "\n") + "\n").write(to: URL(filePath: databaseURL.path + ".report"), atomically: true, encoding: .utf8)
    }
}

/// Builds a data directory for trying the app by hand:
/// `CRATES_DEMO_DATA=<new folder> CRATES_DEMO_CONTENT=<folder> swift test --filter writesADemoDataDirectory`.
/// A copy of the Tauri fixture (its "Fixture Photos" root is on a volume that isn't connected) with
/// the content folder added to that library and scanned.
@Test(.enabled(if: ProcessInfo.processInfo.environment["CRATES_DEMO_DATA"] != nil && ProcessInfo.processInfo.environment["CRATES_DEMO_CONTENT"] != nil))
func writesADemoDataDirectory() async throws {
    let environment = ProcessInfo.processInfo.environment
    let data = URL(filePath: environment["CRATES_DEMO_DATA"]!, directoryHint: .isDirectory)
    try #require(!FileManager.default.fileExists(atPath: data.path), "Give a folder that doesn't exist yet")
    try FileManager.default.copyItem(at: LegacyCompatibilityTests.fixture, to: data)
    let library = try LibraryRegistry(dataDirectory: data).openLibrary(id: LegacyCompatibilityTests.photosID)
    _ = try await library.addRoot(at: URL(filePath: environment["CRATES_DEMO_CONTENT"]!, directoryHint: .isDirectory))
    for root in try await library.roots() { try await library.indexer.scan(rootID: root.id) }
}
