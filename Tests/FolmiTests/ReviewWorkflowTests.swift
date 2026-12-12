import XCTest
import FolmiCore
@testable import Folmi

@MainActor
final class ReviewWorkflowTests: XCTestCase {
    private struct Fixture {
        let demo: DemoRepository
        let repo: GitRepository
        var root: URL { demo.root }
        var parent: URL { root.deletingLastPathComponent() }
        init() async throws {
            demo = try await DemoRepository.create()
            repo = GitRepository(url: demo.root, environment: demo.environment)
        }
        func close() { try? FileManager.default.removeItem(at: parent) }
        @discardableResult func git(_ args: [String], at url: URL? = nil) async throws -> String {
            try await CommandRunner.git(args, at: url ?? root, environment: demo.environment).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func write(_ path: String, _ value: String, at url: URL? = nil) throws {
            try Data(value.utf8).write(to: (url ?? root).appendingPathComponent(path), options: .atomic)
        }
        @MainActor func open() async throws -> FolmiModel {
            let directory = parent.appendingPathComponent("settings")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let model = FolmiModel(store: WorkspaceStore(url: directory.appendingPathComponent("workspace.json")))
            model.open(root, environment: demo.environment, demo: true)
            try await ReviewWorkflowTests.wait { !model.busy && model.snapshot != nil }
            return model
        }
        func clean() async throws {
            try await git(["add", "-A"])
            try await git(["commit", "-m", "Prepare"])
        }
        func capture(_ accepted: Set<String> = []) async throws -> ReviewCapture {
            let snapshot = try await repo.load()
            return try await repo.reviewCapture(expectedFingerprint: snapshot.fingerprint, accepted: accepted)
        }
    }

