import AppKit
import SwiftUI
import FolmiCore

/// A slice of the ordinary editor document. Switching away from the diff leaves
/// the draft in the tab, and the usual disk-change and quit checks still apply.
@MainActor @Observable
final class InlineDiffEdit {
    let workspace: EditorWorkspace
    let diff: FileDiff
    let hunkID: String?
    let left: String
    let startLine: Int
    let focusLine: Int
    private let prefix: String
    private let suffix: String
    private let original: String
    private var revision: UUID
    private(set) var text: String
    private(set) var problem: String?
    @ObservationIgnored private weak var viewport: NSScrollView?

    var path: String { diff.file.path }
    var document: EditorDocument? { workspace.documents.first { $0.id == path } }
    var current: Bool { document?.textRevision == revision }
    var changed: Bool { current && document?.isDirty == true }

    init(workspace: EditorWorkspace, diff: FileDiff, hunk: DiffHunk?, line: Int?) throws {
        guard diff.area == .working, diff.canEditPoint, !diff.file.isSubmodule, diff.snapshotFingerprint != nil,
              hunk != nil || diff.file.isUntracked else { throw FolmiError.unsupported("这里只能编辑工作区的文本。") }
        let path = diff.file.path
        guard !workspace.documents.contains(where: { $0.id == path && $0.isDirty }) else { throw FileEditorError.unsavedChanges }
        try workspace.open(path: path, asText: true)
        guard let document = workspace.documents.first(where: { $0.id == path }), document.preview == nil else {
            throw FileEditorError.unsupportedText
        }
        self.workspace = workspace
        self.diff = diff
        self.hunkID = hunk?.id
        revision = document.textRevision
        original = document.text
        if let hunk {
            let rows = DiffAlignment.rows(in: hunk)
            let numbers = rows.compactMap { $0.new?.lineNumber }
            let first = numbers.first ?? 1
            let last = numbers.last ?? 0
            let lines = GutterDiff.lines(document.text)
            guard first > 0, last <= lines.count, last >= first - 1,
                  !numbers.isEmpty || lines.isEmpty,
                  DiffEditPoint(line: first, hunk: hunk).matches(document.text) else { throw FolmiError.staleSnapshot }
            prefix = lines[..<(first - 1)].joined()
            suffix = lines[last...].joined()
            text = lines[(first - 1)..<last].joined()
            left = rows.compactMap { row in
                guard let cell = row.old, cell.lineNumber != nil else { return nil }
                return cell.line.text.hasSuffix("\r") ? String(cell.line.text.dropLast()) : cell.line.text
            }.joined(separator: "\n")
            startLine = first
            focusLine = max(1, (line ?? DiffEditPoint.inHunk(hunk)?.line ?? first) - first + 1)
        } else {
            guard EditorWorkspace.readerText(Data(diff.rawPatch.utf8)) == document.text else { throw FolmiError.staleSnapshot }
            prefix = ""; suffix = ""; text = document.text; left = ""; startLine = 1; focusLine = line ?? 1
        }
    }

    func update(_ newText: String) {
        guard current else { return }
        // A line outside the visible range must not be joined to the edited text.
        let boundary = !suffix.isEmpty && !newText.isEmpty && newText.utf8.last != 10 ? "\n" : ""
        workspace.updateText(id: path, text: prefix + newText + boundary + suffix)
        if let document { revision = document.textRevision }
        text = newText
    }

    func cancel() {
        if changed { workspace.updateText(id: path, text: original) }
    }

    func focus(_ editor: NSTextView) {
        guard let window = editor.window else { return }
        viewport = editor.enclosingScrollView?.superview?.enclosingScrollView
        let selection = EditorTextPosition.range(line: focusLine, column: 1, in: text)
        editor.setSelectedRange(selection)
        window.makeFirstResponder(editor)
        editor.scrollRangeToVisible(selection)
    }

    func save(model: FolmiModel, done: @escaping () -> Void) {
        guard let repository = model.repository, model.editorWorkspace === workspace, changed, !model.busy else { return }
        let scroll = viewport
        let origin = scroll?.contentView.bounds.origin
        let savedRevision = revision
        problem = nil
        model.mutateUndoable("原地编辑 " + (path as NSString).lastPathComponent, succeeded: done, after: { [weak scroll] in
            guard let scroll, let origin, scroll.window != nil else { return }
            DispatchQueue.main.async { [weak scroll] in
                guard let scroll else { return }
                scroll.layoutSubtreeIfNeeded()
                let clip = scroll.contentView
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
            }
        }) { [self] in
            do {
                let undo = try await repository.captureDiffEdit(diff)
                guard current, revision == savedRevision, model.editorWorkspace === workspace else { throw FolmiError.staleSnapshot }
                try workspace.save(id: path)
                return (undo, "已保存到工作区，暂存区不动。⌥⌘Z 可撤销。")
            } catch { problem = error.localizedDescription; throw error }
        }
    }
}

struct InlineDiffRows: View {
    let edit: InlineDiffEdit
    let model: FolmiModel
    let height: CGFloat
    let done: () -> Void
    @ObservedObject var workspace: EditorWorkspace
    @State private var confirmCancel = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("工作区 · 从第 \(edit.startLine) 行开始").lineLimit(1)
                Spacer()
                if edit.current {
                    Button("取消") { if edit.changed { confirmCancel = true } else { done() } }
                    Button("保存") { edit.save(model: model, done: done) }
                        .buttonStyle(.folmiProminent).disabled(!edit.changed).help("保存到工作区（⌘S）")
                        .accessibilityIdentifier("inline-diff-save")
                } else {
                    Text("编辑器内容已变，请重新打开。").foregroundStyle(.secondary)
                    Button("关闭") { done() }
                }
            }.controlSize(.small).padding(.horizontal, 10).frame(height: 32)
            if let problem = edit.problem { Text(problem).foregroundStyle(ThemeColor(token: .modified)).textSelection(.enabled) }
            HStack(spacing: 0) {
                ReadOnlyCodeText(text: edit.left)
                Divider()
                CodeDraftEditor(text: Binding(get: { edit.text }, set: edit.update), identifier: "inline-diff-editor",
                                ready: edit.focus, save: { edit.save(model: model, done: done) })
                    .disabled(!edit.current)
                    .overlay(Rectangle().stroke(ThemeColor(token: .accent, opacity: 0.6)))
            }.frame(height: max(100, height))
        }
        .disabled(model.busy)
        .alert("放弃这次原地编辑？", isPresented: $confirmCancel) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { edit.cancel(); done() }
        }
    }
}
