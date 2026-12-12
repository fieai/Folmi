import AppKit
import FolmiCore
import SwiftUI

enum HistoryTool: Identifiable {
    case files(CommitDetail, String)
    case batch([CommitNode], String?)
    case imported(URL)
    case export([FileChange], ChangeArea)
    case recover

    var id: String {
        switch self {
        case .files: "挑选提交中的文件"
        case .batch: "按顺序挑选提交"
        case .imported: "导入补丁"
        case .export: "导出补丁"
        case .recover: "从本地记录找回提交"
        }
    }

    @MainActor static func openPatch() -> HistoryTool? {
        let panel = NSOpenPanel()
        panel.title = "选择要导入的补丁"
        panel.prompt = "预览"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return .imported(url)
    }
}

struct HistoryToolSheet: View {
    @Bindable var model: FolmiModel
    let tool: HistoryTool

    @ViewBuilder var body: some View {
        if let repository = model.repository, let snapshot = model.snapshot {
            switch tool {
            case .recover:
                RecoverCommitSheet(model: model, repository: repository)
            case .export(let files, let area):
                ExportPatchSheet(model: model, repository: repository, files: files, area: area, fingerprint: snapshot.fingerprint)
            default:
                ApplyPatchSheet(model: model, repository: repository, tool: tool, fingerprint: snapshot.fingerprint)
            }
        }
    }
}

private struct ApplyPatchSheet: View {
    @Bindable var model: FolmiModel
    let repository: GitRepository
    let tool: HistoryTool
    let fingerprint: String
    @Environment(\.dismiss) private var dismiss

    private struct Selection: Hashable {
        var ids: [String] = []
        var paths: Set<String> = []
    }

    @State private var selection = Selection()
    @State private var preview: (selection: Selection, plan: HistoryPatch)?
    @State private var problem: String?
    @State private var filter = ""
    @State private var loading = false

