import SwiftUI
import AppKit
import FolmiCore

/// The editor card's frame. Its tab row, comment menu and page are separate views, so an editor tab change
/// re-renders the tab row and the tree selection, not the page under them.
struct EditorCard: View {
    let model: FolmiModel
    let tracker: PaneFocusTracker

    var body: some View {
        let _ = PerfLog.body("EditorCard")
        folmiCard(.editor, model: model, tracker: tracker) {
            EditorCardTabs(model: model)
        } accessory: {
            if let editor = model.editorWorkspace { EditorSplitMenu(model: model, workspace: editor) }
            ReviewCommentsMenu(model: model)
        } content: {
            EditorCardPage(model: model, tracker: tracker)
        }
    }
}

struct EditorCardTabs: View {
    let model: FolmiModel
    var body: some View {
        let _ = PerfLog.body("EditorCardTabs")
        ContentModeSwitcher(model: model)
        if let modeDetail {
            // The switcher already names the mode; only its detail is added.
            Text(modeDetail).themedFont(.system(size: 12), points: 12).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 4)
                .motionContent(modeDetail)
        }
    }
    private var modeDetail: String? {
        switch model.content {
        case .diff: return model.diffLoading || model.fileDiffs.isEmpty ? nil : "\(model.fileDiffs.count) 个文件"
        case .allChanges: return model.snapshot.map { "\($0.files.count) 个文件" }
        case .tasks: return model.currentIdeaTasks.map { "随手记 \($0.filter(\.entry.status.isOpen).count) 项没做完" }
        default: return nil
        }
    }
}

/// Stable, named navigation; document tabs occupy their own row below it.
struct ContentModeSwitcher: View {
    let model: FolmiModel
    @Namespace private var fill
    private static let modes: [(FolmiContent, String, String)] = [
        (.editor, "doc.text", "编辑（打开的文件）"), (.diff, "plus.forwardslash.minus", "差异（左侧选中的改动）"),
        (.allChanges, "checklist", "全部改动（逐处验收）"), (.history, "clock", "历史（提交记录）"),
        (.tasks, "checkmark.square", "待办（随手记里的待办，⌘⇧T）")]

    var body: some View {
        let _ = PerfLog.body("ContentModeSwitcher")
        // 待办 gives up its title first, so the four review pages keep theirs a while longer on a narrow card.
        ViewThatFits(in: .horizontal) {
            navigation(titled: Set(Self.modes.map(\.0)))
            navigation(titled: Set(Self.modes.map(\.0)).subtracting([.tasks]))
            navigation(titled: [])
        }
    }

