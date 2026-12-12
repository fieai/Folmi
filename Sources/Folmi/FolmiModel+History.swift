import AppKit
import Foundation
import FolmiCore
import SwiftUI

/// The 历史 page: the commit graph, a commit's files and diffs, and actions on commits.
extension FolmiModel {
    /// Reads the graph; keeps the selected commit when it is still listed, otherwise selects HEAD.
    func loadHistory(appending: Bool = false) async {
        guard let repository, let root = repositoryURL else { return }
        let trace = PerfLog.uiTrace(for: "history.open")
        let probe = trace.map { _ in PerfLog.ReadProbe() }
        let readStarted = ContinuousClock.now
        let request = UUID()
        historyRequest = request
        historyLoading = true
        defer { if historyRequest == request { historyLoading = false } }
        do {
            let requestedLimit = historyRequestedLimit
            let path = historyPath, scope = historyScope, search = historySearch, code = historyCodeSearch
            let comparison = historyComparison
            let hasHead: Bool? = snapshot?.head == nil ? nil : true
            let needsOverview: Bool
            switch scope {
            case .focus, .refs: needsOverview = path == nil
            case .currentBranch, .allBranches: needsOverview = comparison != nil && path == nil
            }
            let loadedAndOverview: ([CommitNode], BranchOverview)
            var offset = appending ? history.count : 0
            if needsOverview {
                let overview = try await historyOverview(repository, trace: trace)
                if overview != branchOverview { offset = 0 }
                let loaded = try await repository.history(limit: requestedLimit - offset + 1 + (offset > 0 ? 1 : 0),
                                                          path: path, scope: scope, search: search, codeSearch: code, skip: max(0, offset - 1),
                                                          overview: overview, comparison: comparison, hasHead: hasHead, report: probe?.reporter)
                loadedAndOverview = (loaded, overview)
            } else {
                async let readOverview = historyOverview(repository, trace: trace)
                let loaded = try await repository.history(limit: requestedLimit - offset + 1 + (offset > 0 ? 1 : 0),
                                                          path: path, scope: scope, search: search, codeSearch: code, skip: max(0, offset - 1),
                                                          hasHead: hasHead, report: probe?.reporter)
                loadedAndOverview = (loaded, (try? await readOverview) ?? branchOverview)
            }
            var loaded = loadedAndOverview.0
            let overview = loadedAndOverview.1
            if offset > 0 {
                if loaded.first?.id != history.last?.id || overview != branchOverview {
                    offset = 0
                    loaded = try await repository.history(limit: requestedLimit + 1, path: path, scope: scope, search: search,
                                                          codeSearch: code, overview: overview, comparison: comparison, hasHead: hasHead, report: probe?.reporter)
                } else {
                    loaded.removeFirst()
                }
            }
            if let timing = probe?.durations {
                PerfLog.uiPhase(trace, "gitLog", elapsed: timing.git)
                PerfLog.uiPhase(trace, "logParse", elapsed: timing.parse)
                PerfLog.uiPhase(trace, "repositoryRead", since: readStarted, detail: "commits=\(loaded.count) refs=\(overview.refs.count)")
            }
            let page = Array(loaded.prefix(requestedLimit - offset))
            let seed = offset == 0 ? CommitGraph.Layout() : historyLayout
            let (layout, rows, lanes, fields, graphTime, indexTime) = await Task.detached(priority: .userInitiated) {
                let start = ContinuousClock.now
                var layout = seed
                let rows = path != nil || search != nil || comparison != nil ? [] : layout.append(page)
                let rowIndex = Dictionary(uniqueKeysWithValues: zip(page.map(\.id), rows))
                let lanes = rows.lazy.map(\.width).max() ?? 1
                let indexed = ContinuousClock.now
                let fields = page.map(HistoryFilter.Fields.init)
                return (layout, rowIndex, lanes, fields, indexed - start, ContinuousClock.now - indexed)
            }.value
            guard historyRequest == request, repositoryURL == root, historyPath == path, historyScope == scope,
                  historySearch == search, historyCodeSearch == code, historyComparison == comparison else { return }
            PerfLog.uiPhase(trace, "graphLayout", elapsed: graphTime)
            PerfLog.uiPhase(trace, "searchIndex", elapsed: indexTime)
            PerfLog.uiPublished(trace)
            if offset == 0 {
                history = page
                historyRowsByID = rows; historyLaneCount = lanes
                historyFilterFields = fields
            } else {
                history.append(contentsOf: page)
                historyRowsByID.merge(rows) { _, new in new }
                historyLaneCount = max(historyLaneCount, lanes)
                historyFilterFields.append(contentsOf: fields)
            }
            historyRevision &+= 1
            historyLayout = layout
            let refsChanged = overview != branchOverview
            if refsChanged {
                branchOverview = overview
                historyAbilities.removeAll()
            }
            historyHasMore = loaded.count > page.count
            let commits = history
            let keep = selectedCommitID.flatMap { id in commits.contains { $0.id == id } ? id : nil }
            if let target = keep ?? commits.first(where: { $0.id == snapshot?.head })?.id ?? commits.first?.id {
                if target != selectedCommitID || commitDetail == nil || refsChanged || (code && search != nil && !appending) {
                    let detailsStarted = ContinuousClock.now
                    await selectCommit(target, debounce: false)
                    PerfLog.uiPhase(trace, "selectedDetail", since: detailsStarted)
                }
            } else {
                commitRequest = UUID()
                selectedCommitID = nil; commitDetail = nil; selectedCommitFile = nil; commitFileDiff = nil
                historyLocalArea = nil; compareBaseID = nil
            }
        } catch { if historyRequest == request { report(error, title: "读取提交历史失败") } }
    }

