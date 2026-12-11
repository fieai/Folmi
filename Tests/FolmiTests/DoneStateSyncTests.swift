import AppKit
import SwiftUI
import XCTest
@testable import FolmiCore
@testable import Folmi

final class DoneStateSyncTests: XCTestCase {
    @MainActor
    private func makeModel(ahead: Int, behind: Int) -> FolmiModel {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("DoneStateSync-\(UUID().uuidString)")
        let model = FolmiModel(store: WorkspaceStore(url: path.appendingPathComponent("workspace.json")))
        model.snapshot = RepositorySnapshot(root: path, branch: "main", head: "abc", files: [],
            commits: [CommitSummary(id: "abc", shortID: "abc", subject: "today", date: Date())],
            branches: ["main"], remotes: ["origin"], fingerprint: "sync", upstream: "origin/main", ahead: ahead, behind: behind)
        return model
    }

    /// A clean worktree behind upstream has work left; the wrap-up must expose Pull instead of a green done state.
    @MainActor
    func testCleanBehindWorkspaceOffersPullWithoutClaimingAllDone() async throws {
        let model = makeModel(ahead: 0, behind: 1)
        XCTAssertFalse(model.isAllDone)
        XCTAssertEqual(model.daySummary?.behind, 1)
        let host = NSHostingView(rootView: DoneState(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(nanoseconds: 400_000_000)
        let shown = try ScreenText.read(host).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(shown.contains("工作区干净"), shown)
        XCTAssertTrue(shown.contains("1个提交待拉取"), shown)
        XCTAssertTrue(shown.contains("拉取"), shown)
        XCTAssertFalse(DoneState.titles.contains { shown.contains($0.replacingOccurrences(of: " ", with: "")) }, shown)
        XCTAssertFalse(shown.contains("都已推送"), shown)
    }

    @MainActor
    func testDivergedCleanWorkspaceRetainsBothSyncDirections() async {
        let model = makeModel(ahead: 2, behind: 3)
        XCTAssertFalse(model.isAllDone)
        XCTAssertEqual(model.daySummary?.unpushed, 2)
        XCTAssertEqual(model.daySummary?.behind, 3)
    }

    @MainActor
    func testCleanSynchronizedWorkspaceCanStillFinish() async {
        let model = makeModel(ahead: 0, behind: 0)
        XCTAssertTrue(model.isAllDone)
        XCTAssertEqual(model.daySummary?.behind, 0)
    }

    /// An unchanged tracking ref must not make a failed or unattempted check look current.
    @MainActor
    func testRemoteControlsShowFreshnessAndKeepLastSuccessAfterFailure() async throws {
        let model = makeModel(ahead: 0, behind: 0)
        let root = try XCTUnwrap(model.snapshot?.root)
        model.repositoryURL = root
        let size = NSSize(width: 300, height: 420)
        let host = NSHostingView(rootView: VStack {
            RemoteToolbarButton(model: model)
            DoneState(model: model)
        }.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func visible() async throws -> String {
            try await Task.sleep(for: .milliseconds(300))
            return try ScreenText.read(host, scale: 3).replacingOccurrences(of: " ", with: "")
        }

        let unchecked = try await visible()
        XCTAssertTrue(unchecked.contains("尚未检查远端"), unchecked)
        XCTAssertFalse(unchecked.contains("一致"), unchecked)

        let job = Task { try? await Task.sleep(for: .seconds(10)); return true }
        defer { job.cancel() }
        model.fetchJobs[root] = job
        let checking = try await visible()
        XCTAssertTrue(checking.contains("正在检查远端"), checking)
        model.fetchJobs[root] = nil

        model.lastFetch = Date()
        let checked = try await visible()
        XCTAssertTrue(checked.contains("一致"), checked)
        XCTAssertTrue(checked.contains("刚刚检查"), checked)

        model.fetchProblem = "连接远端超时"
        let failed = try await visible()
        XCTAssertTrue(failed.contains("重试检查"), failed)
        XCTAssertTrue(failed.contains("检查远端失败"), failed)
        XCTAssertTrue(failed.contains("上次成功检查"), failed)
        XCTAssertFalse(failed.contains("一致"), failed)
    }

    /// The title changes from day to day but not within a day.
    func testDoneTitleStaysForTheDayAndRotates() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let morning = Date(timeIntervalSince1970: 1_800_000_000), evening = morning.addingTimeInterval(8 * 3600)
        XCTAssertEqual(DoneState.title(on: morning, calendar: calendar), DoneState.title(on: evening, calendar: calendar))
        let week = (0..<7).map { DoneState.title(on: morning.addingTimeInterval(Double($0) * 86_400), calendar: calendar) }
        XCTAssertEqual(Set(week).count, 7)
    }
}