    private static func wait(_ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(14)
        while !done() {
            if Date() > deadline { throw FolmiFailure(message: "等待模型操作超时") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testCheckpointDistinguishesAcceptedNewAndRevertedAndPreservesIndex() async throws {
        let f = try await Fixture(); defer { f.close() }
        try await f.clean()
        try f.write("README.md", "approved\n")
        try await f.git(["add", "README.md"])
        try f.write("draft.txt", "uncommitted private text\n")
        try f.write("removed.txt", "temporary\n")
        let previous = try await f.capture(["README.md"])
        try f.write("README.md", "approved\nextra\n")
        try f.write("draft.txt", "uncommitted private text\nmore\n")
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("removed.txt"))
        try f.write("fresh.txt", "nothing staged\n")
        let current = try await f.capture()
        let rows = try XCTUnwrap(current.checkpoint.changes(since: previous.checkpoint))
        XCTAssertEqual(rows.map(\.kind), [.revised, .updated, .added, .reverted])
        let detail = try await f.repo.reviewChangeDiff(rows[0], since: previous.checkpoint, cached: nil, current: current)
        XCTAssertTrue(detail.rawPatch.contains("+extra"))
        XCTAssertFalse(detail.rawPatch.contains("+approved"))
        let draft = try await f.repo.reviewChangeDiff(rows[1], since: previous.checkpoint, cached: previous, current: current)
        XCTAssertTrue(draft.rawPatch.contains("+more"))
        let removed = try await f.repo.reviewChangeDiff(rows[3], since: previous.checkpoint, cached: previous, current: current)
        XCTAssertTrue(removed.rawPatch.contains("-temporary"))
        let same = try await f.git(["show", ":README.md"])
        XCTAssertEqual(same, "approved")
        let redacted = try JSONEncoder().encode(previous.checkpoint)
        XCTAssertFalse(String(decoding: redacted, as: UTF8.self).contains("uncommitted private text"))
        let reloaded = try JSONDecoder().decode(ReviewCheckpoint.self, from: redacted)
        XCTAssertEqual(reloaded, previous.checkpoint)
        try f.write("fresh.txt", "changed outside\n")
        do {
            _ = try await f.repo.reviewCapture(expectedFingerprint: current.fingerprint, accepted: [])
            XCTFail("stale capture")
        } catch {}
    }

    func testCheckpointPersistsWithoutChangingAcceptanceOrCountingAnOrdinaryStageTwice() async throws {
        let f = try await Fixture(); defer { f.close() }
        try await f.clean()
        try f.write("new.txt", "something\n")
        let model = try await f.open()
        let capture = try await model.captureReview()
        try model.rememberReview(capture, root: XCTUnwrap(model.repositoryURL))
        try model.savePreferencesNow()
        let saved = try model.store.load()
        XCTAssertEqual(saved.projects.first?.reviewCheckpoint?.files.keys.sorted(), ["new.txt"])
        XCTAssertEqual(model.stagedCount, 0)
        try await f.git(["add", "new.txt"])
        let staged = try await f.capture()
        XCTAssertEqual(staged.checkpoint.changes(since: capture.checkpoint), [])
        try f.write("new.txt", "index only\n")
        try await f.git(["add", "new.txt"])
        try f.write("new.txt", "something\n")
        let altered = try await f.capture()
        XCTAssertEqual(altered.checkpoint.changes(since: staged.checkpoint)?.map(\.kind), [.index])
        try await f.git(["commit", "-m", "Changed"])
        let next = try await f.capture()
        XCTAssertNil(next.checkpoint.changes(since: staged.checkpoint))
    }

    func testDeliveryComparesAllSubmittedChangesAndSeparatesTargets() async throws {
        let f = try await Fixture(); defer { f.close() }
        try await f.clean()
        let base = try await f.git(["rev-parse", "HEAD"])
        let one = "I" + String(repeating: "1", count: 40), two = "I" + String(repeating: "2", count: 40)
        try f.write("one.txt", "first\n")
        try await f.git(["add", "one.txt"])
        try await f.git(["commit", "-m", "one\n\nChange-Id: \(one)"])
        try f.write("two.txt", "second\n")
        try await f.git(["add", "two.txt"])
        try await f.git(["commit", "-m", "two\n\nChange-Id: \(two)"])
        let sent = try await f.git(["rev-parse", "HEAD"])
        let model = try await f.open()
        let root = try XCTUnwrap(model.repositoryURL)
        await model.watchReview(commit: sent, remote: "demo", branch: "main", root: root, base: base)
        XCTAssertEqual(model.reviewWatches.compactMap(\.changeID), [two, one])
        await model.watchReview(commit: sent, remote: "demo", branch: "release", root: root)
        XCTAssertEqual(model.reviewWatches.count, 3)
        try f.write("two.txt", "second v2\n")
        try await f.git(["commit", "-am", "two amended\n\nChange-Id: \(two)", "--amend"])
        let head = try await f.git(["rev-parse", "HEAD"])
        let preview = try await f.repo.outgoingPreview(head: head, target: base)
        let range = DeliveryRange(root: root, remote: "demo", branch: "main", head: head, target: base)
        let pairs = ReviewPair.matches(preview: preview, range: range, watches: model.reviewWatches)
        XCTAssertEqual(pairs.count, 2)
        XCTAssertEqual(pairs.first?.previous.branch, "main")
        let delta = try await f.repo.reviewDelta(previous: sent, current: head)
        XCTAssertEqual(delta.files.map(\.path), ["two.txt"])
        XCTAssertTrue(delta.newMessage.contains("amended"))
        let diff = try await f.repo.reviewDeltaDiff(delta, file: XCTUnwrap(delta.files.first))
        XCTAssertTrue(diff.rawPatch.contains("+second v2"))
        await model.watchReview(commit: head, remote: "demo", branch: "main", root: root, base: base)
        XCTAssertEqual(model.reviewWatches.count, 3)
        XCTAssertEqual(model.reviewWatches.first?.commit, head)
    }

    func testReviewDeltaExcludesNewUpstreamFileAfterRebase() async throws {
        let f = try await Fixture(); defer { f.close() }
        try await f.clean()
        try await f.git(["switch", "-c", "topic"])
        try f.write("feature.txt", "old\n")
        try await f.git(["add", "feature.txt"])
        try await f.git(["commit", "-m", "Feature"])
        let older = try await f.git(["rev-parse", "HEAD"])
        try await f.git(["switch", "main"])
        try f.write("team.txt", "upstream\n")
        try await f.git(["add", "team.txt"])
        try await f.git(["commit", "-m", "Upstream"])
        try await f.git(["switch", "topic"])
        try await f.git(["rebase", "main"])
        try f.write("feature.txt", "new\n")
        try await f.git(["commit", "-a", "--amend", "--no-edit"])
        let current = try await f.repo.load()
        let result = try await f.repo.reviewDelta(previous: older, current: XCTUnwrap(current.head))
        XCTAssertNotNil(result.notice)
        if result.notice?.contains("无法自动排除") == true {
            XCTAssertTrue(result.files.contains { $0.path == "team.txt" })
        } else {
            XCTAssertEqual(result.files.map(\.path), ["feature.txt"])
        }
        let after = try await f.repo.load()
        XCTAssertEqual(current.fingerprint, after.fingerprint)
    }

    func testCleanupRefusesUnmergedAndIgnoredThenRecreatesCheckout() async throws {
        let f = try await Fixture(); defer { f.close() }
        try await f.clean()
        let folder = f.parent.appendingPathComponent("parallel work")
        try await f.git(["worktree", "add", "-b", "task-one", folder.path])
        try f.write("one.txt", "incoming\n", at: folder)
        try f.write(".gitignore", "ignored.txt\n", at: folder)
        try await f.git(["add", "-A"], at: folder)
        try await f.git(["commit", "-m", "Side work"], at: folder)
        let before = try await f.repo.load()
        let trees = try await f.repo.worktrees()
        let statuses = await f.repo.worktreeStatuses(trees)
        let status = try XCTUnwrap(statuses.first { $0.info.branch == "task-one" })
        do {
            try await f.repo.removeWorktree(status, mergedInto: before.head, expectedFingerprint: before.fingerprint)
            XCTFail("not merged")
        } catch {}
        let plan = try await f.repo.mergePlan("task-one")
        _ = try await f.repo.merge(plan)
        let merged = try await f.repo.load()
        try f.write("ignored.txt", "private\n", at: folder)
        let blocked = await f.repo.checkoutCleanupBlocker(status.info)
        XCTAssertTrue(blocked?.contains("忽略") == true)
        do { try await f.repo.removeWorktree(status); XCTFail("ignored") } catch {}
        try FileManager.default.removeItem(at: folder.appendingPathComponent("ignored.txt"))
        let undo = try await f.repo.removeWorktree(status, mergedInto: merged.head, expectedFingerprint: merged.fingerprint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let redo = try await f.repo.undo(undo)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("one.txt")), "incoming\n")
        let branch = try await f.git(["branch", "--show-current"], at: folder)
        XCTAssertEqual(branch, "task-one")
        try f.write("new.txt", "other\n", at: folder)
        do { _ = try await f.repo.undo(redo); XCTFail("new file after undo") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("new.txt").path))
    }

