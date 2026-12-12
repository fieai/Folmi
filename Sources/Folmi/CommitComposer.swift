import AppKit
import FolmiCore

/// A preview shares the sidebar's real selection. Returning takes the user back to their original review or editor.
struct CommitPreviewOrigin {
    let content: FolmiContent
    let area: ChangeArea
    let path: String?
    let selection: Set<String>
    let lines: [String: Set<Int>]
    let fingerprint: String
    let search: String
    var unreviewedJump: UUID?
}

extension FolmiModel {
    /// One composer for both the change list and review completion, sharing the same draft.
    func prepareCommitComposer() {
        showSideTab(.changes)
        showCommitComposer = true
        previewCommit(in: .staged)
        focusPane(.changes)
        paneFocusRequest = PaneFocusRequest(pane: .changes, prefersCommitEditor: true)
    }

    func commitPreviewFiles(in group: ChangeArea) -> [FileChange] {
        files(in: group).filter { !$0.isConflict }
    }

    /// Normal navigation keeps the previous diff visible while loading. A preview must never show it under a new scope.
    var commitPreviewDiff: FileDiff? {
        guard commitPreviewOrigin != nil, !diffLoading, let diff = fileDiff, diff.area == area,
              diff.file.id == selectedFileID, diff.snapshotFingerprint == snapshot?.fingerprint else { return nil }
        return diff
    }

    var commitPreviewHunkID: String? {
        guard commitPreviewOrigin?.unreviewedJump != nil, let diff = commitPreviewDiff, diff.area == .staged else { return nil }
        let keys = reviewKeys(diff)
        return diff.hunks.first { !reviewLedger.containsAll(ReviewProgress.hunkKeys($0, in: keys)) }?.id
    }

    /// A partial file stays selected when switching from HEAD → index to index → disk.
    func previewCommit(in group: ChangeArea, path: String? = nil, revealUnreviewed: Bool = false) {
        guard showCommitComposer, !busy, let snapshot else { return }
        let files = commitPreviewFiles(in: group)
        if let path, !files.contains(where: { $0.path == path }) { return }
        let preferred = files.first { $0.id == selectedFileID }
        let target = path ?? preferred?.path ?? files.first?.path
        var origin = commitPreviewOrigin ?? CommitPreviewOrigin(content: content, area: area, path: selectedFileID,
            selection: selectedFileIDs, lines: diffLoading ? [:] : selectedLines, fingerprint: snapshot.fingerprint, search: fileSearch)
        origin.unreviewedJump = revealUnreviewed ? UUID() : nil
        if !paneLayout.isShown(.editor) { paneLayout.focus(.editor) }
        if let target, !fileSearch.isEmpty, !target.localizedCaseInsensitiveContains(fileSearch) { fileSearch = "" }
        selectFiles(target.map { Set([$0]) } ?? [], in: group)
        commitPreviewOrigin = origin
    }

    func closeCommitPreview() {
        guard let origin = commitPreviewOrigin, !busy else { return }
        commitPreviewOrigin = nil
        if fileSearch.isEmpty { fileSearch = origin.search }
        if origin.selection.isEmpty, let path = origin.path {
            targetDiff(path: path)
        } else {
            let available = files(in: origin.area).filter { origin.selection.contains($0.id) }
            let lines = snapshot?.fingerprint == origin.fingerprint ? origin.lines : [:]
            selectFiles(Set(available.map(\.id)), in: origin.area, restoringLines: lines)
        }
        content = origin.content
        if origin.content == .allChanges { Task { await loadAllChanges() } }
    }

    /// The first press reveals the draft; an unseen generated message must never be committed by a shortcut.
    func handleCommitShortcut() {
        guard hasSnapshot, !busy else { return }
        guard showCommitComposer, paneLayout.sideTab == .changes, paneLayout.isShown(.changes) else {
            prepareCommitComposer()
            return
        }
        guard canCommit else { NSSound.beep(); return }
        commit()
    }
}
