import AppKit
import Foundation
import Darwin
import FolmiCore
import os

/// Signposts for Instruments (Points of Interest / os_signpost). They cost almost nothing when nobody records, and
/// show where a frame went: Markdown parse vs. apply, syntax highlight, Git status, a card drag.
/// Record with: xcrun xctrace record --template 'Time Profiler' --attach Folmi
enum Perf {
    static let signposter = OSSignposter(subsystem: "local.folmi", category: .pointsOfInterest)

    @discardableResult
    static func measure<T>(_ name: StaticString, _ work: () throws -> T) rethrows -> T {
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return try work()
    }
}

/// Samples main-loop gaps, including the unfinished interval when the measured frame completes.
@MainActor
final class MainThreadHeartbeat {
    private var timer: Timer?
    private var previous = ContinuousClock.now
    private(set) var maximumIntervalMilliseconds: Double = 0

    init() {
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        sample()
        timer?.invalidate()
        timer = nil
    }

    private func sample() {
        let now = ContinuousClock.now
        let elapsed = now - previous
        maximumIntervalMilliseconds = max(maximumIntervalMilliseconds,
            Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        PerfLog.mainGap(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        previous = now
    }
}

/// Wall-clock timings for `--perf-log <file>` runs (scripts/perf.sh): launch milestones in ms since the process
/// started, and switch intervals in ms. One tab-separated line per event. Does nothing without the flag.
@MainActor
enum PerfLog {
    private static let handle: FileHandle? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--perf-log"), arguments.indices.contains(index + 1) else { return nil }
        let path = arguments[index + 1]
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()
    static var enabled: Bool { handle != nil }
    /// Whether the run drives itself through switches and quits (scripts/perf.sh).
    static let scripted = CommandLine.arguments.contains("--perf-run")
    private static var scriptStarted = false
    static func beginScriptRun() -> Bool {
        guard !scriptStarted else { return false }
        scriptStarted = true
        return true
    }
    private static var seen: Set<String> = []

    /// Kernel start time of this process, so a milestone includes dyld and Swift runtime start-up.
    static var launched: Date { processStart }
    private static let processStart: Date = {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()

    /// Set when `--perf-run` starts clicking: a launch milestone first reached after that (a reader the script opened
    /// 10 s in) measures the script's pace, not launch, so it is not logged.
    static var launchOver = false
    static var measuringUI = false
    static var historyInput: ((String) -> Void)?
    struct UITrace: Sendable {
        let name: String
        let id: Int
        let start: ContinuousClock.Instant
    }
    private struct UISample {
        let trace: UITrace
        let heartbeat: MainThreadHeartbeat?
        var publishedAt: ContinuousClock.Instant?
        var viewAt: ContinuousClock.Instant?
    }
    private static var uiSequence = 0
    private static var uiSample: UISample?
    private static var expectedRefresh: (path: String, revision: String)?
    private static var uiFramePending = false
    static var uiSamplePending: Bool { uiSample != nil }
    private(set) static var editingSample: (path: String, start: ContinuousClock.Instant)?
    private static weak var registeredEditor: EditorTextView?
    private static var registeredEditorKey: (root: URL, column: UUID, path: String)?
    private static var uiReaderApplied: (root: URL, column: UUID, path: String)?

    static func uiReaderDidApply(root: URL, column: UUID, path: String) {
        guard measuringUI else { return }
        uiReaderApplied = (root, column, path)
    }

    static func hasUIReaderApplied(root: URL, column: UUID, path: String) -> Bool {
        guard let applied = uiReaderApplied else { return false }
        return applied.root == root && applied.column == column && applied.path == path
    }

    static func registerEditor(_ editor: EditorTextView, root: URL, column: UUID, path: String) {
        guard measuringUI else { return }
        registeredEditor = editor
        registeredEditorKey = (root, column, path)
    }

    static func editorForTyping(root: URL, column: UUID, path: String) -> EditorTextView? {
        guard let key = registeredEditorKey, key.root == root, key.column == column, key.path == path,
              let editor = registeredEditor, editor.window != nil, !editor.isHiddenOrHasHiddenAncestor else { return nil }
        return editor
    }

    static func beginUI(_ name: String, trackStall: Bool = false) {
        uiSequence += 1
        uiSample = UISample(trace: UITrace(name: name, id: uiSequence, start: .now),
                            heartbeat: trackStall ? MainThreadHeartbeat() : nil)
        uiFramePending = false
    }

    static func expectUIRefresh(path: String, revision: String) {
        expectedRefresh = (path, revision)
    }

    static func matchesUIRefresh(_ snapshot: RepositorySnapshot) -> Bool {
        guard uiSample?.trace.name == "allChanges.refreshFrame", let expectedRefresh,
              let revision = snapshot.files.first(where: { $0.path == expectedRefresh.path })?.revision else { return false }
        return revision != expectedRefresh.revision
    }

    static func uiTrace(for names: String...) -> UITrace? {
        guard let trace = uiSample?.trace, names.contains(trace.name) else { return nil }
        return trace
    }

    final class ReadProbe: Sendable {
        private let parts = OSAllocatedUnfairLock(initialState: (git: Duration.zero, parse: Duration.zero))
        func record(_ stage: GitRepository.ReadStage, _ elapsed: Duration) {
            parts.withLock {
                switch stage {
                case .git: $0.git += elapsed
                case .parse: $0.parse += elapsed
                }
            }
        }
        var durations: (git: Duration, parse: Duration) { parts.withLock { $0 } }
        var reporter: GitRepository.ReadStageReporter { { [self] in record($0, $1) } }
    }

    static func uiPhase(_ trace: UITrace?, _ phase: String, since start: ContinuousClock.Instant, detail: String = "") {
        guard let trace else { return }
        uiPhase(trace, phase, elapsed: ContinuousClock.now - start, detail: detail)
    }

    static func uiPhase(_ trace: UITrace?, _ phase: String, elapsed: Duration, detail: String = "") {
        guard let trace, uiSample?.trace.id == trace.id else { return }
        write(trace.name + ".phase." + phase, milliseconds(elapsed), detail: "sample=\(trace.id) \(detail)")
    }

    static func uiPublished(_ trace: UITrace?) {
        guard let trace, uiSample?.trace.id == trace.id, uiSample?.publishedAt == nil else { return }
        uiSample?.publishedAt = .now
        uiPhase(trace, "toPublish", since: trace.start)
    }

    static func uiViewReady(_ name: String) {
        guard let sample = uiSample, sample.trace.name == name, sample.viewAt == nil,
              let published = sample.publishedAt else { return }
        uiSample?.viewAt = .now
        uiPhase(sample.trace, "publishToView", since: published)
    }

    static func uiFrame(_ name: String) {
        guard let sample = uiSample, sample.trace.name == name, !uiFramePending else { return }
        let trace = sample.trace
        let queued = ContinuousClock.now
        uiFramePending = true
        afterFrame {
            guard let current = uiSample, current.trace.id == trace.id else { return }
            sample.heartbeat?.stop()
            if let published = current.publishedAt { uiPhase(trace, "publishToFrame", since: published) }
            if let view = current.viewAt { uiPhase(trace, "viewToFrame", since: view) }
            if current.publishedAt != nil { uiPhase(trace, "frameQueue", since: queued) }
            interval(name, since: trace.start, detail: "sample=\(trace.id)")
            if let heartbeat = sample.heartbeat {
                write("allChanges.stall", heartbeat.maximumIntervalMilliseconds, detail: "\(name) sample=\(trace.id)")
            }
            uiSample = nil
            uiFramePending = false
        }
    }

    static func cancelUI() {
        uiSample?.heartbeat?.stop()
        uiSample = nil
        expectedRefresh = nil
        editingSample = nil
        registeredEditor = nil
        registeredEditorKey = nil
        uiReaderApplied = nil
    }

    static func beginEditing(_ path: String) { editingSample = (path, .now) }

    static func editingFinished(_ name: String, path: String, start: ContinuousClock.Instant, workStarted: ContinuousClock.Instant? = nil) {
        guard let sample = editingSample, sample.path == path, sample.start == start else { return }
        interval(name, since: workStarted ?? start, detail: path)
        editingSample = nil
    }

    /// A launch milestone; only its first occurrence is logged.
    static func mark(_ name: String) {
        guard enabled, !(launchOver && name.hasPrefix("launch.")), seen.insert(name).inserted else { return }
        write(name, Date().timeIntervalSince(processStart) * 1000)
    }
    /// The same milestone once the frame that shows it has been committed.
    static func markAfterFrame(_ name: String) {
        guard enabled else { return }
        afterFrame { mark(name) }
    }
    static func interval(_ name: String, since start: ContinuousClock.Instant, detail: String = "") {
        guard enabled else { return }
        // The extra fixture runs last so the original project switch and reader samples stay comparable.
        if measuringUI {
            switch name {
            case "allChanges.open", "allChanges.refreshFrame", "history.open", "history.select", "history.filter",
                 "editor.keystroke", "editor.highlight", "reader.update": break
            default: return
            }
        }
        write(name, milliseconds(ContinuousClock.now - start), detail: detail)
        if ["reader.swift", "switch.diffFrame", "switch.refreshFrame", "switch.largeProject", "switch.hugeProject"].contains(name) { flushBodies(name) }
    }
    private static func milliseconds(_ elapsed: Duration) -> Double {
        Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }
    /// Roughly "on screen": two main-loop turns later, after SwiftUI has applied the change and Core Animation has
    /// committed the transaction that holds it.
    static func afterFrame(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
    }
    private static var largeProjectSwitch: (root: URL, metric: String, start: ContinuousClock.Instant, heartbeat: MainThreadHeartbeat)?
    private static var largeProjectFramePending = false
    static var largeProjectSwitchPending: Bool { largeProjectSwitch != nil }

    static func mainGap(_ milliseconds: Double) {
        guard let pending = largeProjectSwitch, milliseconds > 100 else { return }
        let elapsed = ContinuousClock.now - pending.start
        let end = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        write("main.gap", milliseconds, detail: String(format: "%@ %.1f–%.1fms active=%@", pending.metric,
                                                       end - milliseconds, end, NSApp.isActive.description))
    }

    static func beginLargeProjectSwitch(root: URL, metric: String) {
        guard enabled else { return }
        // A later project must not finish an unpainted file-switch interval from the reader scenario.
        readerSwitch = nil
        largeProjectSwitch?.heartbeat.stop()
        largeProjectFramePending = false
        largeProjectSwitch = (root, metric, .now, MainThreadHeartbeat())
        note("project.switch.begin", metric)
    }

    /// Called after the changes pane has installed the rows for the destination snapshot.
    static func largeProjectListReady(root: URL) {
        guard let pending = largeProjectSwitch, pending.root == root, !largeProjectFramePending else { return }
        largeProjectFramePending = true
        afterFrame {
            guard let current = largeProjectSwitch, current.start == pending.start else { return }
            current.heartbeat.stop()
            interval(current.metric, since: current.start)
            write(current.metric + ".stall", current.heartbeat.maximumIntervalMilliseconds)
            largeProjectSwitch = nil
            largeProjectFramePending = false
        }
    }
    private static var bodies: [String: Int] = [:]
    /// Counts a view body (or representable update) evaluation; each switch line is followed by a `bodies` line with
    /// the views that re-rendered for it, so a change that re-renders too much of the window shows up.
    static func body(_ name: StaticString) {
        guard enabled else { return }
        bodies["\(name)", default: 0] += 1
    }
    private static var spent: [String: Double] = [:]
    /// Main-thread time spent in one named piece of an update (a representable's update, say), summed per switch.
    static func spend(_ name: StaticString, since start: ContinuousClock.Instant) {
        guard enabled else { return }
        let elapsed = ContinuousClock.now - start
        spent["\(name)", default: 0] += Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }
    static func resetBodies() { bodies = [:]; spent = [:] }
    private static func flushBodies(_ name: String) {
        let list = bodies.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map { "\($0.key)×\($0.value)" }
        write("bodies", Double(bodies.values.reduce(0, +)), detail: "\(name) " + list.joined(separator: " "))
        if !spent.isEmpty {
            let times = spent.sorted { $0.value > $1.value }.map { "\($0.key) \(String(format: "%.1f", $0.value))ms" }
            write("spent", spent.values.reduce(0, +), detail: "\(name) " + times.joined(separator: " "))
        }
        bodies = [:]; spent = [:]
    }
    private static var readerSwitch: (path: String, label: String, start: ContinuousClock.Instant)?
    /// A Markdown open the perf script is about to make; `readerPainted` closes it.
    static func beginReaderSwitch(_ path: String, label: String) {
        guard enabled else { return }
        readerSwitch = (path, label, .now); resetBodies()
    }
    /// A step of the pending Markdown open, in ms since it began (for example when the reader's update ran).
    static func readerStep(_ name: String) {
        guard enabled, let pending = readerSwitch else { return }
        interval(name, since: pending.start, detail: pending.label)
    }
    static func readerSwitchStart(for path: String) -> ContinuousClock.Instant? {
        guard let pending = readerSwitch, pending.path == path else { return nil }
        return pending.start
    }
    static func readerPainted(_ path: String, bytes: Int, switchStart: ContinuousClock.Instant?, renderStart: ContinuousClock.Instant?) {
        guard enabled else { return }
        mark("launch.readerPainted")
        if let renderStart { interval("reader.render", since: renderStart, detail: "\(path) \(bytes)B") }
        if let pending = readerSwitch, pending.path == path, pending.start == switchStart {
            readerSwitch = nil
            interval("switch.reader", since: pending.start, detail: "\(pending.label) \(path) \(bytes)B")
        }
    }
    static func note(_ name: String, _ detail: String) {
        guard enabled, !measuringUI || ["error", "editor.fixture", "reader.fixture", "reader.applyFailed"].contains(name) else { return }
        write(name, 0, detail: detail.replacingOccurrences(of: "\n", with: " "))
    }
    private static func write(_ name: String, _ ms: Double, detail: String = "") {
        handle?.write(Data("\(name)\t\(String(format: "%.1f", ms))\t\(detail)\n".utf8))
    }
}
