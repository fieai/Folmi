import AppKit
import SwiftUI
import XCTest
import FolmiCore
@testable import Folmi

final class HistoryTests: XCTestCase {
    private var cleanupURLs: [URL] = []
    override func tearDownWithError() throws {
        for url in cleanupURLs.reversed() { try? FileManager.default.removeItem(at: url) }
        cleanupURLs = []
    }

    private func node(_ id: String, _ parents: [String]) -> CommitNode {
        CommitNode(id: id, parents: parents, shortID: id, author: "a", email: "e", date: Date(), refs: [], subject: id)
    }

    func testNarrowHistoryRowsCutTheGraphAndDropColumnsInsteadOfOverflowing() {
        let wide = HistoryRowLayout(width: 1200, lanes: 8)
        XCTAssertEqual(wide.lanes, 8)
        XCTAssertTrue(wide.showsAuthor && wide.showsID)
        let medium = HistoryRowLayout(width: 700, lanes: 16)
        XCTAssertLessThanOrEqual(HistoryGraphMetrics.width(lanes: medium.lanes), 700 * 0.25 + 1, "the graph keeps about a quarter")
        XCTAssertTrue(medium.showsAuthor)
        let narrow = HistoryRowLayout(width: 420, lanes: 16)
        XCTAssertFalse(narrow.showsAuthor, "the author goes first")
        XCTAssertTrue(narrow.showsID)
        let tiny = HistoryRowLayout(width: 260, lanes: 16)
        XCTAssertFalse(tiny.showsID)
        XCTAssertEqual(tiny.lanes, 3, "the graph never drops below three lanes")
        XCTAssertFalse(HistoryRowLayout(width: 500, lanes: 16).showsAuthor)
        let filtering = HistoryRowLayout(width: 500, lanes: 0)
        XCTAssertEqual(filtering.lanes, 0)
        XCTAssertTrue(filtering.showsAuthor, "without a graph the text has the whole row")
    }

    func testStraightHistoryStaysInOneLane() {
        let rows = CommitGraph.layout([node("c", ["b"]), node("b", ["a"]), node("a", [])])
        XCTAssertEqual(rows.map(\.lane), [0, 0, 0])
        XCTAssertEqual(rows[0].lines.map(\.half), [.lower], "a tip has no line from above")
        XCTAssertEqual(rows[1].lines.map(\.half), [.upper, .lower])
        XCTAssertEqual(rows[2].lines.map(\.half), [.upper], "the root has no line below")
        XCTAssertEqual(rows.map(\.width), [1, 1, 1])
    }

    func testMergeOpensASecondLaneThatJoinsAtTheForkPoint() {
        // m merges f2 into b1; both branches start at base.
        let rows = CommitGraph.layout([node("m", ["b1", "f2"]), node("f2", ["f1"]), node("f1", ["base"]),
                                       node("b1", ["base"]), node("base", [])])
        XCTAssertEqual(rows.map(\.lane), [0, 1, 1, 0, 0])
        XCTAssertTrue(rows[0].lines.contains(.init(from: 0, to: 1, color: rows[1].color, half: .lower)), "merge line to the side lane")
        XCTAssertTrue(rows[1].lines.contains { $0.half == .full && $0.from == 0 }, "main lane passes beside the branch")
        XCTAssertTrue(rows[3].lines.contains { $0.half == .full && $0.from == 1 }, "branch lane passes beside main")
        XCTAssertEqual(Set(rows[4].lines.filter { $0.half == .upper }.map(\.from)), [0, 1], "both lanes meet at the fork point")
        XCTAssertEqual(rows.map(\.width), [2, 2, 2, 2, 2])
        XCTAssertNotEqual(rows[0].color, rows[1].color)
    }

    func testGraphPagesPreserveTheSameLanesAndColors() {
        let commits = [node("m", ["b", "c"]), node("c", ["a"]), node("b", ["a"]), node("a", [])]
        var layout = CommitGraph.Layout()
        let first = layout.append(Array(commits.prefix(2)))
        let second = layout.append(Array(commits.dropFirst(2)))
        XCTAssertEqual(first + second, CommitGraph.layout(commits))
    }

