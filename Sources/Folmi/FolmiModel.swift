import AppKit
import Combine
import Foundation
import FolmiCore
import Observation
import SwiftUI

struct ActivityEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let title: String
    let details: String
    let isError: Bool
    let projectPath: String?
}
enum FolmiContent: String, CaseIterable { case diff = "差异", editor = "编辑", allChanges = "全部改动", history = "历史", tasks = "待办", calls = "调用关系" }

@MainActor
@Observable
final class FolmiModel {
    @ObservationIgnored var changeListInput: ChangeListInput?
    @ObservationIgnored private var changeAreas: (staged: [FileChange], working: [FileChange])?
    @ObservationIgnored var changeIndicators: (paths: Set<String>, codes: [String: String])?
    var snapshot: RepositorySnapshot? {
        // The fingerprint covers the index, so open editors reload their gutter base when it moves.
        didSet {
            changeAreas = nil
            changeIndicators = nil
            if snapshot?.fingerprint != oldValue?.fingerprint {
                editorWorkspace?.indexRevision &+= 1
                // A file read started on the old index must not replace the next local comparison.
                if historyLocalArea != nil {
                    commitRequest = UUID()
                    commitDetail = nil
                    commitFileDiff = nil
                }
            }
            if hasSnapshot != (snapshot != nil) { hasSnapshot = snapshot != nil }
            if snapshot?.fingerprint != oldValue?.fingerprint || snapshot?.branch != oldValue?.branch { schedulePublishShared() }
            if snapshot?.head != oldValue?.head || snapshot?.ahead != oldValue?.ahead ||
                snapshot?.upstream != oldValue?.upstream || snapshot?.unpushed != oldValue?.unpushed { refreshInReview() }
            if let snapshot, let path = repositoryURL?.path, RailEntry.canonical(snapshot.root.path) == RailEntry.canonical(path) {
                board.patch(path: path, snapshot: snapshot, inReview: inReviewCount)
            }
        }
    }
    /// Whether a repository is loaded. Views that only need this read it instead of `snapshot`, so a status refresh
    /// (an agent editing files) does not re-render the window root, its toolbar and the status bar.
    private(set) var hasSnapshot = false
    var repositoryURL: URL?
    var selectedFileID: String?
    var selectedFileIDs: Set<String> = []
    /// Lines added / removed per change, keyed like the change list's rows (`area:path`); only 锌莓 asks for them.
    var lineCounts: [String: LineCount] = [:]
    /// The project 从项目列表移除 is waiting to drop once the switch away from it has finished.
    @ObservationIgnored var removeAfterSwitch: String?
    var area: ChangeArea = .working
    var fileDiff: FileDiff?
    var fileDiffs: [FileDiff] = []
    var diffLoading = false
    var selectedLines: [String: Set<Int>] = [:]
    var draftMessage = "" { didSet { scheduleSave() } }
    var amendLast = false { didSet { scheduleSave() } }
    var busy = false { didSet { if !busy { resumeFetchStatusRead() } } }
    var projectReadStatus: String?
    var gitStartupState: GitStartupState = .unchecked
    var gitInstallMessage: String?
    var gitInstallerRunning = false
    @ObservationIgnored var gitCheckRunning = false
    @ObservationIgnored var startupResumed = false
    @ObservationIgnored var pendingFolmiLink: URL?
    var errorMessage: String?
    var missingProjectPath: String?
    /// A folder just picked that is not a Git repository; the alert offers to pick another one.
    var notRepositoryPath: String?
    var showCommitComposer = false { didSet { if !showCommitComposer { commitPreviewOrigin = nil } } }
    var commitPreviewOrigin: CommitPreviewOrigin?
    var activity: [ActivityEntry] = []
    var isDemo = false
    var showDelivery = false { didSet { if !showDelivery { resumeFetchStatusRead() } } }
    var showPull = false
    var showStashes = false
    var stashEntries: [StashEntry] = []
    var stashPlans: [String: StashRestorePlan] = [:]
    @ObservationIgnored var stashRequest = UUID()
    /// The pull sheet's state: what a pull would do (read after a fresh fetch), the chosen way, why it cannot run.
    var pullPlan: GitRepository.PullPlan?
    var pullKind: GitRepository.PullKind = .fastForward
    var pullLoading = false
    var pullProblem: String?
    /// Only advance the success time once the matching tracking state is available to the UI.
    var lastFetch: Date?
    var fetchProblem: String?
    var remoteFetchChanges: [RemoteBranchChange] = []
    @ObservationIgnored var fetchTask: Task<Void, Never>?
    var fetchJobs: [URL: Task<Bool, Never>] = [:]
    var fetching: Bool { repositoryURL.map { fetchJobs[$0] != nil } ?? false }
    /// A pull stopped on a conflict: HEAD before it started, per project, so finishing it is still one ⌘Z.
    @ObservationIgnored var pullStartHeads: [String: PullStart] = [:]
    var showActivity = false
    var deliveryKind: DeliveryKind = .push { didSet { deliveryPlan = nil } }
    var deliveryRemote = "" { didSet { deliveryPlan = nil } }
    var deliveryBranch = "" { didSet { deliveryPlan = nil } }
    /// Branches the chosen remote has (its remote-tracking refs, as of the last fetch), for the branch menu.
    var deliveryRemoteBranches: [String] = []
    var scriptPath = "" { didSet { deliveryPlan = nil } }
    var scriptArguments = "" { didSet { deliveryPlan = nil } }
    var profileName = ""
    var selectedProfileID: UUID?
    var deliveryPlan: DeliveryPlan?
    var githubStatuses: [GitHubTarget: GitHubStatus] = [:]
    var githubRequests: [GitHubTarget: UUID] = [:]
    var githubDraft: GitHubDraft?
    @ObservationIgnored var githubOpenedProjects: Set<URL> = []
    let locateGitHubCLI: GitHubCLI.Locate
    /// When the target branch has moved on: rebase onto its latest before pushing (on by default).
    var deliveryRebaseFirst = true
    /// A delivery stopped on a rebase conflict, per project: once the rebase is finished the sheet opens again.
    @ObservationIgnored var deliveryAfterRebase: Set<String> = []
    /// A 放回 that stopped on conflicts, per project: the stash still on the list, for 撤销放回 and for dropping it
    /// once the conflicts are resolved.
    var conflictedRestores: [String: StashEntry] = [:]
    var projects: [ProjectPreferences] = []
    let standaloneFiles = StandaloneFiles()
    var editorWorkspace: EditorWorkspace?
    /// The selected terminal tab of this project.
    var terminalSession: TerminalSession?
    /// This project's terminal tabs, in order.
    var terminalTabs: [TerminalSession] = []
    var keepTerminalsRunning = true { didSet { scheduleSave() } }
    var terminalServiceNotice: String?
    var terminalServiceSharesCoalition = false
    var incompatibleTerminalService: PTYProtocol.Hello?
    var orphanTerminalCount = 0
    var showAllTerminals = false
    var allTerminalCountOutsideProject: Int?
    var allTerminalsRevision = 0
    @ObservationIgnored var knownBackgroundTerminals: [PTYProtocol.Session] = []
    @ObservationIgnored var terminalJump: AllTerminalRow?
    @ObservationIgnored var restoredBackgroundTerminals = false
    let terminalService: TerminalService?
    /// What runs in this project and how to start it (ProjectServicesView.swift).
    let projectServices = ProjectServicesState()
    var showTerminal = false { didSet { syncTerminalPane(); scheduleSave() } }
    var paneLayout = PaneLayoutState() { didSet { if paneLayout != oldValue { scheduleSave() } } }
    var paneFocusRequest: PaneFocusRequest?
    /// Review notes for every open project; they live for this app session only.
    var reviewComments: [ReviewComment] = [] {
        didSet {
            if reviewComments != oldValue {
                reviewCommentsRevision &+= 1
                scheduleSave(); schedulePublishShared()
            }
        }
    }
    private(set) var reviewCommentsRevision: UInt64 = 0
    @ObservationIgnored var reviewCommentsByFile: (root: URL?, revision: UInt64, value: [String: [ReviewComment]])?
    var reviewCommentReveal: ReviewCommentReveal?
    var diffEditReturn: DiffEditReturn?
    var diffEditReveal: DiffEditReturn?
    @ObservationIgnored var diffEditRequest = UUID()
    /// Debounced write of the state `folmi-hook mcp` reads (AgentBridge.swift).
    /// Rules worth proposing from what the user keeps turning down (Learning.swift).
    var ruleProposals: [RuleProposal] = []
    /// The last rejection, for the review page's 「写原因」 pill.
    var lastReject: RecentReject?
    /// The last ⏎ that went through, for the review page's short 「已收下」 pill.
    var lastAccept: RecentAccept?
    /// Where the review page goes after an undo or redo: the paths it put back, and when.
    var reviewFocusAfterUndo: (paths: [String], date: Date)?
    var showMemory = false
    @ObservationIgnored var sharedPublishTask: Task<Void, Never>?
    @ObservationIgnored var learningRefreshTask: Task<Void, Never>?
    @ObservationIgnored var learningFileTypes: (root: URL, fingerprint: String, hasCallMapFiles: Bool)?
    /// Size and date of each project's comment-replies.jsonl when last read.
    @ObservationIgnored var commentReplyStamps: [String: String?] = [:]
    // Explicit navigation, even to the current 差异 tab, leaves the read-only commit preview.
    var content: FolmiContent = .diff { didSet { if commitPreviewOrigin != nil { commitPreviewOrigin = nil } } }
    /// Open tasks in every project's ideas/ (IdeaTasks.swift); nil until first read.
    var ideaTasks: [ProjectTask]?
    @ObservationIgnored var ideaTasksTask: Task<Void, Never>?
    /// Notes in every project's ideas/, for the calendar on the 待办 page; nil until first read.
    var ideaNotes: [IdeaNote]?
    @ObservationIgnored var pendingProjectOpen: (root: String, open: @MainActor (FolmiModel) -> Void)?
    /// Where ⌘⇧T goes back to from 待办.
    @ObservationIgnored var contentBeforeTasks: FolmiContent = .editor
    /// Every changed file in one page: staged (HEAD → index) first, then unstaged (index → work tree).
    var allChanges: [FileDiff] = [] { didSet { allChangesRevision &+= 1 } }
    private(set) var allChangesRevision: UInt64 = 0
    @ObservationIgnored var allChangesPages = AllChangesPages()
    var allChangesLoading = false
    var allChangesNotice: String?
    /// Line selections on the all-changes page, keyed by `FileDiff.allChangesKey`: a file can be listed as both staged
    /// and unstaged, and their line IDs are unrelated.
    var allChangesSelection: [String: Set<Int>] = [:]
    var reviewFileJump: ReviewFileJump?
    var reviewBrowsingFileKey: String?

