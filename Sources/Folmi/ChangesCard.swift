import SwiftUI
import AppKit
import FolmiCore

/// The left block: the file tree and the Git changes (with the commit box) as two tabs.
struct SideCard: View {
    let model: FolmiModel
    let tracker: PaneFocusTracker
    @Binding var treeQuery: String
    let treeExpansion: ProjectTreeExpansion
    @State private var groupChangesByFolder = false

    var body: some View {
        let _ = PerfLog.body("SideCard")
        let tab = model.paneLayout.sideTab
        folmiCard(.changes, model: model, tracker: tracker) {
            PaneTabGroup {
                // A click switches with motion; a switch the app makes (a shortcut, a restore) lands at once.
                PaneTab(title: SideTab.files.title, selected: tab == .files) { withMotion(Motion.state) { model.showSideTab(.files) } }
                PaneTab(title: SideTab.changes.title, count: model.snapshot?.files.count, dot: model.openingBanner != nil && tab != .changes,
                        selected: tab == .changes) { withMotion(Motion.state) { model.showSideTab(.changes) } }
            }
        } accessory: {
            if model.isDemo {
                Text("演示").themedFont(.caption2.weight(.medium), points: 10)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .themedCapsule(ThemeColor(token: .accent, opacity: 0.12))
            }
        } content: {
            // The pages stack while one replaces the other, so neither pushes the other down mid-switch.
            ZStack {
                if tab == .files {
                    TreePane(model: model, query: $treeQuery, expansion: treeExpansion)
                        .transition(.tabContent(fromTrailing: false))
                } else {
                    ChangesPane(model: model, groupByFolder: $groupChangesByFolder)
                        .transition(.tabContent(fromTrailing: true))
                }
            }
            .onChange(of: model.repositoryURL?.path) { _, _ in treeExpansion.reset(); treeQuery = "" }
        }
    }
}

struct TreePane: View {
    let model: FolmiModel
    @Binding var query: String
    let expansion: ProjectTreeExpansion
    /// What is typed. The tree (and the window state holding `query`) follows after a short pause, so typing does not
    /// redraw the window and refilter thousands of files on every key.
    @State private var typed: String?
    /// The folder a 新建文件 box is open for ("" is the project root).
    @State private var newFileFolder: String?
    @State private var newFileName = ""
    /// The file or folder a 重命名 box is open for.
    @State private var renamePath: String?
    @State private var renameName = ""
    /// The file or folder waiting for 删除 to be confirmed.
    @State private var deletePath: String?

    var body: some View {
        let _ = PerfLog.body("TreePane")
        let text = typed ?? query
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                TextField("按文件名筛选…", text: Binding(get: { text }, set: { typed = $0 }))
                    .themedTextField()
                    .onSubmit { typed.map { query = $0 } }
                    .task(id: typed) {
                        guard let typed, typed != query else { return }
                        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                        query = typed
                    }
                    .onChange(of: query) { _, new in if typed != new { typed = nil } }
                PaneIconButton(symbol: "doc.badge.plus", help: "在项目根目录新建文件（文件夹上右键可以建在里面）") { askNewFile(in: "") }
                    .disabled(model.busy || model.projectTree == nil)
            }
            .padding(.horizontal, 10).padding(.top, 8)
            .padding(.bottom, text.trimmingCharacters(in: .whitespaces).isEmpty ? 8 : 4)
            // The field filters names; the words inside files are 全局搜索's job, one click away.
            if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                HStack(spacing: 4) {
                    QuietButton(title: "在文件内容里搜索「\(text.trimmingCharacters(in: .whitespaces))」 ⌘⇧F") {
                        model.projectSearchQuery = text.trimmingCharacters(in: .whitespaces)
                        model.openProjectSearch()
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6).padding(.bottom, 6)
            }
            if model.treeLoading { WaitingIndicator("读取文件树…").controlSize(.small).padding(8) }
            if let error = model.treeError {
                Label(error, systemImage: "exclamationmark.triangle").themedFont(.caption, points: 10).foregroundStyle(.secondary).padding(12)
                Spacer(minLength: 0)
            } else if let tree = model.projectTree {
                let indicators = model.fileChangeIndicators
                ProjectFileTreeView(nodes: tree.roots, query: query,
                                    selectedPath: model.content == .editor ? model.editorChrome?.selected : model.selectedFileID,
                                    changedPaths: indicators.paths, busy: model.busy,
                                    onOpen: model.editPath, onPreview: model.previewPath,
                                    changeCodes: indicators.codes, taskCounts: model.taskCounts,
                                    root: model.repositoryURL,
                                    onShowChanges: model.showChanges(ofPath:), onShowHistory: model.showFileHistory,
                                    onTerminalHere: model.openTerminal(at:isDirectory:),
                                    onSendPath: { model.sendTextToTerminal($0) },
                                    onIgnore: { model.ignorePath($0, folder: $1) },
                                    onLoadFolder: model.loadTreeFolder,
                                    onNewFile: askNewFile(in:),
                                    onRename: askRename(_:), onDelete: { deletePath = $0 }, renameBlocker: model.renameBlocker,
                                    workspace: model.editorWorkspace,
                                    expansion: expansion)
                    .id(model.repositoryURL?.path)
                // One line: the count, then why it may be incomplete (the limit notice already says so).
                Text(tree.notice.map { "\(tree.fileCount.formatted()) 个文件 · \($0)" } ?? "\(tree.fileCount.formatted()) 个文件")
                    .themedFont(.caption2, points: 10).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6)
            } else { Spacer(minLength: 0) }
        }
        .alert("新建文件", isPresented: Binding(get: { newFileFolder != nil }, set: { if !$0 { newFileFolder = nil } })) {
            TextField("文件名，例如 notes.md 或 docs/notes.md", text: $newFileName)
            Button("新建") {
                if let folder = newFileFolder { model.createFile(named: newFileName, in: folder) }
                newFileFolder = nil
            }
            .disabled(newFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newFileProblem != nil)
            Button("取消", role: .cancel) { newFileFolder = nil }
        } message: {
            Text(newFileProblem ?? "建在\(newFileFolder.map { $0.isEmpty ? "项目根目录" : "「\($0)」" } ?? "")里，是一个空文件，建好后直接打开。名字里带 / 会顺便建文件夹。⌥⌘Z 可撤销。")
        }
        .alert("重命名", isPresented: Binding(get: { renamePath != nil }, set: { if !$0 { renamePath = nil } })) {
            TextField("新名字", text: $renameName)
            Button("改名") {
                if let path = renamePath { model.renameFile(path, to: renameName) }
                renamePath = nil
            }
            .disabled(renameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || renameProblem != nil)
            Button("取消", role: .cancel) { renamePath = nil }
        } message: {
            Text(renameProblem ?? "「\(renamePath ?? "")」改成什么？只改磁盘上的文件，名字里带 / 会挪到对应的文件夹。⌥⌘Z 可撤销。")
        }
        .alert(deleteIsFolder ? "删除文件夹" : "删除文件", isPresented: Binding(get: { deletePath != nil }, set: { if !$0 { deletePath = nil } })) {
            Button("移到废纸篓", role: .destructive) {
                if let path = deletePath { model.deleteItem(path) }
                deletePath = nil
            }
            Button("取消", role: .cancel) { deletePath = nil }
        } message: {
            Text("「\(deletePath ?? "")」\(deleteIsFolder ? "和里面的所有文件" : "")会移到废纸篓。⌥⌘Z 可以放回来，也能在废纸篓里找回。")
        }
    }

    private var deleteIsFolder: Bool {
        guard let path = deletePath, let root = model.repositoryURL else { return false }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private func askRename(_ path: String) {
        renameName = (path as NSString).lastPathComponent
        renamePath = path
    }

    /// Why the typed name cannot be used, worked out before 改名 is pressed.
    private var renameProblem: String? {
        guard let path = renamePath, let root = model.repositoryURL,
              !renameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            let target = try GitRepository.newFilePath(renameName, in: (path as NSString).deletingLastPathComponent)
            if target == path { return nil }
            if target.lowercased() == path.lowercased() { return "只改字母大小写暂不支持。" }
            if target.lowercased().hasPrefix(path.lowercased() + "/") { return "不能把文件夹挪进它自己里面。" }
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(target).path) { return "已经有 \(target) 了，换个名字。" }
            return nil
        } catch { return error.localizedDescription }
    }

    private func askNewFile(in folder: String) {
        newFileName = ""
        newFileFolder = folder
    }

    /// Why the typed name cannot be created, worked out before 新建 is pressed.
    private var newFileProblem: String? {
        guard let folder = newFileFolder, let root = model.repositoryURL,
              !newFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            let path = try GitRepository.newFilePath(newFileName, in: folder)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory) {
                return isDirectory.boolValue ? "已经有叫这个名字的文件夹了。" : "已经有 \(path) 了，换个名字。"
            }
            return nil
        } catch { return error.localizedDescription }
    }
}

