import AppKit
import FolmiCore
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// The Markdown reading view: the document rendered by `MarkdownHTML` in a WKWebView. Script in the page is ours only
/// (the renderer escapes raw HTML); it reports clicks and selections back, and every change to the file goes through
/// the workspace, the same as the source editor.
struct MarkdownReaderView: NSViewRepresentable {
    let workspace: EditorWorkspace
    let documentID: String
    let text: String
    let presentation: EditorPresentation
    let theme: FolmiTheme
    let navigationRevision: UInt64
    let indexRevision: UInt64
    /// Shown in the editor column and eligible for input.
    var active = true
    /// False while a code file is open: the view stays alive but renders nothing.
    var isMarkdown = true
    /// When the file last changed on disk under the reader (an agent edited it); its changed blocks light up.
    var externalChange: Date?
    /// The editor column showing this reader; only the active column's reader answers ⌘F and reveals.
    var column: UUID?
    var isActiveColumn: Bool { column == nil || column == workspace.columns.activeID }
    var columnID: UUID { column ?? workspace.columns.activeID }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        PerfLog.mark("launch.readerCreated")
        let started = ContinuousClock.now
        let prepared = ReaderWebViewPool.take() ?? ReaderWebViewPool.make()
        PerfLog.interval("reader.webViewAcquire", since: started)
        prepared.files.root = workspace.root
        prepared.messages.target = context.coordinator
        let webView = prepared.webView
        webView.navigationDelegate = context.coordinator
        context.coordinator.attach(webView, loaded: prepared.loaded)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        PerfLog.body("MarkdownReaderView.update")
        let start = ContinuousClock.now
        PerfLog.readerStep("reader.updateAt")
        context.coordinator.update(self)
        PerfLog.spend("MarkdownReaderView.update", since: start)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private struct RenderKey: Equatable {
            let documentID: String
            let text: String
            let style: String
        }
        private struct PendingRender {
            let key: RenderKey
            var line: Int?
            var explicitScroll: Bool
        }

        private weak var webView: WKWebView?
        private var parent: MarkdownReaderView?
        private(set) var loaded = false
        private var renderedKey: RenderKey?
        private var renderedBlocks: [String] = []
        private var startedInitialRender = false
        private var pendingRender: PendingRender?
        private var renderRevision = 0
        private(set) var appliedRenderRevision = 0
        private var recoveringTemplate = false
        private var renderTask: Task<Void, Never>?
        private var marksTask: Task<Void, Never>?
        private var navigationRevision: UInt64 = 0
        private var indexRevision: UInt64 = .max
        private var lineStarts: [Int] = [0]
        private var dismantled = false
        private var readerDroveScroll = false
        private let createdAt = ContinuousClock.now

        func attach(_ webView: WKWebView, loaded: Bool = false) {
            self.webView = webView
            if loaded { templateReady(detail: "prewarmed") }
        }
        func openFind() {
            guard let webView else { return }
            webView.window?.makeFirstResponder(webView)
            js("wb.find()")
        }
        private func js(_ script: String) { webView?.evaluateJavaScript(script, completionHandler: nil) }

        func update(_ view: MarkdownReaderView) {
            let previous = parent
            parent = view
            view.workspace.openReaderFindByColumn[view.columnID] = { [weak self] in self?.openFind() }
            view.workspace.readerScrollToLineByColumn[view.columnID] = { [weak self] line in
                guard let self, !self.dismantled, self.loaded, self.parent?.active == true else { return }
                self.readerDroveScroll = false
                self.scroll(toLine: line, smooth: false)
            }
            updateActive(view)
            // Rendering the hidden reader on every keystroke would defeat the paired reader's debounce.
            if !view.active { navigationRevision = view.navigationRevision }
            guard view.isMarkdown, view.active else { return }
            if !loaded {
                if !startedInitialRender {
                    startedInitialRender = true
                    let path = view.documentID, text = view.text
                    // WebKit must load its template on the main actor. The first document's
                    // HTML can be prepared independently while that load is in flight.
                    Task(priority: .utility) {
                        let started = ContinuousClock.now
                        _ = await ReaderRenderCache.render(path: path, text: text, priority: .utility)
                        PerfLog.interval("reader.prepareBeforeTemplate", since: started, detail: path)
                    }
                }
                return
            }
            let style = MarkdownReaderPage.style(theme: view.theme, presentation: view.presentation)
            let key = RenderKey(documentID: view.documentID, text: view.text, style: style)
            let documentChanged = renderedKey?.documentID != view.documentID
            if documentChanged { readerDroveScroll = false }
            let textChanged = renderedKey?.text != view.text
            let navigation = view.navigationRevision != navigationRevision
                && (view.workspace.navigationColumn == nil || view.workspace.navigationColumn == view.columnID)
            let navigationLine = navigation ? view.workspace.navigationReaderLine : nil
            if pendingRender?.key == key {
                if let navigationLine {
                    pendingRender?.line = navigationLine
                    pendingRender?.explicitScroll = true
                }
            } else if renderedKey != key {
                let flashFrom = !documentChanged && view.externalChange != nil && view.externalChange != flashedChange ? renderedKey?.text : nil
                let debounce = !documentChanged && textChanged
                    && view.workspace.editingColumn(for: view.documentID, beside: view.column) != nil
                let queuedJump = pendingRender.flatMap { $0.key.documentID == key.documentID && $0.explicitScroll ? $0.line : nil }
                let jump = navigationLine ?? queuedJump
                render(key, scrollTo: jump ?? (documentChanged || previous?.active == false ? startLine(view) : nil),
                       documentChanged: documentChanged, flashFrom: flashFrom, debounce: debounce, explicitScroll: jump != nil)
            } else {
                if let request = pendingRender {
                    renderTask?.cancel(); pendingRender = nil
                    if !navigation, request.key.documentID == key.documentID, request.explicitScroll, let line = request.line {
                        scroll(toLine: line, smooth: false)
                    }
                }
                if previous?.active == false, appliedRenderRevision == renderRevision {
                    if PerfLog.measuringUI {
                        PerfLog.uiReaderDidApply(root: view.workspace.root, column: view.columnID, path: key.documentID)
                    } else if let start = PerfLog.readerSwitchStart(for: key.documentID) {
                        reportPaint(for: key, switchStart: start)
                    }
                }
            }
            flashedChange = view.externalChange
            if renderedKey == key, view.indexRevision != indexRevision { loadMarks(view) }
            if view.navigationRevision != navigationRevision {
                navigationRevision = view.navigationRevision
                if pendingRender == nil, !documentChanged, navigation,
                   let state = view.workspace.tabStates[view.documentID] {
                    scroll(toLine: navigationLine ?? line(at: state.selectionLocation), smooth: !view.workspace.navigationRestoresScroll)
                }
            }
        }

        private var active: Bool?

        /// A code tab leaves the backing layers ready for the same reader to come back. In Markdown editing mode
        /// hide the reader from AppKit immediately so there is only one visible native surface for this document.
        private func updateActive(_ view: MarkdownReaderView) {
            guard let webView else { return }
            let hidden = view.isMarkdown && !view.active
            if webView.isHidden != hidden { webView.isHidden = hidden }
            guard active != view.active else { return }
            let first = active == nil
            active = view.active
            if view.active {
                guard !first else { return }
                if loaded, let line = view.workspace.readerTopLineByColumn[view.columnID]?[view.documentID] { scroll(toLine: line, smooth: false) }
                DispatchQueue.main.async { [weak self, weak webView] in
                    if let self, self.parent?.isActiveColumn == true, self.parent?.active == true,
                       let webView, webView.window != nil { webView.window?.makeFirstResponder(webView) }
                }
            } else {
                if pendingRender != nil { renderTask?.cancel(); pendingRender = nil }
                js("window.wb?.hideSelection()")
            }
        }

        /// Where a document opens: the reader's last place, else the editor caret's line.
        private func startLine(_ view: MarkdownReaderView) -> Int {
            if view.active, let line = view.workspace.followingEditorLine(for: view.documentID, column: view.column) { return line }
            if let line = view.workspace.readerTopLineByColumn[view.columnID]?[view.documentID] { return line }
            let location = view.workspace.tabStates[view.documentID]?.selectionLocation ?? 0
            return Self.lineStarts(view.text).lastIndex { $0 <= location } ?? 0
        }

        private var flashedChange: Date?