    func testFreedLaneIsReusedByTheNextTip() {
        // Two unrelated tips: the second starts after the first branch ended, so it reuses lane 0.
        let rows = CommitGraph.layout([node("x", []), node("y", [])])
        XCTAssertEqual(rows.map(\.lane), [0, 0])
    }

    @MainActor
    func testDemoHistoryShowsBranchesTagsMergeAndCommitDiffs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-History-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        cleanupURLs.append(directory)
        let demo = try await DemoRepository.create()
        cleanupURLs.append(demo.root.deletingLastPathComponent())

        let repository = GitRepository(url: demo.root, environment: demo.environment)
        let history = try await repository.history()
        XCTAssertEqual(Set(history.map(\.subject)), ["合并 feature/guide", "添加更新记录", "补充快捷键说明", "添加使用说明", "建立演示基线"])
        func commit(_ subject: String) throws -> CommitNode { try XCTUnwrap(history.first { $0.subject == subject }) }
        let merge = history[0], tip = try commit("补充快捷键说明"), base = try commit("建立演示基线"), mainSide = try commit("添加更新记录")
        XCTAssertEqual(merge.subject, "合并 feature/guide")
        XCTAssertEqual(history.last?.id, base.id, "parents come after children")
        XCTAssertTrue(merge.isMerge)
        XCTAssertTrue(merge.refs.contains("HEAD -> main"), "\(merge.refs)")
        XCTAssertTrue(tip.refs.contains("feature/guide"))
        XCTAssertTrue(base.refs.contains("tag: v0.1"))
        XCTAssertEqual(CommitGraph.layout(history).map(\.width).max(), 2)

        let mergeDetail = try await repository.commitDetail(merge.id)
        XCTAssertEqual(mergeDetail.files.map(\.path), ["docs/usage.md"], "compared with the first parent")
        XCTAssertEqual(mergeDetail.message, "合并 feature/guide")
        let root = try await repository.commitDetail(base.id)
        XCTAssertEqual(Set(root.files.map(\.path)), ["README.md", "Sources/Greeting.swift"])
        XCTAssertEqual(Set(root.files.map(\.status)), ["A"])
        let diff = try await repository.commitDiff(tip.id, file: CommitFileChange(path: "docs/usage.md", status: "M"))
        XCTAssertFalse(diff.isPartialSupported)
        XCTAssertTrue(diff.hunks.flatMap(\.lines).contains { $0.kind == .addition && $0.text.contains("切换面板") })
        do {
            _ = try await repository.commitDetail("--help")
            XCTFail("non-hex ids are refused")
        } catch {}

