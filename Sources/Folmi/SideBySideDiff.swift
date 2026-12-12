import AppKit
import SwiftUI
import FolmiCore

enum DiffLayout: String, Codable, CaseIterable {
    case automatic, sideBySide, unified

    var title: String {
        switch self {
        case .automatic: "自动"
        case .sideBySide: "并排"
        case .unified: "统一"
        }
    }

    func usesUnified(width: CGFloat) -> Bool {
        // Each side needs space for the gutter and about 45 columns of code.
        self == .unified || (self == .automatic && width < 820)
    }
}

struct DiffLayoutPicker: View {
    @Bindable var model: FolmiModel

    var body: some View {
        ThemedSegmented(options: DiffLayout.allCases.map { ($0, $0.title) }, selection: $model.diffLayout)
            .controlSize(.small)
            .help("自动：按差异区宽度选择并排或统一")
    }
}

/// A bounded, display-only projection. Original patches and selection IDs stay
/// untouched, and any omitted content disables partial operations for the file.
enum SideBySideDisplayBudget {
    /// Rows are drawn by an AppKit canvas that only paints what is visible, so the cap only guards memory.
    static let maximumRows = 100_000
    static let maximumLineUTF16 = 4_096

    struct HunkSection: Identifiable {
        let hunk: DiffHunk
        let rows: [AlignedDiffRow]
        let leadingGap: DiffContextGap?
        var id: String { hunk.id }
    }

    struct Plan {
        let sections: [HunkSection]
        let untrackedRows: [AlignedDiffRow]
        let fallbackText: String
        let rowsLimited: Bool
        let textLimited: Bool
        let partialAllowed: Bool
        var maximumRows = SideBySideDisplayBudget.maximumRows
        var displayedRowCount: Int { sections.reduce(0) { $0 + $1.rows.count } + untrackedRows.count }
        var isLimited: Bool { rowsLimited || textLimited }
        var notice: String? {
            guard isLimited else { return nil }
            return "预览上限：每文件最多 \(maximumRows) 行、每行最多 4096 个 UTF-16 单元。部分内容已省略；此文件的选行和整块操作已停用，请使用整文件操作或编辑器查看。"
        }
    }

    private struct CachedPlan {
        let plan: Plan
        let bytes: Int
        var lastUse: UInt64
    }
    @MainActor private static var cache: [String: CachedPlan] = [:]
    @MainActor private static var cacheBytes = 0
    @MainActor private static var cacheClock: UInt64 = 0
    private static let cacheByteLimit = 48 * 1024 * 1024

    /// The view re-renders on every selection click; aligning a large hunk again each time would stall it.
    @MainActor static func cachedPlan(for diff: FileDiff) -> Plan {
        let key = diff.area.rawValue + "\0" + diff.file.path + "\0" + diff.fingerprint
        cacheClock &+= 1
        if let cached = cache[key] {
            cache[key]?.lastUse = cacheClock
            return cached.plan
        }
        let plan = plan(for: diff)
        // Sections keep their source hunk alongside the aligned rows, even for a shortened preview.
        let sourceLines = plan.sections.reduce(0) { $0 + $1.hunk.lines.count }
        let bytes = plan.displayedRowCount * MemoryLayout<AlignedDiffRow>.stride +
            sourceLines * MemoryLayout<DiffLine>.stride + plan.sections.count * MemoryLayout<HunkSection>.stride +
            diff.rawPatch.utf8.count + plan.fallbackText.utf8.count
        guard bytes <= cacheByteLimit else { return plan }
        while cache.count >= FolmiModel.allChangesFileLimit + 20 || cacheBytes + bytes > cacheByteLimit {
            guard let oldest = cache.min(by: { $0.value.lastUse < $1.value.lastUse }) else { break }
            cacheBytes -= oldest.value.bytes
            cache.removeValue(forKey: oldest.key)
        }
        cache[key] = CachedPlan(plan: plan, bytes: bytes, lastUse: cacheClock)
        cacheBytes += bytes
        return plan
    }

