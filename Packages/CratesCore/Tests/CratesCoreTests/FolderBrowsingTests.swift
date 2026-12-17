import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Browsing the index folder by folder (`Library.folderContents(of:)`), on generated folders.
struct FolderBrowsingTests {
    @Test func theRootListsItsFilesAndSubfoldersWithTotals() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("notes.md", "n")
            try fixture.write("Photos/a.jpg", bytes: 10, modified: Date(timeIntervalSince1970: 1_700_000_000))
            try fixture.write("Photos/2024/b.jpg", bytes: 20, modified: Date(timeIntervalSince1970: 1_800_000_000))
            try fixture.write("Photos/2024/c.jpg", bytes: 30)
            try fixture.write("Video/clip.mov")
            try await fixture.scan()

            let root = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID))
            #expect(root.files.map(\.name) == ["notes.md"])
            #expect(root.subfolders.map(\.name) == ["Photos", "Video"])
            let photos = try #require(root.subfolders.first)
            #expect(photos.fileCount == 3)
            #expect(photos.unavailableCount == 0)
            #expect(photos.location == FolderLocation(rootID: fixture.rootID, path: "Photos"))
            #expect(photos.latestModified != nil)
            #expect(photos.hasSubfolders)
            #expect(root.subfolders.last?.hasSubfolders == false) // Video holds only a file

            let inside = try await fixture.library.folderContents(of: photos.location)
            #expect(inside.files.map(\.name) == ["a.jpg"])
            #expect(inside.subfolders.map(\.name) == ["2024"])
            #expect(inside.subfolders.first?.fileCount == 2)
            #expect(inside.subfolders.first?.latestModified == Date(timeIntervalSince1970: 1_800_000_000))

            let deepest = try await fixture.library.folderContents(of: photos.location.appending("2024"))
            #expect(deepest.files.map(\.name) == ["b.jpg", "c.jpg"])
            #expect(deepest.subfolders.isEmpty)
            let file = try #require(deepest.files.first)
            #expect(file.relativePath == "Photos/2024/b.jpg")
            #expect(file.kind == .image && file.fileExtension == "jpg" && file.size == 20 && file.status == .ok)
            #expect(file.folder == deepest.location)
        }
    }

    /// `subfolders(of:)` answers the same as a full listing, without reading the files.
    @Test func subfoldersAloneMatchTheFullListing() async throws {
        try await ScanFixture.run { fixture in
            for path in ["a.txt", "Photos/x.jpg", "Photos/2024/y.jpg", "Photos 2/z.jpg", "Docs/deep/er/w.pdf"] {
                try fixture.write(path)
            }
            try await fixture.scan()
            for location in [FolderLocation(rootID: fixture.rootID), FolderLocation(rootID: fixture.rootID, path: "Photos"),
                             FolderLocation(rootID: fixture.rootID, path: "Docs/deep"), FolderLocation(rootID: fixture.rootID, path: "Nope")] {
                let full = try await fixture.library.folderContents(of: location)
                #expect(try await fixture.library.subfolders(of: location) == full.subfolders)
            }
        }
    }

    /// "Photos 2", "Photos.old" and "Photos0" share the prefix "Photos" but are not inside "Photos".
    @Test func foldersWithACommonPrefixAreKeptApart() async throws {
        try await ScanFixture.run { fixture in
            for folder in ["Photos", "Photos 2", "Photos.old", "Photos0", "Photosynthesis"] {
                try fixture.write("\(folder)/x.txt")
            }
            try fixture.write("Photos/inner/y.txt")
            try await fixture.scan()
            let photos = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID, path: "Photos"))
            #expect(photos.files.map(\.relativePath) == ["Photos/x.txt"])
            #expect(photos.subfolders.map(\.name) == ["inner"])
            let root = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID))
            #expect(root.subfolders.map(\.name) == ["Photos", "Photos 2", "Photos.old", "Photos0", "Photosynthesis"])
        }
    }

    /// The same visible name in both Unicode forms is two folders, each with its own files.
    @Test func precomposedAndDecomposedFoldersAreDifferentFolders() async throws {
        try await ScanFixture.run { fixture in
            let nfc = "Caf\u{E9}", nfd = "Cafe\u{301}"
            try fixture.write("a/\(nfc)/one.txt")
            try fixture.write("b/\(nfd)/two.txt")
            try fixture.write("b/\(nfd)/sub/three.txt")
            try await fixture.scan()

            let a = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID, path: "a"))
            let b = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID, path: "b"))
            #expect(a.subfolders.map { Array($0.name.utf8) } == [Array(nfc.utf8)])
            #expect(b.subfolders.map { Array($0.name.utf8) } == [Array(nfd.utf8)])
            #expect(a.subfolders.first?.location != FolderLocation(rootID: fixture.rootID, path: "b/\(nfc)"))

            let decomposed = try await fixture.library.folderContents(of: try #require(b.subfolders.first).location)
            #expect(decomposed.files.map(\.name) == ["two.txt"])
            #expect(decomposed.subfolders.map(\.name) == ["sub"])
            // Asking for the precomposed spelling finds nothing: the index has only the decomposed one.
            let wrongSpelling = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID, path: "b/\(nfc)"))
            #expect(wrongSpelling.isEmpty)
        }
    }

    /// An unplugged drive's folders stay browsable from the index, with their files marked offline.
    @Test func anOfflineRootCanStillBeBrowsed() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("Album/a.jpg")
            try fixture.write("Album/b.jpg")
            try await fixture.scan()
            try await fixture.library.database.write { db in
                try db.execute(sql: "UPDATE volumes SET uuid = '00000000-0000-0000-0000-00000000DEAD'")
            }
            try await fixture.scan()
            let root = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID))
            #expect(root.subfolders.first?.unavailableCount == 2)
            let album = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID, path: "Album"))
            #expect(album.files.map(\.status) == [.offline, .offline])
        }
    }

    @Test func namesSortLikeTheFinder() async throws {
        try await ScanFixture.run { fixture in
            for name in ["file 10.txt", "File 2.txt", "file 1.txt", "Zebra.txt", "apple.txt"] { try fixture.write(name) }
            try await fixture.scan()
            let root = try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID))
            #expect(root.files.map(\.name) == ["apple.txt", "file 1.txt", "File 2.txt", "file 10.txt", "Zebra.txt"])
        }
    }

    @Test func anUnknownFolderIsEmpty() async throws {
        try await ScanFixture.run { fixture in
            try fixture.write("a.txt")
            try await fixture.scan()
            #expect(try await fixture.library.folderContents(of: FolderLocation(rootID: fixture.rootID, path: "nope")).isEmpty)
            #expect(try await fixture.library.folderContents(of: FolderLocation(rootID: 999)).isEmpty)
        }
    }
}