        /// `flashFrom`: the text before an outside change; blocks that differ from it light up and fade.
        private func render(_ key: RenderKey, scrollTo line: Int?, documentChanged: Bool, flashFrom: String? = nil,
                            debounce: Bool = false, explicitScroll: Bool = false) {
            renderTask?.cancel()
            pendingRender = PendingRender(key: key, line: line, explicitScroll: explicitScroll)
            let (path, text) = (key.documentID, key.text)
            let renderStart = ContinuousClock.now
            // A patch is relative to the DOM revision WebKit has confirmed.
            let previousBlocks = !documentChanged && renderedKey?.text != text && appliedRenderRevision == renderRevision
                ? renderedBlocks : nil
            // A page rendered before (or prefetched) goes to the web view at once. Handing it over from a task put it
            // behind the window's layout pass, about 40 ms on every switch.
            if !debounce, previousBlocks == nil, let cached = ReaderRenderCache.find(path: path, text: text) {
                show(cached, key: key, documentChanged: documentChanged, flashFrom: flashFrom, renderStart: renderStart)
                return
            }
            renderTask = Task { @MainActor [weak self] in
                if debounce {
                    do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
                }
                let rendered = await ReaderRenderCache.render(path: path, text: text, priority: .userInitiated)
                let edits: String?
                if let previousBlocks {
                    edits = await Task.detached(priority: .userInitiated) {
                        ReaderBlockEdit.json(from: previousBlocks, to: rendered.blocks)
                    }.value
                } else { edits = nil }
                guard let self, !Task.isCancelled, !self.dismantled else { return }
                self.show(rendered, key: key, documentChanged: documentChanged, flashFrom: flashFrom,
                          renderStart: renderStart, edits: edits)
            }
        }

        private func show(_ rendered: ReaderRenderCache.Entry, key: RenderKey, documentChanged: Bool, flashFrom: String?,
                          renderStart: ContinuousClock.Instant, edits: String? = nil) {
            guard let request = pendingRender, request.key == key, let parent else { return }
            let line = request.line
            let (path, text) = (rendered.path, rendered.text)
            if renderedKey?.style != key.style { js("wb.style(\(Self.json(key.style)))") }
            renderedKey = key
            renderedBlocks = rendered.blocks
            pendingRender = nil
            renderRevision += 1
            PerfLog.readerStep("reader.renderAt")
            lineStarts = rendered.starts
            // Rendering can finish after more scrolling; restore the editor's current place, not the render's input.
            let following = readerDroveScroll ? nil : parent.workspace.followingEditorLine(for: path, column: parent.column)
            let scroll = (request.explicitScroll ? line : following ?? line).map(String.init) ?? "null"
            let encodedPath = Self.json(path)
            let render: String
            if let edits {
                render = "wb.patch(\(edits), \(scroll), \(encodedPath), \(renderRevision))"
            } else {
                render = "wb.render(\(rendered.encodedHTML), \(scroll), \(documentChanged), \(encodedPath), \(renderRevision))"
            }
            // The selection bar is in the page template; it names the agent the AI tab would use now.
            updateSelectionAgentTitle()
            apply(render, key: key, bytes: rendered.htmlBytes, renderStart: renderStart)
            loadMarks(parent)
            // The outline is published state; this can run inside a view update, so it moves to the next turn.
            let layout = rendered.layout
            renderTask = Task { @MainActor [weak self] in
                if let flashFrom {
                    let ranges = await Task.detached(priority: .utility) {
                        GutterDiff.changes(base: flashFrom, current: text).filter { !$0.new.isEmpty }.map { [$0.new.lowerBound, $0.new.upperBound - 1] }
                    }.value
                    guard let self, !Task.isCancelled, self.parent?.documentID == path else { return }
                    if !ranges.isEmpty, let data = try? JSONSerialization.data(withJSONObject: ranges), let list = String(data: data, encoding: .utf8) {
                        self.js("wb.flash(\(list))")
                    }
                }
                guard let self, !Task.isCancelled, !self.dismantled, let parent = self.parent, parent.documentID == path else { return }
                parent.workspace.outline(for: parent.column).update(documentID: path, layout: layout,
                                                caret: self.offset(ofLine: parent.workspace.readerTopLineByColumn[parent.columnID]?[path] ?? following ?? line ?? 0))
            }
        }

        private func apply(_ script: String, key: RenderKey, bytes: Int, renderStart: ContinuousClock.Instant) {
            let revision = renderRevision
            let path = key.documentID
            let editingStart = PerfLog.editingSample.flatMap { $0.path == path ? $0.start : nil }
            let switchStart = PerfLog.readerSwitchStart(for: path)
            let swiftDone = ContinuousClock.now
            let instrumented = PerfLog.enabled
            if instrumented { PerfLog.interval("reader.swift", since: renderStart, detail: path) }
            if PerfLog.measuringUI { PerfLog.note("reader.fixture", "\(path) submitted revision=\(revision)") }
            let source = instrumented
                ? "(()=>{const t=performance.now();\(script);const a=performance.now()-t;document.body.offsetHeight;return [a, performance.now()-t]})()"
                : "(()=>{\(script);return \(revision)})()"
            webView?.evaluateJavaScript(source) { [weak self] value, error in
                guard let self, !self.dismantled, self.renderRevision == revision else { return }
                if let error {
                    PerfLog.note("reader.applyFailed", "\(path) revision=\(revision) \(error.localizedDescription)")
                    self.recoverTemplate()
                    return
                }
                self.appliedRenderRevision = revision
                self.recoveringTemplate = false
                guard instrumented, let parent = self.parent, parent.active, parent.documentID == path else { return }
                if PerfLog.measuringUI {
                    // JavaScript has installed the DOM and flushed layout. Frame callbacks can wait while occluded.
                    PerfLog.uiReaderDidApply(root: parent.workspace.root, column: parent.columnID, path: path)
                    PerfLog.note("reader.fixture", "\(path) applied revision=\(revision)")
                    if let editingStart { PerfLog.editingFinished("reader.update", path: path, start: editingStart) }
                } else {
                    if let pair = value as? [Double] { PerfLog.note("reader.js", "render \(Int(pair[0]))ms layout \(Int(pair[1]))ms \(bytes)B") }
                    PerfLog.interval("reader.jsRoundtrip", since: swiftDone)
                }
            }
            if instrumented, !PerfLog.measuringUI {
                reportPaint(for: key, switchStart: switchStart, renderStart: renderStart)
            }
        }

        private func reportPaint(for key: RenderKey, switchStart: ContinuousClock.Instant?, renderStart: ContinuousClock.Instant? = nil) {
            let revision = renderRevision
            // A delayed callback belongs to the visible document and the measured switch that requested it.
            webView?.callAsyncJavaScript("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return 0",
                                         arguments: [:], in: nil, in: .page) { [weak self] result in
                guard case .success = result, let self, !self.dismantled, self.appliedRenderRevision == revision, self.renderRevision == revision,
                      self.parent?.active == true, self.parent?.documentID == key.documentID else { return }
                PerfLog.readerPainted(key.documentID, bytes: key.text.utf8.count, switchStart: switchStart, renderStart: renderStart)
            }
        }

        /// Bars beside blocks that differ from the index (or HEAD for a file with nothing staged), like the editor gutter.
        private func loadMarks(_ view: MarkdownReaderView) {
            marksTask?.cancel()
            indexRevision = view.indexRevision
            let revision = renderRevision
            let text = view.text, path = view.documentID
            guard let load = view.workspace.loadIndexBase else { return }
            marksTask = Task { @MainActor [weak self] in
                let base = await load(path)
                guard !Task.isCancelled else { return }
                let changes = if let base {
                    await Task.detached(priority: .utility) { GutterDiff.changes(base: base.text, current: text) }.value
                } else { [LineDiff.Change]() }
                guard let self, !Task.isCancelled, !self.dismantled, self.renderRevision == revision else { return }
                let marks = changes.map { change -> [Any] in
                    let kind = change.old.isEmpty ? "add" : change.new.isEmpty ? "del" : "mod"
                    return [change.new.lowerBound, max(change.new.lowerBound, change.new.upperBound - 1), kind]
                }
                let data = (try? JSONSerialization.data(withJSONObject: marks)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                self.js("wb.marks(\(data))")
            }
        }

        private func scroll(toLine line: Int, smooth: Bool) {
            js("wb.scrollToLine(\(line), \(smooth))")
        }

        private func updateSelectionAgentTitle() {
            if let title = parent?.workspace.agentTitle?() {
                js("wb.selectionAgentTitle(\(Self.json("交给 " + title)))")
            }
        }

        func dismantle() {
            dismantled = true
            renderTask?.cancel(); marksTask?.cancel()
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: "wb")
        }

