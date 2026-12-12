import AppKit
import FolmiCore
import SwiftUI

/// Commit graph on top, the selected commit's message, files and diff below.
struct HistoryView: View {
    @Bindable var model: FolmiModel
    @FocusState private var focused: Bool
    @Environment(\.folmiTheme) private var theme
    @State private var rewording: CommitDetail?
    @State private var rewordText = ""
    @State private var squashText = ""
    @State private var branchFrom: CommitNode?
    @State private var browsing: CommitNode?
    @State private var partialRestore: HistoryRestoreRequest?
    @State private var branchName = ""
    @State private var historyQuery = ""
    @State private var searchCode = false
    @State private var historyTool: HistoryTool?
    @State private var filterResult: (request: FilterRequest, commits: [CommitNode])?
    @State private var continuous = false
    @State private var diffSearchRequest = 0
    /// The commit list's width, in steps of 10 points so that resizing does not redraw it on every point.
    @State private var listWidth: CGFloat = 0

    private struct FilterRequest: Equatable {
        let query: String
        let revision: UInt64
    }

    private var filterRequest: FilterRequest? {
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !searchCode, model.historySearch == nil, !query.isEmpty else { return nil }
        return FilterRequest(query: query, revision: model.historyRevision)
    }

    private var filteredHistory: [CommitNode] {
        guard let request = filterRequest, let filterResult, filterResult.request.revision == request.revision else { return model.history }
        return filterResult.commits
    }

    private func filter(_ request: FilterRequest) async {
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        let commits = model.history, fields = model.historyFilterFields
        let filtered = await Task.detached(priority: .userInitiated) {
            HistoryFilter.matches(commits, fields: fields, query: request.query)
        }.value
        guard !Task.isCancelled, request == filterRequest else { return }
        filterResult = (request, filtered)
    }

    var body: some View {
        VSplitView {
            graphArea.frame(minHeight: 140, idealHeight: 300)
            detail.frame(minHeight: 160)
        }
        .background(Color.theme(theme, \.card))
        .onKeyPress("f", phases: .down) { press in
            guard press.modifiers == .command, continuous,
                  model.commitDetail?.id == model.selectedCommitID,
                  model.commitDetail?.files.isEmpty == false else { return .ignored }
            diffSearchRequest += 1
            return .handled
        }
        .sheet(item: $partialRestore) { request in
            HistoryRestoreSheet(model: model, request: request).folmiSheetStyle()
        }
        .sheet(item: $historyTool) { tool in
            HistoryToolSheet(model: model, tool: tool).folmiSheetStyle()
        }
        .sheet(item: $browsing) { commit in
            if let repository = model.repository {
                HistoryTreeSheet(model: model, repository: repository, commit: commit).folmiSheetStyle()
            }
        }
        .sheet(item: $rewording) { detail in
            RewordSheet(text: $rewordText, onCancel: { rewording = nil },
                        onSave: { model.rewordCommit(detail.id, message: rewordText); rewording = nil })
                .folmiSheetStyle()
        }
        .sheet(item: $model.squashPrompt) { plan in
            RewordSheet(text: $squashText, title: "把 \(plan.count) 个提交合并成一个",
                        note: "从 \(plan.oldest.prefix(7)) 到最新的提交合成一个，内容不变；工作区和暂存区的改动不受影响。下面是合并后的说明，可以修改。⌥⌘Z 可以拆回原来的提交。",
                        saveTitle: "合并提交",
                        onCancel: { model.squashPrompt = nil },
                        onSave: { model.squash(plan, message: squashText) })
                .folmiSheetStyle()
                .onAppear { squashText = plan.suggestedMessage }
        }
        .alert("从这个提交新建分支", isPresented: Binding(get: { branchFrom != nil }, set: { if !$0 { branchFrom = nil } })) {
            TextField("分支名，例如 fix/login", text: $branchName)
            Button("新建") { if let commit = branchFrom { model.createBranch(branchName, at: commit.id) }; branchFrom = nil }
            Button("取消", role: .cancel) { branchFrom = nil }
        } message: {
            Text(branchFrom.map { "从 \($0.shortID) \($0.subject.prefix(40)) 新建，不会切换过去。" } ?? "")
        }
        .confirmationDialog(model.rollbackPrompt.map { "回滚到 \($0.target.prefix(7))？" } ?? "",
                            isPresented: Binding(get: { model.rollbackPrompt != nil }, set: { if !$0 { model.rollbackPrompt = nil } }),
                            presenting: model.rollbackPrompt) { plan in
            Button("回滚，改动留在暂存区") { model.rollback(plan, mode: .keepChanges) }
            Button("回滚，文件也回到那时", role: .destructive) { model.rollback(plan, mode: .discardChanges) }
            Button("取消", role: .cancel) { model.rollbackPrompt = nil }
        } message: { plan in
            Text(Self.rollbackMessage(plan))
        }
    }

