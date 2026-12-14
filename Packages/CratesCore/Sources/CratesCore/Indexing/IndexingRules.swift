/// Which directory entries become library files.
///
/// These rules decide which rows exist, so while the legacy app may still scan the same libraries
/// they stay as it applies them: otherwise each app would mark the other's extra files missing on
/// every rescan. Hidden entries (names starting with ".") and junk names are skipped, folders are
/// entered unless they are packages, packages are indexed as one file, and only regular files count
/// (no symbolic links, devices or sockets).
///
/// One deliberate difference: a junk-named *folder* such as `$RECYCLE.BIN` is not entered. The legacy
/// walker skipped the name but still indexed the Windows recycle bin's contents.
struct IndexingRules: Sendable {
    static let standard = IndexingRules()

    /// Names that are never library content: Finder, Windows and Explorer metadata.
    let junkNames: Set<String> = [".DS_Store", ".localized", "Icon\r", "desktop.ini", "Thumbs.db", "$RECYCLE.BIN"]

    /// Folders with these extensions are macOS packages: shown as a single file, never entered
    /// (a `.photoslibrary` holds hundreds of thousands of internal files).
    let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary", "tvlibrary",
        "rtfd", "pages", "key", "numbers", "logicx", "band", "fcpbundle", "xcodeproj", "xcworkspace",
        "playground", "scriptd", "sketch", "lrlibrary", "lrdata", "imovielibrary", "dmgpart",
    ]

    func includes(name: String) -> Bool {
        !name.hasPrefix(".") && !junkNames.contains(name)
    }

    func isPackage(folderNamed name: String) -> Bool {
        packageExtensions.contains(Self.fileExtension(of: name))
    }

    /// The lowercased extension without the dot, or "" when there is none: "Photo.JPG" → "jpg",
    /// ".bashrc" → "", "archive.tar.gz" → "gz". Extensions longer than 16 bytes don't count, and only
    /// ASCII letters are lowercased, matching what is already stored in `files.ext`.
    static func fileExtension(of name: String) -> String {
        let bytes = Array(name.utf8)
        guard let dot = bytes.lastIndex(of: UInt8(ascii: ".")) else { return "" }
        let ext = bytes[(dot + 1)...]
        guard dot > 0, !ext.isEmpty, ext.count <= 16 else { return "" }
        return String(decoding: ext.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self)
    }
}
