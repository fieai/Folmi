import AppKit
import Foundation
import FolmiCore
import SwiftUI

/// Selecting changed files, reading their diffs, and staging or unstaging files, hunks and lines.
extension FolmiModel {
    func selectFile(_ file: FileChange) { selectFiles([file.id]) }

    func selectFiles(_ ids: Set<String>, in newArea: ChangeArea? = nil, restoringLines: [String: Set<Int>] = [:]) {
        guard !busy else { return }
        if let newArea, newArea != area { area = newArea }
        prefetchTaskValue?.cancel()
        reviewCommentReveal = nil
        diffSwitchStart = .now; PerfLog.resetBodies()
        let files = filesInArea.filter { ids.contains($0.id) }
        selectedFileIDs = ids; selectedFileID = files.first?.id; content = .diff
        scheduleSave()
        // Already read (prefetched or seen before): shown in the same update as the selection, one render instead of two.
        let cached = files.compactMap { cachedDiff($0, area: area) }
        if !files.isEmpty, cached.count == files.count {
            diffRequest = UUID(); diffLoading = false; selectedLines = restoringLines
            fileDiffs = cached; fileDiff = cached.first
            finishDiffSwitch(detail: "\(cached[0].file.path) cached")
            prefetchNeighbours(of: selectedFileID)
            return
        }
        queueDiffUpdate(restoringLines: restoringLines)
    }

    /// The review page's current change, mirrored in the change list without leaving the page: the row of the file
    /// being reviewed is the selected one, and the 差异 tab behind it shows that file.
    func followReview(_ diff: FileDiff) {
        guard content == .allChanges, area != diff.area || selectedFileIDs != [diff.file.id] || selectedFileID != diff.file.id else { return }
        if area != diff.area { area = diff.area; scheduleSave() }
        selectedFileIDs = [diff.file.id]; selectedFileID = diff.file.id
        // The page's diff is current: no read, and a read still under way must not land over it.
        diffRequest = UUID(); diffLoading = false; selectedLines = [:]
        fileDiffs = [diff]; fileDiff = diff
    }

    func setArea(_ newArea: ChangeArea) {
        guard !busy else { return }
        reviewCommentReveal = nil
        area = newArea; selectedFileID = nil; selectedFileIDs = []
        queueDiffUpdate()
        scheduleSave()
    }

    func queueDiffUpdate(restoringLines: [String: Set<Int>] = [:]) {
        let request = UUID(), fingerprint = snapshot?.fingerprint
        diffRequest = request
        diffLoading = true
        Task {
            guard diffRequest == request else { return }
            await updateDiff(request: request)
            // The old diff may still be visible during a cache miss. Restore only on the request that replaced it.
            if !restoringLines.isEmpty, diffRequest == request, !fileDiffs.isEmpty, snapshot?.fingerprint == fingerprint {
                selectedLines = restoringLines
            }
        }
    }

    func updateDiff(keepingSelection: Bool = false, request: UUID = UUID()) async {
        let selectionStart = ContinuousClock.now
        if let start = diffSwitchStart { PerfLog.interval("switch.taskStart", since: start) }
        diffRequest = request
        defer { if diffRequest == request { diffLoading = false } }
        let previous = keepingSelection
            ? Dictionary(fileDiffs.map { ($0.file.path, $0.rawPatch) }, uniquingKeysWith: { first, _ in first }) : [:]
        // The previous diff stays on screen until the new one is ready (usually from the cache, at once): no blank frame.
        if !keepingSelection { selectedLines = [:] }
        let candidates = commitPreviewOrigin == nil ? filesInArea : commitPreviewFiles(in: area)
        var files = selectedFileIDs.isEmpty ? [] : candidates.filter { selectedFileIDs.contains($0.id) }
        if files.isEmpty {
            // An explicitly opened clean file must not silently show another file's diff.
            if commitPreviewOrigin == nil, let target = selectedFileID, !candidates.contains(where: { $0.id == target }) {
                selectedFileIDs = []
                selectedLines = [:]; fileDiff = nil; fileDiffs = []; return
            }
            if let first = candidates.first { files = [first] }
        }
        selectedFileIDs = Set(files.map(\.id))
        selectedFileID = files.first?.id
        PerfLog.spend("diff.selection", since: selectionStart)
        guard repository != nil else { return }
        guard files.count <= 50 else {
            fileDiff = nil; fileDiffs = []
            report(FolmiFailure(message: "一次最多查看 50 个文件，请缩小选择。"), title: "选择过多")
            return
        }
        if files.isEmpty { fileDiff = nil; fileDiffs = []; return }
        let requestedArea = area
        if fileDiff?.area != requestedArea || files.map(\.id) != fileDiffs.map(\.file.id) { diffLoading = true }
        do {
            var results: [FileDiff] = []
            for file in files {
                let result = try await displayDiff(file, area: requestedArea)
                guard diffRequest == request, area == requestedArea else { return }
                results.append(result)
            }
            if keepingSelection {
                let unchanged = Set(results.filter { previous[$0.file.path] == $0.rawPatch }.map(\.file.path))
                selectedLines = selectedLines.filter { unchanged.contains($0.key) }
            }
            fileDiffs = results; fileDiff = results.first
            if diffSwitchStart != nil {
                let detail = results.first.map { "\($0.file.path) \($0.rawPatch.utf8.count)B" } ?? ""
                finishDiffSwitch(detail: detail)
            }
            prefetchNeighbours(of: selectedFileID)
        } catch {
            guard diffRequest == request else { return }
            fileDiff = nil; fileDiffs = []
            report(error, title: "读取差异失败")
        }
    }

