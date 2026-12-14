/// A folder inside one of a library's roots: the root itself when `path` is empty.
///
/// Paths are relative to the root, "/"-separated, and compared byte for byte like `files.rel_path`
/// (see `PathKey`): "Café" spelled precomposed and decomposed are two different folders on disk, so
/// they are two different locations here, although Swift's `String ==` would call them equal.
public struct FolderLocation: Hashable, Sendable, CustomStringConvertible {
    public let rootID: Int64
    /// "" for the root, otherwise e.g. "Photos/2024".
    public let path: String

    public init(rootID: Int64, path: String = "") {
        self.rootID = rootID
        self.path = path
    }

    public var isRoot: Bool { path.isEmpty }

    /// The folder's own name, or nil for the root (whose name is the root's display name).
    public var name: String? {
        isRoot ? nil : path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init)
    }

    /// Path components from the root down: "Photos/2024" → ["Photos", "Photos/2024"] as locations.
    public var ancestry: [FolderLocation] {
        guard !isRoot else { return [self] }
        var result = [FolderLocation(rootID: rootID)]
        var prefix = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
            result.append(FolderLocation(rootID: rootID, path: prefix))
        }
        return result
    }

    public var parent: FolderLocation? {
        guard !isRoot else { return nil }
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return FolderLocation(rootID: rootID) }
        return FolderLocation(rootID: rootID, path: String(path[..<slash]))
    }

    public func appending(_ name: String) -> FolderLocation {
        FolderLocation(rootID: rootID, path: isRoot ? name : path + "/" + name)
    }

    /// Whether `self` is `other` or lies inside it, by whole components.
    public func isWithin(_ other: FolderLocation) -> Bool {
        guard rootID == other.rootID else { return false }
        return other.isRoot || path.utf8.elementsEqual(other.path.utf8)
            || path.utf8.starts(with: (other.path + "/").utf8)
    }

    public static func == (lhs: FolderLocation, rhs: FolderLocation) -> Bool {
        lhs.rootID == rhs.rootID && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rootID)
        var path = path
        path.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    public var description: String { "\(rootID):/\(path)" }
}

/// Back and forward history, as in a browser or the Finder: visiting a new place clears "forward".
public struct NavigationHistory<Place: Equatable & Sendable>: Sendable {
    public private(set) var current: Place?
    private var back: [Place] = []
    private var forward: [Place] = []

    public init(current: Place? = nil) {
        self.current = current
    }

    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    /// Goes to `place`. Visiting the current place again changes nothing.
    public mutating func visit(_ place: Place) {
        guard place != current else { return }
        if let current { back.append(current) }
        forward.removeAll()
        current = place
    }

    public mutating func goBack() {
        guard let previous = back.popLast() else { return }
        if let current { forward.append(current) }
        current = previous
    }

    public mutating func goForward() {
        guard let next = forward.popLast() else { return }
        if let current { back.append(current) }
        current = next
    }

    /// Drops every entry `isValid` rejects (a removed root, say). If the current place goes, the
    /// most recent valid place before it becomes current.
    public mutating func removeAll(where isInvalid: (Place) -> Bool) {
        back.removeAll(where: isInvalid)
        forward.removeAll(where: isInvalid)
        if let current, isInvalid(current) {
            self.current = back.popLast()
        }
    }
}
