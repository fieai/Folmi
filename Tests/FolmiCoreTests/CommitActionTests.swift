import XCTest
@testable import FolmiCore

private final class ActionFixture {
    let directory: URL
    let home: URL
    let environment: [String: String]
    let repo: GitRepository
    init(directoryName: String = "repo") throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-test-" + UUID().uuidString, isDirectory: true)
        directory = temp.appendingPathComponent(directoryName, isDirectory: true)
        home = temp.appendingPathComponent("isolated-home", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        environment = ["HOME": home.path, "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
                       "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"]
        repo = GitRepository(url: directory, environment: environment)
        _ = try git(["init", "--template=", "--initial-branch=main"])
        _ = try git(["config", "user.name", "Folmi Test"])
        _ = try git(["config", "user.email", "folmi@example.invalid"])
        _ = try git(["config", "core.hooksPath", "/dev/null"])
        _ = try git(["config", "commit.gpgsign", "false"])
    }
    deinit { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
    @discardableResult func git(_ args: [String]) throws -> String { try GitProcess(directory: directory, environment: environment).run(args).text }
    func write(_ path: String, _ text: String) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ path: String) throws -> String { try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8) }
    func initial(_ path: String = "sample.txt", _ text: String = "one\ntwo\nthree\nfour\nfive\nsix\n") throws {
        try write(path, text); try git(["add", "--", path]); try git(["commit", "-m", "Initial"])
    }
    func index(_ path: String = "sample.txt") throws -> String { try git(["show", ":" + path]) }
}



