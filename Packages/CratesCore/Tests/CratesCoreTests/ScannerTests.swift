import Foundation
import GRDB
import Testing
@testable import CratesCore

/// End-to-end scans of generated folders: a real registry, library, root and `LibraryIndexer`,
/// all inside a temporary folder. Nothing outside it is read or written.
struct ScannerTests {
    // MARK: First scan and rescans

    @Test func firstScanIndexesFilesWithTheirMetadata() async throws {
        try await ScanFixture.run { fixture in
            let modified = Date(timeIntervalSince1970: 1_700_000_000.123_9)
            try fixture.write("Holiday/Beach.JPG", bytes: 5_000, modified: modified)
            try fixture.write("notes.md", "# Notes")
            try fixture.write("Holiday/2024/clip.mov", bytes: 10)
            try fixture.write("README")

            let report = try await fixture.scan()
            #expect(report.phase == .finished)
            #expect(report.filesSeen == 4)
            #expect(report.added == 4)

            let rows = try await fixture.rows()
            #expect(rows.map(\.relativePath) == ["Holiday/2024/clip.mov", "Holiday/Beach.JPG", "README", "notes.md"])
            let beach = try #require(rows.first { $0.name == "Beach.JPG" })
            #expect(beach.ext == "jpg")
            #expect(beach.kind == "image")
            #expect(beach.uti == "public.jpeg")
            #expect(beach.size == 5_000)
            #expect(beach.modified == 1_700_000_000_123) // whole milliseconds, truncated
            #expect(beach.fileID == fixture.inode("Holiday/Beach.JPG"))
            #expect(beach.created != nil)
            #expect(beach.status == "ok")
            #expect(rows.first { $0.name == "README" }?.ext == "")
            #expect(rows.first { $0.name == "README" }?.kind == "other")
            #expect(rows.first { $0.name == "clip.mov" }?.kind == "video")
            #expect(rows.first { $0.name == "notes.md" }?.kind == "document")

            let root = try #require(try await fixture.library.roots().first)
            #expect(root.status == .online)
            #expect(root.fileCount == 4)
            #expect(root.lastScannedAt != nil)
            try await fixture.expectConsistentIndex()
        }
    }

    @Test func rescanningAnUnchangedFolderWritesNothing() async throws {
        try await ScanFixture.run { fixture in
            for index in 0..<50 { try fixture.write("folder \(index % 5)/file \(index).txt", "content \(index)") }
            try await fixture.scan()
            let before = try await fixture.rows()

            let report = try await fixture.scan()
            #expect(report.filesSeen == 50)
            #expect(report.added == 0 && report.updated == 0 && report.relinked == 0 && report.missing == 0)
            #expect(try await fixture.rows() == before) // indexed_at included: no row was touched
        }
    }

    // MARK: Changes

    @Test func anEditedFileIsUpdatedInPlace() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("draft.txt", "first", modified: Date(timeIntervalSince1970: 1_600_000_000))
            try await fixture.scan()
            let before = try #require(try await fixture.rows().first)
            try await fixture.tag(before.id)

