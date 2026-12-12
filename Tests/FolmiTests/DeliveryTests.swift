import SwiftUI
import XCTest
import FolmiCore
@testable import Folmi

final class DeliveryTests: XCTestCase {
    func testDemoAndPushToDisposableBareRemote() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let repository = GitRepository(url: demo.root, environment: demo.environment)
        let state = try await repository.load()
        XCTAssertEqual(state.branch, "main")
        XCTAssertEqual(state.files.count, 3)
        XCTAssertTrue(state.files.contains { $0.path == "README.md" && $0.hasWorking && $0.hasStaged })
        let output = try await CommandRunner.git(["push", "--", "demo", "HEAD:refs/heads/main"], at: demo.root, environment: demo.environment)
        XCTAssertFalse(output.contains("fatal:"))
        let remote = demo.root.deletingLastPathComponent().appendingPathComponent("demo-remote.git")
        let pushed = try await CommandRunner.git(["--git-dir", remote.path, "rev-parse", "refs/heads/main"], at: demo.root, environment: demo.environment)
        XCTAssertEqual(pushed.trimmingCharacters(in: .whitespacesAndNewlines), state.head)
        let after = try await repository.load()
        XCTAssertEqual(after.fingerprint, state.fingerprint, "推送不能顺带暂存或提交工作区")
    }

    func testLiteralScriptArgumentsAndFailureOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-ArgTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let literal = "a b;$(touch SHOULD_NOT_EXIST)`touch ALSO_NOT_EXIST`"
        let command = DeliveryCommand(executable: URL(fileURLWithPath: "/usr/bin/printf"), arguments: ["%s", literal])
        let result = try await CommandRunner.run(command, at: root)
        XCTAssertEqual(result.output, literal)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("SHOULD_NOT_EXIST").path))
        let failed = try await CommandRunner.run(DeliveryCommand(executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["not-a-command"]), at: root,
                                                 environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"])
        XCTAssertNotEqual(failed.exitCode, 0)
        XCTAssertTrue(failed.error.contains("not a git command"))
    }

    @MainActor
    func testDeliveryTargetsAndArgumentsAreExplicit() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-DeliveryTest-\(UUID().uuidString)/workspace.json")
        let model = FolmiModel(store: WorkspaceStore(url: config))
        model.snapshot = RepositorySnapshot(root: URL(fileURLWithPath: "/tmp/placeholder"), branch: "feature", head: "abc", files: [], commits: [], branches: [], remotes: ["origin"], fingerprint: "snapshot")
        model.deliveryRemote = "origin"
        XCTAssertThrowsError(try model.makeDelivery(), "不能自动猜测交付目标分支")
        model.deliveryBranch = "main"
        XCTAssertEqual(try model.makeDelivery().arguments, ["push", "--", "origin", "HEAD:refs/heads/main"])
        model.deliveryKind = .gerrit
        XCTAssertEqual(try model.makeDelivery().arguments, ["push", "--", "origin", "HEAD:refs/for/main"])
        model.deliveryBranch = "main:other"
        XCTAssertThrowsError(try model.makeDelivery())
        model.deliveryBranch = "main"
        model.deliveryRemote = "https://unconfigured.invalid/repo"
        XCTAssertThrowsError(try model.makeDelivery(), "推送必须使用当前仓库已有的远程名称")
    }

    /// The plan opens at its start: where it goes and the git command's beginning are on screen without scrolling.
    @MainActor
    func testPushPlanIsReadableWithoutScrolling() async throws {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-PlanView-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: settings) }
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(8)
        while model.busy || model.snapshot == nil { guard Date() < deadline else { return XCTFail("open") }; try await Task.sleep(nanoseconds: 20_000_000) }
        model.deliveryKind = .push; model.deliveryRemote = "demo"; model.deliveryBranch = "main"
        // Shown first with the placeholder, then the plan arrives, as when 预览命令 is pressed in the open sheet.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: DeliverySheet(model: model))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(nanoseconds: 400_000_000)
        model.preflightDelivery()
        while model.deliveryPlan == nil { guard Date() < deadline.addingTimeInterval(4) else { return XCTFail("plan: \(model.errorMessage ?? "")") }; try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 600_000_000)
        let shown = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
        let plan = try XCTUnwrap(model.deliveryPlan)
        XCTAssertTrue(shown.contains("项目"), shown)
        XCTAssertTrue(shown.contains("refs/heads/main\n"), "the branch row: \(shown)")
        // The ends of the long lines are on screen too: nothing is cut off to the right.
        XCTAssertTrue(shown.contains(plan.root.lastPathComponent), "folder name: \(shown)")
        XCTAssertTrue(shown.contains("refs/heads/main'"), "the refspec at the end of the command: \(shown)")
    }

    @MainActor
    func testChangingGerritTargetUpdatesVisibleCommitsAndCumulativeFileList() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        func git(_ args: [String]) async throws {
            _ = try await CommandRunner.git(args, at: demo.root, environment: demo.environment)
        }
        try await git(["push", "--quiet", "demo", "HEAD:refs/heads/main"])
        try await git(["commit", "--quiet", "-m", "补充说明"])
        try await git(["push", "--quiet", "demo", "HEAD:refs/heads/topic"])
        try await git(["add", "Notes.txt"])
        try await git(["commit", "--quiet", "-m", "增加笔记\n\nChange-Id: I0123456789abcdef0123456789abcdef01234567"])
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("workspace.json")))
        let repository = GitRepository(url: demo.root, environment: demo.environment)
        model.repository = repository; model.repositoryURL = demo.root
        model.snapshot = try await repository.load()
        model.deliveryKind = .gerrit; model.deliveryRemote = "demo"; model.deliveryBranch = "main"
        let hosting = NSHostingView(rootView: DeliverySheet(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func waitForPreview(_ title: String) async throws -> String {
            let deadline = Date().addingTimeInterval(6)
            var text = ""
            repeat {
                try await Task.sleep(for: .milliseconds(300))
                text = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
                if text.contains(title) { return text }
            } while Date() < deadline
            XCTFail("没有看到 \(title)\n\(text)")
            return text
        }
        let first = try await waitForPreview("待送审2个提交")
        XCTAssertTrue(first.contains("补充说明"), first)
        XCTAssertTrue(first.contains("README.md"), first)
        XCTAssertTrue(first.contains("一同送审"), first)
        model.deliveryBranch = "topic"
        let next = try await waitForPreview("待送审1个提交")
        XCTAssertTrue(next.contains("增加笔记"), next)
        XCTAssertTrue(next.contains("Notes.txt"), next)
        XCTAssertFalse(next.contains("补充说明"), next)
        XCTAssertFalse(next.contains("README.md"), next)
    }

    /// The target branch moved on since the commit was made: the preview says so, 推送 rebases onto the remote's latest
    /// first and pushes the rebased commit, and the sheet closes once the push went through.
    @MainActor
    func testDeliveryRebasesOntoTheRemotesLatestAndCloses() async throws {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-DeliveryRebase-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: settings) }
        let demo = try await DemoRepository.create(remoteUpdates: true)
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        func git(_ arguments: [String]) async throws -> String {
            try await CommandRunner.git(arguments, at: demo.root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A clean tree with one local commit; the remote already has the teammate's commit on main.
        _ = try await git(["add", "-A"])
        _ = try await git(["commit", "--quiet", "-m", "本地改动"])
        let local = try await git(["rev-parse", "HEAD"])

        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(10)
        func settle() async throws { while model.busy || model.snapshot == nil { guard Date() < deadline else { throw FolmiFailure(message: "timeout: \(model.errorMessage ?? "")") }; try await Task.sleep(nanoseconds: 20_000_000) } }
        try await settle()
        model.deliveryKind = .push; model.deliveryRemote = "demo"; model.deliveryBranch = "main"
        model.showDelivery = true
        // One click: it stops before pushing, because the remote moved on.
        model.deliver()
        while model.deliveryPlan == nil { guard Date() < deadline, model.errorMessage == nil else { return XCTFail(model.errorMessage ?? "plan") }; try await Task.sleep(nanoseconds: 20_000_000) }
        try await settle()
        let plan = try XCTUnwrap(model.deliveryPlan, model.errorMessage ?? "")
        XCTAssertTrue(model.showDelivery, "远端有新提交时停下来，不直接推")
        let unchanged = try await git(["rev-parse", "HEAD"])
        XCTAssertEqual(unchanged, local)
        XCTAssertEqual(plan.behind, 1)
        XCTAssertEqual(plan.base?.name, "demo/main")
        XCTAssertTrue(model.deliveryCommandsText.hasPrefix("'/usr/bin/git' 'rebase' "), model.deliveryCommandsText)

        model.deliver()
        try await settle()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showDelivery, "推送成功后关闭弹窗")
        let head = try await git(["rev-parse", "HEAD"])
        XCTAssertNotEqual(head, local)
        let parent = try await git(["rev-parse", "HEAD^"]), pushed = try await git(["ls-remote", "demo", "refs/heads/main"])
        XCTAssertEqual(parent, plan.base?.commit, "本地提交挪到了远端最新之上")
        XCTAssertEqual(pushed.prefix(40), Substring(head))
    }

    /// A push to a second remote clears the pending count without moving the branch's upstream.
    @MainActor
    func testPushIsOneClickWhenTheRemoteHasNothingNew() async throws {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-DeliveryOneClick-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: settings) }
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let remote = parent.appendingPathComponent("publish.git")
        func git(_ arguments: [String]) async throws -> String {
            try await CommandRunner.git(arguments, at: demo.root, environment: demo.environment)
        }
        _ = try await git(["init", "--bare", "--quiet", "--template=", remote.path])
        _ = try await git(["remote", "add", "publish", remote.path])
        _ = try await git(["push", "--quiet", "-u", "demo", "main"])
        _ = try await git(["push", "--quiet", "publish", "HEAD:refs/heads/main"])
        _ = try await git(["add", "-A"])
        _ = try await git(["commit", "--quiet", "-m", "本地改动"])
        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(10)
        func settle() async throws { while model.busy || model.snapshot == nil { guard Date() < deadline else { throw FolmiFailure(message: "timeout") }; try await Task.sleep(nanoseconds: 20_000_000) } }
        try await settle()
        XCTAssertEqual(model.unpushedCount, 1)
        XCTAssertEqual(model.daySummary?.unpushed, 1)
        let hosting = NSHostingView(rootView: DoneState(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = hosting; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(400))
        let before = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(before.contains("1个提交没有推送"), before)

        model.deliveryKind = .push; model.deliveryRemote = "publish"; model.deliveryBranch = "main"
        model.showDelivery = true
        XCTAssertNil(model.deliveryPlan)
        model.deliver()
        try await Task.sleep(nanoseconds: 100_000_000)
        try await settle()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showDelivery)
        let pushed = try await git(["ls-remote", "publish", "refs/heads/main"])
        XCTAssertEqual(pushed.prefix(40), Substring(model.snapshot?.head ?? "-"))
        XCTAssertEqual(model.snapshot?.upstream, "demo/main")
        XCTAssertEqual(model.snapshot?.ahead, 1)
        XCTAssertEqual(model.unpushedCount, 0)
        XCTAssertEqual(model.daySummary?.unpushed, 0)
        XCTAssertTrue(model.isAllDone)
        try await Task.sleep(for: .milliseconds(400))
        let after = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(after.contains("都已推送"), after)
        XCTAssertFalse(after.contains("没有推送"), after)

        let board = ProjectBoard()
        board.refresh(projects: model.projects)
        while board.refreshing { guard Date() < deadline else { return XCTFail("项目总览刷新超时") }; try await Task.sleep(for: .milliseconds(20)) }
        let row = try XCTUnwrap(board.rows.first)
        XCTAssertEqual(row.ahead, 1)
        XCTAssertEqual(row.pending, 0)
        XCTAssertFalse(row.isTrackingSynchronized)
    }

    /// The push sheet starts on the upstream's remote and branch and lists that remote's branches; with no upstream a
    /// push targets the same-named branch and a review the remote's main branch.
    @MainActor
    func testPushSheetPicksRemoteAndBranch() async throws {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-Targets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: settings) }
        let demo = try await DemoRepository.create(remoteUpdates: true)
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(10)
        while model.busy || model.snapshot == nil { guard Date() < deadline else { return XCTFail("open") }; try await Task.sleep(nanoseconds: 20_000_000) }
        model.deliveryRemote = ""; model.deliveryBranch = ""

        await model.loadDeliveryTargets()
        XCTAssertEqual(model.deliveryRemote, "demo")
        XCTAssertEqual(model.deliveryBranch, "main")
        XCTAssertEqual(model.deliveryRemoteBranches, ["main"])

        // A branch with no upstream.
        _ = try await CommandRunner.git(["switch", "--quiet", "-c", "feature/x"], at: demo.root, environment: demo.environment)
        try await model.reload()
        model.deliveryBranch = ""; model.deliveryKind = .push
        await model.loadDeliveryTargets()
        XCTAssertEqual(model.deliveryBranch, "feature/x", "推送到同名分支")
        model.deliveryBranch = ""; model.deliveryKind = .gerrit
        await model.loadDeliveryTargets()
        XCTAssertEqual(model.deliveryBranch, "main", "评审默认给远端的主分支")
        // What the user typed is kept.
        model.deliveryBranch = "release"
        await model.loadDeliveryTargets()
        XCTAssertEqual(model.deliveryBranch, "release")
    }

    @MainActor
    func testGerritReviewLinksAreReadFromPushOutput() {
        let output = "remote: Processing changes: refs: 1, new: 1\nremote:\nremote:   https://gerrit.example/c/algo/hr/+/4521 修复 [NEW]\nremote:\n"
        XCTAssertEqual(FolmiModel.reviewLinks(output), ["https://gerrit.example/c/algo/hr/+/4521"])
    }
}