    private func finishDiffSwitch(detail: String) {
        guard let start = diffSwitchStart else { return }
        diffSwitchStart = nil
        guard PerfLog.enabled else { return }
        let published = ContinuousClock.now
        PerfLog.interval("switch.diffData", since: start, detail: detail)
        PerfLog.afterFrame {
            PerfLog.interval("switch.diffFrameAfterData", since: published, detail: detail)
            PerfLog.interval("switch.diffFrame", since: start, detail: detail)
        }
    }

    func toggleLine(_ id: Int, in diff: FileDiff) {
        guard !busy, diff.isPartialSupported else { return }
        if selectedLines[diff.file.path, default: []].contains(id) { selectedLines[diff.file.path]?.remove(id) }
        else { selectedLines[diff.file.path, default: []].insert(id) }
    }

    func stageSelectedFile() { if let file = selectedFile { stageFile(file) } }

    func stageFile(_ file: FileChange) { stageFile(file, succeeded: nil) }
    func stageFile(_ file: FileChange, succeeded: (() -> Void)?, after: (() -> Void)? = nil) {
        guard let repository, let state = snapshot else { return }
        let paths = [file.path] + (file.originalPath.map { [$0] } ?? [])
        let added = KeyBox()
        mutateUndoable("暂存 \(file.path)", capture: { try await repository.captureIndex(paths) },
                       succeeded: { [weak self] in self?.markStaged(added.keys); succeeded?() }, after: after) { [weak self] in
            let before = await self?.stagedLineKeys(paths: paths, before: state) ?? []
            try await repository.stage(file, expectedFingerprint: state.fingerprint)
            added.keys = (await self?.stagedLineKeys(paths: paths) ?? []).subtracting(before)
            return file.path
        }
    }

    func unstageSelectedFile() { if let file = selectedFile { unstageFile(file) } }

    func unstageFile(_ file: FileChange) { unstageFile(file, succeeded: nil) }
    func unstageFile(_ file: FileChange, succeeded: (() -> Void)?) {
        guard let repository, let state = snapshot else { return }
        let paths = [file.path] + (file.originalPath.map { [$0] } ?? [])
        mutateUndoable("取消暂存 \(file.path)", capture: { try await repository.captureIndex(paths) }, succeeded: succeeded) {
            try await repository.unstage(file, expectedFingerprint: state.fingerprint); return file.path
        }
    }

    /// Several files in one step (and one undo): the selected rows, or a whole group.
    func stageFiles(_ files: [FileChange]) {
        stageFiles(files, succeeded: nil, after: nil)
    }

    func stageFiles(_ files: [FileChange], succeeded: (() -> Void)?, after: (() -> Void)?) {
        guard let repository, let state = snapshot else { return }
        let files = files.filter(\.hasWorking)
        if files.count == 1 { stageFile(files[0], succeeded: succeeded, after: after); return }
        guard !files.isEmpty else { return }
        let paths = files.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        let added = KeyBox()
        mutateUndoable("暂存 \(files.count) 个文件", capture: { try await repository.captureIndex(paths) },
                       succeeded: { [weak self] in self?.markStaged(added.keys); succeeded?() }, after: after) { [weak self] in
            let before = await self?.stagedLineKeys(paths: paths, before: state) ?? []
            try await repository.stage(files, expectedFingerprint: state.fingerprint)
            added.keys = (await self?.stagedLineKeys(paths: paths) ?? []).subtracting(before)
            return files.map(\.path).joined(separator: "\n")
        }
    }

    func unstageFiles(_ files: [FileChange]) {
        guard let repository, let state = snapshot else { return }
        let files = files.filter(\.hasStaged)
        if files.count == 1 { unstageFile(files[0]); return }
        guard !files.isEmpty else { return }
        let paths = files.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        mutateUndoable("取消暂存 \(files.count) 个文件", capture: { try await repository.captureIndex(paths) }) {
            try await repository.unstage(files, expectedFingerprint: state.fingerprint); return files.map(\.path).joined(separator: "\n")
        }
    }