    static func plan(for diff: FileDiff, maximumRows: Int = maximumRows) -> Plan {
        var sections: [HunkSection] = []
        var untrackedRows: [AlignedDiffRow] = []
        var fallbackText = ""
        var rowsLimited = false
        var textLimited = false
        var remaining = maximumRows

        if !diff.hunks.isEmpty {
            for hunk in diff.hunks {
                guard remaining > 0, sections.count < maximumRows else {
                    rowsLimited = true
                    break
                }
                let bounded = boundedHunk(hunk, maximumRows: remaining)
                rowsLimited = rowsLimited || bounded.limited
                textLimited = textLimited || clippedText(hunk.header).limited
                for row in bounded.rows {
                    if let old = row.old { textLimited = textLimited || clippedText(old.line.text).limited }
                    if let new = row.new { textLimited = textLimited || clippedText(new.line.text).limited }
                }
                let leading = DiffContextGap(after: sections.last?.rows.last, before: bounded.rows.first)
                sections.append(HunkSection(hunk: hunk, rows: bounded.rows, leadingGap: leading))
                remaining -= bounded.rows.count
                if bounded.limited { break }
            }
        } else {
            // Do not components(separatedBy:) a 1 MiB file with a million empty
            // lines. Only materialize the bounded prefix of display lines.
            let preview = boundedText(diff.rawPatch, maximumRows: maximumRows)
            rowsLimited = preview.rowsLimited
            textLimited = preview.textLimited
            if diff.file.isUntracked, diff.notice?.contains("二进制") != true {
                untrackedRows = preview.lines.enumerated().map { position, text in
                    AlignedDiffRow(id: position, old: nil,
                                   new: AlignedDiffCell(line: DiffLine(id: position, text: text, kind: .addition), lineNumber: position + 1))
                }
            } else { fallbackText = preview.lines.joined(separator: "\n") }
        }

        return Plan(sections: sections, untrackedRows: untrackedRows, fallbackText: fallbackText,
                    rowsLimited: rowsLimited, textLimited: textLimited,
                    partialAllowed: diff.isPartialSupported && !rowsLimited && !textLimited, maximumRows: maximumRows)
    }

    /// Returns valid Unicode and includes the ellipsis in the UTF-16 budget.
    static func clippedText(_ text: String) -> (text: String, limited: Bool) {
        func clip(_ input: String) -> (String, Bool) {
            var units = Array(input.utf16.prefix(maximumLineUTF16 + 1))
            guard units.count > maximumLineUTF16 else { return (input, false) }
            units = Array(units.prefix(maximumLineUTF16 - 1))
            if let last = units.last, (0xD800...0xDBFF).contains(last) { units.removeLast() }
            return (String(decoding: units, as: UTF16.self) + "…", true)
        }
        let first = clip(text)
        let expanded = clip(first.0.replacingOccurrences(of: "\t", with: "    "))
        return (expanded.0, first.1 || expanded.1)
    }

    private static func boundedHunk(_ hunk: DiffHunk, maximumRows: Int) -> (rows: [AlignedDiffRow], limited: Bool) {
        // Each side contributes at most one source token to a rendered row.
        // Keep that many tokens per side, continuing to scan a long change block
        // so its first additions can still pair with its first deletions. Stop
        // at the next context boundary once either side fills the budget.
        var kept: [DiffLine] = []
        var oldTokens = 0, newTokens = 0
        var previous = DiffLineKind.context
        var limited = false
        scan: for line in hunk.lines {
            switch line.kind {
            case .context:
                guard oldTokens < maximumRows, newTokens < maximumRows else { limited = true; break scan }
                kept.append(line); oldTokens += 1; newTokens += 1
                previous = .context
            case .deletion:
                if oldTokens < maximumRows { kept.append(line); oldTokens += 1 } else { limited = true }
                previous = .deletion
            case .addition:
                if newTokens < maximumRows { kept.append(line); newTokens += 1 } else { limited = true }
                previous = .addition
            case .meta:
                if previous == .deletion {
                    if oldTokens < maximumRows { kept.append(line); oldTokens += 1 } else { limited = true }
                } else if previous == .addition {
                    if newTokens < maximumRows { kept.append(line); newTokens += 1 } else { limited = true }
                } else {
                    guard oldTokens < maximumRows, newTokens < maximumRows else { limited = true; break scan }
                    kept.append(line); oldTokens += 1; newTokens += 1
                }
            }
        }
        let projected = DiffHunk(id: hunk.id, header: hunk.header, lines: kept)
        let aligned = DiffAlignment.rows(in: projected)
        return (Array(aligned.prefix(maximumRows)), limited || aligned.count > maximumRows)
    }

    private static func boundedText(_ text: String, maximumRows: Int) -> (lines: [String], rowsLimited: Bool, textLimited: Bool) {
        var lines: [String] = []
        var cursor = text.startIndex
        var textLimited = false
        while cursor < text.endIndex, lines.count < maximumRows {
            let end = text[cursor...].firstIndex(of: "\n") ?? text.endIndex
            let clipped = clippedText(String(text[cursor..<end]))
            lines.append(clipped.text)
            textLimited = textLimited || clipped.limited
            cursor = end == text.endIndex ? end : text.index(after: end)
        }
        return (lines, cursor < text.endIndex, textLimited)
    }
}