    func testGroupingIncludesRelatedTestsAndOnlyStagesConfirmedGroup() async throws {
        let f = try await Fixture(); defer { f.close() }
        try await f.clean()
        for path in ["src/auth/Login.swift", "tests/LoginTests.swift", "src/pay/Charge.swift", "config.json"] {
            try FileManager.default.createDirectory(at: f.root.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try f.write(path, path + "\n")
        }
        let model = try await f.open()
        let snapshot = try XCTUnwrap(model.snapshot)
        let turn = AIBatch(id: "a", session: "one", prompt: "改登录", started: Date(), paths: ["src/auth/Login.swift", "config.json"])
        let second = AIBatch(id: "b", session: "two", prompt: "改配置", started: Date(), paths: ["config.json"])
        let suggested = CommitGrouping(files: snapshot.files, batches: [turn, second])
        XCTAssertEqual(suggested.groups.first { $0.name.contains("多轮") }?.paths, ["config.json"])
        XCTAssertTrue(suggested.groups.contains { $0.name.contains("改登录") })
        XCTAssertEqual(suggested.groups.flatMap(\.paths).count, 4)
        var plan = CommitGrouping(files: snapshot.files, batches: [])
        let auth = try XCTUnwrap(plan.groups.first { $0.name == "auth" })
        XCTAssertEqual(Set(auth.paths), ["src/auth/Login.swift", "tests/LoginTests.swift"])
        let pay = try XCTUnwrap(plan.groups.first { $0.name == "pay" })
        plan.move(["config.json"], to: pay.id)
        let restored = CommitGrouping(files: snapshot.files, batches: [], previous: plan)
        XCTAssertEqual(restored.groups.count, 2)
        XCTAssertEqual(model.stagedCount, 0)
        var ready = false
        model.acceptGroup(auth, snapshot: snapshot) { ready = true }
        try await Self.wait { !model.busy && ready }
        XCTAssertTrue(model.showCommitComposer)
        XCTAssertEqual(model.snapshot?.head, snapshot.head)
        XCTAssertEqual(Set(model.files(in: .staged).map(\.path)), Set(auth.paths))
        XCTAssertEqual(Set(model.files(in: .working).map(\.path)), ["config.json", "src/pay/Charge.swift"])
        XCTAssertNotNil(model.groupingBlocker(try XCTUnwrap(model.snapshot)))
        model.undoGitOperation()
        try await Self.wait { !model.busy }
        XCTAssertEqual(model.stagedCount, 0)
        let pinned = try XCTUnwrap(model.snapshot)
        try f.write("src/auth/Login.swift", "modified after preview")
        try await model.reload()
        XCTAssertNotNil(model.groupingBlocker(pinned))
        model.acceptGroup(auth, snapshot: pinned) { XCTFail("must not reuse the old preview") }
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.stagedCount, 0)
    }

    func testBoardCountsConflictsAndRoutesIntoSelectedProject() async throws {
        var row = ProjectBoard.Row(path: "path", name: "test")
        ProjectBoard.parseStatus("# branch.head topic\0# branch.ab +2 -1\0u UU N... file\02 R. N... new\0u old\0", into: &row)
        XCTAssertEqual(row.changes, 2)
        XCTAssertEqual(row.conflicts, 1)
        XCTAssertEqual(row.gitStatus, "有冲突")
        ProjectBoard.parseStatus("# branch.ab +2 -1\0", into: &row)
        XCTAssertEqual(row.conflicts, 0)
        XCTAssertEqual(row.gitStatus, "已分叉")
        let f = try await Fixture(); defer { f.close() }
        let model = try await f.open()
        let project = ProjectBoard.Row(path: try XCTUnwrap(model.repositoryURL).path, name: "demo")
        model.openGitRow(project, at: .changes)
        XCTAssertEqual(model.content, .allChanges)
        model.openGitRow(project, at: .history)
        XCTAssertEqual(model.content, .history)
    }
}
