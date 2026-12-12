import XCTest
@testable import FolmiCore

/// A bare remote, the clone under test (`repo`) and a second clone (`other`) that pushes commits to pull.
private final class SyncFixture {
    let base: URL
    let remote: URL
    let directory: URL
    let otherDirectory: URL
    let environment: [String: String]
    let repo: GitRepository
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-test-" + UUID().uuidString, isDirectory: true)
        remote = base.appendingPathComponent("remote.git"); directory = base.appendingPathComponent("repo")
        otherDirectory = base.appendingPathComponent("other")
        let home = base.appendingPathComponent("isolated-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        environment = ["HOME": home.path, "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
                       "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"]
        repo = GitRepository(url: directory, environment: environment)
        try run(base, ["init", "--bare", "--template=", "--initial-branch=main", remote.path])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try git(["init", "--template=", "--initial-branch=main"])
        configure(directory)
        try write("sample.txt", "one\ntwo\nthree\n"); try git(["add", "."]); try git(["commit", "-m", "Initial"])
        try git(["remote", "add", "origin", remote.path]); try git(["push", "-u", "origin", "main"])
        try run(base, ["clone", "--template=", remote.path, otherDirectory.path])
        configure(otherDirectory)
    }
    deinit { try? FileManager.default.removeItem(at: base) }
    private func configure(_ dir: URL) {
        for pair in [["user.name", "Folmi Test"], ["user.email", "folmi@example.invalid"], ["core.hooksPath", "/dev/null"], ["commit.gpgsign", "false"]] {
            _ = try? run(dir, ["config"] + pair)
        }
    }
    @discardableResult func run(_ dir: URL, _ args: [String]) throws -> String { try GitProcess(directory: dir, environment: environment).run(args).text }
    @discardableResult func git(_ args: [String]) throws -> String { try run(directory, args) }
    @discardableResult func other(_ args: [String]) throws -> String { try run(otherDirectory, args) }
    func write(_ path: String, _ text: String, in dir: URL? = nil) throws {
        try Data(text.utf8).write(to: (dir ?? directory).appendingPathComponent(path))
    }
    func read(_ path: String) throws -> String { try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8) }
    func head() throws -> String { try git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The other clone commits `text` to `path` and pushes.
    func remoteCommit(_ path: String, _ text: String, _ message: String) throws {
        try write(path, text, in: otherDirectory); try other(["add", "."]); try other(["commit", "-m", message]); try other(["push", "origin", "main"])
    }
    func fetch() throws { XCTAssertTrue(try GitRepository.fetch(root: directory, environment: environment)) }
}