        // MARK: Page events

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            recoverTemplate()
        }

        private func recoverTemplate() {
            guard !dismantled, let webView else { return }
            renderTask?.cancel()
            marksTask?.cancel()
            pendingRender = nil
            renderedKey = nil
            renderedBlocks = []
            renderRevision += 1
            guard !recoveringTemplate else { return }
            recoveringTemplate = true
            loaded = false
            ReaderWebViewPool.loadTemplate(in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !loaded else { return }
            templateReady()
            if let parent { update(parent) }
        }

        private func templateReady(detail: String = "") {
            loaded = true
            PerfLog.interval("reader.templateLoad", since: createdAt, detail: detail)
            ReaderWebViewPool.refillLater()
        }

        /// The page itself never navigates: links come through `wb` messages, anything else is opened outside.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if !loaded { decisionHandler(.allow); return }
            decisionHandler(.cancel)
            if let url = action.request.url, ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String,
                  let parent, parent.active, !dismantled, let path = body["path"] as? String, path == renderedKey?.documentID,
                  body["revision"] as? Int == renderRevision else { return }
            if type == "copy" {
                // Copy uses the text on screen, even while another document is being prepared.
                if let text = body["text"] as? String {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    parent.workspace.showNotice("代码已复制")
                }
                return
            }
            let workspace = parent.workspace, id = parent.documentID
            guard path == id, pendingRender == nil || type == "top" else { return }
            switch type {
            case "locate":
                if let line = body["line"] as? Int, line >= 0 {
                    workspace.followReaderScroll(from: parent.columnID, documentID: id, line: line, moveCaret: true)
                }
            case "link":
                if let line = body["fromLine"] as? Int { workspace.noteReaderLocation(line, in: id, column: parent.columnID) }
                if let href = body["href"] as? String { workspace.followLink(href, from: id) }
            case "anchor":
                if let from = body["fromLine"] as? Int, let to = body["line"] as? Int {
                    workspace.recordReaderAnchor(in: id, column: parent.columnID, from: from, to: to)
                }
            case "task":
                if let offset = body["offset"] as? Int {
                    do { try workspace.toggleTask(at: offset, in: id) } catch { workspace.errorMessage = error.localizedDescription }
                }
            case "top":
                if let line = body["line"] as? Int {
                    workspace.readerTopLineByColumn[parent.columnID, default: [:]][id] = line
                    workspace.outline(for: parent.column).updateCaret(offset(ofLine: line))
                    if body["userScroll"] as? Bool == true {
                        readerDroveScroll = true
                        workspace.followReaderScroll(from: parent.columnID, documentID: id, line: line)
                    }
                }
            case "selectionToolbar":
                updateSelectionAgentTitle()
            case "edit":
                workspace.columns.activate(parent.columnID)
                guard let first = body["line"] as? Int else { workspace.editMarkdown(at: nil, in: id); return }
                let lines = range(lines: first, through: (body["end"] as? Int) ?? first)
                let exact = (body["text"] as? String).flatMap { Self.sourceRange(of: $0, in: parent.text, lines: lines) }
                workspace.editMarkdown(at: first, in: id, selecting: exact)
            case "send":
                guard let first = body["line"] as? Int, let last = body["end"] as? Int else { return }
                // What the page shows, not the Markdown under it: **粗体** goes as 粗体.
                if let text = body["text"] as? String, let send = workspace.sendTextToTerminal, TerminalSnippet.plain(text) != nil {
                    send(text, first == last ? "\(id):\(first + 1)" : "\(id):\(first + 1)-\(last + 1)")
                    return
                }
                let lines = range(lines: first, through: last)
                workspace.sendSelectionToTerminal?(lines)
            case "comment":
                guard let text = body["text"] as? String, let first = body["line"] as? Int, let last = body["end"] as? Int else { return }
                workspace.commentSelection?(id, first + 1, last + 1, text)
            case "quote":
                guard let text = body["text"] as? String, let first = body["line"] as? Int, let last = body["end"] as? Int else { return }
                let quoted = text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
                let reference = first == last ? "\(id):\(first + 1)" : "\(id):\(first + 1)-\(last + 1)"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(quoted + "\n\n— " + reference, forType: .string)
                workspace.showNotice("已复制为引用（\(reference)）")
            case "ask", "agent":
                guard let text = body["text"] as? String, let first = body["line"] as? Int, let last = body["end"] as? Int else { return }
                workspace.readerSelectionAI?(type == "ask" ? .ask(nil) : .handToAgent, id, first + 1, last + 1, text)
            case "plain", "deai", "translate":
                guard let text = body["text"] as? String, let first = body["line"] as? Int, let last = body["end"] as? Int else { return }
                let mode: AIAssistState.Mode = type == "plain" ? .plain : type == "deai" ? .deAI : .translate
                workspace.assistSelection?(mode, text, first == last ? "\(id):\(first + 1)" : "\(id):\(first + 1)-\(last + 1)")
            default:
                break
            }
        }

        // MARK: Lines

        nonisolated static func lineStarts(_ text: String) -> [Int] {
            var starts = [0]
            var offset = 0
            for unit in text.utf16 {
                offset += 1
                if unit == 10 { starts.append(offset) }
            }
            return starts
        }
        private func offset(ofLine line: Int) -> Int { lineStarts[max(0, min(line, lineStarts.count - 1))] }
        private func line(at offset: Int) -> Int { max(0, (lineStarts.lastIndex { $0 <= offset } ?? 0)) }
        private func range(lines first: Int, through last: Int) -> NSRange {
            let start = offset(ofLine: first)
            let end = last + 1 < lineStarts.count ? lineStarts[last + 1] - 1 : (parent?.text.utf16.count ?? start)
            return NSRange(location: start, length: max(0, end - start))
        }

        /// Where text selected in the rendered page sits in the source. The rendered words have no `**`, backticks or
        /// link syntax, so the match is made on the selection's first and last few characters inside the block's lines,
        /// longest first. Nil when they cannot be found (the caller falls back to the whole lines).
        nonisolated static func sourceRange(of selected: String, in text: String, lines: NSRange) -> NSRange? {
            let source = text as NSString
            guard lines.location >= 0, NSMaxRange(lines) <= source.length else { return nil }
            let segment = source.substring(with: lines) as NSString
            let needle = selected.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !needle.isEmpty else { return nil }
            let whole = segment.range(of: needle)
            if whole.location != NSNotFound { return NSRange(location: lines.location + whole.location, length: whole.length) }
            let characters = Array(needle)
            var start: Int?
            for count in [12, 6, 3, 1] where count <= characters.count {
                let found = segment.range(of: String(characters.prefix(count)))
                if found.location != NSNotFound { start = found.location; break }
            }
            guard let start else { return nil }
            var end: Int?
            for count in [12, 6, 3, 1] where count <= characters.count {
                let found = segment.range(of: String(characters.suffix(count)), options: .backwards,
                                          range: NSRange(location: start, length: segment.length - start))
                if found.location != NSNotFound { end = NSMaxRange(found); break }
            }
            guard let end, end > start else { return nil }
            return NSRange(location: lines.location + start, length: end - start)
        }

        nonisolated static func json(_ string: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [string])) ?? Data("[\"\"]".utf8)
            let array = String(data: data, encoding: .utf8) ?? "[\"\"]"
            return String(array.dropFirst().dropLast())
        }
    }
}

/// Keeps the user content controller from retaining the coordinator (it would otherwise never be released).
final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(_ target: (any WKScriptMessageHandler)?) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// A web view that lets the card's resize handles and the window keep their cursor and drag behaviour.
private final class ReaderWebView: WKWebView {
    override var mouseDownCanMoveWindow: Bool { false }
    /// ⌘F (and the Edit menu's Find) opens the page's own find bar; the editor's text finder does not reach a web view.
    override func performTextFinderAction(_ sender: Any?) { openFind() }
    @objc func performFindPanelAction(_ sender: Any?) { openFind() }
    func openFind() { evaluateJavaScript("wb.find()", completionHandler: nil) }
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performTextFinderAction(_:)) || item.action == #selector(performFindPanelAction(_:)) { return true }
        return super.validateUserInterfaceItem(item)
    }
}