    // History page
    var history: [CommitNode] = []
    var historyRowsByID: [String: CommitGraphRow] = [:]
    var historyLaneCount = 1
    var historyFilterFields: [HistoryFilter.Fields] = []
    var historyRevision: UInt64 = 0
    var historyLoading = false
    @ObservationIgnored var historyLayout = CommitGraph.Layout()
    @ObservationIgnored var commitDetails: [String: CommitDetail] = [:]
    @ObservationIgnored var historyAbilities: [String: GitRepository.CommitAbilities] = [:]
    @ObservationIgnored var historyAbilityHead: String?
    @ObservationIgnored var historyAbilityRemotes: [RemoteBranch]?
    var historyRequestedLimit = FolmiModel.historyLimit
    var historyHasMore = false
    var historyScope: GitRepository.HistoryScope = .focus
    var historyComparison: BranchOverview.Comparison?
    /// Branches and tags for the history page's branch list, read with the graph.
    var branchOverview: BranchOverview = .empty { didSet { branchOverviewRevision &+= 1 } }
    private(set) var branchOverviewRevision: UInt64 = 0
    var historySearch: String?
    var historyCodeSearch = false
    var selectedCommitID: String?
    var commitDetail: CommitDetail?
    var selectedCommitFile: String?
    var commitFileDiff: FileDiff?
    /// Set while comparing two commits: the detail then lists base → selected instead of selected against its parent.
    var compareBaseID: String?
    /// With a local destination the graph selection is the starting commit.
    var historyLocalArea: ChangeArea?
    /// What the selected commit allows (reword, revert, cherry-pick).
    var selectedCommitAbilities: GitRepository.CommitAbilities?
    /// A rollback waiting for the user to pick how (keep the changes staged, or put the files back too).
    var rollbackPrompt: GitRepository.RollbackPlan?
    /// Merging another branch into the current one, waiting for the user's go-ahead.
    var mergePrompt: GitRepository.MergePlan?
    /// Folding commits into one, waiting for the message.
    var squashPrompt: GitRepository.SquashPlan?
    /// The history page shows only the commits that changed this file.
    var historyPath: String?
    /// The open repository's working trees (main checkout first) and what each holds, for the rail's notice, the
    /// worktree sheet and the branch menu.
    var worktrees: [WorktreeStatus] = []
    @ObservationIgnored var worktreesRead: Date?
    var showWorktrees = false
    /// 调用关系: the call graph, its center and the page's own state.
    let callMap = CallMapState()
    /// The 远端 sheet: the project's remotes with their addresses, read when it opens and after each change.
    var showRemotes = false
    var remoteList: [GitRemote] = []
    /// A remote waiting for the delete confirmation, with what removing it takes away.
    var remoteRemoval: RemoteRecord?
    @ObservationIgnored var historyRequest = UUID()
    @ObservationIgnored var commitRequest = UUID()
    static let historyLimit = 500
    @ObservationIgnored var allChangesRequest = UUID()
    @ObservationIgnored var allChangesLoad: (repository: GitRepository, fingerprint: String, task: Task<Void, Never>)?
    static let allChangesFileLimit = 300
    var fileSearch = ""
    var browserPaths: [String] = []
    var projectTree: ProjectTreeSnapshot?
    /// Ignored folders of the current tree already read or being read.
    @ObservationIgnored private var treeFolderLoads: Set<String> = []
    var treeLoading = false
    var treeError: String?
    var preferencesStatus = ""
    var showQuickOpen = false
    var showProjectSearch = false
    // A field can commit its text again on focus loss. Keep the preview's search ID unless the literal query changed.
    var projectSearchQuery = "" { didSet { if !projectSearchQuery.utf8.elementsEqual(oldValue.utf8) { scheduleSearch() } } }
    var searchCaseSensitive = false { didSet { scheduleSearch() } }
    var projectSearchResult: ProjectSearchResult?
    var projectSearching = false
    var appearance: FolmiAppearance = .system { didSet { applyEditorPresentation(); scheduleSave() } }
    var theme: FolmiTheme = .standard { didSet { ThemePalette.current = theme.palette; ThemePalette.diffWash = theme.style.diffWash; applyEditorPresentation(); redrawAppKitViews(); scheduleSave() } }
    var glassSurfaces = true { didSet { editors.values.forEach { $0.glassSurfaces = glassSurfaces }; scheduleSave() } }
    var editorLineBlame = true { didSet { editors.values.forEach { $0.showsLineBlame = editorLineBlame }; scheduleSave() } }
    /// Line authors per open file, valid while HEAD stays the commit they were read at.
    @ObservationIgnored var blameCache: [String: FileBlame] = [:]
    var markdownDiffRendered = true { didSet { scheduleSave() } }
    var diffLayout: DiffLayout = .automatic { didSet { scheduleSave() } }
    var foldWhitespace = false { didSet { scheduleSave() } }
    var companionMotion = true { didSet { scheduleSave() } }
    /// Taken by `InboxPanel` at launch and when changed in settings, never here: test models must not grab it.
    var ideaHotKey: IdeaHotKey = .standard { didSet { scheduleSave() } }
    var editorFontSize: Double = 18 { didSet { applyEditorPresentation(); scheduleSave() } }
    /// Markdown live-preview body font ("" system, "serif"), size and reading width (0 = no limit).
    var markdownFontFamily = "" { didSet { applyEditorPresentation(); scheduleSave() } }
    var markdownFontSize: Double = 16 { didSet { applyEditorPresentation(); scheduleSave() } }
    var markdownReadingWidth: Double = 720 { didSet { applyEditorPresentation(); scheduleSave() } }

