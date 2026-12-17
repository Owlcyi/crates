import Foundation
import GRDB

/// Writes a `ChangePlan` into `library.db`.
///
/// Work is split into transactions of at most `batchSize` files, so other connections (the grid, the
/// legacy app) are never locked out for long. Each transaction is self-contained: a file row and its
/// `fts_names` row change together. Files are marked missing only in the final transaction, so a scan
/// that fails or is cancelled part-way leaves no false "missing" marks; the next scan completes the rest.
struct IndexWriter: Sendable {
    static let batchSize = 2_000

    let database: DeferredWriteDatabase
    var classifier = FileClassifier()

    /// Applies `plan`. `onBatch` reports how many files each committed transaction covered.
    func apply(_ plan: ChangePlan, rootID: Int64, onBatch: @Sendable (Int) -> Void = { _ in }) async throws {
        let classifications = classify(plan)

        for batch in plan.updates.chunked(into: Self.batchSize) {
            try Task.checkCancellation()
            try await database.write { db in
                let now = Date.now.unixMilliseconds
                let statement = try db.cachedStatement(sql: """
                    UPDATE files SET size = ?, mtime = ?, btime = ?, fs_file_id = ?, status = 'ok', indexed_at = ?
                    WHERE id = ?
                    """)
                for (id, file) in batch {
                    try statement.execute(arguments: [file.size, file.modified, file.created, file.fileID, now, id])
                }
            }
            onBatch(batch.count)
        }

        for batch in plan.moves.chunked(into: Self.batchSize) {
            try Task.checkCancellation()
            try await database.write { db in
                let now = Date.now.unixMilliseconds
                let update = try db.cachedStatement(sql: """
                    UPDATE files SET rel_path = ?, name = ?, ext = ?, kind = ?, uti = ?, size = ?, mtime = ?, btime = ?,
                        fs_file_id = ?, status = 'ok', indexed_at = ?
                    WHERE id = ?
                    """)
                for (id, file) in batch {
                    let ext = IndexingRules.fileExtension(of: file.name)
                    let type = classifications[ext]
                    try update.execute(arguments: [
                        file.relativePath, file.name, ext, type?.kind.rawValue, type?.typeIdentifier,
                        file.size, file.modified, file.created, file.fileID, now, id,
                    ])
                    try Self.replaceSearchEntry(db, id: id, file: file)
                }
            }
            onBatch(batch.count)
        }

        for batch in plan.additions.chunked(into: Self.batchSize) {
            try Task.checkCancellation()
            try await database.write { db in
                let now = Date.now.unixMilliseconds
                let insert = try db.cachedStatement(sql: """
                    INSERT INTO files (root_id, rel_path, name, ext, kind, uti, size, mtime, btime, fs_file_id,
                                       status, added_at, indexed_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'ok', ?, ?)
                    """)
                let search = try db.cachedStatement(sql: "INSERT INTO fts_names (rowid, name, rel_path) VALUES (?, ?, ?)")
                for file in batch {
                    let ext = IndexingRules.fileExtension(of: file.name)
                    let type = classifications[ext]
                    try insert.execute(arguments: [
                        rootID, file.relativePath, file.name, ext, type?.kind.rawValue, type?.typeIdentifier,
                        file.size, file.modified, file.created, file.fileID, now, now,
                    ])
                    try search.execute(arguments: [db.lastInsertedRowID, file.name, file.relativePath])
                }
            }
            onBatch(batch.count)
        }

        try Task.checkCancellation()
        try await database.write { db in
            let markMissing = try db.cachedStatement(sql: "UPDATE files SET status = 'missing' WHERE id = ?")
            for id in plan.missing {
                try markMissing.execute(arguments: [id])
            }
            try db.execute(
                sql: "UPDATE roots SET last_scanned_at = ? WHERE id = ?",
                arguments: [Date.now.unixMilliseconds, rootID]
            )
        }
    }

    /// Classifies each distinct extension once; a library has thousands of files but few extensions.
    private func classify(_ plan: ChangePlan) -> [String: FileClassifier.Classification] {
        let names = plan.additions.map(\.name) + plan.moves.map(\.file.name)
        var result: [String: FileClassifier.Classification] = [:]
        for ext in Set(names.map(IndexingRules.fileExtension(of:))) {
            result[ext] = classifier.classify(extension: ext)
        }
        return result
    }

    /// `fts_names` is contentless: a row is replaced by deleting it and inserting it again.
    private static func replaceSearchEntry(_ db: Database, id: Int64, file: DiscoveredFile) throws {
        try db.cachedStatement(sql: "DELETE FROM fts_names WHERE rowid = ?").execute(arguments: [id])
        try db.cachedStatement(sql: "INSERT INTO fts_names (rowid, name, rel_path) VALUES (?, ?, ?)")
            .execute(arguments: [id, file.name, file.relativePath])
    }
}

extension Array {
    func chunked(into size: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)] }
    }
}