    private var current: HistoryPatch? { preview?.selection == selection ? preview?.plan : nil }
    private var blocker: String? {
        guard let plan = current else { return problem }
        if let reason = plan.blocker { return reason }
        if plan.fingerprint != fingerprint || model.repository !== repository { return "项目状态有变化，请关闭后重新预览。" }
        if let document = model.editorWorkspace?.documents.first(where: { $0.isDirty && plan.paths.contains($0.path) }) {
            return "请先保存编辑器中的 \(document.path)。"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tool.id).font(.headline)
            Text("只放进工作区，暂存区保持不变。检查并收下后再提交。⌥⌘Z 可以一次撤销。")
                .font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                switch tool {
                case .batch(let commits, _): batchSelection(commits).frame(width: 306)
                case .files(let detail, _): fileSelection(detail).frame(width: 290)
                default: EmptyView()
                }
                VStack(alignment: .leading, spacing: 8) {
                    if case .imported(let url) = tool { Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle) }
                    if let plan = current {
                        Text(plan.files.isEmpty ? "补丁预览" : "\(plan.files.count) 个文件").font(.subheadline.bold())
                        if !plan.files.isEmpty {
                            List(plan.files) { file in
                                Text("\(file.status)  \(file.displayPath)").lineLimit(1).truncationMode(.middle).help(file.displayPath)
                            }.frame(height: 88)
                        }
                        PatchPreview(data: plan.data)
                    } else if loading {
                        ProgressView("正在检查冲突…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text(problem == nil ? "选择改动后可预览。" : "无法读取预览。")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            if let blocker {
                Text(blocker).font(.callout).foregroundStyle(.orange).lineLimit(3).help(blocker).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认放进工作区") {
                    guard let plan = current, blocker == nil, !model.busy else { return }
                    model.applyHistoryPatch(plan, title: tool.id, repository: repository)
                    dismiss()
                }
                .disabled(current == nil || loading || blocker != nil || model.busy)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("history-apply-patch")
            }
        }
        .padding(20).frame(width: 824, height: 554)
        .onAppear {
            switch tool {
            case .batch(let commits, let id):
                if let id, commits.contains(where: { $0.id == id }) { selection.ids = [id] }
            case .files(let detail, let path):
                selection = Selection(ids: [detail.id], paths: [path])
            default: break
            }
        }
        .task(id: selection) { await load(selection) }
    }

    private func load(_ request: Selection) async {
        preview = nil; problem = nil; loading = false
        do {
            let source: GitRepository.PatchSource
            switch tool {
            case .files:
                guard !request.paths.isEmpty else { return }
                source = .commits(request.ids, files: request.paths)
            case .batch:
                guard !request.ids.isEmpty else { return }
                source = .commits(request.ids)
            case .imported(let url):
                let data = try await Task.detached(priority: .userInitiated) {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024 * 1024 else {
                        throw FolmiError.unsupported("请选择不超过 16 MB 的普通补丁文件。")
                    }
                    return try Data(contentsOf: url)
                }.value
                source = .imported(data)
            default: return
            }
            loading = true
            try await Task.sleep(for: .milliseconds(160))
            let plan = try await repository.previewPatch(source, expectedFingerprint: fingerprint)
            guard !Task.isCancelled, selection == request else { return }
            preview = (request, plan)
        } catch {
            guard !Task.isCancelled, selection == request else { return }
            problem = error.localizedDescription
        }
        loading = false
    }

    private func fileSelection(_ detail: CommitDetail) -> some View {
        VStack(alignment: .leading) {
            Text("\(detail.id.prefix(7)) · 已选 \(selection.paths.count) 个文件").font(.subheadline.bold())
            List(detail.files) { file in
                Toggle(file.displayPath, isOn: Binding(get: { selection.paths.contains(file.path) }, set: { included in
                    if included { selection.paths.insert(file.path) } else { selection.paths.remove(file.path) }
                })).lineLimit(1).truncationMode(.middle).help(file.displayPath)
            }
            Button(selection.paths.count == detail.files.count ? "取消全选" : "全选") {
                selection.paths = selection.paths.count == detail.files.count ? [] : Set(detail.files.map(\.path))
            }
        }
    }

    private func batchSelection(_ commits: [CommitNode]) -> some View {
        let visible = filter.isEmpty ? commits : commits.filter { $0.subject.localizedCaseInsensitiveContains(filter) || $0.id.hasPrefix(filter) }
        return VStack(alignment: .leading) {
            TextField("筛选已加载的提交", text: $filter)
            List(visible) { commit in
                Toggle("\(commit.shortID)  \(commit.subject)", isOn: Binding(get: {
                    selection.ids.contains(commit.id)
                }, set: { included in
                    if included {
                        let earlier = Set(commits.prefix(while: { $0.id != commit.id }).map(\.id))
                        let position = selection.ids.firstIndex(where: earlier.contains) ?? selection.ids.count
                        selection.ids.insert(commit.id, at: position)
                    } else {
                        selection.ids.removeAll { $0 == commit.id }
                    }
                })).lineLimit(1).help(commit.subject)
            }
            Text("应用顺序 · 默认从旧到新").font(.subheadline.bold())
            Text("合并提交按第一个父提交计算差异。").font(.caption).foregroundStyle(.secondary)
            List(selection.ids, id: \.self) { id in
                if let index = selection.ids.firstIndex(of: id) {
                    HStack(spacing: 6) {
                        Text("\(index + 1).  \(id.prefix(7))  \(commits.first { $0.id == id }?.subject ?? "")").lineLimit(1)
                        Spacer(minLength: 0)
                        Button { selection.ids.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                            .disabled(index == 0).help("提前应用")
                        Button { selection.ids.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }
                            .disabled(index + 1 == selection.ids.count).help("推迟应用")
                    }.buttonStyle(.borderless)
                }
            }.frame(height: 142)
        }
    }
}

extension FolmiModel {
    func applyHistoryPatch(_ plan: HistoryPatch, title: String, repository: GitRepository) {
        guard self.repository === repository, snapshot?.fingerprint == plan.fingerprint, plan.blocker == nil else { return }
        mutateUndoable(title, succeeded: { [weak self] in
            self?.area = .working
            self?.showSideTab(.changes)
        }) { [weak self] in
            guard let self, self.repository === repository else { throw FolmiError.staleSnapshot }
            if self.editorWorkspace?.documents.contains(where: { $0.isDirty && plan.paths.contains($0.path) }) == true {
                throw FolmiError.unsupported("请先保存相关文件的编辑器改动。")
            }
            let step = try await repository.applyPatch(plan)
            return (step, "已放进工作区 \(plan.files.count) 个文件，暂存区保持不变。\n" + plan.paths.joined(separator: "\n"))
        }
    }
}