    static func rollbackMessage(_ plan: GitRepository.RollbackPlan) -> String {
        var text = "当前分支会去掉之后的 \(plan.commits) 个提交。"
        text += "\n「改动留在暂存区」：文件不动，这些提交的改动回到暂存区，可以重新整理后再提交。"
        text += "\n「文件也回到那时」：文件一起回到那个提交，没提交的改动会保留，有冲突时不执行。"
        if plan.pushed > 0 { text += "\n其中 \(plan.pushed) 个已经推送到远端；要让远端也回滚，需要你自己强制推送。" }
        text += "\n两种都能用 ⌥⌘Z 撤销。"
        return text
    }

    private func startBranch(_ commit: CommitNode) { branchName = ""; branchFrom = commit }

    // MARK: Graph

    @ViewBuilder private var graphArea: some View {
        if branchListHidden || model.historyPath != nil || model.historyComparison != nil {
            graphList
        } else {
            HSplitView {
                HistoryBranchList(model: model).frame(minWidth: 160, idealWidth: 230, maxWidth: 420)
                graphList.frame(minWidth: 320)
            }
        }
    }

    private var graphList: some View {
        let filtered = filteredHistory
        // A path filter skips commits, so the lanes would not connect: the graph is left out, as when filtering.
        let querying = model.historySearch != nil || (!searchCode && !historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let filtering = querying || model.historyPath != nil || model.historyComparison != nil
        let lanes = min(HistoryGraphMetrics.maximumLanes, model.historyLaneCount)
        let rowLayout = HistoryRowLayout(width: listWidth, lanes: filtering ? 0 : lanes)
        let graphWidth = filtering ? 0 : HistoryGraphMetrics.width(lanes: rowLayout.lanes)
        let rowsByID = filtering ? [:] : model.historyRowsByID
        let overview = model.branchOverview
        let comparison = model.historyComparison
        return VStack(spacing: 0) {
            if let comparison, model.historyPath == nil {
                comparisonHeader(comparison)
            } else {
                graphHeader(querying: querying, filteredCount: filtered.count)
            }
            if let path = model.historyPath {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text("只看 ").foregroundStyle(.secondary) + Text(path).font(.system(size: 12, design: .monospaced))
                    Spacer(minLength: 0)
                    QuietButton(title: "看全部提交", action: model.clearFileHistory)
                }
                .themedFont(.system(size: 12), points: 12).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 12).padding(.top, 2)
                .accessibilityIdentifier("history-path-filter")
            }
            HStack(spacing: 8) {
                Picker("搜索范围", selection: $searchCode) {
                    Text("提交说明").tag(false)
                    Text("代码增删").tag(true)
                }
                .labelsHidden().fixedSize().controlSize(.small)
                .onChange(of: searchCode) { _, code in
                    if model.historySearch != nil { model.searchHistory(historyQuery, code: code) }
                }
                TextField(searchCode ? "输入代码，按回车搜索增删行" : "筛选提交，按回车搜索提交说明", text: $historyQuery)
                    .textFieldStyle(.plain)
                    .onSubmit { model.searchHistory(historyQuery, code: searchCode) }
                    .onChange(of: historyQuery) { _, query in
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.searchHistory("") }
                        PerfLog.uiFrame("history.filter")
                    }
                    .accessibilityLabel("筛选提交历史").accessibilityIdentifier("history-filter")
                if !historyQuery.isEmpty {
                    Button { historyQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除历史筛选")
                }
                if model.historyHasMore {
                    Button("继续加载 \(FolmiModel.historyLimit) 个") { Task { await model.loadMoreHistory() } }
                        .disabled(model.historyLoading).accessibilityIdentifier("history-load-more")
                }
                Menu {
                    Button("按顺序挑选多个提交…") {
                        historyTool = .batch(filtered, model.selectedCommitID)
                    }.disabled(filtered.isEmpty)
                    Button("从本地记录找回提交…") { historyTool = .recover }
                    Divider()
                    Button("导入补丁…") { historyTool = HistoryTool.openPatch() }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("挑选提交、找回提交或导入补丁")
                .help("挑选提交、从本地记录找回提交、导入补丁")
            }.themedFont(.system(size: 12), points: 12).padding(.horizontal, 12).padding(.vertical, 8)
                .help(searchCode ? "按回车查找新增行或删除行包含这段代码的提交，区分大小写。" : "输入时筛选已加载的提交，按回车搜索所选范围内全部提交的说明。")
            Divider()
            if !model.history.isEmpty {
                comparisonBar
                Divider()
            }
            if filtered.isEmpty && !model.historyLoading {
                Text(historyEmptyMessage(querying: querying)).themedFont(.caption, points: 10).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(filtered) { commit in
                                let labels = commit.refs.isEmpty ? [] : HistoryRefLabel.labels(commit.refs, overview: overview)
                                let selected = commit.id == model.selectedCommitID
                                let start = model.historyLocalArea == nil ? commit.id == model.compareBaseID : selected
                                HistoryRow(commit: commit, row: filtering ? nil : rowsByID[commit.id],
                                           graphWidth: graphWidth, layout: rowLayout, isHead: commit.id == model.snapshot?.head,
                                           selected: selected, start: start, end: selected && !start && model.compareBaseID != nil,
                                           labels: labels) { branch, side in
                                    model.setHistoryComparison(.init(localRef: "refs/heads/" + branch, side: side))
                                }
                                .id(commit.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    focused = true
                                    let extending = (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.command)
                                    Task {
                                        guard model.historyComparison == comparison else { return }
                                        await model.selectHistoryRow(commit.id, extending: extending)
                                    }
                                }
                                .accessibilityElement(children: labels.contains { $0.ahead > 0 || $0.behind > 0 } ? .contain : .combine)
                                .accessibilityAddTraits(selected || start ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { Task { await model.selectCommit(commit.id) } }
                                .accessibilityAction(named: "与选中的提交对比") { Task { await model.selectHistoryRow(commit.id, extending: true) } }
                                .contextMenu { rowMenu(commit) }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { ($0.size.width / 10).rounded(.down) * 10 } action: { listWidth = $0 }
                    .onChange(of: model.selectedCommitID) { previous, id in
                        guard let id else { return }
                        // The graph already opens at its first row. Asking the lazy stack to find it forces another layout.
                        if previous == nil, id == filtered.first?.id { return }
                        proxy.scrollTo(id)
                    }
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            switch press.key {
            case .escape where model.compareBaseID != nil || model.historyLocalArea != nil:
                model.setCompareBase(nil); return .handled
            case .downArrow: model.moveCommitSelection(by: 1, in: filtered); return .handled
            case .upArrow: model.moveCommitSelection(by: -1, in: filtered); return .handled
            default: break
            }
            switch press.characters {
            case "j": model.moveCommitSelection(by: 1, in: filtered)
            case "k": model.moveCommitSelection(by: -1, in: filtered)
            case "g": model.moveCommitSelection(by: -filtered.count, in: filtered)
            case "G": model.moveCommitSelection(by: filtered.count, in: filtered)
            default: return .ignored
            }
            return .handled
        }
        .onAppear {
            focused = true; historyQuery = model.historySearch ?? ""; searchCode = model.historyCodeSearch
            if PerfLog.measuringUI { PerfLog.historyInput = { historyQuery = $0 } }
        }
        .onDisappear { if PerfLog.measuringUI { PerfLog.historyInput = nil } }
        .task(id: filterRequest) {
            if let request = filterRequest { await filter(request) }
            else { filterResult = nil }
        }
        .onChange(of: !model.history.isEmpty, initial: true) { _, ready in
            if ready {
                PerfLog.uiViewReady("history.open")
                PerfLog.uiFrame("history.open")
            }
        }
        .onChange(of: model.selectedCommitID) { _, id in
            if id != nil { PerfLog.uiFrame("history.select") }
        }
        .onChange(of: model.repositoryURL) { _, _ in historyQuery = "" }
        .onChange(of: model.historyComparison) { _, _ in historyQuery = "" }
        .onChange(of: model.history.isEmpty) { _, empty in
            if empty, model.historyLoading, model.historySearch == nil { historyQuery = "" }
        }
        .onChange(of: model.historyPath) { _, path in if path != nil { historyQuery = model.historySearch ?? "" } }
    }

    private var comparisonBar: some View {
        HStack(spacing: 6) {
            Text("对比").foregroundStyle(.secondary)
            localTarget(.working)
            localTarget(.staged)
            Spacer(minLength: 0)
            if model.historyLocalArea != nil || model.compareBaseID != nil {
                Text(model.historyLocalArea != nil ? "点提交换起点" : "点提交换终点")
                    .foregroundStyle(.secondary).lineLimit(1)
                QuietButton(title: "结束对比") { model.setCompareBase(nil) }.help("结束对比（Esc）")
            } else {
                Text("按住 ⌘ 点另一笔提交可对比").foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .themedFont(.caption, points: 11)
        .padding(.horizontal, 10).frame(height: 30)
        .background(ThemeColor(token: .header))
    }

    private func localTarget(_ area: ChangeArea) -> some View {
        let enabled = area != .staged || model.snapshot?.files.contains(where: \.isConflict) != true
        let selected = model.historyLocalArea == area
        let help = area == .working ? "对比选中的提交和磁盘上已保存的文件，包括新文件。" : "对比选中的提交和暂存区，下次提交只带走暂存区的内容。"
        return Button {
            focused = true
            Task { await model.compareHistoryWithLocal(area) }
        } label: {
            Label(area == .working ? "工作区" : "暂存区", systemImage: area == .working ? "folder" : "tray")
                .foregroundStyle(ThemeColor(token: selected ? .accent : .foreground))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .themedBackground(ThemeColor(token: selected ? .accent : .hover, opacity: selected ? 0.15 : 1), .control)
        }
        .buttonStyle(.pressable)
        .disabled(!enabled || model.selectedCommitID == nil)
        .opacity(enabled ? 1 : 0.5)
        .help(enabled ? help : "请先解决冲突，再对比暂存区。")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("history-compare-" + area.rawValue)
    }

    private func graphHeader(querying: Bool, filteredCount: Int) -> some View {
        HStack(spacing: 8) {
            if model.historyPath == nil {
                Button { model.setBranchListHidden(!branchListHidden) } label: {
                    Image(systemName: "sidebar.left").foregroundStyle(branchListHidden ? .secondary : .primary)
                }
                .buttonStyle(.plain)
                .help(branchListHidden ? "显示分支列表" : "收起分支列表")
                .accessibilityLabel(branchListHidden ? "显示分支列表" : "收起分支列表")
                .accessibilityIdentifier("history-branch-list-toggle")
            }
            Text("\(model.history.count) 个提交").themedFont(.caption.weight(.medium), points: 10)
            if let search = model.historySearch {
                Text((model.historyCodeSearch ? "代码增删" : "搜索") + "「\(search)」").themedFont(.caption, points: 10).foregroundStyle(.secondary).lineLimit(1)
            } else if querying {
                Text("筛选到 \(filteredCount) 个").themedFont(.caption, points: 10).foregroundStyle(.secondary)
            }
            if model.historyLoading { WaitingIndicator().controlSize(.mini) }
            Spacer()
            Button { browsing = model.history.first { $0.id == model.selectedCommitID } } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .disabled(model.selectedCommitID == nil)
            .help("浏览这次提交的全部文件").accessibilityLabel("浏览这次提交的全部文件")
            .accessibilityIdentifier("history-browse-files")
            if let head = model.snapshot?.head {
                Button { historyQuery = ""; Task { await model.revealCommit(head) } } label: {
                    Image(systemName: "scope")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .disabled(model.selectedCommitID == head)
                .help("回到当前提交")
                .accessibilityLabel("回到当前提交").accessibilityIdentifier("history-reveal-head")
            }
            if model.historyPath == nil {
                historyScopePicker
            } else {
                Text("当前分支中改过此文件的提交（含改名前）")
                    .themedFont(.caption2, points: 10).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).frame(height: 28)
    }

    private func comparisonHeader(_ comparison: BranchOverview.Comparison) -> some View {
        let pair = comparison.branches(in: model.branchOverview)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button { model.setHistoryComparison(nil) } label: {
                    Label("返回历史", systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
                if let pair {
                    Text("\(pair.local.name) 与 \(pair.upstream.name)")
                        .lineLimit(1).truncationMode(.middle).help("\(pair.local.name) 与 \(pair.upstream.name)")
                } else {
                    Text("此分支或它跟踪的上游已不存在").foregroundStyle(.secondary)
                }
                Spacer()
                if model.historyLoading { WaitingIndicator().controlSize(.mini) }
            }
            if let pair {
                let side = Binding(get: { comparison.side }, set: {
                    model.setHistoryComparison(.init(localRef: comparison.localRef, side: $0))
                })
                ThemedSegmented(options: [(BranchOverview.Comparison.Side.local, "本分支独有 \(pair.local.ahead ?? 0)"),
                                          (.upstream, "上游独有 \(pair.local.behind ?? 0)")], selection: side)
                    .controlSize(.small).accessibilityIdentifier("history-upstream-side")
            }
        }
        .themedFont(.callout, points: 12).padding(.horizontal, 12).padding(.top, 5)
    }

    private var historyScopePicker: some View {
        let custom = model.historyMode == .custom ? "自选 \(model.shownHistoryRefs.count)" : "自选"
        return ThemedSegmented(options: [(HistoryBranchMode.focus, "当前"), (.all, "全部"), (.custom, custom)],
                               selection: Binding(get: { model.historyMode }, set: { model.setHistoryMode($0) }))
            .controlSize(.small)
            .help("当前：当前分支、它的远端分支和要合入的主干。全部：所有本地分支、远端分支和标签。自选：在分支列表里勾选的分支。")
            .accessibilityIdentifier("history-scope")
    }

    private var branchListHidden: Bool {
        model.repositoryURL.flatMap { model.savedProject($0.path) }?.historyBranchListHidden ?? false
    }

    private func historyEmptyMessage(querying: Bool) -> String {
        if model.historySearch != nil { return model.historyCodeSearch ? "没有添加或删除这段代码的提交。" : "没有匹配的提交说明。" }
        if querying { return "已加载的记录里没有匹配项。按回车搜索更早的提交。" }
        if model.historyComparison != nil, model.historyPath == nil { return "这一边没有独有的提交。" }
        return model.historyPath == nil ? "还没有提交记录。" : "当前分支没有改过这个文件的提交。"
    }

    @ViewBuilder private func rowMenu(_ commit: CommitNode) -> some View {
        Button("浏览此版本的文件…") { browsing = commit }
        Button("按顺序挑选多个提交…") { historyTool = .batch(filteredHistory, commit.id) }
        if model.compareBaseID == commit.id {
            Button("结束对比") { model.setCompareBase(nil) }
        } else {
            Button(model.compareBaseID == nil ? "设为对比起点" : "改为对比起点") { model.setCompareBase(commit.id) }
        }
        Button("从这里新建分支…") { startBranch(commit) }
        Button("在这里打标签…") { model.refPrompt = .createTag(commit: commit.id) }.disabled(model.busy)
        let tags = commit.refs.filter { $0.hasPrefix("tag: ") }.map { String($0.dropFirst(5)) }
        ForEach(tags, id: \.self) { tag in
            Menu("标签 \(tag)") {
                Button(model.tagRemote.map { "推送到 \($0)" } ?? "没有远端可推送") { model.pushTag(tag) }
                    .disabled(model.tagRemote == nil || model.busy)
                Button("删除本地标签…") { model.refPrompt = .deleteTag(tag) }.disabled(model.busy)
            }
        }
        if let head = model.snapshot?.head, commit.id != head, model.history.first(where: { $0.id == head }) != nil {
            Button("回滚到这里…") { model.prepareRollback(to: commit.id) }.disabled(model.busy)
        }
        if commit.id == model.snapshot?.head, let parent = commit.parents.first {
            Button("撤销这次提交…") { model.prepareRollback(to: parent) }.disabled(model.busy)
        }
        if let head = model.snapshot?.head, commit.id != head, model.history.first(where: { $0.id == head }) != nil {
            Button("从这里到最新合并成一个提交…") { model.prepareSquash(from: commit.id) }.disabled(model.busy)
        }
        Divider()
        Button("复制提交编号") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(commit.id, forType: .string) }
        Button("复制提交标题") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(commit.subject, forType: .string) }
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if let detail = model.commitDetail, detail.id == model.selectedCommitID,
           let commit = model.history.first(where: { $0.id == detail.id }) {
            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    if let local = detail.localComparison {
                        CompareBanner(base: "\(commit.shortID) \(commit.subject)",
                                      target: local.area == .working ? "工作区 · 磁盘上已保存的文件" : "暂存区 · 下次提交的内容",
                                      files: detail.files.count, swap: nil)
                    } else if let base = model.compareBaseID, base != detail.id {
                        let start = model.history.first { $0.id == base }
                        CompareBanner(base: start.map { "\($0.shortID) \($0.subject)" } ?? String(base.prefix(7)),
                                      target: "\(commit.shortID) \(commit.subject)", files: detail.files.count,
                                      swap: start == nil ? nil : { Task { await model.compareHistory(base: commit.id, selected: base) } })
                    } else {
                        CommitInfo(commit: commit, detail: detail)
                        CommitActionBar(model: model, commit: commit,
                                        onReword: { rewordText = detail.message; rewording = detail },
                                        onBranch: { startBranch(commit) })
                    }
                    Divider()
                    HStack(spacing: 6) {
                        ThemedSegmented(options: [(false, "按文件"), (true, "连续查看")], selection: $continuous)
                            .controlSize(.small).accessibilityIdentifier("history-diff-mode")
                        if detail.localComparison == nil && (model.compareBaseID == nil || model.compareBaseID == detail.id),
                           let first = detail.files.first {
                            Button("挑选文件…") { historyTool = .files(detail, model.selectedCommitFile ?? first.path) }
                                .controlSize(.small).disabled(model.busy)
                                .help("预览并将所选文件的改动放进工作区")
                        }
                    }.padding(.horizontal, 10).padding(.vertical, 5)
                    List(selection: Binding(get: { model.selectedCommitFile }, set: { path in
                        guard let file = detail.files.first(where: { $0.path == path }) else { return }
                        if continuous { model.selectedCommitFile = file.path }
                        else { model.selectCommitFile(file) }
                    })) {
                        ForEach(detail.files) { file in
                            HStack(spacing: 6) {
                                Text(file.status).themedFont(.caption2.monospaced().weight(.semibold), points: 10)
                                    .foregroundStyle(Self.statusColor(file.status)).frame(width: 14)
                                Text(file.displayPath).themedFont(.system(size: 12, design: .monospaced), points: 12)
                                    .lineLimit(1).truncationMode(.middle).help(file.displayPath)
                            }
                            .tag(file.path)
                            .contextMenu {
                                if model.historyPath != file.path {
                                    Button("只看这个文件的提交历史") { model.showFileHistory(file.path) }
                                }
                                let existsAtCommit = detail.localComparison == nil ? file.status != "D" : file.status != "A"
                                if existsAtCommit {
                                    Button("从此版本恢复部分代码…") {
                                        let path = detail.localComparison == nil ? file.path : file.originalPath ?? file.path
                                        partialRestore = .init(path: path, commit: detail.id)
                                    }.disabled(model.busy)
                                }
                                if detail.localComparison == nil && (model.compareBaseID == nil || model.compareBaseID == detail.id) {
                                    Button("挑选此文件的改动…") { historyTool = .files(detail, file.path) }.disabled(model.busy)
                                    Button("恢复成这次提交后的样子") { model.restoreFile(file.path, from: detail.id, side: .after) }.disabled(model.busy)
                                    if file.originalPath == nil {
                                        Button("恢复成这次提交前的样子") { model.restoreFile(file.path, from: detail.id, side: .before) }.disabled(model.busy)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar).scrollContentBackground(.hidden)
                }
                .frame(minWidth: 220, idealWidth: 280, maxWidth: 420)

                diffPane(detail: detail, commit: commit).frame(minWidth: 300)
            }
            .onChange(of: continuous) { _, enabled in
                guard !enabled, model.commitFileDiff?.file.path != model.selectedCommitFile,
                      let file = detail.files.first(where: { $0.path == model.selectedCommitFile }) else { return }
                model.selectCommitFile(file)
            }
        } else {
            Text(model.history.isEmpty ? "" : "选择一个提交查看详情").themedFont(.caption, points: 10).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func diffPane(detail: CommitDetail, commit: CommitNode) -> some View {
        let scope = HistoryDiffScope(commit: detail.id, base: model.compareBaseID, local: detail.localComparison)
        let titles = sideTitles(detail: detail, commit: commit)
        GeometryReader { geometry in
            let unified = model.diffLayout.usesUnified(width: geometry.size.width)
            let columnWidth = max(180, (geometry.size.width - 1) / 2)
            if detail.files.isEmpty {
                Text("这两个版本之间没有文件差异").themedFont(.caption, points: 10)
                    .foregroundStyle(.secondary).padding(20)
            } else if continuous, let repository = model.repository {
                HistoryDiffSequence(repository: repository, scope: scope, files: detail.files,
                                    selectedPath: model.selectedCommitFile, sideTitles: titles,
                                    unified: unified, columnWidth: columnWidth,
                                    initiallyFocused: !focused, searchRequestID: diffSearchRequest)
                    .id(scope)
            } else {
                ScrollView {
                    if let diff = model.commitFileDiff, diff.file.path == model.selectedCommitFile {
                        SideBySideFile.history(diff, sideTitles: titles, unified: unified, columnWidth: columnWidth,
                                               previewHeight: max(ChangePreview.defaultHeight, geometry.size.height - 60))
                            .id(diff.fingerprint)
                    } else {
                        WaitingIndicator().controlSize(.small).padding(20)
                    }
                }
            }
        }
    }

    private func sideTitles(detail: CommitDetail, commit: CommitNode) -> (String, String) {
        if let local = detail.localComparison {
            return ("起点 \(commit.shortID)", local.area == .working ? "工作区（已保存）" : "暂存区")
        }
        if let base = model.compareBaseID, base != detail.id { return ("起点 \(base.prefix(7))", "终点 \(commit.shortID)") }
        return (commit.isMerge ? "第一个父提交（旧）" : "父提交（旧）", "此提交（新）")
    }

    static func statusColor(_ status: String) -> Color {
        switch status { case "A": return .green; case "D": return .red; case "M": return .orange; case "R": return .blue; default: return .secondary }
    }
}

enum HistoryGraphMetrics {
    static let rowHeight: CGFloat = 26
    static let laneWidth: CGFloat = 14
    static let padding: CGFloat = 8
    static let maximumLanes = 16
    static func width(lanes: Int) -> CGFloat { padding * 2 + CGFloat(max(1, lanes)) * laneWidth }
    static func x(_ lane: Int) -> CGFloat { padding + (CGFloat(lane) + 0.5) * laneWidth }
    static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .yellow, .red]
    static func color(_ index: Int) -> Color { palette[index % palette.count] }
}

/// What a history row has room for. A row wider than the list would be centred in it, pushing the graph off the
/// left edge, so on a narrow list the graph is cut to fewer lanes and the author, then the commit ID, are left out.
struct HistoryRowLayout: Equatable {
    /// Lanes the graph may take; the rest are clipped.
    var lanes: Int
    var showsAuthor: Bool
    var showsID: Bool

    /// `lanes` 0 means no graph (while filtering).
    init(width: CGFloat, lanes: Int) {
        guard width > 0 else { self.lanes = lanes; showsAuthor = true; showsID = true; return }
        // The graph keeps at most about a quarter of the row, so the subject and labels always get room.
        let graphLanes = Int((width * 0.25 - HistoryGraphMetrics.padding * 2) / HistoryGraphMetrics.laneWidth)
        self.lanes = min(lanes, max(3, graphLanes))
        let text = width - (lanes == 0 ? 0 : HistoryGraphMetrics.width(lanes: self.lanes))
        showsAuthor = text >= 460
        showsID = text >= 320
    }
}

private struct HistoryRow: View {
    let commit: CommitNode
    let row: CommitGraphRow?
    let graphWidth: CGFloat
    let layout: HistoryRowLayout
    let isHead: Bool
    let selected: Bool
    let start: Bool
    let end: Bool
    let labels: [HistoryRefLabel]
    let compare: (String, BranchOverview.Comparison.Side) -> Void

    var body: some View {
        HStack(spacing: 8) {
            CommitGraphCell(row: row, isHead: isHead, isMerge: commit.isMerge)
                .frame(width: graphWidth, height: HistoryGraphMetrics.rowHeight)
                .clipped()
            if start || end {
                Text(start ? "起点" : "终点").themedFont(.caption.weight(.medium), points: 10)
                    .foregroundStyle(.themed(.accent)).fixedSize()
            }
            if !labels.isEmpty {
                // Labels outrank the subject: on a narrow row the subject gives way first, then the labels truncate.
                HStack(spacing: 4) {
                    ForEach(labels, id: \.self) { label in
                        RefBadge(label: label) { compare(label.text, $0) }
                    }
                }
                .layoutPriority(1)
            }
            Text(commit.subject).themedFont(.system(size: 12), points: 12).lineLimit(1).truncationMode(.tail)
                .fontWeight(isHead ? .semibold : .regular)
                .foregroundStyle(commit.isMerge ? .secondary : .primary)
            Spacer(minLength: 8)
            if layout.showsAuthor {
                Text(commit.author).themedFont(.caption, points: 10).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 120, alignment: .trailing)
            }
            Text(commit.date, format: .relative(presentation: .numeric)).themedFont(.caption.monospacedDigit(), points: 10).foregroundStyle(.secondary)
                .lineLimit(1).frame(width: 82, alignment: .trailing)
            if layout.showsID {
                Text(commit.shortID).themedFont(.caption.monospaced(), points: 10).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            }
        }
        .padding(.trailing, 10)
        // Should a row still not fit, it overflows on the right; centring it would hide the graph.
        .frame(maxWidth: .infinity, minHeight: HistoryGraphMetrics.rowHeight, maxHeight: HistoryGraphMetrics.rowHeight, alignment: .leading)
        .clipped()
        .background(ThemeColor(token: .selectedFill, opacity: selected || start ? 1 : 0))
        .help(commit.subject)
    }
}

/// Draws one row of the graph; rows stack without gaps so the lines join.
private struct CommitGraphCell: View {
    let row: CommitGraphRow?
    let isHead: Bool
    let isMerge: Bool

    var body: some View {
        Canvas { context, size in
            guard let row else { return }
            let mid = size.height / 2, bottom = size.height
            for line in row.lines {
                var path = Path()
                let from = HistoryGraphMetrics.x(line.from), to = HistoryGraphMetrics.x(line.to)
                switch line.half {
                case .full:
                    path.move(to: CGPoint(x: from, y: 0)); path.addLine(to: CGPoint(x: from, y: bottom))
                case .upper:
                    path.move(to: CGPoint(x: from, y: 0))
                    if from == to { path.addLine(to: CGPoint(x: to, y: mid)) }
                    else { path.addCurve(to: CGPoint(x: to, y: mid), control1: CGPoint(x: from, y: mid * 0.7), control2: CGPoint(x: to, y: mid * 0.3)) }
                case .lower:
                    path.move(to: CGPoint(x: from, y: mid))
                    if from == to { path.addLine(to: CGPoint(x: to, y: bottom)) }
                    else { path.addCurve(to: CGPoint(x: to, y: bottom), control1: CGPoint(x: from, y: mid + mid * 0.7), control2: CGPoint(x: to, y: mid + mid * 0.3)) }
                }
                context.stroke(path, with: .color(HistoryGraphMetrics.color(line.color)), lineWidth: 2)
            }
            let center = CGPoint(x: HistoryGraphMetrics.x(row.lane), y: mid)
            let radius: CGFloat = isHead ? 5 : 4
            let dot = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            let color = HistoryGraphMetrics.color(row.color)
            if isMerge {
                context.fill(dot, with: .color(Color(nsColor: .windowBackgroundColor)))
                context.stroke(dot, with: .color(color), lineWidth: 2)
            } else {
                context.fill(dot, with: .color(color))
            }
            if isHead {
                let ring = Path(ellipseIn: CGRect(x: center.x - radius - 2.5, y: center.y - radius - 2.5, width: (radius + 2.5) * 2, height: (radius + 2.5) * 2))
                context.stroke(ring, with: .color(color.opacity(0.6)), lineWidth: 1.5)
            }
        }
    }
}

private struct CommitInfo: View {
    let commit: CommitNode
    let detail: CommitDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Text(detail.message).themedFont(.system(size: 12), points: 12).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    Text("作者").foregroundStyle(.secondary)
                    Text("\(commit.author) <\(commit.email)>").textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                GridRow {
                    Text("时间").foregroundStyle(.secondary)
                    Text(commit.date, format: .dateTime.year().month().day().hour().minute())
                }
                if detail.committer != commit.author {
                    GridRow { Text("提交者").foregroundStyle(.secondary); Text(detail.committer) }
                }
                GridRow {
                    Text("提交").foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Text(String(commit.id.prefix(12))).themedFont(.caption.monospaced(), points: 10).textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(commit.id, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.pressable).foregroundStyle(.secondary).help("复制完整提交编号").accessibilityLabel("复制完整提交编号")
                    }
                }
                if !commit.parents.isEmpty {
                    GridRow {
                        Text(commit.isMerge ? "父提交 \(commit.parents.count)" : "父提交").foregroundStyle(.secondary)
                        Text(commit.parents.map { String($0.prefix(8)) }.joined(separator: " · ")).themedFont(.caption.monospaced(), points: 10)
                    }
                }
                GridRow { Text("文件").foregroundStyle(.secondary); Text("\(detail.files.count) 个") }
            }
            .themedFont(.caption, points: 10)
        }
        .padding(10)
    }
}

/// What can be done with the selected commit. Each button says why when it is off.
private struct CommitActionBar: View {
    let model: FolmiModel
    let commit: CommitNode
    let onReword: () -> Void
    let onBranch: () -> Void
    @State private var stashFirst: GitRepository.ApplyKind?

    var body: some View {
        let ability = model.selectedCommitAbilities
        let clean = model.snapshot?.files.isEmpty == true
        let changed = model.snapshot?.files.count ?? 0
        let busy = model.busy
        HStack(spacing: 6) {
            action("修改说明", symbol: "pencil", enabled: ability.map { $0.isHead && !$0.pushed } ?? false && !busy,
                   help: ability.map { !$0.isHead ? "只能修改当前分支最新一个提交的说明" : ($0.pushed ? "已推送到远端，改说明会和远端分叉" : "修改这个提交的说明（⌥⌘Z 可撤销）") } ?? "",
                   perform: onReword)
            if ability?.onCurrentBranch ?? true {
                action("撤回", symbol: "arrow.uturn.backward", enabled: !busy,
                       help: clean ? "把这个提交的反向改动放进工作区，验收后再提交（⌥⌘Z 可撤销）" : "工作区有改动：会先暂放它们，再撤回",
                       perform: { if clean { model.applyCommit(commit.id, kind: .revert) } else { stashFirst = .revert } })
            } else {
                action("挑到当前分支", symbol: "arrow.down.to.line", enabled: !busy,
                       help: clean ? "把这个提交的改动放进工作区，验收后再提交（⌥⌘Z 可撤销）" : "工作区有改动：会先暂放它们，再挑选",
                       perform: { if clean { model.applyCommit(commit.id, kind: .cherryPick) } else { stashFirst = .cherryPick } })
            }
            if ability?.onCurrentBranch == true {
                if ability?.isHead == true, let parent = commit.parents.first {
                    action("撤销提交", symbol: "arrow.uturn.left.circle", enabled: !busy,
                           help: "去掉这次提交，改动放回暂存区（也可以选文件一起退回）。⌥⌘Z 可撤销",
                           perform: { model.prepareRollback(to: parent) })
                } else if ability?.isHead == false {
                    action("回滚到这里", symbol: "clock.arrow.circlepath", enabled: !busy,
                           help: "把当前分支退回到这个提交，之后的提交去掉。⌥⌘Z 可撤销",
                           perform: { model.prepareRollback(to: commit.id) })
                }
            }
            if ability?.onCurrentBranch == true, ability?.isHead == false {
                let pushed = ability?.pushed ?? false
                action("合并到最新", symbol: "arrow.triangle.merge", enabled: !pushed && !busy,
                       help: pushed ? "已推送到远端，合并后会和远端分叉" : "把从这里到最新的提交合成一个，内容不变（⌥⌘Z 可撤销）",
                       perform: { model.prepareSquash(from: commit.id) })
            }
            action("新建分支", symbol: "arrow.triangle.branch", enabled: !busy, help: "从这个提交新建分支，不会切换过去", perform: onBranch)
            action("对比", symbol: "arrow.left.arrow.right", enabled: true,
                   help: "设为对比起点，再选另一个提交就能看两者之间的差异", perform: { model.setCompareBase(commit.id) })
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.bottom, 8)
        .confirmationDialog(stashFirst == .cherryPick ? "先暂放改动再挑选？" : "先暂放改动再撤回？",
                            isPresented: Binding(get: { stashFirst != nil }, set: { if !$0 { stashFirst = nil } })) {
            Button(stashFirst == .cherryPick ? "先暂放改动再挑选" : "先暂放改动再撤回") {
                if let kind = stashFirst { model.stashThenApplyCommit(commit.id, kind: kind) }
                stashFirst = nil
            }
            Button("取消", role: .cancel) { stashFirst = nil }
        } message: {
            Text("工作区有 \(changed) 个文件的改动。会先把它们暂放（之后在改动列表下方的「暂放的改动」里拿回），再把\(stashFirst == .cherryPick ? "挑选" : "撤回")的结果放进工作区，验收后再提交。⌥⌘Z 可以一步步撤销。")
        }
    }

    private func action(_ title: String, symbol: String, enabled: Bool, help: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: symbol).themedFont(.caption, points: 10).labelStyle(.titleAndIcon)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .themedBackground(ThemeColor(token: .hover), .control)
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .help(help)
    }
}

/// A comparison is read-only. Only two saved commits can exchange places.
private struct CompareBanner: View {
    let base: String
    let target: String
    let files: Int
    let swap: (() -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(ThemeColor(token: .accent))
                Text("\(files) 个文件不同").themedFont(.system(size: 12.5, weight: .semibold), points: 12.5)
                Spacer()
                if let swap { QuietButton(title: "交换起终点", action: swap) }
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    Text("起点").foregroundStyle(.secondary)
                    Text(base).lineLimit(1).truncationMode(.tail).help(base)
                }
                GridRow {
                    Text("终点").foregroundStyle(.secondary)
                    Text(target).lineLimit(1).truncationMode(.tail).help(target)
                }
            }
            .themedFont(.caption, points: 10)
        }
        .padding(10)
    }
}

private struct RewordSheet: View {
    @Binding var text: String
    var title = "修改提交说明"
    var note = "只改说明，不改内容；暂存区里的改动不会被带进这个提交。⌥⌘Z 可以撤销。"
    var saveTitle = "保存说明"
    let onCancel: () -> Void
    let onSave: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).themedFont(.headline, points: 13)
            Text(note).themedFont(.caption, points: 10).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text).themedFont(.system(size: 12, design: .monospaced), points: 12)
                .frame(minWidth: 460, minHeight: 160)
                .themedEditorFrame()
            HStack {
                Spacer()
                Button("取消", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button(saveTitle, action: onSave).buttonStyle(.folmiProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
    }
}
