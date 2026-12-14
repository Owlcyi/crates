/// A row of `files` as the index knows it before a scan.
struct IndexedFile: Sendable, Hashable {
    var id: Int64
    var relativePath: String
    var name: String
    var size: Int64?
    var modified: Int64?
    var fileID: Int64?
    var status: String
}

/// What a scan must write to bring the index in line with the disk.
struct ChangePlan: Sendable {
    /// Files found at a path the index doesn't know.
    var additions: [DiscoveredFile] = []
    /// Known paths whose metadata changed or that were missing or offline and are back.
    var updates: [(id: Int64, file: DiscoveredFile)] = []
    /// Known files found again under a new path (renamed or moved); the row keeps its id, tags and fields.
    var moves: [(id: Int64, file: DiscoveredFile)] = []
    /// Rows no longer on disk.
    var missing: [Int64] = []

    var isEmpty: Bool { additions.isEmpty && updates.isEmpty && moves.isEmpty && missing.isEmpty }
}

/// Compares the index with what a walk finds. Pure: no database or file-system access, so every rule
/// is testable on plain values. Feed it with `observe` while walking, then call `plan()`.
struct ChangeDetector: Sendable {
    /// Size and time alone only identify a renamed file when it's big enough to be distinctive.
    static let minimumSizeForMetadataMatch: Int64 = 4_096

    private var known: [PathKey: IndexedFile]
    private var seen: Set<PathKey> = []
    private var discoveredNew: [DiscoveredFile] = []
    private var updates: [(id: Int64, file: DiscoveredFile)] = []
    private var unreadableFolders: [String] = []

    init(indexed: [IndexedFile]) {
        known = Dictionary(indexed.map { (PathKey($0.relativePath), $0) }, uniquingKeysWith: { first, _ in first })
    }

    mutating func observe(_ file: DiscoveredFile) {
        let key = PathKey(file.relativePath)
        guard let row = known[key] else {
            discoveredNew.append(file)
            return
        }
        seen.insert(key)
        if row.size != file.size || row.modified != file.modified || row.fileID != file.fileID || row.status != "ok" {
            updates.append((row.id, file))
        }
    }

    /// Files below a folder that couldn't be read are unknown, not gone: they are left as they are.
    mutating func folderWasUnreadable(_ relativePath: String) {
        unreadableFolders.append(relativePath)
    }

    func plan() -> ChangePlan {
        let unseen = known
            .filter { !seen.contains($0.key) && !isBelowUnreadableFolder($0.value.relativePath) }
            .map(\.value)
            .sorted { $0.id < $1.id }
        let relinks = Self.relinks(unseen: unseen, discovered: discoveredNew)
        let movedRows = Set(relinks.map(\.row.id))
        let movedFiles = Set(relinks.map(\.newIndex))

        var plan = ChangePlan(updates: updates)
        plan.moves = relinks.map { ($0.row.id, discoveredNew[$0.newIndex]) }
        plan.additions = discoveredNew.indices.filter { !movedFiles.contains($0) }.map { discoveredNew[$0] }
        plan.missing = unseen.filter { !movedRows.contains($0.id) && $0.status != "missing" }.map(\.id)
        return plan
    }

    private func isBelowUnreadableFolder(_ path: String) -> Bool {
        unreadableFolders.contains { folder in
            folder.isEmpty || path.utf8.starts(with: (folder + "/").utf8)
        }
    }

    // MARK: - Relinking

    /// Pairs rows that vanished with files that appeared, in passes of decreasing certainty. A pass
    /// only accepts a key held by exactly one row and exactly one file, so nothing is guessed.
    static func relinks(unseen: [IndexedFile], discovered: [DiscoveredFile]) -> [(row: IndexedFile, newIndex: Int)] {
        var matcher = Matcher(unseen: unseen, discovered: discovered)
        guard !unseen.isEmpty, !discovered.isEmpty else { return [] }
        // 1. Same file ID: renamed or moved on the same volume, possibly edited. Guards against an
        //    ID reused after delete and create by also requiring the same name or the same size.
        matcher.pass(
            oldKey: { $0.fileID.flatMap { $0 == 0 ? nil : $0 } },
            newKey: { $0.fileID == 0 ? nil : $0.fileID },
            accept: { old, new in old.name == new.name || old.size == new.size }
        )
        // 2. Moved between folders, content untouched.
        matcher.pass(
            oldKey: { row in row.size.flatMap { size in row.modified.map { MetadataKey(name: PathKey(row.name), size: size, modified: $0) } } },
            newKey: { MetadataKey(name: PathKey($0.name), size: $0.size, modified: $0.modified) }
        )
        // 3. Renamed (and maybe moved), content untouched, big enough to be distinctive.
        matcher.pass(
            oldKey: { row in row.size.flatMap { size in
                size >= minimumSizeForMetadataMatch ? row.modified.map { MetadataKey(name: nil, size: size, modified: $0) } : nil
            } },
            newKey: { file in
                file.size >= minimumSizeForMetadataMatch ? MetadataKey(name: nil, size: file.size, modified: file.modified) : nil
            }
        )
        return matcher.matches
    }

    private struct MetadataKey: Hashable {
        var name: PathKey?
        var size: Int64
        var modified: Int64
    }

    private struct Matcher {
        let unseen: [IndexedFile]
        let discovered: [DiscoveredFile]
        var usedRows: Set<Int> = []
        var usedFiles: Set<Int> = []
        var matches: [(row: IndexedFile, newIndex: Int)] = []

        init(unseen: [IndexedFile], discovered: [DiscoveredFile]) {
            self.unseen = unseen
            self.discovered = discovered
        }

        mutating func pass<Key: Hashable>(
            oldKey: (IndexedFile) -> Key?,
            newKey: (DiscoveredFile) -> Key?,
            accept: (IndexedFile, DiscoveredFile) -> Bool = { _, _ in true }
        ) {
            let rows = Self.unique(unseen.indices.filter { !usedRows.contains($0) }.compactMap { i in oldKey(unseen[i]).map { ($0, i) } })
            let files = Self.unique(discovered.indices.filter { !usedFiles.contains($0) }.compactMap { i in newKey(discovered[i]).map { ($0, i) } })
            for (key, rowIndex) in rows.sorted(by: { $0.value < $1.value }) {
                guard let fileIndex = files[key], accept(unseen[rowIndex], discovered[fileIndex]) else { continue }
                usedRows.insert(rowIndex)
                usedFiles.insert(fileIndex)
                matches.append((unseen[rowIndex], fileIndex))
            }
        }

        /// Key → index, dropping every key that occurs more than once (ambiguous).
        private static func unique<Key: Hashable>(_ pairs: [(Key, Int)]) -> [Key: Int] {
            var counts: [Key: (index: Int, count: Int)] = [:]
            for (key, index) in pairs {
                counts[key, default: (index, 0)].count += 1
            }
            return counts.compactMapValues { $0.count == 1 ? $0.index : nil }
        }
    }
}

/// A path or name compared byte for byte.
///
/// Swift's `String` equality treats "é" (one scalar) and "e" + U+0301 as equal, but the index stores
/// names exactly as the file system returns them and SQLite compares bytes. Keying on the bytes keeps
/// the scanner's idea of "same path" identical to the database's.
struct PathKey: Hashable, Sendable {
    let string: String

    init(_ string: String) {
        self.string = string
    }

    static func == (lhs: PathKey, rhs: PathKey) -> Bool {
        lhs.string.utf8.elementsEqual(rhs.string.utf8)
    }

    func hash(into hasher: inout Hasher) {
        var string = string
        string.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}