struct FolderLocationTests {
    @Test func ancestryParentAndAppending() {
        let root = FolderLocation(rootID: 1)
        let deep = FolderLocation(rootID: 1, path: "Photos/2024/June")
        #expect(root.isRoot && root.name == nil && root.parent == nil)
        #expect(deep.name == "June")
        #expect(deep.parent == FolderLocation(rootID: 1, path: "Photos/2024"))
        #expect(FolderLocation(rootID: 1, path: "Photos").parent == root)
        #expect(deep.ancestry.map(\.path) == ["", "Photos", "Photos/2024", "Photos/2024/June"])
        #expect(root.appending("Photos").appending("2024") == FolderLocation(rootID: 1, path: "Photos/2024"))
    }

    @Test func containmentIsByWholeComponents() {
        let photos = FolderLocation(rootID: 1, path: "Photos")
        #expect(FolderLocation(rootID: 1, path: "Photos/2024").isWithin(photos))
        #expect(photos.isWithin(photos))
        #expect(photos.isWithin(FolderLocation(rootID: 1)))
        #expect(!FolderLocation(rootID: 1, path: "Photos 2").isWithin(photos))
        #expect(!FolderLocation(rootID: 2, path: "Photos/2024").isWithin(photos))
    }

    @Test func equalityIsByteExact() {
        let nfc = FolderLocation(rootID: 1, path: "Caf\u{E9}")
        let nfd = FolderLocation(rootID: 1, path: "Cafe\u{301}")
        #expect(nfc.path == nfd.path) // Swift's String equality ignores the difference…
        #expect(nfc != nfd) // …a location does not.
        #expect(Set([nfc, nfd]).count == 2)
    }
}

struct NavigationHistoryTests {
    @Test func backAndForwardBehaveLikeABrowser() {
        var history = NavigationHistory<Int>()
        #expect(!history.canGoBack && !history.canGoForward && history.current == nil)
        history.visit(1)
        history.visit(2)
        history.visit(3)
        history.goBack()
        history.goBack()
        #expect(history.current == 1 && history.canGoForward && !history.canGoBack)
        history.goForward()
        #expect(history.current == 2)
        history.visit(9) // a new place drops the forward list
        #expect(history.current == 9 && !history.canGoForward)
        history.goBack()
        #expect(history.current == 2)
    }

    @Test func revisitingTheCurrentPlaceAddsNothing() {
        var history = NavigationHistory(current: 1)
        history.visit(1)
        #expect(!history.canGoBack)
    }

    @Test func removedPlacesDisappearFromTheHistory() {
        var history = NavigationHistory<Int>()
        for place in [1, 2, 3, 2, 4] { history.visit(place) }
        history.goBack() // current 2, forward [4]
        history.removeAll { $0 == 2 }
        #expect(history.current == 3)
        history.goBack()
        #expect(history.current == 1)
        history.goForward()
        history.goForward()
        #expect(history.current == 4)
    }
}
