import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Times result sets and page reads on a large development library (see `DevelopmentLibraryTests`).
/// Opt-in, release build:
///
///     CRATES_BENCH_DATA=<data folder> CRATES_BENCH_LIBRARY=<library id> swift test -c release \
///         -Xswiftc -enable-testing --package-path Packages/CratesCore --filter ResultBenchmarkTests
///
/// Prints one line per measurement: the median and the slowest of several runs, in milliseconds.
struct ResultBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CRATES_BENCH_LIBRARY"] != nil))
    func resultSetsAndPagesOnALargeLibrary() async throws {
        let environment = ProcessInfo.processInfo.environment
        let registry = try LibraryRegistry(dataDirectory: URL(filePath: try #require(environment["CRATES_BENCH_DATA"])))
        let libraryID = try #require(environment["CRATES_BENCH_LIBRARY"].flatMap(UUID.init(uuidString:)))
        let library = try registry.openLibrary(id: libraryID)
        let root = try #require(try await library.roots().first)
        let rootLocation = FolderLocation(rootID: root.id)
        let all = try await library.resultSet(for: ResultQuery(source: .allFiles, sort: .name))
        print("BENCH library files=\(all.count)")

        let sources: [(String, ResultSource)] = [
            ("all files", .allFiles),
            ("untagged", .untagged),
            ("recently added", .recentlyAdded(since: .now.addingTimeInterval(-30 * 86_400))),
            ("missing & offline", .unavailable),
            ("folder, 12 000 files", .folder(rootLocation.appending("Large folder"))),
            ("folder, 300 files", .folder(rootLocation.appending("Archive").appending("Batch 00").appending("Group 00"))),
            ("fixed list, 10 000 ids", .files(Array(all.ids.shuffled().prefix(10_000)))),
        ]
        let sorts: [(String, ResultSort)] = [
            ("name", .name), ("name desc", ResultSort(.name, ascending: false)), ("modified desc", .newestFirst),
            ("added desc", .recentlyAddedFirst), ("size", ResultSort(.size, ascending: true)), ("kind", ResultSort(.kind, ascending: true)),
        ]
        for (sourceName, source) in sources {
            for (sortName, sort) in sorts {
                var count = 0
                let times = try await measure(runs: 5) {
                    count = try await library.resultSet(for: ResultQuery(source: source, sort: sort)).count
                }
                report("result \(sourceName) by \(sortName)", times, "\(count) ids")
            }
        }
        for filter in ["beach", "IMG_0", "e", "zz", "summit-0"] {
            var count = 0
            let times = try await measure(runs: 5) {
                count = try await library.resultSet(for: ResultQuery(source: .allFiles, sort: .newestFirst, nameFilter: filter)).count
            }
            report("filter \"\(filter)\" over all files", times, "\(count) ids")
        }

        // Pages of rows by id, at random places in the whole library.
        for pageSize in [100, 250, 1_000] {
            let times = try await measure(runs: 40) {
                let start = Int.random(in: 0..<(all.count - pageSize))
                let rows = try await library.files(ids: Array(all.ids[start..<(start + pageSize)]))
                precondition(rows.count == pageSize)
            }
            report("page of \(pageSize) rows", times, "")
        }
        let totalTimes = try await measure(runs: 5) { _ = try await library.totalSize(ids: all.ids) }
        report("total size of \(all.count) ids", totalTimes, "")

        // For comparison: Finder-like name order in SQL (numbers by value), with GRDB's collation.
        let localized = try await measure(runs: 3) {
            _ = try await library.database.read { db in
                db.add(collation: .localizedStandardCompare)
                return try Int64.fetchAll(db, sql: "SELECT id FROM files WHERE status <> 'ignored' ORDER BY name COLLATE swiftLocalizedStandardCompare, id")
            }
        }
        report("comparison: all files by localized standard name", localized, "")
    }

    private func measure(runs: Int, _ body: () async throws -> Void) async throws -> [Double] {
        let clock = ContinuousClock()
        var times: [Double] = []
        for _ in 0..<runs {
            let start = clock.now
            try await body()
            let elapsed = clock.now - start
            times.append(Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        return times.sorted()
    }

    private func report(_ name: String, _ times: [Double], _ note: String) {
        let median = times[times.count / 2], slowest = times.last!
        print(String(format: "BENCH %@: median %.1f ms, max %.1f ms %@", name, median, slowest, note))
    }
}