final class SyncTests: XCTestCase {
    func testIncomingPreviewIncludesBothNamesAndUntrackedOverlapsWithoutTouchingLocalFiles() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("sample.txt", "from remote", "更新内容")
        try f.remoteCommit("notes.md", "remote", "新增说明")
        try f.fetch()
        try f.git(["mv", "sample.txt", "renamed.txt"])
        try f.write("notes.md", "local")
        let before = try await f.repo.load()
        let plan = try await f.repo.pullPlan()
        let preview = try XCTUnwrap(plan.preview)
        XCTAssertEqual(preview.commits.map(\.subject), ["新增说明", "更新内容"])
        XCTAssertEqual(preview.workingOverlaps, ["sample.txt", "notes.md"])
        XCTAssertEqual(preview.localFileCount, 2)
        XCTAssertTrue(preview.mergeConflicts.isEmpty)
        XCTAssertNotNil(plan.blocked(.fastForward))
        let after = try await f.repo.load()
        XCTAssertEqual(before.fingerprint, after.fingerprint)
        XCTAssertEqual(try f.read("notes.md"), "local")
    }

    func testDivergedPreviewsUseCommonAncestorAndSeparateConflictsFromSamePath() async throws {
        let f = try SyncFixture()
        let initial = try f.head()
        try f.remoteCommit("sample.txt", "REMOTE\ntwo\nthree\n", "Remote")
        try f.remoteCommit("both.txt", "remote", "Overlap")
        try f.write("sample.txt", "one\ntwo\nLOCAL\n")
        try f.write("both.txt", "local")
        try f.write("only-here.txt", "local")
        try f.git(["add", "."]); try f.git(["commit", "-m", "Local"])
        try f.fetch()
        let plan = try await f.repo.pullPlan()
        let preview = try XCTUnwrap(plan.preview)
        XCTAssertEqual(preview.base, initial)
        XCTAssertEqual(preview.committedOverlaps, ["sample.txt", "both.txt"])
        XCTAssertEqual(preview.mergeConflicts, ["both.txt"])
        XCTAssertEqual(preview.files.map(\.path), ["both.txt", "sample.txt"])
        let file = try XCTUnwrap(preview.files.last)
        let diff = try await f.repo.compareDiff(base: initial, target: preview.tip, file: file)
        XCTAssertTrue(diff.rawPatch.contains("+REMOTE"))
        XCTAssertFalse(diff.rawPatch.contains("LOCAL"))
        let outgoing = try await f.repo.outgoingPreview(head: plan.head, target: plan.target)
        XCTAssertEqual(outgoing.base, initial)
        XCTAssertEqual(outgoing.commits.map(\.subject), ["Local"])
        XCTAssertEqual(outgoing.files.map(\.path), ["both.txt", "only-here.txt", "sample.txt"])
        let comparison = try await f.repo.compareBranches(left: plan.head, right: plan.target)
        XCTAssertEqual(comparison.left.commits.map(\.subject), ["Local"])
        XCTAssertEqual(comparison.right.commits.map(\.subject), ["Overlap", "Remote"])
        XCTAssertEqual(comparison.files.map(\.path), ["both.txt", "only-here.txt", "sample.txt"])
        XCTAssertEqual(comparison.files[1].status, "D")
        XCTAssertEqual(comparison.conflicts, ["both.txt"])
        XCTAssertEqual(try f.head(), plan.head)
        let equal = try await f.repo.compareBranches(left: plan.head, right: plan.head)
        XCTAssertTrue(equal.files.isEmpty)
        XCTAssertEqual(equal.conflicts, [])
    }

    func testOutgoingPreviewIsSpecificToTargetAndShowsChangeIDsForEveryCommit() async throws {
        let f = try SyncFixture()
        let main = try f.head()
        let changeID = "I0123456789abcdef0123456789abcdef01234567"
        try f.write("doc.txt", "one")
        try f.git(["add", "."]); try f.git(["commit", "-m", "第一笔\n\nChange-Id: \(changeID)"])
        try f.git(["push", "origin", "HEAD:refs/heads/topic"])
        let topic = try f.head()
        try f.write("doc.txt", "two")
        try f.git(["commit", "-am", "第二笔"])
        let state = try await f.repo.load()
        XCTAssertEqual(state.unpushed, 1)
        let head = try f.head()
        let full = try await f.repo.outgoingPreview(head: head, target: main)
        let partial = try await f.repo.outgoingPreview(head: head, target: topic)
        XCTAssertEqual(full.commits.map(\.subject), ["第二笔", "第一笔"])
        XCTAssertEqual(full.commits.map(\.changeID), [nil, changeID])
        XCTAssertEqual(full.files.map(\.status), ["A"])
        XCTAssertEqual(partial.commits.map(\.subject), ["第二笔"])
        XCTAssertEqual(partial.files.map(\.status), ["M"])
        let noTarget = try await f.repo.outgoingPreview(head: head, target: nil)
        XCTAssertNil(noTarget.base)
        XCTAssertEqual(noTarget.count, 3)
        let empty = try await f.repo.outgoingPreview(head: head, target: head)
        XCTAssertTrue(empty.commits.isEmpty)
        XCTAssertTrue(empty.files.isEmpty)
    }

    func testFetchReportsAddedUpdatedAndPrunedTrackingBranches() throws {
        let f = try SyncFixture()
        try f.other(["push", "origin", "HEAD:refs/heads/topic/old"])
        try f.fetch()
        try f.git(["remote", "set-head", "origin", "main"])
        let head = try f.head()
        try f.remoteCommit("remote.txt", "incoming\n", "Incoming")
        try f.other(["push", "origin", "HEAD:refs/heads/topic/new", ":refs/heads/topic/old"])

        let changes = try GitRepository.fetchRemoteChanges(root: f.directory, environment: f.environment)
        XCTAssertEqual(changes, [
            RemoteBranchChange(remote: "origin", name: "main", kind: .updated),
            RemoteBranchChange(remote: "origin", name: "topic/new", kind: .added),
            RemoteBranchChange(remote: "origin", name: "topic/old", kind: .deleted)
        ])
        XCTAssertEqual(try f.head(), head)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("remote.txt").path))
        XCTAssertEqual(try GitRepository.fetchRemoteChanges(root: f.directory, environment: f.environment), [])
    }

    func testBranchOverviewAndFocusedHistory() async throws {
        let f = try SyncFixture()
        let initial = try f.head()
        try f.git(["remote", "set-head", "origin", "main"])
        try f.git(["tag", "-a", "v1", "-m", "first release"])
        try f.git(["switch", "-c", "feature"])
        try f.write("feature.txt", "a\n"); try f.git(["add", "."]); try f.git(["commit", "-m", "Feature work"])
        try f.git(["push", "-u", "origin", "feature"])
        try f.write("feature.txt", "b\n"); try f.git(["commit", "-am", "Unpushed"])
        try f.remoteCommit("sample.txt", "one\n", "Colleague")
        try f.other(["switch", "-c", "codex/side"]); try f.other(["commit", "--allow-empty", "-m", "Side"])
        try f.other(["push", "origin", "codex/side"])
        try f.fetch()

        let overview = try await f.repo.branchOverview()
        XCTAssertEqual(overview.current, "refs/heads/feature")
        XCTAssertEqual(overview.focus, ["refs/heads/feature", "refs/remotes/origin/feature", "refs/remotes/origin/main"],
                       "current branch, its upstream, then the remote's default branch")
        let feature = try XCTUnwrap(overview.ref("refs/heads/feature"))
        XCTAssertEqual(feature.upstream, "refs/remotes/origin/feature")
        XCTAssertEqual(feature.ahead, 1); XCTAssertEqual(feature.behind, 0)
        let main = try XCTUnwrap(overview.ref("refs/heads/main"))
        XCTAssertEqual(main.behind, 1)
        XCTAssertNil(overview.ref("refs/remotes/origin/HEAD"), "origin/HEAD only points at the default branch")
        let side = try XCTUnwrap(overview.ref(decorated: "origin/codex/side"))
        XCTAssertEqual(side.remote, "origin"); XCTAssertEqual(side.branch, "codex/side"); XCTAssertEqual(side.kind, .remote)
        XCTAssertEqual(overview.ref(decorated: "tag: v1")?.commit, initial, "annotated tags point at their commit")
        XCTAssertEqual(overview.ref(decorated: "codex/side")?.kind, nil, "only a remote branch by that name")

        let focused = Set(try await f.repo.history(scope: .focus).map(\.subject))
        XCTAssertEqual(focused, ["Unpushed", "Feature work", "Colleague", "Initial"])
        let chosen = try await f.repo.history(scope: .refs(["refs/remotes/origin/codex/side", "refs/heads/deleted"]))
        XCTAssertEqual(Set(chosen.map(\.subject)), ["Side", "Colleague", "Initial"], "missing refs are skipped")
        let none = try await f.repo.history(scope: .refs(["refs/heads/deleted"]))
        XCTAssertTrue(none.isEmpty)
        let all = Set(try await f.repo.history(scope: .allBranches).map(\.subject))
        XCTAssertTrue(all.isSuperset(of: ["Side", "Unpushed", "Colleague"]))
    }

    func testBranchTrackParsing() {
        XCTAssertEqual(BranchOverview.track("ahead 2, behind 1").ahead, 2)
        XCTAssertEqual(BranchOverview.track("ahead 2, behind 1").behind, 1)
        XCTAssertEqual(BranchOverview.track("behind 3").ahead, 0)
        XCTAssertTrue(BranchOverview.track("gone").gone)
        XCTAssertEqual(BranchOverview.track("").behind, 0)
    }

    func testFetchWithoutRemoteDoesNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try GitProcess(directory: dir, environment: ["GIT_CONFIG_GLOBAL": "/dev/null"]).run(["init", "--template="])
        XCTAssertFalse(try GitRepository.fetch(root: dir, environment: ["GIT_CONFIG_GLOBAL": "/dev/null"]))
    }

    func testFetchCountsBehindAndFastForwardKeepsUnrelatedWorkAndUndoes() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("remote.txt", "from remote\n", "Remote work")
        var snapshot = try await f.repo.load()
        XCTAssertEqual(snapshot.behind, 0)
        try f.fetch()
        snapshot = try await f.repo.load()
        XCTAssertEqual(snapshot.behind, 1)
        // Uncommitted work in a file the pull does not touch is carried through, staged and unstaged parts apart.
        try f.write("sample.txt", "one\ntwo\nthree\nstaged\n"); try f.git(["add", "sample.txt"])
        try f.write("sample.txt", "one\ntwo\nthree\nmine\n")
        let plan = try await f.repo.pullPlan()
        XCTAssertEqual(plan.behind, 1); XCTAssertEqual(plan.ahead, 0); XCTAssertNil(plan.blocked(.fastForward))
        XCTAssertNotNil(plan.blocked(.rebase), "rebase needs a clean tree")
        let before = try f.head()
        guard case let .done(from, to) = try await f.repo.pull(.fastForward, plan: plan) else { return XCTFail("expected done") }
        XCTAssertEqual(from, before)
        XCTAssertEqual(try f.read("remote.txt"), "from remote\n")
        XCTAssertEqual(try f.read("sample.txt"), "one\ntwo\nthree\nmine\n")
        let pulled = try await f.repo.load()
        XCTAssertEqual(pulled.behind, 0)
        // ⌘Z: branch and files back to before the pull, the uncommitted edit still there.
        let redo = try await f.repo.undo(.reset(restore: from, current: to, branch: "refs/heads/main"))
        XCTAssertEqual(try f.head(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("remote.txt").path))
        XCTAssertEqual(try f.read("sample.txt"), "one\ntwo\nthree\nmine\n")
        XCTAssertEqual(try f.git(["show", ":sample.txt"]), "one\ntwo\nthree\nstaged\n", "the staged part stays staged")
        _ = try await f.repo.undo(redo)
        XCTAssertEqual(try f.head(), to)
    }

    func testFastForwardRefusesOverlappingWorkWithoutChangingIt() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("sample.txt", "one\nTWO\nthree\n", "Remote edit")
        try f.fetch()
        try f.write("sample.txt", "one\ntwo\nthree\nmine\n")
        let plan = try await f.repo.pullPlan(), before = try f.head()
        do { _ = try await f.repo.pull(.fastForward, plan: plan); XCTFail("expected refusal") }
        catch FolmiError.unsupported(let message) { XCTAssertTrue(message.contains("同一些文件")) }
        XCTAssertEqual(try f.head(), before)
        XCTAssertEqual(try f.read("sample.txt"), "one\ntwo\nthree\nmine\n")
    }

    func testDivergedBranchRebasesOrMerges() async throws {
        for kind in [GitRepository.PullKind.rebase, .merge] {
            let f = try SyncFixture()
            try f.remoteCommit("remote.txt", "r\n", "Remote work")
            try f.write("local.txt", "l\n"); try f.git(["add", "."]); try f.git(["commit", "-m", "Local work"])
            try f.fetch()
            let plan = try await f.repo.pullPlan()
            XCTAssertTrue(plan.diverged)
            XCTAssertNotNil(plan.blocked(.fastForward))
            guard case .done = try await f.repo.pull(kind, plan: plan) else { return XCTFail("expected done") }
            let snapshot = try await f.repo.load()
            XCTAssertEqual(snapshot.behind, 0); XCTAssertEqual(snapshot.ahead, kind == .rebase ? 1 : 2)
            XCTAssertNil(snapshot.operation)
            XCTAssertEqual(try f.read("remote.txt"), "r\n"); XCTAssertEqual(try f.read("local.txt"), "l\n")
            let parents = try f.git(["rev-list", "--parents", "-n", "1", "HEAD"]).split(separator: " ").count - 1
            XCTAssertEqual(parents, kind == .rebase ? 1 : 2)
        }
    }

    func testRebaseConflictCanBeAbortedOrContinued() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("sample.txt", "one\nREMOTE\nthree\n", "Remote edit")
        try f.write("sample.txt", "one\nLOCAL\nthree\n"); try f.git(["commit", "-am", "Local edit"])
        let before = try f.head()
        try f.fetch()
        var plan = try await f.repo.pullPlan()
        guard case let .conflict(operation, files) = try await f.repo.pull(.rebase, plan: plan) else { return XCTFail("expected conflict") }
        XCTAssertEqual(operation, .rebase); XCTAssertEqual(files, ["sample.txt"])
        let stopped = try await f.repo.load()
        XCTAssertEqual(stopped.operation, .rebase)
        // A second pull is refused while one is in progress.
        do { _ = try await f.repo.pullPlan(); XCTFail("expected refusal") } catch {}
        let aborted = try await f.repo.abortOperation()
        XCTAssertEqual(aborted, .rebase)
        XCTAssertEqual(try f.head(), before)
        XCTAssertEqual(try f.read("sample.txt"), "one\nLOCAL\nthree\n")
        let clean = try await f.repo.load()
        XCTAssertNil(clean.operation)

        plan = try await f.repo.pullPlan()
        _ = try await f.repo.pull(.rebase, plan: plan)
        // Continuing with the conflict unresolved is refused.
        var snapshot = try await f.repo.load()
        do { _ = try await f.repo.continueRebase(expectedFingerprint: snapshot.fingerprint); XCTFail("expected refusal") } catch {}
        try f.write("sample.txt", "one\nBOTH\nthree\n"); try f.git(["add", "sample.txt"])
        snapshot = try await f.repo.load()
        let continued = try await f.repo.continueRebase(expectedFingerprint: snapshot.fingerprint)
        XCTAssertNil(continued)
        snapshot = try await f.repo.load()
        XCTAssertNil(snapshot.operation); XCTAssertEqual(snapshot.behind, 0); XCTAssertEqual(snapshot.ahead, 1)
        XCTAssertEqual(try f.git(["log", "-1", "--format=%s"]).trimmingCharacters(in: .whitespacesAndNewlines), "Local edit")
    }

    func testMergeConflictIsReportedAndAborts() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("sample.txt", "one\nREMOTE\nthree\n", "Remote edit")
        try f.write("sample.txt", "one\nLOCAL\nthree\n"); try f.git(["commit", "-am", "Local edit"])
        let before = try f.head()
        try f.fetch()
        let plan = try await f.repo.pullPlan()
        guard case .conflict(.merge, _) = try await f.repo.pull(.merge, plan: plan) else { return XCTFail("expected conflict") }
        let snapshot = try await f.repo.load()
        XCTAssertEqual(snapshot.operation, .merge)
        XCTAssertTrue(snapshot.files.contains(where: \.isConflict))
        let abortedMerge = try await f.repo.abortOperation()
        XCTAssertEqual(abortedMerge, .merge)
        XCTAssertEqual(try f.head(), before)
        let after = try await f.repo.load()
        XCTAssertTrue(after.files.isEmpty)
    }

    func testStalePlanIsRefused() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("a.txt", "a\n", "First")
        try f.fetch()
        let plan = try await f.repo.pullPlan()
        try f.remoteCommit("b.txt", "b\n", "Second")
        try f.fetch()
        do { _ = try await f.repo.pull(.fastForward, plan: plan); XCTFail("expected stale") }
        catch FolmiError.staleSnapshot {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("a.txt").path))
    }

    func testResetUndoRefusesWhenHeadMoved() async throws {
        let f = try SyncFixture()
        let first = try f.head()
        try f.write("x.txt", "x\n"); try f.git(["add", "."]); try f.git(["commit", "-m", "Second"])
        let second = try f.head()
        try f.write("y.txt", "y\n"); try f.git(["add", "."]); try f.git(["commit", "-m", "Third"])
        do { _ = try await f.repo.undo(.reset(restore: first, current: second, branch: "refs/heads/main")); XCTFail("expected refusal") } catch {}
        XCTAssertNotEqual(try f.head(), first)
    }

    func testResetUndoRefusesAnotherBranchAtTheSameCommit() async throws {
        let f = try SyncFixture()
        try f.remoteCommit("remote.txt", "from remote\n", "Remote work")
        try f.fetch()
        let plan = try await f.repo.pullPlan(), branch = try await f.repo.currentBranchRef()
        guard case let .done(from, to) = try await f.repo.pull(.fastForward, plan: plan) else { return XCTFail("expected done") }
        try f.git(["switch", "-c", "other"])
        do { _ = try await f.repo.undo(.reset(restore: from, current: to, branch: branch)); XCTFail("moved the wrong branch") } catch {}
        XCTAssertEqual(try f.head(), to, "other stays where it is")
        XCTAssertEqual(try f.read("remote.txt"), "from remote\n")
        try f.git(["switch", "main"])
        _ = try await f.repo.undo(.reset(restore: from, current: to, branch: branch))
        XCTAssertEqual(try f.head(), from)
    }
}