/// Reviews pushed from Folmi are checked locally after each fetch: a conflict with the target's new tip shows, a
/// clean merge does not, and a review whose commit reached the branch stops being watched.
final class ReviewWatchTests: XCTestCase {
    @MainActor
    func testGerritPushFromBranchWithoutUpstreamClearsPushPrompt() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        func git(_ arguments: [String]) async throws -> String {
            try await CommandRunner.git(arguments, at: demo.root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await git(["push", "--quiet", "demo", "HEAD:refs/heads/main"])
        _ = try await git(["switch", "--quiet", "-c", "feature/review"])
        _ = try await git(["add", "-A"])
        _ = try await git(["commit", "--quiet", "-m", "待评审的提交\n\nChange-Id: I0123456789abcdef0123456789abcdef01234567"])
        let head = try await git(["rev-parse", "HEAD"])

        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(10)
        while model.busy || model.snapshot == nil {
            guard Date() < deadline else { return XCTFail("打开项目超时") }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(model.snapshot?.upstream)
        XCTAssertEqual(model.unpushedCount, 1)

        let hosting = NSHostingView(rootView: DoneState(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = hosting; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(400))
        let before = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(before.contains("1个提交没有推送"), before)

        model.deliveryKind = .gerrit; model.deliveryRemote = "demo"; model.deliveryBranch = "main"
        model.showDelivery = true
        model.deliver()
        while model.showDelivery || model.busy {
            guard Date() < deadline else { return XCTFail(model.errorMessage ?? "提交评审超时") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pushed = try await git(["ls-remote", "demo", "refs/for/main"])
        XCTAssertEqual(pushed.split(separator: "\t").first.map(String.init), head)
        XCTAssertEqual(model.reviewWatches.first?.commit, head)
        XCTAssertNil(model.snapshot?.upstream)
        XCTAssertEqual(model.inReviewCount, 1)
        XCTAssertEqual(model.unpushedCount, 0)
        try await Task.sleep(for: .milliseconds(400))
        let after = try ScreenText.read(hosting).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(after.contains("1个提交在评审中"), after)
        XCTAssertFalse(after.contains("推送"), after)

        let board = ProjectBoard()
        board.refresh(projects: model.projects)
        while board.refreshing {
            guard Date() < deadline else { return XCTFail("项目总览刷新超时") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let row = try XCTUnwrap(board.rows.first)
        XCTAssertEqual(row.pending, 0)
        XCTAssertTrue(row.statusSummary.contains("评审中 1 个提交"))
    }

    @MainActor
    func testReviewWatchFindsConflictsLocally() async throws {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-ReviewWatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: settings) }
        let demo = try await DemoRepository.create(remoteUpdates: true)
        let parent = demo.root.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        func git(_ arguments: [String], at directory: URL? = nil) async throws -> String {
            try await CommandRunner.git(arguments, at: directory ?? demo.root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The review: the local work committed on top of what main had before the teammate's commit.
        _ = try await git(["add", "-A"])
        _ = try await git(["commit", "--quiet", "-m", "本地改动\n\nChange-Id: I0123456789abcdef0123456789abcdef01234567"])
        let review = try await git(["rev-parse", "HEAD"])

        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(10)
        while model.busy || model.snapshot == nil { guard Date() < deadline else { return XCTFail("open") }; try await Task.sleep(nanoseconds: 20_000_000) }
        let root = try XCTUnwrap(model.repositoryURL)
        await model.watchReview(commit: review, remote: "demo", branch: "main", root: root)
        XCTAssertEqual(model.reviewWatches.first?.changeID, "I0123456789abcdef0123456789abcdef01234567")

        // The teammate's commit (docs/team.md) does not touch the review's files: no notice.
        _ = try await git(["fetch", "--quiet", "demo"])
        await model.checkReviewWatches(root: root)
        XCTAssertNotNil(model.reviewWatches.first?.checkedBase)
        XCTAssertTrue(model.conflictingReviews.isEmpty)

        // Now main changes the same line of Greeting.swift.
        let teammate = parent.appendingPathComponent("teammate2", isDirectory: true)
        _ = try await git(["clone", "--quiet", "--branch", "main", parent.appendingPathComponent("demo-remote.git").path, teammate.path], at: parent)
        let greeting = teammate.appendingPathComponent("Sources/Greeting.swift")
        try (try String(contentsOf: greeting, encoding: .utf8)).replacingOccurrences(of: "Hello,", with: "Howdy,").write(to: greeting, atomically: true, encoding: .utf8)
        _ = try await git(["commit", "--quiet", "-am", "同事改了问候语"], at: teammate)
        _ = try await git(["push", "--quiet", "origin", "main"], at: teammate)
        _ = try await git(["fetch", "--quiet", "demo"])
        await model.checkReviewWatches(root: root)
        XCTAssertEqual(model.conflictingReviews.first?.conflicts, ["Sources/Greeting.swift"])

        // The review lands (its commit merged into main): no longer watched.
        _ = try await git(["pull", "--quiet", "--no-rebase", "-X", "ours", "--no-edit", demo.root.path, "main"], at: teammate)
        _ = try await git(["push", "--quiet", "origin", "main"], at: teammate)
        _ = try await git(["fetch", "--quiet", "demo"])
        await model.checkReviewWatches(root: root)
        XCTAssertTrue(model.reviewWatches.isEmpty)
    }

    /// Commits pushed to Gerrit for review are 评审中, not 待推送: the branch stays ahead until the review is merged.
    @MainActor
    func testCommitsUpForReviewAreNotUnpushed() async throws {
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-InReview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: settings) }
        let demo = try await DemoRepository.create(remoteUpdates: true)
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        func git(_ arguments: [String]) async throws -> String {
            try await CommandRunner.git(arguments, at: demo.root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await git(["add", "-A"])
        _ = try await git(["commit", "--quiet", "-m", "评审中的提交"])
        let reviewed = try await git(["rev-parse", "HEAD"])

        let model = FolmiModel(store: WorkspaceStore(url: settings.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        let deadline = Date().addingTimeInterval(10)
        func settle(_ condition: @escaping () -> Bool = { true }) async throws {
            while model.busy || model.snapshot == nil || !condition() {
                guard Date() < deadline else { throw FolmiFailure(message: "timeout") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        try await settle()
        let root = try XCTUnwrap(model.repositoryURL)
        XCTAssertEqual(model.unpushedCount, 1)

        // Pushed to refs/for/main: still ahead, but up for review.
        await model.watchReview(commit: reviewed, remote: "demo", branch: "main", root: root)
        try await settle { model.inReviewCount == 1 }
        XCTAssertEqual(model.unpushedCount, 0)
        XCTAssertEqual(FolmiModel.inReview(root: root, environment: demo.environment, watches: model.reviewWatches), 1)

        // A new commit on top is waiting for a push; the reviewed one is still in review.
        try "再改一处\n".write(to: demo.root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await git(["commit", "--quiet", "-am", "还没推的提交"])
        try await model.reload()
        try await settle { model.snapshot?.ahead == 2 && model.inReviewCount == 1 }
        XCTAssertEqual(model.unpushedCount, 1)

        // The reviewed commit was also published to another branch. It must not hide the remaining local commit.
        _ = try await git(["push", "--quiet", "demo", "\(reviewed):refs/heads/release"])
        model.refreshInBackground()
        try await settle { model.snapshot?.unpushed == 1 && model.inReviewCount == 0 }
        XCTAssertEqual(model.snapshot?.ahead, 2)
        XCTAssertEqual(model.unpushedCount, 1)

        // Amending the reviewed commit away: nothing on the branch is in review any more.
        _ = try await git(["reset", "--quiet", "--soft", "HEAD~2"])
        _ = try await git(["commit", "--quiet", "-m", "改写过的提交"])
        try await model.reload()
        try await settle { model.inReviewCount == 0 }
        XCTAssertEqual(model.unpushedCount, 1)
    }
}
