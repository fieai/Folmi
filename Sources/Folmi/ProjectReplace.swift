import SwiftUI
import FolmiCore

extension FolmiModel {
    func replaceSearchHits(_ result: ProjectSearchResult, selected: Set<String>, replacement: String) throws {
        guard !busy, let repository, let workspace = editorWorkspace, let snapshot,
              result.id == projectSearchResult?.id, projectSearchQuery == result.query, searchCaseSensitive == result.caseSensitive else {
            throw FolmiError.staleSnapshot
        }
        let paths = Set(result.hits.filter { selected.contains($0.id) }.map(\.path))
        try workspace.checkReplacementDrafts(paths)
        let root = workspace.root, fingerprint = snapshot.fingerprint
        mutateUndoable("替换 \(paths.count) 个文件中的 \(selected.count) 处文字", after: { [weak self] in
            if let self, self.showProjectSearch { self.performProjectSearch() }
        }) { [weak self] in
            let files = try await Task.detached(priority: .userInitiated) {
                try EditorWorkspace.prepareReplacements(root: root, result: result, selected: selected, replacement: replacement)
            }.value
            let current = try await repository.load(refreshMonitorIndex: false)
            guard current.fingerprint == fingerprint, self?.editorWorkspace === workspace, self?.projectSearchResult?.id == result.id else {
                throw FolmiError.staleSnapshot
            }
            try workspace.checkReplacementDrafts(paths)
            let undo = try await Task.detached(priority: .userInitiated) {
                try EditorWorkspace.applyReplacements(root: root, files: files)
            }.value
            return (undo, files.map(\.path).joined(separator: "\n"))
        }
    }
}

struct ProjectReplaceSheet: View {
    let model: FolmiModel
    @ObservedObject var workspace: EditorWorkspace
    let result: ProjectSearchResult
    @State private var replacement = ""
    @State private var selected: Set<String> = []
    @State private var confirming = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var blocked: Set<String> { Set(workspace.documents.filter(\.isDirty).map(\.id)) }
    private var paths: Set<String> { Set(result.hits.filter { selected.contains($0.id) }.map(\.path)) }

    var body: some View {
        let disabled = blocked
        let available = result.hits.filter { !disabled.contains($0.path) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("替换「\(result.query)」").font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("已选 \(selected.count) 处 · \(paths.count) 个文件").foregroundStyle(.secondary)
            }
            HStack {
                TextField("替换为，留空会删除所选文字", text: $replacement).themedTextField()
                Button("全选") { selected = Set(available.map(\.id)) }
                Button("清空") { selected.removeAll() }
            }
            if result.isTruncated {
                Text("搜索结果不完整，只会替换这里列出并勾选的内容。").foregroundStyle(.orange).font(.caption)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(result.hits) { hit in
                        Toggle(isOn: Binding(get: { selected.contains(hit.id) }, set: { value in
                            if value { selected.insert(hit.id) } else { selected.remove(hit.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(hit.path) · 第 \(hit.line) 行 · 第 \(hit.column) 列")
                                    .font(.caption).foregroundStyle(.secondary)
                                if disabled.contains(hit.path) {
                                    Text("有未保存的内容。请保存后重新搜索。").font(.caption)
                                } else {
                                    preview(hit, inserted: nil).foregroundStyle(.red)
                                    preview(hit, inserted: replacement).foregroundStyle(.green)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.toggleStyle(.checkbox).disabled(disabled.contains(hit.path)).padding(.vertical, 7)
                        Divider()
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Text("只改工作区，不会暂存。可按 ⌥⌘Z 撤销。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(replacement.isEmpty ? "删除所选文字…" : "替换所选文字…") { confirming = true }
                    .buttonStyle(.folmiProminent)
                    .disabled(selected.isEmpty || model.busy || !paths.isDisjoint(with: disabled))
            }
        }.padding(18).frame(minWidth: 650, idealWidth: 780, minHeight: 450, idealHeight: 560)
        .onChange(of: disabled) { _, _ in selected.formIntersection(result.hits.filter { !blocked.contains($0.path) }.map(\.id)) }
        .alert("确认修改 \(paths.count) 个文件？", isPresented: $confirming) {
            Button(replacement.isEmpty ? "删除所选文字" : "替换", role: .destructive) {
                do {
                    try model.replaceSearchHits(result, selected: selected, replacement: replacement)
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将直接写入工作区的 \(selected.count) 处位置。若文件有变化，会停止替换。可按 ⌥⌘Z 撤销。")
        }
    }

    private func preview(_ hit: ProjectSearchHit, inserted: String?) -> some View {
        let context = hit.context.first { $0.line == hit.line }
        let original = context?.text ?? ""
        var result = AttributedString(original)
        if let match = context?.match, let range = Range(match, in: original) {
            let segment = inserted ?? String(original[range])
            var changed = AttributedString(segment.isEmpty ? "〔删除〕" : segment)
            changed.inlinePresentationIntent = .stronglyEmphasized
            result = AttributedString(String(original[..<range.lowerBound])) + changed + AttributedString(String(original[range.upperBound...]))
        } else if let inserted { result = AttributedString(inserted.isEmpty ? "〔删除〕" : inserted) }
        return Text(result).font(.system(.body, design: .monospaced)).textSelection(.enabled)
    }
}
