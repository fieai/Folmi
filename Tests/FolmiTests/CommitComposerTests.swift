import AppKit
import XCTest
@testable import Folmi
@testable import FolmiCore

final class CommitComposerTests: XCTestCase {
    @MainActor
    func testPaneFocusHandsTheOpenComposerItsKeyboardInput() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 500))
        let table = NSTableView(frame: NSRect(x: 0, y: 150, width: 420, height: 350))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file")))
        let message = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        root.addSubview(table); root.addSubview(message)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let tracker = PaneFocusTracker()
        tracker.register(root, for: .changes)

        tracker.makeFirstResponder(.changes)
        XCTAssertTrue(window.firstResponder === table)
        tracker.makeFirstResponder(.changes, preferCommitEditor: true)
        XCTAssertTrue(window.firstResponder === message)
        message.insertText("12345", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(message.string, "12345")
    }

    @MainActor
    func testShortcutRevealsAnUnseenDraftInsteadOfCommittingIt() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let model = FolmiModel(store: WorkspaceStore(url: demo.root.deletingLastPathComponent().appendingPathComponent("workspace.json")))
        let repository = GitRepository(url: demo.root, environment: demo.environment)
        model.repository = repository
        model.repositoryURL = demo.root
        model.snapshot = try await repository.load()
        model.draftMessage = "Generated message not yet read"
        model.paneLayout.sideTab = .files
        model.paneLayout.close(.changes)
        model.paneLayout.close(.editor)
        let head = try await repository.currentHead()

        model.handleCommitShortcut()

        XCTAssertTrue(model.showCommitComposer)
        XCTAssertEqual(model.paneFocusRequest?.prefersCommitEditor, true)
        XCTAssertEqual(model.paneLayout.sideTab, .changes)
        XCTAssertTrue(model.paneLayout.isShown(.changes))
        XCTAssertTrue(model.paneLayout.isShown(.editor))
        XCTAssertNotNil(model.commitPreviewOrigin)
        XCTAssertEqual(model.area, .staged)
        XCTAssertEqual(model.selectedFileID, "README.md")
        XCTAssertEqual(model.draftMessage, "Generated message not yet read")
        XCTAssertFalse(model.busy)
        let after = try await repository.currentHead()
        XCTAssertEqual(after, head)
    }

    @MainActor
    func testCommitPreviewKeepsIndexSeparateFromDiskAndReturnsToDraft() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let model = FolmiModel(store: WorkspaceStore(url: demo.root.deletingLastPathComponent().appendingPathComponent("workspace.json")))
        let repository = GitRepository(url: demo.root, environment: demo.environment)
        let state = try await repository.load()
        model.repository = repository
        model.repositoryURL = demo.root
        model.snapshot = state
        let readme = try XCTUnwrap(state.files.first { $0.path == "README.md" })
        let staged = try await model.displayDiff(readme, area: .staged)
        let working = try await model.displayDiff(readme, area: .working)
        model.commitCheck = try await FolmiModel.checkStaged(repository, root: demo.root, paths: [readme.path], fingerprint: state.fingerprint)
        model.selectFiles([readme.id], in: .working)
        let selectedLine = try XCTUnwrap(working.hunks.first?.lines.first { $0.kind == .addition })
        model.toggleLine(selectedLine.id, in: working)
        model.content = .editor
        model.draftMessage = "仅提交已暂存的部分"

        model.prepareCommitComposer()
        XCTAssertEqual(model.commitPreviewFiles(in: .staged).map(\.path), [readme.path])
        XCTAssertEqual(Set(model.commitPreviewFiles(in: .working).map(\.path)), ["README.md", "Sources/Greeting.swift", "Notes.txt"])
        let first = try XCTUnwrap(model.commitPreviewDiff)
        XCTAssertEqual(first.area, .staged)
        XCTAssertEqual(first.rawPatch, staged.rawPatch)
        XCTAssertTrue(first.rawPatch.contains("这一行已经暂存"))
        XCTAssertFalse(first.rawPatch.contains("这一行仍在工作区"))
        XCTAssertNotNil(model.unreviewedStaged[readme.path])
        model.previewCommit(in: .working)
        XCTAssertEqual(model.selectedFileID, readme.path)
        XCTAssertEqual(model.commitPreviewDiff?.rawPatch, working.rawPatch)
        XCTAssertTrue(working.rawPatch.contains("这一行仍在工作区"))

        model.previewCommit(in: .staged, path: readme.path, revealUnreviewed: true)
        XCTAssertEqual(model.commitPreviewDiff?.area, .staged)
        XCTAssertEqual(model.commitPreviewHunkID, staged.hunks.first?.id)
        model.fileDiff = working
        XCTAssertNil(model.commitPreviewDiff, "a pending switch must never label a disk diff as staged")
        model.fileDiff = staged.bound(to: "old")
        XCTAssertNil(model.commitPreviewDiff)
        model.fileDiff = staged
        model.acceptFile(try XCTUnwrap(model.commitPreviewDiff))
        XCTAssertNil(model.unreviewedStaged[readme.path])
        XCTAssertNil(model.commitPreviewHunkID)
        model.diffCache.removeAll()
        model.closeCommitPreview()
        XCTAssertTrue(model.diffLoading, "exercise the asynchronous return after a cache miss")
        let deadline = Date().addingTimeInterval(8)
        while model.diffLoading && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(model.diffLoading)
        XCTAssertEqual(model.selectedLines[readme.path], [selectedLine.id])
        XCTAssertNil(model.commitPreviewOrigin)
        XCTAssertEqual(model.content, .editor)
        XCTAssertEqual(model.area, .working)
        XCTAssertEqual(model.selectedFileIDs, [readme.id])
        XCTAssertTrue(model.showCommitComposer)
        XCTAssertEqual(model.draftMessage, "仅提交已暂存的部分")
        let after = try await repository.load()
        XCTAssertEqual(after.fingerprint, state.fingerprint)
    }

    @MainActor
    func testUnreviewedPreviewSkipsAcceptedHunksAndDoesNotAcceptOnOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FolmiModel(store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")))
        let file = FileChange(path: "partial.txt", indexCode: "M", worktreeCode: "M")
        let hunks = [
            DiffHunk(id: "first", header: "@@ -1 +1 @@", lines: [DiffLine(id: 1, text: "one", kind: .addition)]),
            DiffHunk(id: "next", header: "@@ -20 +20 @@", lines: [DiffLine(id: 2, text: "two", kind: .addition)])
        ]
        let diff = FileDiff(file: file, area: .staged, rawPatch: "", hunks: hunks, fingerprint: UUID().uuidString,
                            isPartialSupported: true, notice: nil).bound(to: "state")
        model.snapshot = RepositorySnapshot(root: root, branch: "main", head: "abc", files: [file],
                                            commits: [], branches: [], remotes: [], fingerprint: "state")
        model.storeDiff(diff, fingerprint: "state")
        model.markSeen(hunks[0], in: diff)
        model.prepareCommitComposer()
        XCTAssertNil(model.commitPreviewHunkID)
        model.previewCommit(in: .staged, path: file.path, revealUnreviewed: true)
        XCTAssertEqual(model.commitPreviewHunkID, "next")
        XCTAssertFalse(model.isSeen(hunks[1], in: diff))
        model.previewCommit(in: .working)
        XCTAssertNil(model.commitPreviewHunkID)
    }

    @MainActor
    func testAmendPreviewWithEmptyIndexDoesNotShowWorkingOrConflictedFilesAsStaged() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FolmiModel(store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")))
        let working = FileChange(path: "edit.txt", indexCode: ".", worktreeCode: "M")
        let conflict = FileChange(path: "conflict.txt", indexCode: "U", worktreeCode: "U")
        model.snapshot = RepositorySnapshot(root: root, branch: "main", head: "abc", files: [working, conflict],
                                            commits: [], branches: [], remotes: [], fingerprint: "state")
        model.amendLast = true
        model.draftMessage = "修改说明"
        model.prepareCommitComposer()
        XCTAssertTrue(model.commitPreviewFiles(in: .staged).isEmpty)
        XCTAssertEqual(model.commitPreviewFiles(in: .working), [working])
        XCTAssertNil(model.selectedFileID)
        XCTAssertNil(model.commitPreviewDiff)
        XCTAssertFalse(model.canCommit)
        model.previewCommit(in: .working)
        XCTAssertEqual(model.selectedFileID, working.id)
        model.showContent(.diff)
        XCTAssertNil(model.commitPreviewOrigin)
        XCTAssertEqual(model.draftMessage, "修改说明")
    }
}
