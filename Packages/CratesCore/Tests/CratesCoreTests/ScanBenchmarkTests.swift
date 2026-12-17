import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Times each stage of a scan on a generated folder:
/// `CRATES_BENCH_CONTENT=<folder> swift test -c release -Xswiftc -enable-testing --filter ScanBenchmarkTests`.
/// Prints one line per stage; asserts nothing about speed.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CRATES_BENCH_CONTENT"] != nil), .serialized)
struct ScanBenchmarkTests {
    static let content = ProcessInfo.processInfo.environment["CRATES_BENCH_CONTENT"] ?? ""

    @Test(arguments: [1, 2, 4, 8, 16])
    func walk(width: Int) async throws {
        let walker = DirectoryWalker(width: width)
        let path = try VolumeLocator.canonicalPath(of: URL(filePath: Self.content))
        var best = Duration.seconds(1_000)
        var files = 0
        for _ in 0..<3 {
            let start = ContinuousClock.now
            files = 0
            for try await listing in walker.listings(under: path) { files += listing.files.count }
            best = min(best, ContinuousClock.now - start)
        }
        print("BENCH walk width=\(width): \(files) files, best of 3 \(best)")
    }

    @Test func stages() async throws {
        try await withTemporaryFolder { folder in
            let path = try VolumeLocator.canonicalPath(of: URL(filePath: Self.content))
            let pool = try DatabaseFactory.openLibraryDatabase(at: folder.appending(path: "library.db"))
            try Migrator.library.migrate(pool)
            let library = Library(summary: ScanComparisonTests.summary, database: pool)
            let root = try await library.addRoot(at: URL(filePath: path))
            let clock = ContinuousClock()

            var start = clock.now
            var found: [DiscoveredFile] = []
            for try await listing in DirectoryWalker().listings(under: path) { found += listing.files }
            print("BENCH walk: \(found.count) files \(clock.now - start)")

            start = clock.now
            var detector = ChangeDetector(indexed: [])
            for file in found { detector.observe(file) }
            let plan = detector.plan()
            print("BENCH detect (empty index): \(clock.now - start)")

            start = clock.now
            try await IndexWriter(database: DeferredWriteDatabase(writable: pool)).apply(plan, rootID: root.id)
            print("BENCH write \(plan.additions.count) additions: \(clock.now - start)")

            start = clock.now
            let indexed = try await pool.read { db in
                try Row.fetchAll(db, sql: "SELECT id, rel_path, name, size, mtime, fs_file_id, status FROM files WHERE root_id = ?",
                                 arguments: [root.id]).map { row in
                    IndexedFile(id: row["id"], relativePath: row["rel_path"], name: row["name"], size: row["size"],
                                modified: row["mtime"], fileID: row["fs_file_id"], status: row["status"])
                }
            }
            print("BENCH read index (\(indexed.count) rows): \(clock.now - start)")

            start = clock.now
            var rescan = ChangeDetector(indexed: indexed)
            for file in found { rescan.observe(file) }
            let empty = rescan.plan()
            print("BENCH detect (full index): \(clock.now - start), changes: \(!empty.isEmpty)")

            start = clock.now
            let report = try await library.indexer.scan(rootID: root.id)
            print("BENCH full rescan: \(clock.now - start) (\(report.filesSeen) files)")

            // Folder listings, as the browser asks for them: the root, then its largest subfolder.
            let rootLocation = FolderLocation(rootID: root.id)
            start = clock.now
            let top = try await library.folderContents(of: rootLocation)
            print("BENCH list root: \(clock.now - start) (\(top.subfolders.count) folders, \(top.files.count) files)")
            if let largest = top.subfolders.max(by: { $0.fileCount < $1.fileCount }) {
                start = clock.now
                let contents = try await library.folderContents(of: largest.location)
                print("BENCH list \(largest.name) (\(largest.fileCount) files below): \(clock.now - start) "
                    + "(\(contents.subfolders.count) folders, \(contents.files.count) files)")
            }
            try pool.close()
        }
    }
}
