import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin
import FolmiCore

struct FileEditorPane: View {
    @ObservedObject var workspace: EditorWorkspace
    var onSave: () -> Void
    /// The column this pane shows; nil shows the active column's file.
    var column: UUID?
    var onMarkdownSideBySide: (() -> Void)?
    var markdownSideBySideBlockedReason: String?
    var onNavigate: ((Bool) -> Void)?
    @Environment(\.folmiTheme) private var theme
    @State private var syntaxStatus = "词法高亮"
    @State private var comparedConflict: EditorSaveConflict?
    @State private var comparison: EditorComparison?
    @State private var historyDocument: EditorDocument?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = PerfLog.body("FileEditorPane")
        VStack(spacing: 0) {
            if shownID == nil {
                ContentUnavailableView {
                    Label("打开一个文件开始编辑", systemImage: "doc.text")
                } description: {
                    Text("在文件树中单击预览，双击或开始编辑即可固定标签。点行号旁的改动标记可以单独暂存一段。")
                } actions: {
                    reopenTab
                }
            } else {
                HStack(spacing: 8) {
                    if isMarkdown {
                        ThemedSegmented(options: [(true, "阅读"), (false, "编辑")], selection: Binding(
                            get: { workspace.isReading(column: column) }, set: { workspace.setReading($0, column: column) }))
                            .controlSize(.small)
                        .help("阅读：排版后的文档。编辑：Markdown 源码。⇧⌥M 切换")
                        if workspace.singleFilePath == nil {
                            PaneIconButton(symbol: "rectangle.split.2x1",
                                           help: markdownSideBySideBlockedReason ?? "并排编辑和阅读，双向跟随滚动，点击一侧定位到另一侧") {
                                onMarkdownSideBySide?()
                            }
                            .disabled(onMarkdownSideBySide == nil || markdownSideBySideBlockedReason != nil)
                        }
                    }
                    Text(shown?.path ?? "")
                        .themedFont(.caption.monospaced(), points: 10).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    ZStack {
                        if let notice = workspace.notice {
                            Text(notice).themedFont(.caption, points: 10).foregroundStyle(ThemeColor(token: .modified))
                                .lineLimit(1).truncationMode(.tail).help(notice)
                                .motionContent(notice)
                                .transition(.opacity)
                        }
                    }
                    .dissolve(value: workspace.notice != nil)
                    // Keep neighboring controls still when the first edit makes Save available.
                    let dirty = shown?.isDirty == true
                    Button("保存") { saveSelected() }
                        .buttonStyle(.folmiProminent).controlSize(.small)
                        .help("保存（⌘S）")
                        .opacity(dirty ? 1 : 0)
                        .dissolve(value: dirty)
                        .disabled(!dirty)
                        .accessibilityHidden(!dirty)
                    if isMarkdown {
                        PaneIconToggle(symbol: "list.bullet.indent", isOn: $workspace.showsOutline,
                                       help: "大纲：点击标题跳转，当前一节在左边竖线上亮起")
                    }
                    if preview == nil {
                        PaneIconToggle(symbol: "return.left", isOn: $workspace.presentation.wrapLines, help: "自动换行")
                            .disabled(reading)
                        PaneIconButton(symbol: "magnifyingglass", help: reading ? "查找（⌘F）" : "查找 / 替换（⌘F）") { find() }
                    }
                    Menu {
                        Button("回到上一个位置") { navigate(back: true) }
                            .disabled(!workspace.canNavigateBack)
                        Button("前往下一个位置") { navigate(back: false) }
                            .disabled(!workspace.canNavigateForward)
                        reopenTab
                        Divider()
                        if let shown, shown.preview == nil {
                            Button("整个文件与剪贴板对比…") { compareClipboard(shown.text, false) }
                            Button("本地保存历史…") { historyDocument = shown }
                            if workspace.canUndoDraftChange(shown) {
                                Button("撤回合并或恢复，取回原草稿") { workspace.undoDraftChange(shown) }
                            }
                        }
                        Button("全部保存（⇧⌘S）") { perform { try workspace.saveAll(); onSave() } }
                            .disabled(!workspace.hasUnsavedChanges)
                        Divider()
                        if let preview {
                            Text(preview.title)
                        } else {
                            Text(isMarkdown ? "Markdown" : SyntaxLanguage(path: shown?.path ?? "").title)
                            Text(reading ? "阅读视图" : syntaxStatus)
                        }
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: Metrics.iconSize, weight: .medium))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .frame(width: Metrics.iconButton, height: Metrics.iconButton)
                    .foregroundStyle(.secondary)
                    .help("更多：全部保存、语言与高亮说明。词法着色无外部依赖，每次最多扫描前 192 Ki 字符")
                    .accessibilityLabel("更多")
                }
                .background {
                    // Keyboard shortcuts stay on even when their buttons are tucked away; only the active column has them.
                    if isActiveColumn && workspace.singleFilePath == nil {
                        Group {
                            Button("保存") { saveSelected() }.keyboardShortcut("s", modifiers: .command)
                                .disabled(shown?.isDirty != true)
                            Button("全部保存") { perform { try workspace.saveAll(); onSave() } }.keyboardShortcut("s", modifiers: [.command, .shift])
                                .disabled(!workspace.hasUnsavedChanges)
                        }
                        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .folmiSurface(.navigation)
                Divider()
                if let document = shown {
                    GeometryReader { geometry in
                        let outlineWidth = CGFloat(workspace.outlineWidth)
                        // A narrow card gives the room to the text; the outline comes back once there is space again.
                        let fits = geometry.size.width - outlineWidth >= MarkdownOutlineWidth.minimumEditor
                        HStack(spacing: 0) {
                            // The notice takes its own row above the text, so it never covers the heading being read.
                            VStack(spacing: 0) {
                                if workspace.externalChanges[document.id] != nil {
                                    ExternalChangeBanner(onShowChanges: workspace.showChanges.map { showChanges in { showChanges(document.path) } },
                                                         onDismiss: { workspace.dismissExternalChange(document.id) })
                                        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 6)
                                        .transition(.opacity.animation(Motion.resolved(Motion.reveal, reduceMotion: reduceMotion)))
                                }
                                // Keep both hosts alive at the same place in the document. Visibility and input
                                // change together, without waiting for a cross-fade.
                                ZStack {
                                    NativeCodeEditor(workspace: workspace, documentID: document.id, text: Binding(
                                        get: { workspace.documents.first { $0.id == document.id }?.text ?? "" },
                                        set: { workspace.updateText(id: document.id, text: $0) }
                                    ), syntaxStatus: $syntaxStatus, column: column, tracksDocumentRevision: true,
                                                     compareClipboard: compareClipboard)
                                    .opacity(reading || document.preview != nil ? 0 : 1)
                                    .allowsHitTesting(!reading && document.preview == nil)
                                    .accessibilityHidden(reading || document.preview != nil)
                                    // Kept for code files too (rendering nothing), so coming back to a Markdown file does not
                                    // build and load a new web view.
                                    MarkdownReaderView(workspace: workspace, documentID: document.id, text: isMarkdown ? document.text : "",
                                                       presentation: workspace.presentation, theme: theme,
                                                       navigationRevision: workspace.navigationRevision, indexRevision: workspace.indexRevision,
                                                       active: reading, isMarkdown: isMarkdown,
                                                       externalChange: workspace.externalChanges[document.id], column: column)
                                    .opacity(reading ? 1 : 0)
                                    .allowsHitTesting(reading)
                                    .accessibilityHidden(!reading)
                                    if let kind = document.preview {
                                        FilePreviewView(url: workspace.root.appendingPathComponent(document.path), kind: kind,
                                                        revision: document.fingerprint,
                                                        onEditSource: FilePreviewKind.hasSource(document.path)
                                                            ? { perform { try workspace.open(path: document.path, asText: true) } } : nil)
                                        .id(document.id)
                                    }
                                }
                            }
                            if isMarkdown && workspace.showsOutline && fits {
                                Divider()
                                MarkdownOutlinePane(outline: workspace.outline(for: column), workspace: workspace, documentID: document.id)
                                    .equatable()
                                    .frame(width: outlineWidth)
                                    .overlay(alignment: .leading) {
                                        MarkdownOutlineResizeHandle(width: $workspace.outlineWidth,
                                                                    available: geometry.size.width)
                                    }
                            }
                        }
                    }
                }
            }
        }
        .background(Color.theme(theme, \.card))
        // A preview tab has no text: the hidden editor behind it must not keep the keyboard (typing, ⌘F, ⌘A).
        .onChange(of: shownID) { _, _ in
            guard isActiveColumn, preview != nil, let window = NSApp.keyWindow, window.firstResponder is EditorTextView else { return }
            window.makeFirstResponder(nil)
        }
        // One alert for the card, from the active column, so a split card does not present it twice.
        .alert("文件未保存", isPresented: Binding(
            get: { isActiveColumn && workspace.errorMessage != nil }, set: { if !$0 { workspace.errorMessage = nil } }
        )) {
            if workspace.errorMessage == FileEditorError.changedOnDisk.errorDescription, let path = workspace.saveConflictPath {
                Button("比较两个版本") {
                    let conflict = workspace.saveConflict(for: path)
                    DispatchQueue.main.async { comparedConflict = conflict }
                }
                Button("复制我的草稿") {
                    if let draft = workspace.documents.first(where: { $0.id == path })?.text { FileActionsMenu.copy(draft) }
                }
            }
            Button("知道了", role: .cancel) { workspace.errorMessage = nil }
        } message: { Text(workspace.errorMessage ?? "") }
        .sheet(item: $comparedConflict) { EditorSaveConflictSheet(conflict: $0, workspace: workspace) }
        .sheet(item: $comparison) { EditorComparisonSheet(comparison: $0) }
        .sheet(item: $historyDocument) { EditorHistorySheet(workspace: workspace, document: $0) }
    }

    private func compareClipboard(_ source: String, _ selection: Bool) {
        guard let path = shownID else { return }
        do { comparison = try EditorComparison.clipboard(path: path, source: source, selection: selection,
                                                         clipboard: NSPasteboard.general.string(forType: .string)) }
        catch { workspace.showNotice(error.localizedDescription) }
    }

    @ViewBuilder private var reopenTab: some View {
        if let path = workspace.lastClosedPath {
            Button("重新打开已关闭的标签「\((path as NSString).lastPathComponent)」") {
                perform { try workspace.reopenLastClosedTab() }
            }
            .help(path)
        }
    }

    private var shownID: String? {
        guard let column else { return workspace.selectedDocumentID }
        return workspace.columns.index(of: column).flatMap { workspace.columns.columns[$0].selected }
    }
    private var shown: EditorDocument? { shownID.flatMap { id in workspace.documents.first { $0.id == id } } }
    private var isActiveColumn: Bool { column == nil || column == workspace.columns.activeID }
    private var reading: Bool { isMarkdown && workspace.isReading(column: column) }
    private var preview: FilePreviewKind? { shown?.preview }
    private var isMarkdown: Bool { ["md", "markdown", "mdown"].contains((shown?.path as NSString?)?.pathExtension.lowercased() ?? "") }
    private func saveSelected() {
        guard let id = shownID else { return }
        perform { try workspace.save(id: id); onSave() }
    }
    private func find() {
        guard preview == nil else { return }
        if reading { workspace.openReaderFindByColumn[column ?? workspace.columns.activeID]?() }
        else { NSApp.sendAction(#selector(NSTextView.performTextFinderAction(_:)), to: nil, from: FindPanelSender()) }
    }
    private func navigate(back: Bool) {
        if let onNavigate { onNavigate(back) }
        else { workspace.navigate(back: back) }
    }
    private func perform(_ operation: () throws -> Void) {
        do { try operation() } catch { workspace.errorMessage = error.localizedDescription }
    }
}

/// The open files as tabs, shown in the editor card's title strip so the card has one row of tabs, not two.
struct EditorTabStrip: View {
    @ObservedObject var workspace: EditorWorkspace
    var onSave: () -> Void
    var onShowHistory: (String) -> Void
    /// The column whose tabs these are; nil for the active column.
    var column: UUID?
    /// 向左拆分 / 向右拆分 and 移到左边一栏 / 右边一栏 from a tab's menu, handled by the model.
    var onSplit: ((String, Bool) -> Void)?
    var onMove: ((String, Bool) -> Void)?
    @State private var closeDocumentID: String?
    @State private var showsClosePrompt = false
    @Namespace private var tabFill

    var body: some View {
        let _ = PerfLog.body("EditorTabStrip")
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(tabs) { document in
                        let dirty = document.isDirty
                        EditorTabButton(path: document.path, isDirty: dirty, selected: selectedID == document.id,
                                        temporary: workspace.previewTabs.values.contains(document.id),
                                        underline: tabFill,
                                        onSelect: { select(document.id) },
                                        onPin: { workspace.pinTab(document.id) },
                                        onClose: {
                                            if dirty && workspace.closingClosesFile(document.id, in: columnID) {
                                                closeDocumentID = document.id; showsClosePrompt = true
                                            } else { perform { try workspace.closeTab(id: document.id, in: columnID) } }
                                        },
                                        onCloseTabs: { workspace.closeTabs($0, around: document.id, in: columnID) },
                                        fileURL: workspace.root.appendingPathComponent(document.path),
                                        onShowHistory: { onShowHistory(document.path) },
                                        canSplit: workspace.columns.canSplit && onSplit != nil,
                                        canMoveLeft: canMove(toRight: false), canMoveRight: canMove(toRight: true),
                                        onSplit: { onSplit?(document.id, $0) }, onMove: { onMove?(document.id, $0) })
                        .equatable()
                        .id(document.id)
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, 2)
                .motion(Motion.state, value: tabs.map(\.id))
                .motion(Motion.state, value: selectedID)
            }
            .onChange(of: selectedID) { _, id in
                guard let id else { return }
                // A tab chosen off the strip's edge scrolls into view rather than the strip jumping.
                withMotion(Motion.scroll) { proxy.scrollTo(id) }
            }
        }
        .confirmationDialog("这个文件还有未保存的改动", isPresented: $showsClosePrompt, titleVisibility: .visible) {
            Button("保存后关闭") {
                guard let id = closeDocumentID else { return }
                perform {
                    try workspace.save(id: id)
                    try workspace.closeTab(id: id, in: columnID)
                    onSave()
                }
                closeDocumentID = nil
            }
            Button("放弃改动并关闭", role: .destructive) {
                if let id = closeDocumentID { perform { try workspace.closeTab(id: id, in: columnID, discard: true) } }
                closeDocumentID = nil
            }
            Button("取消", role: .cancel) { closeDocumentID = nil }
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() } catch { workspace.errorMessage = error.localizedDescription }
    }
    private var columnID: UUID? { column ?? (workspace.columns.isSplit ? workspace.columns.activeID : nil) }
    private var shownColumn: PaneColumn? {
        guard let column else { return workspace.columns.active }
        return workspace.columns.index(of: column).map { workspace.columns.columns[$0] }
    }
    private var tabs: [EditorDocument] {
        (shownColumn?.tabs ?? []).compactMap { id in workspace.documents.first { $0.id == id } }
    }
    private var selectedID: String? { shownColumn?.selected }
    private func select(_ id: String) {
        if let column { workspace.columns.select(id, in: column) } else { workspace.selectedDocumentID = id }
    }
    private func canMove(toRight: Bool) -> Bool {
        guard onMove != nil, let column = shownColumn, let index = workspace.columns.index(of: column.id) else { return false }
        return workspace.columns.neighbour(of: index, toRight: toRight) != nil
    }
}