/// Serves images under the project root as `folmi-file://local/<path>`. Nothing outside the root, no dotfiles in
/// `.git`, and only image types, so a document cannot read arbitrary files into the page.
final class ProjectFileSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "folmi-file"
    /// Set when a prewarmed web view is handed to a project; nothing is served before that.
    var root: URL?
    init(root: URL?) { self.root = root }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let root, let data = Self.data(for: url, root: root) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let type = UTType(filenameExtension: url.pathExtension.lowercased())?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    static func data(for url: URL, root: URL) -> Data? {
        let relative = url.path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        guard !relative.isEmpty, relative.allSatisfy({ $0 != ".." && $0 != "." && $0.lowercased() != ".git" }),
              EditorWorkspace.imageExtensions.contains((relative.last! as NSString).pathExtension.lowercased()) else { return nil }
        let file = relative.reduce(root) { $0.appendingPathComponent($1) }.resolvingSymlinksInPath().standardizedFileURL
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard file.path.hasPrefix(base),
              let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= MarkdownImageLimits.maximumBytes else { return nil }
        return try? Data(contentsOf: file)
    }
}

/// The reader page: one static template (styles keyed on CSS variables, the event script), filled by `wb.render`.
enum MarkdownReaderPage {
    /// An image target as a page URL: web images as they are, project images through the scheme handler.
    nonisolated static func imageSource(_ target: String, from documentPath: String) -> String? {
        if target.hasPrefix("https://") || target.hasPrefix("http://") || target.hasPrefix("data:image/") { return target }
        guard case let .file(path, _, _) = MarkdownLinks.resolve(target, from: documentPath) else { return nil }
        let encoded = path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
        return "\(ProjectFileSchemeHandler.scheme)://local/" + encoded.joined(separator: "/")
    }

    /// CSS variables for the theme (both light and dark, the page follows the window) and the reading settings.
    @MainActor static func style(theme: FolmiTheme, presentation: EditorPresentation) -> String {
        let palette = theme.palette
        func vars(dark: Bool) -> String {
            func hex(_ color: NSColor, _ alpha: CGFloat? = nil) -> String {
                let c = ThemePalette.resolved(color, dark: dark)
                let a = alpha ?? c.alphaComponent
                return "rgba(\(Int(c.redComponent * 255)),\(Int(c.greenComponent * 255)),\(Int(c.blueComponent * 255)),\(String(format: "%.3f", a)))"
            }
            return """
            --bg:\(hex(palette.card));--fg:\(hex(palette.foreground));--muted:\(hex(palette.comment));--border:\(hex(palette.border));
            --accent:\(hex(palette.accent));--on-accent:\(hex(palette.onAccent));--link:\(hex(palette.link));--accent-bg:\(hex(palette.accent, 0.14));--code-bg:\(hex(palette.foreground, dark ? 0.06 : 0.045));
            --sel:\(hex(palette.selection));--add-bg:\(hex(palette.added, dark ? 0.14 : 0.10));--del-bg:\(hex(palette.removed, dark ? 0.12 : 0.08));--add:\(hex(palette.added));--mod:\(hex(palette.modified));--del:\(hex(palette.removed));
            --pop:\(dark ? "rgba(48,51,62,.78)" : "rgba(255,255,255,.82)");--edge:\(dark ? "rgba(255,255,255,.10)" : "rgba(255,255,255,.8)");
            --t-keyword:\(hex(palette.keyword));--t-string:\(hex(palette.string));--t-number:\(hex(palette.number));--t-comment:\(hex(palette.comment));
            --t-type:\(hex(palette.type));--t-variable:\(hex(palette.variable));--t-literal:\(hex(palette.number));
            """
        }
        let family: String
        switch presentation.proseFontFamily {
        case "": family = "-apple-system, \"PingFang SC\", \"Helvetica Neue\", sans-serif"
        case "serif": family = "\"New York\", ui-serif, \"Songti SC\", serif"
        default: family = "\"\(presentation.proseFontFamily)\", -apple-system, sans-serif"
        }
        let size = presentation.proseFontSize.isFinite ? min(32, max(10, presentation.proseFontSize)) : 16
        let width = presentation.readingWidth > 0 ? "\(Int(presentation.readingWidth))px" : "none"
        return """
        :root{\(vars(dark: false))--font:\(family);--code-font:"\(presentation.fontFamily)", "SF Mono", Menlo, monospace;--size:\(Int(size))px;--width:\(width);}
        @media (prefers-color-scheme: dark){:root{\(vars(dark: true))}}
        """
    }