    private func historyOverview(_ repository: GitRepository, trace: PerfLog.UITrace?) async throws -> BranchOverview {
        let start = ContinuousClock.now
        defer { PerfLog.uiPhase(trace, "branchOverview", since: start) }
        return try await repository.branchOverview()
    }

    func setHistoryScope(_ scope: GitRepository.HistoryScope, reload: Bool = true) {
        guard scope != historyScope else { return }
        historyScope = scope
        historyRequestedLimit = Self.historyLimit
        if let root = repositoryURL?.path {
            updateProject(root) { project in
                project.historyMode = HistoryBranchMode(scope).rawValue
                if case .refs(let refs) = scope { project.historyRefs = refs }
            }
        }
        if reload { Task { await loadHistory() } }
    }

    var historyMode: HistoryBranchMode { HistoryBranchMode(historyScope) }

    /// The comparison temporarily takes over the list. Returning brings back the user's saved branch selection.
    func setHistoryComparison(_ comparison: BranchOverview.Comparison?, selecting id: String? = nil) {
        guard comparison != historyComparison || id != nil else { return }
        historyRequest = UUID(); commitRequest = UUID()
        historyComparison = comparison
        if comparison != nil { historyPath = nil }
        historySearch = nil; historyCodeSearch = false; compareBaseID = nil; historyLocalArea = nil
        history = []; historyFilterFields = []; historyRevision &+= 1
        historyHasMore = false; historyLoading = true; historyRequestedLimit = Self.historyLimit
        selectedCommitID = id; commitDetail = nil; selectedCommitFile = nil; commitFileDiff = nil
        Task { await loadHistory() }
    }

    func showTransferHistory(_ side: BranchOverview.Comparison.Side, commit: String) {
        guard !busy, let snapshot, snapshot.upstream != nil else { return }
        content = .history
        focusPane(.editor)
        setHistoryComparison(.init(localRef: "refs/heads/" + snapshot.branch, side: side), selecting: commit)
    }

    /// 自选 starts from the branches picked last time, or from what is on screen now.
    func setHistoryMode(_ mode: HistoryBranchMode) {
        switch mode {
        case .focus: setHistoryScope(.focus)
        case .all: setHistoryScope(.allBranches)
        case .custom:
            let saved = repositoryURL.flatMap { savedProject($0.path) }?.historyRefs ?? []
            let known = Set(branchOverview.refs.map(\.ref))
            let kept = saved.filter(known.contains)
            setHistoryScope(.refs(kept.isEmpty ? orderedRefs(shownHistoryRefs) : kept))
        }
    }

    /// The refs whose commits the graph shows (HEAD is always in the 当前 and 全部 views as well).
    var shownHistoryRefs: Set<String> {
        switch historyScope {
        case .allBranches: return Set(branchOverview.refs.map(\.ref))
        case .currentBranch: return Set([branchOverview.current].compactMap { $0 })
        case .focus: return Set(branchOverview.focus)
        case .refs(let refs): return Set(refs)
        }
    }

    /// Adds a branch to the graph or takes it out; the view becomes 自选.
    func toggleHistoryRef(_ ref: String) {
        var shown = shownHistoryRefs
        if shown.contains(ref) { shown.remove(ref) } else { shown.insert(ref) }
        setHistoryScope(.refs(orderedRefs(shown)))
    }

    func showOnlyHistoryRef(_ ref: String) { setHistoryScope(.refs([ref])) }

