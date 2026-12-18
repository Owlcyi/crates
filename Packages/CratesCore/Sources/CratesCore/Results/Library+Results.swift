import Foundation
import GRDB

extension Library {
    /// The ordered ids of the files a query matches. Ignored files are never included.
    ///
    /// Only ids are read, so a whole library (250 000 files) is about 2 MB; row details come from
    /// `files(ids:)` for the rows on screen. Cancelling the calling task interrupts the query.
    public func resultSet(for query: ResultQuery) async throws -> ResultSet {
        let ids = try await database.read { db in
            // A search drops tags deleted since it was made and chooses its plan first.
            var query = query
            var plan = ResultQueryCompiler.SearchPlan.sets
            if case .search(let search) = query.source {
                let (prepared, chosen) = try ResultQueryCompiler.SearchPlan.prepare(search, db)
                query.source = .search(prepared)
                plan = chosen
            }
            if let scan = ResultQueryCompiler.indexScan(query) {
                let ids = try Int64.fetchAll(db, sql: scan.sql, arguments: scan.arguments)
                let ignored = try Set(Int64.fetchAll(db, sql: ResultQueryCompiler.ignoredIDs))
                return ignored.isEmpty ? ids : ids.filter { !ignored.contains($0) }
            }
            let statement = ResultQueryCompiler.compile(query, searchPlan: plan)
            return try Int64.fetchAll(db, sql: statement.sql, arguments: statement.arguments)
        }
        return ResultSet(query: query, ids: ids)
    }

    /// The rows of the given files, in no particular order. Ids that no longer exist are skipped.
    /// Meant for a page of a result set at a time (a few hundred ids).
    public func files(ids: [Int64]) async throws -> [FileItem] {
        guard !ids.isEmpty else { return [] }
        let json = ResultQueryCompiler.jsonArray(ids)
        return try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(FileItem.columns) FROM files WHERE id IN (SELECT value FROM json_each(?))
                """, arguments: [json]).map(FileItem.init(row:))
        }
    }

    /// The total size in bytes of the given files, for a selection of any size.
    public func totalSize(ids: [Int64]) async throws -> Int64 {
        guard !ids.isEmpty else { return 0 }
        let json = ResultQueryCompiler.jsonArray(ids)
        return try await database.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT COALESCE(SUM(size), 0) FROM files WHERE id IN (SELECT value FROM json_each(?))
                """, arguments: [json]) ?? 0
        }
    }

    /// Where a file is on disk now: nil when it is missing, offline, or its folder isn't reachable.
    /// Reading the roots once and keeping them is cheaper for many files; see `LibraryRoot.url(for:)`.
    public func url(for file: FileItem) async throws -> URL? {
        let roots = try await roots()
        return roots.first { $0.id == file.rootID }?.url(for: file)
    }
}

extension LibraryRoot {
    /// Where one of this root's files is on disk now, or nil when the root or the file can't be
    /// reached. The path is built from the stored relative path, byte for byte.
    public func url(for file: FileItem) -> URL? {
        guard file.rootID == id, file.status == .ok, status == .online else { return nil }
        let base = path.hasSuffix("/") ? path : path + "/"
        return URL(filePath: base + file.relativePath, directoryHint: .notDirectory)
    }
}
