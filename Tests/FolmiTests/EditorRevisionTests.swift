import FolmiCore
import XCTest
@testable import Folmi

@MainActor
final class EditorRevisionTests: XCTestCase {
    private var root: URL!
    private var project: URL!
    private var workspace: EditorWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-editor-workflows-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        workspace = EditorWorkspace(root: project)
        workspace.history = EditorHistory(root: project, directory: root.appendingPathComponent("private"))
    }

    override func tearDownWithError() throws {
        workspace = nil
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func file(_ path: String, _ text: String) throws -> URL {
        let url = project.appendingPathComponent(path)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    func testFileComparisonUsesDraftAndRejectsLinksAndClipboardErrors() throws {
        let file = try file("a.txt", "old")
        try workspace.open(path: "a.txt")
        workspace.updateText(id: "a.txt", text: "draft")
        let side = try workspace.comparisonSide(path: "a.txt")
        guard case .text(let value) = side.content else { return XCTFail() }
        XCTAssertEqual(value, "draft")
        XCTAssertEqual(try String(contentsOf: file), "old")
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("link"), withDestinationURL: file)
        XCTAssertThrowsError(try workspace.comparisonSide(path: "link"))
        XCTAssertThrowsError(try workspace.comparisonSide(path: "../outside"))
        XCTAssertThrowsError(try EditorComparison.clipboard(path: "a.txt", source: "", selection: true, clipboard: nil))
        let match = try EditorComparison.clipboard(path: "a.txt", source: "片段", selection: true, clipboard: "剪贴板\r\n")
        guard case .text(let copy) = match.second.content else { return XCTFail() }
        XCTAssertEqual(copy, "剪贴板\n")
        XCTAssertTrue(match.first.title.contains("选区"))
    }

    func testHistoryIsPrivateOptionalBoundedAndRestoresOnlyToDraft() throws {
        let url = try file("a.txt", "old")
        try workspace.open(path: "a.txt")
        workspace.updateText(id: "a.txt", text: "new")
        try workspace.saveSelected()
        XCTAssertFalse(workspace.history.persists("a.txt"))
        XCTAssertEqual(try workspace.history.versions("a.txt").map(\.text), ["new", "old"])
        try workspace.history.setPersistent(true, path: "a.txt")
        let directory = root.appendingPathComponent("private")
        let history = EditorHistory(root: project, directory: directory)
        let saved = try XCTUnwrap(history.versions("a.txt").last)
        XCTAssertEqual(saved.text, "old")
        let copy = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(copy.lastPathComponent.contains("a.txt"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: project.path), ["a.txt"])
        let initial = try XCTUnwrap(workspace.selectedDocument)
        workspace.updateText(id: "a.txt", text: "pending")
        XCTAssertThrowsError(try workspace.restoreHistory(initial, version: saved))
        try workspace.restoreHistory(XCTUnwrap(workspace.selectedDocument), version: saved)
        XCTAssertEqual(workspace.selectedDocument?.text, "old")
        XCTAssertEqual(try String(contentsOf: url), "new")
        workspace.undoDraftChange(try XCTUnwrap(workspace.selectedDocument))
        XCTAssertEqual(workspace.selectedDocument?.text, "pending")
        try history.setPersistent(false, path: "a.txt")
        XCTAssertFalse(history.persists("a.txt"))
        for index in 0..<30 { try history.saved(path: "a.txt", before: String(index), after: String(index + 1)) }
        XCTAssertEqual(try history.versions("a.txt").count, 20)
        try history.clear("a.txt")
        XCTAssertTrue(try history.versions("a.txt").isEmpty)
    }

    func testMergeDetectsOverlapsAndKeepsIndependentEdits() {
        let clean = EditorDraftMerge(base: "a\nb\nc\n", disk: "A\nb\nc\n", draft: "a\nb\nC\n")
        XCTAssertEqual(clean.conflicts, 0)
        XCTAssertEqual(clean.text, "A\nb\nC\n")
        let same = EditorDraftMerge(base: "a\n", disk: "1\na\n", draft: "1\na\n")
        XCTAssertEqual(same.conflicts, 0)
        XCTAssertEqual(same.text, "1\na\n")
        let overlap = EditorDraftMerge(base: "a\n", disk: "x\na\n", draft: "y\na\n")
        XCTAssertEqual(overlap.conflicts, 1)
        XCTAssertTrue(EditorDraftMerge.unresolved(overlap.text))
        XCTAssertTrue(overlap.text.contains("x\n"))
        XCTAssertTrue(overlap.text.contains("y\n"))
    }

    func testMergeKeepsDraftAndRejectsASecondExternalChange() throws {
        let url = try file("a.txt", "a\nb\n")
        try workspace.open(path: "a.txt")
        workspace.updateText(id: "a.txt", text: "a\nB\n")
        try file("a.txt", "A\nb\n")
        XCTAssertThrowsError(try workspace.saveSelected())
        let conflict = try XCTUnwrap(workspace.saveConflict(for: "a.txt"))
        XCTAssertEqual(conflict.base, "a\nb\n")
        try file("a.txt", "\u{FEFF}A\r\nb\r\n")
        XCTAssertThrowsError(try workspace.acceptMerge(conflict, text: "A\nB\n"))
        XCTAssertEqual(workspace.selectedDocument?.text, "a\nB\n")
        let fresh = try XCTUnwrap(workspace.saveConflict(for: "a.txt"))
        try workspace.acceptMerge(fresh, text: "A\nB\n")
        XCTAssertEqual(try Data(contentsOf: url), Data("\u{FEFF}A\r\nb\r\n".utf8))
        workspace.undoDraftChange(try XCTUnwrap(workspace.selectedDocument))
        XCTAssertEqual(workspace.selectedDocument?.text, "a\nB\n")
        XCTAssertThrowsError(try workspace.saveSelected())
        try workspace.acceptMerge(fresh, text: "A\nB\n")
        try workspace.saveSelected()
        XCTAssertEqual(try Data(contentsOf: url), Data("\u{FEFF}A\r\nB\r\n".utf8))
    }

    func testStructuredDiffNestedFieldsTypesListsAndFallback() throws {
        let json = try XCTUnwrap(StructuredDifference.compare(before: #"{"b":true,"a":{"v":["1",2]}}"#,
            after: #"{"a":{"v":[1,2]},"b":1}"#, oldPath: "old.json", newPath: "new.json"))
        XCTAssertEqual(json.map(\.path), ["$.a.v[0]", "$.b"])
        XCTAssertEqual(json.first?.before, "\"1\"")
        XCTAssertEqual(json.first?.after, "1")
        let yaml = try XCTUnwrap(StructuredDifference.compare(before: "app:\n  - name: demo\n    port: 1\n",
            after: "app:\n  - name: demo\n    port: 2\n", oldPath: "old.yaml", newPath: "new.yml"))
        XCTAssertEqual(yaml.map(\.path), ["$.app[0].port"])
        XCTAssertNil(StructuredDifference.compare(before: "a: &id 1", after: "a: *id", oldPath: "o.yml", newPath: "n.yml"))
        XCTAssertNil(StructuredDifference.compare(before: "{", after: "{}", oldPath: "o.json", newPath: "n.json"))
    }

    func testReplacePreservesRawAndNormalizedSearchOffsetsAndRejectsDrafts() throws {
        let original = "\u{FEFF}😀 token Token\r\nToken 中文\r\n"
        let one = try file("a.txt", original)
        let two = try file("b.txt", original)
        try workspace.open(path: "b.txt")
        let doc = try XCTUnwrap(workspace.selectedDocument)
        var result = try ProjectTextSearch.search(root: project, paths: ["a.txt", "b.txt"], query: "token", openDocuments: ["b.txt": doc.text])
        result.openFingerprints[doc.id] = doc.fingerprint
        let selected = Set(result.hits.filter { $0.line == 2 || $0.column == 4 }.map(\.id))
        XCTAssertEqual(selected.count, 4)
        let files = try EditorWorkspace.prepareReplacements(root: project, result: result, selected: selected, replacement: "替换")
        workspace.updateText(id: "b.txt", text: "draft")
        XCTAssertThrowsError(try workspace.checkReplacementDrafts(["b.txt"]))
        workspace.updateText(id: "b.txt", text: doc.text)
        let undo = try EditorWorkspace.applyReplacements(root: project, files: files)
        for url in [one, two] {
            XCTAssertEqual(try Data(contentsOf: url), Data("\u{FEFF}😀 替换 Token\r\n替换 中文\r\n".utf8))
        }
        guard case .worktree(let saved) = undo else { return XCTFail() }
        XCTAssertEqual(saved.map(\.data), [Data(original.utf8), Data(original.utf8)])
    }

    func testReplaceChecksAllFilesAndRollsBackIfChangedAfterPreview() throws {
        let first = try file("a.txt", "token")
        try file("b.txt", "token")
        let result = try ProjectTextSearch.search(root: project, paths: ["a.txt", "b.txt"], query: "token")
        let selected = Set(result.hits.map(\.id))
        let files = try EditorWorkspace.prepareReplacements(root: project, result: result, selected: selected, replacement: "replace")
        let second = try file("b.txt", "token later")
        XCTAssertThrowsError(try EditorWorkspace.prepareReplacements(root: project, result: result, selected: selected, replacement: "replace"))
        XCTAssertThrowsError(try EditorWorkspace.applyReplacements(root: project, files: files))
        XCTAssertEqual(try String(contentsOf: first), "token")
        XCTAssertEqual(try String(contentsOf: second), "token later")
        try FileManager.default.removeItem(at: second)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: first)
        XCTAssertThrowsError(try EditorWorkspace.prepareReplacements(root: project, result: result, selected: selected, replacement: "replace"))
        XCTAssertEqual(try String(contentsOf: first), "token")
    }

    func testEndingSearchFieldEditingKeepsReplacementPreviewUntilQueryChanges() throws {
        try file("a.txt", "PENDING_QA")
        let model = FolmiModel(store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")))
        defer { model.cancelProjectSearch() }
        let result = try ProjectTextSearch.search(root: project, paths: ["a.txt"], query: "PENDING_QA")
        model.projectSearchQuery = result.query
        model.showProjectSearch = true
        model.projectSearchResult = result

        // Ending text entry can commit the same value again when the replacement sheet takes focus.
        model.projectSearchQuery = result.query
        XCTAssertEqual(model.projectSearchResult?.id, result.id)
        XCTAssertFalse(model.projectSearching)

        model.projectSearchQuery = "PENDING"
        XCTAssertNil(model.projectSearchResult)
        XCTAssertTrue(model.projectSearching)
    }

    func testProjectReplaceAndUndoInDemoRepository() async throws {
        let demo = try await DemoRepository.create()
        defer { try? FileManager.default.removeItem(at: demo.root.deletingLastPathComponent()) }
        let url = demo.root.appendingPathComponent("example-replacements.txt")
        let before = "alpha alpha\n"
        try Data(before.utf8).write(to: url)
        let model = FolmiModel(store: WorkspaceStore(url: root.appendingPathComponent("workspace.json")))
        defer { _ = model.prepareToQuit() }
        func waitForModel() async throws {
            for _ in 0..<600 {
                if !model.busy { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting for demo model")
        }
        model.open(demo.root, environment: demo.environment, demo: true)
        try await waitForModel()
        let result = try ProjectTextSearch.search(root: demo.root, paths: [url.lastPathComponent], query: "alpha")
        model.projectSearchQuery = result.query
        model.projectSearchResult = result
        try model.replaceSearchHits(result, selected: [try XCTUnwrap(result.hits.last?.id)], replacement: "beta")
        try await waitForModel()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try String(contentsOf: url), "alpha beta\n")
        model.undoGitOperation()
        try await waitForModel()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try String(contentsOf: url), before)
    }
}
