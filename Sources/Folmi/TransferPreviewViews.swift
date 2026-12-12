import SwiftUI
import FolmiCore

/// A short preview beside the action. The sheet below browses the same fixed objects, without moving
/// the selection in history or in the user's working files.
struct TransferSummary: View {
    let model: FolmiModel
    let preview: TransferPreview
    let title: String
    var incoming = false
    var gerrit = false
    private struct Selection: Identifiable { let id: String }
    @State private var selection: Selection?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: incoming ? "arrow.down.circle" : "arrow.up.circle")
                    .themedFont(.headline, points: 12).lineLimit(1).truncationMode(.middle)
                Spacer()
                if preview.count > 0 {
                    Button(preview.count > 4 ? "查看全部 \(preview.count) 个提交与差异…" : "查看提交与差异…") { open(nil) }
                        .controlSize(.small).fixedSize()
                }
            }
            ForEach(preview.commits.prefix(4)) { commit in
                Button { open(commit.id) } label: {
                    HStack(spacing: 6) {
                        Text(String(commit.id.prefix(7))).monospaced().foregroundStyle(.secondary)
                        Text(commit.subject).lineLimit(1)
                        if gerrit {
                            Text(commit.changeID.map { String($0.prefix(10)) + "…" } ?? "缺少 Change-Id")
                                .foregroundStyle(commit.changeID == nil ? ThemeColor(token: .modified) : ThemeColor(token: .secondaryText))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(commit.subject + (commit.changeID.map { "\n" + $0 } ?? ""))
            }
            if preview.base != nil {
                Text(fileSummary).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            } else if preview.count > 0, preview.other != nil {
                Text("未找到共同祖先，可以逐笔查看差异。").foregroundStyle(.secondary)
            }
            if incoming, preview.base != nil {
                overlapSummary
            } else if gerrit, preview.count > 1, preview.other != nil {
                caution("有 \(preview.count) 个提交可能一同送审，请逐笔核对 Change-Id。")
            }
        }
        .themedFont(.subheadline, points: 12)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themedBackground(ThemeColor(token: .hover), .control)
        .sheet(item: $selection) { selected in
            if let repository = model.repository {
                TransferDetailSheet(repository: repository, preview: preview, title: title, gerrit: gerrit,
                                    layout: model.diffLayout, selection: selected.id)
                    .environment(\.gitRepository, repository).folmiSheetStyle()
            }
        }
    }

    private func open(_ id: String?) {
        selection = Selection(id: id ?? (preview.base == nil ? preview.tip : ""))
    }

    private var fileSummary: String {
        let files = preview.files
        guard !files.isEmpty else { return "累计没有文件差异" }
        let names = files.prefix(2).map { file in
            let action = ["A": "新增", "D": "删除", "M": "修改", "T": "类型变化", "R": "改名"][file.status] ?? file.status
            return "\(action) \(file.displayPath)"
        }
        return "\(files.count) 个文件 · " + names.joined(separator: "、") + (files.count > 2 ? " 等" : "")
    }

    @ViewBuilder private var overlapSummary: some View {
        let working = preview.workingOverlaps, committed = preview.committedOverlaps
        if !working.isEmpty {
            caution("与未提交改动重叠 \(working.count) 个文件 · " + working.sorted().prefix(2).joined(separator: "、"))
        } else if preview.localFileCount > 0 {
            Text("与本地 \(preview.localFileCount) 个未提交文件无重叠").foregroundStyle(.secondary)
        }
        if !preview.mergeConflicts.isEmpty {
            caution("预计合并冲突 \(preview.mergeConflicts.count) 个文件 · " + preview.mergeConflicts.prefix(2).joined(separator: "、"))
        } else if !committed.isEmpty {
            caution("双方提交都改过 \(committed.count) 个文件 · " + committed.sorted().prefix(2).joined(separator: "、"))
        }
    }

    private func caution(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle").lineLimit(2).help(message)
            .foregroundStyle(ThemeColor(token: .modified))
    }
}

struct TransferDetailSheet: View {
    let repository: GitRepository
    let preview: TransferPreview
    let title: String
    let gerrit: Bool
    let layout: DiffLayout
    let selection: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(spacing: 0) {
            HStack {
                Text(title).themedFont(.headline, points: 13).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            Divider()
            TransferBrowser(repository: repository, preview: preview, gerrit: gerrit, layout: layout, selection: selection)
        }
        .frame(width: min(1190, screen.width - 80), height: min(740, screen.height - 100))
    }
}