final class CommitActionTests: XCTestCase {
    private func head(_ f: ActionFixture) throws -> String { try f.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    private func fingerprint(_ f: ActionFixture) async throws -> String { try await f.repo.load().fingerprint }

    func testBrowseDeletedFileAndSymlinkAtOldCommit() async throws {
        let f = try ActionFixture()
        let path = "旧目录/old\tname.txt"
        try f.initial(path, "past\n")
        try FileManager.default.createSymbolicLink(atPath: f.directory.appendingPathComponent("link").path,
                                                   withDestinationPath: "旧目录")
        try f.git(["add", "link"]); try f.git(["commit", "-m", "link"])
        let id = try head(f)
        try f.git(["rm", "-r", "旧目录"]); try f.git(["commit", "-m", "remove"])
        let root = try await f.repo.historyDirectory(commit: id)
        XCTAssertEqual(root.map(\.kind), [.directory, .symlink])
        let entries = try await f.repo.historyDirectory(commit: id, path: root[0].path)
        XCTAssertEqual(entries.map(\.path), [path])
        XCTAssertEqual(entries.first?.size, 5)
        let data = try await f.repo.bytes(of: .object(id + ":" + path))
        XCTAssertEqual(data, Data("past\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent(path).path))
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testRestoreSelectedReplacementAndWholeBlockWithoutStaging() async throws {
        let f = try ActionFixture()
        let path = "run.sh", disk = "my1\r\nmy2\r\nkeep\r\nlast"
        try f.initial(path, "old1\r\nold2\r\nkeep\r\nold last")
        try f.write(path, "staged\n"); try f.git(["add", path])
        try f.write(path, disk)
        let plan = try await f.repo.historyRestorePlan(path: path, commit: head(f), expectedFingerprint: fingerprint(f))
        XCTAssertEqual(plan.blocks.map { $0.rows.count }, [2, 1])
        let step = try await f.repo.restoreLines(plan, selecting: [1, 2])
        XCTAssertEqual(try f.read(path), "my1\r\nold2\r\nkeep\r\nold last")
        XCTAssertEqual(try f.index(path), "staged\n")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try f.read(path), disk)
        try f.write(path, "external\n")
        do {
            _ = try await f.repo.restoreLines(plan, selecting: [0])
            XCTFail("old plan wrote over new content")
        } catch FolmiError.staleSnapshot {}
        XCTAssertEqual(try f.read(path), "external\n")
    }

    func testRestoreLinesFromDeletedFileCanBeUndone() async throws {
        let f = try ActionFixture()
        try f.initial("gone", "first\nsecond\nthird")
        let id = try head(f)
        try f.git(["rm", "gone"]); try f.git(["commit", "-m", "remove"])
        let plan = try await f.repo.historyRestorePlan(path: "gone", commit: id, expectedFingerprint: fingerprint(f))
        let undo = try await f.repo.restoreLines(plan, selecting: [0, 2])
        XCTAssertEqual(try f.read("gone"), "first\nthird")
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "?? gone\n")
        _ = try await f.repo.undo(undo)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testRewordChangesOnlyTheLatestUnpushedMessage() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("sample.txt", "changed\n"); try f.git(["commit", "-am", "Second"])
        let second = try head(f)
        // Staged work stays staged and out of the reworded commit.
        try f.write("other.txt", "x\n"); try f.git(["add", "other.txt"])
        let new = try await f.repo.reword(second, message: "Second, better\n", expectedFingerprint: try await fingerprint(f))
        XCTAssertNotEqual(new, second)
        XCTAssertEqual(try f.git(["log", "-1", "--format=%B"]).trimmingCharacters(in: .whitespacesAndNewlines), "Second, better")
        XCTAssertEqual(try f.git(["show", "--name-only", "--format=", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines), "sample.txt")
        XCTAssertEqual(try f.git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines), "other.txt")
        // Not the latest commit: refused.
        let first = try f.git(["rev-parse", "HEAD~1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        do { _ = try await f.repo.reword(first, message: "x", expectedFingerprint: try await fingerprint(f)); XCTFail("只能改最新提交") }
        catch {}
    }

    func testRewordRefusesAPushedCommit() async throws {
        let f = try ActionFixture()
        try f.initial()
        let remote = f.directory.deletingLastPathComponent().appendingPathComponent("remote.git")
        try f.git(["init", "--bare", "--template=", remote.path])
        try f.git(["remote", "add", "origin", remote.path]); try f.git(["push", "-q", "origin", "main"]); try f.git(["fetch", "-q", "origin"])
        let ability = try await f.repo.abilities(of: try head(f))
        XCTAssertTrue(ability.pushed); XCTAssertTrue(ability.isHead)
        do { _ = try await f.repo.reword(try head(f), message: "x", expectedFingerprint: try await fingerprint(f)); XCTFail("已推送不能改") }
        catch {}
        let unpushed = try await f.repo.load().unpushed
        XCTAssertEqual(unpushed, 0)
    }

    /// For the app: the result stays in the files, nothing staged, so it is reviewed like any other change.
    func testRevertIntoWorkTreeLeavesTheIndexAlone() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("sample.txt", "one\nTWO\nthree\nfour\nfive\nsix\n"); try f.git(["commit", "-am", "Shout two"])
        let shout = try head(f)
        let changed = try await f.repo.applyCommit(shout, kind: .revert, expectedFingerprint: try await fingerprint(f), intoWorkTree: true)
        XCTAssertEqual(changed, ["sample.txt"])
        XCTAssertEqual(try f.read("sample.txt"), "one\ntwo\nthree\nfour\nfive\nsix\n")
        XCTAssertEqual(try f.index(), "one\nTWO\nthree\nfour\nfive\nsix\n", "暂存区不动")
        let files = try await f.repo.load().files
        XCTAssertEqual(files.map(\.path), ["sample.txt"])
        XCTAssertFalse(files[0].hasStaged)
    }

    func testRevertAndCherryPickLandInTheStagingArea() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("sample.txt", "one\nTWO\nthree\nfour\nfive\nsix\n"); try f.git(["commit", "-am", "Shout two"])
        let shout = try head(f)
        let staged = try await f.repo.applyCommit(shout, kind: .revert, expectedFingerprint: try await fingerprint(f))
        XCTAssertEqual(staged, ["sample.txt"])
        XCTAssertEqual(try f.index(), "one\ntwo\nthree\nfour\nfive\nsix\n")
        XCTAssertEqual(try head(f), shout, "没有自动提交")
        let message = try await f.repo.suggestedMessage(for: shout, kind: .revert)
        XCTAssertTrue(message.hasPrefix("Revert \"Shout two\""), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent(".git/REVERT_HEAD").path))

        // Cherry-pick a commit from another branch.
        try f.git(["reset", "-q", "--hard", "HEAD"])
        try f.git(["switch", "-q", "-c", "side"]); try f.write("side.txt", "side\n"); try f.git(["add", "side.txt"]); try f.git(["commit", "-qm", "Side file"])
        let side = try head(f)
        try f.git(["switch", "-q", "main"])
        let onMain = try await f.repo.abilities(of: side)
        XCTAssertFalse(onMain.onCurrentBranch)
        let picked = try await f.repo.applyCommit(side, kind: .cherryPick, expectedFingerprint: try await fingerprint(f))
        XCTAssertEqual(picked, ["side.txt"])
        XCTAssertEqual(try f.read("side.txt"), "side\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent(".git/CHERRY_PICK_HEAD").path))
    }

    func testApplyNeedsACleanTreeAndRollsBackAConflict() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("sample.txt", "one\nTWO\nthree\nfour\nfive\nsix\n"); try f.git(["commit", "-am", "Shout two"])
        let shout = try head(f)
        try f.write("sample.txt", "dirty\n")
        do { _ = try await f.repo.applyCommit(shout, kind: .revert, expectedFingerprint: try await fingerprint(f)); XCTFail("工作区不干净") }
        catch {}
        XCTAssertEqual(try f.read("sample.txt"), "dirty\n", "用户的改动不能动")
        try f.git(["checkout", "--", "sample.txt"])
        // A later commit rewrites the same line, so reverting the earlier one conflicts.
        try f.write("sample.txt", "one\nTwo!\nthree\nfour\nfive\nsix\n"); try f.git(["commit", "-am", "Again"])
        let before = try head(f)
        do { _ = try await f.repo.applyCommit(shout, kind: .revert, expectedFingerprint: try await fingerprint(f)); XCTFail("应当冲突") }
        catch { XCTAssertTrue("\(error)".contains("冲突") || (error as? LocalizedError)?.errorDescription?.contains("冲突") == true, "\(error)") }
        XCTAssertEqual(try head(f), before)
        let files = try await f.repo.load().files
        XCTAssertTrue(files.isEmpty, "冲突后恢复原样")
    }

    func testBranchFromACommitAndCompareTwoCommits() async throws {
        let f = try ActionFixture()
        try f.initial()
        let first = try head(f)
        try f.write("a.txt", "a\n"); try f.git(["add", "a.txt"]); try f.git(["commit", "-qm", "Add a"])
        try f.write("sample.txt", "changed\n"); try f.git(["commit", "-qam", "Change sample"])
        try await f.repo.createBranch("fix/old", at: first)
        XCTAssertEqual(try f.git(["rev-parse", "fix/old"]).trimmingCharacters(in: .whitespacesAndNewlines), first)
        XCTAssertEqual(try f.git(["branch", "--show-current"]).trimmingCharacters(in: .whitespacesAndNewlines), "main", "不切换")
        do { try await f.repo.createBranch("fix/old", at: first); XCTFail("重名") } catch {}
        do { try await f.repo.createBranch("bad name", at: first); XCTFail("无效名") } catch {}
        let compared = try await f.repo.compareDetail(base: first, target: try head(f))
        XCTAssertEqual(Set(compared.files.map(\.path)), ["a.txt", "sample.txt"])
        let diff = try await f.repo.compareDiff(base: first, target: try head(f), file: try XCTUnwrap(compared.files.first { $0.path == "sample.txt" }))
        XCTAssertTrue(diff.rawPatch.contains("+changed"))
    }

    func testHistoryComparesTheSavedWorktreeAndIndexSeparatelyWithoutWriting() async throws {
        let f = try ActionFixture()
        try f.initial("sample.txt", "original\n")
        let base = try head(f)
        try f.write("sample.txt", "in history\n")
        try f.git(["commit", "-qam", "Second"])
        try f.write("sample.txt", "next commit\n")
        try f.git(["add", "sample.txt"])
        try f.write("sample.txt", "on disk\n")
        try f.write("new file [1].txt", "new on disk\n")
        try f.write(".git/info/exclude", "ignored\n")
        try f.write("ignored", "hidden\n")
        let snapshot = try await f.repo.load()
        let staged = try await f.repo.compareDetail(base: base, area: .staged, snapshot: snapshot)
        XCTAssertEqual(staged.files.map(\.path), ["sample.txt"])
        let index = try await f.repo.commitDiff(staged, file: XCTUnwrap(staged.files.first))
        XCTAssertTrue(index.rawPatch.contains("-original\n+next commit"), index.rawPatch)
        XCTAssertEqual(index.versions?.new, .object(":sample.txt"))
        XCTAssertFalse(index.isPartialSupported)
        let working = try await f.repo.compareDetail(base: base, area: .working, snapshot: snapshot)
        XCTAssertEqual(working.files.map(\.path), ["new file [1].txt", "sample.txt"])
        let disk = try await f.repo.commitDiff(working, file: XCTUnwrap(working.files.last))
        XCTAssertTrue(disk.rawPatch.contains("-original\n+on disk"), disk.rawPatch)
        XCTAssertEqual(disk.versions?.new, .worktree("sample.txt"))
        let added = try await f.repo.commitDiff(working, file: XCTUnwrap(working.files.first))
        XCTAssertTrue(added.rawPatch.contains("+new on disk"))
        XCTAssertNil(added.versions?.old)
        XCTAssertFalse(added.isPartialSupported)
        let after = try await fingerprint(f)
        XCTAssertEqual(after, snapshot.fingerprint)
        XCTAssertEqual(try f.index(), "next commit\n")
    }

    func testHistoryDoesNotDoubleCountAnUntrackedFileRecreatedAfterAStagedDeletion() async throws {
        let f = try ActionFixture()
        try f.initial("sample.txt", "original\n")
        let base = try head(f)
        try f.git(["rm", "--cached", "--", "sample.txt"])
        let snapshot = try await f.repo.load()
        let index = try await f.repo.compareDetail(base: base, area: .staged, snapshot: snapshot)
        XCTAssertEqual(index.files.map(\.status), ["D"])
        let unchanged = try await f.repo.compareDetail(base: base, area: .working, snapshot: snapshot)
        XCTAssertTrue(unchanged.files.isEmpty)
        try f.write("sample.txt", "recreated\n")
        let changed = try await f.repo.compareDetail(base: base, area: .working, snapshot: f.repo.load())
        XCTAssertEqual(changed.files.map(\.status), ["M"])
        let diff = try await f.repo.commitDiff(changed, file: XCTUnwrap(changed.files.first))
        XCTAssertTrue(diff.rawPatch.contains("-original\n+recreated"), diff.rawPatch)
        XCTAssertTrue(try f.git(["ls-files"]).isEmpty)
    }

    func testUndoTakesARevertBackOut() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("new.txt", "new\n"); try f.git(["add", "new.txt"]); try f.git(["commit", "-qm", "Add new"])
        let added = try head(f)
        // What the app captures before reverting: index and work tree of the commit's files.
        let step = UndoStep.group([try await f.repo.captureIndex(["new.txt"]), try await f.repo.captureWorktree(["new.txt"])])
        _ = try await f.repo.applyCommit(added, kind: .revert, expectedFingerprint: try await fingerprint(f))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("new.txt").path))
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try f.read("new.txt"), "new\n")
        let files = try await f.repo.load().files
        XCTAssertTrue(files.isEmpty, "\(files)")
    }
}

