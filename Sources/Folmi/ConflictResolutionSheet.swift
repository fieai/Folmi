import SwiftUI
import FolmiCore

struct ConflictResolution: Identifiable {
    let path: String
    let file: ConflictFile
    let fingerprint: String
    let rebase: Bool
    var id: String { path }
}

struct ConflictResolutionSheet: View {
    let model: FolmiModel
    let request: ConflictResolution
    @Environment(\.dismiss) private var dismiss
    @State private var position = 0
    @State private var results: [Int: String] = [:]
    @State private var confirmSave = false
    @State private var confirmClose = false
    @State private var replacement: String?
    @State private var problem: String?

    private var blocks: [ConflictBlock] { request.file.blocks }
    private var block: ConflictBlock { blocks[position] }
    private var mine: String { request.rebase ? block.theirs : block.ours }
    private var other: String { request.rebase ? block.ours : block.theirs }
    private var unsaved: Bool {
        model.editorWorkspace?.documents.contains { $0.path == request.path && $0.isDirty } == true
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(spacing: 12) {
            HStack {
                Text(request.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button("上一处") { position -= 1 }.disabled(position == 0)
                Text("第 \(position + 1) / \(blocks.count) 处 · 第 \(ConflictView.line(of: position, in: request.file)) 行")
                    .monospacedDigit()
                Button("下一处") { position += 1 }.disabled(position + 1 == blocks.count)
            }
            HStack(spacing: 10) {
                side(request.rebase ? "我的提交" : "我的版本", label: request.rebase ? block.theirsLabel : block.oursLabel,
                     text: mine, action: "采用左侧")
                VStack(spacing: 8) {
                    HStack {
                        Text("最终结果").fontWeight(.semibold)
                        Spacer()
                        Menu("合用两侧") {
                            Button("先左后右") { replace(block.text(for: request.rebase ? .theirsThenOurs : .oursThenTheirs)) }
                            Button("先右后左") { replace(block.text(for: request.rebase ? .oursThenTheirs : .theirsThenOurs)) }
                        }.fixedSize()
                    }.frame(height: 26)
                    let index = position
                    let initial = mine
                    CodeDraftEditor(text: Binding(get: { results[index] ?? initial }, set: { results[index] = $0 }),
                                    identifier: "conflict-result")
                        .overlay(Rectangle().stroke(ThemeColor(token: .accent, opacity: 0.45)))
                    HStack {
                        Text(results[position] == nil ? "预填左侧，尚未采用" : "此处会保存").foregroundStyle(.secondary)
                        Spacer()
                        Button(position + 1 < blocks.count ? "采用并下一处" : "采用此结果") {
                            results[position] = results[position] ?? mine
                            if position + 1 < blocks.count { position += 1 }
                        }
                    }.controlSize(.small)
                }.frame(maxWidth: .infinity)
                side(request.rebase ? "上游版本" : "对方版本", label: request.rebase ? block.oursLabel : block.theirsLabel,
                     text: other, action: "采用右侧")
            }.id(position)
            if let base = block.base {
                DisclosureGroup("共同祖先 · 这一处") { ReadOnlyCodeText(text: base).id(position).frame(height: 100) }
            }
            Divider()
            HStack {
                Button("关闭") { if results.isEmpty { dismiss() } else { confirmClose = true } }
                    .keyboardShortcut(.cancelAction)
                if let problem { Text(problem).foregroundStyle(ThemeColor(token: .modified)).textSelection(.enabled) }
                else {
                    Text(unsaved ? "此文件有编辑草稿，请先保存。" : "未采用的冲突会保留，保存后仍需标记为已解决。")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("保存 \(results.count) 处结果…") { confirmSave = true }
                    .buttonStyle(.folmiProminent).disabled(results.isEmpty || unsaved)
            }
        }
        .disabled(model.busy)
        .padding(16).frame(width: min(1240, screen.width - 80), height: min(730, screen.height - 100))
        .interactiveDismissDisabled(!results.isEmpty || model.busy)
        .alert("保存 \(results.count) 处冲突结果到工作区？", isPresented: $confirmSave) {
            Button("取消", role: .cancel) {}
            Button("保存结果") { save() }
        } message: { Text("只替换已采用或编辑的冲突块。不会自动暂存。可用 ⌥⌘Z 撤销。") }
        .alert("放弃未保存的冲突结果？", isPresented: $confirmClose) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        }
        .alert("替换这一处已编辑的结果？", isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } }),
               presenting: replacement) { value in
            Button("取消", role: .cancel) {}
            Button("替换", role: .destructive) { results[position] = value }
        }
    }

    private func side(_ title: String, label: String, text: String, action: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).fontWeight(.medium)
                Text(label).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
            }.frame(height: 26)
            ReadOnlyCodeText(text: text.isEmpty ? "（这一侧为空）" : text)
            Button(action) { replace(text) }.controlSize(.small)
        }.frame(maxWidth: .infinity)
    }

    private func replace(_ text: String) {
        if let draft = results[position], draft != text { replacement = text }
        else { results[position] = text }
    }

    private func save() {
        guard let repository = model.repository, !unsaved else { return }
        let changes = results
        problem = nil
        model.mutateUndoable("保存冲突结果", succeeded: { dismiss() }) {
            do {
                let undo = try await repository.saveConflictResults(request.path, results: changes, expected: request.file,
                                                                     expectedFingerprint: request.fingerprint)
                return (undo, "已处理 \(changes.count) 处冲突，结果留在工作区。⌥⌘Z 可撤销。")
            } catch { problem = error.localizedDescription; throw error }
        }
    }
}