        let model = FolmiModel(store: WorkspaceStore(url: directory.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        model.showContent(.history)
        try await eventually { model.commitFileDiff != nil }
        XCTAssertEqual(model.content, .history)
        XCTAssertEqual(model.selectedCommitID, merge.id, "starts at HEAD")
        XCTAssertEqual(model.selectedCommitFile, "docs/usage.md")
        model.moveCommitSelection(by: history.firstIndex { $0.id == mainSide.id }!)
        try await eventually { model.commitDetail?.id == mainSide.id && model.commitFileDiff?.file.path == "docs/changes.md" }
    }

    @MainActor
    func testCommandClickOnGraphMarksBothCommits() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        cleanupURLs.append(parent)
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("settings.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        model.setBranchListHidden(true)
        model.showContent(.history)
        try await eventually { !model.historyLoading && model.commitFileDiff != nil }
        let head = try XCTUnwrap(model.selectedCommitID)
        let second = try XCTUnwrap(model.history.dropFirst().first?.id)
        let host = NSHostingView(rootView: HistoryView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 740), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(350))

        // The second graph row below the header, search field and comparison bar.
        let point = NSPoint(x: 490, y: host.bounds.height - 91 - HistoryGraphMetrics.rowHeight * 1.5)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try event(.leftMouseDown), atStart: false)
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        while let mouse = NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseUp], until: Date(), inMode: .default, dequeue: true) {
            if mouse.windowNumber == window.windowNumber { NSApp.sendEvent(mouse) }
        }
        try await eventually { model.compareBaseID != nil }
        XCTAssertEqual(model.selectedCommitID, head)
        XCTAssertEqual(model.compareBaseID, second)
    }

    @MainActor
    func testPatchImportProtectsEditorDraftAndCanBeUndoneWithoutTouchingStagedFiles() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        cleanupURLs.append(parent)
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("settings.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        let repository = try XCTUnwrap(model.repository)
        let snapshot = try XCTUnwrap(model.snapshot)
        let workspace = try XCTUnwrap(model.editorWorkspace)
        let path = "docs/changes.md"
        let file = demo.root.appendingPathComponent(path)
        let before = try String(contentsOf: file, encoding: .utf8)
        let patch = "--- a/\(path)\n+++ b/\(path)\n@@ -1,3 +1,4 @@\n # 更新记录\n \n - 0.1 演示基线\n+- 导入的改动\n"
        let plan = try await repository.previewPatch(.imported(Data(patch.utf8)), expectedFingerprint: snapshot.fingerprint)
        XCTAssertNil(plan.blocker)
        try workspace.open(path: path, asText: true)
        workspace.updateText(id: path, text: "没保存的草稿")
        model.applyHistoryPatch(plan, title: "导入补丁", repository: repository)
        try await eventually { !model.busy }
        XCTAssertTrue(model.errorMessage?.contains("保存") == true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)
        XCTAssertNil(model.undoLabel)
        try workspace.close(id: path, discard: true)
        model.applyHistoryPatch(plan, title: "导入补丁", repository: repository)
        try await eventually { !model.busy }
        XCTAssertEqual(model.undoLabel, "导入补丁")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before + "- 导入的改动\n")
        XCTAssertEqual(model.snapshot?.files.filter(\.hasStaged), snapshot.files.filter(\.hasStaged))
        model.undoGitOperation()
        try await eventually { !model.busy }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)
        XCTAssertEqual(model.snapshot?.files.filter(\.hasStaged), snapshot.files.filter(\.hasStaged))
    }

    @MainActor
    func testGraphCommandSelectionAndLocalComparisonsFollowTheSelectedCommit() async throws {
        let demo = try await DemoRepository.create()
        let parent = demo.root.deletingLastPathComponent()
        cleanupURLs.append(parent)
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("settings.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        model.showContent(.history)
        try await eventually { !model.historyLoading && model.commitFileDiff != nil }
        let head = try XCTUnwrap(model.snapshot?.head)
        let first = try XCTUnwrap(model.history.last?.id)
        let fingerprint = model.snapshot?.fingerprint

        await model.selectHistoryRow(first, extending: true)
        XCTAssertEqual(model.compareBaseID, first)
        XCTAssertEqual(model.selectedCommitID, head)
        XCTAssertEqual(model.commitDetail?.files.map(\.status), ["A", "A"])
        await model.compareHistory(base: head, selected: first)
        XCTAssertEqual(model.commitDetail?.files.map(\.status), ["D", "D"])
        await model.selectHistoryRow(head, extending: true)
        XCTAssertNil(model.compareBaseID)
        XCTAssertEqual(model.selectedCommitID, first)
        await model.selectHistoryRow(head, extending: true)
        XCTAssertEqual(model.compareBaseID, first)
        XCTAssertEqual(model.selectedCommitID, head)

        await model.compareHistoryWithLocal(.staged)
        XCTAssertNil(model.compareBaseID)
        XCTAssertEqual(model.commitDetail?.files.map(\.path), ["README.md"])
        XCTAssertTrue(model.commitFileDiff?.rawPatch.contains("这一行已经暂存") == true)
        XCTAssertFalse(model.commitFileDiff?.rawPatch.contains("仍在工作区") == true)
        await model.compareHistoryWithLocal(.working)
        XCTAssertEqual(model.commitFileDiff?.file.path, "README.md")
        XCTAssertTrue(model.commitFileDiff?.rawPatch.contains("仍在工作区") == true)
        XCTAssertTrue(model.cachedCommitPaths(head).isEmpty)
        let detail = try XCTUnwrap(model.commitDetail)
        let scope = HistoryDiffScope(commit: head, base: nil, local: detail.localComparison)
        let note = try XCTUnwrap(detail.files.first { $0.path == "Notes.txt" })
        let diff = try await scope.diff(note, in: XCTUnwrap(model.repository))
        XCTAssertTrue(diff.rawPatch.contains("尚未跟踪的笔记"))
        XCTAssertEqual(model.snapshot?.fingerprint, fingerprint)

        await model.selectHistoryRow(first, extending: false)
        XCTAssertEqual(model.commitDetail?.localComparison?.area, .working)
        XCTAssertTrue(model.commitDetail?.files.contains { $0.path == "docs/changes.md" } == true)
        try "new saved version\n".write(to: demo.root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        model.refreshInBackground(worktreeOnly: true)
        try await eventually { model.commitFileDiff?.rawPatch.contains("+new saved version") == true }
        XCTAssertNotEqual(model.commitDetail?.localComparison?.fingerprint, fingerprint)
        await model.compareHistoryWithLocal(.working)
        XCTAssertNil(model.historyLocalArea)
        XCTAssertEqual(model.commitDetail?.message, "建立演示基线")
    }

    @MainActor
    func testJournalUsesTheTrackedBranchAndOpensTheExactCommitWithoutChangingFiles() async throws {
        let demo = try await DemoRepository.create(remoteUpdates: true)
        let parent = demo.root.deletingLastPathComponent()
        cleanupURLs.append(parent)
        func git(_ args: [String]) async throws -> String {
            try await CommandRunner.git(args, at: demo.root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let repository = GitRepository(url: demo.root, environment: demo.environment)
        let synced = try await repository.load()
        XCTAssertNil(UpstreamRange(synced))
        _ = try await git(["fetch", "demo"])
        _ = try await git(["commit", "-qm", "更新说明"])
        _ = try await git(["add", "Notes.txt"])
        _ = try await git(["commit", "-qm", "加入笔记"])
        _ = try await git(["commit", "-qam", "调整问候语"])
        // Already on a different remote branch. All three are still missing from demo/main.
        _ = try await git(["update-ref", "refs/remotes/demo/backup", "HEAD"])
        let before = try await git(["status", "--short", "--branch"])
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("settings.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        let snapshot = try XCTUnwrap(model.snapshot)
        let range = try XCTUnwrap(UpstreamRange(snapshot))
        XCTAssertEqual(snapshot.unpushed, 0)
        XCTAssertEqual(range.ahead, 3)
        XCTAssertEqual(range.behind, 1)
        let incoming = try await range.commits(.upstream, in: repository)
        let outgoing = try await range.commits(.local, in: repository)
        XCTAssertEqual(incoming.map(\.subject), ["添加团队约定"])
        XCTAssertEqual(outgoing.map(\.subject), ["调整问候语", "加入笔记"])
        model.historyPath = "README.md"
        model.historySearch = "无匹配"
        model.historyLocalArea = .working
        model.showTransferHistory(.local, commit: try XCTUnwrap(outgoing.last?.id))
        try await eventually { !model.historyLoading && model.commitFileDiff?.file.path == "Notes.txt" }
        XCTAssertEqual(model.content, .history)
        XCTAssertEqual(model.historyComparison?.side, .local)
        XCTAssertNil(model.historyPath)
        XCTAssertNil(model.historySearch)
        XCTAssertNil(model.historyLocalArea)
        XCTAssertEqual(model.history.count, 3)
        model.showTransferHistory(.local, commit: range.head)
        try await eventually { !model.historyLoading && model.commitDetail?.id == range.head }
        model.showTransferHistory(.upstream, commit: range.remoteHead)
        try await eventually { !model.historyLoading && model.commitFileDiff?.file.path == "docs/team.md" }
        XCTAssertEqual(model.historyComparison?.side, .upstream)
        XCTAssertEqual(model.history.map(\.id), [range.remoteHead])
        let after = try await git(["status", "--short", "--branch"])
        XCTAssertEqual(before, after)
    }

    func testRefLabelsMergeASyncedUpstreamAndKnowLocalBranchesWithSlashes() {
        let overview = BranchOverview(refs: [
            .init(ref: "refs/heads/main", kind: .local, branch: "main", commit: "a", upstream: "refs/remotes/origin/main", ahead: 0, behind: 0),
            .init(ref: "refs/heads/codex/fix", kind: .local, branch: "codex/fix", commit: "a", upstream: "refs/remotes/origin/codex/fix", ahead: 2, behind: 1),
            .init(ref: "refs/heads/draft", kind: .local, branch: "draft", commit: "a"),
            .init(ref: "refs/remotes/origin/main", kind: .remote, remote: "origin", branch: "main", commit: "a"),
            .init(ref: "refs/remotes/origin/codex/fix", kind: .remote, remote: "origin", branch: "codex/fix", commit: "b"),
            .init(ref: "refs/remotes/origin/other", kind: .remote, remote: "origin", branch: "other", commit: "a"),
            .init(ref: "refs/tags/v1", kind: .tag, branch: "v1", commit: "a")
        ], current: "refs/heads/main", focus: [])
        let labels = HistoryRefLabel.labels(["tag: v1", "origin/other", "origin/main", "origin/HEAD", "HEAD -> main", "codex/fix", "draft"], overview: overview)
        XCTAssertEqual(labels.map(\.text), ["main", "codex/fix", "draft", "origin/other", "v1"],
                       "current first; origin/main folds into main; origin/HEAD is left out")
        XCTAssertEqual(labels[0].syncedRemote, "origin")
        XCTAssertTrue(labels[0].isCurrent)
        XCTAssertEqual(labels[1].kind, .local, "a local branch with a slash is not a remote branch")
        XCTAssertEqual([labels[1].ahead, labels[1].behind], [2, 1])
        XCTAssertNil(labels[1].syncedRemote)
        XCTAssertEqual(labels[2].help, "本地分支 draft，还没有推送到远端")
        XCTAssertEqual(labels[3].kind, .remote)
        XCTAssertEqual(labels[4].kind, .tag)
    }

    @MainActor
    func testComparingANonCurrentBranchUsesItsUpstreamAndPagesIntoFileDiffs() async throws {
        let demo = try await DemoRepository.create(remoteUpdates: true)
        let parent = demo.root.deletingLastPathComponent()
        cleanupURLs.append(parent)
        func git(_ args: [String]) async throws -> String {
            try await CommandRunner.git(args, at: demo.root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await git(["fetch", "demo"])
        let releaseCommit = try await git(["commit-tree", "main^{tree}", "-p", "feature/guide", "-m", "仅在发布分支"])
        _ = try await git(["branch", "review/release", releaseCommit])
        _ = try await git(["branch", "--set-upstream-to=demo/main", "review/release"])
        let before = try await git(["status", "--short", "--branch"])
        let model = FolmiModel(store: WorkspaceStore(url: parent.appendingPathComponent("settings.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        model.showContent(.history)
        try await eventually { model.commitFileDiff != nil }
        let originalScope = model.historyScope
        let ref = "refs/heads/review/release"
        XCTAssertEqual(model.branchOverview.ref(ref)?.upstream, "refs/remotes/demo/main")
        XCTAssertEqual(model.branchOverview.ref(ref)?.ahead, 1)
        XCTAssertEqual(model.branchOverview.ref(ref)?.behind, 3)

        model.setHistoryComparison(.init(localRef: ref, side: .upstream))
        model.historyRequestedLimit = 1
        try await eventually { !model.historyLoading && model.commitFileDiff?.file.path == "docs/team.md" }
        XCTAssertEqual(model.history.map(\.subject), ["添加团队约定"])
        XCTAssertTrue(model.historyHasMore)
        await model.loadMoreHistory()
        XCTAssertEqual(Set(model.history.map(\.subject)), ["添加团队约定", "合并 feature/guide", "添加更新记录"])
        XCTAssertFalse(model.historyHasMore)
        let changes = try XCTUnwrap(model.history.first { $0.subject == "添加更新记录" })
        await model.selectCommit(changes.id, debounce: false)
        XCTAssertEqual(model.commitFileDiff?.file.path, "docs/changes.md")

        model.setHistoryComparison(.init(localRef: ref, side: .local))
        try await eventually { !model.historyLoading && model.commitDetail?.id == releaseCommit }
        XCTAssertEqual(model.history.map(\.subject), ["仅在发布分支"])
        XCTAssertEqual(model.commitFileDiff?.file.path, "docs/changes.md")
        model.setHistoryComparison(nil)
        try await eventually { !model.historyLoading && model.history.contains { $0.subject == "建立演示基线" } }
        XCTAssertEqual(model.historyScope, originalScope)
        XCTAssertEqual(model.snapshot?.branch, "main")
        let after = try await git(["status", "--short", "--branch"])
        XCTAssertEqual(after, before)

        model.setHistoryComparison(.init(localRef: ref, side: .local))
        model.showFileHistory("docs/changes.md")
        XCTAssertNil(model.historyComparison)
        model.clearFileHistory()
        try await eventually { !model.historyLoading && model.history.contains { $0.subject == "建立演示基线" } }
    }

    @MainActor
    func testHistoryKeepsRemoteUpdateEntryAfterItsLastBranchIsPruned() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-History-\(UUID().uuidString)")
        cleanupURLs.append(directory)
        let model = FolmiModel(store: WorkspaceStore(url: directory.appendingPathComponent("settings.json")))
        model.remoteFetchChanges = [.init(remote: "archive", name: "release/old", kind: .deleted)]
        let host = NSHostingView(rootView: HistoryBranchList(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(350))
        let text = try ScreenText.read(host).replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(text.contains("archive") && text.contains("1个更新"), text)
        model.remoteFetchChanges = []
        try await Task.sleep(for: .milliseconds(200))
        let cleared = try ScreenText.read(host)
        XCTAssertFalse(cleared.contains("archive"), cleared)
    }

    @MainActor
    func testBranchListPicksBranchesAndRevealsTheirCommits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Folmi-Branches-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        cleanupURLs.append(directory)
        let demo = try await DemoRepository.create(remoteUpdates: true)
        cleanupURLs.append(demo.root.deletingLastPathComponent())
        let model = FolmiModel(store: WorkspaceStore(url: directory.appendingPathComponent("workspace.json")))
        model.open(demo.root, environment: demo.environment, demo: true)
        try await eventually { !model.busy && model.snapshot != nil }
        model.showContent(.history)
        try await eventually { !model.branchOverview.refs.isEmpty && !model.history.isEmpty && !model.historyLoading }
        XCTAssertEqual(model.historyMode, .focus)
        XCTAssertEqual(model.branchOverview.current, "refs/heads/main")
        XCTAssertEqual(model.branchOverview.focus.first, "refs/heads/main")
        XCTAssertTrue(model.branchOverview.focus.contains("refs/remotes/demo/main"), "\(model.branchOverview.focus)")

        model.toggleHistoryRef("refs/heads/main")
        XCTAssertEqual(model.historyMode, .custom)
        XCTAssertFalse(model.shownHistoryRefs.contains("refs/heads/main"))
        XCTAssertEqual(model.savedProject(model.repositoryURL!.path)?.historyMode, "custom")
        XCTAssertFalse(model.savedProject(model.repositoryURL!.path)?.historyRefs.contains("refs/heads/main") ?? true)

        let tag = try XCTUnwrap(model.branchOverview.ref("refs/tags/v0.1"))
        model.showOnlyHistoryRef("refs/heads/feature/guide")
        model.revealHistoryRef(tag.ref)
        try await eventually { model.selectedCommitID == tag.commit && !model.historyLoading }
        XCTAssertEqual(model.shownHistoryRefs, ["refs/heads/feature/guide", "refs/tags/v0.1"], "revealing a hidden ref adds it")

        model.setHistoryMode(.all)
        XCTAssertEqual(model.savedProject(model.repositoryURL!.path)?.historyMode, "all")
        model.setHistoryMode(.custom)
        XCTAssertEqual(model.shownHistoryRefs, ["refs/heads/feature/guide", "refs/tags/v0.1"], "自选 comes back as it was")
    }

    @MainActor
    private func eventually(timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { XCTFail("等待超时"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
