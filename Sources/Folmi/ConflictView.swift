import FolmiCore
import SwiftUI

extension FolmiModel {
    /// What the two sides of a conflict are called. In a rebase git's "ours" is the upstream being replayed onto and
    /// "theirs" is the user's own commit, the opposite of a merge, so the names follow the operation.
    var conflictSideNames: (ours: String, theirs: String) {
        snapshot?.operation == .rebase ? ("上游已有的", "你的提交") : ("当前分支", "合进来的")
    }

    /// Settles one conflict block (or all, with `block == nil`); ⌥⌘Z puts the markers back.
    func resolveConflict(_ path: String, block: Int?, choice: ConflictFile.Choice, expected: ConflictFile) {
        guard let repository else { return }
        if editorWorkspace?.hasUnsavedChanges == true {
            report(FolmiFailure(message: "编辑器里还有没保存的改动。先保存，再处理冲突。"), title: "仍有编辑草稿"); return
        }
        let name = (path as NSString).lastPathComponent
        mutateUndoable("处理冲突 \(name)", capture: { try await repository.captureWorktree([path]) }) {
            try await repository.resolveConflict(path, block: block, choice: choice, expected: expected)
            let left = try await repository.conflictFile(path)?.blocks.count ?? 0
            return left == 0 ? "\(name) 的冲突都处理了，看一眼再点「标记为已解决」。" : "\(name) 还剩 \(left) 处冲突。"
        }
    }

    func markConflictResolved(_ path: String) {
        guard let repository else { return }
        let name = (path as NSString).lastPathComponent
        mutate("标记已解决 \(name)") {
            try await repository.markResolved(path)
            return "\(name) 已暂存，git 认为它的冲突解决了。"
        }
    }
}

/// A conflicted file, block by block: both sides next to each other and one click to keep either or both.
struct ConflictView: View {
    let model: FolmiModel
    let diff: FileDiff
    @State private var file: ConflictFile?
    @State private var loaded = false
    @State private var showsAncestor = false
    @State private var ancestor: String?
    @State private var ancestorLoading = false
    @State private var resolution: ConflictResolution?
    @Environment(\.folmiTheme) private var theme

    private var path: String { diff.file.path }

    var body: some View {
        let names = model.conflictSideNames
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                header(names)
                if !loaded {
                    WaitingIndicator().controlSize(.small)
                } else if let file {
                    if file.blocks.isEmpty {
                        resolvedNote
                    } else {
                        if showsAncestor, file.blocks.contains(where: { $0.base == nil }) {
                            ConflictAncestorText(title: "共同祖先 · 整个文件", text: ancestor, loading: ancestorLoading)
                        }
                        ForEach(file.blocks) { block in
                            ConflictBlockCard(block: block, line: Self.line(of: block.index, in: file), names: names,
                                              busy: model.busy, showsAncestor: showsAncestor) { choice in
                                model.resolveConflict(path, block: block.index, choice: choice, expected: file)
                            }
                        }
                    }
                } else {
                    Text("这个文件在一边被删除了，或者不是文本。用编辑器或终端决定留不留它，然后标记为已解决。")
                        .themedFont(.caption, points: 10).foregroundStyle(.secondary)
                    Button("标记为已解决") { model.markConflictResolved(path) }.disabled(model.busy)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(item: $resolution) { request in
            ConflictResolutionSheet(model: model, request: request).folmiSheetStyle()
        }
        .task(id: diff.fingerprint) {
            let result = try? await model.repository?.conflictFile(path)
            if !Task.isCancelled { file = result; loaded = true }
        }
        .task(id: showsAncestor ? diff.fingerprint : nil) {
            ancestor = nil
            guard showsAncestor else { ancestorLoading = false; return }
            ancestorLoading = true
            let result = try? await model.repository?.conflictAncestor(path)
            if !Task.isCancelled { ancestor = result; ancestorLoading = false }
        }
    }

    private func header(_ names: (ours: String, theirs: String)) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(ThemeColor(token: .modified))
            VStack(alignment: .leading, spacing: 2) {
                Text(path).themedFont(.system(size: 12, weight: .semibold, design: .monospaced), points: 12)
                    .lineLimit(1).truncationMode(.middle)
                Text(file.map { $0.blocks.isEmpty ? "冲突都处理了" : "\($0.blocks.count) 处冲突：每处选一边，或两边都要" } ?? "冲突文件")
                    .themedFont(.caption, points: 10).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let file, !file.blocks.isEmpty {
                Button("三栏解决…") {
                    if let state = model.snapshot {
                        resolution = ConflictResolution(path: path, file: file, fingerprint: state.fingerprint,
                                                        rebase: state.operation == .rebase)
                    }
                }
                .buttonStyle(.folmiProminent).controlSize(.small)
                .accessibilityIdentifier("conflict-three-way")
                .disabled(model.busy || model.snapshot == nil)
                Toggle("共同祖先", isOn: $showsAncestor)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help("查看合并前两个版本共有的内容")
                    .accessibilityIdentifier("conflict-show-base")
                Menu("全部用…") {
                    Button("全部用\(names.ours)的") { model.resolveConflict(path, block: nil, choice: .ours, expected: file) }
                    Button("全部用\(names.theirs)的") { model.resolveConflict(path, block: nil, choice: .theirs, expected: file) }
                }
                .fixedSize().controlSize(.small).disabled(model.busy)
            }
            Button("在编辑器里改") { model.editPath(path) }.controlSize(.small)
        }
    }

