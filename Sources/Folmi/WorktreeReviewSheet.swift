import SwiftUI
import FolmiCore

struct WorktreeReviewSheet: View {
    let model: FolmiModel
    let repository: GitRepository
    let source: WorktreeStatus
    @Environment(\.dismiss) private var dismiss
    @State private var result: GitRepository.BranchComparison?
    @State private var plan: GitRepository.MergePlan?
    @State private var cleanable: WorktreeStatus?
    @State private var problem: String?
    @State private var tips = false
    @State private var confirmMerge = false
    @State private var confirmRemoval = false
    @State private var revision = 0

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("验收工作树  \(source.info.title) → \(model.snapshot?.branch ?? "当前分支")").font(.headline)
                Spacer()
                Button("刷新") { revision += 1 }.disabled(model.busy)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(source.info.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let result {
                HStack {
                    ThemedSegmented(options: [(false, "待合入 \(result.right.count) 笔"), (true, "两端差异 \(result.files.count) 个文件")], selection: $tips)
                    Spacer()
                    Text(result.conflicts.map { $0.isEmpty ? "预计无冲突" : "预计 \($0.count) 个文件冲突" } ?? "无法预判冲突")
                }
                Divider()
                if !tips && result.right.count == 0 {
                    Text("这些提交已在当前分支中。").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TransferBrowser(repository: repository, preview: result.right, gerrit: false, layout: model.diffLayout,
                                    selection: !tips && result.right.base == nil ? result.right.commits.first?.id ?? "" : "",
                                    tipFiles: tips ? result.files : nil, conflicts: result.conflicts ?? [])
                        .id(tips).id(result.left.tip)
                }
                Divider()
                actions(result)
            } else if let problem { Text(problem).textSelection(.enabled).frame(maxHeight: .infinity) }
            else { WaitingIndicator().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(16).frame(width: min(1140, screen.width - 80), height: min(700, screen.height - 100))
        .task(id: revision) { await refresh() }
        .onChange(of: model.busy) { _, busy in if !busy { revision += 1 } }
    }

    private func actions(_ comparison: GitRepository.BranchComparison) -> some View {
        let integrated = comparison.right.count == 0
        let stale = model.snapshot?.head != comparison.left.tip || model.repository !== repository
        let reason = stale ? "当前项目或分支已变化，请重新打开验收。" : problem
        return HStack {
            if let reason {
                Text(reason).foregroundStyle(ThemeColor(token: .modified)).textSelection(.enabled).lineLimit(3)
            } else {
                Text(integrated ? "可单独清理检出目录，分支保留。" : "只合并已提交的内容，⌥⌘Z 可撤销。").foregroundStyle(.secondary)
            }
            Spacer()
            Button("打开工作树") { dismiss(); model.openWorktree(source) }.disabled(model.busy)
            if integrated {
                Button("清理工作树…") { confirmRemoval = true }
                    .disabled(reason != nil || cleanable == nil || model.busy)
                    .confirmationDialog("清理「\(source.info.title)」的检出目录？", isPresented: $confirmRemoval) {
                        Button("清理并保留分支", role: .destructive) {
                            guard let cleanable, let snapshot = model.snapshot, snapshot.head == comparison.left.tip,
                                  model.repository === repository else { return }
                            model.removeWorktrees([cleanable], mergedInto: comparison.left.tip, expectedFingerprint: snapshot.fingerprint)
                        }
                    } message: { Text("将移除 \(source.info.path)。⌥⌘Z 可重新检出原提交。") }
            } else {
                Button("合并到当前分支…") { confirmMerge = true }
                    .disabled(reason != nil || plan == nil || model.busy)
                    .confirmationDialog("确认合并工作树中的提交？", isPresented: $confirmMerge, presenting: plan) { current in
                        Button("合并") { if model.repository === repository { model.runMerge(current) } }
                    } message: { current in Text(FolmiModel.mergeMessage(current)) }
            }
        }
    }

    private func refresh() async {
        result = nil; problem = nil; plan = nil; cleanable = nil
        guard let head = model.snapshot?.head, let tip = source.info.head, model.repository === repository else {
            problem = "当前项目已变化。"; return
        }
        do {
            await model.loadWorktrees(force: true)
            try Task.checkCancellation()
            guard let fresh = model.otherWorktrees.first(where: { $0.info == source.info }) else {
                if !FileManager.default.fileExists(atPath: source.info.path) { dismiss() }
                else { problem = "工作树的分支或提交已变化。请重新打开验收。" }
                return
            }
            let comparison = try await repository.compareBranches(left: head, right: tip)
            try Task.checkCancellation()
            result = comparison
            if fresh.unreadable { problem = "无法读取工作树状态。"; return }
            if fresh.changes > 0 { problem = "工作树还有 \(fresh.changes) 个文件未提交，本页只展示提交。请打开工作树处理。"; return }
            if comparison.right.count == 0 {
                if let blocker = model.checkoutInUse(fresh.info) { problem = blocker; return }
                let blocker = await repository.checkoutCleanupBlocker(fresh.info)
                try Task.checkCancellation()
                if !fresh.canRemove { problem = "主工作树或含独有提交的工作树不能清理。" }
                else { problem = blocker; cleanable = fresh }
                return
            }
            guard let branch = fresh.info.branch else { problem = "工作树尚未关联分支。请先打开并新建分支。"; return }
            guard comparison.right.base != nil else { problem = "两个分支没有共同起点。"; return }
            if model.editorWorkspace?.hasUnsavedChanges == true { problem = "当前项目有未保存的草稿，请先保存。"; return }
            let value = try await repository.mergePlan(branch)
            try Task.checkCancellation()
            guard value.head == head, value.sourceCommit == tip else { throw FolmiError.staleSnapshot }
            problem = value.blocked
            if !value.conflicts.isEmpty {
                problem = "预计冲突 \(value.conflicts.prefix(3).joined(separator: "、"))。请先解决冲突再合入。"
            }
            plan = value
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }
}