    /// Selects the commit a branch or tag points to, putting the branch in the graph first when it is not shown.
    func revealHistoryRef(_ ref: String) {
        guard let target = branchOverview.ref(ref) else { return }
        var reload = false
        if historyScope != .allBranches, !shownHistoryRefs.contains(ref) {
            var shown = shownHistoryRefs
            shown.insert(ref)
            setHistoryScope(.refs(orderedRefs(shown)), reload: false)
            reload = true
        }
        Task {
            if reload { await loadHistory() }
            await revealCommit(target.commit)
        }
    }

    /// Selects a commit, loading more history until it is listed (up to a few thousand commits).
    func revealCommit(_ id: String) async {
        for _ in 0..<20 {
            while historyLoading { try? await Task.sleep(nanoseconds: 30_000_000) }
            if history.contains(where: { $0.id == id }) || !historyHasMore { break }
            await loadMoreHistory()
        }
        guard history.contains(where: { $0.id == id }) else {
            report(FolmiFailure(message: "这个提交太早了，已加载的记录里还没有它。"), title: "没有找到提交")
            return
        }
        await selectCommit(id)
    }

    /// In the branch list's order, so the saved list reads the same each time.
    private func orderedRefs(_ refs: Set<String>) -> [String] {
        branchOverview.refs.map(\.ref).filter(refs.contains)
    }

    func setBranchListHidden(_ hidden: Bool) {
        guard let root = repositoryURL?.path else { return }
        updateProject(root) { $0.historyBranchListHidden = hidden }
    }