private struct PatchPreview: View {
    let data: Data
    var body: some View {
        let limit = 512 * 1024
        VStack(alignment: .leading) {
            ReadOnlyCodeText(text: String(decoding: data.prefix(limit), as: UTF8.self)).id(data)
            if data.count > limit {
                Text("预览仅显示前 512 KB，操作会包含全部内容。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ExportPatchSheet: View {
    @Bindable var model: FolmiModel
    let repository: GitRepository
    let files: [FileChange]
    let area: ChangeArea
    let fingerprint: String
    @Environment(\.dismiss) private var dismiss
    @State private var export: PatchExport?
    @State private var selected: Set<Int> = []
    @State private var errorMessage: String?
    @State private var loadedFingerprint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导出\(area == .staged ? "暂存区" : "工作区")补丁").font(.headline)
            Text("勾选需要的改动块。新增、删除、改名、二进制和权限变化按整个文件导出。").foregroundStyle(.secondary)
            if let export {
                HStack {
                    List(export.parts) { part in
                        Toggle(isOn: Binding(get: { selected.contains(part.id) }, set: { on in
                            if on { selected.insert(part.id) } else { selected.remove(part.id) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(part.path).lineLimit(1).truncationMode(.middle).help(part.path)
                                Text(part.header ?? "整个文件").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }.frame(width: 272)
                    PatchPreview(data: export.data(keeping: selected))
                }
            } else if errorMessage == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Spacer() }
            if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
            if let loadedFingerprint, loadedFingerprint != fingerprint { Text("文件有变化，请重新预览。").foregroundStyle(.orange) }
            HStack {
                if let export {
                    Button(selected.count == export.parts.count ? "取消全选" : "全选") {
                        selected = selected.count == export.parts.count ? [] : Set(export.parts.map(\.id))
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存补丁…") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || loadedFingerprint != fingerprint || model.busy)
            }
        }
        .padding(20).frame(width: 780, height: 496)
        .task {
            do {
                let value = try await repository.exportPatch(files, area: area, expectedFingerprint: fingerprint)
                export = value; selected = Set(value.parts.map(\.id)); loadedFingerprint = fingerprint
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func save() {
        guard let export, !selected.isEmpty, loadedFingerprint == model.snapshot?.fingerprint else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "changes.patch"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        if target.pathComponents.contains(where: { $0.lowercased() == ".git" }) ||
            (target.path.hasPrefix((model.repositoryURL?.resolvingSymlinksInPath().path ?? "") + "/") &&
             FileManager.default.fileExists(atPath: target.path)) {
            errorMessage = "请选择新文件，避免覆盖项目中的文件。"
            return
        }
        do {
            try export.data(keeping: selected).write(to: url, options: .atomic)
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}

private struct RecoverCommitSheet: View {
    @Bindable var model: FolmiModel
    let repository: GitRepository
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [ReflogEntry] = []
    @State private var selected: Int?
    @State private var name = ""
    @State private var filter = ""
    @State private var errorMessage: String?
    @State private var loading = true

    var body: some View {
        let visible = entries.filter {
            filter.isEmpty || $0.commit.hasPrefix(filter) || $0.action.localizedCaseInsensitiveContains(filter) ||
                $0.ref.localizedCaseInsensitiveContains(filter) || $0.subject.localizedCaseInsensitiveContains(filter)
        }
        let entry = visible.first { $0.id == selected }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let taken = model.snapshot?.branches.contains(trimmed) == true
        return VStack(alignment: .leading, spacing: 12) {
            Text("从本地记录找回提交").font(.headline)
            Text("从最近 250 条本地操作中选择提交，新建分支保留这个版本。当前分支和文件不变。⌥⌘Z 可撤销。")
                .foregroundStyle(.secondary)
            TextField("搜索提交编号、说明、分支或操作", text: $filter)
            List(visible, selection: $selected) { record in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(record.commit.prefix(7))  \(record.subject)").lineLimit(1)
                    Text("\(record.ref)  \(record.action)").lineLimit(1).font(.caption).foregroundStyle(.secondary)
                }.tag(record.id)
            }.overlay {
                if loading { ProgressView() }
                else if visible.isEmpty { Text("没有匹配的本地记录。").foregroundStyle(.secondary) }
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
            if taken { Text("已有同名分支，请换个分支名。").foregroundStyle(.orange) }
            HStack {
                TextField("新分支名", text: $name)
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("新建分支") {
                    guard let entry, model.repository === repository else { return }
                    model.createBranch(name, at: entry.commit)
                    dismiss()
                }.disabled(entry == nil || trimmed.isEmpty || taken || model.busy)
            }
        }
        .padding(20).frame(width: 690, height: 500)
        .onChange(of: selected) { _, id in
            if let record = entries.first(where: { $0.id == id }) { name = "codex/recover-" + record.commit.prefix(7) }
        }
        .task {
            do { entries = try await repository.recentRefChanges() }
            catch { errorMessage = error.localizedDescription }
            loading = false
        }
    }
}
