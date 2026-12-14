import Foundation
import GRDB
import Testing
@testable import CratesCore

/// A root on a separate volume that is disconnected and reconnected elsewhere. The volume is a
/// small APFS disk image made in the test's temporary folder and attached hidden from Finder
/// (`-nobrowse`). Mounting is a system action, so the test only runs with
/// `CRATES_DISK_IMAGE_TESTS=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CRATES_DISK_IMAGE_TESTS"] == "1"))
struct ExternalVolumeTests {
    @Test func aRootOnADetachedVolumeGoesOfflineAndReturnsAtANewMountPoint() async throws {
        try await ScanFixture.run { fixture in
            let image = fixture.folder.appending(path: "Drive.dmg").path(percentEncoded: false)
            let firstMount = fixture.folder.appending(path: "mount-1").path(percentEncoded: false)
            let secondMount = fixture.folder.appending(path: "mount-2").path(percentEncoded: false)
            try Self.hdiutil("create", "-size", "16m", "-fs", "APFS", "-volname", "Crates Test Drive", "-layout", "NONE", image)
            try Self.hdiutil("attach", "-nobrowse", "-mountpoint", firstMount, image)
            var attachedAt: String? = firstMount
            defer { if let attachedAt { try? Self.hdiutil("detach", "-force", attachedAt) } }

            let photos = firstMount + "/Photos"
            try FileManager.default.createDirectory(atPath: photos + "/2024", withIntermediateDirectories: true)
            try Data(repeating: 1, count: 2_000).write(to: URL(filePath: photos + "/2024/beach.jpg"))
            try Data(repeating: 2, count: 3_000).write(to: URL(filePath: photos + "/cover.png"))

            let root = try await fixture.library.addRoot(at: URL(filePath: photos))
            #expect(root.isRemovable)
            #expect(root.volumeLabel == "Crates Test Drive")
            var report = try await fixture.library.indexer.scan(rootID: root.id)
            #expect(report.added == 2)
            let (relativePath, mountPath) = try await fixture.library.database.read { db in
                let row = try Row.fetchOne(db, sql: "SELECT v.last_mount_path, r.rel_path FROM roots r JOIN volumes v ON v.id = r.volume_id WHERE r.id = ?", arguments: [root.id])
                return (row?["rel_path"] as String?, row?["last_mount_path"] as String?)
            }
            #expect(relativePath == "Photos")
            #expect(mountPath?.hasSuffix("/mount-1") == true)

            // Unplugged.
            try Self.hdiutil("detach", firstMount)
            attachedAt = nil
            report = try await fixture.library.indexer.scan(rootID: root.id)
            #expect(report.phase == .volumeUnavailable)
            #expect(try await fixture.library.roots().first { $0.id == root.id }?.status == .offline)
            let offline = try await fixture.library.database.read { db in
                try String.fetchAll(db, sql: "SELECT status FROM files WHERE root_id = ?", arguments: [root.id])
            }
            #expect(offline == ["offline", "offline"])

            // Plugged in again, mounted somewhere else.
            try Self.hdiutil("attach", "-nobrowse", "-mountpoint", secondMount, image)
            attachedAt = secondMount
            report = try await fixture.library.indexer.scan(rootID: root.id)
            #expect(report.phase == .finished)
            #expect(report.updated == 2 && report.added == 0 && report.missing == 0)
            let back = try #require(try await fixture.library.roots().first { $0.id == root.id })
            #expect(back.status == .online)
            #expect(back.path.hasSuffix("/mount-2/Photos"))
        }
    }

    static func hdiutil(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments + ["-quiet"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CratesError.invalidInput("hdiutil \(arguments.first ?? "") failed with status \(process.terminationStatus)")
        }
    }
}
