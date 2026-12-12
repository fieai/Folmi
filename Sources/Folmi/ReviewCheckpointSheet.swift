import FolmiCore
import SwiftUI

extension FolmiModel {
    var lastReviewCheckpoint: ReviewCheckpoint? {
        projects.first(where: { $0.rootPath == repositoryURL?.path })?.reviewCheckpoint
    }

    func captureReview() async throws -> ReviewCapture {
        guard let snapshot, let repository else { throw FolmiError.staleSnapshot }
        var accepted = Set<String>()
        let staged = snapshot.files.filter(\.hasStaged)
        if !staged.isEmpty {
            let check: CommitCheck
            if let cached = commitCheck, cached.fingerprint == snapshot.fingerprint { check = cached }
            else { check = try await Self.checkStaged(repository, root: snapshot.root, paths: staged.map(\.path), fingerprint: snapshot.fingerprint) }
            if check.stagedHunksComplete {
                let pending = check.unreviewed(reviewLedger)
                accepted = Set(check.stagedHunks.map(\.path)).subtracting(pending.keys)
            }
        }
        let result = try await repository.reviewCapture(expectedFingerprint: snapshot.fingerprint, accepted: accepted)
        guard self.repository === repository, self.snapshot?.fingerprint == snapshot.fingerprint else { throw FolmiError.staleSnapshot }
        return result
    }

    func rememberReview(_ capture: ReviewCapture, root: URL) throws {
        guard repositoryURL == root, snapshot?.fingerprint == capture.fingerprint,
              let index = projects.firstIndex(where: { $0.rootPath == root.path }) else { throw FolmiError.staleSnapshot }
        projects[index].reviewCheckpoint = capture.checkpoint
        reviewCaptures[root.path] = capture
        scheduleSave()
    }
}

struct ReviewCheckpointButton: View {
    let model: FolmiModel
    @State private var show = false

    var body: some View {
        Button { show = true } label: {
            Label("上次验收后", systemImage: "clock.badge.checkmark").labelStyle(.iconOnly)
        }
        .controlSize(.small).disabled(model.busy || model.snapshot == nil)
        .help("上次验收后的变化 · 记住当前对比起点")
        .accessibilityIdentifier("review-checkpoint")
        .sheet(isPresented: $show) {
            if let root = model.repositoryURL, let repository = model.repository {
                ReviewCheckpointSheet(model: model, root: root, repository: repository)
                    .environment(\.gitRepository, repository).folmiSheetStyle()
            }
        }
    }
}

struct ReviewCheckpointSheet: View {
    let model: FolmiModel
    let root: URL
    let repository: GitRepository
    @Environment(\.dismiss) private var dismiss
    @State private var current: ReviewCapture?
    @State private var problem: String?
    @State private var selection: String?
    @State private var confirming = false
    @State private var filter: ReviewCheckpoint.Change.Kind?

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let old = model.lastReviewCheckpoint
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("上次验收后的变化").font(.headline)
                if let old { Text("\(old.branch) · \(old.date.formatted())").foregroundStyle(.secondary) }
                Spacer()
                Button("刷新") { model.refresh() }.disabled(model.busy)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let problem { Text(problem).textSelection(.enabled).frame(maxHeight: .infinity) }
            else if let current, let old {
                if let changes = current.checkpoint.changes(since: old) {
                    comparison(changes, current, old)
                } else { placeholder("分支或最新提交已变化，请为当前改动重新设置对比起点。") }
            } else if current != nil {
                placeholder("先记住当前改动。下次打开时，只列出后来发生变化的文件。")
            } else { WaitingIndicator().frame(maxWidth: .infinity, maxHeight: .infinity) }
            Divider()
            HStack {
                Text("只比较磁盘和暂存区，不会收下任何改动。未暂存的原文仅在本次会话内限量保留。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(old == nil ? "记住当前改动" : "更新对比起点…") {
                    if old == nil { save() } else { confirming = true }
                }.disabled(current == nil || model.busy || model.repository !== repository)
                    .confirmationDialog("用当前改动替换上次对比起点？", isPresented: $confirming) {
                        Button("更新对比起点") { save() }
                    } message: { Text("下次将从现在开始比较。已有的收下和暂存状态保持不变。") }
            }
        }
        .padding(16).frame(width: min(1110, screen.width - 80), height: min(670, screen.height - 100))
        .task(id: model.snapshot?.fingerprint) {
            problem = nil; current = nil
            do {
                let value = try await model.captureReview()
                if !Task.isCancelled { current = value }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func placeholder(_ message: String) -> some View {
        Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func save() {
        guard let current, model.repository === repository else { return }
        do { try model.rememberReview(current, root: root); filter = nil; selection = nil }
        catch { problem = error.localizedDescription }
    }

    @ViewBuilder private func comparison(_ changes: [ReviewCheckpoint.Change], _ current: ReviewCapture, _ old: ReviewCheckpoint) -> some View {
        let rows = changes.filter { filter == nil || $0.kind == filter }
        HStack(spacing: 10) {
            Picker("筛选", selection: $filter) {
                Text("全部变化 \(changes.count)").tag(ReviewCheckpoint.Change.Kind?.none)
                ForEach(ReviewCheckpoint.Change.Kind.allCases, id: \.self) { kind in
                    Text("\(kind.rawValue) \(changes.count(where: { $0.kind == kind }))").tag(Optional(kind))
                }
            }.fixedSize()
            Spacer()
            if let row = rows.first(where: { $0.path == selection }) ?? rows.first,
               let file = model.snapshot?.files.first(where: { $0.path == row.path }) {
                Button("打开当前差异") {
                    dismiss(); model.showSideTab(.changes)
                    let staged = file.hasStaged && (!file.hasWorking || row.kind == .index)
                    model.selectFiles([file.id], in: staged ? .staged : .working)
                }.disabled(model.busy)
            }
        }
        if rows.isEmpty { placeholder(changes.isEmpty ? "上次验收之后没有新的变化。" : "没有这类变化。") }
        else {
            HSplitView {
                List(rows, selection: $selection) { change in
                    VStack(alignment: .leading) {
                        Text(change.path).lineLimit(1).truncationMode(.middle).help(change.path)
                        Text(change.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                    }.tag(change.path)
                }.frame(minWidth: 190, idealWidth: 265, maxWidth: 370)
                if let row = rows.first(where: { $0.path == selection }) ?? rows.first {
                    let titles = row.kind == .index ? ("上次暂存区", "当前暂存区") : ("上次验收时", "当前文件")
                    ReadOnlyChangePane(layout: model.diffLayout, titles: titles) {
                        try await repository.reviewChangeDiff(row, since: old, cached: model.reviewCaptures[root.path], current: current)
                    }.id(row.id).id(current.fingerprint)
                }
            }
        }
    }
}
