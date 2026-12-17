import Foundation
import GRDB

private let logger = Log.logger("Indexer")

/// Runs scans for one library.
///
/// The actor owns the only mutable state, the set of roots being scanned, so two scans of the same
/// root can't overlap while scans of different roots run side by side. The work itself happens in
/// `ScanPipeline.run`, which is `@concurrent`: walking, comparing and writing run off the actor, so it
/// stays free to accept or refuse other requests.
public actor LibraryIndexer {
    private let pipeline: ScanPipeline
    private var scanning: Set<Int64> = []

    init(database: DeferredWriteDatabase) {
        pipeline = ScanPipeline(database: database)
    }

    /// Brings the index of one root in line with the disk.
    ///
    /// Cancel the calling task to stop: the scan then throws `CancellationError` after reporting the
    /// `.cancelled` phase. `progress` is called at most every 100 ms and once at the end, on any thread.
    @discardableResult
    public func scan(rootID: Int64, progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }) async throws -> ScanProgress {
        // Claimed before the first `await`: an actor method can be re-entered at each suspension point.
        guard scanning.insert(rootID).inserted else {
            throw CratesError.scanAlreadyRunning(rootID: rootID)
        }
        defer { scanning.remove(rootID) }
        return try await pipeline.run(rootID: rootID, progress: progress)
    }
}

/// One scan, start to finish: locate the root, walk it, compare with the index, write the changes.
struct ScanPipeline: Sendable {
    static let progressInterval = Duration.milliseconds(100)

    let database: DeferredWriteDatabase
    var walker = DirectoryWalker()

    @concurrent
    func run(rootID: Int64, progress: @escaping @Sendable (ScanProgress) -> Void) async throws -> ScanProgress {
        let clock = ContinuousClock()
        let started = clock.now
        var report = ScanProgress(rootID: rootID)
        var lastReport = started
        func emit(force: Bool = false) {
            let now = clock.now
            guard force || now - lastReport >= Self.progressInterval else { return }
            report.elapsed = now - started
            lastReport = now
            progress(report)
        }
        emit(force: true)

        do {
            // 1. Where is the root now?
            guard let root = try await database.read({ try RootRecord.fetch($0, id: rootID) }) else {
                throw CratesError.rootNotFound(rootID)
            }
            let location = VolumeLocator.locate(
                volumeUUID: root.volumeUUID, lastMountPath: root.lastMountPath,
                relativePath: root.relativePath, bookmark: root.bookmark
            )
            guard case .found(let path, let volume, let relativePath, let bookmark) = location else {
                let rootStatus = location == .volumeUnavailable ? "offline" : "missing"
                try await database.write { db in
                    try db.execute(sql: "UPDATE roots SET status = ? WHERE id = ?", arguments: [rootStatus, rootID])
                    try db.execute(sql: "UPDATE files SET status = 'offline' WHERE root_id = ? AND status = 'ok'", arguments: [rootID])
                }
                report.phase = location == .volumeUnavailable ? .volumeUnavailable : .folderMissing
                emit(force: true)
                logger.info("Root \(rootID) not available: \(String(describing: location), privacy: .public)")
                return report
            }
            try await database.write { db in
                try db.execute(
                    sql: "UPDATE volumes SET last_mount_path = ?, label = ?, last_seen_at = ? WHERE uuid = ?",
                    arguments: [volume.mountPath, volume.label, Date.now.unixMilliseconds, volume.uuid]
                )
                try db.execute(sql: "UPDATE roots SET status = 'online', rel_path = ? WHERE id = ?", arguments: [relativePath, rootID])
                if let bookmark {
                    try db.execute(sql: "UPDATE roots SET bookmark = ? WHERE id = ?", arguments: [bookmark, rootID])
                }
            }

            // 2. What does the index know?
            let indexed = try await database.read { db in
                try Row.fetchAll(db, sql: "SELECT id, rel_path, name, size, mtime, fs_file_id, status FROM files WHERE root_id = ?",
                                 arguments: [rootID]).map(IndexedFile.init(row:))
            }

            // 3. Walk and compare.
            report.phase = .walking
            emit(force: true)
            var detector = ChangeDetector(indexed: indexed)
            for try await listing in walker.listings(under: path) {
                if listing.failure != nil {
                    detector.folderWasUnreadable(listing.relativePath)
                    report.unreadableFolders += 1
                }
                report.skippedEntries += listing.undecodableNames
                for file in listing.files {
                    detector.observe(file)
                }
                report.filesSeen += listing.files.count
                emit()
            }
            try Task.checkCancellation()

            // 4. Write.
            let plan = detector.plan()
            report.phase = .saving
            report.relinked = plan.moves.count
            emit(force: true)
            try await IndexWriter(database: database).apply(plan, rootID: rootID)
            report.added = plan.additions.count
            report.updated = plan.updates.count
            report.missing = plan.missing.count
            report.phase = .finished
            emit(force: true)
            logger.info("Scanned root \(rootID): \(String(describing: report), privacy: .public)")
            return report
        } catch is CancellationError {
            report.phase = .cancelled
            emit(force: true)
            throw CancellationError()
        }
    }
}

/// The parts of `roots` and `volumes` a scan needs.
private struct RootRecord {
    var volumeUUID: String
    var lastMountPath: String?
    var relativePath: String
    var bookmark: Data?

    static func fetch(_ db: Database, id: Int64) throws -> RootRecord? {
        try Row.fetchOne(db, sql: """
            SELECT v.uuid, v.last_mount_path, r.rel_path, r.bookmark
            FROM roots r JOIN volumes v ON v.id = r.volume_id WHERE r.id = ?
            """, arguments: [id]).map { row in
            RootRecord(
                volumeUUID: try row.decode(forColumn: "uuid"),
                lastMountPath: try row.decode(forColumn: "last_mount_path"),
                relativePath: try row.decode(forColumn: "rel_path"),
                bookmark: try row.decode(forColumn: "bookmark")
            )
        }
    }
}

private extension IndexedFile {
    init(row: Row) throws {
        self.init(
            id: try row.decode(forColumn: "id"),
            relativePath: try row.decode(forColumn: "rel_path"),
            name: try row.decode(forColumn: "name"),
            size: try row.decode(forColumn: "size"),
            modified: try row.decode(forColumn: "mtime"),
            fileID: try row.decode(forColumn: "fs_file_id"),
            status: try row.decode(forColumn: "status")
        )
    }
}