    // Review flow (MVP-0): undo, review progress, the pre-written commit message.
    /// Seen changed lines of the open project; see `ReviewProgress`.
    var reviewLedger = ReviewLedger() {
        didSet { reviewLedgerRevision &+= 1; unreviewedStagedCache = nil }
    }
    private(set) var reviewLedgerRevision: UInt64 = 0
    /// Labels of the next Git undo / redo of the open project, for menus and the review page.
    var undoLabel: String?
    var redoLabel: String?
    @ObservationIgnored var undoStacks: [String: [UndoEntry]] = [:]
    @ObservationIgnored var redoStacks: [String: [UndoEntry]] = [:]
    var commitSuggestion = CommitSuggestion.idle
    /// The draft text the app filled in itself; a draft the user typed is never replaced.
    @ObservationIgnored var autoDraft: String?
    @ObservationIgnored var suggestionTask: Task<Void, Never>?
    @ObservationIgnored var suggestionKey: String?
    var aiSettings = AISettings() {
        didSet {
            guard aiSettings != oldValue, !restoring, !applyingSavedAISettings else { return }
            do { try AISettingsStore.save(aiSettings) } catch { report(error, title: "AI 设置没有保存") }
        }
    }
    @ObservationIgnored var applyingSavedAISettings = false
    var showAISettings = false
    var showSettings = false
    /// The commit just made, shown briefly as "✓ 3f2a1c9".
    var lastCommit: CommitToast?
    /// Today's review counts and the day streak, for the wrap-up card (DailyStats.swift).
    var dailyStats = DailyStats()
    /// The keyboard cheat sheet: shown while ⌘ is held alone, or pinned with ⌘/.
    var showShortcuts: ShortcutSheetState = .hidden {
        didSet { if showShortcuts != .hidden { completeTour(.shortcuts) } }
    }
    /// 试一试 in demo projects (Tour.swift).
    var tour = TourState()
    /// The 大仓库模式 offer above the cards (LargeRepository.swift).
    var largeRepositoryOffer = false
    var lastSlowStatus: TimeInterval = 0
    @ObservationIgnored var slowStatusCount = 0
    func toggleShortcuts() { showShortcuts = showShortcuts == .pinned ? .hidden : .pinned }
    @ObservationIgnored var savedSnapshotFingerprints: [URL: String] = [:]
    /// Projects whose terminal tabs were all closed: reopening starts one fresh tab.
    @ObservationIgnored var terminalTabsCleared: Set<String> = []
    /// One bounded cache across project switches, with revisions checked on every hit.
    struct DiffCacheKey: Hashable {
        let root: URL
        let area: ChangeArea
        let path: String
    }
    @ObservationIgnored var diffCache: [DiffCacheKey: FileDiff] = [:]
    @ObservationIgnored var prefetchTaskValue: Task<Void, Never>?

    // ⌘K, the Markdown index, tasks.
    var showPalette = false
    var showHooksSetup = false
    // AI activity from Claude Code hooks.
    var aiBatches: [AIBatch] = []
    /// 全部改动 narrowed to one AI turn (its id), or nil for everything.
    var turnFilter: String?
    /// Commits ahead of the upstream that are already up for review on Gerrit (see `refreshInReview`).
    var inReviewCount = 0
    var capsule: AIActivityCapsule?
    @ObservationIgnored var dismissedCapsule: String?
    @ObservationIgnored var aiBatchStore: [String: [AIBatch]] = [:]
    @ObservationIgnored var aiEventOffsets: [String: UInt64] = [:]
    /// How much of each project's hook-errors.log has been shown.
    @ObservationIgnored var hookErrorOffsets: [String: UInt64] = [:]
    /// Shown once when a project opens with changes not looked at yet.
    var openingBanner: String?
    var openingReviewTally: ReviewTally?
    var aiAssist: AIAssistState?
    /// All projects and worktrees, for the menu bar and the overview.
    let board = ProjectBoard()
    let projectIcons: ProjectIcons
    /// New Folmi versions; checking starts from the app's window task, so tests never reach the network.
    let updater = AppUpdater()
    var showOverview = false
    var showDocHistory = false
    /// A note being written on text selected in the Markdown reader.
    var readerCommentDraft: ReaderCommentDraft?
    /// A branch or tag action waiting for a name or a yes.
    var refPrompt: RefPrompt?
    var branchSwitchPrompt: BranchSwitchPlan?
    var discardPrompt: DiscardPrompt?
    /// The right card shows the AI tab instead of the selected terminal.
    var aiTabSelected = false
    /// The AI tab's conversation with Claude or Codex (AgentSession.swift), its draft and attached context.
    var agentSession: AgentSession?
    /// Every conversation open in the AI tab, in tab order; `agentSession` is the one shown.
    var agentSessions: [AgentSession] = []
    /// One adapter process per agent and command, shared by the conversations above (AgentHost.swift).
    @ObservationIgnored var agentHosts: [String: AgentHost] = [:]
    var agentDraft = ""
    var agentContext: [AgentContext] = []
    /// Bumped to move the keyboard into the AI tab's composer, e.g. after ⌘J put a selection there.
    var agentComposerFocus = 0
    /// The 待办 picked on the tasks page, for ⌘J.
    var selectedTask: ProjectTask?
    /// Pre-commit check of what is staged; a blocking finding needs a second ⌘⏎.
    var commitCheck: CommitCheck? { didSet { unreviewedStagedCache = nil } }
    @ObservationIgnored private var unreviewedStagedCache: [String: Int]?
    /// Staged hunks nobody accepted, per file: an agent's or the terminal's `git add`, a merge. Empty until the staged
    /// check of the current snapshot has run.
    var unreviewedStaged: [String: Int] {
        guard let check = commitCheck, check.fingerprint == snapshot?.fingerprint else { return [:] }
        let ledger = reviewLedger
        if let unreviewedStagedCache { return unreviewedStagedCache }
        let counts = check.unreviewed(ledger)
        unreviewedStagedCache = counts
        return counts
    }
    @ObservationIgnored var commitCheckTask: Task<Void, Never>?
    /// Fingerprint of the staged state whose findings the user confirmed; that state commits without asking again.
    var commitCheckOverride: String?
    /// Commit was pressed and waits for the pre-commit check of what is staged.
    var commitCheckWaiting = false
    @ObservationIgnored var assistTask: Task<Void, Never>?
    @ObservationIgnored var paletteItemsCache: [PaletteItem] = []
    /// Files, headings and tasks for ⌘K, built off the main thread whenever the tree or the index changes.
    @ObservationIgnored var paletteStaticItems: [PaletteItem] = []
    @ObservationIgnored var paletteStaticTask: Task<Void, Never>?
    @ObservationIgnored var paletteUsage = PaletteUsage()
    /// Headings and tasks of the open project's Markdown files.
    var markdownIndex: MarkdownIndex? { didSet { taskCountsCache = nil } }
    @ObservationIgnored var taskCountsCache: [String: TaskCount]?
    @ObservationIgnored var markdownIndexRoot: URL?
    @ObservationIgnored var markdownIndexTask: Task<Void, Never>?
    @ObservationIgnored var readerPrefetchTask: Task<Void, Never>?
    @ObservationIgnored var terminalHoverTask: Task<Void, Never>?

    let store: WorkspaceStore
    @ObservationIgnored var preferences = WorkspacePreferences()
    @ObservationIgnored var repository: GitRepository?
    @ObservationIgnored var commandEnvironment: [String: String] = [:]
    @ObservationIgnored var diffRequest = UUID()
    @ObservationIgnored var diffSwitchStart: ContinuousClock.Instant?
    @ObservationIgnored private var treeRequest = UUID()
    @ObservationIgnored var saveTask: Task<Void, Never>?
    @ObservationIgnored var saveDeadline: ContinuousClock.Instant?
    @ObservationIgnored var restoring = true
    @ObservationIgnored var editors: [String: EditorWorkspace] = [:]
    @ObservationIgnored var reviewCaptures: [String: ReviewCapture] = [:]
    @ObservationIgnored var commitGroupings: [String: CommitGrouping] = [:]
    @ObservationIgnored var terminals: [String: [TerminalSession]] = [:]
    @ObservationIgnored var selectedTerminals: [String: UUID] = [:]
    /// Each project's terminal columns (向左拆分 / 向右拆分), holding its session ids.
    var terminalColumns: [String: PaneColumns] = [:]
    /// Whether the editor and terminal cards are wide enough for one more column.
    var splitRoom: [FolmiPane: Bool] = [:]
    @ObservationIgnored var editorObservers: [String: AnyCancellable] = [:]
    @ObservationIgnored var searchTask: Task<Void, Never>?
    @ObservationIgnored var searchWorker: Task<ProjectSearchResult, Error>?
    @ObservationIgnored var searchRevision = UUID()
    let autoRefresh: Bool
    @ObservationIgnored private var watcher: RepositoryWatcher?
    @ObservationIgnored private var activationObserver: AnyCancellable?
    @ObservationIgnored private var backgroundRefreshing = false
    @ObservationIgnored private var backgroundRefreshPending = false
    /// A refresh that was asked for while another ran needs the ref reads too (not only work tree files changed).
    @ObservationIgnored private var pendingFullRefresh = false
    @ObservationIgnored private var fetchStatusWaiter: CheckedContinuation<Bool, Never>?
    /// Number of background refreshes that found a real change and updated the snapshot.
    @ObservationIgnored private(set) var autoRefreshCount = 0