final class RollbackTests: XCTestCase {
    private func rev(_ f: ActionFixture, _ name: String) throws -> String { try f.git(["rev-parse", name]).trimmingCharacters(in: .whitespacesAndNewlines) }
    private func fingerprint(_ f: ActionFixture) async throws -> String { try await f.repo.load().fingerprint }

    private func threeCommits() throws -> ActionFixture {
        let f = try ActionFixture()
        try f.initial()
        try f.write("sample.txt", "second\n"); try f.git(["commit", "-am", "Second"])
        try f.write("added.txt", "new\n"); try f.git(["add", "added.txt"]); try f.git(["commit", "-m", "Third"])
        return f
    }

    func testKeepChangesMovesTheBranchAndStagesTheDroppedWork() async throws {
        let f = try threeCommits()
        let first = try rev(f, "HEAD~2"), third = try rev(f, "HEAD")
        let plan = try await f.repo.rollbackPlan(to: first)
        XCTAssertEqual(plan.commits, 2); XCTAssertEqual(plan.pushed, 0); XCTAssertEqual(plan.branch, "refs/heads/main")
        let step = try await f.repo.rollback(plan, mode: .keepChanges, expectedFingerprint: try await fingerprint(f))
        XCTAssertEqual(try rev(f, "HEAD"), first)
        XCTAssertEqual(try f.read("sample.txt"), "second\n")
        XCTAssertEqual(try f.git(["diff", "--cached", "--name-only"]), "added.txt\nsample.txt\n")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try rev(f, "HEAD"), third)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testDiscardChangesPutsFilesBackKeepsUnrelatedWorkAndUndoes() async throws {
        let f = try threeCommits()
        try f.write("notes.txt", "mine\n")
        let first = try rev(f, "HEAD~2"), third = try rev(f, "HEAD")
        let plan = try await f.repo.rollbackPlan(to: first)
        let step = try await f.repo.rollback(plan, mode: .discardChanges, expectedFingerprint: try await fingerprint(f))
        XCTAssertEqual(try rev(f, "HEAD"), first)
        XCTAssertEqual(try f.read("sample.txt"), "one\ntwo\nthree\nfour\nfive\nsix\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("added.txt").path))
        XCTAssertEqual(try f.read("notes.txt"), "mine\n")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try rev(f, "HEAD"), third)
        XCTAssertEqual(try f.read("sample.txt"), "second\n")
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "?? notes.txt\n")
    }

    func testDiscardRefusesWhenUncommittedWorkWouldBeOverwritten() async throws {
        let f = try threeCommits()
        try f.write("sample.txt", "edited\n")
        let first = try rev(f, "HEAD~2"), third = try rev(f, "HEAD")
        let plan = try await f.repo.rollbackPlan(to: first)
        do { _ = try await f.repo.rollback(plan, mode: .discardChanges, expectedFingerprint: try await fingerprint(f)); XCTFail("会覆盖改动") }
        catch {}
        XCTAssertEqual(try rev(f, "HEAD"), third)
        XCTAssertEqual(try f.read("sample.txt"), "edited\n")
    }

    func testPlanRefusesHeadAndCountsPushedCommits() async throws {
        let f = try threeCommits()
        do { _ = try await f.repo.rollbackPlan(to: try rev(f, "HEAD")); XCTFail("已经在这里") } catch {}
        try f.git(["update-ref", "refs/remotes/origin/main", "HEAD~1"])
        let plan = try await f.repo.rollbackPlan(to: try rev(f, "HEAD~2"))
        XCTAssertEqual(plan.commits, 2); XCTAssertEqual(plan.pushed, 1)
    }

    func testRestoreFileBeforeAndAfterACommit() async throws {
        let f = try threeCommits()
        let second = try rev(f, "HEAD~1"), third = try rev(f, "HEAD")
        try await f.repo.restoreFile("sample.txt", from: second, side: .before)
        XCTAssertEqual(try f.read("sample.txt"), "one\ntwo\nthree\nfour\nfive\nsix\n")
        try await f.repo.restoreFile("sample.txt", from: second, side: .after)
        XCTAssertEqual(try f.read("sample.txt"), "second\n")
        // Before the commit that added it, the file did not exist.
        try await f.repo.restoreFile("added.txt", from: third, side: .before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("added.txt").path))
        XCTAssertEqual(try rev(f, "HEAD"), third)
    }
}

final class ConflictTests: XCTestCase {
    func testManualResultsLeaveOtherMarkersAndPreserveLineEndings() throws {
        let one = "<<<<<<< HEAD\r\na\r\n=======\r\nb\r\n>>>>>>> incoming\r\n"
        let file = ConflictFile(one + "between\r\n" + one + "end")
        XCTAssertEqual(try file.resolving([0: "a + b\nmore"]), "a + b\r\nmore\r\nbetween\r\n" + one + "end")
        XCTAssertEqual(try file.resolving([0: "", 1: "result"]), "between\r\nresult\r\nend")
        XCTAssertEqual(file.blocks[0].text(for: .oursThenTheirs), "a\r\nb\r\n")
        XCTAssertThrowsError(try file.resolving([0: one]))
        XCTAssertThrowsError(try file.resolving([2: "no such block"]))
    }

    func testParsesBlocksAndSettlesOneAtATime() {
        let text = "top\n<<<<<<< HEAD\nmine\n=======\ntheirs\n>>>>>>> feature\nmiddle\n<<<<<<< HEAD\na\n||||||| base\nb\n=======\nc\n>>>>>>> feature\nend\n"
        let file = ConflictFile(text)
        XCTAssertEqual(file.blocks.count, 2)
        XCTAssertEqual(file.blocks[0].oursLabel, "HEAD"); XCTAssertEqual(file.blocks[0].theirsLabel, "feature")
        XCTAssertEqual(file.blocks[1].base, "b\n")
        XCTAssertEqual(file.resolvingAll(with: .ours), "top\nmine\nmiddle\na\nend\n")
        let first = file.resolving(0, with: .oursThenTheirs)!
        XCTAssertTrue(first.hasPrefix("top\nmine\ntheirs\nmiddle\n<<<<<<< HEAD\n"))
        XCTAssertEqual(ConflictFile(first).blocks.count, 1)
        XCTAssertEqual(ConflictFile(first).resolving(0, with: .theirs), "top\nmine\ntheirs\nmiddle\nc\nend\n")
    }