            try fixture.write("draft.txt", "second version", modified: Date(timeIntervalSince1970: 1_600_000_100))
            let report = try await fixture.scan()
            #expect(report.updated == 1 && report.added == 0)
            let after = try #require(try await fixture.rows().first)
            #expect(after.id == before.id)
            #expect(after.size == 14)
            #expect(after.modified == 1_600_000_100_000)
            #expect(try await fixture.tagCount(after.id) == 1)
        }
    }

    @Test func aDeletedFileIsMarkedMissingAndComesBackWhenRestored() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("keep.txt")
            try fixture.write("gone.txt", "soon gone")
            try await fixture.scan()
            let gone = try #require(try await fixture.rows().first { $0.name == "gone.txt" })
            try await fixture.tag(gone.id)

            try fixture.remove("gone.txt")
            var report = try await fixture.scan()
            #expect(report.missing == 1)
            #expect(try await fixture.status(of: "gone.txt") == "missing")
            #expect(try await fixture.tagCount(gone.id) == 1) // the row and its tags stay

            report = try await fixture.scan()
            #expect(report.missing == 0) // already missing: not counted again

            try fixture.write("gone.txt", "back again")
            report = try await fixture.scan()
            #expect(report.updated == 1 && report.added == 0)
            let back = try #require(try await fixture.rows().first { $0.name == "gone.txt" })
            #expect(back.id == gone.id && back.status == "ok")
        }
    }

    @Test func aRenamedFileKeepsItsRowTagsAndSearchEntry() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("IMG_0001.heic", bytes: 300)
            try await fixture.scan()
            let original = try #require(try await fixture.rows().first)
            try await fixture.tag(original.id)

            try fixture.move("IMG_0001.heic", to: "Sunset over the bay.heic")
            let report = try await fixture.scan()
            #expect(report.relinked == 1 && report.added == 0 && report.missing == 0)
            let renamed = try #require(try await fixture.rows().first)
            #expect(renamed.id == original.id)
            #expect(renamed.relativePath == "Sunset over the bay.heic")
            #expect(try await fixture.tagCount(renamed.id) == 1)
            #expect(try await fixture.search("Sunset") == [original.id])
            #expect(try await fixture.search("IMG_0001") == [])
            try await fixture.expectConsistentIndex()
        }
    }

    @Test func aMovedFileKeepsItsRow() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("Inbox/report.pdf", bytes: 100)
            try fixture.write("Inbox/other.pdf", bytes: 100)
            try await fixture.scan()
            let original = try #require(try await fixture.rows().first { $0.name == "report.pdf" })

            try fixture.move("Inbox/report.pdf", to: "Archive/2024/report.pdf")
            let report = try await fixture.scan()
            #expect(report.relinked == 1 && report.added == 0 && report.missing == 0)
            let moved = try #require(try await fixture.rows().first { $0.name == "report.pdf" })
            #expect(moved.id == original.id)
            #expect(moved.relativePath == "Archive/2024/report.pdf")
            #expect(try await fixture.search("Archive") == [original.id])
        }
    }

    /// A copy (new file ID) moved to the new place while the original is deleted is still recognised
    /// by name, size and time: this is what copying between volumes and back looks like.
    @Test func aFileReplacedByACopyIsRelinkedByNameSizeAndTime() async throws {
        try await ScanFixture.run { fixture in
            let modified = Date(timeIntervalSince1970: 1_650_000_000)
            try fixture.write("a/photo.png", bytes: 200, modified: modified)
            try await fixture.scan()
            let original = try #require(try await fixture.rows().first)

            try fixture.write("b/photo.png", bytes: 200, modified: modified)
            try fixture.remove("a/photo.png")
            let report = try await fixture.scan()
            #expect(report.relinked == 1)
            let moved = try #require(try await fixture.rows().first)
            #expect(moved.id == original.id && moved.relativePath == "b/photo.png")
            #expect(moved.fileID != original.fileID)
        }
    }

    @Test func aRenamedAndEditedSmallFileIsTreatedAsNew() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.txt", "one")
            try await fixture.scan()
            try fixture.remove("a.txt")
            try fixture.write("b.txt", "a different file")
            let report = try await fixture.scan()
            #expect(report.added == 1 && report.missing == 1 && report.relinked == 0)
        }
    }

    // MARK: Names

    /// Names are stored byte for byte as the file system returns them, as the legacy scanner does.
    @Test func unusualNamesAreStoredExactlyAndRescanCleanly() async throws {
        try await ScanFixture.run { fixture in
            let decomposed = "Cafe\u{301} terrace.png" // NFD: what Foundation-based apps write
            let precomposed = "Caf\u{E9} menu.txt" // NFC: what many command-line tools and other systems write
            let names = [
                decomposed, precomposed, "日本語のファイル.txt", "emoji 🎞️ reel.mov", "quote's \"double\".txt", "back\\slash.txt",
                "colon:name.txt", "percent %20 name.txt", "-leading-dash.txt", "trailing space .txt",
                "new\nline.txt", "tab\tname.txt", "semi;colon,comma.txt", String(repeating: "x", count: 251) + ".txt",
                "ß Straße.TXT", "İstanbul.JPG", "Ελληνικά.PDF",
            ]
            for name in names { try fixture.write("Unicode/\(name)") }
            let report = try await fixture.scan()
            #expect(report.added == names.count)
            #expect(report.skippedEntries == 0)

            let stored = try await fixture.rows().map(\.name)
            #expect(Set(stored.map { Array($0.utf8) }) == Set(names.map { Array($0.utf8) }))
            let rows = try await fixture.rows()
            #expect(rows.first { $0.name.utf8.elementsEqual(decomposed.utf8) }?.ext == "png")
            #expect(rows.contains { $0.name.utf8.elementsEqual(precomposed.utf8) })
            #expect(rows.first { $0.name == "İstanbul.JPG" }?.ext == "jpg")
            #expect(rows.first { $0.name == "ß Straße.TXT" }?.ext == "txt")
            #expect(rows.first { $0.name == "Ελληνικά.PDF" }?.ext == "pdf")

            let again = try await fixture.scan()
            #expect(again.added == 0 && again.updated == 0 && again.missing == 0 && again.relinked == 0)
        }
    }

    // MARK: What is and isn't indexed

    @Test func hiddenJunkPackagesAndLinksFollowTheIndexingRules() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("visible.txt")
            try fixture.write(".hidden.txt")
            try fixture.write(".git/config")
            try fixture.write(".DS_Store")
            try fixture.write("Folder/.DS_Store")
            try fixture.write("Folder/Thumbs.db")
            try fixture.write("Folder/desktop.ini")
            try fixture.write("Icon\r")
            try fixture.write("$RECYCLE.BIN/deleted.txt")
            try fixture.write("Library.photoslibrary/database/Photos.sqlite", bytes: 4_000)
            try fixture.write("Tool.app/Contents/Info.plist")
            try fixture.write("Bundle.unknownext/inner.txt") // a plain folder: entered
            try FileManager.default.createSymbolicLink(atPath: fixture.path("link.txt"), withDestinationPath: fixture.path("visible.txt"))
            try FileManager.default.createSymbolicLink(atPath: fixture.path("linked folder"), withDestinationPath: fixture.path("Folder"))

            try await fixture.scan()
            let rows = try await fixture.rows()
            #expect(rows.map(\.relativePath) == ["Bundle.unknownext/inner.txt", "Library.photoslibrary", "Tool.app", "visible.txt"])
            let library = try #require(rows.first { $0.name == "Library.photoslibrary" })
            #expect(library.kind == "package" && library.size == 0)
            #expect(rows.first { $0.name == "Tool.app" }?.kind == "package")
            #expect(rows.first { $0.name == "Tool.app" }?.uti?.hasPrefix("com.apple.application") == true)
        }
    }

    // MARK: Failures and unavailable folders

    /// A folder that can't be read is reported, and the files the index knows inside it are left as
    /// they are rather than marked missing.
    @Test func anUnreadableFolderLeavesItsFilesAlone() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("open/a.txt")
            try fixture.write("locked/b.txt")
            try fixture.write("locked/deeper/c.txt")
            try await fixture.scan()

            let locked = fixture.path("locked")
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
            try fixture.write("open/new.txt")

            let report = try await fixture.scan()
            #expect(report.phase == .finished)
            #expect(report.unreadableFolders == 1)
            #expect(report.missing == 0 && report.added == 1)
            #expect(try await fixture.rows().allSatisfy { $0.status == "ok" })
        }
    }

    @Test func aDeletedRootIsMissingAndItsFilesOfflineUntilItReturns() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.txt")
            try fixture.write("sub/b.txt")
            try await fixture.scan()

            let parked = fixture.folder.appending(path: "parked")
            try FileManager.default.copyItem(at: fixture.content, to: parked)
            try FileManager.default.removeItem(at: fixture.content)
            var report = try await fixture.scan()
            #expect(report.phase == .folderMissing)
            #expect(try await fixture.library.roots().first?.status == .missing)
            #expect(try await fixture.rows().map(\.status) == ["offline", "offline"])

            try FileManager.default.moveItem(at: parked, to: fixture.content)
            report = try await fixture.scan()
            #expect(report.phase == .finished && report.updated == 2 && report.missing == 0)
            #expect(try await fixture.library.roots().first?.status == .online)
            #expect(try await fixture.rows().map(\.status) == ["ok", "ok"])
        }
    }

    /// The bookmark recorded when the folder was added finds it after a rename in Finder.
    @Test func aRenamedRootIsFoundThroughItsBookmark() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.txt")
            try await fixture.scan()
            let before = try await fixture.rows()

            let renamed = fixture.folder.appending(path: "Renamed Content")
            try FileManager.default.moveItem(at: fixture.content, to: renamed)
            let report = try await fixture.scan()
            #expect(report.phase == .finished)
            #expect(report.added == 0 && report.missing == 0)
            #expect(try await fixture.rows().map(\.id) == before.map(\.id))
            let root = try #require(try await fixture.library.roots().first)
            #expect(root.path == (try VolumeLocator.canonicalPath(of: renamed)))
        }
    }

    /// A root on a volume that isn't mounted: files go offline, nothing else changes.
    @Test func aRootOnAnUnmountedVolumeGoesOffline() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.txt")
            try await fixture.scan()
            // Pretend the root lives on a volume that isn't connected.
            try await fixture.library.database.write { db in
                try db.execute(sql: "UPDATE volumes SET uuid = '00000000-0000-0000-0000-00000000DEAD'")
            }
            let report = try await fixture.scan()
            #expect(report.phase == .volumeUnavailable)
            #expect(try await fixture.library.roots().first?.status == .offline)
            #expect(try await fixture.rows().map(\.status) == ["offline"])
        }
    }

    // MARK: Cancellation and failure

    @Test func aScanCancelledWhileWalkingWritesNoFiles() async throws {
        try await ScanFixture.run { fixture in
            for index in 0..<400 { try fixture.write("f\(index % 20)/file\(index).txt") }
            let rootID = fixture.rootID
            let indexer = fixture.library.indexer
            let phases = PhaseLog()
            let task = Task {
                try await indexer.scan(rootID: rootID) { progress in
                    phases.append(progress.phase)
                    // Cancel the scan's own task as soon as the walk starts.
                    if progress.phase == .walking { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(phases.values.last == .cancelled)
            #expect(try await fixture.rows().isEmpty)

            let report = try await fixture.scan() // a later scan completes normally
            #expect(report.added == 400)
        }
    }

    /// A write that fails part-way (here a trigger that rejects one file) leaves a consistent index:
    /// earlier batches stay, the failed batch is rolled back whole, no file is marked missing, and
    /// every row has its search entry. The next scan finishes the job.
    @Test func aFailedSaveLeavesAConsistentIndex() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("old.txt", "will be deleted")
            try await fixture.scan()
            try fixture.remove("old.txt")
            for index in 0..<2_500 { try fixture.write("bulk/\(index).txt") }
            try fixture.write("poison.txt")
            try await fixture.library.database.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER test_reject_poison BEFORE INSERT ON files WHEN NEW.name = 'poison.txt'
                    BEGIN SELECT RAISE(ABORT, 'injected failure'); END
                    """)
            }

            await #expect(throws: DatabaseError.self) { try await fixture.scan() }
            let afterFailure = try await fixture.rows()
            #expect(afterFailure.first { $0.name == "old.txt" }?.status == "ok") // not marked missing
            #expect(afterFailure.count < 2_502)
            #expect(afterFailure.count == 1 || afterFailure.count == 1 + IndexWriter.batchSize)
            try await fixture.expectConsistentIndex()

            try await fixture.library.database.write { try $0.execute(sql: "DROP TRIGGER test_reject_poison") }
            let report = try await fixture.scan()
            #expect(report.phase == .finished && report.missing == 1)
            #expect(try await fixture.rows().count == 2_502)
            try await fixture.expectConsistentIndex()
        }
    }

    @Test func aSecondScanOfTheSameRootIsRefusedWhileTheFirstRuns() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.txt")
            let rootID = fixture.rootID
            let indexer = fixture.library.indexer
            let gate = Gate()
            let first = Task {
                try await indexer.scan(rootID: rootID) { progress in
                    if progress.phase == .locating { gate.arriveAndWait() }
                }
            }
            await gate.arrived()
            await #expect(throws: CratesError.scanAlreadyRunning(rootID: rootID)) {
                try await indexer.scan(rootID: rootID)
            }
            gate.release()
            #expect(try await first.value.phase == .finished)
            #expect(try await indexer.scan(rootID: rootID).phase == .finished) // free again afterwards
        }
    }

    // MARK: Adding roots

    @Test func overlappingAndDuplicateRootsAreRefused() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("inner/a.txt")
            await #expect(throws: CratesError.self) { try await fixture.library.addRoot(at: fixture.content) }
            await #expect(throws: CratesError.self) { try await fixture.library.addRoot(at: fixture.content.appending(path: "inner")) }
            await #expect(throws: CratesError.self) { try await fixture.library.addRoot(at: fixture.folder) }
            await #expect(throws: CratesError.self) { try await fixture.library.addRoot(at: fixture.content.appending(path: "inner/a.txt")) }
            let sibling = fixture.folder.appending(path: "content 2")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            #expect(try await fixture.library.addRoot(at: sibling).name == "content 2")
        }
    }

    /// A folder name stored precomposed (NFC) keeps those bytes in `roots.rel_path`, even though the
    /// URL the folder arrives as (from an open panel, say) spells it decomposed: `realpath` returns
    /// the name as the file system stores it.
    @Test func aRootKeepsTheFolderNameBytesAsStoredOnDisk() async throws {
        try await ScanFixture.run { fixture in
            let name = "Caf\u{E9} photos"
            let exactPath = fixture.folder.path(percentEncoded: false) + "/" + name
            #expect(mkdir(exactPath, 0o755) == 0)
            let url = fixture.folder.appending(path: name)
            #expect(!url.path(percentEncoded: false).utf8.elementsEqual(exactPath.utf8)) // the URL decomposed it
            let root = try await fixture.library.addRoot(at: url)
            let expected = try VolumeLocator.canonicalPath(of: fixture.folder) + "/" + name
            #expect(root.path.utf8.elementsEqual(expected.utf8))
            let stored = try await fixture.library.database.read { db in
                try String.fetchOne(db, sql: "SELECT rel_path FROM roots WHERE id = ?", arguments: [root.id])
            }
            #expect(stored?.utf8.suffix(name.utf8.count).elementsEqual(name.utf8) == true)
        }
    }

    @Test func statisticsCountKindsAndUnavailableFiles() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.jpg")
            try fixture.write("b.png")
            try fixture.write("c.mp3")
            try await fixture.scan()
            try fixture.remove("c.mp3")
            try await fixture.scan()
            let statistics = try await fixture.library.statistics()
            #expect(statistics.fileCount == 3)
            #expect(statistics.unavailableCount == 1)
            #expect(statistics.countsByKind == [.image: 2, .audio: 1])
        }
    }
}

// MARK: - Pure components

struct IndexingRulesTests {
    @Test(arguments: [
        ("Photo.JPG", "jpg"), ("archive.tar.gz", "gz"), (".bashrc", ""), ("README", ""), ("trailing.", ""),
        ("Ünïcode.ÄBC", "Äbc"), ("x.\(String(repeating: "a", count: 16))", String(repeating: "a", count: 16)),
        ("x.\(String(repeating: "a", count: 17))", ""), ("..double", "double"),
    ])
    func fileExtension(name: String, expected: String) {
        #expect(IndexingRules.fileExtension(of: name) == expected)
    }

    @Test func classificationPrefersTheLegacyTableThenAsksTheSystem() {
        let classifier = FileClassifier()
        #expect(classifier.classify(extension: "jpg") == .init(kind: .image, typeIdentifier: "public.jpeg"))
        #expect(classifier.classify(extension: "numbers").kind == .spreadsheet) // table, not "package"
        #expect(classifier.classify(extension: "m4b").kind == .audio) // the legacy table said "other"
        #expect(classifier.classify(extension: "") == .init(kind: .other, typeIdentifier: nil))
        #expect(classifier.classify(extension: "zzqq9") == .init(kind: .other, typeIdentifier: nil)) // dynamic UTI dropped
    }

    @Test func overlapIsDecidedByWholePathComponents() {
        #expect(Library.overlaps("Photos", "Photos/2024"))
        #expect(Library.overlaps("Photos/2024", "Photos"))
        #expect(Library.overlaps("Photos", "Photos"))
        #expect(Library.overlaps("", "Anything"))
        #expect(!Library.overlaps("Photos", "Photos 2"))
        #expect(!Library.overlaps("Cafe\u{301}", "Café")) // different bytes, different folders
    }
}

struct ChangeDetectorTests {
    static func row(_ id: Int64, _ path: String, size: Int64 = 10, modified: Int64 = 1_000, fileID: Int64? = nil, status: String = "ok") -> IndexedFile {
        IndexedFile(id: id, relativePath: path, name: String(path.split(separator: "/").last!), size: size,
                    modified: modified, fileID: fileID ?? id + 100, status: status)
    }

    static func file(_ path: String, size: Int64 = 10, modified: Int64 = 1_000, fileID: Int64) -> DiscoveredFile {
        DiscoveredFile(relativePath: path, name: String(path.split(separator: "/").last!), size: size,
                       modified: modified, created: nil, fileID: fileID)
    }

    @Test func pathsAreComparedByteForByte() {
        var detector = ChangeDetector(indexed: [Self.row(1, "Cafe\u{301}.txt", fileID: 7)])
        detector.observe(Self.file("Café.txt", fileID: 8)) // NFC: a different name on disk
        let plan = detector.plan()
        #expect(plan.additions.count == 1 && plan.missing == [1])
    }

    /// Two identical candidates can't be told apart, so neither is relinked.
    @Test func ambiguousMatchesAreNotGuessed() {
        var detector = ChangeDetector(indexed: [Self.row(1, "a/x.bin", size: 9_000), Self.row(2, "b/x.bin", size: 9_000)])
        detector.observe(Self.file("c/x.bin", size: 9_000, fileID: 50))
        detector.observe(Self.file("d/x.bin", size: 9_000, fileID: 51))
        let plan = detector.plan()
        #expect(plan.moves.isEmpty && plan.additions.count == 2 && Set(plan.missing) == [1, 2])
    }

    @Test func sizeAndTimeAloneOnlyRelinkLargeFiles() {
        var detector = ChangeDetector(indexed: [Self.row(1, "big.mov", size: 50_000), Self.row(2, "tiny.txt", size: 12)])
        detector.observe(Self.file("renamed.mov", size: 50_000, fileID: 90))
        detector.observe(Self.file("renamed.txt", size: 12, fileID: 91))
        let plan = detector.plan()
        #expect(plan.moves.map(\.id) == [1])
        #expect(plan.missing == [2] && plan.additions.map(\.name) == ["renamed.txt"])
    }

    /// A reused file ID only counts when the name or size also agrees.
    @Test func aFileIDMatchNeedsTheSameNameOrSize() {
        var detector = ChangeDetector(indexed: [Self.row(1, "old.txt", size: 10, fileID: 42)])
        detector.observe(Self.file("new.txt", size: 99, modified: 5_000, fileID: 42))
        #expect(detector.plan().moves.isEmpty)

        detector = ChangeDetector(indexed: [Self.row(1, "old.txt", size: 10, fileID: 42)])
        detector.observe(Self.file("new.txt", size: 10, modified: 5_000, fileID: 42))
        #expect(detector.plan().moves.map(\.id) == [1])
    }

    @Test func offlineRowsFoundAgainAreUpdatedAndMissingRowsAreNotRemarked() {
        var detector = ChangeDetector(indexed: [Self.row(1, "a.txt", status: "offline"), Self.row(2, "b.txt", status: "missing")])
        detector.observe(Self.file("a.txt", fileID: 101))
        let plan = detector.plan()
        #expect(plan.updates.map(\.id) == [1])
        #expect(plan.missing.isEmpty)
    }
}

// MARK: - Fixture

/// A data directory, a library and one root, all in a temporary folder.
struct ScanFixture {
    let folder: URL
    let content: URL
    let library: Library
    let rootID: Int64

    static func run(_ body: (ScanFixture) async throws -> Void) async throws {
        try await withTemporaryFolder { folder in
            let content = folder.appending(path: "content", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
            let registry = try LibraryRegistry(dataDirectory: folder.appending(path: "data"))
            let summary = try registry.createLibrary(named: "Scan Test")
            let library = try registry.openLibrary(id: summary.id)
            let root = try await library.addRoot(at: content)
            try await body(ScanFixture(folder: folder, content: content, library: library, rootID: root.id))
        }
    }

    /// Built as a string: `URL.appending(path:)` would decompose non-ASCII names (NFD).
    func path(_ relativePath: String) -> String {
        content.path(percentEncoded: false) + relativePath
    }

    func write(_ relativePath: String, _ text: String = "x", modified: Date? = nil) throws {
        try write(relativePath, data: Data(text.utf8), modified: modified)
    }

    func write(_ relativePath: String, bytes: Int, modified: Date? = nil) throws {
        try write(relativePath, data: Data(repeating: 0x5A, count: bytes), modified: modified)
    }

    private func write(_ relativePath: String, data: Data, modified: Date?) throws {
        try makeFolders(for: relativePath)
        // POSIX open(2) keeps the name's bytes as given. Foundation's file APIs would store
        // non-ASCII names decomposed (NFD), so a precomposed name could not be tested.
        let fd = open(path(relativePath), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let written = data.withUnsafeBytes { Foundation.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError(.EIO) }
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path(relativePath))
        }
    }

    /// Creates the folders above `relativePath` with mkdir(2), byte for byte (FileManager would
    /// decompose non-ASCII folder names).
    func makeFolders(for relativePath: String) throws {
        var folder = content.path(percentEncoded: false)
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            folder += (folder.hasSuffix("/") ? "" : "/") + component
            if mkdir(folder, 0o755) != 0, errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func remove(_ relativePath: String) throws {
        try FileManager.default.removeItem(atPath: path(relativePath))
    }

    func move(_ from: String, to: String) throws {
        let destination = URL(filePath: path(to))
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: path(from), toPath: path(to))
    }

    func inode(_ relativePath: String) -> Int64 {
        var info = stat()
        _ = lstat(path(relativePath), &info)
        return Int64(bitPattern: info.st_ino)
    }

    @discardableResult
    func scan() async throws -> ScanProgress {
        try await library.indexer.scan(rootID: rootID)
    }

    struct FileRow: Equatable {
        var id: Int64, relativePath: String, name: String, ext: String?, kind: String?, uti: String?
        var size: Int64?, modified: Int64?, created: Int64?, fileID: Int64?, status: String, indexedAt: Int64?
    }

    func rows() async throws -> [FileRow] {
        try await library.database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM files ORDER BY CAST(rel_path AS BLOB)").map { row in
                FileRow(id: row["id"], relativePath: row["rel_path"], name: row["name"], ext: row["ext"], kind: row["kind"],
                        uti: row["uti"], size: row["size"], modified: row["mtime"], created: row["btime"],
                        fileID: row["fs_file_id"], status: row["status"], indexedAt: row["indexed_at"])
            }
        }
    }

    func status(of name: String) async throws -> String? {
        try await rows().first { $0.name == name }?.status
    }

    func tag(_ fileID: Int64) async throws {
        try await library.database.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO tags (id, name, created_at) VALUES (1, 'Keep', 0)")
            try db.execute(sql: "INSERT INTO file_tags (file_id, tag_id, added_at) VALUES (?, 1, 0)", arguments: [fileID])
        }
    }

    func tagCount(_ fileID: Int64) async throws -> Int {
        try await library.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file_tags WHERE file_id = ?", arguments: [fileID]) ?? 0
        }
    }

    /// Ids whose name or path matches, through the trigram search index.
    func search(_ text: String) async throws -> [Int64] {
        try await library.database.read { db in
            try Int64.fetchAll(db, sql: "SELECT rowid FROM fts_names WHERE fts_names MATCH ? ORDER BY rowid",
                               arguments: ["\"\(text)\""])
        }
    }

    /// Every file row has exactly one search entry and vice versa, and SQLite finds no corruption.
    func expectConsistentIndex() async throws {
        let (files, entries, integrity) = try await library.database.read { db in
            (try Int64.fetchAll(db, sql: "SELECT id FROM files ORDER BY id"),
             try Int64.fetchAll(db, sql: "SELECT rowid FROM fts_names ORDER BY rowid"),
             try String.fetchOne(db, sql: "PRAGMA integrity_check"))
        }
        #expect(files == entries)
        #expect(integrity == "ok")
        try await library.database.write { db in
            try db.execute(sql: "INSERT INTO fts_names (fts_names) VALUES ('integrity-check')")
        }
    }
}

/// Collects progress phases from any thread.
final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [ScanProgress.Phase] = []

    func append(_ phase: ScanProgress.Phase) { lock.withLock { phases.append(phase) } }
    var values: [ScanProgress.Phase] { lock.withLock { phases } }
}

/// Holds a scan inside its progress callback until the test releases it.
final class Gate: @unchecked Sendable {
    private let arrival = DispatchSemaphore(value: 0)
    private let departure = DispatchSemaphore(value: 0)

    /// Called by the scan (on a background thread): signals arrival, then blocks until released.
    func arriveAndWait() {
        arrival.signal()
        departure.wait()
    }

    func arrived() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.arrival.wait()
                continuation.resume()
            }
        }
    }

    func release() { departure.signal() }
}