    private func navigation(titled: Set<FolmiContent>) -> some View {
        HStack(spacing: 1) {
            ForEach(Self.modes, id: \.0) { mode, symbol, help in
                let selected = model.content == mode
                // The page dissolves only for a switch made here: one restored at launch or made by the app lands at once.
                Button { withMotion(Motion.state) { model.showContent(mode) } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: symbol).font(.system(size: Metrics.iconSize, weight: .medium))
                        if titled.contains(mode) {
                            Text(mode.rawValue).themedFont(.system(size: 12, weight: .medium), points: 12).fixedSize()
                        }
                    }
                    .foregroundStyle(ThemeColor(token: selected ? .foreground : .secondaryText))
                    .padding(.horizontal, 7).frame(height: Metrics.iconButton)
                    .background {
                        if selected { SegmentThumb().matchedGeometryEffect(id: "mode", in: fill) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .help(help)
                .accessibilityLabel(mode.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .segmentTrack()
        .motion(Motion.state, value: model.content)
        .fixedSize()
    }
}

struct ReviewCommentsMenu: View {
    let model: FolmiModel
    var body: some View {
        let _ = PerfLog.body("ReviewCommentsMenu")
        let comments = model.currentReviewComments
        if !comments.isEmpty {
            let sendable = comments.filter { !$0.outdated }, outdated = comments.filter(\.outdated)
            Menu {
                Group {
                    Button("加到 \(model.agentTitle) 输入框", action: model.handReviewCommentsToAgent)
                        .disabled(model.agentSession?.isReadOnly == true)
                        .help(model.agentSession?.isReadOnly == true ? "请先切到可发送消息的会话" : "评论和选中内容会一起加到草稿")
                    Button("发送到终端（不回车）", action: model.sendReviewCommentsToTerminal)
                    Button("复制到剪贴板", action: model.copyReviewComments)
                }
                .disabled(sendable.isEmpty)
                Divider()
                ForEach(sendable) { comment in
                    Menu("\(comment.reference) · \(comment.body.prefix(24))") {
                        Button("跳到原处") { model.revealReviewComment(comment.id) }.disabled(model.busy)
                        Button("删除评论", role: .destructive) { model.deleteReviewComment(comment.id) }
                    }
                }
                if !outdated.isEmpty {
                    Section("已过时（不会发送）") {
                        ForEach(outdated) { comment in
                            Button("删除 \(comment.reference) · \(comment.body.prefix(24))") { model.deleteReviewComment(comment.id) }
                        }
                        Button("清除 \(outdated.count) 条已过时评论", action: model.clearOutdatedReviewComments)
                    }
                }
                Divider()
                Button("清空全部评论", role: .destructive, action: model.clearReviewComments)
            } label: {
                Label(sendable.isEmpty ? "\(outdated.count) 条评论已过时" : "发送 \(sendable.count) 条评论"
                      + (outdated.isEmpty ? "" : "（\(outdated.count) 条已过时）"), systemImage: "text.bubble")
            } primaryAction: { model.sendReviewCommentsToTerminal() }
            .menuStyle(.borderedButton).controlSize(.small).fixedSize()
            .help("点击发送到终端（⌥⌘↩），也可以从菜单跳到评论或加到 AI 输入框")
        }
    }
}

struct EditorCardPage: View {
    let model: FolmiModel
    let tracker: PaneFocusTracker
    var body: some View {
        let _ = PerfLog.body("EditorCardPage")
        // The title switcher's thumb carries the selection; the page under it dissolves. The page being left is gone
        // within a tenth of a second, and the pages stack rather than push each other down mid-switch.
        let editorPage = model.content == .editor || model.content == .diff
        ZStack {
            if model.commitPreviewOrigin != nil {
                CommitPreviewPane(model: model).transition(.page)
            } else if editorPage, let editor = model.editorWorkspace {
                EditorOrDiffPage(model: model, workspace: editor, tracker: tracker).id(editor.root.path).transition(.page)
            } else if model.content == .allChanges {
                AllChangesView(model: model).id(model.repositoryURL?.path).transition(.page)
            } else if model.content == .history {
                HistoryView(model: model).id(model.repositoryURL?.path).transition(.page)
            } else if model.content == .tasks {
                TasksPage(model: model).id(model.repositoryURL?.path).transition(.page)
            } else if model.content == .calls {
                CallMapPage(model: model).transition(.page)
            } else { DiffPane(model: model).transition(.page) }
        }
    }
}

struct DiffPane: View {
    let model: FolmiModel
    @State private var showsLoading = false

    var body: some View {
        let _ = PerfLog.body("DiffPane")
        Group {
            if model.fileDiffs.isEmpty {
                if model.diffLoading { Color.clear }
                else if model.snapshot?.files.isEmpty == true { DoneState(model: model) }
                else { panePlaceholder(symbol: "rectangle.split.2x1", title: "没有待比较的改动", detail: "选择左侧改动文件查看左右 diff；支持多选。") }
            } else {
                VStack(spacing: 0) {
                    DiffToolbar(model: model, diff: model.fileDiffs.count == 1 ? model.fileDiffs.first : nil)
                    Divider()
                    if model.fileDiffs.count == 1, let diff = model.fileDiffs.first, diff.file.isConflict {
                        ConflictView(model: model, diff: diff)
                    } else if let diff = renderedMarkdown {
                        MarkdownDiffView(model: model, diff: diff)
                    } else {
                        sourceDiff
                    }
                }
                .disabled(model.diffLoading)
                .assistBeside(model)
            }
        }
        .background(Color.theme(model.theme, \.card))
        .overlay(alignment: .topTrailing) {
            let visible = model.diffLoading && showsLoading
            ZStack {
                if visible {
                    WaitingLabel(title: "正在读取差异…", waiting: true)
                        .themedFont(.caption.weight(.medium), points: 10)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .themedCapsule(.regularMaterial, stroke: true)
                        .padding(6)
                        .transition(.opacity)
                }
            }
            .dissolve(value: visible)
            .allowsHitTesting(false)
        }
        .task(id: model.diffLoading) {
            showsLoading = false
            guard model.diffLoading else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            showsLoading = model.diffLoading
        }
    }
    private var sourceDiff: some View {
                SideBySideDiff(diffs: model.fileDiffs, selectedLines: model.selectedLines, busy: model.busy,
                               onToggleLine: { model.toggleLine($0, in: $1) },
                               onApplyHunk: { model.applyHunk($0, in: $1) },
                               onApplySelection: { model.applySelectedLines($0, in: $1) },
                               onStageFile: model.stageFile, onUnstageFile: model.unstageFile, onEditFile: model.editPath,
                               comments: model.currentReviewComments,
                               onComment: { model.addReviewComment($0, hunk: $1, in: $2) },
                               onDeleteComment: model.deleteReviewComment,
                               onExplain: model.explainHunk, onHandToAgent: model.handHunkToAgent, agentTitle: model.agentTitle,
                               layout: model.diffLayout, commentReveal: model.reviewCommentReveal,
                               onEditPoint: { point, diff in Task { await model.editDiffPoint(point, in: diff) } },
                               editReveal: model.diffEditReveal,
                               onDiscardHunk: { model.askDiscardHunk($0, in: $1, selected: $2) },
                               discardBlocker: { model.discardBlocker([$0.file]) }, inlineModel: model)
    }
    /// One Markdown file, shown rendered unless the user switched this view to source.
    private var renderedMarkdown: FileDiff? {
        guard model.fileDiffs.count == 1, let diff = model.fileDiffs.first, model.showsRenderedMarkdownDiff(diff),
              EditorWorkspace.isMarkdownPath(diff.file.path), !diff.rawPatch.contains("Binary files ") else { return nil }
        return diff
    }
}

/// Above a single file's diff: how it is shown (渲染 / 源码 for Markdown), and the whole-file actions the rendered
/// view has no hunk buttons for.
struct DiffToolbar: View {
    let model: FolmiModel
    /// The one file shown, or nil when several are selected.
    let diff: FileDiff?
    private var rendered: Bool { diff.map { model.showsRenderedMarkdownDiff($0) && EditorWorkspace.isMarkdownPath($0.file.path) } == true }
    var body: some View {
        let _ = PerfLog.body("DiffToolbar")
        GeometryReader { geometry in
            toolbar(compact: geometry.size.width < 610)
        }
        .frame(height: 34)
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if let diff {
                Text(diff.file.path).themedFont(.system(size: 12, weight: .medium), points: 12).lineLimit(1).truncationMode(.middle)
                    .help(diff.file.path)
                Text(diff.area == .staged ? "已暂存" : "工作区").themedFont(.caption, points: 10).foregroundStyle(.secondary).fixedSize()
            } else {
                Text("\(model.fileDiffs.count) 个文件").themedFont(.system(size: 12, weight: .medium), points: 12)
            }
            Spacer(minLength: 8)
            if diff == nil, model.fileDiffs.count > 1 {
                Button(model.area == .staged ? "取消暂存这 \(model.fileDiffs.count) 个文件" : "暂存这 \(model.fileDiffs.count) 个文件",
                       action: model.toggleStageSelectedFiles)
                    .controlSize(.small).disabled(model.busy)
            }
            if !compact, let diff, diff.area == .working {
                DiscardFilesButton(model: model, files: [diff.file], diff: diff).controlSize(.small)
            }
            if let diff, diff.file.worktreeCode != "D", diff.file.indexCode != "D" {
                Button {
                    let selected = model.selectedLines[diff.file.path] ?? []
                    if diff.canEditPoint, let hunk = diff.hunks.first(where: { $0.lines.contains { selected.contains($0.id) } }),
                       let point = DiffEditPoint.inHunk(hunk, selected: selected) {
                        Task { await model.editDiffPoint(point, in: diff) }
                    } else { model.editBeside(diff) }
                } label: {
                    Label("在旁边编辑", systemImage: "rectangle.split.2x1").labelStyle(.titleAndIcon)
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(model.busy)
                .help("在差异旁边打开文件，跳到选中的改动；未选行时跳到第一处改动")
            }
            if let diff, rendered {
                Button(diff.area == .staged ? "取消暂存" : "暂存文件") {
                    diff.area == .staged ? model.unstageFile(diff.file) : model.stageFile(diff.file)
                }.controlSize(.small).disabled(model.busy)
                if !compact { Button("编辑") { model.editPath(diff.file.path) }.controlSize(.small) }
            }
            if compact {
                moreActions
            } else {
                if let diff, EditorWorkspace.isMarkdownPath(diff.file.path) {
                    ThemedSegmented(options: [(true, "渲染"), (false, "源码")], selection: markdownRendering)
                        .controlSize(.small)
                        .help("Markdown 改动按排版后的样子看，或看源码行")
                }
                if !rendered {
                    WhitespaceFoldToggle(model: model)
                    DiffLayoutPicker(model: model)
                }
            }
        }
        .padding(.horizontal, 12).frame(height: 34)
    }

    private var markdownRendering: Binding<Bool> {
        Binding(get: { rendered }, set: {
            model.reviewCommentReveal = nil
            model.markdownDiffRendered = $0
        })
    }

    private var moreActions: some View {
        Menu {
            if !rendered {
                Picker("差异布局", selection: Binding(get: { model.diffLayout }, set: { model.diffLayout = $0 })) {
                    ForEach(DiffLayout.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.inline)
                Toggle("折叠空白改动", isOn: Binding(get: { model.foldWhitespace }, set: { model.foldWhitespace = $0 }))
            }
            if let diff, EditorWorkspace.isMarkdownPath(diff.file.path) {
                Toggle("渲染 Markdown", isOn: markdownRendering)
                if rendered { Button("编辑") { model.editPath(diff.file.path) } }
            }
            if let diff, diff.area == .working {
                Divider()
                DiscardFilesButton(model: model, files: [diff.file], diff: diff)
            }
        } label: {
            Label("差异显示和更多操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).fixedSize().help("差异显示和更多操作")
    }
}

struct TerminalCard: View {
    let model: FolmiModel
    let tracker: PaneFocusTracker
    @State private var renamingTerminal: TerminalSession?
    @State private var terminalName = ""

    var body: some View {
        let _ = PerfLog.body("TerminalCard")
        if let terminal = model.terminalSession {
            let columns = model.repositoryURL.flatMap { model.terminalColumns[$0.path] } ?? PaneColumns()
            folmiCard(.terminal, model: model, tracker: tracker) {
                if columns.isSplit {
                    // Each column has its own tabs; the header keeps only the card's name.
                    PaneTitle(title: "终端", detail: "\(model.terminalTabs.count) 个")
                } else {
                    let titles = TerminalSession.distinctTitles(model.terminalTabs.map(\.displayTitle))
                    PaneTabGroup {
                        ForEach(Array(model.terminalTabs.enumerated()), id: \.element.id) { index, session in
                            TerminalTabButton(session: session, title: titles[index], selected: session === terminal && !model.aiTabSelected,
                                              select: { model.selectTerminalTab(session.id) },
                                              rename: { terminalName = session.name; renamingTerminal = session },
                                              close: { model.closeTerminalTab(session.id) },
                                              canSplit: columns.canSplit,
                                              split: { model.splitTerminal(toRight: $0, tab: session.id) })
                        }
                        PaneTab(title: "AI", dot: !model.aiTabSelected && model.agentTabNeedsYou, selected: model.aiTabSelected) { model.openAgentTab() }
                    }
                }
            } accessory: {
                // Always shown so the list is reachable without the shortcut; the count appears only when
                // terminals run outside this project, since then there is something here you can't already see.
                if let count = model.allTerminalCountOutsideProject {
                    Button { model.showAllTerminals = true } label: {
                        Label("\(count)", systemImage: "rectangle.stack").themedFont(.caption, points: 11)
                    }
                    .buttonStyle(.pressable)
                    .help("全部终端（⌃⌥T）")
                    .accessibilityLabel("全部终端，\(count) 个")
                } else {
                    PaneIconButton(symbol: "rectangle.stack", help: "全部终端（⌃⌥T）") { model.showAllTerminals = true }
                }
                SplitMenu(reason: model.splitBlockedReason(.terminal)) { model.splitTerminal(toRight: $0) }
                PaneIconButton(symbol: "text.bubble", help: "说人话：把终端里选中的内容讲明白") {
                    if let text = model.terminalSelection, !text.isEmpty { model.assist(.plain, text: text, source: "终端选中内容") }
                    else { NSSound.beep() }
                }
                PaneIconButton(symbol: "character.bubble", help: "翻译终端里选中的内容（⌃⌘T）") {
                    if let text = model.terminalSelection, !text.isEmpty { model.assist(.translate, text: text, source: "终端选中内容") }
                    else { NSSound.beep() }
                }
                PaneIconButton(symbol: "plus", help: "新建终端标签（⌃⇧`）", action: model.newTerminalTab)
                PaneIconButton(symbol: "arrow.counterclockwise", help: "重开这个终端（替换当前 shell）", action: model.restartTerminal)
            } content: {
                if columns.isSplit {
                    TerminalColumnsView(model: model, columns: columns, tracker: tracker) { session in
                        terminalName = session.name; renamingTerminal = session
                    }
                } else {
                    ZStack {
                        TerminalPane(session: terminal).id(terminal.id).opacity(model.aiTabSelected ? 0 : 1)
                            .allowsHitTesting(!model.aiTabSelected)
                        if model.aiTabSelected {
                            AgentPane(model: model).background(Color.theme(model.theme, \.card))
                                .transition(.tabContent(fromTrailing: true))
                        }
                    }
                    .motion(Motion.state, value: model.aiTabSelected)
                    // The width check runs here too, so the split button knows whether a second column fits.
                    .background { GeometryReader { geometry in Color.clear.onAppear { noteRoom(geometry.size.width) }
                        .onChange(of: geometry.size.width) { _, width in noteRoom(width) } } }
                }
            }
            .alert("重命名终端标签", isPresented: Binding(get: { renamingTerminal != nil }, set: { if !$0 { renamingTerminal = nil } })) {
                TextField("例如 agent、测试", text: $terminalName)
                Button("确定") { if let session = renamingTerminal { model.renameTerminalTab(session.id, to: terminalName) } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("留空则显示程序设置的标题。")
            }
        }
    }
    private func noteRoom(_ width: CGFloat) {
        let room = Double(width) / 2 >= ColumnMetrics.terminalMinimum
        if model.splitRoom[.terminal] != room { model.splitRoom[.terminal] = room }
    }
}