    func testCRLFAndUnclosedMarkersSurvive() {
        let file = ConflictFile("<<<<<<< HEAD\r\nx\r\n=======\r\ny\r\n>>>>>>> b\r\ntail")
        XCTAssertEqual(file.resolvingAll(with: .theirs), "y\r\ntail")
        XCTAssertEqual(ConflictFile("<<<<<<< HEAD\nonly\n").blocks.count, 0)
        XCTAssertEqual(ConflictFile("<<<<<<< HEAD\nonly\n").resolvingAll(with: .ours), "<<<<<<< HEAD\nonly\n")
    }

    func testRealMergeConflictResolvesAndStages() async throws {
        let f = try ActionFixture()
        try f.initial("a.txt", "one\n")
        try f.git(["switch", "-c", "feature"]); try f.write("a.txt", "feature\n"); try f.git(["commit", "-am", "F"])
        try f.git(["switch", "main"]); try f.write("a.txt", "main\n"); try f.git(["commit", "-am", "M"])
        _ = try? f.git(["merge", "feature"])
        let file = try await f.repo.conflictFile("a.txt")!
        XCTAssertEqual(file.blocks.count, 1)
        let ancestor = try await f.repo.conflictAncestor("a.txt")
        XCTAssertEqual(ancestor, "one\n")
        XCTAssertEqual(file.blocks[0].alignedSides.first?.old?.line.text, "main")
        XCTAssertEqual(file.blocks[0].alignedSides.first?.new?.line.text, "feature")
        let state = try await f.repo.load()
        let undo = try await f.repo.saveConflictResults("a.txt", results: [0: "merged"], expected: file,
                                                        expectedFingerprint: state.fingerprint)
        XCTAssertEqual(try f.read("a.txt"), "merged\n")
        XCTAssertFalse(try f.git(["ls-files", "-u"]).isEmpty)
        do {
            _ = try await f.repo.saveConflictResults("a.txt", results: [0: "stale"], expected: file,
                                                      expectedFingerprint: state.fingerprint)
            XCTFail("stale result")
        } catch FolmiError.staleSnapshot {}
        _ = try await f.repo.undo(undo)
        let restored = try await f.repo.conflictFile("a.txt")
        XCTAssertEqual(restored, file)
        do { try await f.repo.markResolved("a.txt"); XCTFail("还有冲突") } catch {}
        try await f.repo.resolveConflict("a.txt", block: 0, choice: .theirsThenOurs, expected: file)
        XCTAssertEqual(try f.read("a.txt"), "feature\nmain\n")
        try await f.repo.markResolved("a.txt")
        let after = try await f.repo.load()
        XCTAssertFalse(after.files.contains(where: \.isConflict))
    }
}

final class WorktreeTests: XCTestCase {
    func testListsWorktreesAndFindsTheMainCheckout() async throws {
        let f = try ActionFixture()
        try f.initial()
        let extra = f.directory.deletingLastPathComponent().appendingPathComponent("agent-tree")
        try f.git(["worktree", "add", "-b", "agent/fix", extra.path])
        let list = try await f.repo.worktrees()
        XCTAssertEqual(list.count, 2)
        XCTAssertTrue(list[0].isMain); XCTAssertEqual(list[0].branch, "main")
        XCTAssertEqual(list[1].branch, "agent/fix"); XCTAssertFalse(list[1].isMain)
        let canonical = { (path: String) in URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        XCTAssertEqual(WorktreeInfo.mainRoot(of: extra.path).map(canonical), canonical(f.directory.path))
        XCTAssertNil(WorktreeInfo.mainRoot(of: f.directory.path))
    }

    func testParseSkipsBareAndPrunable() {
        let text = "worktree /a\nbare\n\nworktree /b\nHEAD 1234567890\ndetached\n\nworktree /c\nHEAD ff\nbranch refs/heads/x\nprunable gitdir file points to non-existent location\n"
        let list = WorktreeInfo.parse(text)
        XCTAssertEqual(list.map(\.path), ["/b"])
        XCTAssertEqual(list[0].title, "1234567"); XCTAssertFalse(list[0].isMain)
    }
}

final class RefTests: XCTestCase {
    private func rev(_ f: ActionFixture, _ name: String) throws -> String { try f.git(["rev-parse", name]).trimmingCharacters(in: .whitespacesAndNewlines) }

