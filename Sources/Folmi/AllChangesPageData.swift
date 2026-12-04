import FolmiCore
import Foundation

/// Each published diff batch has its own index. Cursor, hover and selection changes reuse it.
@MainActor
final class AllChangesPageData {
    let diffs: [FileDiff]
    let keys: [String]
    let fingerprints: [String]
    let byKey: [String: FileDiff]
    private let offsets: [String: Int]
    private let markerUnit: Double
    private var navigation: (collapsed: Set<String>, stops: [AllChangesNavigator.Stop])?
    private var progress: (revision: UInt64, value: Progress)?
    private var markers: (root: URL?, revision: UInt64, value: [ReviewMarker])?

    struct Progress {
        var tally = ReviewTally()
        var seenHunks: [String: Set<String>] = [:]
        var seenFiles: Set<String> = []
    }

    init(_ diffs: [FileDiff]) {
        self.diffs = diffs
        keys = diffs.map(\.allChangesKey)
        fingerprints = diffs.map(\.fingerprint)
        byKey = Dictionary(zip(keys, diffs), uniquingKeysWith: { first, _ in first })
        var positions: [String: Int] = [:]
        var total = 0
        for (key, diff) in zip(keys, diffs) {
            positions[key] = total
            total += max(1, diff.hunks.count)
        }
        offsets = positions
        markerUnit = 1 / Double(max(1, total))
    }

    func stops(collapsed: Set<String>) -> [AllChangesNavigator.Stop] {
        if let navigation, navigation.collapsed == collapsed { return navigation.stops }
        let stops = AllChangesNavigator.stops(diffs, collapsed: collapsed)
        navigation = (collapsed, stops)
        return stops
    }

    func reviewProgress(ledger: ReviewLedger, revision: UInt64) -> Progress {
        if let progress, progress.revision == revision { return progress.value }
        var result = Progress()
        if ledger.keys.isEmpty {
            result.tally = ReviewTally.make(diffs, ledger: ledger)
            progress = (revision, result)
            return result
        }
        for (key, diff) in zip(keys, diffs) {
            if let fileKey = ReviewProgress.fileKey(diff) {
                result.tally.hunks += 1
                if ledger.contains(fileKey) {
                    result.tally.seen += 1
                    result.seenFiles.insert(key)
                }
                continue
            }
            let staged = diff.area == .working ? byKey["staged:" + diff.file.path] : nil
            let lineKeys = ReviewKeyCache.keys(diff, staged: staged)
            var seen: Set<String> = []
            for hunk in diff.hunks {
                let keys = ReviewProgress.hunkKeys(hunk, in: lineKeys)
                guard !keys.isEmpty else { continue }
                result.tally.hunks += 1
                if ledger.containsAll(keys) { seen.insert(hunk.id); result.tally.seen += 1 }
            }
            if seen.count == diff.hunks.count { result.seenFiles.insert(key) }
            if !seen.isEmpty { result.seenHunks[key] = seen }
        }
        progress = (revision, result)
        return result
    }

    func reviewMarkers(root: URL?, revision: UInt64, comments: [String: [ReviewComment]]) -> [ReviewMarker] {
        if let markers, markers.root == root, markers.revision == revision { return markers.value }
        var result: [ReviewMarker] = []
        for (key, file) in zip(keys, diffs) {
            let offset = offsets[key, default: 0]
            if ReviewRiskRules.assess(file).level == .high {
                result.append(ReviewMarker(id: .file(key, hunkID: nil, comment: nil), position: position(offset),
                                           token: .removed, title: "高风险 · \(file.file.path)"))
            }
            for comment in comments[key, default: []] where !comment.outdated && !comment.isReaderComment {
                let hunk = comment.hunkID(in: file)
                let withinFile = hunk.flatMap { id in file.hunks.firstIndex { $0.id == id } } ?? 0
                result.append(ReviewMarker(id: .file(key, hunkID: hunk, comment: comment.id), position: position(offset + withinFile),
                                           token: .modified, title: "评论 · \(comment.reference)"))
            }
        }
        markers = (root, revision, result)
        return result
    }

    func searchMarkers(_ hits: [DiffSearchHit]) -> [ReviewMarker] {
        var hunkPositions: [String: [String: Int]] = [:]
        return hits.enumerated().compactMap { index, hit in
            guard let file = byKey[hit.fileKey], let offset = offsets[hit.fileKey] else { return nil }
            if hunkPositions[hit.fileKey] == nil {
                hunkPositions[hit.fileKey] = Dictionary(uniqueKeysWithValues: file.hunks.enumerated().map { ($0.element.id, $0.offset) })
            }
            let withinFile = hit.hunkID.flatMap { hunkPositions[hit.fileKey]?[$0] } ?? 0
            return ReviewMarker(id: .match(index), position: position(offset + withinFile),
                                token: .accent, title: "第 \(index + 1) 项 · \(file.file.path)")
        }
    }

    private func position(_ offset: Int) -> Double { (Double(offset) + 0.5) * markerUnit }
}

@MainActor
final class AllChangesPages {
    private var full: (revision: UInt64, page: AllChangesPageData)?
    private var scoped: (paths: [String], page: AllChangesPageData)?

    func page(revision: UInt64, diffs: [FileDiff], paths: [String]? = nil) -> AllChangesPageData {
        if full?.revision != revision {
            full = (revision, AllChangesPageData(diffs))
            scoped = nil
        }
        guard let paths else { return full!.page }
        if let scoped, scoped.paths == paths { return scoped.page }
        let included = Set(paths)
        let page = AllChangesPageData(diffs.filter { included.contains($0.file.path) })
        scoped = (paths, page)
        return page
    }
}

extension FolmiModel {
    var allChangesPage: AllChangesPageData {
        allChangesPages.page(revision: allChangesRevision, diffs: allChanges)
    }

    var visibleAllChangesPage: AllChangesPageData {
        let paths = turnFilter.flatMap { id in aiBatches.first { $0.id == id }?.paths }
        return allChangesPages.page(revision: allChangesRevision, diffs: allChanges, paths: paths)
    }

    func reviewProgress(in page: AllChangesPageData) -> AllChangesPageData.Progress {
        page.reviewProgress(ledger: reviewLedger, revision: reviewLedgerRevision)
    }

    func reviewMarkers(in page: AllChangesPageData) -> [ReviewMarker] {
        page.reviewMarkers(root: repositoryURL, revision: reviewCommentsRevision, comments: currentReviewCommentsByFile)
    }
}
