import SwiftUI
import FolmiCore

/// An editable filing aid. Group membership never implies that a file was reviewed.
struct CommitGrouping {
    struct Group: Identifiable {
        let id = UUID()
        var name: String
        var paths: [String]
    }
    var groups: [Group] = []

    init(files: [FileChange], batches: [AIBatch], previous: CommitGrouping? = nil) {
        var remaining = Set(files.filter(\.hasWorking).map(\.path))
        for var old in previous?.groups ?? [] {
            old.paths = old.paths.filter { remaining.remove($0) != nil }
            if !old.paths.isEmpty { groups.append(old) }
        }
        var turns = [String: Set<String>](), turnNames = [String: String]()
        for batch in batches where !batch.undone {
            let touched = Set(batch.paths).intersection(remaining)
            for path in touched { turns[path, default: []].insert(batch.id) }
            // A single turn spanning all files gives no clue for splitting them. Fall back to feature folders.
            if !touched.isEmpty && touched.count < remaining.count {
                let title = String((batch.prompt ?? "").prefix(36)).replacingOccurrences(of: "\n", with: " ")
                turnNames[batch.id] = "\(batch.agentTitle) · " + (title.isEmpty ? batch.started.formatted() : title)
            }
        }
        var stems = [String: String]()
        for path in remaining.sorted() where !Self.testPath(path) {
            stems[Self.stem(path)] = Self.feature(path)
        }
        var buckets = [String: [String]]()
        for path in remaining.sorted() {
            let name: String
            if let ids = turns[path], ids.count > 1 {
                name = "多轮都改过，单独检查"
            } else if let id = turns[path]?.first, let title = turnNames[id] {
                name = title
            } else if Self.testPath(path), let related = stems[Self.stem(path)] {
                name = related
            } else {
                name = Self.feature(path)
            }
            buckets[name, default: []].append(path)
        }
        for name in buckets.keys.sorted() {
            groups.append(Group(name: name, paths: buckets[name] ?? []))
        }
    }

    private static func stem(_ path: String) -> String {
        let value = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        for suffix in [".test", ".spec", "_test", "tests", "test"] where value.hasSuffix(suffix) {
            return String(value.dropLast(suffix.count))
        }
        return value
    }

    private static func testPath(_ path: String) -> Bool {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        return name != stem(path) || path.lowercased().split(separator: "/").contains(where: { ["tests", "test", "__tests__"].contains($0) })
    }

    private static func feature(_ path: String) -> String {
        let parts = path.split(separator: "/").dropLast()
        let generic = ["src", "sources", "lib", "app", "test", "tests", "components", "features", "modules", "pages", "views", "main"]
        if let folder = parts.last(where: { !generic.contains($0.lowercased()) }) { return String(folder) }
        if parts.isEmpty { return "项目根目录" }
        let name = (path as NSString).lastPathComponent
        let prefix = name.prefix(1) + name.dropFirst().prefix(while: { $0.isLowercase || $0.isNumber })
        return prefix.count > 2 ? String(prefix) : stem(path)
    }

    mutating func move(_ paths: Set<String>, to destination: UUID) {
        guard groups.contains(where: { $0.id == destination }) else { return }
        let moved = groups.flatMap(\.paths).filter(paths.contains)
        for i in groups.indices { groups[i].paths.removeAll(where: paths.contains) }
        if let index = groups.firstIndex(where: { $0.id == destination }) { groups[index].paths.append(contentsOf: moved) }
        groups.removeAll { $0.paths.isEmpty }
    }
}

extension FolmiModel {
    func groupingBlocker(_ snapshot: RepositorySnapshot) -> String? {
        if repositoryURL != snapshot.root || self.snapshot?.fingerprint != snapshot.fingerprint { return "项目或改动已变化，请重新打开整理窗口。" }
        if snapshot.operation != nil || snapshot.files.contains(where: \.isConflict) { return "请先解决冲突并完成当前 Git 操作。" }
        if editorWorkspace?.hasUnsavedChanges == true { return "编辑器里有未保存的草稿，请先保存。" }
        if snapshot.files.contains(where: \.hasStaged) { return "暂存区已有内容。请先提交或取消暂存，避免混进这一组。" }
        if amendLast { return "请先关闭「修改上次提交」，再按需求整理。" }
        return nil
    }

    func acceptGroup(_ group: CommitGrouping.Group, snapshot: RepositorySnapshot, prepared: @escaping () -> Void) {
        guard !busy, groupingBlocker(snapshot) == nil, !group.paths.isEmpty else { return }
        let paths = Set(group.paths)
        let files = snapshot.files.filter { $0.hasWorking && paths.contains($0.path) }
        guard files.count == paths.count else { return }
        var accepted = false
        stageFiles(files, succeeded: { accepted = true }, after: { [weak self] in
            guard accepted, let self, self.repositoryURL == snapshot.root, let updated = self.snapshot,
                  Set(updated.files.filter(\.hasStaged).map(\.path)) == paths else { return }
            Task { @MainActor in
                guard !self.busy, self.snapshot?.fingerprint == updated.fingerprint, self.repositoryURL == snapshot.root else { return }
                prepared()
                self.prepareCommitComposer()
            }
        })
    }
}

