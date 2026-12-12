import SwiftUI
import FolmiCore

struct HistoryRestoreRequest: Identifiable {
    let path: String
    let commit: String
    var id: String { commit + ":" + path }
}

struct HistoryRestoreSheet: View {
    let model: FolmiModel
    let request: HistoryRestoreRequest
    @Environment(\.dismiss) private var dismiss
    @State private var plan: HistoryRestorePlan?
    @State private var selected: Set<Int> = []
    @State private var problem: String?
    @State private var confirming = false
    @State private var revision = 0

    private var dirty: Bool {
        model.editorWorkspace?.documents.contains { $0.path == request.path && $0.isDirty } == true
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("恢复部分代码").themedFont(.headline, points: 14)
                Text(request.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Text("勾选后恢复为 \(request.commit.prefix(7))").frame(maxWidth: .infinity)
                Text("当前工作区 · 已保存的内容").frame(maxWidth: .infinity)
            }.foregroundStyle(.secondary)
            Divider()
            Group {
                if let problem { Text(problem).textSelection(.enabled) }
                else if let plan {
                    if plan.blocks.isEmpty { Text("两边的文件内容相同。") }
                    else { changes(plan) }
                } else { WaitingIndicator() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Button("重新对比") { revision += 1 }.disabled(model.busy)
                Text(dirty ? "这个文件有未保存的编辑，请先保存。" : "左侧为空的行，选中后会从工作区移除。")
                    .foregroundStyle(.secondary).themedFont(.caption, points: 11)
                Spacer()
                Button("恢复所选 \(selected.count) 行…") { confirming = true }
                    .disabled(dirty || selected.isEmpty || model.busy || plan == nil)
            }
        }
        .padding(14).frame(width: min(1100, screen.width - 90), height: min(680, screen.height - 120))
        .task(id: revision) {
            plan = nil; selected = []; problem = nil
            guard let repo = model.repository, let snapshot = model.snapshot else { problem = "项目已关闭。"; return }
            do {
                let value = try await repo.historyRestorePlan(path: request.path, commit: request.commit,
                                                               expectedFingerprint: snapshot.fingerprint)
                if !Task.isCancelled { plan = value }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
        .alert("恢复所选 \(selected.count) 行到工作区？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) { restore() }
        } message: {
            Text("只替换 \(request.path) 中勾选的行，其他行和暂存区不动。可用 ⌥⌘Z 撤销。")
        }
    }

    private func changes(_ plan: HistoryRestorePlan) -> some View {
        List {
            ForEach(plan.blocks) { block in
                Section {
                    ForEach(block.rows) { row in
                        HStack(spacing: 8) {
                            Toggle("", isOn: checked([row.id])).labelsHidden().accessibilityLabel("恢复这一行")
                            cell(row.historical, in: plan.historical, token: .added)
                            Divider()
                            cell(row.current, in: plan.current, token: .removed)
                        }
                    }
                } header: {
                    Toggle("整块 · \(block.rows.count) 行", isOn: checked(Set(block.rows.map(\.id))))
                }
            }
        }.listStyle(.plain).toggleStyle(.checkbox)
    }

    private func checked(_ ids: Set<Int>) -> Binding<Bool> {
        Binding(get: { ids.isSubset(of: selected) }, set: { on in
            if on { selected.formUnion(ids) } else { selected.subtract(ids) }
        })
    }

    private func cell(_ number: Int?, in lines: [String], token: ThemeToken) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if let number {
                Text("\(number + 1)").foregroundStyle(.secondary).frame(minWidth: 34, alignment: .trailing)
                let line = lines[number]
                Text(verbatim: line.utf8.last == 10 ? String(line.dropLast()) : line + " 〔无末尾换行〕")
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else { Text("—").foregroundStyle(.secondary) }
        }
        .font(.system(size: 12, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading).padding(4)
        .themedBackground(ThemeColor(token: token, opacity: number == nil ? 0 : 0.08))
    }

    private func restore() {
        guard !dirty, !model.busy, let plan, let repo = model.repository else { return }
        let rows = selected
        model.mutateUndoable("恢复部分代码", succeeded: { dismiss() }) {
            do {
                let step = try await repo.restoreLines(plan, selecting: rows)
                return (step, "\(request.path) 的 \(rows.count) 行已恢复到工作区。⌥⌘Z 可撤销。")
            } catch { problem = error.localizedDescription; self.plan = nil; throw error }
        }
    }
}