    func testDeleteBranchWarnsAboutOwnCommitsAndUndoes() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.git(["branch", "merged"])
        try f.git(["switch", "-c", "work"]); try f.write("sample.txt", "x\n"); try f.git(["commit", "-am", "W"]); try f.git(["switch", "main"])
        let mergedOwn = try await f.repo.branchHasOwnCommits("merged")
        let workOwn = try await f.repo.branchHasOwnCommits("work")
        XCTAssertFalse(mergedOwn); XCTAssertTrue(workOwn)
        let work = try rev(f, "work")
        let step = try await f.repo.deleteBranch("work")
        XCTAssertEqual(try f.git(["branch", "--list", "work"]), "")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try rev(f, "work"), work)
        do { _ = try await f.repo.deleteBranch("main"); XCTFail("当前分支") } catch {}
    }

    func testRenameCurrentBranchAndUndo() async throws {
        let f = try ActionFixture()
        try f.initial()
        let step = try await f.repo.renameBranch("main", to: "trunk")
        XCTAssertEqual(try f.git(["symbolic-ref", "--short", "HEAD"]), "trunk\n")
        do { _ = try await f.repo.renameBranch("trunk", to: "bad name"); XCTFail("无效名") } catch {}
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try f.git(["symbolic-ref", "--short", "HEAD"]), "main\n")
    }

    func testTagsCreateAnnotatedOrLightAndUndo() async throws {
        let f = try ActionFixture()
        try f.initial()
        let head = try rev(f, "HEAD")
        let light = try await f.repo.createTag("v1", at: head, message: "")
        let annotated = try await f.repo.createTag("v2", at: head, message: "第二版")
        XCTAssertEqual(try f.git(["cat-file", "-t", "v1"]), "commit\n")
        XCTAssertEqual(try f.git(["cat-file", "-t", "v2"]), "tag\n")
        let tags = try await f.repo.tags(at: head)
        XCTAssertEqual(tags, ["v1", "v2"])
        do { _ = try await f.repo.createTag("v1", at: head, message: ""); XCTFail("重复") } catch {}
        _ = try await f.repo.undo(annotated); _ = try await f.repo.undo(light)
        XCTAssertEqual(try f.git(["tag"]), "")
        try f.git(["tag", "v3"])
        let removed = try await f.repo.deleteTag("v3")
        _ = try await f.repo.undo(removed)
        XCTAssertEqual(try f.git(["tag"]), "v3\n")
    }

    func testRemotesAddRemoveAndUndoRestoresEverything() async throws {
        let f = try ActionFixture()
        try f.initial()
        let head = try rev(f, "HEAD")
        let added = try await f.repo.addRemote(" origin ", url: "https://me:secret@example.com/app.git")
        try f.git(["remote", "add", "a.b", "git@host:z.git"])
        try f.git(["config", "remote.origin.pushurl", "ssh://example.com/app.git"])
        try f.git(["update-ref", "refs/remotes/origin/main", head])
        try f.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        try f.git(["branch", "--set-upstream-to=origin/main", "main"])
        let listed = try await f.repo.remotes()
        XCTAssertEqual(listed, [GitRemote(name: "origin", fetchURL: "https://me:secret@example.com/app.git", pushURL: "ssh://example.com/app.git"),
                                GitRemote(name: "a.b", fetchURL: "git@host:z.git", pushURL: nil)])
        XCTAssertEqual(GitRemote.displayURL(listed[0].fetchURL), "https://me:•••@example.com/app.git")
        XCTAssertEqual(GitRemote.displayURL("git@host:z.git"), "git@host:z.git")
        XCTAssertEqual(GitRepository.remoteProblem(name: "origin", url: "x", existing: ["origin"]), "已经有叫 origin 的远端了")
        XCTAssertNotNil(GitRepository.remoteProblem(name: "bad name", url: "x", existing: []))
        XCTAssertNotNil(GitRepository.remoteProblem(name: "up", url: "--upload-pack=x", existing: []))
        XCTAssertNil(GitRepository.remoteProblem(name: "upstream", url: "git@host:z.git", existing: ["origin"]))
        do { _ = try await f.repo.addRemote("origin", url: "x"); XCTFail("重名") } catch {}

        let record = try await f.repo.remoteRecord("origin")
        XCTAssertEqual(record.trackingBranches, ["main"])
        let config = try f.git(["config", "--local", "--list"])
        let removed = try await f.repo.removeRemote("origin")
        let afterRemove = try await f.repo.remotes()
        XCTAssertEqual(afterRemove.map(\.name), ["a.b"])
        XCTAssertEqual(try f.git(["for-each-ref", "refs/remotes/origin/"]), "")
        let redo = try await f.repo.undo(removed)
        XCTAssertEqual(try f.git(["config", "--local", "--list"]).split(separator: "\n").sorted(), config.split(separator: "\n").sorted())
        XCTAssertEqual(try rev(f, "refs/remotes/origin/main"), head)
        XCTAssertEqual(try f.git(["symbolic-ref", "refs/remotes/origin/HEAD"]), "refs/remotes/origin/main\n")
        XCTAssertEqual(try f.git(["rev-parse", "--abbrev-ref", "main@{upstream}"]), "origin/main\n")
        _ = try await f.repo.undo(redo)
        let afterRedo = try await f.repo.remotes()
        XCTAssertEqual(afterRedo.map(\.name), ["a.b"])
        // The add's undo, with the remote already gone, is refused rather than removing something else.
        do { _ = try await f.repo.undo(added); XCTFail("已经不在") } catch {}
        let again = try await f.repo.addRemote("up", url: "git@host:up.git")
        _ = try await f.repo.undo(again)
        let finalNames = try await f.repo.remotes()
        XCTAssertEqual(finalNames.map(\.name), ["a.b"])
    }

    func testIgnorePatternsAndGitignoreAppend() async throws {
        XCTAssertEqual(GitRepository.ignorePattern(for: "build/out.log", folder: false), "/build/out.log")
        XCTAssertEqual(GitRepository.ignorePattern(for: "tmp", folder: true), "/tmp/")
        XCTAssertEqual(GitRepository.ignorePattern(for: "a[1]*.txt", folder: false), "/a\\[1\\]\\*.txt")
        let f = try ActionFixture()
        try f.initial()
        try f.write(".gitignore", "node_modules")
        try f.write("junk.log", "x")
        try await f.repo.addToGitignore("/junk.log")
        try await f.repo.addToGitignore("/junk.log")
        XCTAssertEqual(try f.read(".gitignore"), "node_modules\n/junk.log\n")
        XCTAssertEqual(try f.git(["status", "--porcelain", "--", "junk.log"]), "")
        let tracked = try await f.repo.isTracked("sample.txt")
        let untracked = try await f.repo.isTracked("junk.log")
        XCTAssertTrue(tracked); XCTAssertFalse(untracked)
    }

    func testNewFilePathsAndCreateFile() async throws {
        XCTAssertEqual(try GitRepository.newFilePath(" notes.md ", in: ""), "notes.md")
        XCTAssertEqual(try GitRepository.newFilePath("a/b.md", in: "docs"), "docs/a/b.md")
        XCTAssertEqual(try GitRepository.newFilePath("/top.md", in: "docs"), "top.md")
        for bad in ["", "  ", "dir/", "../x", "a//b", "./x", ".git/config", "a/.GIT/x"] {
            XCTAssertThrowsError(try GitRepository.newFilePath(bad, in: ""), bad)
        }
        let f = try ActionFixture()
        try f.initial()
        try await f.repo.createFile("docs/new/idea.md")
        XCTAssertEqual(try f.read("docs/new/idea.md"), "")
        do { try await f.repo.createFile("sample.txt"); XCTFail("overwrote an existing file") } catch {}
        XCTAssertNotEqual(try f.read("sample.txt"), "")
        do { try await f.repo.createFile("sample.txt/inner.md"); XCTFail("used a file as a folder") } catch {}
        let outside = f.directory.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.directory.appendingPathComponent("link"), withDestinationURL: outside)
        do { try await f.repo.createFile("link/escape.md"); XCTFail("wrote through a symlink") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("escape.md").path))
        // Undo of a creation records the file as absent, so it removes it again.
        let step = try await f.repo.captureWorktree(["fresh.txt"])
        try await f.repo.createFile("fresh.txt")
        _ = try await f.repo.undo(step)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("fresh.txt").path))
    }

    func testRenameFileMovesOnlyTheWorkTreeAndUndoes() async throws {
        let f = try ActionFixture()
        try f.initial()
        let before = try f.read("sample.txt")
        let step = try await f.repo.captureWorktree(["sample.txt", "docs/renamed.txt"])
        try await f.repo.renameFile("sample.txt", to: "docs/renamed.txt")
        XCTAssertEqual(try f.read("docs/renamed.txt"), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("sample.txt").path))
        // Nothing is staged for the user: the index still has the old path.
        XCTAssertEqual(try f.git(["diff", "--cached", "--name-only"]), "")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try f.read("sample.txt"), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("docs/renamed.txt").path))

        try f.write("other.txt", "other")
        do { try await f.repo.renameFile("sample.txt", to: "other.txt"); XCTFail("overwrote a file") } catch {}
        XCTAssertEqual(try f.read("other.txt"), "other")
        do { try await f.repo.renameFile("sample.txt", to: "SAMPLE.txt"); XCTFail("case-only rename") } catch {}
        do { try await f.repo.renameFile("missing.txt", to: "x.txt"); XCTFail("renamed a missing file") } catch {}
        XCTAssertEqual(try f.read("sample.txt"), before)
    }

    func testRenameFolderMovesEverythingAndUndoes() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("docs/a.md", "a")
        try f.write("docs/deep/b.md", "b")
        let step = try await f.repo.renameFolder("docs", to: "notes/docs")
        XCTAssertEqual(try f.read("notes/docs/deep/b.md"), "b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("docs").path))
        let back = try await f.repo.undo(step)
        XCTAssertEqual(try f.read("docs/a.md"), "a")
        _ = try await f.repo.undo(back)
        XCTAssertEqual(try f.read("notes/docs/a.md"), "a")

        try f.write("other/x.md", "x")
        do { _ = try await f.repo.renameFolder("other", to: "notes"); XCTFail("overwrote a folder") } catch {}
        do { _ = try await f.repo.renameFolder("other", to: "other/inner"); XCTFail("moved into itself") } catch {}
        do { _ = try await f.repo.renameFolder("sample.txt", to: "s"); XCTFail("renamed a file as a folder") } catch {}
        XCTAssertEqual(try f.read("other/x.md"), "x")
    }

    func testTrashItemPutsBackAndTrashesAgain() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("old/a.md", "a")
        let step = try await f.repo.trashItem("old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("old").path))
        let redo = try await f.repo.undo(step)
        XCTAssertEqual(try f.read("old/a.md"), "a")
        let again = try await f.repo.undo(redo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("old").path))
        _ = try await f.repo.undo(again)
        XCTAssertEqual(try f.read("old/a.md"), "a")
        do { _ = try await f.repo.trashItem("missing.md"); XCTFail("trashed a missing file") } catch {}
    }
}

