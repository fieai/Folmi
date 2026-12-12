import XCTest
import SwiftUI
import FolmiCore
@testable import Folmi

/// Pulling from the demo's disposable bare remote: preview, fast-forward, ⌘Z back to before the pull.
final class PullFlowTests: XCTestCase {
    private var cleanupURLs: [URL] = []
    override func tearDownWithError() throws {
        for url in cleanupURLs.reversed() { try? FileManager.default.removeItem(at: url) }
        cleanupURLs = []
    }

    @MainActor
    private func eventually(_ description: String, timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { XCTFail("等待超时：\(description)"); throw FolmiFailure(message: description) }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
    }

    @MainActor
    private func openDemo() async throws -> (FolmiModel, DemoRepository) {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-PullTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        cleanupURLs.append(settings)
        let demo = try await DemoRepository.create(remoteUpdates: true)
        cleanupURLs.append(demo.root.deletingLastPathComponent())
        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually("打开演示项目") { !model.busy && model.snapshot != nil }
        return (model, demo)
    }

    @MainActor
    func testPullPreviewShowsTheIncomingTitleFileAndWorkingTreeImpact() async throws {
        let (model, _) = try await openDemo()
        model.preparePull()
        try await eventually("读取拉取清单") { !model.pullLoading }
        let preview = try XCTUnwrap(model.pullPlan?.preview)
        XCTAssertEqual(preview.files.map(\.path), ["docs/team.md"])
        XCTAssertEqual(preview.localFileCount, model.snapshot?.files.count)
        let hosting = NSHostingView(rootView: PullSheet(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(400))
        let text = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(text.contains("添加团队约定"), text)
        XCTAssertTrue(text.contains("docs/team.md"), text)
        XCTAssertTrue(text.contains("无重叠"), text)
    }

    @MainActor
    func testPreviewPullThenUndoReturnsToBeforeThePull() async throws {
        let (model, demo) = try await openDemo()
        let before = try XCTUnwrap(model.snapshot)
        let changed = before.files.map(\.path)

        model.preparePull()
        XCTAssertTrue(model.showPull)
        try await eventually("读取拉取计划") { !model.pullLoading }
        let plan = try XCTUnwrap(model.pullPlan, model.pullProblem ?? "")
        XCTAssertEqual(plan.behind, 1); XCTAssertEqual(plan.ahead, 0)
        XCTAssertEqual(model.pullKind, .fastForward)
        XCTAssertEqual(plan.command(.fastForward), "git merge --ff-only demo/main")
        XCTAssertTrue(model.canPull, model.pullBlockedReason ?? "")

        model.runPull()
        try await eventually("拉取完成") { !model.busy }
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showPull)
        XCTAssertEqual(model.snapshot?.behind, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: demo.root.appendingPathComponent("docs/team.md").path))
        XCTAssertEqual(model.snapshot?.files.map(\.path), changed, "没提交的改动原样保留")
        XCTAssertEqual(model.undoLabel, "拉取 demo/main")

        model.undoGitOperation()
        try await eventually("撤销拉取") { !model.busy }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.snapshot?.head, before.head)
        XCTAssertEqual(model.snapshot?.files, before.files)
        XCTAssertEqual(model.snapshot?.behind, 1, "撤销后又落后远端一个提交")
        XCTAssertFalse(FileManager.default.fileExists(atPath: demo.root.appendingPathComponent("docs/team.md").path))
    }

    @MainActor
    func testPullPreviewJoinsTheRunningCheck() async throws {
        let (model, demo) = try await openDemo()
        let gate = demo.root.deletingLastPathComponent().appendingPathComponent("fetch-gate")
        let uploadPack = gate.appendingPathComponent("upload-pack")
        let calls = gate.appendingPathComponent("calls")
        let proceed = gate.appendingPathComponent("proceed")
        try FileManager.default.createDirectory(at: gate, withIntermediateDirectories: false)
        let script = #"""
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        echo fetch >> calls
        while [ ! -f proceed ]; do sleep 0.05; done
        exec /usr/bin/git upload-pack "$@"
        """#
        try script.write(to: uploadPack, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: uploadPack.path)
        _ = try await CommandRunner.git(["config", "remote.demo.uploadpack", uploadPack.path], at: demo.root, environment: demo.environment)
        defer { try? Data().write(to: proceed) }

        model.checkRemote()
        try await eventually("开始取回") { FileManager.default.fileExists(atPath: calls.path) }
        XCTAssertEqual(model.snapshot?.behind, 0)
        model.preparePull()
        XCTAssertTrue(model.pullLoading)
        XCTAssertNil(model.pullPlan)
        try Data().write(to: proceed)
        try await eventually("等同一次取回和预览完成") { !model.fetching && !model.pullLoading }
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "fetch\n")
        XCTAssertEqual(model.snapshot?.behind, 1)
        XCTAssertEqual(model.pullPlan?.behind, 1)
        XCTAssertEqual(model.remoteFetchChanges, [.init(remote: "demo", name: "main", kind: .updated)])
        XCTAssertNotNil(model.lastFetch)
        XCTAssertTrue(model.canPull)
    }

    @MainActor
    func testFailedCheckPreservesSuccessTimeAndRetryRebuildsPreview() async throws {
        let (model, demo) = try await openDemo()
        let root = try XCTUnwrap(model.repositoryURL)
        let checked = await model.fetchNow(root: root)
        XCTAssertTrue(checked, model.fetchProblem ?? "未完成远端检查")
        let lastSuccess = try XCTUnwrap(model.lastFetch)
        let originalURL = try await CommandRunner.git(["remote", "get-url", "demo"], at: demo.root, environment: demo.environment)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func setURL(_ target: String) async throws {
            _ = try await CommandRunner.git(["remote", "set-url", "demo", target], at: demo.root, environment: demo.environment)
        }
        try await setURL(demo.root.appendingPathComponent("missing.git").path)
        model.preparePull()
        try await eventually("显示取回失败") { !model.pullLoading }
        XCTAssertNotNil(model.fetchProblem)
        XCTAssertEqual(model.lastFetch, lastSuccess)
        XCTAssertNil(model.pullPlan)
        XCTAssertFalse(model.canPull)

        try await setURL(originalURL)
        model.preparePull()
        try await eventually("取回恢复") { !model.pullLoading }
        XCTAssertNil(model.fetchProblem)
        XCTAssertEqual(model.pullPlan?.behind, 1)
        XCTAssertTrue(model.canPull)
        XCTAssertEqual(model.remoteFetchChanges, [])
    }
}
