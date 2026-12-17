import AppKit
import Darwin
import QuartzCore

/// A scripted scroll of the results views, for measuring rendering on large libraries. Opt-in with
/// `-CratesBenchmark <output.json>`: once a window shows results, it drives the grid and then the
/// list with a display link, records frame timing, main-thread work, CPU and memory, writes the
/// numbers as JSON and quits. The same script as the S0 grid spike, so results compare.
@MainActor
final class ResultsBenchmark: NSObject {
    static let outputPath = UserDefaults.standard.string(forKey: "CratesBenchmark")
    static var isEnabled: Bool { outputPath != nil }
    private static var running: ResultsBenchmark?
    /// Diagnostic counts from the views while the benchmark runs.
    static var counts: [String: Int] = [:]
    static func count(_ key: String) { if isEnabled { counts[key, default: 0] += 1 } }

    /// Called by a results view when it is on screen with rows: starts the benchmark once.
    static func resultsAppeared(scrollView: NSScrollView, model: ResultsModel, attempt: Int = 0) {
        guard isEnabled, running == nil else { return }
        guard model.count > 0, scrollView.window != nil else {
            // The first update can come before the view is in its window or the rows have arrived.
            if attempt < 100 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    resultsAppeared(scrollView: scrollView, model: model, attempt: attempt + 1)
                }
            }
            return
        }
        let benchmark = ResultsBenchmark(model: model)
        running = benchmark
        benchmark.start(on: scrollView)
    }

    /// The list registers here when it appears, so the script can scroll it too.
    static func listAppeared(scrollView: NSScrollView) {
        running?.listScrollView = scrollView
    }

    private struct Phase: Encodable {
        var name: String
        var frames: Int
        var frameMsP50: Double
        var frameMsP95: Double
        var frameMsMax: Double
        var workMsP50: Double
        var workMsP95: Double
        var workMsMax: Double
        var hitches: Int
        var cpuPercent: Double
        var distancePoints: Double
    }

    private let model: ResultsModel
    private weak var scrollView: NSScrollView?
    private weak var listScrollView: NSScrollView?
    private var link: CADisplayLink?
    private var step = 0
    private var phaseStart: CFTimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var startOffset: CGFloat = 0
    private var intervals: [Double] = []
    private var work: [Double] = []
    private var cpuStart = 0.0
    private var target = 1.0 / 60
    private var phases: [Phase] = []
    private var jumps: [String: Double] = [:]
    private var jumpTargets: [Double] = [0.25, 0.5, 0.75, 1, 0]
    private var jumpIssued: CFTimeInterval = 0
    private var memoryAtStart: UInt64 = 0
    private var memoryPeak: UInt64 = 0

    private struct ScrollPhase {
        let name: String
        let speed: CGFloat
        let seconds: Double
        let list: Bool
    }

    private let script = [
        ScrollPhase(name: "grid, steady 2,000 pt/s", speed: 2_000, seconds: 8, list: false),
        ScrollPhase(name: "grid, fling 20,000 pt/s", speed: 20_000, seconds: 5, list: false),
        ScrollPhase(name: "list, steady 2,000 pt/s", speed: 2_000, seconds: 6, list: true),
        ScrollPhase(name: "list, fling 20,000 pt/s", speed: 20_000, seconds: 4, list: true),
    ]

    private init(model: ResultsModel) {
        self.model = model
    }

    private func start(on scrollView: NSScrollView) {
        self.scrollView = scrollView
        memoryAtStart = Self.footprint()
        Self.log("started with \(model.count) results")
        // The window's display link, not the grid's: it keeps firing when the grid is replaced by the list.
        guard let window = scrollView.window else { return }
        let link = window.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private var activeScrollView: NSScrollView? {
        if step >= 2, step - 2 < script.count, script[step - 2].list { return listScrollView }
        return scrollView
    }

    private func maxOffset(_ scrollView: NSScrollView) -> CGFloat {
        max(0, (scrollView.documentView?.frame.height ?? 0) - scrollView.contentSize.height)
    }

    private func scroll(_ scrollView: NSScrollView, to y: CGFloat) {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), maxOffset(scrollView))))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.documentView?.layoutSubtreeIfNeeded()
        scrollView.displayIfNeeded()
    }

    @objc private func tick(_ link: CADisplayLink) {
        memoryPeak = max(memoryPeak, Self.footprint())
        let now = link.timestamp
        if link.targetTimestamp > link.timestamp { target = link.targetTimestamp - link.timestamp }
        switch step {
        case 0: // settle for a second (first thumbnails, first pages)
            phaseStart = now
            step = 1
        case 1:
            if now - phaseStart > 1 { beginPhase(now) }
        case 2..<(2 + script.count):
            let phase = script[step - 2]
            if phase.list, listScrollView == nil {
                // Switch to the list and wait for it to appear.
                if model.viewMode != .list { model.viewMode = .list }
                phaseStart = now
                return
            }
            guard let scrollView = activeScrollView else { return }
            intervals.append((now - lastTimestamp) * 1_000)
            lastTimestamp = now
            let elapsed = now - phaseStart
            let start = CACurrentMediaTime()
            scroll(scrollView, to: startOffset + CGFloat(elapsed) * phase.speed)
            work.append((CACurrentMediaTime() - start) * 1_000)
            if elapsed >= phase.seconds {
                endPhase(phase, scrollView: scrollView, seconds: elapsed)
                beginPhase(now)
            }
        case 2 + script.count: // jumps in the list: time until the frame after the jump
            guard let scrollView = listScrollView else { step += 1; return }
            if jumpIssued == 0 {
                guard let fraction = jumpTargets.first else { step += 1; return }
                jumpIssued = CACurrentMediaTime()
                scroll(scrollView, to: CGFloat(fraction) * maxOffset(scrollView))
            } else {
                let fraction = jumpTargets.removeFirst()
                jumps["\(Int(fraction * 100))%"] = (CACurrentMediaTime() - jumpIssued) * 1_000
                jumpIssued = 0
            }
        default:
            link.invalidate()
            finish()
        }
    }

    private func beginPhase(_ now: CFTimeInterval) {
        step += 1
        Self.log("step \(step)")
        intervals = []
        work = []
        phaseStart = now
        lastTimestamp = now
        cpuStart = Self.cpuSeconds()
        if let scrollView = activeScrollView {
            startOffset = scrollView.contentView.bounds.minY
            if startOffset > maxOffset(scrollView) * 0.8 { scroll(scrollView, to: 0); startOffset = 0 }
        }
    }

    private func endPhase(_ phase: ScrollPhase, scrollView: NSScrollView, seconds: Double) {
        Self.counts["end.\(step).offset"] = Int(scrollView.contentView.bounds.minY)
        Self.counts["end.\(step).docHeight"] = Int(scrollView.documentView?.frame.height ?? -1)
        if let collection = scrollView.documentView as? NSCollectionView {
            Self.counts["end.\(step).visibleItems"] = collection.indexPathsForVisibleItems().count
            Self.counts["end.\(step).firstVisible"] = collection.indexPathsForVisibleItems().map(\.item).min() ?? -1
        }
        func percentile(_ values: [Double], _ p: Double) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
        }
        let budget = target * 1_000
        phases.append(Phase(
            name: phase.name, frames: intervals.count,
            frameMsP50: percentile(intervals, 0.5), frameMsP95: percentile(intervals, 0.95), frameMsMax: intervals.max() ?? 0,
            workMsP50: percentile(work, 0.5), workMsP95: percentile(work, 0.95), workMsMax: work.max() ?? 0,
            hitches: intervals.filter { $0 > budget * 1.5 }.count,
            cpuPercent: (Self.cpuSeconds() - cpuStart) / seconds * 100,
            distancePoints: Double(scrollView.contentView.bounds.minY - startOffset)))
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("CratesBenchmark: \(message)\n".utf8))
    }

    private func finish() {
        Self.log("finished")
        struct Result: Encodable {
            var results: Int
            var refreshHz: Double
            var memoryAtStartMB: Double
            var memoryPeakMB: Double
            var memoryEndMB: Double
            var phases: [Phase]
            var jumpsMs: [String: Double]
            var thumbnails: [String: Int]
            var viewCounts: [String: Int]
        }
        let statistics = model.thumbnails.statistics
        let result = Result(
            results: model.count, refreshHz: (1 / target).rounded(),
            memoryAtStartMB: Double(memoryAtStart) / 1_048_576, memoryPeakMB: Double(memoryPeak) / 1_048_576,
            memoryEndMB: Double(Self.footprint()) / 1_048_576, phases: phases, jumpsMs: jumps,
            thumbnails: ["requests": statistics.requests, "memoryHits": statistics.memoryHits, "diskHits": statistics.diskHits, "generated": statistics.generated,
                         "unavailable": statistics.unavailable, "failed": statistics.failed, "cancelled": statistics.cancelled],
            viewCounts: Self.counts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let path = Self.outputPath, let data = try? encoder.encode(result) {
            try? data.write(to: URL(filePath: path), options: .atomic)
        }
        NSApp.terminate(nil)
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    /// The memory macOS charges the app for (Activity Monitor's "Memory").
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
