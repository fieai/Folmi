import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin
import FolmiCore

struct EditorDocument: Identifiable, Equatable {
    let id: String
    let path: String
    var text: String { didSet { textRevision = UUID() } }
    private(set) var textRevision = UUID()
    var originalText: String
    var fingerprint: String
    /// Set for a read-only preview tab (pictures, Word, PDF…); its text stays empty and its fingerprint is the file's
    /// size and modification time.
    var preview: FilePreviewKind? = nil
    var isDirty: Bool { text != originalText }
}

struct EditorTextEdit: Sendable {
    let range: NSRange
    let replacement: String
}

enum FileEditorError: LocalizedError, Equatable {
    case unsafePath
    case symbolicLink
    case notRegularFile
    case tooLarge
    case tooManyOpenFiles
    case unsupportedText
    case changedOnDisk
    case unsavedChanges
    case mixedLineEndings
    case io(String)

    var errorDescription: String? {
        switch self {
        case .unsafePath: return "只能访问当前项目内的普通文件；Git 元数据和越界路径不可编辑。"
        case .symbolicLink: return "为避免写入链接指向的其他位置，编辑器不打开符号链接。"
        case .notRegularFile: return "这不是可编辑的普通文件。"
        case .tooManyOpenFiles: return "每个项目最多打开 100 个编辑标签，请先关闭一些标签。"
        case .tooLarge: return "文件超过 2 MiB，请使用外部编辑器打开。"
        case .unsupportedText: return "只支持 UTF-8 文本；二进制、包含 NUL 或其他编码的文件不能编辑。"
        case .changedOnDisk: return "文件已被其他程序修改，未覆盖磁盘内容。当前编辑草稿仍保留，请先比较两个版本。"
        case .unsavedChanges: return "文件还有未保存的改动。"
        case .mixedLineEndings: return "原文件混用了多种换行符。为避免改变整份文件，请先在外部编辑器统一换行符。当前草稿已保留。"
        case .io(let message): return "文件操作失败：\(message)"
        }
    }
}

/// Edits only explicitly opened regular files beneath one root.
/// Disk fingerprints are checked before an atomic replacement; this is not an external-writer CAS lock.
@MainActor
final class EditorWorkspace: ObservableObject {
    let root: URL
    let singleFilePath: String?
    @Published var documents: [EditorDocument] = []
    /// Browsing in one column must not replace a file being compared in another.
    @Published private(set) var previewTabs: [UUID: String] = [:]
    /// Only the location of an explicitly closed tab, never discarded text.
    @Published private var lastClosedTab: (column: UUID, state: EditorTabState, readerLine: Int?)?
    var lastClosedPath: String? { lastClosedTab?.state.path }
    /// The 编辑 page's columns (向左拆分 / 向右拆分). Each holds some of `documents` as tabs; one file can be in two.
    @Published var columns = PaneColumns() {
        didSet {
            // Moving a preview or splitting it into a second column makes it a regular tab.
            for (id, path) in previewTabs where !columns.columns.contains(where: { $0.id == id && $0.tabs.contains(path) })
                || columns.columns.contains(where: { $0.id != id && $0.tabs.contains(path) }) {
                previewTabs[id] = nil
            }
            let removed = Set(oldValue.columns.map(\.id)).subtracting(columns.columns.map(\.id))
            for id in removed {
                readingByColumn[id] = nil
                editorTopLineByColumn[id] = nil
                editorScrollRequests[id] = nil
                openReaderFindByColumn[id] = nil
                readerTopLineByColumn[id] = nil
                readerScrollToLineByColumn[id] = nil
                editorScrollToLineByColumn[id] = nil
                locateEditorLineByColumn[id] = nil
                outlines[id] = nil
            }
        }
    }
    /// The document shown in the active column: what ⌘S, sending to the terminal and the other commands work on.
    var selectedDocumentID: String? {
        get { columns.selected }
        set { if columns.selected != newValue { columns.select(newValue) } }
    }
    @Published var errorMessage: String?
    @Published private(set) var saveConflictPath: String?
    private enum Location: Equatable {
        case file(column: UUID, state: EditorTabState, readerLine: Int?)
        case reviewComment(UUID)
    }
    @Published private var backLocations: [Location] = []
    @Published private var forwardLocations: [Location] = []
    var canNavigateBack: Bool { !backLocations.isEmpty }
    var canNavigateForward: Bool { !forwardLocations.isEmpty }
    private(set) var navigationRestoresScroll = false
    private(set) var navigationReaderLine: Int?
    /// Caret and scroll per tab. Deliberately not published: it changes on every caret move and scroll frame, and
    /// publishing it re-rendered the whole window while typing or scrolling. `onSessionChange` reports it instead.
    var tabStates: [String: EditorTabState] = [:]
    /// The task line the task page changed last (MarkdownTaskCompletion.swift).
    var lastTaskLineEdit: TaskLineEdit?
    /// Called after caret or scroll state changed, so the owner can save the session later.
    var onSessionChange: (() -> Void)?
    /// "发送到终端" in the editor's right-click menu, with the text view's selection.
    var sendSelectionToTerminal: ((NSRange) -> Void)?
    /// 查看调用关系 from the editor's menu: the file, its text and the clicked position.
    var showCallsAt: ((String, String, Int) -> Void)?
    /// "发到终端" in the Markdown reader: the text as read on the page (no Markdown marks), with its line reference.
    var sendTextToTerminal: ((String, String) -> Void)?
    /// 评论 in the Markdown reader: document path, 1-based first and last source line, and the selected text.
    var commentSelection: ((String, Int, Int, String) -> Void)?
    /// 说人话 / 去 AI 腔 on selected text, with where it came from.
    var assistSelection: ((AIAssistState.Mode, String, String) -> Void)?
    /// 问 / 交给 Codex on a selection: the action, the document's path, its text and the selected range.
    var selectionAI: ((EditorSelectionAction, String, String, NSRange) -> Void)?
    var agentTitle: (() -> String)?
    /// 问 / 交给 agent in the Markdown reader: document path, 1-based first and last source line, and the text as read.
    var readerSelectionAI: ((EditorSelectionAction, String, Int, Int, String) -> Void)?
    /// Headings of each column's Markdown document and the section at its caret, for the outline beside it.
    private var outlines: [UUID: MarkdownOutlineModel] = [:]
    func outline(for column: UUID?) -> MarkdownOutlineModel {
        let id = column ?? columns.activeID
        if let outline = outlines[id] { return outline }
        let outline = MarkdownOutlineModel()
        outlines[id] = outline
        return outline
    }
    var outline: MarkdownOutlineModel { outline(for: nil) }
    /// A short message shown in the editor bar for a few seconds.
    @Published private(set) var notice: String?
    private var noticeTask: Task<Void, Never>?
    /// The window's 玻璃材质 choice, for the editor's floating controls.
    var glassSurfaces = true