    func searchHistory(_ query: String, code: Bool = false) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let search = term.isEmpty ? nil : term
        guard historySearch != search || historyCodeSearch != code else { return }
        historySearch = search
        historyCodeSearch = code
        historyRequestedLimit = Self.historyLimit
        Task { await loadHistory() }
    }

    /// Expands the current graph without changing the selected commit.
    func loadMoreHistory() async {
        guard !historyLoading, historyHasMore else { return }
        historyRequestedLimit += Self.historyLimit
        await loadHistory(appending: true)
    }

    /// Shows a commit's message and files, and the diff of its first file (or the file that was open, if it is there).
    func selectCommit(_ id: String, debounce: Bool = true) async {
        guard let repository, let root = repositoryURL else { return }
        let request = UUID()
        commitRequest = request
        let previousFile = selectedCommitFile
        selectedCommitID = id
        do {
            if historyLocalArea == .staged, snapshot?.files.contains(where: \.isConflict) == true {
                historyLocalArea = nil
            }
            if let area = historyLocalArea, let state = snapshot {
                if debounce { try await Task.sleep(for: .milliseconds(80)) }
                guard commitRequest == request, self.repository === repository else { return }
                let detail = try await repository.compareDetail(base: id, area: area, snapshot: state)
                guard commitRequest == request, self.repository === repository, snapshot?.fingerprint == state.fingerprint else { return }
                selectedCommitAbilities = nil
                await displayCommit(detail, previousFile: previousFile, request: request)
                return
            }
            let comparing = compareBaseID.flatMap { $0 == id ? nil : $0 }
            let key = (comparing ?? "") + "\0" + id
            let head = snapshot?.head, remotes = snapshot?.remoteBranches
            if historyAbilityHead != head || historyAbilityRemotes != remotes {
                historyAbilities.removeAll()
                historyAbilityHead = head
                historyAbilityRemotes = remotes
            }
            if debounce && (commitDetails[key] == nil || historyAbilities[id] == nil) {
                try await Task.sleep(for: .milliseconds(80))
                guard commitRequest == request, self.repository === repository else { return }
            }
            async let pendingAbilities: GitRepository.CommitAbilities? = if let cached = historyAbilities[id] {
                cached
            } else {
                try? await repository.abilities(of: id)
            }
            let detail: CommitDetail
            if let cached = commitDetails[key] { detail = cached }
            else if let comparing { detail = try await repository.compareDetail(base: comparing, target: id) }
            else { detail = try await repository.commitDetail(id) }
            var preferred = previousFile
            if historyCodeSearch, let search = historySearch, comparing == nil, historyPath == nil,
               let matches = try? await repository.matchingCodeFiles(in: id, search: search) {
                preferred = detail.files.first { matches.contains($0.path) }?.path ?? previousFile
            }
            let abilities = await pendingAbilities
            guard commitRequest == request, repositoryURL == root else { return }
            if commitDetails.count >= 128, let victim = commitDetails.keys.first { commitDetails.removeValue(forKey: victim) }
            commitDetails[key] = detail
            if snapshot?.head == head, snapshot?.remoteBranches == remotes {
                if historyAbilities.count >= 128, let victim = historyAbilities.keys.first { historyAbilities.removeValue(forKey: victim) }
                historyAbilities[id] = abilities
            }
            selectedCommitAbilities = abilities
            await displayCommit(detail, previousFile: preferred, request: request)
        } catch { if commitRequest == request { report(error, title: "读取提交失败") } }
    }

    private func displayCommit(_ detail: CommitDetail, previousFile: String?, request: UUID) async {
        commitDetail = detail
        let file = historyPath.flatMap { path in detail.files.first { $0.path == path } }
            ?? detail.files.first { $0.path == previousFile } ?? detail.files.first
        selectedCommitFile = file?.path
        commitFileDiff = nil
        if let file { await loadCommitFile(file, request: request, detail: detail) }
    }

    func selectCommitFile(_ file: CommitFileChange) {
        guard let detail = commitDetail, detail.id == selectedCommitID else { return }
        let request = UUID()
        commitRequest = request
        selectedCommitFile = file.path
        Task { await loadCommitFile(file, request: request, detail: detail) }
    }

    func loadCommitFile(_ file: CommitFileChange, request: UUID, detail: CommitDetail) async {
        guard let repository, commitRequest == request else { return }
        do {
            let diff = try await repository.commitDiff(detail, file: file)
            guard commitRequest == request else { return }
            commitFileDiff = diff
        } catch { if commitRequest == request { report(error, title: "读取提交差异失败") } }
    }

    /// Git lists children before their parents. Use that order even when the user picks the newer commit first.
    func selectHistoryRow(_ id: String, extending: Bool) async {
        guard extending, let selected = selectedCommitID,
              let first = history.firstIndex(where: { $0.id == selected }),
              let second = history.firstIndex(where: { $0.id == id }) else {
            await selectCommit(id)
            return
        }
        if let base = compareBaseID, id == base || id == selected {
            await compareHistory(base: nil, selected: id == base ? selected : base)
        } else if id != selected {
            await compareHistory(base: history[max(first, second)].id, selected: history[min(first, second)].id)
        }
    }

    func compareHistory(base: String?, selected: String, local: ChangeArea? = nil) async {
        guard selectedCommitID != selected || compareBaseID != base || historyLocalArea != local else { return }
        compareBaseID = base
        historyLocalArea = local
        // Until the new comparison loads, the old list still describes the previous pair.
        commitDetail = nil
        commitFileDiff = nil
        await selectCommit(selected, debounce: false)
    }

    /// Compares every later selection against this commit, or ends comparing with nil.
    func setCompareBase(_ id: String?) {
        guard let selected = selectedCommitID else { return }
        Task { await compareHistory(base: id, selected: selected) }
    }

    func compareHistoryWithLocal(_ area: ChangeArea) async {
        guard let selected = selectedCommitID else { return }
        await compareHistory(base: nil, selected: selected, local: historyLocalArea == area ? nil : area)
    }

    /// Rewrites the latest commit's message; ⌘Z puts the old commit back.
    func rewordCommit(_ id: String, message: String) {
        guard let repository, let state = snapshot else { return }
        mutate("修改提交说明") { [weak self] in
            let before = try await repository.currentHead(), branch = try await repository.currentBranchRef()
            let head = try await repository.reword(id, message: message, expectedFingerprint: state.fingerprint)
            await MainActor.run {
                self?.pushUndo("修改提交说明 \(head.prefix(7))", .head(restore: before, current: head, branch: branch))
                self?.selectedCommitID = head
            }
            return head
        }
    }

    /// Undo must capture the paths the commit touched, even if a comparison shows a different set.
    func cachedCommitPaths(_ id: String) -> [String] {
        guard let detail = commitDetail, detail.id == id, compareBaseID == nil, detail.localComparison == nil else { return [] }
        return detail.files.flatMap(\.paths)
    }

    /// Revert or cherry-pick into the work tree, with git's message in the commit box: the result is reviewed and
    /// accepted like any other change before it can be committed (staging it directly would skip that). ⌘Z clears it.
    func applyCommit(_ id: String, kind: GitRepository.ApplyKind) {
        guard let repository, let state = snapshot else { return }
        let paths = cachedCommitPaths(id)
        let title = kind == .revert ? "撤回提交 \(id.prefix(7))" : "挑选提交 \(id.prefix(7))"
        mutateUndoable(title, capture: {
            let touched = paths.isEmpty ? try await repository.commitDetail(id).files.flatMap(\.paths) : paths
            return .group([try await repository.captureIndex(touched), try await repository.captureWorktree(touched)])
        }) { [weak self] in
            let changed = try await repository.applyCommit(id, kind: kind, expectedFingerprint: state.fingerprint, intoWorkTree: true)
            let message = try await repository.suggestedMessage(for: id, kind: kind)
            await MainActor.run {
                guard let self else { return }
                self.draftMessage = message
                self.area = .working
                self.showSideTab(.changes)
            }
            return "已放进工作区：\(changed.count) 个文件。和其他改动一样，在逐个验收里看过、收下后再提交。"
        }
    }

    /// Reads what rolling back to `id` would drop, then asks (see `rollbackPrompt`).
    func prepareRollback(to id: String) {
        guard let repository, !busy else { return }
        Task {
            do { rollbackPrompt = try await repository.rollbackPlan(to: id) }
            catch { report(error, title: "无法回滚") }
        }
    }

    /// Moves the branch back; ⌥⌘Z moves it forward again.
    func rollback(_ plan: GitRepository.RollbackPlan, mode: GitRepository.RollbackMode) {
        guard let repository, let state = snapshot else { return }
        rollbackPrompt = nil
        if mode == .discardChanges, editorWorkspace?.hasUnsavedChanges == true {
            report(FolmiFailure(message: "编辑器里还有没保存的改动。先保存，再回滚。"), title: "仍有编辑草稿"); return
        }
        let title = "回滚到 \(plan.target.prefix(7))"
        mutate(title) { [weak self] in
            let step = try await repository.rollback(plan, mode: mode, expectedFingerprint: state.fingerprint)
            await MainActor.run {
                self?.pushUndo(title, step)
                self?.selectedCommitID = plan.target
                if mode == .keepChanges { self?.area = .staged }
            }
            let pushed = plan.pushed > 0 ? "其中 \(plan.pushed) 个已经推送过，要让远端也回滚得强制推送（Folmi 不会替你强制推送）。" : ""
            return mode == .keepChanges
                ? "去掉了 \(plan.commits) 个提交，它们的改动在暂存区。\(pushed)⌥⌘Z 可撤销。"
                : "去掉了 \(plan.commits) 个提交，文件回到了 \(plan.target.prefix(7)) 时的样子。\(pushed)⌥⌘Z 可撤销。"
        }
    }

    /// Puts one file in the work tree back to how a commit left it (`after`) or found it (`before`).
    func restoreFile(_ path: String, from commit: String, side: GitRepository.RestoreSide) {
        guard let repository else { return }
        if editorWorkspace?.hasUnsavedChanges == true {
            report(FolmiFailure(message: "编辑器里还有没保存的改动。先保存，再恢复文件。"), title: "仍有编辑草稿"); return
        }
        let title = "恢复 \((path as NSString).lastPathComponent)"
        mutateUndoable(title, capture: { try await repository.captureWorktree([path]) }) {
            try await repository.restoreFile(path, from: commit, side: side)
            return "\(path) 已恢复成 \(commit.prefix(7)) \(side == .after ? "提交后" : "提交前")的样子，在工作区里，看过再收下。⌥⌘Z 可撤销。"
        }
    }

    func createBranch(_ name: String, at id: String) {
        guard let repository, let state = snapshot else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        mutateUndoable("新建分支 \(trimmed)") {
            try await repository.createBranch(trimmed, at: id, expectedFingerprint: state.fingerprint)
            return (.ref(ref: "refs/heads/" + trimmed, restore: nil, current: id),
                    "已从 \(id.prefix(7)) 新建分支 \(trimmed)（没有切换过去）。")
        }
    }

    /// Moves the history selection by `offset` rows.
    func moveCommitSelection(by offset: Int, in commits: [CommitNode]? = nil) {
        let commits = commits ?? history
        guard !commits.isEmpty else { return }
        let current = selectedCommitID.flatMap { id in commits.firstIndex { $0.id == id } } ?? -1
        let next = min(commits.count - 1, max(0, current + offset))
        guard commits[next].id != selectedCommitID else { return }
        let id = commits[next].id
        Task { await selectCommit(id) }
    }
}

/// Which branches the history graph shows: 当前, 全部 or 自选.
enum HistoryBranchMode: String, CaseIterable {
    case focus, all, custom

    init(_ scope: GitRepository.HistoryScope) {
        switch scope {
        case .allBranches: self = .all
        case .focus, .currentBranch: self = .focus
        case .refs: self = .custom
        }
    }

    static func scope(saved: String?, refs: [String]) -> GitRepository.HistoryScope {
        switch HistoryBranchMode(rawValue: saved ?? "") {
        case .all: return .allBranches
        case .custom where !refs.isEmpty: return .refs(refs)
        default: return .focus
        }
    }
}