final class WorktreeStatusTests: XCTestCase {
    func testStatusCountsChangesAndOwnCommitsAndGuardsRemoval() async throws {
        let f = try ActionFixture()
        try f.initial()
        let base = f.directory.deletingLastPathComponent()
        let busy = base.appendingPathComponent("busy-tree"), done = base.appendingPathComponent("done-tree")
        let loose = base.appendingPathComponent("loose-tree")
        try f.git(["worktree", "add", "-b", "agent/busy", busy.path])
        try f.git(["worktree", "add", "--detach", done.path])
        try f.git(["worktree", "add", "--detach", loose.path])
        try "new\n".write(to: busy.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try "x\n".write(to: loose.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        try f.git(["-C", loose.path, "add", "x.txt"])
        try f.git(["-C", loose.path, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "only here"])

        let statuses = await f.repo.worktreeStatuses(try await f.repo.worktrees())
        func status(_ url: URL) -> WorktreeStatus? {
            statuses.first { URL(fileURLWithPath: $0.info.path).resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }
        }
        let busyStatus = try XCTUnwrap(status(busy)), doneStatus = try XCTUnwrap(status(done)), looseStatus = try XCTUnwrap(status(loose))
        XCTAssertEqual(busyStatus.changes, 1); XCTAssertTrue(busyStatus.hasWork); XCTAssertFalse(busyStatus.canRemove)
        XCTAssertEqual(doneStatus.changes, 0); XCTAssertEqual(doneStatus.ownCommits, 0); XCTAssertTrue(doneStatus.canRemove)
        XCTAssertNotNil(doneStatus.modified)
        XCTAssertEqual(looseStatus.ownCommits, 1); XCTAssertFalse(looseStatus.canRemove, "a detached commit would be left behind")
        XCTAssertFalse(statuses[0].canRemove, "the main checkout is never removed")

        try await f.repo.removeWorktree(doneStatus)
        XCTAssertFalse(FileManager.default.fileExists(atPath: done.path))
        do { try await f.repo.removeWorktree(busyStatus); XCTFail("removed a worktree with changes") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: busy.path))
    }

    func testAgentIsGuessedFromThePath() {
        XCTAssertEqual(WorktreeAgent.guess(path: "/Users/a/.codex/worktrees/1f2e/app"), .codex)
        XCTAssertEqual(WorktreeAgent.guess(path: "/repo/.claude/worktrees/fix"), .claudeCode)
        XCTAssertNil(WorktreeAgent.guess(path: "/repo-feature"))
        let status = WorktreeStatus(info: WorktreeInfo(path: "/Users/a/.codex/worktrees/1f2e/app", branch: nil, head: "abc", isMain: false),
                                    changes: 0, ownCommits: 0, modified: nil)
        XCTAssertEqual(status.folder, "1f2e/app")
    }

}

final class BranchMergeTests: XCTestCase {
    private func rev(_ f: ActionFixture, _ name: String = "HEAD") throws -> String {
        try f.git(["rev-parse", name]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func fingerprint(_ f: ActionFixture) async throws -> String { try await f.repo.load().fingerprint }

    func testMergePlanPredictsConflictsAndMergeBringsTheBranchIn() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.git(["switch", "-q", "-c", "feature"])
        try f.write("feature.txt", "new\n"); try f.git(["add", "feature.txt"]); try f.git(["commit", "-qm", "Feature"])
        try f.git(["switch", "-q", "main"])
        try f.write("main.txt", "main\n"); try f.git(["add", "main.txt"]); try f.git(["commit", "-qm", "Main"])
        let plan = try await f.repo.mergePlan("feature")
        XCTAssertEqual(plan.incoming, 1); XCTAssertFalse(plan.fastForward); XCTAssertEqual(plan.conflicts, []); XCTAssertNil(plan.blocked)
        // Uncommitted tracked changes block a real merge, so aborting a conflict could not lose them.
        try f.write("sample.txt", "dirty\n")
        let dirty = try await f.repo.mergePlan("feature")
        XCTAssertNotNil(dirty.blocked)
        try f.git(["checkout", "--", "sample.txt"])
        let before = try rev(f)
        guard case let .done(start, after) = try await f.repo.merge(try await f.repo.mergePlan("feature")) else { return XCTFail("应当直接合并") }
        XCTAssertEqual(start, before)
        XCTAssertEqual(try f.git(["rev-list", "--parents", "-n", "1", after]).split(separator: " ").count, 3)
        XCTAssertEqual(try f.read("feature.txt"), "new\n")
        let again = try await f.repo.mergePlan("feature")
        XCTAssertNotNil(again.blocked, "已经合并过，没有要合并的")
    }

    func testMergePlanListsConflictingFilesAndMergeStopsOnThem() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.git(["switch", "-q", "-c", "feature"])
        try f.write("sample.txt", "feature\n"); try f.git(["commit", "-qam", "Feature edit"])
        try f.git(["switch", "-q", "main"])
        try f.write("sample.txt", "main\n"); try f.git(["commit", "-qam", "Main edit"])
        let plan = try await f.repo.mergePlan("feature")
        XCTAssertEqual(plan.conflicts, ["sample.txt"])
        guard case let .conflict(operation, files) = try await f.repo.merge(plan) else { return XCTFail("应当停在冲突上") }
        XCTAssertEqual(operation, .merge); XCTAssertEqual(files, ["sample.txt"])
        _ = try await f.repo.abortOperation()
        XCTAssertEqual(try f.read("sample.txt"), "main\n")
    }

    func testMergeFastForwardsWhenTheCurrentBranchHasNothingOfItsOwn() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.git(["switch", "-q", "-c", "feature"])
        try f.write("feature.txt", "new\n"); try f.git(["add", "feature.txt"]); try f.git(["commit", "-qm", "Feature"])
        let tip = try rev(f)
        try f.git(["switch", "-q", "main"])
        let plan = try await f.repo.mergePlan("feature")
        XCTAssertTrue(plan.fastForward)
        guard case let .done(_, after) = try await f.repo.merge(plan) else { return XCTFail("应当快进") }
        XCTAssertEqual(after, tip)
    }