    /// The selected rows of the current group: staged when they are in 工作区, unstaged when in 暂存区.
    func toggleStageSelectedFiles() {
        let files = filesInArea.filter { selectedFileIDs.contains($0.id) }
        if area == .working { stageFiles(files) } else { unstageFiles(files) }
    }

    func stageAll() { stageFiles(snapshot?.files.filter(\.hasWorking) ?? []) }
    func unstageAll() { unstageFiles(snapshot?.files.filter(\.hasStaged) ?? []) }

    func applyHunk(_ hunk: DiffHunk, in diff: FileDiff) { apply(hunk, diff: diff, selected: nil) }

    func applySelectedLines(_ hunk: DiffHunk, in diff: FileDiff) {
        let allowed = Set(hunk.lines.filter { $0.kind == .addition || $0.kind == .deletion }.map(\.id))
        let selected = (selectedLines[diff.file.path] ?? []).intersection(allowed)
        if !selected.isEmpty { apply(hunk, diff: diff, selected: selected) }
    }

    func apply(_ hunk: DiffHunk, diff: FileDiff, selected: Set<Int>?, succeeded: (() -> Void)? = nil) {
        guard let repository, let state = snapshot, diff.isPartialSupported else { return }
        let title = diff.area == .working ? "暂存\(selected == nil ? "整块" : "选定行")" : "取消\(selected == nil ? "整块" : "选定行")暂存"
        let path = diff.file.path, staging = diff.area == .working
        let added = KeyBox()
        mutateUndoable("\(title) · \(path)", capture: { try await repository.captureIndex([path]) },
                       succeeded: { [weak self] in self?.markStaged(added.keys); succeeded?() }) { [weak self] in
            let before = staging ? await self?.stagedLineKeys(paths: [path], before: state) ?? [] : []
            try await repository.apply(diff: diff, hunkID: hunk.id, selectedLineIDs: selected)
            if staging { added.keys = (await self?.stagedLineKeys(paths: [path]) ?? []).subtracting(before) }
            return "\(path)\n\(hunk.header)"
        }
    }

    /// Loads both areas for every changed file, publishing as it goes so a large change set shows its first files quickly.
    func loadAllChanges() async {
        guard let repository, let state = snapshot else { return }
        if let load = allChangesLoad, load.repository === repository, load.fingerprint == state.fingerprint {
            await load.task.value
            return
        }
        // Navigation and refresh can ask for the same snapshot before either has received a batch.
        // Join those requests so every caller observes the completed list when it resumes.
        allChangesLoad?.task.cancel()
        let request = UUID()
        allChangesRequest = request
        allChangesLoading = true
        let task = Task {
            defer {
                if allChangesRequest == request {
                    allChangesLoading = false
                    allChangesLoad = nil
                }
            }
            await readAllChanges(repository: repository, state: state, request: request)
        }
        allChangesLoad = (repository, state.fingerprint, task)
        await task.value
    }

