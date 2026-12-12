import SwiftUI
import FolmiCore

struct EditorDraftMerge: Equatable, Sendable {
    let text: String
    let conflicts: Int
    static let markers = ["<<<<<<< 我的草稿（Folmi）", "======= 磁盘版本（Folmi）", ">>>>>>> 选择结束（Folmi）"]
    static func unresolved(_ text: String) -> Bool { markers.contains(where: text.contains) }

    private struct Edit {
        let range: Range<Int>
        let lines: [String]
        let draft: Bool
    }

    /// Cluster edits in base coordinates. An insertion on the boundary of a replacement stays independent.
    init(base: String, disk: String, draft: String) {
        let old = GutterDiff.lines(base)
        func edits(_ text: String, draft: Bool) -> [Edit] {
            let new = GutterDiff.lines(text)
            return LineDiff.changes(old: old, new: new).map { Edit(range: $0.old, lines: Array(new[$0.new]), draft: draft) }
        }
        let changes = (edits(disk, draft: false) + edits(draft, draft: true)).sorted {
            ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound)
        }
        var result = "", count = 0, cursor = 0, index = 0
        while index < changes.count {
            let first = index
            let start = changes[first].range.lowerBound
            var end = changes[first].range.upperBound
            index += 1
            while index < changes.count {
                let next = changes[index].range
                guard next.lowerBound < end || (next.isEmpty && start == next.lowerBound) else { break }
                end = max(end, next.upperBound)
                index += 1
            }
            result += old[cursor..<start].joined()
            func replacement(draft: Bool) -> String? {
                let edits = changes[first..<index].filter { $0.draft == draft }
                guard !edits.isEmpty else { return nil }
                var value = "", position = start
                for edit in edits {
                    value += old[position..<edit.range.lowerBound].joined() + edit.lines.joined()
                    position = edit.range.upperBound
                }
                return value + old[position..<end].joined()
            }
            let ours = replacement(draft: true), theirs = replacement(draft: false)
            if let ours, let theirs, !ours.utf8.elementsEqual(theirs.utf8) {
                count += 1
                for (marker, part) in zip(Self.markers, [ours, theirs, ""]) {
                    if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
                    result += marker + "\n" + part
                }
            } else { result += ours ?? theirs ?? "" }
            cursor = end
        }
        text = result + old[cursor...].joined()
        conflicts = count
    }
}

struct EditorDraftMergePane: View {
    let workspace: EditorWorkspace
    let conflict: EditorSaveConflict
    let merge: EditorDraftMerge
    let done: () -> Void
    @State private var result: String
    @State private var confirming = false
    @State private var error: String?

    init(workspace: EditorWorkspace, conflict: EditorSaveConflict, merge: EditorDraftMerge, done: @escaping () -> Void) {
        self.workspace = workspace
        self.conflict = conflict
        self.merge = merge
        self.done = done
        _result = State(initialValue: merge.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("合并结果 · 可编辑").font(.subheadline.weight(.semibold))
            if merge.conflicts > 0 && EditorDraftMerge.unresolved(result) {
                Text("有 \(merge.conflicts) 处改到了同一位置。请编辑下方结果，保留需要的内容并移除 Folmi 标记。")
                    .foregroundStyle(.orange).font(.caption)
            } else {
                Text("已合并不重叠的改动。先放入编辑器检查，按 ⌘S 才会写入磁盘。").font(.caption).foregroundStyle(.secondary)
            }
            CodeDraftEditor(text: $result, identifier: "external-merge-result")
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("复制合并结果") { FileActionsMenu.copy(result) }
                Spacer()
                Button("放入编辑器…") { confirming = true }
                    .disabled(EditorDraftMerge.unresolved(result) || result.utf8.count > 2 * 1_024 * 1_024)
            }
        }
        .alert("用合并结果替换当前草稿？", isPresented: $confirming) {
            Button("放入编辑器") {
                do { try workspace.acceptMerge(conflict, text: result); done() }
                catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("不会写入磁盘。继续编辑或保存之前，可在「更多」里撤回合并。") }
    }
}