    func testSquashFoldsUnpushedCommitsKeepingTreeAndUncommittedWork() async throws {
        let f = try ActionFixture()
        try f.initial()
        let base = try rev(f)
        try f.write("a.txt", "a\n"); try f.git(["add", "a.txt"]); try f.git(["commit", "-qm", "Add a\n\nWhy a.\n\nChange-Id: I111\nCo-Authored-By: Bot <bot@example.invalid>"])
        let oldest = try rev(f)
        try f.write("b.txt", "b\n"); try f.git(["add", "b.txt"]); try f.git(["commit", "-qm", "Add b\n\nChange-Id: I222"])
        try f.write("c.txt", "c\n"); try f.git(["add", "c.txt"]); try f.git(["commit", "-qm", "Add c"])
        let head = try rev(f), tree = try rev(f, "HEAD^{tree}")
        // Uncommitted work, staged and not, is left exactly as it is.
        try f.write("sample.txt", "dirty\n"); try f.write("staged.txt", "s\n"); try f.git(["add", "staged.txt"])
        let plan = try await f.repo.squashPlan(from: oldest)
        XCTAssertEqual(plan.count, 3); XCTAssertEqual(plan.base, base)
        XCTAssertEqual(plan.suggestedMessage, "Add a\n\nWhy a.\n\n- Add b\n- Add c\n\nChange-Id: I111\nCo-Authored-By: Bot <bot@example.invalid>\n")
        let step = try await f.repo.squash(plan, message: plan.suggestedMessage, expectedFingerprint: try await fingerprint(f))
        XCTAssertEqual(try rev(f, "HEAD^"), base)
        XCTAssertEqual(try rev(f, "HEAD^{tree}"), tree)
        XCTAssertEqual(try f.read("sample.txt"), "dirty\n")
        XCTAssertEqual(try f.git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines), "staged.txt")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try rev(f), head)
    }

    func testSquashRefusesPushedCommitsAndTheLatestAlone() async throws {
        let f = try ActionFixture()
        try f.initial()
        let first = try rev(f)
        try f.write("a.txt", "a\n"); try f.git(["add", "a.txt"]); try f.git(["commit", "-qm", "Add a"])
        let remote = f.directory.deletingLastPathComponent().appendingPathComponent("remote.git")
        try f.git(["init", "--bare", "--template=", remote.path])
        try f.git(["remote", "add", "origin", remote.path]); try f.git(["push", "-q", "origin", "main"]); try f.git(["fetch", "-q", "origin"])
        try f.write("b.txt", "b\n"); try f.git(["add", "b.txt"]); try f.git(["commit", "-qm", "Add b"])
        do { _ = try await f.repo.squashPlan(from: first); XCTFail("含已推送的提交") } catch {}
        do { _ = try await f.repo.squashPlan(from: try rev(f)); XCTFail("只有最新一个") } catch {}
        // "Add a" is on the remote: folding it with "Add b" would rewrite a pushed commit.
        do { _ = try await f.repo.squashPlan(from: try rev(f, "HEAD~1")); XCTFail("Add a 已推送") } catch {}
    }

    func testHistoryForOnePathFollowsRenames() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.write("other.txt", "x\n"); try f.git(["add", "other.txt"]); try f.git(["commit", "-qm", "Other"])
        try f.git(["mv", "sample.txt", "renamed.txt"]); try f.git(["commit", "-qm", "Rename"])
        let commits = try await f.repo.history(path: "renamed.txt")
        XCTAssertEqual(commits.map(\.subject), ["Rename", "Initial"])
    }
}

final class HistoryPatchTests: XCTestCase {
    private func head(_ f: ActionFixture) throws -> String {
        try f.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    }

    func testUnstagedMoveHasOneRowAndCanBeDiscardedStashedAndStagedWithoutChangingUnrelatedPaths() async throws {
        let f = try ActionFixture()
        try f.initial()
        let before = try f.index()
        let moved = "文 件\t[1].txt"
        try FileManager.default.moveItem(at: f.directory.appendingPathComponent("sample.txt"), to: f.directory.appendingPathComponent(moved))
        try f.write(moved, before + "seven\n")
        var snapshot = try await f.repo.load()
        let change = try XCTUnwrap(snapshot.files.first)
        XCTAssertEqual(snapshot.files.count, 1)
        XCTAssertEqual(change.originalPath, "sample.txt")
        XCTAssertEqual(change.worktreeCode, "R")
        let diff = try await f.repo.diff(for: change, area: .working)
        XCTAssertTrue(diff.rawPatch.contains("rename from"))
        XCTAssertTrue(diff.rawPatch.contains("+seven"))
        let local = try await f.repo.compareDetail(base: head(f), area: .working, snapshot: snapshot)
        XCTAssertEqual(local.files.map(\.originalPath), ["sample.txt"])
        XCTAssertEqual(try f.git(["diff", "--cached", "--name-only"]), "")
        let discarded = try await f.repo.discardFiles([change], expectedFingerprint: snapshot.fingerprint)
        XCTAssertEqual(try f.read("sample.txt"), before)
        XCTAssertThrowsError(try f.read(moved))
        _ = try await f.repo.undo(discarded)
        XCTAssertEqual(try f.read(moved), before + "seven\n")
        snapshot = try await f.repo.load()
        let stash = try await f.repo.stashSelected([moved], message: "move", expectedFingerprint: snapshot.fingerprint)
        XCTAssertEqual(try f.read("sample.txt"), before)
        XCTAssertThrowsError(try f.read(moved))
        _ = try await f.repo.undo(stash)
        snapshot = try await f.repo.load()
        try await f.repo.stage(change, expectedFingerprint: snapshot.fingerprint)
        snapshot = try await f.repo.load()
        let staged = try XCTUnwrap(snapshot.files.first)
        XCTAssertEqual(staged.indexCode, "R")
        let stagedDiff = try await f.repo.diff(for: staged, area: .staged)
        XCTAssertTrue(stagedDiff.rawPatch.contains("rename from"))
        XCTAssertEqual(try f.index(moved), before + "seven\n")
    }