struct SideBySideDiff: View {
    let diffs: [FileDiff]
    let selectedLines: [String: Set<Int>]
    let busy: Bool
    let onToggleLine: (Int, FileDiff) -> Void
    let onApplyHunk: (DiffHunk, FileDiff) -> Void
    let onApplySelection: (DiffHunk, FileDiff) -> Void
    let onStageFile: (FileChange) -> Void
    let onUnstageFile: (FileChange) -> Void
    let onEditFile: (String) -> Void
    var comments: [ReviewComment] = []
    var onComment: (String, DiffHunk, FileDiff) -> Void = { _, _, _ in }
    var onDeleteComment: (UUID) -> Void = { _ in }
    var onExplain: ((DiffHunk, FileDiff) -> Void)?
    var onHandToAgent: ((DiffHunk, FileDiff) -> Void)?
    var agentTitle = "agent"
    var layout: DiffLayout = .automatic
    var commentReveal: ReviewCommentReveal?
    var onEditPoint: ((DiffEditPoint, FileDiff) -> Void)?
    var editReveal: DiffEditReturn?
    var onDiscardHunk: ((DiffHunk, FileDiff, Set<Int>?) -> Void)?
    var discardBlocker: ((FileDiff) -> String?)?
    var inlineModel: FolmiModel?
    @Environment(\.folmiTheme) private var theme

    var body: some View {
        let _ = PerfLog.body("SideBySideDiff")
        let target = commentTarget
        let edit = editReveal.flatMap { origin in diffs.first(where: { $0.allChangesKey == origin.key }).map { (origin, $0) } }
        GeometryReader { geometry in
            let unified = layout.usesUnified(width: geometry.size.width)
            ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if target?.hunkID == nil, target != nil {
                        Label("当前差异预览里找不到这条评论对应的改动。", systemImage: "info.circle")
                            .themedFont(.caption, points: 10).foregroundStyle(.secondary).padding(10)
                            .id("review-comment-unavailable")
                    }
                    ForEach(diffs, id: \.file.path) { diff in
                        SideBySideFile(
                            diff: diff,
                            selected: selectedLines[diff.file.path] ?? [],
                            busy: busy,
                            columnWidth: max(180, (geometry.size.width - 1) / 2),
                            onToggleLine: onToggleLine,
                            onApplyHunk: onApplyHunk,
                            onApplySelection: onApplySelection,
                            onStageFile: onStageFile,
                            onUnstageFile: onUnstageFile,
                            onEditFile: onEditFile,
                            comments: comments.filter { $0.path == diff.file.path && $0.area == diff.area },
                            onComment: onComment,
                            onDeleteComment: onDeleteComment,
                            onExplain: onExplain,
                            onHandToAgent: onHandToAgent,
                            agentTitle: agentTitle,
                            anchorPrefix: diff.allChangesKey + "#",
                            revealedComment: target?.fileKey == diff.allChangesKey ? target?.note : nil,
                            unified: unified,
                            // One file on the page: a picture or document gets the page's height, not a fixed box.
                            previewHeight: diffs.count == 1 ? max(ChangePreview.defaultHeight, geometry.size.height - 170)
                                : ChangePreview.defaultHeight,
                            onEditPoint: onEditPoint,
                            editReveal: edit?.0.key == diff.allChangesKey ? edit?.0 : nil,
                            onEditRowAppeared: { anchor in
                                DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .center) }
                            },
                            onDiscardHunk: onDiscardHunk,
                            discardBlocker: discardBlocker?(diff),
                            inlineModel: inlineModel
                        )
                        .id(diff.allChangesKey)
                    }
                }
            }
            .task(id: target) {
                guard let target else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                let anchor = target.hunkID.map { target.fileKey + "#" + $0 } ?? "review-comment-unavailable"
                proxy.scrollTo(anchor, anchor: .top)
            }
            .task(id: edit.map { $0.0.id.uuidString + $0.1.fingerprint }) {
                guard let (origin, diff) = edit else { return }
                let hunk = origin.hunk(in: diff)
                let anchor = hunk.map { origin.key + "#" + $0.id } ?? origin.key
                proxy.scrollTo(anchor, anchor: .top)
                if origin.rowID(in: diff) != nil {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(origin.rowAnchor, anchor: .center)
                }
            }
            }
        }
        .background(Color.theme(theme, \.card))
    }

    private struct CommentTarget: Equatable {
        let requestID: UUID
        let commentID: UUID
        let fileKey: String
        let hunkID: String?
        var note: (id: UUID, hunkID: String)? { hunkID.map { (commentID, $0) } }
    }

    private var commentTarget: CommentTarget? {
        guard let reveal = commentReveal, let diff = diffs.first(where: reveal.matches),
              let comment = comments.first(where: { $0.id == reveal.comment.id && !$0.outdated }) else { return nil }
        let hunkID = comment.hunkID(in: diff).flatMap { id in
            SideBySideDisplayBudget.cachedPlan(for: diff).sections.contains { $0.id == id } ? id : nil
        }
        return CommentTarget(requestID: reveal.id, commentID: comment.id, fileKey: diff.allChangesKey, hunkID: hunkID)
    }
}

