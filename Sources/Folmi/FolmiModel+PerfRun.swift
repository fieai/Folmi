import AppKit
import Foundation
import FolmiCore
import SwiftUI

/// `--perf-run`: drives the window through the switches scripts/perf.sh measures, then quits.
extension FolmiModel {
    /// `--perf-run`: walks through the changed files' diffs, then the largest Markdown files in reading mode (each
    /// twice, so the second visit shows a switch back to an open tab), and quits. Timings go to `--perf-log`.
    func runPerfScript() {
        // Installing each destination invokes this entry point again; only the initial install owns the script.
        guard PerfLog.beginScriptRun() else { return }
        Task { @MainActor in
            // An unattended benchmark may be inactive; App Nap must not coalesce its heartbeat timer.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "Folmi performance measurement")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            // A restored reader must be visible for WebKit's frame callbacks to run during measurement.
            NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(for: .seconds(2))
            PerfLog.launchOver = true
            // Like a person going down the changes list: the list is what is on screen.
            showSideTab(.changes)
            for file in filesInArea.prefix(8) {
                selectFiles([file.id]); try? await Task.sleep(for: .milliseconds(700))
            }
            guard let root = repositoryURL else { NSApp.terminate(nil); return }
            let size = { (path: String) in
                ((try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.size]) as? NSNumber)?.intValue ?? 0
            }
            // Like an agent editing a file in the terminal: the watcher refreshes the status and the window follows.
            if let file = filesInArea.first(where: { $0.path.hasSuffix(".md") }) {
                let url = root.appendingPathComponent(file.path)
                for round in 0..<3 {
                    if let handle = try? FileHandle(forWritingTo: url) {
                        handle.seekToEndOfFile(); handle.write(Data("\n外部改动 \(round)\n".utf8)); try? handle.close()
                    }
                    try? await Task.sleep(for: .milliseconds(1500))
                }
            }
            showSideTab(.files)
            let sizes = Dictionary(browserPaths.filter { $0.lowercased().hasSuffix(".md") }.map { ($0, size($0)) }, uniquingKeysWith: { a, _ in a })
            let markdown = sizes.keys.sorted { sizes[$0]! != sizes[$1]! ? sizes[$0]! > sizes[$1]! : $0 < $1 }.prefix(5)
            editorWorkspace?.markdownReading = true
            for pass in 0..<2 {
                for path in markdown {
                    PerfLog.beginReaderSwitch(path, label: pass == 0 ? "first" : "again")
                    editPath(path); editorWorkspace?.markdownReading = true
                    try? await Task.sleep(for: .milliseconds(900))
                }
            }
            // Through a code file and back: the same reader returns with its existing document.
            if let code = browserPaths.first(where: { !$0.lowercased().hasSuffix(".md") && size($0) > 0 }), let back = markdown.first {
                for _ in 0..<3 {
                    editPath(code); try? await Task.sleep(for: .milliseconds(600))
                    PerfLog.beginReaderSwitch(back, label: "fromCode")
                    editPath(back); try? await Task.sleep(for: .milliseconds(900))
                }
            }
            let measuredProjects = ["perf-large", "perf-huge"].compactMap { name in projects.first { $0.name == name } }
            if !measuredProjects.isEmpty {
                let selection = (area: area, ids: selectedFileIDs, id: selectedFileID)
                let savedContent = content, savedLayout = paneLayout
                let editorColumns = editorWorkspace?.columns
                let markdownReading = editorWorkspace?.markdownReading
                showSideTab(.changes)
                await waitForPerfFrame()
                for project in measuredProjects {
                    let metric = project.name == "perf-huge" ? "switch.hugeProject" : "switch.largeProject"
                    for _ in 0..<3 {
                        PerfLog.beginLargeProjectSwitch(root: URL(fileURLWithPath: project.rootPath), metric: metric)
                        switchProject(project.rootPath)
                        guard await waitForPerfProject(project.rootPath, measured: true) else { break }
                        switchProject(root.path)
                        guard await waitForPerfProject(root.path) else { break }
                        await waitForPerfFrame()
                    }
                }
                if let project = projects.first(where: { $0.name == "perf-ui" }) {
                    PerfLog.measuringUI = true
                    await runUIPerf(project.rootPath)
                    switchProject(root.path)
                    _ = await waitForPerfProject(root.path)
                    await waitForPerfFrame()
                    PerfLog.measuringUI = false
                }
                // Restore exactly where the original script quit. editPath would also replace the diff selection.
                area = selection.area; selectedFileIDs = selection.ids; selectedFileID = selection.id
                content = savedContent; paneLayout = savedLayout
                if let editorColumns { editorWorkspace?.columns = editorColumns }
                if let markdownReading { editorWorkspace?.markdownReading = markdownReading }
            }
            NSApp.terminate(nil)
        }
    }

    private func runUIPerf(_ path: String) async {
        defer {
            PerfLog.historyInput = nil
            PerfLog.cancelUI()
        }
        switchProject(path)
        guard await waitForPerfProject(path), snapshot?.files.count == 300 else {
            PerfLog.note("error", "allChanges fixture")
            return
        }
        showSideTab(.changes)
        showContent(.diff)
        await waitForPerfFrame()
        PerfLog.beginUI("allChanges.open", trackStall: true)
        showContent(.allChanges)
        guard await waitForPerf("allChanges.open", until: { !PerfLog.uiSamplePending }),
              await waitForPerf("allChanges loaded", until: { !allChangesLoading && allChanges.count == 300 }) else { return }
        let refreshPath = "changes/sample-000.txt"
        let url = URL(fileURLWithPath: path).appendingPathComponent(refreshPath)
        for _ in 0..<3 {
            guard let revision = snapshot?.files.first(where: { $0.path == refreshPath })?.revision else {
                PerfLog.note("error", "allChanges fixture revision: \(refreshPath)")
                return
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { PerfLog.note("error", "allChanges edit fixture"); return }
            PerfLog.beginUI("allChanges.refreshFrame", trackStall: true)
            PerfLog.expectUIRefresh(path: refreshPath, revision: revision)
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("refresh\n".utf8))
                try handle.close()
            } catch {
                PerfLog.note("error", "allChanges edit fixture: \(error)")
                return
            }
            refreshInBackground(worktreeOnly: true)
            guard await waitForPerf("allChanges.refreshFrame", until: { !PerfLog.uiSamplePending }) else { return }
        }
        setHistoryScope(.allBranches, reload: false)
        historyRequestedLimit = 2500
        PerfLog.beginUI("history.open")
        showContent(.history)
        guard await waitForPerf("history.open", until: { !PerfLog.uiSamplePending && !historyLoading }),
              history.count == 2400, branchOverview.refs.count >= 80 else {
            PerfLog.note("error", "history fixture")
            return
        }
        for index in 0..<20 {
            PerfLog.beginUI("history.select")
            moveCommitSelection(by: index < 10 ? 1 : -1)
            guard await waitForPerf("history.select", until: { !PerfLog.uiSamplePending }) else { return }
        }
        for count in 1...9 {
            PerfLog.beginUI("history.filter")
            PerfLog.historyInput?(String("Benchmark".prefix(count)))
            guard await waitForPerf("history.filter", until: { !PerfLog.uiSamplePending }) else { return }
        }
        // Let the debounce deliver the final results before opening the editor.
        try? await Task.sleep(for: .milliseconds(200))

        guard let workspace = editorWorkspace, workspace.root.path == path else {
            PerfLog.note("error", "editor fixture workspace: expected \(path), got \(editorWorkspace?.root.path ?? "nil")")
            return
        }
        defer {
            try? workspace.close(id: "large.md", discard: true)
            try? workspace.close(id: "large.swift", discard: true)
        }
        guard openPerfDocument("large.md", in: workspace) else { return }
        focusPane(.editor)
        if paneLayout.maximized != .editor { toggleMaximize(.editor) }
        await waitForPerfFrame()
        showMarkdownSideBySide(column: workspace.columns.activeID)
        guard workspace.columns.columns.contains(where: { $0.selected == "large.md" && workspace.isReading(column: $0.id) }),
              !workspace.markdownReading else {
            PerfLog.note("error", "paired Markdown fixture")
            return
        }
        guard await measurePerfTyping("large.md", label: "markdown", in: workspace, waitForReader: true) else { return }
        try? workspace.close(id: "large.md", discard: true)

        guard openPerfDocument("large.swift", in: workspace) else { return }
        try? await Task.sleep(for: .seconds(1))
        _ = await measurePerfTyping("large.swift", label: "code", in: workspace)
    }

    private func openPerfDocument(_ path: String, in workspace: EditorWorkspace) -> Bool {
        let url = workspace.root.appendingPathComponent(path)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            PerfLog.note("error", "editor fixture file unreadable: \(url.path)")
            return false
        }
        editPath(path)
        guard content == .editor, workspace.selectedDocumentID == path, let document = workspace.selectedDocument,
              document.preview == nil, document.text.utf16.count > 26 else {
            PerfLog.note("error", "editor fixture file not opened: \(url.path), selected=\(workspace.selectedDocumentID ?? "nil")")
            return false
        }
        return true
    }

    private func measurePerfTyping(_ path: String, label: String, in workspace: EditorWorkspace, waitForReader: Bool = false) async -> Bool {
        let column = workspace.columns.activeID
        // An unattended app can have a displayed editor while AppKit has no main window.
        func activeEditor() -> EditorTextView? { PerfLog.editorForTyping(root: workspace.root, column: column, path: path) }
        guard await waitForPerf("editor view: \(path)", until: { activeEditor() != nil }),
              let editor = activeEditor(), let window = editor.window else { return false }
        let mainContent = NSApp.mainWindow?.contentView
        let inMainTree = mainContent.map { editor.isDescendant(of: $0) } ?? false
        PerfLog.note("editor.fixture", "\(path) active=\(NSApp.isActive) mainWindow=\(mainContent != nil) sourceInMainTree=\(inMainTree)")
        window.makeKeyAndOrderFront(nil)
        guard window.makeFirstResponder(editor) else {
            PerfLog.note("error", "editor fixture focus: \(path)")
            return false
        }
        if waitForReader {
            guard let reader = workspace.columns.columns.first(where: { $0.selected == path && workspace.isReading(column: $0.id) }) else {
                PerfLog.note("error", "editor fixture reader column: \(path)")
                return false
            }
            guard await waitForPerf("initial reader DOM: \(path)", until: {
                PerfLog.hasUIReaderApplied(root: workspace.root, column: reader.id, path: path)
            }) else { return false }
        }
        editor.setSelectedRange(NSRange(location: 26, length: 0))
        let initialLength = workspace.selectedDocument?.text.utf16.count ?? 0
        for index in 1...8 {
            let start = ContinuousClock.now
            PerfLog.beginEditing(path)
            editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            await waitForPerfFrame()
            PerfLog.interval("editor.keystroke", since: start, detail: label)
            guard workspace.selectedDocument?.text.utf16.count == initialLength + index else {
                PerfLog.note("error", "editor fixture input did not reach the document: \(path), key=\(index)")
                return false
            }
            guard await waitForPerf("editor update: \(path)", until: { PerfLog.editingSample == nil }) else { return false }
        }
        return true
    }

    private func waitForPerf(_ metric: String, until ready: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                PerfLog.note("error", "Timed out: \(metric)")
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func waitForPerfFrame() async {
        // A loaded project can still have a reader/list layout queued for its first frame.
        // Finish that frame before starting the next project's measurement.
        await withCheckedContinuation { continuation in
            PerfLog.afterFrame { continuation.resume() }
        }
    }

    private func waitForPerfProject(_ path: String, measured: Bool = false) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while busy || repositoryURL?.path != path || (measured && PerfLog.largeProjectSwitchPending) {
            guard ContinuousClock.now < deadline else {
                PerfLog.note("error", "切换项目超时：\(path)")
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