    func testStagingContentAfterStagedMoveLeavesRecreatedOldNameUntracked() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.git(["mv", "sample.txt", "new.txt"])
        try f.write("new.txt", "approved\n")
        try f.write("sample.txt", "unreviewed\n")
        let state = try await f.repo.load()
        let moved = try XCTUnwrap(state.files.first { $0.path == "new.txt" })
        XCTAssertEqual(moved.originalPath, "sample.txt")
        let diff = try await f.repo.diff(for: moved, area: .working)
        XCTAssertTrue(diff.rawPatch.contains("+approved"))
        XCTAssertFalse(diff.rawPatch.contains("unreviewed"))
        try await f.repo.stage(moved, expectedFingerprint: state.fingerprint)
        XCTAssertEqual(try f.index("new.txt"), "approved\n")
        XCTAssertThrowsError(try f.index("sample.txt"))
        XCTAssertEqual(try f.read("sample.txt"), "unreviewed\n")
    }

    func testHistoricalMoveShowsBothPathsAndUsesBothForPickingAndUndo() async throws {
        let f = try ActionFixture()
        try f.initial()
        let base = try head(f)
        try f.git(["switch", "-qc", "feature"])
        try f.git(["mv", "sample.txt", "new.txt"])
        try f.write("other.txt", "other\n")
        try f.git(["add", "other.txt"]); try f.git(["commit", "-qm", "move"])
        let tip = try head(f)
        try f.git(["switch", "-q", "main"])
        let detail = try await f.repo.commitDetail(tip)
        let moved = try XCTUnwrap(detail.files.first { $0.path == "new.txt" })
        XCTAssertEqual(moved.paths, ["sample.txt", "new.txt"])
        let diff = try await f.repo.commitDiff(detail, file: moved)
        XCTAssertTrue(diff.rawPatch.contains("rename from sample.txt"))
        let compared = try await f.repo.compareDetail(base: base, target: tip)
        XCTAssertEqual(compared.files, detail.files)
        let fingerprint = try await f.repo.load().fingerprint
        let plan = try await f.repo.previewPatch(.commits([tip], files: ["new.txt"]), expectedFingerprint: fingerprint)
        XCTAssertNil(plan.blocker)
        XCTAssertEqual(plan.files, [moved])
        let undo = try await f.repo.applyPatch(plan)
        XCTAssertThrowsError(try f.read("sample.txt")); XCTAssertThrowsError(try f.read("other.txt"))
        XCTAssertEqual(try f.read("new.txt"), try f.index())
        _ = try await f.repo.undo(undo)
        XCTAssertEqual(try f.read("sample.txt"), try f.index())
        XCTAssertThrowsError(try f.read("new.txt"))
    }

    func testCodeSearchMatchesLiteralAddedAndRemovedLinesIncludingEqualOccurrenceCounts() async throws {
        let f = try ActionFixture()
        let literal = "arg[0].get(a+b)?"
        try f.initial("sample.txt", "add " + literal + "\n")
        try f.write("sample.txt", "modify " + literal + "\n"); try f.git(["commit", "-qam", "change"])
        let changed = try head(f)
        try f.write("sample.txt", "gone\n"); try f.git(["commit", "-qam", "remove"])
        try f.write("sample.txt", "arg0Xgetaaab\n"); try f.git(["commit", "-qam", literal])
        let result = try await f.repo.history(search: literal, codeSearch: true)
        XCTAssertEqual(result.map(\.subject), ["remove", "change", "Initial"])
        let matches = try await f.repo.matchingCodeFiles(in: changed, search: literal)
        XCTAssertEqual(matches, ["sample.txt"])
        let messages = try await f.repo.history(search: literal)
        XCTAssertEqual(messages.map(\.subject), [literal])
    }

    func testOrderedPickDetectsConflictBeforeWritingAndDoesNotTouchIndexOrUnrelatedChanges() async throws {
        let f = try ActionFixture()
        try f.initial()
        try f.git(["switch", "-qc", "feature"])
        try f.write("sample.txt", "first\n"); try f.git(["commit", "-qam", "first"])
        let first = try head(f)
        try f.write("sample.txt", "second\n"); try f.git(["commit", "-qam", "second"])
        let second = try head(f)
        try f.git(["switch", "-q", "main"])
        try f.write("local.txt", "staged\n"); try f.git(["add", "local.txt"]); try f.write("local.txt", "working\n")
        let before = try f.git(["diff", "--cached"])
        let fingerprint = try await f.repo.load().fingerprint
        let conflict = try await f.repo.previewPatch(.commits([second, first]), expectedFingerprint: fingerprint)
        XCTAssertNotNil(conflict.blocker)
        do { _ = try await f.repo.applyPatch(conflict); XCTFail("Applied conflict") } catch {}
        XCTAssertEqual(try f.read("sample.txt"), try f.index())
        let ordered = try await f.repo.previewPatch(.commits([first, second]), expectedFingerprint: fingerprint)
        XCTAssertNil(ordered.blocker)
        let undo = try await f.repo.applyPatch(ordered)
        XCTAssertEqual(try f.read("sample.txt"), "second\n")
        XCTAssertEqual(try f.read("local.txt"), "working\n")
        XCTAssertEqual(try f.git(["diff", "--cached"]), before)
        let blocked = try await f.repo.previewPatch(.commits([first]), expectedFingerprint: try await f.repo.load().fingerprint)
        XCTAssertNotNil(blocked.blocker)
        _ = try await f.repo.undo(undo)
        XCTAssertEqual(try f.read("sample.txt"), try f.index())
        XCTAssertEqual(try f.git(["diff", "--cached"]), before)
    }

    func testSelectedHunksRoundTripAndRejectStalePreviewWithoutTouchingIndex() async throws {
        let f = try ActionFixture()
        let text = (1...20).map { "line \($0)\n" }.joined()
        try f.initial("sample.txt", text)
        let later = text.replacingOccurrences(of: "line 19", with: "changed 19")
        try f.write("sample.txt", later.replacingOccurrences(of: "line 2\n", with: "changed 2\n"))
        try f.write("new [1].txt", "new\n")
        let state = try await f.repo.load()
        let export = try await f.repo.exportPatch(state.files, area: .working, expectedFingerprint: state.fingerprint)
        let changes = export.parts.filter { $0.path == "sample.txt" }
        XCTAssertEqual(changes.count, 2)
        let names = export.parts.filter { $0.path != "sample.txt" }.map(\.id)
        let last = try XCTUnwrap(changes.last)
        let data = export.data(keeping: Set(names + [last.id]))
        XCTAssertEqual(try f.git(["diff", "--cached"]), "")
        _ = try await f.repo.discardFiles(state.files, expectedFingerprint: state.fingerprint)
        var plan = try await f.repo.previewPatch(.imported(data), expectedFingerprint: try await f.repo.load().fingerprint)
        XCTAssertNil(plan.blocker)
        try f.write("sample.txt", "unrelated editor\n")
        do { _ = try await f.repo.applyPatch(plan); XCTFail("stale") } catch {}
        XCTAssertEqual(try f.read("sample.txt"), "unrelated editor\n")
        try f.write("sample.txt", text)
        plan = try await f.repo.previewPatch(.imported(data), expectedFingerprint: try await f.repo.load().fingerprint)
        let step = try await f.repo.applyPatch(plan)
        XCTAssertEqual(try f.read("sample.txt"), later)
        XCTAssertEqual(try f.read("new [1].txt"), "new\n")
        XCTAssertEqual(try f.git(["diff", "--cached"]), "")
        _ = try await f.repo.undo(step)
        XCTAssertEqual(try f.read("sample.txt"), text)
        XCTAssertThrowsError(try f.read("new [1].txt"))
    }

    func testImportCannotEscapeProjectOrWriteThroughLinkedDirectory() async throws {
        let f = try ActionFixture()
        try f.initial()
        try FileManager.default.createSymbolicLink(at: f.directory.appendingPathComponent("link"), withDestinationURL: f.home)
        let state = try await f.repo.load()
        for path in ["../escape", ".git/config", "link/escape"] {
            let data = Data("diff --git a/\(path) b/\(path)\nnew file mode 100644\n--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1 @@\n+unsafe\n".utf8)
            do {
                let plan = try await f.repo.previewPatch(.imported(data), expectedFingerprint: state.fingerprint)
                XCTAssertNotNil(plan.blocker)
                do { _ = try await f.repo.applyPatch(plan); XCTFail("applied unsafe patch") } catch {}
            } catch {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.home.appendingPathComponent("escape").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.deletingLastPathComponent().appendingPathComponent("escape").path))
        XCTAssertEqual(try f.git(["diff", "--cached"]), "")
    }

    func testReflogRecoveryMakesAnIndependentBranchAndRefusesExistingNames() async throws {
        let f = try ActionFixture()
        try f.initial()
        let original = try head(f)
        try f.write("sample.txt", "lost\n"); try f.git(["commit", "-qam", "lost"])
        let lost = try head(f)
        try f.git(["reset", "--hard", original])
        let rows = try await f.repo.recentRefChanges()
        XCTAssertTrue(rows.contains { $0.commit == lost && $0.subject == "lost" })
        let fingerprint = try await f.repo.load().fingerprint
        try await f.repo.createBranch("codex/recovered", at: lost, expectedFingerprint: fingerprint)
        do { try await f.repo.createBranch("codex/recovered", at: original, expectedFingerprint: fingerprint); XCTFail("overwrote branch") } catch {}
        XCTAssertEqual(try f.git(["show", "codex/recovered:sample.txt"]), "lost\n")
        XCTAssertEqual(try head(f), original)
        XCTAssertEqual(try f.read("sample.txt"), try f.index())
    }
}