struct TransferBrowser: View {
    let repository: GitRepository
    let preview: TransferPreview
    let gerrit: Bool
    let layout: DiffLayout
    @State var selection: String
    var tipFiles: [CommitFileChange]?
    var conflicts: [String] = []
    @State private var extra: [TransferPreview.Commit] = []
    @State private var loadingMore = false
    @State private var loadProblem: String?
    @State private var detail: CommitDetail?
    @State private var problem: String?
    @State private var selectedPath: String?
    private var files: [CommitFileChange] {
        tipFiles ?? (selection.isEmpty ? preview.files : (detail?.id == selection ? detail?.files ?? [] : []))
    }
    private var scope: HistoryDiffScope {
        selection.isEmpty ? .init(commit: preview.tip, base: tipFiles == nil ? preview.base : preview.other) : .init(commit: selection, base: nil)
    }

    var body: some View {
        HSplitView {
            VSplitView {
                if tipFiles == nil {
                    commitList.frame(minHeight: 130, idealHeight: 250)
                }
                fileList.frame(minHeight: 130)
            }
            .frame(minWidth: 240, idealWidth: 310, maxWidth: 350)
            diff.frame(minWidth: 300)
        }
        .task(id: selection) {
            detail = nil; problem = nil; selectedPath = nil
            let id = selection
            guard !id.isEmpty else { return }
            do {
                let result = try await repository.commitDetail(id)
                if !Task.isCancelled { detail = result }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private var commitList: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let base = preview.base {
                Button { selection = "" } label: {
                    HStack {
                        Label("累计差异", systemImage: "doc.on.doc").fontWeight(.medium)
                        Spacer()
                        Text("\(base.prefix(7)) → \(preview.tip.prefix(7))").monospaced().lineLimit(1)
                    }
                    .padding(8).contentShape(Rectangle())
                    .themedBackground(ThemeColor(token: .accent, opacity: selection.isEmpty ? 0.16 : 0))
                }
                .buttonStyle(.plain).padding(.horizontal, 6).padding(.top, 6)
                .accessibilityAddTraits(selection.isEmpty ? .isSelected : [])
            }
            List(selection: Binding<String?>(get: { selection.isEmpty ? nil : selection }, set: { if let id = $0 { selection = id } })) {
                ForEach(preview.commits + extra) { commit in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(commit.subject).lineLimit(2).help(commit.subject)
                        Text(String(commit.id.prefix(7))).monospaced().foregroundStyle(.secondary)
                        if gerrit {
                            Text(commit.changeID.map { "Change-Id  " + $0 } ?? "缺少 Change-Id")
                                .themedFont(.caption, points: 10).lineLimit(2).textSelection(.enabled)
                                .foregroundStyle(commit.changeID == nil ? ThemeColor(token: .modified) : ThemeColor(token: .secondaryText))
                        }
                    }.tag(commit.id)
                }
            }
            .listStyle(.plain)
            if let loadProblem { Text(loadProblem).foregroundStyle(.secondary) }
            if preview.commits.count + extra.count < preview.count {
                Button("加载更多提交") {
                    loadingMore = true; loadProblem = nil
                    Task {
                        defer { loadingMore = false }
                        do { extra += try await repository.moreTransferCommits(preview, offset: preview.commits.count + extra.count) }
                        catch { loadProblem = error.localizedDescription }
                    }
                }.disabled(loadingMore).padding(6)
            }
        }
        .themedFont(.subheadline, points: 12)
    }

    private var fileList: some View {
        List(files, selection: $selectedPath) { file in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(file.status).foregroundStyle(HistoryView.statusColor(file.status))
                    Text(file.displayPath).lineLimit(1).truncationMode(.middle).help(file.displayPath)
                }
                if let warning = file.paths.compactMap({ warning($0) }).first {
                    Text(warning).themedFont(.caption, points: 10).foregroundStyle(ThemeColor(token: .modified))
                }
            }
            .tag(file.path)
        }
        .listStyle(.plain).themedFont(.subheadline, points: 12)
    }

    private func warning(_ path: String) -> String? {
        if preview.mergeConflicts.contains(path) || conflicts.contains(path) { return "预计合并冲突" }
        if preview.workingOverlaps.contains(path) { return "本地有未提交改动" }
        if preview.committedOverlaps.contains(path) { return "双方都改过" }
        return nil
    }

    @ViewBuilder private var diff: some View {
        if let problem { Text(problem).padding() }
        else if !selection.isEmpty && detail?.id != selection { WaitingIndicator() }
        else if files.isEmpty { Text("没有文件差异").foregroundStyle(.secondary) }
        else {
            GeometryReader { geo in
                HistoryDiffSequence(repository: repository, scope: scope, files: files, selectedPath: selectedPath,
                                    sideTitles: (tipFiles != nil ? String((preview.other ?? "").prefix(7)) : (selection.isEmpty ? "共同起点" : "父提交"),
                                                 String(scope.commit.prefix(7))),
                                    unified: layout.usesUnified(width: geo.size.width),
                                    columnWidth: max(180, (geo.size.width - 1) / 2), initiallyFocused: false)
                    .id(scope)
            }
        }
    }
}