    private func readAllChanges(repository: GitRepository, state: RepositorySnapshot, request: UUID) async {
        guard allChangesRequest == request, self.repository === repository, snapshot?.fingerprint == state.fingerprint else { return }
        let openTrace = PerfLog.uiTrace(for: "allChanges.open")
        let refreshTrace = PerfLog.matchesUIRefresh(state) ? PerfLog.uiTrace(for: "allChanges.refreshFrame") : nil
        let trace = openTrace ?? refreshTrace
        let prepareStarted = ContinuousClock.now
        let previous = allChanges
        let wanted = files(in: .staged).map { ($0, ChangeArea.staged) } + files(in: .working).map { ($0, ChangeArea.working) }
        // Riskier files first (secrets, deleted tests, dependencies…), so 逐个验收 starts where a look matters most.
        let ranked = ReviewRiskRules.ordered(wanted) { ReviewRiskRules.pathRisk($0.0, area: $0.1).level }
        let limited = Array(ranked.prefix(Self.allChangesFileLimit))
        PerfLog.uiPhase(trace, "prepare", since: prepareStarted, detail: "files=\(limited.count)")
        var results: [FileDiff] = []
        var failed = 0
        var offset = 0
        while offset < limited.count {
            guard allChangesRequest == request, self.repository === repository, snapshot?.fingerprint == state.fingerprint else { return }
            let batchTrace = offset == 0 ? trace : refreshTrace
            let batchStarted = ContinuousClock.now
            let end = min(limited.count, offset == 0 ? 8 : offset + 32)
            let batch = limited[offset..<end]
            var loaded: [String: FileDiff] = [:]
            for (file, area) in batch {
                loaded[area.rawValue + "\0" + file.path] = cachedDiff(file, area: area)
            }
            for area in ChangeArea.allCases {
                let misses = batch.filter { file, candidate in
                    area == candidate && loaded[area.rawValue + "\0" + file.path] == nil
                }.map(\.0)
                if misses.isEmpty { continue }
                let probe = batchTrace.map { _ in PerfLog.ReadProbe() }
                let diffs = try? await repository.diffs(for: misses, area: area, snapshotFingerprint: state.fingerprint,
                                                       report: probe?.reporter)
                if let timing = probe?.durations {
                    let detail = "offset=\(offset) area=\(area.rawValue) files=\(misses.count)"
                    PerfLog.uiPhase(batchTrace, "gitRead", elapsed: timing.git, detail: detail)
                    PerfLog.uiPhase(batchTrace, "diffParse", elapsed: timing.parse, detail: detail)
                }
                guard allChangesRequest == request, self.repository === repository, snapshot?.fingerprint == state.fingerprint else { return }
                for diff in diffs?.values ?? [:].values {
                    storeDiff(diff, fingerprint: state.fingerprint)
                    loaded[area.rawValue + "\0" + diff.file.path] = diff
                }
            }
            for (file, area) in batch {
                if let diff = loaded[area.rawValue + "\0" + file.path] { results.append(diff) }
                else { failed += 1 }
            }
            PerfLog.uiPhase(batchTrace, "batch", since: batchStarted, detail: "offset=\(offset) files=\(batch.count)")
            offset = end
            if previous.isEmpty, offset < limited.count {
                let firstPublication = allChanges.isEmpty && !results.isEmpty
                PerfLog.uiPublished(openTrace)
                allChanges = results
                if firstPublication {
                    // Let the first rows reach the window before another batch can invalidate their layout.
                    await withCheckedContinuation { continuation in PerfLog.afterFrame { continuation.resume() } }
                }
            }
        }
        // Pin unseen staged changes, then use the full diff to rank risk within each group.
        let rankStarted = ContinuousClock.now
        let ordered = ReviewRiskRules.ordered(results, pin: { $0.area == .staged && !isFileSeen($0) }) {
            ReviewRiskRules.assess($0).level
        }
        PerfLog.uiPhase(refreshTrace ?? (limited.count <= 8 ? openTrace : nil), "rank", since: rankStarted)
        PerfLog.uiPublished(trace)
        allChanges = ordered
        // Selections only survive while their file's diff is unchanged; line IDs of a new diff mean different lines.
        let selection = allChangesSelection
        if !selection.isEmpty {
            let patches = Dictionary(previous.lazy.filter { selection[$0.allChangesKey] != nil }
                .map { ($0.allChangesKey, $0.rawPatch) }, uniquingKeysWith: { first, _ in first })
            let unchanged = Set(results.lazy.filter { patches[$0.allChangesKey] == $0.rawPatch }.map(\.allChangesKey))
            allChangesSelection = selection.filter { unchanged.contains($0.key) && !$0.value.isEmpty }
        }
        var notes: [String] = []
        if wanted.count > limited.count { notes.append("只显示前 \(limited.count) 个文件差异，共 \(wanted.count) 个；其余请在「差异」里按文件查看。") }
        if failed > 0 { notes.append("\(failed) 个文件在读取时发生变化或读取失败，刷新后会重新读取。") }
        allChangesNotice = notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    func toggleAllChangesLine(_ id: Int, in diff: FileDiff) {
        guard !busy, diff.isPartialSupported else { return }
        let key = diff.allChangesKey
        if allChangesSelection[key, default: []].contains(id) { allChangesSelection[key]?.remove(id) }
        else { allChangesSelection[key, default: []].insert(id) }
    }

    func clearAllChangesSelection() { allChangesSelection = [:] }

    /// Selected changed lines of one hunk on the all-changes page.
    func allChangesSelected(in hunk: DiffHunk, of diff: FileDiff) -> Set<Int> {
        let allowed = Set(hunk.lines.filter { $0.kind == .addition || $0.kind == .deletion }.map(\.id))
        return (allChangesSelection[diff.allChangesKey] ?? []).intersection(allowed)
    }

    func applyAllChangesSelection(_ hunk: DiffHunk, in diff: FileDiff) {
        let selected = allChangesSelected(in: hunk, of: diff)
        if !selected.isEmpty { apply(hunk, diff: diff, selected: selected) }
    }
}

/// What a staging step added to the index, handed from the Git work to its success handler.
final class KeyBox { var keys: Set<String> = [] }