    static let template = """
    <!doctype html><html><head><meta charset="utf-8">
    <style id="vars"></style>
    <style>
    *{box-sizing:border-box}
    html,body{margin:0;background:var(--bg);color:var(--fg);font-family:var(--font);font-size:var(--size);line-height:1.75;
      -webkit-font-smoothing:antialiased;-webkit-text-size-adjust:none}
    ::selection{background:var(--sel)}
    #doc{max-width:var(--width);margin:0 auto;padding:28px 44px 120px;overflow-wrap:break-word}
    #doc>:first-child{margin-top:0}
    h1,h2,h3,h4,h5,h6{line-height:1.3;margin:1.6em 0 .55em;font-weight:650;scroll-margin-top:16px}
    h1{font-size:1.9em;letter-spacing:-.01em;margin-top:.4em}
    h2{font-size:1.4em;padding-bottom:.25em;border-bottom:1px solid var(--border)}
    h3{font-size:1.18em}h4{font-size:1.02em}h5,h6{font-size:.92em;color:var(--muted)}
    p{margin:0 0 .85em}
    a{color:var(--link);text-decoration:none;cursor:pointer}a:hover{text-decoration:underline}
    a.wiki{border-bottom:1px dashed currentColor}a.wiki:hover{text-decoration:none}
    strong{font-weight:650}mark{background:rgba(250,199,117,.45);color:inherit;border-radius:3px;padding:0 2px}
    code{font-family:var(--code-font);font-size:.86em;background:var(--code-bg);padding:.12em .38em;border-radius:5px}
    kbd{font-family:var(--code-font);font-size:.8em;border:1px solid var(--border);border-bottom-width:2px;border-radius:5px;padding:.05em .4em}
    .code{position:relative;margin:.4em 0 1.1em;background:var(--code-bg);border:1px solid var(--border);border-radius:10px}
    .code pre{margin:0;padding:14px 16px;overflow:auto;font-family:var(--code-font);font-size:.82em;line-height:1.6}
    .code pre code{background:none;padding:0;font-size:1em}
    .math.display{display:block;margin:.6em 0 1em;overflow-x:auto;overflow-y:hidden;text-align:center}
    .math>code{white-space:pre-wrap}.math.display>code{display:inline-block;text-align:left}
    .math[data-error]>code{color:var(--del)}.math .katex{font-size:1.08em}.math.display .katex-display{margin:0}
    .mermaid{margin:.6em 0 1.1em;text-align:center;overflow-x:auto}
    .mermaid .src{text-align:left;margin:0;padding:14px 16px;background:var(--code-bg);border:1px solid var(--border);border-radius:10px;font-family:var(--code-font);font-size:.82em;line-height:1.6;white-space:pre-wrap}
    .mermaid[data-done] .src{display:none}.mermaid .chart svg{max-width:100%;height:auto}
    .mermaid[data-error]::after{content:attr(data-error);display:block;margin-top:6px;text-align:left;font:12px -apple-system,sans-serif;color:var(--del)}
    .code .tools{position:absolute;top:6px;right:8px;display:flex;gap:4px;align-items:center;font-family:-apple-system,sans-serif;font-size:11px;color:var(--muted);opacity:.0;transition:opacity .12s ease-out}
    .code:hover .tools{opacity:1}.code .tools button{font:inherit;color:inherit;background:var(--pop);border:1px solid var(--border);border-radius:6px;padding:2px 8px;cursor:pointer}
    .tok-keyword{color:var(--t-keyword)}.tok-string{color:var(--t-string)}.tok-number{color:var(--t-number)}.tok-comment{color:var(--t-comment);font-style:italic}
    .tok-type{color:var(--t-type)}.tok-variable{color:var(--t-variable)}.tok-literal{color:var(--t-literal)}
    blockquote{margin:0 0 1em;padding:.1em 1em;border-left:3px solid var(--border);color:var(--muted)}
    .alert{margin:0 0 1em;padding:.5em 1em;border-left:3px solid var(--accent);background:var(--accent-bg);border-radius:0 8px 8px 0}
    .alert-title{font-weight:650;margin:0 0 .2em}.alert.warning,.alert.caution{border-color:var(--mod)}.alert.caution{border-color:var(--del)}
    .alert>:last-child,blockquote>:last-child,li>:last-child{margin-bottom:0}
    ul,ol{margin:0 0 .9em;padding-left:1.6em}li{margin:.15em 0}ul.tight>li>p,ol.tight>li>p{margin:0}
    ul.tasks{list-style:none;padding-left:.2em}ul.tasks ul.tasks{padding-left:1.4em}
    li.task-item{display:grid;grid-template-columns:auto minmax(0,1fr);column-gap:.55em;align-items:start}li.task-item>:not(input){grid-column:2}
    input.task{appearance:none;-webkit-appearance:none;flex:none;width:1.05em;height:1.05em;margin:.38em 0 0;border:1.5px solid var(--muted);border-radius:5px;cursor:pointer;display:grid;place-items:center;transition:background .12s,border-color .12s}
    input.task:checked{background:var(--accent);border-color:var(--accent)}
    input.task:checked::after{content:"";width:.28em;height:.55em;border:solid var(--on-accent);border-width:0 2px 2px 0;transform:translateY(-.06em) rotate(45deg)}
    li.task-item:has(>input:checked)>p,li.task-item:has(>input:checked)>p *{color:var(--muted);text-decoration:line-through}
    input.task.doing{border-color:var(--accent);background:linear-gradient(90deg,var(--accent) 50%,transparent 50%)}
    input.task.dropped:checked{background:transparent;border-color:var(--muted)}input.task.dropped:checked::after{width:.55em;height:0;border-width:0 0 2px 0;border-color:var(--muted);transform:none}
    .task-date{font-size:.8em;color:var(--muted);background:var(--code-bg);border-radius:5px;padding:.05em .4em;white-space:nowrap;text-decoration:none}
    hr{border:0;border-top:1px solid var(--border);margin:1.8em 0}
    .table{overflow-x:auto;margin:.4em 0 1.2em;border:1px solid var(--border);border-radius:10px}
    table{border-collapse:collapse;font-size:.9em;line-height:1.6;min-width:100%;font-variant-numeric:tabular-nums}
    th,td{padding:.6em .95em;border-bottom:1px solid var(--border);text-align:left;vertical-align:top}
    tbody tr:last-child>td{border-bottom:0}
    th{font-weight:650;color:var(--muted);background:var(--code-bg);word-break:keep-all;vertical-align:bottom}
    td{word-break:normal;line-break:strict}
    img{max-width:100%;border-radius:8px}
    .html{margin:0 0 .9em}.html>table,.html>p{margin:.4em 0 1em}.html img[width]{height:auto}
    [align=center]{text-align:center}[align=right]{text-align:right}[align=left]{text-align:left}
    [valign=middle]{vertical-align:middle}[valign=bottom]{vertical-align:bottom}
    img[align=right]{float:right;margin:0 0 .6em 1em}img[align=left]{float:left;margin:0 1em .6em 0}
    details{margin:0 0 .9em}summary{cursor:pointer}
    .missing-image{display:inline-block;padding:.2em .6em;border:1px dashed var(--border);border-radius:6px;color:var(--muted);font-size:.85em}
    .missing-image::before{content:"图片不可用 · "}
    .frontmatter{font-family:var(--code-font);font-size:.78em;color:var(--muted);background:var(--code-bg);border-radius:8px;padding:10px 14px;margin:0 0 1.4em;white-space:pre-wrap}
    [data-mark]{position:relative}
    [data-mark]::before{content:"";position:absolute;left:-18px;top:.25em;bottom:.25em;width:3px;border-radius:2px;background:var(--mod)}
    [data-mark="add"]::before{background:var(--add)}
    body.diff [data-mark="add"],body.diff [data-mark="mod"]{background:var(--add-bg);border-radius:6px;box-shadow:0 0 0 5px var(--add-bg)}
    .diff-old{margin:0 0 .9em;padding:.35em .9em;border-left:3px solid var(--del);border-radius:0 8px 8px 0;background:var(--del-bg);
      color:var(--muted);text-decoration:line-through;text-decoration-color:var(--del)}
    .diff-old>:last-child{margin-bottom:0}.diff-old .code{opacity:.8}
    [data-mark="del"]::before{top:auto;bottom:-.45em;height:0;width:8px;border:5px solid transparent;border-left-color:var(--del);background:none;left:-20px}
    li[data-mark]::before{left:-38px}ul.tasks>li[data-mark]::before{left:-22px}
    mark.find{background:rgba(250,199,117,.45);color:inherit;border-radius:2px;padding:0}
    mark.find.current{background:rgba(239,159,39,.9);color:#1d1e22}
    #find{position:fixed;top:10px;right:14px;z-index:20;display:none;align-items:center;gap:4px;padding:5px 6px 5px 10px;border-radius:10px;background:var(--pop);
      -webkit-backdrop-filter:blur(20px) saturate(1.6);backdrop-filter:blur(20px) saturate(1.6);
      box-shadow:inset 0 1px 0 var(--edge),0 0 0 1px var(--border),0 8px 24px rgba(0,0,0,.22);font:12.5px -apple-system,"PingFang SC",sans-serif}
    #find.on{display:flex}
    #find input{width:190px;font:inherit;color:var(--fg);background:var(--code-bg);border:1px solid var(--border);border-radius:6px;padding:4px 8px;outline:none}
    #find input:focus{border-color:var(--accent)}
    #find .n{min-width:44px;text-align:right;color:var(--muted);font-variant-numeric:tabular-nums}
    #find button{font:inherit;color:var(--fg);background:none;border:0;width:24px;height:24px;border-radius:6px;cursor:pointer}
    #find button:hover{background:var(--code-bg)}
    #pop{position:absolute;z-index:10;display:none;cursor:default;-webkit-user-select:none;user-select:none;gap:2px;padding:4px;border-radius:10px;background:var(--pop);
      max-width:calc(100vw - 16px);box-sizing:border-box;flex-wrap:wrap;
      -webkit-backdrop-filter:blur(20px) saturate(1.6);backdrop-filter:blur(20px) saturate(1.6);
      box-shadow:inset 0 1px 0 var(--edge),0 0 0 1px var(--border),0 8px 24px rgba(0,0,0,.22);font:12.5px -apple-system,"PingFang SC",sans-serif;white-space:nowrap}
    .flash{animation:wbflash 1.5s ease-out}@keyframes wbflash{0%,40%{background:var(--accent-bg)}100%{background:transparent}}
    @media (prefers-reduced-motion:reduce){.flash{animation:none;background:var(--accent-bg)}*{transition:none!important}}
    #pop.on{display:flex}#pop button{font:inherit;color:var(--fg);background:none;border:0;padding:5px 10px;border-radius:7px;cursor:pointer}
    #pop button:hover{background:var(--code-bg)}#pop button.primary{color:var(--accent);background:var(--accent-bg)}
    #pop button:focus-visible{outline:2px solid var(--accent);outline-offset:-2px}
    #pop-actions{position:absolute;right:0;top:calc(100% + 5px);min-width:116px;max-height:min(235px,55vh);overflow:auto;padding:4px;
      border-radius:9px;background:var(--pop);box-shadow:0 0 0 1px var(--border),0 6px 20px rgba(0,0,0,.25)}
    #pop-actions.above{top:auto;bottom:calc(100% + 5px)}
    #pop-actions button{display:block;width:100%;text-align:left}
    </style></head><body><main id="doc"></main>
    <div id="find"><input id="find-q" placeholder="在文档中查找" spellcheck="false"><span class="n" id="find-n"></span>
    <button data-dir="-1" title="上一个（⇧↩）">↑</button><button data-dir="1" title="下一个（↩）">↓</button><button data-dir="0" title="关闭（Esc）">✕</button></div>
    <div id="pop" role="group" aria-label="选区操作">
      <button class="primary" data-act="edit">编辑这里</button><button data-act="agent">交给 agent</button><button data-act="comment">评论</button>
      <button id="pop-more" aria-controls="pop-actions" aria-expanded="false">更多</button>
      <div id="pop-actions" role="group" aria-label="更多选区操作" hidden>
        <button data-act="ask">问</button><button data-act="send">发到终端</button><button data-act="quote">复制为引用</button>
        <button data-act="plain">说人话</button><button data-act="deai">去 AI 腔</button><button data-act="translate">翻译</button>
      </div>
    </div>
    <script>
    (function(){
    const reduceMotion=matchMedia('(prefers-reduced-motion: reduce)');
    const post=(m)=>window.webkit.messageHandlers.wb.postMessage({path:renderedPath,revision:renderRevision,...m});
    const doc=document.getElementById('doc'),pop=document.getElementById('pop');
    const more=document.getElementById('pop-more'),moreActions=document.getElementById('pop-actions');
    let marks=[];
    function blocks(){return doc.querySelectorAll('[data-line]')}
    function topBlock(){
      let best=null;for(const el of blocks()){if(el.closest('#pop'))continue;const r=el.getBoundingClientRect();
        if(r.bottom>8){if(!best||r.top<=8)best=el;if(r.top>8)break}}return best}
    function addCodeTools(root){
      root.querySelectorAll('.code').forEach(c=>{const t=document.createElement('div');t.className='tools';
        if(c.dataset.lang){const s=document.createElement('span');s.textContent=c.dataset.lang;t.appendChild(s)}
        const b=document.createElement('button');b.textContent='复制';b.onclick=(e)=>{e.stopPropagation();post({type:'copy',text:c.querySelector('code').innerText})};
        t.appendChild(b);c.appendChild(t)})}
    // Formulas and diagrams: KaTeX / Mermaid are bundled and loaded only once a document has one, so other documents
    // pay nothing. Ready libraries typeset synchronously (no jump on every keystroke); diagrams are cached by source.
    const ASSET='folmi-asset://local/';let katexReady=null,mermaidReady=null,chartSeq=0;const charts=new Map();
    function load(src){return new Promise((ok,no)=>{const e=document.createElement('script');e.src=ASSET+src;e.onload=ok;e.onerror=no;document.head.appendChild(e)})}
    function typeset(){
      const math=doc.querySelectorAll('.math:not([data-done])');
      if(math.length){if(window.katex)typesetMath(math);
        else{if(!katexReady){const l=document.createElement('link');l.rel='stylesheet';l.href=ASSET+'katex/katex.min.css';document.head.appendChild(l);
          katexReady=load('katex/katex.min.js')}katexReady.then(()=>typesetMath(doc.querySelectorAll('.math:not([data-done])')),()=>{})}}
      const boxes=doc.querySelectorAll('.mermaid:not([data-done])');
      if(boxes.length){if(!mermaidReady)mermaidReady=load('mermaid/mermaid.min.js');
        boxes.forEach(placeCached);mermaidReady.then(()=>drawCharts(),()=>{})}}
    function typesetMath(list){for(const el of list){try{katex.render(el.dataset.tex,el,{displayMode:el.classList.contains('display'),throwOnError:true,output:'htmlAndMathml'});el.removeAttribute('data-error')}
      catch(e){el.dataset.error=String(e.message||e);el.title=el.dataset.error}el.dataset.done='1'}}
    function chartTheme(){const v=getComputedStyle(document.documentElement),g=(n)=>v.getPropertyValue(n).trim();
      return {dark:matchMedia('(prefers-color-scheme: dark)').matches,page:g('--bg'),bg:g('--code-bg'),fg:g('--fg'),line:g('--muted'),accent:g('--accent'),border:g('--border'),font:getComputedStyle(doc).fontFamily}}
    function chartKey(el,t){return JSON.stringify(t)+'\\u0000'+el.querySelector('.src').textContent}
    function placeCached(el){const svg=charts.get(chartKey(el,chartTheme()));if(svg===undefined)return false;
      const box=document.createElement('div');box.className='chart';box.innerHTML=svg;el.appendChild(box);el.dataset.done='1';return true}
    let drawing=false;
    async function drawCharts(){if(drawing)return;drawing=true;
      try{const t=chartTheme();
        mermaid.initialize({startOnLoad:false,securityLevel:'strict',theme:'base',darkMode:t.dark,fontFamily:t.font,
          themeVariables:{darkMode:t.dark,background:'transparent',primaryColor:t.bg,secondaryColor:t.bg,tertiaryColor:t.bg,primaryTextColor:t.fg,
            textColor:t.fg,primaryBorderColor:t.accent,lineColor:t.line,clusterBkg:t.bg,clusterBorder:t.border,noteBkgColor:t.bg,noteTextColor:t.fg,edgeLabelBackground:t.page,labelBackground:t.page,fontFamily:t.font}});
        for(const el of doc.querySelectorAll('.mermaid:not([data-done])')){if(placeCached(el))continue;
          const key=chartKey(el,t);let svg;
          try{svg=(await mermaid.render('wbchart'+(++chartSeq),el.querySelector('.src').textContent)).svg;el.removeAttribute('data-error')}
          catch(e){svg='';el.dataset.error='图表有误：'+String(e.message||e).split('\\n')[0];document.querySelectorAll('[id^="dwbchart"]').forEach(n=>n.remove())}
          charts.set(key,svg);if(charts.size>60)charts.delete(charts.keys().next().value);
          if(el.isConnected&&svg){const box=document.createElement('div');box.className='chart';box.innerHTML=svg;el.appendChild(box);el.dataset.done='1'}}}
      finally{drawing=false}
      if(doc.querySelector('.mermaid:not([data-done]):not([data-error])'))drawCharts()}
    // Light / dark switch: diagrams are drawn again in the other colors.
    matchMedia('(prefers-color-scheme: dark)').addEventListener('change',()=>{doc.querySelectorAll('.mermaid[data-done]').forEach(el=>{el.removeAttribute('data-done');el.querySelector('.chart')?.remove()});typeset()});
    function applyMarks(){
      doc.querySelectorAll('[data-mark]').forEach(e=>e.removeAttribute('data-mark'));
      if(!marks.length)return;
      // Innermost blocks only; a table is marked whole, and a list item's first paragraph marks the item (by its bullet).
      const leaves=[...blocks()].filter(e=>e.matches('.table')||(!e.matches('tr')&&!e.querySelector('[data-line]')));
      for(const [s,e,k] of marks){for(const el of leaves){const a=+el.dataset.line,b=+el.dataset.end;
        if(k==='del'?(a<=s-1&&s-1<=b):(a<=e&&s<=b)){
          const li=el.parentElement&&el.parentElement.matches('li')&&el.parentElement.firstElementChild===el?el.parentElement
            :(el.parentElement&&el.parentElement.matches('li.task-item')&&el===el.parentElement.querySelector(':scope>[data-line]')?el.parentElement:null);
          (li||el).setAttribute('data-mark',k)}}}}
    const bar=document.getElementById('find'),fq=document.getElementById('find-q'),fn=document.getElementById('find-n');
    let hits=[],cur=-1;
    function clearFind(){const parents=new Set();doc.querySelectorAll('mark.find').forEach(m=>{const p=m.parentNode;p.replaceChild(document.createTextNode(m.textContent),m);parents.add(p)});
      parents.forEach(p=>p.normalize());hits=[];cur=-1}
    function runFind(keepIndex){const q=fq.value,old=cur;clearFind();if(!q){fn.textContent='';return}
      const ql=q.toLowerCase(),nodes=[],w=document.createTreeWalker(doc,NodeFilter.SHOW_TEXT,{acceptNode:n=>n.parentElement.closest('.tools,.katex-mathml,.mermaid .src')?2:1});
      while(w.nextNode())nodes.push(w.currentNode);
      for(const n of nodes){const lower=n.nodeValue.toLowerCase(),found=[];let i=lower.indexOf(ql);
        while(i>=0&&hits.length+found.length<2000){found.push(i);i=lower.indexOf(ql,i+ql.length)}
        const marks=[];for(let k=found.length-1;k>=0;k--){const m=n.splitText(found[k]);m.splitText(q.length);
          const mk=document.createElement('mark');mk.className='find';m.parentNode.replaceChild(mk,m);mk.appendChild(m);marks.unshift(mk)}
        hits.push(...marks)}
      if(!hits.length){fn.textContent='无结果';return}
      go(keepIndex&&old>=0?Math.min(old,hits.length-1):firstVisible(),!keepIndex)}
    function firstVisible(){const i=hits.findIndex(h=>h.getBoundingClientRect().top>=0);return i<0?0:i}
    function go(i,scroll){if(!hits.length)return;if(cur>=0&&hits[cur])hits[cur].classList.remove('current');
      cur=(i+hits.length)%hits.length;hits[cur].classList.add('current');fn.textContent=(cur+1)+'/'+hits.length;
      if(scroll!==false)hits[cur].scrollIntoView({block:'center'})}
    function closeFind(){clearFind();bar.classList.remove('on');fn.textContent=''}
    fq.addEventListener('input',()=>runFind(false));
    fq.addEventListener('keydown',(e)=>{if(e.key==='Enter'){e.preventDefault();go(cur+(e.shiftKey?-1:1))}
      else if(e.key==='Escape'){e.preventDefault();closeFind()}});
    bar.addEventListener('click',(e)=>{const b=e.target.closest('button');if(!b)return;const d=+b.dataset.dir;if(d===0)closeFind();else go(cur+d);fq.focus()});
    function renderPage(line,fresh,path,revision,apply){
      if(renderedPath!==path)marks=[];
      renderedPath=path;renderRevision=revision;stopReaderFollow();clearTimeout(scrollTimer);
      const anchor=fresh?null:topBlock(),key=anchor?anchor.dataset.line:null,delta=anchor?anchor.getBoundingClientRect().top:0;
      apply();typeset();applyMarks();hide();if(bar.classList.contains('on')&&fq.value)runFind(true);
      if(line!==null&&line!==undefined){wb.scrollToLine(line,false)}
      else if(key!==null){const el=doc.querySelector('[data-line="'+key+'"]');if(el)window.scrollBy(0,el.getBoundingClientRect().top-delta)}
      else if(fresh){window.scrollTo(0,0)}
    }
    window.wb={
      find(){const sel=window.getSelection().toString().trim();if(sel&&!sel.includes('\\n'))fq.value=sel;
        bar.classList.add('on');hide();fq.focus();fq.select();runFind(false)},
      style(css){stopReaderFollow();document.getElementById('vars').textContent=css},
      hideSelection(){hide()},
      selectionAgentTitle(title){pop.querySelector('[data-act=agent]').textContent=title;if(picked)placeSelection()},
      render(html,line,fresh,path=null,revision=null){
        renderPage(line,fresh,path,revision,()=>{doc.innerHTML=html;addCodeTools(doc)})},
      patch(edits,line,path,revision){
        renderPage(line,false,path,revision,()=>{
          const selection=window.getSelection();
          if(selection&&doc.contains(selection.anchorNode))selection.removeAllRanges();
          doc.querySelectorAll('.flash').forEach(el=>el.classList.remove('flash'));
          const children=Array.from(doc.children);
          for(const [start,removed,html] of edits){
            const after=children[start+removed]||null;
            if(removed){
              const span=document.createRange();span.setStartBefore(children[start]);
              if(after)span.setEndBefore(after);else span.setEnd(doc,doc.childNodes.length);
              span.deleteContents();
            }
            if(html){
              const template=document.createElement('template');template.innerHTML=html;
              addCodeTools(template.content);doc.insertBefore(template.content,after);
            }
          }
        })},
      marks(list){marks=list||[];applyMarks()},
      olds(list){doc.querySelectorAll('.diff-old').forEach(e=>e.remove());document.body.classList.toggle('diff',!!list);if(!list)return;
        const leaves=[...blocks()].filter(e=>e.matches('.table')||(!e.matches('tr')&&!e.querySelector('[data-line]')));
        for(const [line,html] of list){const box=document.createElement('div');box.className='diff-old';box.innerHTML=html;
          box.querySelectorAll('[data-line]').forEach(e=>{e.removeAttribute('data-line');e.removeAttribute('data-end')});
          let at=leaves.find(e=>+e.dataset.line>=line);
          if(at){const li=at.parentElement&&at.parentElement.matches('li')?at.parentElement:null;if(li)at=li;at.parentNode.insertBefore(box,at)}
          else doc.appendChild(box)}},
      flash(ranges){const hit=[];const leaves=[...blocks()].filter(e=>e.matches('.table')||(!e.matches('tr')&&!e.querySelector('[data-line]')));
        for(const el of leaves){const a=+el.dataset.line,b=+(el.dataset.end||el.dataset.line);
        if(ranges.some(r=>r[0]<=b&&r[1]>=a))hit.push(el)}
        clearTimeout(flashTimer);doc.querySelectorAll('.flash').forEach(el=>el.classList.remove('flash'));
        hit.forEach(el=>el.classList.add('flash'));flashTimer=setTimeout(()=>hit.forEach(el=>el.classList.remove('flash')),1600)},
      scrollToLine(line,smooth){stopReaderFollow();let target=null;for(const el of blocks()){if(+el.dataset.line<=line)target=el;else break}
        if(!target){window.scrollTo(0,0);return}
        if(line===0&&+target.dataset.line===0){window.scrollTo(0,0);return}
        target.scrollIntoView({block:'start',behavior:smooth&&!reduceMotion.matches?'smooth':'auto'})}
    };
    let renderedPath=null,renderRevision=null,flashTimer=null,scrollTimer=null,followTimer=null,scrollIntentUntil=0,lastFollowLine=null,draggingScrollbar=false;
    function stopReaderFollow(){scrollIntentUntil=0;lastFollowLine=null;clearTimeout(followTimer);followTimer=null}
    function noteScrollIntent(){scrollIntentUntil=performance.now()+250}
    function postTop(userScroll){
      const t=topBlock();if(!t)return;
      const line=+t.dataset.line;
      if(userScroll&&line===lastFollowLine)return;
      if(userScroll)lastFollowLine=line;
      post({type:'top',path:renderedPath,line,userScroll})}
    // Scroll events also fire during reflow and source-driven alignment. Only input in this pane drives the source.
    window.addEventListener('wheel',(e)=>{if(e.deltaY&&!e.ctrlKey&&!e.metaKey&&!pop.contains(e.target))noteScrollIntent()},{passive:true});
    window.addEventListener('mousedown',(e)=>{
      draggingScrollbar=e.button===0&&e.target===document.documentElement&&e.clientX>=window.innerWidth-12;
    });
    window.addEventListener('mouseup',()=>{draggingScrollbar=false});
    window.addEventListener('blur',()=>{draggingScrollbar=false;stopReaderFollow()});
    window.addEventListener('resize',hide);
    window.addEventListener('scroll',()=>{
      hide();clearTimeout(scrollTimer);scrollTimer=setTimeout(()=>postTop(false),120);
      if(followTimer===null&&(draggingScrollbar||performance.now()<scrollIntentUntil)){
        followTimer=setTimeout(()=>{followTimer=null;postTop(true)},50);
      }
    },{passive:true});
    document.addEventListener('click',(e)=>{
      const box=e.target.closest('input.task');if(box){e.preventDefault();post({type:'task',offset:+box.dataset.offset});return}
      const a=e.target.closest('a[data-href]');if(a){e.preventDefault();const h=a.dataset.href,t=topBlock(),fromLine=t?+t.dataset.line:null;
        if(h.startsWith('#')&&!h.startsWith('#L')){const el=document.getElementById(decodeURIComponent(h.slice(1)).toLowerCase().replace(/ /g,'-'));if(el){const line=+el.dataset.line;if(Number.isFinite(line))post({type:'anchor',line,fromLine});el.scrollIntoView({behavior:reduceMotion.matches?'auto':'smooth'});return}}
        post({type:'link',href:h,fromLine});return}
      if(e.detail!==1||e.metaKey||e.shiftKey||e.altKey||e.ctrlKey||!doc.contains(e.target)||
         e.target.closest('a,button,input,summary')||!window.getSelection()?.isCollapsed)return;
      const line=lineOf(e.target,'line');if(Number.isInteger(line))post({type:'locate',line});
    });
    function lineOf(node,attr){let el=node&&(node.nodeType===1?node:node.parentElement);el=el&&el.closest('[data-line]');return el?+el.dataset[attr]:null}
    function selectionInfo(){const s=window.getSelection();if(!s||s.isCollapsed||!s.rangeCount)return null;
      const r=s.getRangeAt(0);if(!doc.contains(r.commonAncestorContainer))return null;
      let a=lineOf(r.startContainer,'line'),b=lineOf(r.endContainer,'end');if(a===null||b===null)return null;if(b<a)b=a;
      return {text:s.toString(),line:a,end:b,rect:r.getBoundingClientRect()}}
    let picked=null;
    function placeSelection(){
      const r=picked.rect,w=pop.offsetWidth,h=pop.offsetHeight;
      const x=Math.max(8,Math.min(window.innerWidth-w-8,r.left+r.width/2-w/2));
      const y=r.top-h-8>=4?r.top-h-8:r.bottom+8;
      pop.style.left=(x+window.scrollX)+'px';
      pop.style.top=(Math.max(4,Math.min(window.innerHeight-h-4,y))+window.scrollY)+'px';
      if(!moreActions.hidden){
        const r=pop.getBoundingClientRect(),h=moreActions.offsetHeight+5;
        moreActions.classList.toggle('above',r.bottom+h>window.innerHeight-8&&r.top>=h+8);
      }
    }
    function setMore(open){
      moreActions.hidden=!open;more.setAttribute('aria-expanded',String(open));
      if(open)placeSelection();
    }
    function hide(){pop.classList.remove('on');setMore(false);picked=null}
    function showSelection(){
      if(renderedPath===null)return;
      const info=selectionInfo();if(!info||!info.text.trim()){hide();return}
      if(!picked)post({type:'selectionToolbar'});
      picked=info;pop.classList.add('on');placeSelection();
    }
    document.addEventListener('mouseup',(e)=>{if(!pop.contains(e.target))setTimeout(showSelection,0)});
    document.addEventListener('mousedown',(e)=>{if(!e.target.closest('#pop'))hide()});
    pop.addEventListener('mousedown',(e)=>e.preventDefault());
    pop.addEventListener('focusout',(e)=>{if(e.relatedTarget&&!pop.contains(e.relatedTarget))hide()});
    pop.addEventListener('click',(e)=>{
      const b=e.target.closest('button');if(!b||!picked)return;
      if(b===more){
        const open=moreActions.hidden;setMore(open);
        (open?moreActions.querySelector('button'):more).focus({preventScroll:true});return;
      }
      const {line,end,text}=picked,type=b.dataset.act;
      post({type,line,end,text:type==='send'||type==='edit'?text:text.trim()});
      hide();window.getSelection().removeAllRanges();
    });
    const scrollKeys=new Set(['ArrowUp','ArrowDown','PageUp','PageDown','Home','End',' ']);
    document.addEventListener('keydown',(e)=>{
      if(e.key==='Escape'){
        if(!moreActions.hidden){setMore(false);more.focus({preventScroll:true})}else hide();
      }else if(e.key==='Tab'&&!e.shiftKey&&picked&&!pop.contains(e.target)){
        e.preventDefault();pop.querySelector('button').focus({preventScroll:true});
      }else if(scrollKeys.has(e.key)&&!e.target.closest('input,textarea,button,#pop,[contenteditable]')){
        noteScrollIntent();
      }
    });
    document.addEventListener('keyup',(e)=>{
      if(e.shiftKey&&(e.key.startsWith('Arrow')||scrollKeys.has(e.key)&&e.key!==' ')&&!e.target.closest('#pop,#find'))showSelection();
    });
    })();
    </script></body></html>
    """
}