    func showNotice(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            self?.notice = nil
        }
    }
    @Published var presentation = EditorPresentation()
    private let defaultMarkdownReading: Bool
    @Published private(set) var readingByColumn: [UUID: Bool] = [:]
    /// Commands and the saved Bool always describe the column the user is working in.
    var markdownReading: Bool {
        get { isReading(column: columns.activeID) }
        set { setReading(newValue, column: columns.activeID) }
    }
    func isReading(column: UUID?) -> Bool { readingByColumn[column ?? columns.activeID] ?? defaultMarkdownReading }
    func setReading(_ reading: Bool, column: UUID?) {
        let column = column ?? columns.activeID
        guard let pane = columns.columns.first(where: { $0.id == column && !$0.isDiff }),
              isReading(column: column) != reading else { return }
        if let id = pane.selected, NativeCodeEditor.isMarkdownPath(id),
           let document = documents.first(where: { $0.id == id }) {
            if reading {
                // The reader opens at the editor's top visible line.
                if let line = editorTopLineByColumn[column]?() { readerTopLineByColumn[column, default: [:]][id] = line }
            } else {
                // The editor opens with the reader's top line at its top; a caret far from there moves to it.
                let line = readerTopLineByColumn[column]?[id] ?? 0
                editorScrollRequests[column] = (id, line)
                let starts = MarkdownReaderView.Coordinator.lineStarts(document.text)
                let caret = tabStates[id]?.selectionLocation ?? 0
                let caretLine = starts.lastIndex { $0 <= caret } ?? 0
                if caretLine < line || caretLine > line + 40 {
                    var state = tabStates[id] ?? EditorTabState(path: document.path)
                    state.selectionLocation = starts[min(line, starts.count - 1)]; state.selectionLength = 0
                    tabStates[id] = state
                }
            }
        }
        readingByColumn[column] = reading
    }
    /// The source editor's top visible line (0-based), provided by the editor while it is on screen.
    var editorTopLineByColumn: [UUID: () -> Int?] = [:]
    var editorTopLine: (() -> Int?)? {
        get { editorTopLineByColumn[columns.activeID] }
        set { editorTopLineByColumn[columns.activeID] = newValue }
    }
    /// The column the last reveal was for, so only that column's editor scrolls and takes focus.
    var navigationColumn: UUID?
    /// Where the source editor should scroll when it next becomes the visible view: this line at its top.
    var editorScrollRequests: [UUID: (id: String, line: Int)] = [:]
    var editorScrollRequest: (id: String, line: Int)? {
        get { editorScrollRequests[columns.activeID] }
        set { editorScrollRequests[columns.activeID] = newValue }
    }
    /// Opens the reading view's find bar; set by the reader while it is on screen.
    var openReaderFindByColumn: [UUID: () -> Void] = [:]
    var openReaderFind: (() -> Void)? {
        get { openReaderFindByColumn[columns.activeID] }
        set { openReaderFindByColumn[columns.activeID] = newValue }
    }
    /// "查看改动" on the external-change banner: the model shows this file's diff.
    var showChanges: ((String) -> Void)?
    /// When a clean open document was last replaced by a newer version from disk (another program, an agent).
    @Published private(set) var externalChanges: [String: Date] = [:]
    /// Two readers of the same file keep their own place; commands use the active column's place.
    var readerTopLineByColumn: [UUID: [String: Int]] = [:]
    var readerTopLine: [String: Int] {
        get { readerTopLineByColumn[columns.activeID] ?? [:] }
        set { readerTopLineByColumn[columns.activeID] = newValue }
    }
    var readerScrollToLineByColumn: [UUID: (Int) -> Void] = [:]
    var editorScrollToLineByColumn: [UUID: (String, Int) -> Void] = [:]
    var locateEditorLineByColumn: [UUID: (String, Int) -> Void] = [:]

    func editingColumn(for documentID: String, beside column: UUID?) -> UUID? {
        let column = column ?? columns.activeID
        return columns.columns.first {
            $0.id != column && !$0.isDiff && $0.selected == documentID && !isReading(column: $0.id)
        }?.id
    }
    func followingEditorLine(for documentID: String, column: UUID?) -> Int? {
        guard let source = editingColumn(for: documentID, beside: column) else { return nil }
        return editorTopLineByColumn[source]?()
    }
    func followEditorScroll(from column: UUID, documentID: String, line: Int) {
        guard !isReading(column: column), columns.columns.contains(where: { $0.id == column && $0.selected == documentID }) else { return }
        for target in columns.columns where target.id != column && target.selected == documentID && isReading(column: target.id) {
            readerTopLineByColumn[target.id, default: [:]][documentID] = line
            readerScrollToLineByColumn[target.id]?(line)
        }
    }
    func followReaderScroll(from column: UUID, documentID: String, line: Int, moveCaret: Bool = false) {
        guard isReading(column: column), columns.columns.contains(where: { $0.id == column && $0.selected == documentID }) else { return }
        for target in columns.columns where target.id != column && target.selected == documentID && !isReading(column: target.id) {
            if moveCaret { locateEditorLineByColumn[target.id]?(documentID, line) }
            else { editorScrollToLineByColumn[target.id]?(documentID, line) }
        }
    }
    /// The outline beside Markdown files.
    @Published var showsOutline = true
    /// The outline's width, set by dragging its edge; saved with the preferences.
    @Published var outlineWidth: Double = 220
    var wikiPathCache: (date: Date, paths: [String])?
    @Published private(set) var navigationRevision: UInt64 = 0
    /// Bumped by the model whenever the index may have changed, so open editors reload their gutter base.
    @Published var indexRevision: UInt64 = 0
    /// Reads a file's index version for gutter marks; nil when the file is not tracked as regular text.
    var loadIndexBase: ((String) async -> IndexBase?)?
    /// Writes new index content for one file (the gutter's "暂存这段").
    var stageIndexText: ((IndexBase, Data) -> Void)?
    /// 在光标所在行显示最后修改人; kept in the preferences by the model.
    @Published var showsLineBlame = true
    /// Who last changed each line of a file in HEAD, for the note after the caret's line.
    var loadBlame: (@MainActor (String) async -> LineBlame.Source)?
    /// Commits that changed lines `first...last` (1-based, as HEAD has them) of a file.
    var loadLineHistory: ((String, Int, Int) async -> [FileBlame.Commit])?
    /// Shows a commit in the history view.
    var showCommit: ((String) -> Void)?

    nonisolated private static let maximumBytes = 2 * 1_024 * 1_024
    private struct Format: Sendable {
        let hasBOM: Bool
        let newline: String
        let mixedNewlines: Bool
    }
    private struct DiskFile {
        let bytes: Data
        let metadata: stat
    }
    private var formats: [String: Format] = [:]
    private var diskStamps: [String: FileStamp] = [:]
    lazy var history = EditorHistory(root: root)
    private var draftUndo: [String: (revision: UUID, document: EditorDocument, format: Format)] = [:]

    init(root: URL, markdownReading: Bool = true, singleFilePath: String? = nil) {
        defaultMarkdownReading = markdownReading
        self.singleFilePath = singleFilePath
        let candidate = root.standardizedFileURL
        // Foundation keeps the /var spelling while its directory enumerator returns /private/var.
        // A POSIX canonical path keeps containment checks consistent for both spellings.
        if let resolved = realpath(candidate.path, nil) {
            self.root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            free(resolved)
        } else {
            self.root = candidate.resolvingSymlinksInPath()
        }
    }

    var selectedDocument: EditorDocument? {
        documents.first { $0.id == selectedDocumentID }
    }
    var hasUnsavedChanges: Bool { documents.contains { $0.isDirty } }

    /// What the window outside the editor card shows from this workspace.
    struct ChromeSignature: Equatable {
        let ids: [String]
        let dirty: [Bool]
        let selected: String?
        let reading: Bool
        let outline: Bool
        let outlineWidth: Double
        let canNavigateBack: Bool
        let canNavigateForward: Bool
    }
    var chromeSignature: ChromeSignature {
        ChromeSignature(ids: documents.map(\.id), dirty: documents.map(\.isDirty), selected: selectedDocumentID,
                        reading: markdownReading, outline: showsOutline, outlineWidth: outlineWidth,
                        canNavigateBack: canNavigateBack, canNavigateForward: canNavigateForward)
    }

    /// Opens a tab for the file. Pictures and documents open as a preview; so does a file that is not UTF-8 text or is
    /// too big to edit. `asText` opens an SVG's source in place of its preview tab.
    /// `column` puts the tab in that column; otherwise a file already open shows in the column that has it.
    func open(path: String, asText: Bool = false, in column: UUID? = nil, temporary: Bool = false) throws {
        let components = try safeComponents(path)
        let normalizedPath = components.joined(separator: "/")
        guard singleFilePath == nil || singleFilePath == normalizedPath else { throw FileEditorError.unsafePath }
        let existing = documents.firstIndex { $0.id == normalizedPath }
        let preview = temporary && existing == nil
        let replaced = preview ? previewTabs[column ?? columns.activeID] : nil
        func show() {
            if lastClosedPath == normalizedPath { lastClosedTab = nil }
            // A previous search jump must not take focus back from the tree when a new editor is built.
            if temporary { navigationColumn = nil; navigationReaderLine = nil }
            // Read first so a failed preview leaves both the old tab and its selection intact.
            if let replaced, let index = documents.firstIndex(where: { $0.id == replaced && !$0.isDirty }) {
                columns.replace(replaced, with: normalizedPath)
                // Keep the strip order on restart if this preview is later pinned.
                documents.swapAt(index, documents.count - 1)
                removeDocument(at: documents.count - 1)
            }
            if let column, columns.index(of: column) != nil { columns.select(normalizedPath, in: column) }
            else { selectedDocumentID = normalizedPath }
            if preview { previewTabs[columns.activeID] = normalizedPath }
            else if !temporary { pinTab(normalizedPath) }
        }
        if let index = existing {
            guard asText, documents[index].preview != nil else { show(); return }
            let text = try readText(normalizedPath)
            documents[index] = EditorDocument(id: normalizedPath, path: normalizedPath, text: text.text, originalText: text.text,
                                              fingerprint: text.fingerprint)
            formats[normalizedPath] = text.format
            show()
            return
        }
        guard documents.count < 100 || replaced != nil else { throw FileEditorError.tooManyOpenFiles }
        if !asText, let kind = FilePreviewKind(path: normalizedPath) { try openPreview(normalizedPath, kind: kind); show(); return }
        let opened: (text: String, format: Format, fingerprint: String)
        do { opened = try readText(normalizedPath) }
        catch FileEditorError.unsupportedText where !asText { try openPreview(normalizedPath, kind: .file); show(); return }
        catch FileEditorError.tooLarge where !asText {
            try openPreview(normalizedPath, kind: .document)
            show()
            showNotice("文件超过 2 MiB，只能预览")
            return
        }
        documents.append(EditorDocument(id: normalizedPath, path: normalizedPath,
                                        text: opened.text, originalText: opened.text,
                                        fingerprint: opened.fingerprint))
        formats[normalizedPath] = opened.format
        tabStates[normalizedPath] = EditorTabState(path: normalizedPath)
        show()
    }

    private func readText(_ path: String) throws -> (text: String, format: Format, fingerprint: String) {
        let disk = try withFile(path: path) { fd, _ in try Self.read(fd: fd) }
        let (text, format) = try Self.decode(disk.bytes)
        diskStamps[path] = FileStamp(disk.metadata)
        return (text, format, Self.fingerprint(disk.bytes))
    }

    private func openPreview(_ path: String, kind: FilePreviewKind) throws {
        let metadata = try withFile(path: path) { fd, _ in try Self.regularFileStat(fd: fd) }
        diskStamps[path] = FileStamp(metadata)
        documents.append(EditorDocument(id: path, path: path, text: "", originalText: "", fingerprint: Self.previewStamp(metadata), preview: kind))
        tabStates[path] = EditorTabState(path: path)
    }

    func comparisonSide(path: String) throws -> EditorComparison.Side {
        guard singleFilePath == nil || singleFilePath == path else { throw FileEditorError.unsafePath }
        if let draft = documents.first(where: { $0.id == path && $0.isDirty }) {
            return .init(title: path + "（草稿）", path: path, content: .text(draft.text))
        }
        return try withFile(path: path) { fd, _ in
            let metadata = try Self.regularFileStat(fd: fd)
            let kind = FilePreviewKind(path: path)
            if kind == nil, metadata.st_size <= Self.maximumBytes,
               let text = Self.readerText(try Self.read(fd: fd).bytes) {
                return .init(title: path, path: path, content: .text(text))
            }
            let url = root.appendingPathComponent(path)
            return .init(title: path, path: path, content: .preview(url, kind ?? .file, Self.previewStamp(metadata)))
        }
    }

    /// A preview tab is not read into memory; its size and modification time tell when the file changed.
    nonisolated private static func previewStamp(_ metadata: stat) -> String {
        "\(metadata.st_size)-\(metadata.st_mtimespec.tv_sec).\(metadata.st_mtimespec.tv_nsec)"
    }

    private struct CleanTab: Sendable {
        let id: String
        let fingerprint: String
        let stamp: FileStamp?
        let isPreview: Bool
    }

    private struct CleanReload: Sendable {
        let tab: CleanTab
        let stamp: FileStamp
        let fingerprint: String
        let text: String?
        let format: Format?
    }

    private var cleanTabs: [CleanTab] {
        documents.filter { !$0.isDirty }.map {
            CleanTab(id: $0.id, fingerprint: $0.fingerprint, stamp: diskStamps[$0.id], isPreview: $0.preview != nil)
        }
    }

    /// Only changed clean documents are read after the stat check. Saving a draft still verifies the disk bytes.
    @discardableResult
    func reloadCleanDocuments() -> [String] {
        applyCleanReloads(Self.readCleanReloads(root: root, tabs: cleanTabs))
    }

    @discardableResult
    func reloadCleanDocumentsInBackground() async -> [String] {
        let root = self.root, tabs = cleanTabs
        guard !tabs.isEmpty else { return [] }
        let changes = await Task.detached(priority: .utility) { Self.readCleanReloads(root: root, tabs: tabs) }.value
        return applyCleanReloads(changes)
    }

    nonisolated private static func readCleanReloads(root: URL, tabs: [CleanTab]) -> [CleanReload] {
        let device = FileStamp.preciseDevice(at: root.path)
        return tabs.compactMap { tab in
            try? Self.withFile(root: root, path: tab.id) { fd, _ in
                let metadata = try Self.regularFileStat(fd: fd)
                let stamp = FileStamp(metadata)
                if stamp == tab.stamp && stamp.hasPreciseChangeTime(on: device) { return nil }
                if tab.isPreview {
                    return CleanReload(tab: tab, stamp: stamp, fingerprint: Self.previewStamp(metadata), text: nil, format: nil)
                }
                let disk = try Self.read(fd: fd, metadata: metadata)
                let fingerprint = Self.fingerprint(disk.bytes)
                let decoded = fingerprint == tab.fingerprint ? nil : try Self.decode(disk.bytes)
                return CleanReload(tab: tab, stamp: stamp, fingerprint: fingerprint, text: decoded?.0, format: decoded?.1)
            }
        }
    }

    private func applyCleanReloads(_ changes: [CleanReload]) -> [String] {
        var replaced: [String] = []
        for change in changes {
            let id = change.tab.id
            guard let index = documents.firstIndex(where: { $0.id == id }), !documents[index].isDirty,
                  documents[index].fingerprint == change.tab.fingerprint,
                  (documents[index].preview != nil) == change.tab.isPreview, diskStamps[id] == change.tab.stamp else { continue }
            diskStamps[id] = change.stamp
            guard change.fingerprint != change.tab.fingerprint else { continue }
            if let text = change.text {
                documents[index].text = text
                documents[index].originalText = text
                formats[id] = change.format
            }
            documents[index].fingerprint = change.fingerprint
            externalChanges[id] = Date()
            replaced.append(id)
        }
        return replaced
    }
    func dismissExternalChange(_ id: String) { externalChanges[id] = nil }

    /// Flips the task box whose mark sits at `offset` (` ` ↔ `x`). A document without other edits is saved right away,
    /// so ticking a box in the reading view behaves like a checklist; otherwise it joins the unsaved edits.
    func toggleTask(at offset: Int, in documentID: String) throws {
        guard let document = documents.first(where: { $0.id == documentID }) else { return }
        let source = document.text as NSString
        guard offset > 0, offset + 1 < source.length,
              source.substring(with: NSRange(location: offset - 1, length: 1)) == "[",
              source.substring(with: NSRange(location: offset + 1, length: 1)) == "]" else { return }
        let mark = source.substring(with: NSRange(location: offset, length: 1))
        // In progress (/) completes; done (x) and dropped (-) open again.
        guard [" ", "/", "x", "X", "-"].contains(mark) else { return }
        let wasClean = !document.isDirty
        updateText(id: documentID, text: source.replacingCharacters(in: NSRange(location: offset, length: 1), with: [" ", "/"].contains(mark) ? "x" : " "))
        if wasClean, selectedDocumentID == documentID { try saveSelected() }
    }

    /// Leaves the reading view for the source, with the caret at the start of `line` (0-based).
    /// 编辑这里: switch to the source with the caret at `line`, or with `selecting` selected when the reader found the
    /// exact words that were selected.
    func editMarkdown(at line: Int?, in documentID: String, selecting: NSRange? = nil) {
        if let document = documents.first(where: { $0.id == documentID }), line != nil || selecting != nil {
            var state = tabStates[documentID] ?? EditorTabState(path: document.path)
            if let selecting {
                let range = EditorTextPosition.clamp(selecting, in: document.text)
                state.selectionLocation = range.location; state.selectionLength = range.length
            } else if let line {
                let starts = MarkdownReaderView.Coordinator.lineStarts(document.text)
                state.selectionLocation = starts[max(0, min(line, starts.count - 1))]; state.selectionLength = 0
            }
            tabStates[documentID] = state
        }
        markdownReading = false
    }

    /// Only paths and caret/scroll state are persisted. Unsaved text stays in this in-memory workspace.
    func sessionState() -> [EditorTabState] {
        documents.filter { !previewTabs.values.contains($0.id) }.prefix(100).map { document in
            var state = tabStates[document.id] ?? EditorTabState(path: document.path)
            let range = EditorTextPosition.clamp(NSRange(location: state.selectionLocation, length: state.selectionLength), in: document.text)
            state.selectionLocation = range.location; state.selectionLength = range.length
            state.scrollOffset = state.scrollOffset.isFinite ? max(0, state.scrollOffset) : 0
            return state
        }
    }

    var sessionColumns: PaneColumns {
        var saved = columns
        for path in previewTabs.values { saved.remove(path) }
        return saved
    }

    func pinTab(_ id: String) {
        if let column = previewTabs.first(where: { $0.value == id })?.key { previewTabs[column] = nil }
    }

    func restoreSession(tabs: [EditorTabState], selectedPath: String?, columns saved: PaneColumns? = nil) {
        var failures = [String]()
        for state in tabs.prefix(100) {
            do {
                try open(path: state.path)
                guard let document = documents.first(where: { $0.id == state.path }) else { continue }
                let selection = EditorTextPosition.clamp(NSRange(location: max(0, state.selectionLocation), length: max(0, state.selectionLength)), in: document.text)
                tabStates[state.path] = EditorTabState(path: state.path, selectionLocation: selection.location,
                    selectionLength: selection.length, scrollOffset: state.scrollOffset.isFinite ? max(0, state.scrollOffset) : 0)
            } catch { failures.append("\(state.path)：\(error.localizedDescription)") }
        }
        if let saved {
            columns = saved
            columns.keep(documents.map(\.id))
        } else if let selectedPath, documents.contains(where: { $0.id == selectedPath }) { selectedDocumentID = selectedPath }
        else { selectedDocumentID = documents.first?.id }
        if !failures.isEmpty { errorMessage = "部分编辑标签无法恢复，其余标签已保留。\n" + failures.joined(separator: "\n") }
    }

    func reveal(path: String, range: NSRange? = nil, line: Int? = nil, column: Int? = nil,
                selectionLength: Int = 0, heading: String? = nil, fromComment: UUID? = nil) throws {
        let origin = fromComment.map(Location.reviewComment) ?? currentLocation()
        try open(path: path)
        guard let document = selectedDocument else { return }
        let headingLine = heading.flatMap { MarkdownLinks.headingLine($0, in: document.text) }
        let targetLine = headingLine ?? line
        let position: NSRange
        if let range { position = EditorTextPosition.clamp(range, in: document.text) }
        else if let targetLine {
            let start = EditorTextPosition.range(line: targetLine, column: headingLine == nil ? column ?? 1 : 1, in: document.text)
            position = EditorTextPosition.clamp(NSRange(location: start.location, length: selectionLength), in: document.text)
        }
        else { position = EditorTextPosition.clamp(NSRange(location: tabStates[document.id]?.selectionLocation ?? 0, length: 0), in: document.text) }
        var state = tabStates[document.id] ?? EditorTabState(path: document.path)
        state.selectionLocation = position.location; state.selectionLength = position.length
        tabStates[document.id] = state
        let readerLine = targetLine.map { max(0, $0 - 1) } ?? (range == nil ? nil : Self.sourceLine(at: position.location, in: document.text))
        if isReading(column: columns.activeID), NativeCodeEditor.isMarkdownPath(document.id), let readerLine {
            readerTopLineByColumn[columns.activeID, default: [:]][document.id] = readerLine
        }
        rememberJump(from: origin, to: currentLocation())
        navigationRestoresScroll = false
        navigationReaderLine = readerLine
        navigationColumn = columns.activeID
        navigationRevision &+= 1
    }

    private static func sourceLine(at offset: Int, in text: String) -> Int {
        MarkdownReaderView.Coordinator.lineStarts(text).lastIndex { $0 <= offset } ?? 0
    }

    private func currentLocation() -> Location? {
        guard let document = selectedDocument else { return nil }
        let column = columns.activeID
        let state = tabStates[document.id] ?? EditorTabState(path: document.path)
        let readerLine = NativeCodeEditor.isMarkdownPath(document.id) && isReading(column: column)
            ? readerTopLineByColumn[column]?[document.id] ?? Self.sourceLine(at: state.selectionLocation, in: document.text)
            : nil
        return .file(column: column, state: state, readerLine: readerLine)
    }

    private func rememberJump(from origin: Location?, to destination: Location?) {
        guard let origin, let destination, origin != destination else { return }
        backLocations = Array((backLocations + [origin]).suffix(50))
        forwardLocations = []
    }

    func recordReviewCommentJump(to id: UUID, from currentComment: UUID?) {
        rememberJump(from: currentComment.map(Location.reviewComment) ?? currentLocation(), to: .reviewComment(id))
    }

    func noteReaderLocation(_ line: Int, in id: String, column: UUID) {
        readerTopLineByColumn[column, default: [:]][id] = line
    }

    /// In-page links can resolve a rendered anchor more precisely than its source heading slug.
    func recordReaderAnchor(in id: String, column: UUID, from: Int, to: Int) {
        noteReaderLocation(from, in: id, column: column)
        let origin = currentLocation()
        noteReaderLocation(to, in: id, column: column)
        if columns.activeID == column, selectedDocumentID == id { rememberJump(from: origin, to: currentLocation()) }
    }

    @discardableResult
    func navigate(back: Bool, fromComment: UUID? = nil, showComment: ((UUID) -> Bool)? = nil) -> Bool {
        let origin = fromComment.map(Location.reviewComment) ?? currentLocation()
        while let target = back ? backLocations.popLast() : forwardLocations.popLast() {
            switch target {
            case .reviewComment(let id):
                guard showComment?(id) == true else { continue }
            case .file(let column, let state, let readerLine):
                do { try restoreLocation(column: column, state: state, readerLine: readerLine) }
                catch { continue }
            }
            if let origin {
                if back { forwardLocations.append(origin) } else { backLocations.append(origin) }
            }
            onSessionChange?()
            return true
        }
        return false
    }

    private func restoreLocation(column: UUID, state: EditorTabState, readerLine: Int?) throws {
        let targetColumn = columns.columns.first(where: { $0.id == column && !$0.isDiff })?.id
        try open(path: state.path, in: targetColumn)
        guard let document = selectedDocument else { return }
        let column = columns.activeID
        if NativeCodeEditor.isMarkdownPath(document.id) { setReading(readerLine != nil, column: column) }
        editorScrollRequests[column] = nil
        let selection = EditorTextPosition.clamp(NSRange(location: state.selectionLocation, length: state.selectionLength), in: document.text)
        tabStates[document.id] = EditorTabState(path: document.path, selectionLocation: selection.location,
                                               selectionLength: selection.length, scrollOffset: state.scrollOffset)
        if let readerLine { readerTopLineByColumn[column, default: [:]][document.id] = readerLine }
        navigationRestoresScroll = true
        navigationReaderLine = readerLine
        navigationColumn = column
        navigationRevision &+= 1
    }

    /// Files a ⌘-clicked link hands to their default app; the ones with a preview tab open here instead.
    static let externalExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "ico", "svg",
                                                  "pdf", "mp4", "mov", "mp3", "wav", "zip"]

    /// ⌘-click on a Markdown link in `documentPath`: web addresses go to the browser, project files open here at their
    /// line or heading, images and PDFs in a preview tab. Anything outside the project is refused.
    func followLink(_ target: String, from documentPath: String) {
        switch MarkdownLinks.resolve(target, from: documentPath) {
        case .web(let url):
            NSWorkspace.shared.open(url)
        case .anchor(let anchor):
            guard let document = documents.first(where: { $0.id == documentPath }),
                  let line = MarkdownLinks.headingLine(anchor, in: document.text) else { errorMessage = "找不到标题「\(anchor)」。"; return }
            try? reveal(path: documentPath, line: line)
        case let .file(path, line, anchor):
            if let singleFilePath {
                guard path == singleFilePath else { showNotice("请用「打开文件…」打开其他文件"); return }
                try? reveal(path: path, line: line, heading: anchor)
                return
            }
            let url = root.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                errorMessage = "找不到链接的文件：\(path)"; return
            }
            // Only an existing path resolves its symlinks, so this check comes after the existence check.
            let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            guard (url.resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(base) else {
                errorMessage = "链接指向项目之外，没有打开：\(target)"; return
            }
            if isDirectory.boolValue { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
            if Self.externalExtensions.contains(url.pathExtension.lowercased()), FilePreviewKind(path: path) == nil {
                NSWorkspace.shared.open(url); return
            }
            do {
                try reveal(path: path, line: line, heading: anchor)
            } catch { errorMessage = "打开链接失败：\(error.localizedDescription)" }
        case let .wiki(name, anchor):
            followWikiLink(name, anchor: anchor, from: documentPath) { name in
                let alert = NSAlert()
                alert.messageText = "还没有笔记「\(name)」"
                alert.informativeText = "在当前文件所在的文件夹新建 \(name).md 并打开？"
                alert.addButton(withTitle: "新建"); alert.addButton(withTitle: "取消")
                return alert.runModal() == .alertFirstButtonReturn
            }
        case .refused(let reason):
            errorMessage = reason + "：" + target
        }
    }

    func updateEditorState(id: String, selection: NSRange, scrollOffset: Double) {
        guard let document = documents.first(where: { $0.id == id }) else { return }
        let range = EditorTextPosition.clamp(selection, in: document.text)
        let state = EditorTabState(path: document.path, selectionLocation: range.location, selectionLength: range.length,
                                   scrollOffset: scrollOffset.isFinite ? max(0, scrollOffset) : 0)
        if tabStates[id] != state { tabStates[id] = state; onSessionChange?() }
    }

    func updateText(id: String, text: String) {
        guard let index = documents.firstIndex(where: { $0.id == id }), documents[index].preview == nil,
              documents[index].text != text else { return }
        pinTab(id)
        documents[index].text = text
    }

    func updateText(id: String, from revision: UUID, edits: [EditorTextEdit]) -> UUID? {
        guard let index = documents.firstIndex(where: { $0.id == id }), documents[index].preview == nil,
              documents[index].textRevision == revision else { return nil }
        var text = documents[index].text
        for edit in edits {
            if let range = Range(edit.range, in: text) {
                text.replaceSubrange(range, with: edit.replacement)
            } else {
                // TextKit can replace a scalar inside a composed character.
                let source = text as NSString
                guard edit.range.location <= source.length, NSMaxRange(edit.range) <= source.length else { return nil }
                text = source.replacingCharacters(in: edit.range, with: edit.replacement)
            }
        }
        if !edits.isEmpty { pinTab(id) }
        documents[index].text = text
        return documents[index].textRevision
    }

    func saveSelected() throws {
        guard let id = selectedDocumentID else { return }
        try save(id: id)
    }

    func saveAll() throws {
        // Stop on the first conflict; already-saved files remain saved and all other drafts remain intact.
        for id in documents.filter({ $0.isDirty }).map(\.id) { try save(id: id) }
    }

    func close(id: String, discard: Bool = false) throws {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        guard discard || !documents[index].isDirty else { throw FileEditorError.unsavedChanges }
        removeDocument(at: index)
        columns.remove(id)
    }

    private func removeDocument(at index: Int) {
        let id = documents.remove(at: index).id
        draftUndo[id] = nil
        formats.removeValue(forKey: id)
        tabStates.removeValue(forKey: id)
        diskStamps[id] = nil
        if externalChanges[id] != nil { externalChanges[id] = nil }
    }

    /// Closes the tab in one column. A file still open in another column stays open there, so nothing is asked.
    func closeTab(id: String, in column: UUID?, discard: Bool = false) throws {
        let source = column ?? columns.activeID
        guard let document = documents.first(where: { $0.id == id }) else { return }
        let state = tabStates[id] ?? EditorTabState(path: id)
        let line = NativeCodeEditor.isMarkdownPath(id) && isReading(column: source)
            ? readerTopLineByColumn[source]?[id] ?? Self.sourceLine(at: state.selectionLocation, in: document.text)
            : nil
        if let column, columns.columns.contains(where: { $0.id != column && $0.tabs.contains(id) }) {
            columns.remove(id, from: column)
        } else { try close(id: id, discard: discard) }
        lastClosedTab = (source, state, line)
    }

    func reopenLastClosedTab() throws {
        guard let tab = lastClosedTab else { return }
        if documents.contains(where: { $0.id == tab.state.path }) {
            // A split may still hold a live draft and its newer caret.
            try open(path: tab.state.path, in: tab.column)
        } else {
            try restoreLocation(column: tab.column, state: tab.state, readerLine: tab.readerLine)
        }
    }
    /// Whether closing the tab in this column closes the file (and so may lose unsaved edits).
    func closingClosesFile(_ id: String, in column: UUID?) -> Bool {
        guard let column else { return true }
        return !columns.columns.contains { $0.id != column && $0.tabs.contains(id) }
    }

    enum TabCloseScope: CaseIterable { case others, left, right, saved, all }
    /// Closes a group of tabs around `id`. Tabs with unsaved edits stay open (nothing is lost without asking);
    /// returns how many were kept.
    /// Only the tabs of the column holding `id` count (the active column when given none).
    @discardableResult
    func closeTabs(_ scope: TabCloseScope, around id: String, in column: UUID? = nil) -> Int {
        guard let position = column.flatMap(columns.index(of:)) ?? columns.column(containing: id) else { return 0 }
        let columnID = columns.columns[position].id
        let tabs = columns.columns[position].tabs
        guard let index = tabs.firstIndex(of: id) else { return 0 }
        let ids: [String]
        switch scope {
        case .others: ids = tabs.filter { $0 != id }
        case .left: ids = Array(tabs[..<index])
        case .right: ids = Array(tabs[(index + 1)...])
        case .saved: ids = tabs.filter { tab in documents.first { $0.id == tab }?.isDirty != true }
        case .all: ids = tabs
        }
        let targets = ids.compactMap { tab in documents.first { $0.id == tab } }
        let selectedClosed = columns.columns[position].selected.map(ids.contains) ?? false
        var kept = 0
        for document in targets {
            if document.isDirty && closingClosesFile(document.id, in: columnID) { kept += 1 }
            else { try? closeTab(id: document.id, in: columnID) }
        }
        if selectedClosed, scope != .all, columns.index(of: columnID) != nil, documents.contains(where: { $0.id == id }) {
            columns.select(id, in: columnID)
        }
        if kept > 0 { showNotice("\(kept) 个未保存的标签保留了") }
        return kept
    }

    func filePaths() throws -> [String] {
        _ = try safeComponents("__file_browser_guard__")
        let ignored = Set([".git", ".build", "build", "node_modules", "vendor", "dist"])
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants],
            errorHandler: { _, error in enumerationError = error; return false }
        ) else { throw FileEditorError.io("无法读取项目文件列表") }
        var paths: [String] = []
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited > 20_000 || paths.count >= 5_000 { break }
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true || ignored.contains(url.lastPathComponent.lowercased()) {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true else { continue }
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard url.path.hasPrefix(prefix) else { continue }
            let relative = String(url.path.dropFirst(prefix.count))
            // Enumeration does not read the file. Open and save repeat anchored path checks.
            _ = try safeComponents(relative)
            paths.append(relative)
        }
        if let error = enumerationError { throw FileEditorError.io(error.localizedDescription) }
        return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func save(id: String) throws {
        guard let index = documents.firstIndex(where: { $0.id == id }), documents[index].isDirty else { return }
        let document = documents[index]
        if saveConflictPath == id { saveConflictPath = nil }
        guard let format = formats[id] else { throw FileEditorError.unsupportedText }
        guard !format.mixedNewlines else { throw FileEditorError.mixedLineEndings }
        guard !document.text.contains("\0") else { throw FileEditorError.unsupportedText }
        var data = Data(document.text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: format.newline).utf8)
        if format.hasBOM { data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0) }
        guard data.count <= Self.maximumBytes else { throw FileEditorError.tooLarge }
        do { try Self.writeSave(root: root, path: id, expected: document.fingerprint, data: data) }
        catch FileEditorError.changedOnDisk {
            saveConflictPath = id
            throw FileEditorError.changedOnDisk
        }
        documents[index].originalText = documents[index].text
        documents[index].fingerprint = Self.fingerprint(data)
        draftUndo[id] = nil
        do { try history.saved(path: id, before: document.originalText, after: document.text) }
        catch { showNotice("文件已保存，但本地历史未写入。\(error.localizedDescription)") }
    }

    func saveConflict(for id: String) -> EditorSaveConflict? {
        guard let document = documents.first(where: { $0.id == id && $0.isDirty }) else { return nil }
        do {
            let disk = try readText(id)
            return EditorSaveConflict(path: id, draft: document.text, disk: disk.text, diskError: nil,
                                      base: document.originalText, diskFingerprint: disk.fingerprint, revision: document.textRevision)
        } catch {
            return EditorSaveConflict(path: id, draft: document.text, disk: nil, diskError: error.localizedDescription)
        }
    }

    func acceptMerge(_ conflict: EditorSaveConflict, text: String) throws {
        guard !EditorDraftMerge.unresolved(text) else { throw FolmiError.unsupported("请先处理合并标记。") }
        guard let revision = conflict.revision, let fingerprint = conflict.diskFingerprint else { throw FileEditorError.changedOnDisk }
        try replaceDraft(id: conflict.path, revision: revision, fingerprint: fingerprint, text: text)
        saveConflictPath = nil
    }

    func restoreHistory(_ document: EditorDocument, version: EditorHistory.Version) throws {
        guard try history.versions(document.id).contains(version) else { throw FolmiError.unsupported("历史记录已变化，请重新选择。") }
        try replaceDraft(id: document.id, revision: document.textRevision, fingerprint: document.fingerprint, text: version.text)
    }

    private func replaceDraft(id: String, revision: UUID, fingerprint: String, text: String) throws {
        guard let index = documents.firstIndex(where: { $0.id == id }), documents[index].textRevision == revision,
              let format = formats[id] else { throw FolmiError.unsupported("编辑内容已经变化，请重新打开对比。") }
        guard text.utf8.count <= Self.maximumBytes else { throw FileEditorError.tooLarge }
        guard !text.contains("\0") else { throw FileEditorError.unsupportedText }
        let disk = try withFile(path: id) { fd, _ in try Self.read(fd: fd) }
        guard Self.fingerprint(disk.bytes) == fingerprint else { throw FileEditorError.changedOnDisk }
        let (diskText, diskFormat) = try Self.decode(disk.bytes)
        guard !diskFormat.mixedNewlines else { throw FileEditorError.mixedLineEndings }
        let previous = documents[index]
        var updated = previous
        updated.originalText = diskText
        updated.fingerprint = fingerprint
        updated.text = text
        pinTab(id)
        formats[id] = diskFormat
        diskStamps[id] = FileStamp(disk.metadata)
        draftUndo[id] = (updated.textRevision, previous, format)
        documents[index] = updated
        showNotice("已放入编辑器，可在「更多」里撤回。")
    }

    func canUndoDraftChange(_ document: EditorDocument) -> Bool {
        draftUndo[document.id]?.revision == document.textRevision
    }

    func undoDraftChange(_ document: EditorDocument) {
        guard let index = documents.firstIndex(where: { $0.id == document.id }),
              let undo = draftUndo[document.id], undo.revision == documents[index].textRevision else { return }
        draftUndo[document.id] = nil
        formats[document.id] = undo.format
        documents[index] = undo.document
    }

    nonisolated private static func writeSave(root: URL, path: String, expected: String, data: Data) throws {
        try withFile(root: root, path: path) { fd, parentFD in
            let before = try Self.read(fd: fd)
            guard Self.fingerprint(before.bytes) == expected else { throw FileEditorError.changedOnDisk }
            let filename = try safeComponents(path, root: root).last!
            let temporaryName = ".folmi-save-\(UUID().uuidString)"
            let temporaryFD = openat(parentFD, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard temporaryFD >= 0 else { throw Self.systemError() }
            defer {
                Darwin.close(temporaryFD)
                unlinkat(parentFD, temporaryName, 0)
            }
            try write(data, fd: temporaryFD)
            guard fchmod(temporaryFD, before.metadata.st_mode & mode_t(0o7777)) == 0 else { throw Self.systemError() }
            guard fsync(temporaryFD) == 0 else { throw Self.systemError() }
            // Check both the opened inode and the current directory entry before replacing it.
            let latest = try Self.read(fd: fd)
            let currentFD = openat(parentFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard currentFD >= 0 else {
                if errno == ELOOP { throw FileEditorError.symbolicLink }
                throw FileEditorError.changedOnDisk
            }
            defer { Darwin.close(currentFD) }
            let current = try Self.read(fd: currentFD)
            guard latest.metadata.st_dev == before.metadata.st_dev,
                  latest.metadata.st_ino == before.metadata.st_ino,
                  current.metadata.st_dev == before.metadata.st_dev,
                  current.metadata.st_ino == before.metadata.st_ino,
                  Self.fingerprint(latest.bytes) == expected,
                  Self.fingerprint(current.bytes) == expected else { throw FileEditorError.changedOnDisk }
            guard renameat(parentFD, temporaryName, parentFD, filename) == 0 else { throw Self.systemError() }
        }
    }

    private func safeComponents(_ path: String) throws -> [String] {
        try Self.safeComponents(path, root: root)
    }

    nonisolated private static func safeComponents(_ path: String, root: URL) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !root.pathComponents.contains(where: { $0.lowercased() == ".git" }) else { throw FileEditorError.unsafePath }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }) else {
            throw FileEditorError.unsafePath
        }
        return components
    }

    private func withFile<T>(path: String, _ operation: (Int32, Int32) throws -> T) throws -> T {
        try Self.withFile(root: root, path: path, operation)
    }

    nonisolated private static func withFile<T>(root: URL, path: String, _ operation: (Int32, Int32) throws -> T) throws -> T {
        let components = try Self.safeComponents(path, root: root)
        var directoryFD = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw Self.systemError() }
        defer { Darwin.close(directoryFD) }
        for directory in components.dropLast() {
            let next = openat(directoryFD, directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                if errno == ELOOP || errno == ENOTDIR { throw FileEditorError.symbolicLink }
                throw Self.systemError()
            }
            Darwin.close(directoryFD)
            directoryFD = next
        }
        let fd = openat(directoryFD, components.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw FileEditorError.symbolicLink }
            throw Self.systemError()
        }
        defer { Darwin.close(fd) }
        return try operation(fd, directoryFD)
    }

    nonisolated private static func regularFileStat(fd: Int32) throws -> stat {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw Self.systemError() }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw FileEditorError.notRegularFile }
        return metadata
    }

    nonisolated private static func read(fd: Int32, metadata: stat? = nil) throws -> DiskFile {
        let metadata = try metadata ?? regularFileStat(fd: fd)
        guard metadata.st_size >= 0, metadata.st_size <= Self.maximumBytes else { throw FileEditorError.tooLarge }
        guard lseek(fd, 0, SEEK_SET) >= 0 else { throw Self.systemError() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw Self.systemError()
            }
            if count == 0 { break }
            guard data.count + count <= Self.maximumBytes else { throw FileEditorError.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        return DiskFile(bytes: data, metadata: metadata)
    }

    nonisolated private static func write(_ data: Data, fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Self.systemError()
                }
                guard count > 0 else { throw FileEditorError.io("无法完成文件写入") }
                offset += count
            }
        }
    }

    /// File bytes as the editor holds them (BOM dropped, line endings normalized), the same text the reader renders.
    nonisolated static func readerText(_ data: Data) -> String? { try? decode(data).0 }
    nonisolated static func isMarkdownPath(_ path: String) -> Bool { ["md", "markdown", "mdown"].contains((path as NSString).pathExtension.lowercased()) }
    nonisolated private static func decode(_ data: Data) throws -> (String, Format) {
        let hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let content = hasBOM ? Data(data.dropFirst(3)) : data
        guard !content.contains(0), let text = UTF8Text.decode(content) else { throw FileEditorError.unsupportedText }
        let crlf = text.components(separatedBy: "\r\n").count - 1
        let withoutCRLF = text.replacingOccurrences(of: "\r\n", with: "")
        let lf = withoutCRLF.contains("\n")
        let cr = withoutCRLF.contains("\r")
        let styles = (crlf > 0 ? 1 : 0) + (lf ? 1 : 0) + (cr ? 1 : 0)
        let newline = crlf > 0 ? "\r\n" : (cr ? "\r" : "\n")
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return (normalized, Format(hasBOM: hasBOM, newline: newline, mixedNewlines: styles > 1))
    }

    nonisolated private static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func systemError() -> FileEditorError {
        .io(String(cString: strerror(errno)))
    }
}