/// One editor tab: a dirty dot, the file name and a close button that shows on hover or for the selected tab.
/// The accent underline slides between tabs.
/// Compared by what it shows, not by its closures (which only capture the document id), so a keystroke or a switch
/// re-renders the tabs whose dot or selection changed rather than every tab.
private struct EditorTabButton: View, Equatable {
    let path: String
    let isDirty: Bool
    let selected: Bool
    let temporary: Bool
    let underline: Namespace.ID
    let onSelect: () -> Void
    let onPin: () -> Void
    let onClose: () -> Void
    let onCloseTabs: (EditorWorkspace.TabCloseScope) -> Void
    let fileURL: URL
    let onShowHistory: () -> Void
    var canSplit = false
    var canMoveLeft = false
    var canMoveRight = false
    var onSplit: (Bool) -> Void = { _ in }
    var onMove: (Bool) -> Void = { _ in }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.path == b.path && a.isDirty == b.isDirty && a.selected == b.selected && a.temporary == b.temporary
            && a.underline == b.underline && a.fileURL == b.fileURL
            && a.canSplit == b.canSplit && a.canMoveLeft == b.canMoveLeft && a.canMoveRight == b.canMoveRight
    }
    @State private var hovering = false
    @State private var closeHovering = false
    @Environment(\.folmiTheme) private var theme

    var body: some View {
        let _ = PerfLog.body("EditorTabButton")
        HStack(spacing: 2) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    Circle().fill(ThemeColor(token: .modified)).frame(width: 6, height: 6)
                        .opacity(isDirty ? 1 : 0)
                        .dissolve(value: isDirty)
                        .accessibilityHidden(true)
                    Text((path as NSString).lastPathComponent).italic(temporary).lineLimit(1)
                        .themedFont(.system(size: 12, weight: selected ? .medium : .regular), points: 12)
                        .foregroundStyle(ThemeColor(token: selected ? .foreground : .secondaryText))
                    if temporary {
                        Text("预览").themedFont(.caption2, points: 10).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 9).padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .simultaneousGesture(TapGesture(count: 2).onEnded(onPin))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(isDirty ? "未保存" : temporary ? "临时预览" : "")
            Button(action: onClose) {
                // The tab shows its × on hover; the × lights its own disc only under the pointer.
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 16, height: 16)
                    .themedBackground(ThemeColor(token: .hover, opacity: closeHovering ? 1 : 0), .control)
                    .dissolve(value: closeHovering, animation: Motion.hover)
            }
            .buttonStyle(.pressable)
            .onHover { closeHovering = $0 }
            .opacity(selected || hovering ? 1 : 0)
            .accessibilityHidden(!(selected || hovering))
            .help("关闭 \(path)")
        }
        .padding(.trailing, 4)
        .background {
            // The selected tab's fill slides from tab to tab.
            if selected {
                TabBackground(selected: true).matchedGeometryEffect(id: "tabFill", in: underline)
            } else if hovering {
                TabBackground(selected: false, hovering: true)
            }
        }
        .onHover { hovering = $0 }
        .dissolve(value: hovering, animation: Motion.hover)
        .help(temporary ? "\(path)\n双击标签或开始编辑即可固定" : path)
        .contextMenu {
            if temporary {
                Button("固定标签", action: onPin)
                Divider()
            }
            Button("关闭", action: onClose)
            Button("关闭其他") { onCloseTabs(.others) }
            Button("关闭左侧") { onCloseTabs(.left) }
            Button("关闭右侧") { onCloseTabs(.right) }
            Button("关闭已保存") { onCloseTabs(.saved) }
            Button("关闭全部") { onCloseTabs(.all) }
            Divider()
            Button("向左拆分") { onSplit(false) }.disabled(!canSplit)
            Button("向右拆分（⌘\\）") { onSplit(true) }.disabled(!canSplit)
            if canMoveLeft { Button("移到左边一栏") { onMove(false) } }
            if canMoveRight { Button("移到右边一栏") { onMove(true) } }
            Button("只看这个文件的提交历史", action: onShowHistory)
            Divider()
            FileActionsMenu(url: fileURL, relativePath: path)
        }
    }
}