/// A distinct file view keeps repeated hunk identifiers in separate namespaces.
private struct FoldWhitespaceKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// 折叠空白改动: hunks that only change whitespace show as one line until opened.
    var foldWhitespaceHunks: Bool {
        get { self[FoldWhitespaceKey.self] }
        set { self[FoldWhitespaceKey.self] = newValue }
    }
}

/// The 折叠空白改动 switch beside 并排 / 统一.
struct WhitespaceFoldToggle: View {
    let model: FolmiModel
    var body: some View {
        Toggle("折叠空白改动", isOn: Binding(get: { model.foldWhitespace }, set: { model.foldWhitespace = $0 }))
            .toggleStyle(.checkbox).controlSize(.small).themedFont(.caption, points: 10)
            .help("只改了缩进、空格或换行的块收成一行；照样能看、能收下")
    }
}

struct DiffActionPreview: Equatable {
    // A nil hunk is a file action. An empty set means every changed line in the scope.
    let hunkID: String?
    let lineIDs: Set<Int>
}

struct SideBySideFile: View {
    let diff: FileDiff
    let selected: Set<Int>
    let busy: Bool
    let columnWidth: CGFloat
    let onToggleLine: (Int, FileDiff) -> Void
    let onApplyHunk: (DiffHunk, FileDiff) -> Void
    let onApplySelection: (DiffHunk, FileDiff) -> Void
    let onStageFile: (FileChange) -> Void
    let onUnstageFile: (FileChange) -> Void
    let onEditFile: (String) -> Void
    let comments: [ReviewComment]
    let onComment: (String, DiffHunk, FileDiff) -> Void
    let onDeleteComment: (UUID) -> Void
    /// The all-changes page draws its own sticky header.
    var showsHeader = true
    var allowsLineSelection = true
    var currentHunkID: String?
    /// Hunks already reviewed: drawn quieter, with a check.
    var seenHunkIDs: Set<String> = []
    /// "解释": asks the AI card about this hunk.
    var onExplain: ((DiffHunk, FileDiff) -> Void)?
    /// "交给 Codex": the hunk, or the lines picked in it, into the agent's composer.
    var onHandToAgent: ((DiffHunk, FileDiff) -> Void)?
    var agentTitle = "agent"
    /// The review page: ⏎ stages, so a hunk has no stage buttons, and 解释 / 评论 show only on the current hunk or
    /// under the pointer instead of on every hunk.
    var quietHunkActions = false
    /// Namespaces hunk scroll anchors when the same file appears as staged and unstaged.
    var anchorPrefix = ""
    var revealedComment: (id: UUID, hunkID: String)?
    /// Lets the all-changes page open a hunk's comment box from the keyboard; the hunk ID whose box is open.
    var commenting: Binding<String?>?
    /// A committed change: no staging or comment controls, and the sides are named by `sideTitles`.
    var readOnly = false
    var sideTitles: (old: String, new: String)?
    /// One column instead of old | new.
    var unified = false
    /// How tall a picture or document preview is drawn; the single-file views give it the room they have.
    var previewHeight: CGFloat = ChangePreview.defaultHeight
    /// Reports where the current hunk sits in the all-changes scroll view as it scrolls.
    var onCurrentFrame: ((CGRect) -> Void)?
    var searchHit: DiffSearchHit?
    var onSearchAnchor: ((DiffSearchHit) -> Void)?
    var actionPreview: DiffActionPreview?
    var onEditPoint: ((DiffEditPoint, FileDiff) -> Void)?
    var editReveal: DiffEditReturn?
    var onEditRowAppeared: ((String) -> Void)?
    var onDiscardHunk: ((DiffHunk, FileDiff, Set<Int>?) -> Void)?
    var discardBlocker: String?
    var inlineModel: FolmiModel?
    @State private var editing: InlineDiffEdit?
    @Environment(\.folmiTheme) private var theme
    @State private var localCommenting: String?
    @State private var hoveredHunk: String?
    /// 青柠: hunks folding away while their stage action starts.
    @State private var leavingHunks: Set<String> = []
    @State private var hoveredAction: DiffActionPreview?
    @State private var openedWhitespace: Set<String> = []
    @Environment(\.foldWhitespaceHunks) private var foldWhitespace
    private var commentingHunk: String? {
        get { commenting?.wrappedValue ?? localCommenting }
        nonmutating set { if let commenting { commenting.wrappedValue = newValue } else { localCommenting = newValue } }
    }