struct CommitGroupingButton: View {
    let model: FolmiModel
    // A background refresh must invalidate a preview, never substitute a newer file under the same name.
    private struct Request: Identifiable {
        let id = UUID()
        let snapshot: RepositorySnapshot
        let repository: GitRepository
    }
    @State private var request: Request?

    var body: some View {
        Button {
            if let snapshot = model.snapshot, let repository = model.repository {
                request = Request(snapshot: snapshot, repository: repository)
            }
        } label: {
            Label("按需求整理提交", systemImage: "square.stack.3d.up").labelStyle(.iconOnly)
        }
        .controlSize(.small).disabled(model.busy || model.workingCount == 0)
        .help("按需求整理提交…").accessibilityIdentifier("organize-commits")
        .sheet(item: $request) { request in
            CommitGroupingSheet(model: model, repository: request.repository, snapshot: request.snapshot)
                .environment(\.gitRepository, request.repository).folmiSheetStyle()
        }
    }
}

struct CommitGroupingSheet: View {
    let model: FolmiModel
    let repository: GitRepository
    let snapshot: RepositorySnapshot
    private let key: String
    @Environment(\.dismiss) private var dismiss
    @State private var plan: CommitGrouping
    @State private var selected: UUID?
    @State private var paths = Set<String>()
    @State private var confirming = false
    @State private var newName = ""

    init(model: FolmiModel, repository: GitRepository, snapshot: RepositorySnapshot) {
        self.model = model; self.repository = repository; self.snapshot = snapshot
        let key = snapshot.root.path + "\0" + snapshot.branch
        self.key = key
        let plan = CommitGrouping(files: snapshot.files, batches: model.turnChoices, previous: model.commitGroupings[key])
        _plan = State(initialValue: plan)
        _selected = State(initialValue: plan.groups.first?.id)
    }

    private var group: CommitGrouping.Group? { plan.groups.first { $0.id == selected } ?? plan.groups.first }
    private var files: [FileChange] {
        let included = Set(group?.paths ?? [])
        return snapshot.files.filter { included.contains($0.path) }
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("按需求整理提交").font(.headline)
                Text("按 AI 轮次、目录和测试文件名建议分组。选中文件可调整归属。").foregroundStyle(.secondary)
                Spacer()
                Button("重新分组") {
                    plan = CommitGrouping(files: snapshot.files, batches: model.turnChoices)
                    selected = plan.groups.first?.id; paths.removeAll()
                }.help("清除本次手动分组，重新按轮次和文件名建议")
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            HSplitView {
                List(plan.groups, selection: $selected) { item in
                    HStack { Text(item.name).lineLimit(2); Spacer(); Text("\(item.paths.count)").foregroundStyle(.secondary) }
                        .tag(item.id)
                }.frame(minWidth: 145, idealWidth: 185, maxWidth: 280)
                VStack(alignment: .leading) {
                    if let i = plan.groups.firstIndex(where: { $0.id == selected }) {
                        TextField("分组名", text: $plan.groups[i].name).textFieldStyle(.roundedBorder)
                    }
                    List(files, selection: $paths) { file in
                        Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path).tag(file.path)
                    }
                    Menu("将选中 \(paths.count) 个文件移到…") {
                        ForEach(plan.groups.filter { $0.id != selected }) { item in
                            Button(item.name) { move(to: item.id) }
                        }
                    }.disabled(paths.isEmpty || plan.groups.count < 2)
                    HStack {
                        TextField("新组名称", text: $newName).textFieldStyle(.roundedBorder)
                        Button("拆到新组") {
                            let item = CommitGrouping.Group(name: newName, paths: [])
                            plan.groups.append(item); move(to: item.id); newName = ""
                        }.disabled(paths.isEmpty || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.padding(.horizontal, 8).frame(minWidth: 220, idealWidth: 280, maxWidth: 400)
                if let file = files.first(where: { paths.contains($0.path) }) ?? files.first {
                    ReadOnlyChangePane(layout: model.diffLayout, titles: ("暂存区", "工作区")) {
                        try await repository.diff(for: file, area: .working, snapshotFingerprint: snapshot.fingerprint)
                    }.id(file.path)
                }
            }
            Divider()
            HStack {
                let blocker = model.groupingBlocker(snapshot)
                Text(blocker ?? "整组收下后进入提交预览。其余分组留在工作区，提交后可回来继续。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("收下整组 \(files.count) 个文件并预览…") { confirming = true }
                    .disabled(blocker != nil || model.busy || files.isEmpty)
                    .confirmationDialog("收下整组改动？", isPresented: $confirming, presenting: group) { item in
                        Button("收下 \(item.paths.count) 个文件") {
                            model.acceptGroup(item, snapshot: snapshot) { dismiss() }
                        }
                    } message: { item in
                        Text("「\(item.name)」的全部 \(item.paths.count) 个文件都会进入暂存区，⌥⌘Z 可撤销。仍需手动确认提交。\n\n" + item.paths.prefix(8).joined(separator: "\n"))
                    }
            }
        }
        .padding(16).frame(width: min(1200, screen.width - 80), height: min(710, screen.height - 100))
        .onChange(of: selected) { _, _ in paths.removeAll() }
        .onDisappear { model.commitGroupings[key] = plan }
    }

    private func move(to id: UUID) {
        plan.move(paths, to: id)
        paths.removeAll()
        if !plan.groups.contains(where: { $0.id == selected }) { selected = id }
    }
}
