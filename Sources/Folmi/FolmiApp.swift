import AppKit
import SwiftUI

@MainActor
final class FolmiAppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: FolmiAppDelegate?
    weak var model: FolmiModel?
    var openMainWindow: (() -> Void)?
    var didBootstrap = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.shared = self
        FinderService.shared.install()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let visible = sender.windows.first(where: { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }) {
            visible.makeKeyAndOrderFront(nil)
            sender.activate(ignoringOtherApps: true)
            return false
        }
        showMainWindow()
        return false
    }

    /// Brings the main window to the front: unhides the app, restores a minimized window, or reopens it if closed.
    func showMainWindow() {
        NSApp.unhide(nil)
        if let window = Self.existingMainWindow(in: NSApp.windows) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    static func existingMainWindow(in windows: [NSWindow]) -> NSWindow? {
        windows.first { $0.canBecomeMain && !($0 is NSPanel) && $0.identifier?.rawValue == FolmiApp.mainWindowID }
            ?? windows.first { $0.canBecomeMain && !($0 is NSPanel) && !($0.delegate is StandaloneFileWindow) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        return model.standaloneFiles.prepareToQuit() && model.prepareToQuit() ? .terminateNow : .terminateCancel
    }
}

@main
struct FolmiApp: App {
    static let mainWindowID = "main"
    @NSApplicationDelegateAdaptor(FolmiAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @State private var model = FolmiModel(autoRefresh: true, checkEnvironmentOnStartup: true,
        terminalService: TerminalService(settingsDirectory: RuntimeOptions.workspaceURL.deletingLastPathComponent(),
                                         helper: TerminalService.bundledHelper))

    var body: some Scene {
        Window("Folmi", id: Self.mainWindowID) {
            FolmiView(model: model)
                .frame(minWidth: 1080, minHeight: 680)
                .task {
                    delegate.openMainWindow = { openWindow(id: Self.mainWindowID) }
                    if !delegate.didBootstrap {
                        delegate.didBootstrap = true
                        PerfLog.mark("launch.windowTask")
                        LocalCLI.warm()
                        InboxPanel.shared.register(model: model)
                        delegate.model = model
                        FinderService.shared.attach(model)
                        AINotifier.shared.start(model: model)
                        CommandHoldMonitor.shared.start(model: model)
                        NSApplication.shared.setActivationPolicy(.regular)
                        NSApplication.shared.activate(ignoringOtherApps: true)
                        if !model.startupResumed { await model.checkGitEnvironment() }
                        model.restoreBackgroundTerminals()
                        model.syncTerminalTabs()
                        if let sheet = RuntimeOptions.present, !model.gitStartupState.blocksGit {
                            while model.snapshot == nil || model.busy { try? await Task.sleep(for: .milliseconds(100)) }
                            try? await Task.sleep(for: .seconds(1))
                            model.present(sheet)
                        }
                        // A restored reader takes WebKit on demand. Otherwise, prepare a spare after the first screen.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { ReaderWebViewPool.warmIfUnused() }
                        model.updater.startChecking()
                    }
                    // The menu bar icon follows every project's status; plain `git status`, every two minutes.
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        if !model.gitStartupState.blocksGit { model.board.refresh(projects: model.projects) }
                        try? await Task.sleep(for: .seconds(115))
                    }
                }
                .onChange(of: model.projects.map(\.rootPath)) {
                    if !model.gitStartupState.blocksGit { model.board.refresh(projects: model.projects) }
                }
                // `folmi://` links (MCP show_in_folmi) go to this window, not a new one.
                // Files and folders passed by macOS arrive here as file URLs.
                .onOpenURL(perform: model.handleExternalOpen)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
        .defaultSize(width: 1440, height: 900)
        .commands { FolmiCommands(model: model) }
        MenuBarExtra {
            MenuBarBoard(model: model)
        } label: {
            // The Folmi mark, with the number of projects waiting on you beside it.
            HStack(spacing: 3) {
                if let mark = AppResources.menuBarMark { Image(nsImage: mark) } else { Image(systemName: "checkmark.circle") }
                if model.board.attentionCount > 0 { Text("\(model.board.attentionCount)") }
            }
                .accessibilityLabel(model.board.attentionCount > 0 ? "Folmi：\(model.board.attentionCount) 个项目需要处理" : "Folmi：都收好了")
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu bar commands, in their own type: what they read (busy, the open document, undo labels) re-renders the
/// menus only, not the window's scene every time the editor switches documents.
struct FolmiCommands: Commands {
    let model: FolmiModel
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("检查更新…") { model.updater.showPanel = true; Task { await model.updater.check() } }
                .disabled(!model.updater.enabled)
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { model.showSettings = true }.keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            Button("打开仓库…") { model.openRepository() }.keyboardShortcut("o")
                .disabled(model.busy)
            Button("打开文件…") { model.standaloneFiles.choose(using: model) }
                .keyboardShortcut("o", modifiers: [.command, .option])
            if let command = BundledTerminalCommand.executable {
                Button("安装终端命令…") { BundledTerminalCommand.prompt(for: command) }
            }
            Button("创建演示仓库") { model.loadDemo() }.disabled(model.busy)
            Button("重新读取状态") { model.refresh() }.keyboardShortcut("r").disabled(!model.hasSnapshot || model.busy)
        }
        CommandGroup(after: .undoRedo) {
            Divider()
            Button(model.undoLabel.map { "撤销 Git：\($0.prefix(40))" } ?? "撤销 Git 操作") { model.undoGitOperation() }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(model.undoLabel == nil || model.busy || model.standaloneFiles.active != nil)
            Button(model.redoLabel.map { "重做 Git：\($0.prefix(40))" } ?? "重做 Git 操作") { model.redoGitOperation() }
                .keyboardShortcut("z", modifiers: [.command, .option, .shift])
                .disabled(model.redoLabel == nil || model.busy || model.standaloneFiles.active != nil)
        }
        CommandGroup(after: .saveItem) {
            Button(model.showCommitComposer ? "提交暂存区" : "准备提交…", action: model.handleCommitShortcut)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.hasSnapshot || model.busy || model.standaloneFiles.active != nil)
        }
        CommandMenu("查找") {
            Button("万能搜索…", action: model.openPalette).keyboardShortcut("k")
            Button("问 AI…", action: model.openAsk).keyboardShortcut("l").disabled(!model.hasSnapshot)
            Button("交给 \(model.agentTitle)", action: model.handFocusedToAgent).keyboardShortcut("j").disabled(!model.hasSnapshot)
            Button("打开 \(model.agentTitle) 会话", action: model.focusAgentComposer).keyboardShortcut("j", modifiers: [.command, .shift])
                .disabled(!model.hasSnapshot)
            Button("说人话（终端选中内容）") {
                if let text = model.terminalSelection, !text.isEmpty { model.assist(.plain, text: text, source: "终端选中内容") }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift]).disabled(model.terminalSession == nil)
            Button("翻译选中内容", action: model.translateSelection).keyboardShortcut("t", modifiers: [.command, .control])
            Button("只看 AI 最近一轮的改动", action: { model.showTurn(model.turnChoices.first?.id) }).disabled(!model.hasSnapshot || model.turnChoices.isEmpty)
            Button("待办", action: { model.toggleTasks() }).keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!model.hasSnapshot)
            Button("项目总览", action: { model.showOverview = true }).keyboardShortcut("o", modifiers: [.command, .shift])
            Button("这份文档的演变史", action: { model.showDocHistory = true }).keyboardShortcut("y", modifiers: [.command, .shift])
                .disabled(!model.isMarkdownDocument)
            Button("这个文件的提交历史") { if let path = model.editorChrome?.selected { model.showFileHistory(path) } }
                .disabled(!model.hasSnapshot || model.editorChrome?.selected == nil)
            Button("随手记…（\(model.ideaHotKey.title)）") { InboxPanel.shared.show(model: model) }
            Divider()
            Button("快速打开文件…", action: model.openQuickOpen).keyboardShortcut("p")
                .disabled(!model.hasSnapshot || model.busy)
            Button("项目全文搜索…", action: model.openProjectSearch).keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!model.hasSnapshot || model.busy)
        }
        CommandMenu("面板") {
            ForEach(FolmiPane.allCases, id: \.self) { pane in
                Button("聚焦\(pane.title)") { model.focusPane(pane) }.keyboardShortcut(pane.shortcut)
                    .disabled(!model.hasSnapshot)
            }
            Button("文件树") { model.showSideTab(.files) }.keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!model.hasSnapshot)
            Button("Git 改动") { model.showSideTab(.changes) }.keyboardShortcut("g", modifiers: [.control, .shift])
                .disabled(!model.hasSnapshot)
            Divider()
            Button(model.paneLayout.maximized == nil ? "最大化当前面板" : "还原面板布局") { model.toggleMaximize() }
                .keyboardShortcut(.return, modifiers: [.command, .shift]).disabled(!model.hasSnapshot)
            Button("收起当前面板") { model.closePane() }.keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(!model.hasSnapshot)
            Divider()
            Button("发送审查评论到终端") { model.sendReviewCommentsToTerminal() }
                .keyboardShortcut(.return, modifiers: [.command, .option])
                .disabled(model.sendableReviewComments.isEmpty || model.standaloneFiles.active != nil)
            Button("查看调用关系") { model.showCallsAtCursor() }
                .keyboardShortcut("h", modifiers: [.control, .option]).disabled(!model.hasSnapshot)
            Button("发送编辑器选中的行到终端") { model.sendEditorSelectionToTerminal() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(!model.hasSnapshot || model.content != .editor || model.editorWorkspace?.selectedDocument == nil)
            Divider()
            Button("新建终端标签") { model.newTerminalTab() }
                .keyboardShortcut("`", modifiers: [.control, .shift])
                .disabled(!model.hasSnapshot)
            Divider()
            Button("向右拆分当前面板") { model.splitFocused(toRight: true) }
                .keyboardShortcut("\\", modifiers: .command)
                .disabled(!model.hasSnapshot)
            Button("向左拆分当前面板") { model.splitFocused(toRight: false) }
                .keyboardShortcut("\\", modifiers: [.command, .option])
                .disabled(!model.hasSnapshot)
            Divider()
            Button("快捷键一览（按住 ⌘ 也能看）", action: model.toggleShortcuts).keyboardShortcut("/")
        }
        CommandMenu("终端") {
            Button("全部终端…") { model.showAllTerminals = true }
                .keyboardShortcut("t", modifiers: [.control, .option])
            Divider()
            if let reason = model.terminalServiceNotice {
                Text("后台终端不可用：\(reason)")
            }
            if model.terminalServiceSharesCoalition {
                Text("后台终端和 Folmi 在同一组：在程序坞里选「退出后台运行」会结束终端")
            }
            if model.incompatibleTerminalService != nil {
                Button("重启后台终端服务…", action: model.showIncompatibleTerminalService)
            }
            if model.orphanTerminalCount > 0 {
                Text("\(model.orphanTerminalCount) 个后台终端不属于任何已打开的项目")
                Button("结束这些后台终端…") { model.endBackgroundTerminals(orphansOnly: true) }
            }
            Button("结束所有后台终端…") { model.endBackgroundTerminals(orphansOnly: false) }
        }
        CommandMenu("编辑显示") {
            Button("回到上一个位置") { model.navigateEditor(back: true) }
                .keyboardShortcut("[", modifiers: [.control])
                .disabled(model.standaloneFiles.active != nil || model.busy || model.editorChrome?.canNavigateBack != true)
            Button("前往下一个位置") { model.navigateEditor(back: false) }
                .keyboardShortcut("]", modifiers: [.control])
                .disabled(model.standaloneFiles.active != nil || model.busy || model.editorChrome?.canNavigateForward != true)
            Divider()
            Button("Markdown 阅读 / 编辑") {
                if let file = model.standaloneFiles.active { file.workspace.markdownReading.toggle() }
                else { model.toggleMarkdownPreview() }
            }
                .keyboardShortcut("m", modifiers: [.option, .shift])
                .disabled(!(model.standaloneFiles.active?.isMarkdown ?? (model.isMarkdownDocument && model.content == .editor && !model.busy)))
            Divider()
            ThemeMenuItems(model: model)
            Divider()
            Button("接入 agent…") { model.showHooksSetup = true }.disabled(!model.hasSnapshot)
            Button("记住了什么…") { model.showMemory = true }.disabled(!model.hasSnapshot)
        }
    }
}