extension EditorWorkspace {
    struct Replacement: Sendable {
        let path: String
        let before: Data
        let after: Data
        let permissions: Int
    }

    /// Disk hits include a BOM and CRLF in their UTF-16 offsets. Hits from open tabs use the normalized buffer.
    /// Build every replacement before touching any file, including those not tracked by Git.
    nonisolated static func prepareReplacements(root: URL, result: ProjectSearchResult, selected: Set<String>,
                                               replacement: String) throws -> [Replacement] {
        let hits = result.hits.filter { selected.contains($0.id) }
        guard !hits.isEmpty, hits.count == selected.count, !result.query.isEmpty else { throw FolmiError.invalidSelection }
        guard !replacement.contains("\0") else { throw FileEditorError.unsupportedText }
        let byFile = Dictionary(grouping: hits, by: \.path)
        let limit = ProjectTextSearch.Limits.default.maximumTotalBytes
        guard replacement.utf8.count <= limit / hits.count else { throw FileEditorError.tooLarge }
        var output: [Replacement] = []
        var total = 0
        for path in byFile.keys.sorted() {
            let disk = try withFile(root: root, path: path) { fd, _ in try read(fd: fd) }
            let (normalized, format) = try decode(disk.bytes)
            guard !format.mixedNewlines else { throw FileEditorError.mixedLineEndings }
            let fromEditor = result.openFingerprints[path] != nil
            if let expected = result.openFingerprints[path], fingerprint(disk.bytes) != expected { throw FolmiError.staleSnapshot }
            let source = fromEditor ? normalized : String(decoding: disk.bytes, as: UTF8.self)
            guard Data(SHA256.hash(data: Data(source.utf8))) == result.sourceDigests[path] else { throw FolmiError.staleSnapshot }
            let mutable = NSMutableString(string: source)
            let text = replacement.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let inserted = fromEditor ? text : text.replacingOccurrences(of: "\n", with: format.newline)
            let options: NSString.CompareOptions = result.caseSensitive ? [.literal] : [.literal, .caseInsensitive]
            var upper = mutable.length
            for hit in (byFile[path] ?? []).reversed() {
                guard hit.range.location >= 0, hit.range.length > 0, NSMaxRange(hit.range) <= upper,
                      (fromEditor || !format.hasBOM || hit.range.location > 0),
                      mutable.range(of: result.query, options: options, range: hit.range) == hit.range else {
                    throw FolmiError.staleSnapshot
                }
                mutable.replaceCharacters(in: hit.range, with: inserted)
                guard mutable.length <= maximumBytes else { throw FileEditorError.tooLarge }
                upper = hit.range.location
            }
            var resultText = mutable as String
            if fromEditor {
                resultText = resultText.replacingOccurrences(of: "\n", with: format.newline)
                if format.hasBOM { resultText = "\u{FEFF}" + resultText }
            }
            let after = Data(resultText.utf8)
            guard after.count <= maximumBytes else { throw FileEditorError.tooLarge }
            total += after.count
            guard total <= limit else { throw FolmiError.unsupported("替换结果超过 64 MiB，请分批替换。") }
            if after != disk.bytes {
                output.append(Replacement(path: path, before: disk.bytes, after: after,
                                          permissions: Int(disk.metadata.st_mode & 0o7777)))
            }
        }
        guard !output.isEmpty else { throw FolmiError.unsupported("所选文字与替换内容完全相同。") }
        return output
    }