    private var resolvedNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("冲突标记都没有了。在编辑器里看一眼结果，没问题就标记为已解决（会暂存这个文件）。")
                .themedFont(.caption, points: 10).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("标记为已解决") { model.markConflictResolved(path) }
                .buttonStyle(.folmiProminent).controlSize(.small).disabled(model.busy)
        }
    }

    /// The 1-based line where block `index` starts in the file.
    static func line(of index: Int, in file: ConflictFile) -> Int {
        var line = 1
        for segment in file.segments {
            switch segment {
            case .text(let text): line += ConflictFileLines.count(text)
            case .conflict(let block):
                if block.index == index { return line }
                line += ConflictFileLines.count(block.raw)
            }
        }
        return line
    }
}

private enum ConflictFileLines {
    static func count(_ text: String) -> Int { text.reduce(0) { $1 == "\n" || $1 == "\r\n" ? $0 + 1 : $0 } }
}

private struct ConflictBlockCard: View {
    let block: ConflictBlock
    let line: Int
    let names: (ours: String, theirs: String)
    let busy: Bool
    let showsAncestor: Bool
    let choose: (ConflictFile.Choice) -> Void
    @Environment(\.folmiTheme) private var theme

    var body: some View {
        let rows = block.alignedSides
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("第 \(block.index + 1) 处 · 第 \(line) 行").themedFont(.caption.weight(.medium), points: 10)
                Spacer(minLength: 8)
                Button("用\(names.ours)的") { choose(.ours) }
                Button("用\(names.theirs)的") { choose(.theirs) }
                Menu("两边都要") {
                    Button("\(names.ours)的在前") { choose(.oursThenTheirs) }
                    Button("\(names.theirs)的在前") { choose(.theirsThenOurs) }
                }
                .fixedSize()
            }
            .controlSize(.small).disabled(busy)
            .padding(.horizontal, 10).frame(height: 34)
            .background(ThemeColor(token: .accent, opacity: 0.06))
            HStack(alignment: .top, spacing: 0) {
                side(names.ours, label: block.oursLabel, text: highlighted(rows, old: true), token: .removed)
                Divider()
                side(names.theirs, label: block.theirsLabel, text: highlighted(rows, old: false), token: .added)
            }
            if showsAncestor, let base = block.base {
                Divider()
                ConflictAncestorText(title: "共同祖先 · 这一处", text: base)
            }
        }
        .themedBackground(Color.theme(theme, \.card), .control)
        .overlay(RoundedRectangle(cornerRadius: theme.style.radius(.control), style: .continuous)
            .strokeBorder(ThemeColor(token: .border), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: theme.style.radius(.control), style: .continuous))
    }

    private func side(_ name: String, label: String, text: AttributedString, token: ThemeToken) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(.themed(token, opacity: 0.65)).frame(width: 5, height: 5)
                Text(name).themedFont(.caption.weight(.medium), points: 10)
                Text(label).themedFont(.caption2.monospaced(), points: 10).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Text(text.characters.isEmpty ? AttributedString("（这一边是空的）") : text)
                .themedFont(.system(size: 12, design: .monospaced), points: 12)
                .foregroundStyle(text.characters.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.themed(token, opacity: 0.07))
    }

    private func highlighted(_ rows: [AlignedDiffRow], old: Bool) -> AttributedString {
        var text = AttributedString()
        let color = Color.theme(theme, old ? \.removed : \.added).opacity(0.32)
        for row in rows {
            guard let cell = old ? row.old : row.new else { continue }
            if cell.lineNumber != 1 { text += AttributedString("\n") }
            let value = SideBySideDisplayBudget.clippedText(cell.line.text).text
            var line = AttributedString(value.isEmpty ? " " : value)
            if cell.line.kind != .context {
                let other = SideBySideDisplayBudget.clippedText((old ? row.new : row.old)?.line.text ?? "").text
                for changed in DiffWords.changedRanges(in: value, comparedTo: other) {
                    if let sourceRange = Range(changed, in: value), let range = Range(sourceRange, in: line) {
                        line[range].backgroundColor = color
                    }
                }
            }
            text += line
        }
        return text
    }
}

private struct ConflictAncestorText: View {
    let title: String
    let text: String?
    var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).themedFont(.caption.weight(.medium), points: 10)
            if loading {
                WaitingIndicator().controlSize(.small)
            } else {
                let content = text.map { $0.isEmpty ? "（这一处为空）" : $0 } ?? "共同祖先中没有可显示的文本。"
                Text(content)
                    .themedFont(.system(size: 12, design: .monospaced), points: 12)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.themed(.hover, opacity: 0.55))
    }
}