/// One reader web view built and loaded ahead of time, so the first Markdown file opens without the ~0.5 s it takes
/// WebKit to start a page. The view is not tied to a project until `MarkdownReaderView` takes it.
@MainActor
enum ReaderWebViewPool {
    @MainActor struct Prepared {
        let webView: WKWebView
        let files: ProjectFileSchemeHandler
        let messages: WeakMessageHandler
        var loaded: Bool { tracker.loaded }
        fileprivate let tracker: LoadTracker
    }
    private static var spare: Prepared?
    private static var refillScheduled = false
    private static var readerAttached = false

    static func warm() { if spare == nil { spare = make() } }
    static func warmIfUnused() { if !readerAttached { warm() } }
    static func take() -> Prepared? {
        readerAttached = true
        defer { spare = nil }
        return spare
    }
    /// Builds the next spare once the app is idle, for the next project's editor.
    static func refillLater() {
        guard !refillScheduled else { return }
        refillScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { refillScheduled = false; warm() }
    }
    static func make() -> Prepared {
        let configuration = WKWebViewConfiguration()
        let files = ProjectFileSchemeHandler(root: nil)
        configuration.setURLSchemeHandler(files, forURLScheme: ProjectFileSchemeHandler.scheme)
        configuration.setURLSchemeHandler(ReaderAssetSchemeHandler(), forURLScheme: ReaderAssetSchemeHandler.scheme)
        let messages = WeakMessageHandler(nil)
        configuration.userContentController.add(messages, name: "wb")
        configuration.preferences.isTextInteractionEnabled = true
        let webView = ReaderWebView(frame: .zero, configuration: configuration)
        let tracker = LoadTracker()
        webView.navigationDelegate = tracker
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsMagnification = true
        loadTemplate(in: webView)
        return Prepared(webView: webView, files: files, messages: messages, tracker: tracker)
    }