    func checkReplacementDrafts(_ paths: Set<String>) throws {
        guard singleFilePath == nil else { throw FileEditorError.unsafePath }
        if let dirty = documents.first(where: { paths.contains($0.id) && $0.isDirty }) {
            throw FolmiError.unsupported("「\(dirty.path)」有未保存的内容，请保存后重新搜索，或取消勾选该文件。")
        }
    }

    nonisolated static func applyReplacements(root: URL, files: [Replacement]) throws -> UndoStep {
        var written: [Replacement] = []
        do {
            for file in files {
                try writeSave(root: root, path: file.path, expected: fingerprint(file.before), data: file.after)
                written.append(file)
            }
        } catch {
            // Only roll back our own bytes. Never overwrite a subsequent edit by another process.
            var changed: [String] = []
            for file in written.reversed() {
                do { try writeSave(root: root, path: file.path, expected: fingerprint(file.after), data: file.before) }
                catch { changed.append(file.path) }
            }
            if !changed.isEmpty {
                throw FolmiError.unsupported("替换中断，以下文件又有变化或无法恢复，请检查工作区。\n" + changed.joined(separator: "\n"))
            }
            throw error
        }
        return .worktree(files.map { WorktreeFile(path: $0.path, data: $0.before, permissions: $0.permissions) })
    }
}