    /// `autoRefresh` watches the open repository and re-checks status when the app becomes active; the app turns it on, tests opt in.
    init(store: WorkspaceStore = WorkspaceStore(url: RuntimeOptions.workspaceURL), autoRefresh: Bool = false,
         checkEnvironmentOnStartup: Bool = false, terminalService: TerminalService? = nil,
         locateGitHubCLI: @escaping GitHubCLI.Locate = { await GitHubExecutable.shared.path() }) {
        self.store = store
        projectIcons = ProjectIcons(workspace: store.url)
        self.terminalService = terminalService
        self.autoRefresh = autoRefresh
        self.locateGitHubCLI = locateGitHubCLI
        if checkEnvironmentOnStartup { gitStartupState = .checking }
        // Caches, AI settings and ⌘K history sit next to the settings file this model uses (a test's own folder).
        AppFiles.directory = store.url.deletingLastPathComponent()
        aiSettings = AISettingsStore.load()
        paletteUsage = PaletteUsage.load()
        dailyStats = DailyStats.load()
        tour = TourState.load()
        if autoRefresh {
            let helper = HooksInstaller.installedHelper
            Task.detached(priority: .utility) {
                do { try HooksInstaller.refreshInstalledHelper(destination: helper) }
                catch { AppLog.failure("更新 Claude 钩子程序失败", error) }
            }
        }
        do {
            preferences = try store.load()
            if !FileManager.default.fileExists(atPath: store.url.path) {
                preferences.editorFontSize = 18
                preferences.appearance = .dark
            }
            editorFontSize = preferences.editorFontSize
            markdownFontFamily = preferences.markdownFontFamily
            markdownFontSize = preferences.markdownFontSize
            markdownReadingWidth = preferences.markdownReadingWidth
            appearance = preferences.appearance
            theme = preferences.theme
            ThemePalette.current = theme.palette
            ThemePalette.diffWash = theme.style.diffWash
            glassSurfaces = preferences.glassSurfaces
            editorLineBlame = preferences.editorLineBlame
            markdownDiffRendered = preferences.markdownDiffRendered
            diffLayout = preferences.diffLayout ?? (preferences.unifiedDiff ? .unified : .automatic)
            foldWhitespace = preferences.foldWhitespace
            companionMotion = preferences.companionMotion
            ideaHotKey = preferences.ideaHotKey
            projects = preferences.projects
            reviewComments = projects.flatMap(\.reviewComments)
            paneLayout = preferences.paneLayout
            showTerminal = preferences.showTerminal
            keepTerminalsRunning = preferences.keepTerminalsRunning
            syncTerminalPane()
            preferencesStatus = "配置已载入"
        } catch {
            errorMessage = error.localizedDescription
            PerfLog.note("error", "配置读取失败: \(error.localizedDescription)")
            preferencesStatus = "配置读取失败，原文件保留"
        }
        restoring = false
        observeAgentAttention()
        PerfLog.mark("launch.modelInit")
        if autoRefresh {
            activationObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in self?.refreshInBackground() }
        }
    }
    var repositoryTitle: String {
        projects.first { $0.rootPath == repositoryURL?.path }?.name ?? repositoryURL?.lastPathComponent ?? "Folmi"
    }
    var filesInArea: [FileChange] { files(in: area) }
    func files(in group: ChangeArea) -> [FileChange] {
        guard let snapshot else { return [] }
        if let input = changeListInput, input.root == snapshot.root, input.fingerprint == snapshot.fingerprint {
            return group == .working ? input.working.files : input.staged.files
        }
        if let changeAreas { return group == .working ? changeAreas.working : changeAreas.staged }
        let areas = (staged: snapshot.files.filter(\.hasStaged), working: snapshot.files.filter(\.hasWorking))
        changeAreas = areas
        return group == .working ? areas.working : areas.staged
    }
    var visibleFiles: [FileChange] { visibleFiles(in: area) }
    func visibleFiles(in group: ChangeArea) -> [FileChange] {
        let files = files(in: group)
        return fileSearch.isEmpty ? files : files.filter { $0.path.localizedCaseInsensitiveContains(fileSearch) }
    }
    var visibleBrowserPaths: [String] { browserPaths.filter { fileSearch.isEmpty || $0.localizedCaseInsensitiveContains(fileSearch) } }
    var selectedFile: FileChange? { filesInArea.first { $0.id == selectedFileID } }
    var profiles: [DeliveryProfile] { projects.first { $0.rootPath == repositoryURL?.path }?.deliveryProfiles ?? [] }
    var currentActivity: [ActivityEntry] { activity.filter { $0.projectPath == repositoryURL?.path } }
    var canCommit: Bool {
        !busy && !commitCheckWaiting && !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && snapshot != nil &&
        !(snapshot?.files.contains(where: \.isConflict) ?? true) &&
        ((snapshot?.files.contains(where: \.hasStaged) ?? false) || (amendLast && snapshot?.head != nil))
    }
    /// Something is being prepared for a commit (staged files, a message, or an amend), so the commit box offers
    /// committing rather than pushing.
    var isComposingCommit: Bool {
        amendLast || (snapshot?.files.contains(where: \.hasStaged) ?? false) || !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var canDeliver: Bool { !busy && deliveryPlan?.formSignature == formSignature && deliveryPlan?.root == repositoryURL }
    /// Where the planned delivery goes, read before the command itself: one label and value per row.
    var deliverySummary: [(label: String, value: String)] {
        guard let plan = deliveryPlan else { return [] }
        var rows = [("项目", repositoryTitle), ("提交", plan.head), ("推到", plan.endpoint ?? "本地脚本")]
        if plan.kind != .script { rows.append(("分支", (plan.kind == .gerrit ? "refs/for/" : "refs/heads/") + deliveryBranch)) }
        if let base = plan.base {
            rows.append(("远端", plan.behind == 0
                ? "\(base.name) 是 \(base.commit.prefix(7))，你的提交已经在它之上"
                : "\(base.name) 有 \(plan.behind) 个新提交你这里没有（最新 \(base.commit.prefix(7))）"))
        } else if let problem = plan.baseProblem {
            rows.append(("远端", problem))
        }
        rows.append(("目录", plan.root.path))
        return rows
    }
    /// The exact command of the plan; empty before 预览命令.
    var deliveryCommandsText: String {
        guard let plan = deliveryPlan else { return "" }
        guard plan.rebaseNeeded, deliveryRebaseFirst, let base = plan.base else { return plan.command.display }
        let push = DeliveryCommand(executable: plan.command.executable, arguments: plan.command.arguments.map { $0 == "\(plan.head):\(plan.target)" ? "<变基后的提交>:\(plan.target)" : $0 })
        return "'/usr/bin/git' 'rebase' '\(base.commit)'\n" + push.display
    }
    var formSignature: String { [deliveryKind.rawValue, deliveryRemote, deliveryBranch, scriptPath, scriptArguments].joined(separator: "\0") }
    var colorScheme: ColorScheme? { appearance == .system ? nil : (appearance == .dark ? .dark : .light) }
    var editorWrapLines: Bool {
        get { editorWorkspace?.presentation.wrapLines ?? preferences.editorWrapLines }
        set {
            preferences.editorWrapLines = newValue
            applyEditorPresentation()
            scheduleSave()
        }
    }
    var editorPresentation: EditorPresentation {
        EditorPresentation(fontFamily: preferences.editorFontFamily, fontSize: editorFontSize,
                           lineHeight: max(editorFontSize, preferences.editorLineHeight), tabSize: preferences.editorTabSize,
                           wrapLines: preferences.editorWrapLines, appearance: appearance, theme: theme,
                           proseFontFamily: markdownFontFamily, proseFontSize: markdownFontSize, readingWidth: markdownReadingWidth)
    }
    /// What the rest of the window shows from the current editor (tabs, dirty dots, selection, outline). The editor is
    /// an ObservableObject the window does not observe, so views read this instead; it only changes when the chrome
    /// does, so text, caret and scroll changes stay inside the editor card.
    private(set) var editorChrome: EditorWorkspace.ChromeSignature?
    private func syncEditorChrome() {
        let signature = editorWorkspace?.chromeSignature
        if editorChrome != signature { editorChrome = signature }
    }
    var isMarkdownDocument: Bool {
        _ = editorChrome // tracking only: the live editor value below is never a run-loop turn behind
        return ["md", "markdown", "mdown"].contains((editorWorkspace?.selectedDocumentID as NSString?)?.pathExtension.lowercased() ?? "")
    }
    /// AppKit views that draw with `ThemePalette.current` (diff canvas, gutter) repaint when the theme changes.
    private func redrawAppKitViews() {
        func mark(_ view: NSView) { view.needsDisplay = true; view.subviews.forEach(mark) }
        NSApp?.windows.forEach { if let view = $0.contentView { mark(view) } }
    }
    private func applyEditorPresentation() {
        let presentation = editorPresentation
        for editor in editors.values where editor.presentation != presentation { editor.presentation = presentation }
    }
    func changeFontSize(_ delta: Double) { editorFontSize = min(40, max(8, editorFontSize + delta)) }
    func toggleMarkdownPreview() {
        guard !busy, isMarkdownDocument else { return }
        editorWorkspace?.markdownReading.toggle()
    }

    func restoreStartup(snapshotRead: SnapshotCache.Read? = nil) {
        guard snapshot == nil, !busy, let path = preferences.selectedProjectPath,
              let project = projects.first(where: { $0.rootPath == path }) else { return }
        // Local-only restores still wait until the user opens the terminal panel.
        if !project.isDemo && (terminalService == nil || !keepTerminalsRunning) { showTerminal = false }
        switchProject(path, snapshotRead: snapshotRead)
    }
    func openRepository() {
        guard !busy, !gitStartupState.blocksGit else { return }
        let panel = NSOpenPanel()
        panel.title = "添加项目"; panel.prompt = "添加"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }
    func loadDemo() {
        guard !busy, !gitStartupState.blocksGit else { return }
        do { try savePreferencesNow() } catch { report(error, title: "保存配置失败"); return }
        busy = true
        projectReadStatus = "正在创建演示项目…"
        Task {
            do {
                let demo = try await DemoRepository.create(includeNavigationSamples: true, remoteUpdates: true)
                try await installRepository(demo.root, environment: demo.environment, demo: true)
                record("演示项目已创建", "\(demo.root.path)\n远程 demo 是本地临时裸仓库；终端也使用隔离环境。")
                try savePreferencesNow()
            } catch { report(error, title: "创建演示项目失败") }
            projectReadStatus = nil
            busy = false
        }
    }
    func open(_ url: URL, environment: [String: String] = [:], demo: Bool = false,
              snapshotRead: SnapshotCache.Read? = nil, boardDestination: BoardDestination? = nil, afterOpen: (() -> Void)? = nil) {
        guard !busy, !gitStartupState.blocksGit else { return }
        guard projectPathIsAvailable(url) else { return }
        PerfLog.mark("launch.openCalled")
        busy = true
        projectReadStatus = "正在打开项目…"
        prefetchTaskValue?.cancel()
        let path = url.standardizedFileURL.path
        // Startup already began decoding beside the Git check. Ordinary switches start here.
        let read = snapshotRead.flatMap { $0.root == path ? $0 : nil }
            ?? SnapshotCache.Read(root: path, appDirectory: store.url.deletingLastPathComponent())
        Task {
            PerfLog.mark("launch.taskStarted")
            let saveStart = ContinuousClock.now
            do { try await savePreferencesForProjectSwitch() }
            catch {
                report(error, title: "保存配置失败")
                projectReadStatus = nil
                busy = false
                return
            }
            PerfLog.interval("project.saveBeforeOpen", since: saveStart)
            let readStart = ContinuousClock.now
            let cached = await read.task.value
            PerfLog.interval("project.cacheWait", since: readStart)
            PerfLog.mark(cached == nil ? "launch.cacheMiss" : "launch.cacheHit")
            var installed = false
            do {
                try await installRepository(url, environment: environment, demo: demo, cached: cached, afterOpen: afterOpen)
                installed = true
                try await savePreferencesForProjectSwitch()
                finishPendingRemoval()
            } catch let error where FolmiModel.isNotRepository(error) { reportNotRepository(url) }
            catch { report(error, title: "打开项目失败") }
            projectReadStatus = nil
            busy = false
            openPendingTaskLine()
            // The saved status is replaced right away; a project that can no longer be read says so.
            if installed {
                if let boardDestination { revealBoardDestination(boardDestination) }
                if cached != nil { refreshInBackground(reportingErrors: true) }
                else { Task(priority: .utility) { await loadWorktrees() } }
            }
        }
    }
    func switchProject(_ path: String, snapshotRead: SnapshotCache.Read? = nil, afterOpen: (() -> Void)? = nil) {
        guard !busy, !gitStartupState.blocksGit, path != repositoryURL?.path, let project = projects.first(where: { $0.rootPath == path }) else { return }
        lastReject = nil; lastAccept = nil; reviewFocusAfterUndo = nil
        open(URL(fileURLWithPath: path), environment: project.environment, demo: project.isDemo, snapshotRead: snapshotRead, afterOpen: afterOpen)
    }
    private func installRepository(_ url: URL, environment: [String: String], demo: Bool, cached: RepositorySnapshot? = nil,
                                   afterOpen: (() -> Void)? = nil) async throws {
        // Set at creation: an `await` on the new actor here would hand the main thread to queued work (WebKit's
        // warm-up) before the first diff, ~150 ms at launch.
        let key = SnapshotCache.key(url.path)
        let large = projects.first { SnapshotCache.key($0.rootPath) == key }.flatMap { savedProject($0.rootPath) }?.largeRepository ?? false
        let candidate = GitRepository(url: url, environment: environment, largeRepository: large)
        let loadStart = ContinuousClock.now
        let state: RepositorySnapshot
        if let cached { state = cached } else { state = try await candidate.load() }
        PerfLog.interval("project.status", since: loadStart, detail: cached == nil ? "live" : "cached")
        let prepareStart = ContinuousClock.now
        changeListInput = state.files.count > ChangeListRow.automaticGroupingThreshold
            ? await ChangeListInput.prepare(state) : nil
        PerfLog.interval("project.prepareList", since: prepareStart, detail: String(state.files.count))
        let installStart = ContinuousClock.now
        PerfLog.note("project.snapshot", String(state.files.count))
        PerfLog.mark("launch.repoLoaded")
        restoring = true
        defer { restoring = false }
        cancelProjectSearch()
        projectSearchQuery = ""
        projectSearchResult = nil
        fetchStatusWaiter?.resume(returning: false); fetchStatusWaiter = nil
        lastFetch = nil; fetchProblem = nil; remoteFetchChanges = []
        showPull = false; pullPlan = nil; pullLoading = false; pullProblem = nil
        repository = candidate; commandEnvironment = environment; repositoryURL = state.root; snapshot = state; isDemo = demo
        if !projects.contains(where: { $0.rootPath == state.root.path }) {
            let name = demo ? "演示项目 \(projects.filter(\.isDemo).count + 1)" : state.root.lastPathComponent
            var project = ProjectPreferences(rootPath: state.root.path, name: name, isDemo: demo, environment: demo ? environment : [:])
            if demo {
                let profile = DeliveryProfile(name: "演示本地推送", kind: .push, remote: "demo", branch: "main")
                project.deliveryProfiles = [profile]; project.selectedProfileID = profile.id
            }
            projects.append(project)
        }
        let settings = savedProject(state.root.path)!
        largeRepositoryOffer = false; slowStatusCount = 0
        area = ChangeArea(rawValue: settings.lastArea) ?? .working
        prefetchTaskValue?.cancel()
        diffRequest = UUID(); diffLoading = false
        selectedFileID = nil; selectedFileIDs = []; fileDiff = nil; fileDiffs = []; selectedLines = [:]; fileSearch = ""
        reviewCommentReveal = nil
        diffEditReturn = nil; diffEditReveal = nil; diffEditRequest = UUID()
        draftMessage = settings.draftMessage; amendLast = settings.amendLast
        if let profile = settings.deliveryProfiles.first(where: { $0.id == settings.selectedProfileID }) { applyProfile(profile) }
        else {
            selectedProfileID = nil; profileName = ""; deliveryKind = Self.startingDeliveryKind(settings, root: state.root)
            deliveryRemote = upstreamTarget?.remote ?? (state.remotes.contains("origin") ? "origin" : (state.remotes.first ?? ""))
            deliveryBranch = ""; scriptPath = ""; scriptArguments = ""
        }
        deliveryPlan = nil
        if editors[state.root.path] == nil {
            let editor = EditorWorkspace(root: state.root, markdownReading: preferences.markdownReading)
            editor.presentation = editorPresentation
            editor.glassSurfaces = glassSurfaces
            editor.showsLineBlame = editorLineBlame
            editor.showsOutline = preferences.markdownOutline
            editor.outlineWidth = preferences.markdownOutlineWidth
            editor.restoreSession(tabs: settings.editorTabs, selectedPath: settings.selectedEditorPath, columns: settings.editorColumns)
            editors[state.root.path] = editor
            // Only what the rest of the window shows from the editor is forwarded; text, caret and scroll changes stay
            // inside the editor card instead of re-rendering the diff, file tree and terminal on every keystroke.
            editorObservers[state.root.path] = editor.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self, weak editor] _ in
                    guard let self, let editor else { return }
                    if editor === self.editorWorkspace { self.syncEditorChrome() }
                    self.scheduleSave()
                }
            editor.onSessionChange = { [weak self] in self?.scheduleSave() }
            editor.sendSelectionToTerminal = { [weak self] range in self?.sendEditorSelectionToTerminal(selection: range) }
            editor.sendTextToTerminal = { [weak self] text, reference in self?.sendTextToTerminal(text, reference: reference) }
            editor.assistSelection = { [weak self] mode, text, source in self?.assist(mode, text: text, source: source) }
            editor.selectionAI = { [weak self] action, path, text, range in self?.editorSelectionAI(action, path: path, text: text, range: range) }
            editor.agentTitle = { [weak self] in self?.agentTitle ?? "agent" }
            editor.readerSelectionAI = { [weak self] action, path, first, last, text in
                self?.readerSelectionAI(action, path: path, first: first, last: last, text: text)
            }
            editor.commentSelection = { [weak self] path, first, last, quote in
                self?.readerCommentDraft = ReaderCommentDraft(path: path, firstLine: first, lastLine: last, quote: quote)
            }
            editor.showChanges = { [weak self] path in self?.showChanges(of: path) }
            editor.showCallsAt = { [weak self] path, text, location in self?.showCalls(path: path, text: text, location: location) }
            editor.showCommit = { [weak self] id in
                guard let self else { return }
                self.showContent(.history)
                Task { await self.selectCommit(id) }
            }
        }
        editorWorkspace = editors[state.root.path]
        syncEditorChrome()
        editorWorkspace?.loadIndexBase = { path in
            guard let file = try? await candidate.indexFile(path: path) else { return nil }
            return IndexBase(file)
        }
        editorWorkspace?.stageIndexText = { [weak self] base, data in self?.stageEditorChange(base: base, data: data) }
        blameCache = [:]
        editorWorkspace?.loadBlame = { [weak self] path in
            guard let self else { return .unavailable }
            let head = self.snapshot?.head
            if let cached = self.blameCache[path], cached.head == head { return .blame(cached) }
            do {
                guard let blame = try await candidate.blame(path: path) else { return .notInHead }
                if self.blameCache.count >= 24 { self.blameCache = [:] }
                self.blameCache[path] = blame
                return .blame(blame)
            } catch { return .unavailable }
        }
        editorWorkspace?.loadLineHistory = { path, first, last in
            (try? await candidate.lineHistory(path: path, first: first, last: last)) ?? []
        }
        editorWorkspace?.indexRevision &+= 1
        projectTree = nil
        treeError = nil
        allChangesLoad?.task.cancel()
        allChangesLoad = nil; allChangesLoading = false
        allChangesRequest = UUID(); allChanges = []; allChangesNotice = nil; allChangesSelection = [:]
        openingBanner = nil; openingReviewTally = nil
        worktrees = []; worktreesRead = nil
        reviewFileJump = nil; reviewBrowsingFileKey = nil
        historyRequest = UUID(); commitRequest = UUID(); history = []; historyRowsByID = [:]; historyLaneCount = 1
        historyFilterFields = []; historyRevision &+= 1; historyLayout = CommitGraph.Layout()
        commitDetails = [:]; historyAbilities = [:]; selectedCommitAbilities = nil
        historyRequestedLimit = Self.historyLimit; historyHasMore = false; historyPath = nil
        historyScope = HistoryBranchMode.scope(saved: settings.historyMode, refs: settings.historyRefs)
        historySearch = nil; historyCodeSearch = false; historyComparison = nil
        branchOverview = .empty
        refPrompt = nil; branchSwitchPrompt = nil; discardPrompt = nil
        stashRequest = UUID(); stashEntries = []; stashPlans = [:]
        showCommitComposer = false
        selectedCommitID = nil; commitDetail = nil; selectedCommitFile = nil; commitFileDiff = nil; compareBaseID = nil; historyLocalArea = nil
        loadReviewLedger(); syncUndoLabels()
        commitSuggestion = .idle; suggestionKey = nil; autoDraft = nil
        // Back where it was: the page and the selected change of last time.
        let saved = FolmiContent(rawValue: settings.lastContent ?? "")
        let hasEditor = editorWorkspace?.documents.isEmpty == false
        content = saved.map { $0 == .editor && !hasEditor ? .diff : $0 } ?? (hasEditor ? .editor : .diff)
        commitCheck = nil; commitCheckOverride = nil
        if let path = settings.selectedChangePath, let change = state.files.first(where: { $0.path == path }) {
            selectedFileIDs = [change.id]; selectedFileID = change.id
        }
        restoreBackgroundTerminals()
        syncTerminalTabs()
        afterOpen?()
        if showTerminal { startTerminal() }
        // The file tree is read beside the first diff instead of before it.
        PerfLog.spend("project.install", since: installStart)
        PerfLog.mark("launch.diffStart")
        async let tree: Void = refreshProjectTree()
        await updateDiff()
        PerfLog.mark("launch.diffReady")
        PerfLog.markAfterFrame("launch.firstContentFrame")
        if content == .allChanges { await loadAllChanges() } else if content == .history { await loadHistory() }
        await tree
        PerfLog.mark("launch.treeReady")
        await relocateReviewComments()
        await startWatching(candidate, root: state.root)
        startBackgroundFetch()
        aiBatches = aiBatchStore[state.root.path] ?? []
        turnFilter = nil
        PerfLog.afterFrame { [weak self] in
            guard let self, self.repository === candidate else { return }
            Task(priority: .utility) {
                guard self.repository === candidate else { return }
                await self.readAIEventsInBackground()
                guard self.repository === candidate else { return }
                self.pruneAIBatches()
                self.refreshLearning()
                self.scheduleCommitSuggestion()
                self.scheduleCommitCheck()
                await self.prepareOpeningBanner()
            }
        }
        if PerfLog.scripted { runPerfScript() }
    }
    private func startWatching(_ repository: GitRepository, root: URL) async {
        watcher = nil
        guard autoRefresh else { return }
        let directories: [URL]
        do { directories = try await repository.watchedDirectories() }
        catch { AppLog.failure("没能开始监听文件变化，改动不会自动刷新", error); return }
        guard repositoryURL == root else { return }
        watcher = RepositoryWatcher(directories: directories) { [weak self] gitChanged in
            MainActor.assumeIsolated { self?.refreshInBackground(worktreeOnly: !gitChanged) }
        }
    }
    /// A fetch and the filesystem watcher share the status reader. Join the first full pass started after the fetch.
    func refreshFetchedStatus() async -> Bool {
        guard !gitStartupState.blocksGit, repository != nil, repositoryURL != nil else { return false }
        return await withCheckedContinuation { continuation in
            fetchStatusWaiter = continuation
            refreshInBackground()
        }
    }
    private func resumeFetchStatusRead() {
        if fetchStatusWaiter != nil, !busy, !showDelivery { refreshInBackground() }
    }

    /// Quietly re-reads Git status after outside changes (terminal, other tools, focus return).
    /// Nothing is replaced when the status is unchanged; line selections survive when their file's diff is unchanged.
    /// `worktreeOnly`: the watcher saw only work tree files change, so branches, commits and stashes are kept when
    /// HEAD and the upstream still match (one `git status` instead of six commands).
    func refreshInBackground(reportingErrors: Bool = false, worktreeOnly: Bool = false) {
        guard !gitStartupState.blocksGit, let repository, let root = repositoryURL else { return }
        guard !busy, !showDelivery, !backgroundRefreshing else {
            backgroundRefreshPending = true
            if !worktreeOnly { pendingFullRefresh = true }
            return
        }
        let reuse = worktreeOnly && !pendingFullRefresh ? snapshot : nil
        pendingFullRefresh = false
        backgroundRefreshing = true
        backgroundRefreshPending = false
        let fetchWaiter = fetchStatusWaiter
        fetchStatusWaiter = nil
        let editor = editorWorkspace
        Task {
            // The editor can follow disk changes while Git reads the new status.
            async let reloadedEditor: Void = Self.refreshEditorFromDisk(editor)
            Task(priority: .utility) { await readAIEventsInBackground() }
            var accepted = false
            var retryRead = false
            defer {
                backgroundRefreshing = false
                if let fetchWaiter {
                    if retryRead, self.repository === repository {
                        fetchStatusWaiter = fetchWaiter
                        backgroundRefreshPending = true
                        pendingFullRefresh = true
                    } else {
                        fetchWaiter.resume(returning: accepted)
                    }
                }
                if backgroundRefreshPending { refreshInBackground(worktreeOnly: true) }
            }
            let interval = Perf.signposter.beginInterval("Git status refresh")
            let statusStarted = ContinuousClock.now
            let loaded: RepositorySnapshot?
            // A status triggered by filesystem events must not write a new index and trigger itself.
            do { loaded = try await repository.load(reusing: reuse, refreshMonitorIndex: false) }
            catch {
                loaded = nil
                if reportingErrors, repositoryURL == root { report(error, title: "读取项目失败，显示的是上次保存的状态") }
            }
            Perf.signposter.endInterval("Git status refresh", interval)
            let statusFinished = ContinuousClock.now
            await reloadedEditor
            if !worktreeOnly, self.repository === repository { Task(priority: .utility) { await loadWorktrees() } }
            let gitStatusElapsed: TimeInterval?
            if loaded != nil, repositoryURL == root {
                let duration = await repository.lastStatusDuration
                noteStatusDuration(duration)
                gitStatusElapsed = duration
            } else {
                gitStatusElapsed = nil
            }
            guard let next = loaded, self.repository === repository, let current = snapshot else { return }
            guard !busy else { retryRead = true; return }
            guard next.fingerprint != current.fingerprint || next.branch != current.branch || next.head != current.head ||
                  next.branches != current.branches || next.remotes != current.remotes || next.remoteBranches != current.remoteBranches ||
                  next.stashCount != current.stashCount || next.unpushed != current.unpushed else { accepted = true; return }
            let trace = PerfLog.matchesUIRefresh(next) ? PerfLog.uiTrace(for: "allChanges.refreshFrame") : nil
            if let trace {
                // A watcher refresh can already be reading when the fixture makes its edit.
                PerfLog.uiPhase(trace, "status", elapsed: max(.zero, statusFinished - max(statusStarted, trace.start)))
                if statusStarted >= trace.start, let gitStatusElapsed {
                    PerfLog.uiPhase(trace, "gitStatus", elapsed: .seconds(gitStatusElapsed))
                }
            }
            let setupStarted = ContinuousClock.now
            let pathsChanged = Set(next.files.map(\.path)) != Set(current.files.map(\.path))
            let listInput = await ChangeListInput.prepare(next)
            guard self.repository === repository else { return }
            guard !busy, snapshot?.fingerprint == current.fingerprint else { retryRead = true; return }
            if next.head != current.head || next.fingerprint != current.fingerprint { deliveryPlan = nil }
            noteExternalChanges(from: current, to: next)
            let applied = ContinuousClock.now
            PerfLog.resetBodies()
            changeListInput = listInput
            snapshot = next
            accepted = true
            autoRefreshCount += 1
            scheduleCommitSuggestion()
            scheduleCommitCheck()
            scheduleMarkdownIndex()
            scheduleReaderPrefetch()
            PerfLog.uiPhase(trace, "refreshSetup", since: setupStarted)
            let selectedDiffStarted = ContinuousClock.now
            await updateDiff(keepingSelection: true)
            PerfLog.uiPhase(trace, "selectedDiff", since: selectedDiffStarted)
            if content == .allChanges { await loadAllChanges() }
            if content == .history {
                if next.head != current.head || next.branches != current.branches || next.remoteBranches != current.remoteBranches {
                    await loadHistory()
                } else if historyLocalArea != nil, next.fingerprint != current.fingerprint, let id = selectedCommitID {
                    await selectCommit(id, debounce: false)
                }
            }
            await relocateReviewComments()
            if pathsChanged { await refreshProjectTree() }
            if content == .allChanges, trace != nil { PerfLog.uiFrame("allChanges.refreshFrame") }
            PerfLog.afterFrame { PerfLog.interval("switch.refreshFrame", since: applied) }
        }
    }
    /// Changed and open Markdown files are what gets read next once the agent stops; they are rendered quietly in the
    /// background so opening one is as quick as coming back to it.
    func scheduleReaderPrefetch() {
        guard let root = repositoryURL, let files = snapshot?.files else { return }
        let changed = files.filter { $0.worktreeCode != "D" && $0.indexCode != "D" && EditorWorkspace.isMarkdownPath($0.path) }.map(\.path)
        let open = (editorWorkspace?.documents ?? []).filter { EditorWorkspace.isMarkdownPath($0.id) }.map { (path: $0.id, text: $0.text) }
        let openIDs = Set(open.map(\.path))
        let paths = Array(changed.filter { !openIDs.contains($0) }.prefix(ReaderRenderCache.maximumPrefetch))
        readerPrefetchTask?.cancel()
        readerPrefetchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let read = await Task.detached(priority: .utility) { () -> [(path: String, text: String)] in
                paths.compactMap { path in
                    let url = root.appendingPathComponent(path)
                    guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 512 * 1024,
                          let data = try? Data(contentsOf: url), let text = EditorWorkspace.readerText(data) else { return nil }
                    return (path, text)
                }
            }.value
            guard let self, !Task.isCancelled, self.repositoryURL == root else { return }
            ReaderRenderCache.prefetch(open + read)
        }
    }
    func refresh() {
        guard !busy, repository != nil else { return }
        busy = true
        projectReadStatus = "正在刷新项目状态…"
        Task {
            defer { projectReadStatus = nil; busy = false }
            do { try await reload() } catch { report(error, title: "刷新失败") }
        }
    }
    private static func refreshEditorFromDisk(_ editor: EditorWorkspace?) async {
        guard let editor, !(await editor.reloadCleanDocumentsInBackground()).isEmpty else { return }
        editor.indexRevision &+= 1
    }

    func reload() async throws {
        guard let repository else { return }
        async let reloadedEditor: Void = Self.refreshEditorFromDisk(editorWorkspace)
        let next = try await repository.load()
        await reloadedEditor
        changeListInput = await ChangeListInput.prepare(next)
        snapshot = next
        scheduleCommitSuggestion()
        scheduleCommitCheck()
        await refreshProjectTree()
        deliveryPlan = nil
        await updateDiff()
        if content == .allChanges { await loadAllChanges() }
        if content == .history { await loadHistory() }
        await relocateReviewComments()
    }

    // MARK: Commit actions (history page)

    /// A click on the window outside an open sheet closes it, like a popover.
    func dismissSheets() {
        showDelivery = false; showPull = false; showStashes = false; showActivity = false; showAISettings = false; showPalette = false; showHooksSetup = false; showMemory = false; showWorktrees = false; showRemotes = false
        showOverview = false; showAllTerminals = false; showDocHistory = false; readerCommentDraft = nil; showQuickOpen = false; showProjectSearch = false; showSettings = false
    }
    /// The file tree's 看改动: the change's diff, in the area that has it.
    func showChanges(ofPath path: String) {
        guard !busy, let change = snapshot?.files.first(where: { $0.path == path }) else { return }
        area = change.hasWorking ? .working : .staged
        selectFile(change)
        focusPane(.editor)
    }
    /// The editor gutter's "暂存这段": the new index content was built from the index version the gutter compared against.
    func stageEditorChange(base: IndexBase, data: Data) {
        guard let repository else { return }
        let path = base.path, added = KeyBox()
        mutateUndoable("暂存编辑器中的改动段", capture: { try await repository.captureIndex([path]) },
                       succeeded: { [weak self] in self?.markStaged(added.keys) }) { [weak self] in
            // The gutter follows the index blob, which can be newer than the change list.
            let before = await self?.readStagedLineKeys(paths: [path])
            try await repository.replaceIndexFile(path: path, data: data, expectedObject: base.object)
            if let before, let after = await self?.readStagedLineKeys(paths: [path]) {
                added.keys = after.subtracting(before)
            }
            return path
        }
    }
    func editPath(_ path: String) { openEditorPath(path, temporary: false) }
    func previewPath(_ path: String) { openEditorPath(path, temporary: true) }
    private func openEditorPath(_ path: String, temporary: Bool) {
        guard !busy, let editorWorkspace else { return }
        let start = ContinuousClock.now
        defer { PerfLog.spend("model.editPath", since: start) }
        do {
            try editorWorkspace.open(path: path, temporary: temporary)
            content = .editor
            targetDiff(path: path)
        } catch { report(error, title: "打开文件失败") }
    }
    func showContent(_ requested: FolmiContent) {
        if requested == .allChanges { completeTour(.review) }
        guard !busy else { return }
        if requested == .allChanges {
            if capsule != nil, aiBatches.last(where: \.isRunning) == nil { dismissCapsule() }
            openingBanner = nil
            content = .allChanges
            Task { await loadAllChanges() }
            return
        }
        if requested == .history {
            content = .history
            Task { await loadHistory() }
            return
        }
        if requested == .calls { showCallMap(); return }
        if requested == .tasks {
            if content != .tasks { contentBeforeTasks = content }
            content = .tasks
            loadIdeaTasks()
            return
        }
        if requested == .editor {
            if editorWorkspace?.documents.isEmpty == true { editSelectedFiles() }
            else { content = .editor }
        } else {
            // With a 差异 column beside the files, 差异 only moves to that column; the diff keeps what it shows.
            if content == .editor, editorWorkspace?.columns.hasDiff != true, let path = editorWorkspace?.selectedDocumentID,
               selectedFileIDs.count <= 1 || !selectedFileIDs.contains(path) { targetDiff(path: path) }
            content = .diff
        }
    }
    /// ⌘⇧T: 待办, and from there back to the page it came from.
    func toggleTasks() {
        showContent(content == .tasks ? (contentBeforeTasks == .tasks ? .editor : contentBeforeTasks) : .tasks)
    }
    /// "查看改动" from the editor: the file's diff in the editor card.
    func showChanges(of path: String) {
        guard !busy else { return }
        targetDiff(path: path)
        content = .diff
        editorWorkspace?.dismissExternalChange(path)
    }
    func targetDiff(path: String) {
        reviewCommentReveal = nil
        if let change = snapshot?.files.first(where: { $0.path == path }) {
            area = change.hasWorking ? .working : .staged
            selectedFileIDs = [change.id]
            selectedFileID = change.id
            queueDiffUpdate()
        } else {
            diffRequest = UUID()
            diffLoading = false
            selectedFileIDs = []
            selectedFileID = path
            selectedLines = [:]
            fileDiff = nil
            fileDiffs = []
        }
    }
    func editSelectedFiles() {
        guard !busy, let editorWorkspace else { return }
        let files = visibleFiles.filter { selectedFileIDs.contains($0.id) }
        do {
            for file in files { try editorWorkspace.open(path: file.path) }
            content = .editor
        } catch { report(error, title: "打开文件失败") }
    }
    private func refreshProjectTree() async {
        guard let root = repositoryURL else { return }
        let request = UUID()
        treeRequest = request
        treeLoading = true
        defer { if treeRequest == request { treeLoading = false } }
        do {
            // Without Git's answer the tree still works; only the fixed dependency folders are then treated as ignored.
            let ignored = (try? await repository?.ignoredPaths(in: root)) ?? IgnoredPaths()
            let (result, paths) = try await Task.detached(priority: .utility) {
                let tree = try ProjectFileTree.scan(root: root, ignored: ignored)
                // Search and quick open skip ignored files, as Git does.
                var paths: [String] = []
                func collect(_ nodes: [ProjectFileNode]) {
                    for node in nodes where !node.isIgnored {
                        if node.isDirectory { collect(node.children ?? []) }
                        else { paths.append(node.path) }
                    }
                }
                collect(tree.roots)
                return (tree, paths)
            }.value
            guard treeRequest == request, repositoryURL == root else { return }
            projectTree = result
            // Folders read before the rescan are read again, parents first, so an open ignored folder stays filled.
            let reopened = treeFolderLoads.sorted { $0.count < $1.count }
            treeFolderLoads = []
            loadTreeFolders(reopened)
            treeError = nil
            browserPaths = paths
            scheduleMarkdownIndex()
            schedulePaletteItems()
        } catch {
            guard treeRequest == request else { return }
            projectTree = nil
            browserPaths = []
            treeError = error.localizedDescription
        }
    }
    /// Fills in an ignored folder of the file tree when it is first opened.
    func loadTreeFolder(_ path: String) { loadTreeFolders([path]) }

    /// Reads folders one after another, so a subfolder is filled in after the folder holding it.
    private func loadTreeFolders(_ paths: [String]) {
        let paths = paths.filter { treeFolderLoads.insert($0).inserted }
        guard let root = repositoryURL, !paths.isEmpty else { return }
        let request = treeRequest
        Task {
            for path in paths {
                let loaded: ProjectTreeSnapshot
                do {
                    loaded = try await Task.detached(priority: .userInitiated) { try ProjectFileTree.loadFolder(root: root, path: path) }.value
                } catch {
                    loaded = ProjectTreeSnapshot(roots: [], fileCount: 0, isTruncated: false,
                                                 notice: "无法读取此目录：\(error.localizedDescription)")
                }
                // A rescan since then replaced the tree and reads its open folders itself.
                guard treeRequest == request, repositoryURL == root, let tree = projectTree else { return }
                projectTree = ProjectTreeSnapshot(roots: ProjectFileTree.replacingChildren(in: tree.roots, path: path, with: loaded),
                                                  fileCount: tree.fileCount, isTruncated: tree.isTruncated, notice: tree.notice)
            }
        }
    }
    func fileDidSave() { refresh() }
    /// Focus a card from the keyboard or rail: reopens it if collapsed and moves keyboard focus into it.
    func focusPane(_ pane: FolmiPane) {
        guard snapshot != nil else { return }
        if pane == .terminal && !showTerminal { showTerminal = true; startTerminal() }
        paneLayout.focus(pane)
        paneFocusRequest = PaneFocusRequest(pane: pane)
    }
    /// Shows the left block's file tree or changes tab, opening and focusing the block.
    func showSideTab(_ tab: SideTab) {
        if paneLayout.sideTab != tab { paneLayout.sideTab = tab }
        if !paneLayout.isShown(.changes) || paneLayout.focused != .changes { focusPane(.changes) }
    }
    /// A click landed inside a card; keyboard focus already followed the click.
    func notePaneClicked(_ pane: FolmiPane) {
        if paneLayout.focused != pane { paneLayout.focused = pane }
    }
    func toggleMaximize(_ pane: FolmiPane? = nil) {
        guard snapshot != nil else { return }
        paneLayout.toggleMaximize(pane ?? paneLayout.focused)
    }
    /// Collapsing the terminal hides it but keeps its shell running, like Control+`.
    func closePane(_ pane: FolmiPane? = nil) {
        let target = pane ?? paneLayout.focused
        if target == .terminal { showTerminal = false } else { paneLayout.close(target) }
    }
    func commit() {
        guard canCommit, let repository, let state = snapshot else { return }
        if state.files.contains(where: \.hasStaged), commitCheck?.fingerprint != state.fingerprint {
            commitAfterCheck(state); return
        }
        let unreviewed = unreviewedStaged
        if let check = commitCheck, check.fingerprint == state.fingerprint, check.blocking || !unreviewed.isEmpty, commitCheckOverride != state.fingerprint {
            commitCheckOverride = state.fingerprint
            var list = check.findings.filter(\.blocking).prefix(4).map { "\($0.label)：\($0.path) \($0.detail)" }
            if !unreviewed.isEmpty {
                list.append("没验收：暂存区里有 \(unreviewed.values.reduce(0, +)) 处改动不是你收下的（\(unreviewed.keys.sorted().prefix(3).joined(separator: "、"))）。可能是 agent 或终端执行了 git add。")
            }
            errorMessage = "提交前检查发现问题，没有提交：\n\(list.joined(separator: "\n"))\n\n确认没问题的话，再按一次提交（⌘⏎）。"
            return
        }
        let message = draftMessage, amend = amendLast
        let title = amend ? "修订提交" : "提交"
        // Committing a merge that stopped on a conflict finishes the pull; ⌘Z then goes back to before the pull.
        let pullStart = state.operation == .merge && !amend ? pullStartHeads[state.root.path] : nil
        mutate(title, clearDraft: true) { [weak self] in
            let before = try await repository.currentHead(), branch = try await repository.currentBranchRef()
            let head = try await repository.commit(message: message, amend: amend, expectedFingerprint: state.fingerprint)
            let subject = message.components(separatedBy: "\n").first ?? ""
            await MainActor.run {
                if let pullStart {
                    self?.pullStartHeads[state.root.path] = nil
                    self?.pushUndo("\(pullStart.title)（合并 \(head.prefix(7))）", .reset(restore: pullStart.head, current: head, branch: pullStart.branch))
                } else {
                    self?.pushUndo("\(title) \(head.prefix(7)) \(subject.prefix(30))", .head(restore: before, current: head, branch: branch))
                }
                self?.commitPreviewOrigin = nil
                self?.lastCommit = CommitToast(id: head, subject: subject)
            }
            return head
        }
    }
    /// The user read the pre-commit findings and says they are fine: the next commit of this exact staged state goes
    /// through. Staging anything else runs the check again.
    func confirmCommitCheck() {
        guard let fingerprint = snapshot?.fingerprint, commitCheck?.fingerprint == fingerprint else { return }
        commitCheckOverride = fingerprint
    }
    func setAmend(_ value: Bool) {
        guard !busy else { return }
        amendLast = value
        guard value, draftMessage.isEmpty, let repository, snapshot?.head != nil else { return }
        busy = true
        Task {
            do { draftMessage = try await repository.latestCommitMessage() }
            catch { report(error, title: "读取完整提交消息失败"); amendLast = false }
            busy = false
        }
    }
    /// `after` runs once the status is read again, whether or not the operation succeeded.
    /// `succeeded` runs only when the operation went through, before the reload: review marks and counts wait for
    /// it, so a failed stage or discard is not counted as done.
    func mutate(_ title: String, clearDraft: Bool = false, operation: @escaping () async throws -> String,
                succeeded: (() -> Void)? = nil, after: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true; diffRequest = UUID(); diffLoading = false; deliveryPlan = nil
        Task {
            do {
                let output = try await operation()
                succeeded?()
                record(title, output.isEmpty ? "操作已完成。" : output)
                if clearDraft { draftMessage = ""; autoDraft = nil; amendLast = false; commitSuggestion = .idle; suggestionKey = nil }
                try savePreferencesNow()
            } catch { report(error, title: title + "失败") }
            do { try await reload() } catch { report(error, title: "操作后刷新失败") }
            after?()
            busy = false
        }
    }
    /// Autosaves are written here one after another; a save made now waits behind them, so an older autosave can
    /// never land after a newer state.
    static let preferenceWrites = DispatchQueue(label: "Folmi.preferences", qos: .utility)
    func record(_ title: String, _ details: String, isError: Bool = false) {
        activity.insert(ActivityEntry(title: title, details: details, isError: isError, projectPath: repositoryURL?.path), at: 0)
        if activity.count > 100 { activity.removeLast(activity.count - 100) }
    }
    func report(_ error: Error, title: String) {
        errorMessage = error.localizedDescription; record(title, error.localizedDescription, isError: true)
        PerfLog.note("error", "\(title): \(error.localizedDescription)")
    }
}