    static func loadTemplate(in webView: WKWebView) {
        webView.loadHTMLString(MarkdownReaderPage.template, baseURL: URL(string: "\(ProjectFileSchemeHandler.scheme)://local/"))
    }

    /// Remembers that the template finished loading before a reader took the view over.
    fileprivate final class LoadTracker: NSObject, WKNavigationDelegate {
        var loaded = false
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }
    }
}

struct ReaderBlockEdit: Equatable {
    let start: Int
    let removed: Int
    let html: String

    static func between(_ before: [String], _ after: [String]) -> [Self] {
        if before.count != after.count {
            let prefix = zip(before, after).prefix { $0.0 == $0.1 }.count
            let suffix = zip(before.dropFirst(prefix).reversed(), after.dropFirst(prefix).reversed()).prefix { $0.0 == $0.1 }.count
            return [Self(start: prefix, removed: before.count - prefix - suffix,
                         html: after[prefix..<(after.count - suffix)].joined())]
        }
        var edits: [Self] = []
        var i = 0
        while i < before.count {
            guard before[i] != after[i] else { i += 1; continue }
            let start = i
            repeat { i += 1 } while i < before.count && before[i] != after[i]
            edits.append(Self(start: start, removed: i - start, html: after[start..<i].joined()))
        }
        return edits
    }