struct ChangesPane: View {
    @Bindable var model: FolmiModel
    @Binding var groupByFolder: Bool
    var filePasteboard: NSPasteboard = .general
    @State private var collapsedFolders: [ChangeArea: Set<String>] = [:]
    @State private var searchCollapsedFolders: [ChangeArea: Set<String>] = [:]
    @State private var expandedLargeFolders: [ChangeArea: Set<String>] = [:]
    @State private var searchExpandedLargeFolders: [ChangeArea: Set<String>] = [:]
    @State private var stagedRows = ChangeListRowCache()
    @State private var workingRows = ChangeListRowCache()
    @State private var stashSelection: Set<String> = []
    @State private var patchTool: HistoryTool?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = PerfLog.body("ChangesPane")
        let filesStart = ContinuousClock.now
        let staged = stagedRows.files(model.snapshot, in: .staged, query: model.fileSearch, prepared: preparedTree(in: .staged))
        let working = workingRows.files(model.snapshot, in: .working, query: model.fileSearch, prepared: preparedTree(in: .working))
        let _ = PerfLog.spend("ChangesPane.filter", since: filesStart)
        let forcedGrouping = staged.count > ChangeListRow.automaticGroupingThreshold || working.count > ChangeListRow.automaticGroupingThreshold
        let selectionIsLarge = (model.area == .staged ? staged.count : working.count) > ChangeListRow.automaticGroupingThreshold
        let revealKey = selectionKey + (selectionIsLarge ? ":large" : ":small")
        let unreviewed = model.unreviewedStaged
        let unreviewedWarning: String? = unreviewed.isEmpty ? nil : "\(unreviewed.values.reduce(0, +)) 处没验收"
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                TextField("搜索改动…", text: $model.fileSearch).themedTextField()
                PaneIconButton(symbol: groupByFolder ? "list.bullet" : "folder",
                               help: forcedGrouping ? ChangeListRow.forcedGroupingHelp : (groupByFolder ? "切换为平铺展示" : "切换为按文件夹展示")) {
                    // A short list regroups in place, rows sliding to their folders; a long one switches at once.
                    if staged.count + working.count <= Motion.disclosureRowLimit {
                        withMotion(Motion.reveal) { groupByFolder.toggle() }
                    } else {
                        groupByFolder.toggle()
                    }
                }
                .disabled(forcedGrouping)
                .accessibilityIdentifier("changes.layout")
            }.padding(10)
            if let operation = model.snapshot?.operation {
                OperationNotice(model: model, operation: operation).padding(.horizontal, 10).padding(.bottom, 8)
            } else if model.snapshot?.files.contains(where: \.isConflict) == true
                        || model.repositoryURL.map({ model.conflictedRestores[$0.path] != nil }) == true {
                RestoreConflictNotice(model: model).padding(.horizontal, 10).padding(.bottom, 8)
            }
            ForEach(model.conflictingReviews) { watch in
                ReviewConflictNotice(model: model, watch: watch).padding(.horizontal, 10).padding(.bottom, 8)
            }
            if let target = model.githubBranchTarget, model.githubStatuses[target]?.pullRequest != nil {
                GitHubStatusBadge(model: model, target: target)
                    .id(target).padding(.horizontal, 10).padding(.bottom, 8)
            }
            if staged.isEmpty && working.isEmpty {
                if model.fileSearch.isEmpty, model.snapshot?.files.isEmpty == true {
                    if model.diffPageShowsWrapUp {
                        panePlaceholder(symbol: "checkmark.circle", title: "没有改动", detail: "今天的收尾情况在右边。")
                    } else { DoneState(model: model) }
                }
                else { panePlaceholder(symbol: "magnifyingglass", title: "没有匹配的改动", detail: "换个关键词，或清空搜索。") }
            } else {
                ReviewEntryRow(model: model).padding(.horizontal, 10).padding(.bottom, 6)
                HStack {
                    Text("已选\(model.area == .staged ? "暂存区" : "工作区") \(model.selectedFileIDs.count) 项")
                        .themedFont(.caption, points: 11).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if !model.selectedFileIDs.isEmpty {
                        QuietButton(title: model.area == .staged ? "取消暂存所选" : "暂存所选", action: model.toggleStageSelectedFiles)
                            .disabled(model.busy)
                    }
                    QuietButton(title: "编辑所选") { model.editSelectedFiles() }
                }.padding(.horizontal, 12).padding(.bottom, 6)
                HStack {
                    Button("暂放全部改动（\(model.snapshot?.files.count ?? 0) 个文件）") { model.stashAllChanges() }
                        .buttonStyle(.themedLink).themedFont(.caption, points: 11)
                        .help("包括暂存区、工作区和新文件；完成后可点恢复或按 ⌥⌘Z")
                    Spacer()
                }.padding(.horizontal, 12).padding(.bottom, 8)
                // Both groups at once: what the next commit takes (暂存区) above what is still only on disk (工作区).
                // A file changed in both shows in both. Rows are tagged "area:path"; picking rows in the other group
                // moves the selection (and the diff) there.
                ScrollViewReader { proxy in
                List(selection: Binding(get: { Set(model.selectedFileIDs.map { model.area.rawValue + ":" + $0 }) },
                                        set: { select($0) })) {
                    Section {
                        if staged.isEmpty {
                            Text(model.fileSearch.isEmpty ? "还没有暂存的文件。暂存后会出现在这里，提交时只提交这一组。" : "没有匹配的已暂存文件")
                                .themedFont(.caption, points: 10).foregroundStyle(.secondary).padding(.vertical, 2)
                                .selectionDisabled()
                        }
                        fileRows(staged, in: .staged, unreviewed: unreviewed)
                    } header: {
                        stagedHeader(staged, warning: unreviewedWarning)
                    }
                    Section {
                        if working.isEmpty {
                            Text(model.fileSearch.isEmpty ? "工作区没有别的改动。" : "没有匹配的工作区改动")
                                .themedFont(.caption, points: 10).foregroundStyle(.secondary).padding(.vertical, 2)
                                .selectionDisabled()
                        }
                        fileRows(working, in: .working)
                    } header: {
                        GroupHeader(title: "工作区", detail: "未暂存", count: working.count, token: .modified,
                                    onSelectAll: { model.selectFiles(Set(working.map(\.id)), in: .working) },
                                    moveAll: ("全部暂存", { model.stageFiles(working) }), busy: model.busy)
                    }
                }
                // Keep double-click and multi-selection with the native list.
                .contextMenu(forSelectionType: String.self, menu: rowMenu) { tags in
                    if let (_, files) = files(for: tags), files.count == 1 { model.editPath(files[0].path) }
                }
                .onKeyPress("c", phases: .down) { press in
                    guard press.modifiers == .command else { return .ignored }
                    let files = (model.area == .staged ? staged : working).filter { model.selectedFileIDs.contains($0.id) }
                    guard !files.isEmpty else { return .ignored }
                    if !FileActionsMenu.copyFiles(fileURLs(files), to: filePasteboard) { NSSound.beep() }
                    return .handled
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden).disabled(model.busy)
                .onChange(of: model.reviewBrowsingFileKey) { _, key in
                    if let key { proxy.scrollTo(key) }
                }
                .task(id: revealKey) {
                    // Let a project change reset its folders before revealing the restored selection.
                    await Task.yield()
                    guard !Task.isCancelled, let path = model.selectedFileID,
                          model.filesInArea.contains(where: { $0.id == path }) else { return }
                    guard model.fileSearch.isEmpty || path.localizedCaseInsensitiveContains(model.fileSearch) else { return }
                    reveal(path, in: model.area)
                    if selectionIsLarge {
                        let cache = model.area == .staged ? stagedRows : workingRows
                        cache.revealedSelection = revealKey
                    }
                    let key = model.area.rawValue + ":" + path
                    PerfLog.afterFrame { proxy.scrollTo(key) }
                }
                .onChange(of: model.snapshot?.fingerprint, initial: true) { _, _ in
                    if let root = model.snapshot?.root { PerfLog.largeProjectListReady(root: root) }
                }
                .task(id: model.theme.style.instrument ? model.snapshot?.fingerprint : nil) { await model.loadLineCounts() }
                // A file taken in leaves 工作区 and arrives in 暂存区 (and an agent's new file fades in) instead of the
                // list being redrawn under the pointer. Long lists change at once.
                .motionAfterFirst(Motion.reveal, value: staged.count + working.count <= Motion.disclosureRowLimit && !forcedGrouping
                                  ? model.snapshot?.fingerprint : nil, scope: model.snapshot?.root)
                .transaction { transaction in
                    // Large repositories can apply thousands of row identities in one update.
                    if forcedGrouping { transaction.animation = nil; transaction.disablesAnimations = true }
                }
                }
            }
            if let count = model.snapshot?.stashCount, count > 0 {
                StashEntryRow(model: model, count: count).padding(.horizontal, 10).padding(.bottom, 8)
            }
            if let snapshot = model.snapshot, let range = UpstreamRange(snapshot) {
                Divider()
                UpstreamJournal(model: model, range: range).id(range)
            }
            Divider()
            CommitSection(model: model)
        }
        .task(id: model.repositoryURL) { await model.showGitHubStatusOnFirstChangesDisplay() }
        .sheet(isPresented: Binding(get: { !stashSelection.isEmpty }, set: { if !$0 { stashSelection = [] } })) {
            if let snapshot = model.snapshot {
                SelectStashFiles(model: model, snapshot: snapshot, message: "", selected: stashSelection).folmiSheetStyle()
            }
        }
        .sheet(item: $patchTool) { tool in
            HistoryToolSheet(model: model, tool: tool).folmiSheetStyle()
        }
        .onChange(of: model.fileSearch) { _, _ in
            searchCollapsedFolders.removeAll()
            searchExpandedLargeFolders.removeAll()
        }
        .onChange(of: model.repositoryURL) { _, _ in
            collapsedFolders.removeAll()
            searchCollapsedFolders.removeAll()
            if !expandedLargeFolders.isEmpty { expandedLargeFolders.removeAll() }
            if !searchExpandedLargeFolders.isEmpty { searchExpandedLargeFolders.removeAll() }
            stagedRows.revealedSelection = nil; workingRows.revealedSelection = nil
        }
    }

    private var selectionKey: String {
        (model.repositoryURL?.path ?? "") + ":" + model.area.rawValue + ":" + (model.selectedFileID ?? "")
    }

    private func reveal(_ path: String, in group: ChangeArea) {
        let cache = group == .staged ? stagedRows : workingRows
        let large = cache.files(model.snapshot, in: group, query: model.fileSearch, prepared: preparedTree(in: group)).count > ChangeListRow.automaticGroupingThreshold
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            if model.fileSearch.isEmpty {
                if collapsedFolders[group]?.contains(parent) == true { collapsedFolders[group]?.remove(parent) }
                if large, expandedLargeFolders[group]?.contains(parent) != true { expandedLargeFolders[group, default: []].insert(parent) }
            } else {
                if searchCollapsedFolders[group]?.contains(parent) == true { searchCollapsedFolders[group]?.remove(parent) }
                if large, searchExpandedLargeFolders[group]?.contains(parent) != true { searchExpandedLargeFolders[group, default: []].insert(parent) }
            }
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    private func preparedTree(in group: ChangeArea) -> ChangeListTree? {
        guard model.fileSearch.isEmpty else { return nil }
        return fullTree(in: group)
    }

    private func fullTree(in group: ChangeArea) -> ChangeListTree? {
        guard let input = model.changeListInput,
              input.root == model.snapshot?.root, input.fingerprint == model.snapshot?.fingerprint else { return nil }
        return group == .staged ? input.staged : input.working
    }

    private func stagedHeader(_ staged: [FileChange], warning: String?) -> GroupHeader {
        GroupHeader(title: "暂存区", detail: "将会提交", count: staged.count, token: .added,
                    onSelectAll: { model.selectFiles(Set(staged.map(\.id)), in: .staged) },
                    moveAll: ("全部取消", { model.unstageFiles(staged) }), warning: warning, busy: model.busy)
    }

    private func fileRows(_ files: [FileChange], in group: ChangeArea, unreviewed: [String: Int] = [:]) -> some View {
        let collapsed = model.fileSearch.isEmpty ? $collapsedFolders : $searchCollapsedFolders
        let expandedLarge = model.fileSearch.isEmpty ? $expandedLargeFolders : $searchExpandedLargeFolders
        let cache = group == .staged ? stagedRows : workingRows
        let large = files.count > ChangeListRow.automaticGroupingThreshold
        var expanded = expandedLarge.wrappedValue[group, default: []]
        // Include a navigation target in the first projection instead of updating the large table twice.
        // Mount an editor's selection later: List can echo its initial selection as a navigation action.
        if large, model.content == .diff, group == model.area, cache.revealedSelection != selectionKey + ":large",
           let path = model.selectedFileID, files.contains(where: { $0.id == path }) {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                expanded.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        let rowsStart = ContinuousClock.now
        let rows = cache.rows(files, grouped: groupByFolder, collapsed: collapsed.wrappedValue[group, default: []],
                              expanded: expanded, prepared: preparedTree(in: group))
        PerfLog.spend("ChangesPane.rows", since: rowsStart)
        let folderCounts = cache.counts
        let grouped = groupByFolder || large
        let groupPrefix = group.rawValue + ":"
        let toggleFolder: (String, Bool) -> Void = { path, isExpanded in
            if large {
                // Thousands of files: the folder changes at once.
                if isExpanded {
                    expandedLarge.wrappedValue[group, default: []] = expandedLarge.wrappedValue[group, default: []].filter {
                        $0 != path && !$0.hasPrefix(path + "/")
                    }
                } else {
                    expandedLarge.wrappedValue[group, default: []].insert(path)
                }
            } else {
                // A folder of a few files opens under its row, as the file tree does; a big one opens at once.
                let prefix = path + "/"
                let toggle = {
                    if isExpanded { collapsed.wrappedValue[group, default: []].insert(path) }
                    else { collapsed.wrappedValue[group, default: []].remove(path) }
                }
                if files.lazy.filter({ $0.path.hasPrefix(prefix) }).count <= Motion.disclosureRowLimit {
                    withMotion(Motion.reveal, toggle)
                } else {
                    toggle()
                }
            }
        }
        return ForEach(rows) { item in
            let fileTag = item.fileID.map { groupPrefix + $0 }
            let content = changeRowContent(item, in: group, unreviewed: unreviewed, grouped: grouped,
                                           folderCounts: large ? folderCounts : [:], toggleFolder: toggleFolder)
            content
                .tag(fileTag ?? item.id)
                .id(fileTag ?? groupPrefix + item.id)
                .selectionDisabled(item.fileID == nil)
                .listRowBackground(rowBackground(item, in: group))
        }
    }

    private func changeRowContent(_ item: ChangeListRow, in group: ChangeArea, unreviewed: [String: Int], grouped: Bool,
                                  folderCounts: [String: Int], toggleFolder: @escaping (String, Bool) -> Void) -> some View {
        // A single row container lets List index rows directly instead of walking the ForEach again.
        VStack(spacing: 0) {
            switch item {
            case let .file(file, depth):
                row(file, group, depth: depth, unreviewed: unreviewed[file.path] != nil, grouped: grouped)
            case let .folder(path, depth, expanded):
                folderRow(path, depth: depth, expanded: expanded, count: folderCounts[path]) {
                    toggleFolder(path, expanded)
                }
                .contextMenu { folderMenu(path, in: group) }
            }
        }
    }

    private func rowBackground(_ item: ChangeListRow, in group: ChangeArea) -> SelectedRowBackground {
        let selected = model.area == group && item.fileID.map { model.selectedFileIDs.contains($0) } == true
        return SelectedRowBackground(selected: selected, focused: model.paneLayout.focused == .changes)
    }

    private func folderRow(_ path: String, depth: Int, expanded: Bool, count: Int?, action: @escaping () -> Void) -> some View {
        let name = (path as NSString).lastPathComponent
        return Button(action: action) {
            HStack(spacing: 5) {
                DisclosureChevron(expanded: expanded).foregroundStyle(.secondary).frame(width: 10)
                Image(systemName: expanded ? "folder.fill" : "folder")
                    .foregroundStyle(ThemeColor(token: .accent)).frame(width: 15)
                    .motionContent(expanded)
                Text(name).lineLimit(1).truncationMode(.middle)
                if !expanded, let count {
                    Text(count.formatted()).foregroundStyle(.secondary).monospacedDigit().transition(.opacity)
                }
            }
            .padding(.leading, CGFloat(depth) * 16)
            .padding(.vertical, model.theme.style.rowPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressableRow)
        .accessibilityLabel("\(name)，文件夹")
        .accessibilityValue(expanded ? "已展开" : "已折叠")
    }

    private func row(_ file: FileChange, _ group: ChangeArea, depth: Int, unreviewed: Bool, grouped: Bool) -> some View {
        let key = group.rawValue + ":" + file.id
        let selected = model.area == group && model.selectedFileIDs.contains(file.id)
        let browsing = model.content == .allChanges && model.reviewBrowsingFileKey == key
        let reselect = selected && model.content == .editor && model.selectedFileIDs.count == 1
        let focused = model.paneLayout.focused == .changes
        let indent = grouped ? CGFloat(depth) * 16 + 15 : 0
        return FileChangeRow(file: file, area: group, counts: model.theme.style.instrument ? model.lineCounts[key] : nil,
                             onAccent: selected && focused && model.theme.selection(dark: colorScheme == .dark) == .solid,
                             unreviewed: unreviewed, showsDirectory: !grouped)
            .padding(.leading, indent)
            .padding(.vertical, model.theme.style.rowPadding)
            .background(ListHighlightSuppressor())
            .overlay(alignment: .trailing) {
                if reselect {
                    // A click on the only selected row doesn't generate a selection change.
                    Button { model.selectFiles([file.id], in: group) } label: {
                        Color.clear.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("查看 \(file.path) 的差异")
                }
                if browsing {
                    Circle().fill(ThemeColor(token: .accent)).frame(width: 5, height: 5)
                        .offset(x: 7).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityValue(browsing ? "正在浏览" : "")
    }

    private func files(for tags: Set<String>) -> (group: ChangeArea, files: [FileChange])? {
        guard let first = tags.first, let group = ChangeArea(rawValue: String(first.prefix { $0 != ":" })) else { return nil }
        let prefix = group.rawValue + ":"
        let paths = Set(tags.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
        let files = (model.snapshot?.files ?? []).filter { paths.contains($0.id) && (group == .working ? $0.hasWorking : $0.hasStaged) }
        return files.isEmpty ? nil : (group, files)
    }

    /// Right-click acts on the clicked row, or on the whole selection when the row is part of it (the list decides).
    @ViewBuilder private func rowMenu(_ tags: Set<String>) -> some View {
        if let (group, files) = files(for: tags) {
            let count = files.count > 1 ? " \(files.count) 个文件" : ""
            if group == .working {
                Button("暂存\(count)") { model.stageFiles(files) }.disabled(model.busy)
                DiscardFilesButton(model: model, files: files)
            } else {
                Button("取消暂存\(count)") { model.unstageFiles(files) }.disabled(model.busy)
            }
            Button("暂放所选\(count)…") { stashSelection = Set(files.map(\.path)) }
                .disabled(model.busy || model.stashBlocker(workingOnly: false) != nil || files.contains(where: \.isSubmodule))
                .help(model.stashBlocker(workingOnly: false) ?? "所选文件的工作区和暂存区改动一起暂放")
            Button("导出所选文件或改动块…") { patchTool = .export(files, group) }
                .disabled(model.busy || files.contains { $0.isConflict || $0.isSubmodule })
                .help("可导出普通文件的补丁，冲突文件和子模块需先单独处理")
            Button("导入补丁…") { patchTool = HistoryTool.openPatch() }.disabled(model.busy)
            Divider()
            Button(files.count > 1 ? "编辑这 \(files.count) 个文件" : "编辑") {
                // Several rows in the menu are always the selection.
                if files.count == 1 { model.editPath(files[0].path) } else { model.editSelectedFiles() }
            }
            let urls = fileURLs(files)
            Button("复制文件") {
                if !FileActionsMenu.copyFiles(urls, to: filePasteboard) { NSSound.beep() }
            }
            .disabled(urls.isEmpty || urls.contains { !FileManager.default.fileExists(atPath: $0.path) })
            if files.count == 1, model.content == .allChanges,
               model.visibleAllChanges.contains(where: { $0.area == group && $0.file.id == files[0].id }) {
                Button("在全部改动中定位") { model.reviewFileJump = ReviewFileJump(key: group.rawValue + ":" + files[0].id) }
            }
            if files.count == 1 {
                Button("只看这个文件的提交历史") { model.showFileHistory(files[0].path) }.disabled(!model.hasSnapshot || model.busy)
                Button("忽略这个文件（加进 .gitignore）") { model.ignorePath(files[0].path, folder: false) }.disabled(model.busy)
            }
        }
    }

    @ViewBuilder private func folderMenu(_ path: String, in area: ChangeArea) -> some View {
        let prefix = path + "/"
        let files = fullTree(in: area)?.files(inFolder: path) ?? (model.snapshot?.files ?? []).filter {
            $0.path.hasPrefix(prefix) && (area == .working ? $0.hasWorking : $0.hasStaged)
        }
        if area == .working {
            Button("暂存整个文件夹") { model.stageFiles(files) }.disabled(model.busy || files.isEmpty)
            DiscardFilesButton(model: model, files: files)
        } else {
            Button("取消暂存整个文件夹") { model.unstageFiles(files) }.disabled(model.busy || files.isEmpty)
        }
    }

    private func fileURLs(_ files: [FileChange]) -> [URL] {
        guard let root = model.repositoryURL else { return [] }
        return files.map { root.appendingPathComponent($0.path) }
    }

    /// The group of the rows just added wins; rows of the other group drop out of the selection.
    private func select(_ tags: Set<String>) {
        if model.content == .allChanges, tags.count == 1, let key = tags.first,
           model.visibleAllChanges.contains(where: { $0.allChangesKey == key }) {
            model.reviewFileJump = ReviewFileJump(key: key)
            return
        }
        let current = Set(model.selectedFileIDs.map { model.area.rawValue + ":" + $0 })
        // When the first changed row appears, List echoes the selection made by the refresh.
        if model.content == .editor, tags == current { return }
        let added = tags.subtracting(current)
        let group: ChangeArea = added.first.flatMap { ChangeArea(rawValue: String($0.prefix { $0 != ":" })) } ?? model.area
        let prefix = group.rawValue + ":"
        let paths = Set(tags.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
        if model.commitPreviewOrigin != nil, paths.count == 1, let path = paths.first,
           model.commitPreviewFiles(in: group).contains(where: { $0.path == path }) {
            model.previewCommit(in: group, path: path)
        } else {
            model.selectFiles(paths, in: group)
        }
    }
}

struct DiscardFilesButton: View {
    let model: FolmiModel
    let files: [FileChange]
    var diff: FileDiff?

    var body: some View {
        let blocker = model.discardBlocker(files)
        Button(files.allSatisfy(\.isNewInWorktree) ? "删除新文件…" : "丢弃改动…", role: .destructive) {
            model.askDiscardFiles(files, diff: diff)
        }
        .disabled(model.busy || files.isEmpty || blocker != nil)
        .help(blocker ?? "确认后执行，⌥⌘Z 可撤销")
    }
}

/// A change-list group's title: name, what it means, and a count that rolls as files move.
struct GroupHeader: View {
    let title: String
    let detail: String
    let count: Int
    let token: ThemeToken
    var onSelectAll: (() -> Void)? = nil
    /// Moves every file of the group to the other one: 全部暂存 / 全部取消.
    var moveAll: (title: String, action: () -> Void)? = nil
    /// Something about the group that needs a look (暂存区: hunks that went in without being accepted).
    var warning: String? = nil
    var busy = false
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(ThemeColor(token: token)).frame(width: 6, height: 6)
            Text(title).themedFont(.system(size: 11.5, weight: .semibold), points: 11.5).foregroundStyle(ThemeColor(token: .foreground))
            Text("\(count)").themedFont(.system(size: 11, weight: .medium).monospacedDigit(), points: 11).foregroundStyle(.secondary)
                .motionContent(count, transition: .numericText())
            Text(detail).themedFont(.caption2, points: 10).foregroundStyle(.secondary)
            if let warning {
                Text("· " + warning).themedFont(.caption2, points: 10).foregroundStyle(ThemeColor(token: .modified)).lineLimit(1)
                    .help("这些改动不是在 Folmi 里收下或暂存的（agent 或终端执行了 git add、合并等），提交前先在逐个验收里看一遍")
            }
            Spacer(minLength: 0)
            if let onSelectAll, count > 0 {
                Button("全选", action: onSelectAll).buttonStyle(.themedLink)
                    .themedFont(.caption, points: 11).accessibilityLabel("全选\(title) \(count) 个文件")
            }
            if let moveAll, count > 0 {
                Button(moveAll.title, action: moveAll.action).buttonStyle(.themedLink).disabled(busy)
                    .themedFont(.caption, points: 11).accessibilityLabel("\(moveAll.title)\(title) \(count) 个文件")
            }
        }
    }
}

/// A quiet way back to the stashes, shown only while there are some. Bringing one back goes through the list, which
/// says which batch it is and whether it would conflict; there is no one-click 拿回 of the newest.
struct StashEntryRow: View {
    let model: FolmiModel
    let count: Int
    @State private var hovering = false
    /// When the oldest one was put aside, read whenever the count changes.
    @State private var oldest: Date?
    /// Several piled up or one left for long: worth a look (they are easy to forget, some were made automatically).
    private var nudge: Bool {
        count >= FolmiModel.stashReminderCount || oldest.map { Date().timeIntervalSince($0) > FolmiModel.staleStashAge } == true
    }
    var body: some View {
        list.task(id: count) { oldest = try? await model.repository?.stashes().last?.date }
    }
    private var list: some View {
        Button(action: model.openStashes) {
            HStack(spacing: 7) {
                Image(systemName: "tray.full").font(.system(size: 12))
                Text("暂放的改动").themedFont(.caption, points: 10)
                Text("\(count)").themedFont(.caption.monospacedDigit(), points: 10).motionContent(count, transition: .numericText())
                if nudge, let oldest {
                    Text("· 最早 " + oldest.formatted(.relative(presentation: .named)) + "，该清理了")
                        .themedFont(.caption, points: 10).foregroundStyle(ThemeColor(token: .modified)).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .foregroundStyle(ThemeColor(token: hovering ? .foreground : .secondaryText))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .themedBackground(ThemeColor(token: .hover, opacity: hovering ? 1 : 0.5), .control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressableRow)
        .onHover { hovering = $0 }
        .dissolve(value: hovering, animation: Motion.hover)
        .help("查看、拿回或删除暂放的改动")
    }
}

struct ReviewEntryRow: View {
    let model: FolmiModel
    @State private var hovering = false

    var body: some View {
        let _ = PerfLog.body("ReviewEntryRow")
        let files = model.snapshot?.files.count ?? 0
        let tally = model.reviewTally
        let fresh = model.openingBanner != nil
        let done = tally.hunks > 0 && tally.remaining == 0
        let subtitle = model.openingBanner ?? detail(files: files, tally: tally)
        let shape = RoundedRectangle(cornerRadius: model.theme.style.radius(.control), style: .continuous)
        Button { model.showContent(.allChanges); model.focusPane(.editor) } label: {
            HStack(spacing: 8) {
                Image(systemName: done ? "checkmark.circle" : "checklist")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ThemeColor(token: fresh ? .accent : .secondaryText))
                    .motionContent(done, transition: .symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 1) {
                    Text("逐个验收").themedFont(.system(size: 12.5, weight: .semibold), points: 12.5)
                    Text(subtitle)
                        .themedFont(.caption, points: 10).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .motionContent(subtitle, transition: .numericText())
                }
                Spacer(minLength: 4)
                if tally.hunks > 0 {
                    ThemeProgressBar(fraction: Double(tally.seen) / Double(max(1, tally.hunks)), width: 36)
                }
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ThemeColor(token: fresh ? .accent : .hover, opacity: fresh ? 0.1 : (hovering ? 1 : 0.55)), in: shape)
            .overlay(shape.strokeBorder(ThemeColor(token: fresh ? .accent : .border, opacity: fresh ? 0.45 : 1)))
            .contentShape(shape)
        }
        .buttonStyle(.pressableRow)
        .onHover { hovering = $0 }
        .dissolve(value: hovering, animation: Motion.hover)
        .dissolve(value: fresh)
        .help("空格看下一处，⏎ 收下，⌫ 丢弃，⌥⌘Z 撤销")
    }

    private func detail(files: Int, tally: ReviewTally) -> String {
        guard tally.hunks > 0 else { return "\(files) 个文件有改动" }
        return tally.remaining == 0 ? "\(files) 个文件 · \(tally.hunks) 处都看过了" : "\(files) 个文件 · \(tally.remaining) 处没看过"
    }
}

/// The commit box; typing a message re-renders only this.
struct CommitSection: View {
    @Bindable var model: FolmiModel
    @FocusState private var messageFocused: Bool

    var body: some View {
        let _ = PerfLog.body("CommitSection")
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if model.showCommitComposer {
                    Button {
                        model.previewCommit(in: .staged)
                    } label: {
                        Label("预览提交 · \(model.commitPreviewFiles(in: .staged).count)", systemImage: "eye")
                            .themedFont(.callout.weight(.medium), points: 12)
                    }
                    .buttonStyle(.link).disabled(model.busy)
                    .accessibilityIdentifier("preview-commit")
                } else {
                    Text("已暂存 \(model.stagedCount) 个文件").themedFont(.callout.weight(.medium), points: 12)
                }
                Spacer()
                ReviewCheckpointButton(model: model)
                CommitGroupingButton(model: model)
                // The message box opens under the button and the list above makes room, rather than jumping up.
                Button {
                    withMotion(Motion.reveal) {
                        if model.showCommitComposer {
                            model.closeCommitPreview()
                            model.showCommitComposer = false
                        } else { model.prepareCommitComposer() }
                    }
                } label: {
                    Text(model.showCommitComposer ? "收起说明" : "准备提交").motionContent(model.showCommitComposer)
                }
                    .controlSize(.small).disabled(model.busy)
                    .accessibilityIdentifier("toggle-commit-composer")
            }
            if model.showCommitComposer {
            let hint = commitHint
            let needsMessage = hint?.field == true
            let shape = RoundedRectangle(cornerRadius: model.theme.style.radius(.control), style: .continuous)
            TextEditor(text: $model.draftMessage)
                .themedFont(.system(size: 12, design: .monospaced), points: 12)
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(minHeight: 72, idealHeight: 96, maxHeight: 180)
                .background(ThemeColor(token: .hover), in: shape)
                .overlay(alignment: .topLeading) {
                    if model.draftMessage.isEmpty {
                        Text(needsMessage ? "写一句提交说明，就能提交暂存区（⌘↵）\n可保留完整正文和 Change-Id。" : "提交说明（⌘↵ 提交）\n可保留完整正文和 Change-Id。")
                            .themedFont(.system(size: 12, design: .monospaced), points: 12)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }
                // Waiting only on a message: the box itself says so, where the eye already is.
                .overlay(shape.strokeBorder(ThemeColor(token: .border), lineWidth: 1))
                .accessibilityLabel("提交说明").accessibilityIdentifier("commit-message")
                .focused($messageFocused)
                .onAppear { messageFocused = true }
                .motion(Motion.state, value: needsMessage)
                .disabled(model.busy)

            CommitSuggestionStatus(model: model)
            CommitCheckView(model: model)
            Toggle("修订最近一次提交", isOn: Binding(
                get: { model.amendLast },
                set: { model.setAmend($0) }
            ))
            .themedFont(.caption, points: 10)
            .disabled(model.busy || model.snapshot?.head == nil)

            CommitActionButton(model: model)
            HStack {
                Button("生成说明") { model.scheduleCommitSuggestion(force: true) }
                Button("建议拆分") { model.suggestSplit() }
            }.controlSize(.small).disabled(model.busy || model.stagedCount == 0)

            ZStack {
                if let hint, !hint.field {
                    Label(hint.text, systemImage: hint.symbol)
                        .themedFont(.caption, points: 10)
                        .foregroundStyle(ThemeColor(token: hint.blocking ? .modified : .secondaryText))
                        .fixedSize(horizontal: false, vertical: true)
                        .motionContent(hint)
                        .transition(.opacity)
                }
            }
            .dissolve(value: hint != nil && hint?.field == false)
            } else if !model.isComposingCommit, model.unpushedCount > 0 {
                Button("推送 \(model.unpushedCount) 个提交…", action: model.prepareDelivery)
                    .controlSize(.small).disabled(model.busy)
            }
            CommitExclusionNote(model: model)
        }
        .padding(Metrics.contentInset)
    }

    private struct Hint: Equatable {
        let text: String
        var symbol = "info.circle"
        var blocking = false
        /// Shown on the message box instead of as a line under the button.
        var field = false
    }

    /// Why the button cannot act yet, or nothing once it can.
    private var commitHint: Hint? {
        if model.busy { return Hint(text: "操作完成后可继续提交。", symbol: "hourglass") }
        let unpushed = model.unpushedCount
        if !model.isComposingCommit && unpushed > 0 { return Hint(text: "推送前会先预览要执行的命令，确认后才运行。") }
        if model.snapshot?.files.contains(where: \.isConflict) == true { return Hint(text: "仓库仍有冲突，请先解决冲突。", symbol: "exclamationmark.triangle", blocking: true) }
        if model.stagedCount == 0 && !model.amendLast {
            return model.isComposingCommit ? Hint(text: "先暂存要提交的文件、块或行。", symbol: "tray.and.arrow.down", blocking: true) : nil
        }
        if model.draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Hint(text: "", field: true) }
        return nil
    }
}

/// The commit box's one primary action. While there is something to commit it commits; once a commit lands it
/// briefly turns green with the new commit, then becomes "推送 N 个提交", so the push follows the commit in the same
/// place instead of a separate button elsewhere.
struct CommitActionButton: View {
    let model: FolmiModel
    @State private var justCommitted: CommitToast?
    @State private var completionTick = 0
    @Environment(\.colorScheme) private var colorScheme

    private enum Phase: Equatable { case commit, committed, push }

    var body: some View {
        let _ = PerfLog.body("CommitActionButton")
        let unpushed = model.unpushedCount
        let phase: Phase = justCommitted != nil ? .committed : (!model.isComposingCommit && unpushed > 0 ? .push : .commit)
        let terrazzo = model.theme == .terrazzo
        let colors = model.theme.definition.colors(dark: colorScheme == .dark)
        let successText = terrazzo ? model.theme.definition.markText(on: colors.added).color : Color.white
        HStack(spacing: 6) {
            Button {
                if phase == .push { model.prepareDelivery() } else { model.commit() }
            } label: {
                ZStack {
                    label(for: phase, unpushed: unpushed)
                        .id(phase)
                        .transition(.opacity)
                }
                .dissolve(value: phase, animation: Motion.state)
                .frame(maxWidth: .infinity)
                .clipped()
            }
            .buttonStyle(.folmiProminent)
            .overlay {
                // The commit landing: a green wash over the button that fades as it turns into the push.
                model.theme.style.prominentShape
                    .fill(ThemeColor(token: .added))
                    .overlay { if phase == .committed { label(for: .committed, unpushed: unpushed).foregroundStyle(successText) } }
                    .opacity(phase == .committed ? 1 : 0)
                    .dissolve(value: phase == .committed)
                    .padding(.bottom, model.theme.style.prominent == .clay ? 3 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .bottomLeading) {
                // 锌莓's signature: a line runs the button's width once when the commit lands.
                if model.theme.style.instrument { CommitSweepLine(trigger: justCommitted?.id).offset(y: 5) }
            }
            .terrazzoParticles(trigger: completionTick)
            .disabled(phase == .committed || (phase == .push ? model.busy : !model.canCommit))
            .help(phase == .push ? "先预览目标和命令，确认后再推送" : "提交暂存区（⌘↵）")
            if phase == .commit, unpushed > 0 {
                // Still composing, but earlier commits wait: a small way to push them without leaving the box.
                Button { model.prepareDelivery() } label: { Label("↑\(unpushed)", systemImage: "arrow.up").labelStyle(.titleOnly).monospacedDigit() }
                    .disabled(model.busy)
                    .help("推送已有的 \(unpushed) 个提交")
                    .transition(.opacity)
            }
        }
        .controlSize(.large)
        .onChange(of: model.lastCommit) { _, toast in
            guard let toast else { return }
            justCommitted = toast
            if model.theme == .terrazzo || model.theme == .pixel { completionTick += 1 }
        }
        .task(id: justCommitted) {
            guard let toast = justCommitted else { return }
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            if justCommitted == toast { justCommitted = nil }
        }
    }

    @ViewBuilder private func label(for phase: Phase, unpushed: Int) -> some View {
        switch phase {
        case .commit:
            HStack(spacing: 8) {
                Text(model.amendLast ? "修订提交" : "提交暂存区 \(model.stagedCount)")
                    .motionContent(model.stagedCount, transition: .numericText())
                if model.theme.style.instrument {
                    Text("⌘↩").font(.system(size: 11, design: .monospaced)).opacity(0.7)
                }
            }
        case .committed:
            Label("已提交 \(justCommitted?.id.prefix(7) ?? "")", systemImage: "checkmark.circle.fill")
        case .push:
            Label("推送 \(unpushed) 个提交", systemImage: "arrow.up.circle")
                .motionContent(unpushed, transition: .numericText())
        }
    }
}

struct FileChangeRow: View {
    let file: FileChange
    let area: ChangeArea
    /// The file's +N −N, shown by 锌莓.
    var counts: LineCount? = nil
    /// Drawn on the accent (石墨's focused selection): every part of the row takes the on-accent color.
    var onAccent = false
    /// Staged without being accepted (see `FolmiModel.unreviewedStaged`).
    var unreviewed = false
    var showsDirectory = true

    private var filename: String { (file.path as NSString).lastPathComponent }
    private var directory: String { (file.path as NSString).deletingLastPathComponent }
    /// A one-letter badge in the change's color, as in other Git tools; the word is in its tooltip.
    private var status: (letter: String, word: String, token: ThemeToken) {
        if file.isConflict { return ("!", "冲突", .removed) }
        if file.isUntracked { return ("U", "新文件（未跟踪）", .added) }
        let code = area == .working ? file.worktreeCode : file.indexCode
        switch code {
        case "A": return ("A", "新增", .added)
        case "D": return ("D", "删除", .removed)
        case "R": return ("R", "改名", .link)
        case "C": return ("C", "复制", .link)
        case "T": return ("T", "类型改变", .modified)
        default: return ("M", "修改", .modified)
        }
    }

    @Environment(\.folmiTheme) private var theme
    private var inline: Bool { theme.style.instrument }
    private var hasDirectory: Bool { showsDirectory && !directory.isEmpty && directory != "." }

    var body: some View {
        let _ = PerfLog.body("FileChangeRow")
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: file.isConflict ? "exclamationmark.triangle" : "doc.text")
                .foregroundStyle(ThemeColor(token: onAccent ? .onAccent : (file.isConflict ? .modified : .secondaryText)))
                .frame(width: 15)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                if inline {
                    // 锌莓 keeps each file to one line: the folder follows the name in the quiet tone.
                    HStack(spacing: 6) {
                        Text(filename).lineLimit(1).layoutPriority(1)
                        if hasDirectory {
                            Text(directory).themedFont(.caption2, points: 10).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.head)
                        }
                    }
                } else {
                    Text(filename).lineLimit(1).truncationMode(.middle)
                }
                if !inline, hasDirectory {
                    Text(directory)
                        .themedFont(.caption2, points: 10)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let original = file.originalPath {
                    Text("← \(original)")
                        .themedFont(.caption2, points: 10)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 2)
            if unreviewed {
                Image(systemName: "eye.slash").font(.system(size: 10))
                    .foregroundStyle(ThemeColor(token: onAccent ? .onAccent : .modified)).padding(.top, 3)
                    .accessibilityLabel("没验收")
            }
            if let counts {
                LineCountText(counts: counts, onAccent: onAccent).padding(.top, 1)
            }
            StatusBadge(letter: status.letter, token: onAccent ? .onAccent : status.token)
                .padding(.top, 1)
        }
        .foregroundStyle(onAccent ? AnyShapeStyle(ThemeColor(token: .onAccent)) : AnyShapeStyle(.primary))
        // No `.help` here: a tooltip inside a `List` row keeps clicks on the row's text from selecting it.
    }
}

/// A change's one-letter status (M / A / D / R / U / !) on a soft fill of its color, or as a solid block with an
/// edge where the theme asks for solid marks (像素).
struct StatusBadge: View {
    let letter: String
    let token: ThemeToken
    var size: CGFloat = 16
    @Environment(\.folmiTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        let text = Text(letter).themedFont(.system(size: size * 0.625, weight: .bold, design: .monospaced), points: size * 0.625)
        Group {
            if theme.style.solidMarks {
                let definition = theme.definition
                let fill = definition.colors(dark: colorScheme == .dark).markFill(token)
                // Dark ink on bright fills (coin yellow, the dark theme's lit colors), light text on deep ones.
                text.foregroundStyle(definition.markText(on: fill).color)
                    .frame(width: size, height: size)
                    .background(fill.color)
                    .overlay { Rectangle().strokeBorder(.themed(.border), lineWidth: 1) }
            } else {
                switch theme.style.marks {
                case .tint:
                    text.foregroundStyle(ThemeColor(token: token))
                        .frame(width: size, height: size)
                        .background(ThemeColor(token: token, opacity: 0.14), in: theme.style.tabs == .capsule ? AnyShape(Circle())
                            : AnyShape(RoundedRectangle(cornerRadius: theme.style.controlRadius, style: .continuous)))
                case .text:
                    text.foregroundStyle(ThemeColor(token: token)).frame(minWidth: size * 0.75, minHeight: size)
                case .dot:
                    HStack(spacing: 4) {
                        Circle().fill(ThemeColor(token: token)).frame(width: 6, height: 6)
                        Text(letter).themedFont(.system(size: size * 0.625, weight: .medium), points: size * 0.625)
                            .foregroundStyle(ThemeColor(token: token == .onAccent ? .onAccent : .tertiaryText))
                    }
                    .frame(minHeight: size)
                case .halo:
                    HStack(spacing: 4) {
                        Circle().fill(theme.definition.colors(dark: colorScheme == .dark).markFill(token).color)
                            .overlay { Circle().strokeBorder(.themed(.foreground, opacity: 0.16), lineWidth: 0.75) }
                            .frame(width: 7, height: 7)
                        Text(letter).themedFont(.system(size: size * 0.625, weight: .medium), points: size * 0.625)
                            .foregroundStyle(ThemeColor(token: token == .onAccent ? .onAccent : .tertiaryText))
                    }
                    .frame(minHeight: size)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// A small solid square in a status color with the theme's edge, for status-bar counts under solid marks.
struct StatusSquare: View {
    let token: ThemeToken
    @Environment(\.folmiTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle().fill(theme.definition.colors(dark: colorScheme == .dark).markFill(token).color)
            .frame(width: 8, height: 8)
            .overlay { Rectangle().strokeBorder(.themed(.border), lineWidth: 1) }
            .accessibilityHidden(true)
    }
}

/// A small text action that sits beside content (全选, 编辑所选): secondary until hovered, never an accent link.
struct QuietButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Text(title).themedFont(.caption, points: 10)
                .foregroundStyle(ThemeColor(token: hovering ? .foreground : .secondaryText))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .themedBackground(ThemeColor(token: .hover, opacity: hovering ? 1 : 0), .control)
                .motion(Motion.hover, value: hovering)
        }
        .buttonStyle(.pressable)
        .onHover { hovering = $0 }
    }
}