    var body: some View {
        let _ = PerfLog.body("SideBySideFile")
        let display = SideBySideDisplayBudget.cachedPlan(for: diff)
        let preview = previewKind(display)
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(diff.file.path)
                        .themedFont(.system(size: 12, weight: .semibold, design: .monospaced), points: 12)
                        .lineLimit(1).truncationMode(.middle).help(diff.file.path)
                    Text(unified ? "统一差异 · 红色为删除，绿色为新增" : "左右对照 · 两侧可分别横向滚动")
                        .themedFont(.caption2, points: 10).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if diff.file.isUntracked, !diff.rawPatch.isEmpty, canEditInline {
                    inlineButton(nil)
                }
                Button("编辑") { onEditFile(diff.file.path) }.disabled(busy).fixedSize()
                Button(diff.area == .working ? "暂存文件" : "取消暂存") {
                    if diff.area == .working { onStageFile(diff.file) }
                    else { onUnstageFile(diff.file) }
                }.disabled(busy || editing != nil).fixedSize()
            }
            .controlSize(.small).padding(10)
            .background(Color.theme(theme, \.header))
            }

            if StructuredDifference.supports(diff.file.path), diff.versions != nil {
                StructuredComparisonButton(diff: diff, titles: sideTitles)
            }

            if let notice = diff.notice {
                Label(notice, systemImage: "info.circle")
                    .themedFont(.caption, points: 10).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            }
            if let notice = display.notice {
                Label(notice, systemImage: "text.badge.minus")
                    .themedFont(.caption, points: 10).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            }

            let fileComments = comments.filter { $0.id != revealedComment?.id }
            if !fileComments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(fileComments) { comment in ReviewCommentRow(comment: comment) { onDeleteComment(comment.id) } }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
            }

            if preview == nil {
            HStack(spacing: 0) {
                let old = oldTitle, new = newTitle
                if unified {
                    HStack(spacing: 6) {
                        Circle().fill(.themed(.removed, opacity: 0.65)).frame(width: 5, height: 5)
                        Text(old).themedFont(.caption.weight(.medium), points: 10)
                        Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
                        Circle().fill(.themed(.added, opacity: 0.65)).frame(width: 5, height: 5)
                        Text(new).themedFont(.caption.weight(.medium), points: 10)
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10)
                } else {
                    sideTitle(old, token: .removed)
                    Divider()
                    sideTitle(new, token: .added)
                }
            }
            .frame(height: 28)
            .background(Color.theme(theme, \.header).opacity(0.7))
            }

            if !diff.hunks.isEmpty {
                ForEach(display.sections) { section in
                    let seen = seenHunkIDs.contains(section.hunk.id)
                    VStack(alignment: .leading, spacing: 0) {
                        contextGap(section.leadingGap, id: section.id)
                        if editing?.hunkID != section.id {
                            hunkToolbar(section.hunk, partialAllowed: display.partialAllowed)
                                .id(anchorPrefix + section.hunk.id)
                        }
                        if let revealedComment, revealedComment.hunkID == section.id,
                           let comment = comments.first(where: { $0.id == revealedComment.id }) {
                            ReviewCommentRow(comment: comment) { onDeleteComment(comment.id) }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                        }
                        if let editing, let inlineModel, editing.hunkID == section.id {
                            inlineRows(editing, model: inlineModel, rows: section.rows)
                                .id(anchorPrefix + section.id)
                        } else if foldWhitespace, section.hunk.isWhitespaceOnly, !openedWhitespace.contains(section.hunk.id),
                           searchHit?.hunkID != section.id, revealedComment?.hunkID != section.id {
                            Button { openedWhitespace.insert(section.hunk.id) } label: {
                                let count = section.hunk.lines.filter { $0.kind == .addition || $0.kind == .deletion }.count
                                Label("只改了空白（\(count) 行）· 点开看", systemImage: "space")
                                    .themedFont(.caption, points: 10).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12).padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity(seen && currentHunkID != section.hunk.id ? 0.55 : 1)
                        } else {
                            diffRows(section.rows, hunk: section.hunk, canSelect: allowsLineSelection && display.partialAllowed && !busy)
                            .opacity(seen && currentHunkID != section.hunk.id ? 0.55 : 1)
                        }
                    }
                    .background {
                        if let onCurrentFrame, currentHunkID == section.hunk.id {
                            Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ReviewViewport.space)) } action: { onCurrentFrame($0) }
                        }
                    }
                    .modifier(HunkSignalRing(current: currentHunkID == section.hunk.id, leaving: leavingHunks.contains(section.hunk.id)))
                }
                if !display.rowsLimited {
                    contextGap(DiffContextGap(after: display.sections.last?.rows.last, before: nil), id: "end")
                }
            } else if diff.file.isUntracked, !diff.rawPatch.isEmpty,
                      diff.notice?.contains("二进制") != true {
                if let editing, let inlineModel {
                    inlineRows(editing, model: inlineModel, rows: display.untrackedRows)
                } else {
                    diffRows(display.untrackedRows, hunk: nil, canSelect: false)
                }
            } else if let preview, let versions = diff.versions {
                ChangePreview(path: diff.file.path, kind: preview, versions: versions, revision: diff.fingerprint,
                              oldTitle: oldTitle, newTitle: newTitle, unified: unified, height: previewHeight)
                    .background(Color.theme(theme, \.header).opacity(0.35))
            } else {
                Text(display.fallbackText.isEmpty ? "没有可显示的文本差异" : display.fallbackText)
                    .themedFont(.system(size: 12, design: .monospaced), points: 12)
                    .textSelection(.enabled).padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().padding(.bottom, 14)
        }
        .onChange(of: diff.fingerprint) { leavingHunks = []; editing = nil }
        .task(id: leavingHunks) {
            // The apply changed nothing within a couple of seconds (refused or failed): bring the hunk back.
            guard !leavingHunks.isEmpty else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            withMotion(Motion.layout) { leavingHunks = [] }
        }
    }

    @ViewBuilder private func contextGap(_ gap: DiffContextGap?, id: String) -> some View {
        if let gap, let versions = diff.versions, versions.old != nil, versions.new != nil {
            DiffContextView(gap: gap, versions: versions, unified: unified).id(diff.fingerprint + "#" + id)
        }
    }

    private var canEditInline: Bool {
        inlineModel?.editorWorkspace != nil && !readOnly && diff.area == .working && diff.canEditPoint &&
        diff.snapshotFingerprint != nil && !diff.file.isSubmodule && editing == nil &&
        !SideBySideDisplayBudget.cachedPlan(for: diff).isLimited
    }

    private func startInline(_ hunk: DiffHunk?, line: Int? = nil) {
        guard canEditInline, !busy, let model = inlineModel, let workspace = model.editorWorkspace else { return }
        do {
            let session = try InlineDiffEdit(workspace: workspace, diff: diff, hunk: hunk, line: line)
            if model.diffEditReveal?.path == diff.file.path { model.diffEditReveal = nil }
            editing = session
        } catch { model.report(error, title: "无法原地编辑") }
    }

    private func inlineButton(_ hunk: DiffHunk?) -> some View {
        Button { startInline(hunk) } label: { Image(systemName: "square.and.pencil") }
            .disabled(busy).help("原地编辑工作区，也可以双击右侧代码")
            .accessibilityLabel("原地编辑工作区").accessibilityIdentifier("inline-diff-start")
    }

    private func inlineRows(_ edit: InlineDiffEdit, model: FolmiModel, rows: [AlignedDiffRow]) -> some View {
        let height = DiffCanvasMetrics.height(rows: DiffRowsCanvas.displayCount(rows, unified: unified))
        return InlineDiffRows(edit: edit, model: model, height: height, done: { editing = nil }, workspace: edit.workspace)
    }

    private func diffRows(_ rows: [AlignedDiffRow], hunk: DiffHunk?, canSelect: Bool) -> some View {
        let hunkID = hunk?.id
        let hit = searchHit.flatMap { $0.hunkID == hunkID ? $0 : nil }
        let preview = (actionPreview ?? hoveredAction).flatMap { scope in
            scope.hunkID == nil || scope.hunkID == hunkID ? scope.lineIDs : nil
        }
        return DiffRowsView(rows: rows, rowsKey: diff.fingerprint + "\0" + (hunkID ?? "untracked") + "\0\(rows.count)",
                            selected: hunkID == nil ? [] : selected, canSelect: canSelect, showsCheckboxes: !readOnly,
                            unified: unified, searchHit: hit, previewLines: preview, onToggle: { onToggleLine($0, diff) },
                            onEditPoint: rowEditor(hunk: hunk),
                            onInlineEdit: canEditInline && !busy ? { startInline(hunk, line: $0) } : nil)
            .frame(height: DiffCanvasMetrics.height(rows: DiffRowsCanvas.displayCount(rows, unified: unified)))
            .overlay(alignment: .top) {
                if let hit, let row = hit.rowIndex(in: rows, unified: unified) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: CGFloat(row) * DiffCanvasMetrics.rowHeight)
                        Color.clear.frame(height: DiffCanvasMetrics.rowHeight)
                            .id(hit)
                            .onAppear { onSearchAnchor?(hit) }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .top) {
                if let editReveal, let lineID = editReveal.rowID(in: diff),
                   let row = editRow(lineID, in: rows) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: CGFloat(row) * DiffCanvasMetrics.rowHeight)
                        Color.clear.frame(height: DiffCanvasMetrics.rowHeight)
                            .id(editReveal.rowAnchor)
                            .onAppear { onEditRowAppeared?(editReveal.rowAnchor) }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }

    private func rowEditor(hunk: DiffHunk?) -> ((Int) -> Void)? {
        guard !readOnly, !busy, diff.canEditPoint, let onEditPoint else { return nil }
        return { lineID in
            if let hunk {
                if let point = DiffEditPoint.inHunk(hunk, lineID: lineID) { onEditPoint(point, diff) }
            } else if diff.file.isUntracked {
                onEditPoint(DiffEditPoint(line: lineID + 1, hunk: nil, lineID: lineID), diff)
            }
        }
    }

    private func editRow(_ id: Int, in rows: [AlignedDiffRow]) -> Int? {
        if unified { return DiffRowsCanvas.unify(rows).firstIndex { $0.cell.line.id == id } }
        return rows.firstIndex { $0.old?.line.id == id || $0.new?.line.id == id }
    }

    private var oldTitle: String { sideTitles?.old ?? (diff.area == .working ? "暂存区（旧）" : "HEAD（旧）") }
    private var newTitle: String { sideTitles?.new ?? (diff.area == .working ? "工作区（新）" : "暂存区（新）") }

    /// Pictures, Word, PDF… with no text diff are shown as themselves, before and after.
    private func previewKind(_ display: SideBySideDisplayBudget.Plan) -> FilePreviewKind? {
        guard diff.versions != nil, diff.hunks.isEmpty, display.untrackedRows.isEmpty,
              diff.isBinary || diff.file.isUntracked else { return nil }
        return FilePreviewKind(path: diff.file.path)
    }

    private func sideTitle(_ title: String, token: ThemeToken) -> some View {
        HStack(spacing: 6) {
            Circle().fill(.themed(token, opacity: 0.65)).frame(width: 5, height: 5)
            Text(title).themedFont(.caption.weight(.medium), points: 10)
            Spacer(minLength: 0)
        }.padding(.horizontal, 10).frame(maxWidth: columnWidth, alignment: .leading)
    }

    private func hunkToolbar(_ hunk: DiffHunk, partialAllowed: Bool) -> some View {
        let picked = Set(hunk.lines.filter { selected.contains($0.id) && ($0.kind == .addition || $0.kind == .deletion) }.map(\.id))
        let count = picked.count
        let compact = columnWidth < 320
        let moveDiscard = columnWidth < 210 && partialAllowed && diff.area == .working && onDiscardHunk != nil
        return HStack(spacing: 8) {
            if quietHunkActions || !seenHunkIDs.isEmpty {
                let seen = seenHunkIDs.contains(hunk.id)
                let fresh = !readOnly && !seenHunkIDs.isEmpty
                ZStack {
                    if seen {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 11))
                            .foregroundStyle(.themed(.added)).help("已看过")
                            .transition(.opacity)
                    } else if fresh {
                        Text("新").themedFont(.system(size: 9, weight: .bold), points: 9).foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1).themedCapsule(ThemeColor(token: .accent)).help("上次看过之后的新改动")
                            .transition(.opacity)
                    }
                }
                .frame(width: 18)
                .dissolve(value: seen)
                .dissolve(value: fresh)
            }
            if hunk.isWhitespaceOnly {
                Text("只改空白").themedFont(.system(size: 9, weight: .medium), points: 9).foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1).themedCapsule(ThemeColor(token: .hover))
                    .help("这一块只改了缩进、空格或换行")
            }
            Text(SideBySideDisplayBudget.clippedText(hunk.header).text).themedFont(.system(size: 10, design: .monospaced), points: 10)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            let actionsShown = !quietHunkActions || currentHunkID == hunk.id || hoveredHunk == hunk.id || commentingHunk == hunk.id
            if actionsShown && !compact { agentActions(hunk) }
            if !readOnly && actionsShown {
            if canEditInline { inlineButton(hunk) }
            if diff.canEditPoint, let onEditPoint {
                Button(compact ? "编辑" : "编辑这一处") {
                    if let point = DiffEditPoint.inHunk(hunk, selected: selected) { onEditPoint(point, diff) }
                }
                .disabled(busy).fixedSize()
                .help("在编辑器里打开这处改动，选了行就从选中的行开始")
            }
            Button(compact ? "评论" : count > 0 ? "评论选中 \(count) 行" : "评论此块") { commentingHunk = hunk.id }
                .fixedSize()
                .help("写一条审查评论，之后可一次性发送到终端")
                .popover(isPresented: Binding(get: { commentingHunk == hunk.id }, set: { if !$0 { commentingHunk = nil } }), arrowEdge: .bottom) {
                    ReviewCommentComposer(title: "\(diff.file.path) · \(count > 0 ? "选中 \(count) 行" : "整块")",
                                          onAdd: { onComment($0, hunk, diff); commentingHunk = nil },
                                          onCancel: { commentingHunk = nil })
                    .buttonStyle(ThemedDefaultButtonStyle())
                }
            if !quietHunkActions {
            Group {
                if count > 0 {
                    Button("\(diff.area == .working ? "暂存" : "取消暂存")选中 \(count) 行") {
                        onApplySelection(hunk, diff)
                    }.buttonStyle(.folmiProminent)
                        .onHover { previewAction(hunk.id, lines: selected, inside: $0) }
                }
                if count == 0 || !compact {
                    Button(diff.area == .working ? "暂存此块" : "取消暂存此块") { applyHunk(hunk) }
                        .onHover { previewAction(hunk.id, lines: [], inside: $0) }
                }
            }
            .disabled(busy || !partialAllowed)
            .fixedSize()
            if !moveDiscard && partialAllowed { discardAction(hunk, picked: picked) }
            }
            }
            if compact && actionsShown && (onExplain != nil || onHandToAgent != nil || (!readOnly && !quietHunkActions && (count > 0 || moveDiscard))) {
                Menu {
                    agentActions(hunk)
                    if !readOnly && !quietHunkActions {
                        if count > 0 {
                            Button(diff.area == .working ? "暂存此块" : "取消暂存此块") { applyHunk(hunk) }
                                .disabled(busy || !partialAllowed)
                        }
                        if moveDiscard { discardAction(hunk, picked: picked) }
                    }
                } label: {
                    Label("此块的更多操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).fixedSize().help("此块的更多操作")
            }
        }
        .controlSize(.mini)
        .onHover { inside in
            guard quietHunkActions else { return }
            if inside { hoveredHunk = hunk.id } else if hoveredHunk == hunk.id { hoveredHunk = nil }
        }
        .padding(.horizontal, 10).frame(height: 34)
        .background {
            Color.clear.background(ThemeColor(token: .accent, opacity: currentHunkID == hunk.id ? 0.16 : 0.06))
                .dissolve(value: currentHunkID == hunk.id, animation: Motion.state)
        }
        .overlay(alignment: .leading) {
            if currentHunkID == hunk.id { Rectangle().fill(ThemeColor(token: .accent)).frame(width: 3) }
        }
    }

    @ViewBuilder private func agentActions(_ hunk: DiffHunk) -> some View {
        if let onExplain {
            Button("解释") { onExplain(hunk, diff) }.help("让 AI 用几句话说明这处改了什么、有没有风险")
        }
        if let onHandToAgent {
            Button("交给 \(agentTitle)") { onHandToAgent(hunk, diff) }
                .help("把这处改动（选了行就是选中的行）放进 \(agentTitle) 会话的输入框，不会直接发送")
        }
    }

    @ViewBuilder private func discardAction(_ hunk: DiffHunk, picked: Set<Int>) -> some View {
        if diff.area == .working, let onDiscardHunk {
            Button(picked.isEmpty ? "丢弃此块…" : "丢弃选中的 \(picked.count) 行…", role: .destructive) {
                onDiscardHunk(hunk, diff, picked.isEmpty ? nil : picked)
            }
            .disabled(busy || discardBlocker != nil)
            .help(discardBlocker ?? "确认后执行，⌥⌘Z 可撤销")
            .onHover { previewAction(hunk.id, lines: picked, inside: $0) }
        }
    }

    /// 青柠 folds the hunk away first, then stages it, so the siblings slide up as it goes. A new diff clears the fold;
    /// if the apply changed nothing (refused, failed), `leavingHunks`' task brings the hunk back.
    private func applyHunk(_ hunk: DiffHunk) {
        guard theme.style.focusRing, !Motion.systemReducesMotion else { onApplyHunk(hunk, diff); return }
        withMotion(.spring(duration: 0.36, bounce: 0)) { _ = leavingHunks.insert(hunk.id) }
        let diff = diff, apply = onApplyHunk
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            apply(hunk, diff)
        }
    }

    private func previewAction(_ hunk: String, lines: Set<Int>, inside: Bool) {
        if inside { hoveredAction = DiffActionPreview(hunkID: hunk, lineIDs: lines) }
        else if hoveredAction?.hunkID == hunk { hoveredAction = nil }
    }

}

/// 青柠: a lime ring with a soft bloom around the hunk under the pointer and the current one, and the hunk folding
/// away while its stage action starts. Other themes pass the hunk through unchanged.
private struct HunkSignalRing: ViewModifier {
    let current: Bool
    let leaving: Bool
    @Environment(\.folmiTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        if theme.style.focusRing, let signal = theme.definition.colors(dark: colorScheme == .dark).signal {
            let lit = (hovered || current) && !leaving
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            content
                .overlay {
                    shape.inset(by: 1).strokeBorder(signal.color, lineWidth: 2)
                        .shadow(color: signal.color.opacity(colorScheme == .dark ? 0.4 : 0.55), radius: 8)
                        .opacity(lit ? 1 : 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .dissolve(value: lit, animation: Motion.state)
                .onHover { hovered = $0 }
                .opacity(leaving ? 0 : 1)
                .scaleEffect(leaving ? 0.98 : 1, anchor: .top)
                .frame(height: leaving ? 0 : nil, alignment: .top)
                // Clip only while folding; otherwise leave room for the bloom.
                .clipShape(Rectangle().inset(by: leaving ? 0 : -24))
        } else {
            content
        }
    }
}