/// Path and Finder actions shared by the tab and file-tree menus.
struct FileActionsMenu: View {
    let url: URL
    let relativePath: String
    var body: some View {
        Button("复制文件") { Self.copyFiles([url]) }
            .disabled(!FileManager.default.fileExists(atPath: url.path))
        Button("复制路径") { Self.copy(url.path) }
        Button("复制相对路径") { Self.copy(relativePath) }
        Button("复制文件名") { Self.copy(url.lastPathComponent) }
        Divider()
        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("用默认应用打开") { NSWorkspace.shared.open(url) }
    }
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @discardableResult
    static func copyFiles(_ urls: [URL], to pasteboard: NSPasteboard = .general) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(urls.map { $0 as NSURL })
    }
}

/// Shown over a document that another program (usually the agent in the terminal) just changed on disk.
struct ExternalChangeBanner: View {
    let onShowChanges: (() -> Void)?
    let onDismiss: () -> Void
    var body: some View {
        let _ = PerfLog.body("ExternalChangeBanner")
        HStack(spacing: 10) {
            Circle().fill(ThemeColor(token: .accent)).frame(width: 7, height: 7)
            Text("这个文件刚被其他程序修改，已自动刷新").themedFont(.system(size: 12.5), points: 12.5)
            Spacer(minLength: 8)
            if let onShowChanges {
                Button("查看改动", action: onShowChanges).buttonStyle(.themedLink).themedFont(.system(size: 12.5), points: 12.5)
            }
            Button("知道了", action: onDismiss).buttonStyle(.pressable).foregroundStyle(.secondary).themedFont(.system(size: 12.5), points: 12.5)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .folmiSurface(.popover, cornerRadius: 10)
    }
}
