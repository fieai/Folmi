import FolmiCore
import SwiftUI

/// Two read-only comparisons share the same index side, including for a partly staged file.
struct CommitPreviewPane: View {
    let model: FolmiModel

    var body: some View {
        let staged = model.commitPreviewFiles(in: .staged)
        let working = model.commitPreviewFiles(in: .working)
        let files = model.area == .staged ? staged : working
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ThemedSegmented(options: [(ChangeArea.staged, "\(model.amendLast ? "本次修订" : "本次提交") \(staged.count)"),
                                          (.working, "留在工作区 \(working.count)")],
                                selection: Binding(get: { model.area }, set: { model.previewCommit(in: $0) }),
                                fillsWidth: true)
                    .frame(minWidth: 166, maxWidth: 300)
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    DiffLayoutPicker(model: model)
                    Color.clear.frame(width: 0, height: 0)
                }
                Button("返回", action: model.closeCommitPreview)
                    .help("返回原来查看的位置，保留提交说明")
                    .accessibilityIdentifier("close-commit-preview")
            }
            .controlSize(.small).disabled(model.busy).padding(8)
            Divider()
            if model.amendLast, model.area == .staged, !staged.isEmpty {
                Text("已包含最近一次提交的内容，下方只显示这次修订的差异。")
                    .themedFont(.caption, points: 11).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            if files.isEmpty {
                emptyScope
            } else if let index = files.firstIndex(where: { $0.id == model.selectedFileID }) {
                let file = files[index]
                let diff = model.commitPreviewDiff
                fileHeader(files, index: index, diff: diff)
                Divider()
                if let diff {
                    comparison(diff).id(diff.allChangesKey + diff.fingerprint)
                } else if model.diffLoading || model.busy {
                    WaitingIndicator().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    panePlaceholder(symbol: "exclamationmark.triangle", title: "无法预览这份改动", detail: file.path)
                }
            } else {
                panePlaceholder(symbol: "doc.text", title: "选择要预览的文件", detail: "点左边的文件查看改动。")
            }
        }
        .background(Color.theme(model.theme, \.card))
        .accessibilityIdentifier("commit-preview")
    }

    @ViewBuilder private var emptyScope: some View {
        if model.snapshot?.files.contains(where: \.isConflict) == true {
            panePlaceholder(symbol: "exclamationmark.triangle", title: "还有冲突", detail: "请先从改动列表中打开冲突文件处理。")
        } else if model.area == .working {
            panePlaceholder(symbol: "checkmark.circle", title: "工作区没有剩余改动", detail: "磁盘上的文件和暂存区一致。")
        } else if model.amendLast {
            panePlaceholder(symbol: "pencil", title: "只修订提交说明", detail: "暂存区没有新改动，最近一次提交里的文件保持原样。")
        } else {
            panePlaceholder(symbol: "tray", title: "暂存区为空", detail: "先在左侧勾选要提交的文件，或返回差异中按块、按行暂存。")
        }
    }

    private func fileHeader(_ files: [FileChange], index: Int, diff: FileDiff?) -> some View {
        let file = files[index]
        return HStack(spacing: 6) {
            Text(file.path).themedFont(.system(size: 12, weight: .medium, design: .monospaced), points: 12)
                .lineLimit(1).truncationMode(.middle).help(file.path)
            if file.hasStaged && file.hasWorking {
                Text("部分暂存").themedFont(.caption, points: 10).foregroundStyle(ThemeColor(token: .modified))
                    .help("本次只提交暂存区的版本，切换上方范围可查看留下的改动")
            }
            Spacer(minLength: 0)
            if let diff, diff.area == .staged, model.unreviewedStaged[file.path] != nil {
                Button("收下这份") { model.acceptFile(diff) }
                    .help("把这个文件的暂存内容标为已验收，工作区的改动保持原样")
                    .controlSize(.small)
            }
            if files.count > 1 {
                Text("\(index + 1)/\(files.count)").themedFont(.caption, points: 10).foregroundStyle(.secondary)
                PaneIconButton(symbol: "chevron.up", help: "上一个文件") {
                    model.previewCommit(in: model.area, path: files[index - 1].path)
                }.disabled(index == 0)
                PaneIconButton(symbol: "chevron.down", help: "下一个文件") {
                    model.previewCommit(in: model.area, path: files[index + 1].path)
                }.disabled(index + 1 == files.count)
            }
        }
        .disabled(model.busy)
        .padding(.horizontal, 10).frame(height: 34)
    }

    private func comparison(_ diff: FileDiff) -> some View {
        let titles = diff.area == .staged
            ? (model.snapshot?.head == nil ? "首次提交前" : "上次提交（HEAD）", "暂存区")
            : ("暂存区", "工作区（磁盘）")
        let hunkID = model.commitPreviewHunkID
        return GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    let view = SideBySideFile.history(diff, sideTitles: titles,
                                                      unified: model.diffLayout.usesUnified(width: geometry.size.width),
                                                      columnWidth: max(180, (geometry.size.width - 1) / 2),
                                                      previewHeight: max(ChangePreview.defaultHeight, geometry.size.height - 60))
                    highlighted(view, hunkID: hunkID)
                        .environment(\.foldWhitespaceHunks, hunkID == nil && model.foldWhitespace)
                }
                .onChange(of: model.commitPreviewOrigin?.unreviewedJump, initial: true) { _, _ in
                    if let hunkID { proxy.scrollTo(hunkID, anchor: UnitPoint(x: 0.5, y: 0.2)) }
                }
            }
        }
    }

    private func highlighted(_ view: SideBySideFile, hunkID: String?) -> SideBySideFile {
        var copy = view
        copy.currentHunkID = hunkID
        return copy
    }
}