    static func json(from before: [String], to after: [String]) -> String? {
        let edits = between(before, after)
        if edits.count == 1, edits[0].removed == before.count { return nil }
        let payload = edits.map { [$0.start, $0.removed, $0.html] as [Any] }
        return (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// Rendered HTML of recently shown documents, so switching back to one skips the Markdown → HTML pass.
@MainActor
enum ReaderRenderCache {
    struct Entry: Sendable {
        let path: String
        let text: String
        let blocks: [String]
        let encodedHTML: String
        let htmlBytes: Int
        let layout: MarkdownSections
        let starts: [Int]
        var html: String { blocks.joined() }
        var bytes: Int { htmlBytes + encodedHTML.utf8.count + text.utf8.count }
    }
    private static var entries: [String: Entry] = [:]
    private static var order: [String] = []
    private static var bytes = 0
    static func find(path: String, text: String) -> Entry? {
        guard let entry = entries[path], entry.text == text else { return nil }
        order.removeAll { $0 == path }
        order.append(path)
        return entry
    }
    /// Renders off the main thread and keeps the result. A prefetch of the same text already under way is reused.
    static func render(path: String, text: String, priority: TaskPriority) async -> Entry {
        if let cached = find(path: path, text: text) { return cached }
        let key = PendingKey(path: path, text: text)
        if let running = inFlight[key] { return await running.value }
        let task = Task.detached(priority: priority) { () -> Entry in
            var options = MarkdownHTML.Options()
            options.documentPath = path
            options.imageSource = { MarkdownReaderPage.imageSource($0, from: path) }
            let blocks = MarkdownHTML.renderBlocks(text, options: options)
            let html = blocks.joined()
            return Entry(path: path, text: text, blocks: blocks,
                         encodedHTML: MarkdownReaderView.Coordinator.json(html), htmlBytes: html.utf8.count,
                         layout: MarkdownOutline.layout(text), starts: MarkdownReaderView.Coordinator.lineStarts(text))
        }
        inFlight[key] = task
        let entry = await task.value
        inFlight[key] = nil
        store(entry)
        return entry
    }
    private struct PendingKey: Hashable {
        let path: String
        let text: String
    }
    private static var inFlight: [PendingKey: Task<Entry, Never>] = [:]

    /// Renders documents the reader is likely to open next (changed or open Markdown files), quietly, so the first
    /// open is as fast as a return visit. Only the newest few are kept so prefetching never evicts what is on screen.
    static func prefetch(_ documents: [(path: String, text: String)]) {
        for document in documents.prefix(maximumPrefetch) where find(path: document.path, text: document.text) == nil {
            Task { @MainActor in _ = await render(path: document.path, text: document.text, priority: .utility) }
        }
    }
    static let maximumPrefetch = 8

    static func store(_ entry: Entry) {
        if let previous = entries.updateValue(entry, forKey: entry.path) { bytes -= previous.bytes }
        bytes += entry.bytes
        order.removeAll { $0 == entry.path }
        order.append(entry.path)
        // Bounded by size, not count: a few long documents must not pin many megabytes.
        while order.count > 1, bytes > 12 * 1024 * 1024 || order.count > 16 {
            if let removed = entries.removeValue(forKey: order.removeFirst()) { bytes -= removed.bytes }
        }
    }
}
