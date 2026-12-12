import AppKit
import FolmiCore
import SwiftUI

/// One badge on a history row. A local branch whose upstream sits on the same commit takes the remote along
/// (one badge instead of two); one that is not in step carries how far it is ahead / behind.
struct HistoryRefLabel: Hashable {
    enum Kind: Hashable { case local, remote, tag, detached }
    let kind: Kind
    let text: String
    var isCurrent = false
    /// The remote ("origin") of an upstream on the same commit.
    var syncedRemote: String?
    var ahead = 0
    var behind = 0
    /// Hover text.
    var help = ""

    /// `decorated` is `CommitNode.refs` ("HEAD -> main", "origin/main", "tag: v1", "origin/HEAD").
    static func labels(_ decorated: [String], overview: BranchOverview) -> [HistoryRefLabel] {
        let names = decorated.map { $0.hasPrefix("HEAD -> ") ? String($0.dropFirst(8)) : $0 }
        let present = Set(names)
        var merged = Set<String>()
        var labels: [HistoryRefLabel] = []
        for (raw, name) in zip(decorated, names) {
            let current = raw.hasPrefix("HEAD -> ")
            if raw == "HEAD" {
                labels.append(HistoryRefLabel(kind: .detached, text: "HEAD", isCurrent: true, help: "当前检出的提交（不在任何分支上）"))
            } else if name.hasPrefix("tag: ") {
                let tag = String(name.dropFirst(5))
                labels.append(HistoryRefLabel(kind: .tag, text: tag, help: "标签 " + tag))
            } else if name.hasSuffix("/HEAD") {
                continue // origin/HEAD only names the remote's default branch
            } else if let ref = overview.ref(decorated: name) {
                if ref.kind == .remote {
                    labels.append(HistoryRefLabel(kind: .remote, text: name, help: "远端分支 " + name))
                    continue
                }
                var label = HistoryRefLabel(kind: .local, text: name, isCurrent: current)
                let upstream = ref.upstream.flatMap { overview.ref($0) }
                if let upstream, present.contains(upstream.name) {
                    merged.insert(upstream.name)
                    label.syncedRemote = upstream.remote
                    label.help = "本地分支 \(name)，和远端 \(upstream.name) 一致"
                } else if let upstream {
                    label.ahead = ref.ahead ?? 0; label.behind = ref.behind ?? 0
                    label.help = "本地分支 \(name)，" + Self.distance(ahead: label.ahead, behind: label.behind, upstream: upstream.name)
                } else {
                    label.help = "本地分支 \(name)，" + (ref.upstreamGone ? "跟踪的远端分支已被删除" : "还没有推送到远端")
                }
                labels.append(label)
            } else {
                // Not in the overview yet (it loads with the graph): guess from the name.
                let remote = name.contains("/") && overview.refs.isEmpty
                labels.append(HistoryRefLabel(kind: remote ? .remote : .local, text: name, isCurrent: current, help: name))
            }
        }
        let rank: (HistoryRefLabel) -> Int = { label in
            if label.isCurrent { return 0 }
            switch label.kind { case .detached: return 0; case .local: return 1; case .remote: return 2; case .tag: return 3 }
        }
        return labels.filter { !($0.kind == .remote && merged.contains($0.text)) }
            .enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    static func distance(ahead: Int, behind: Int, upstream: String) -> String {
        switch (ahead, behind) {
        case (0, 0): return "和远端 \(upstream) 一致"
        case (_, 0): return "有 \(ahead) 个提交还没推送到 \(upstream)"
        case (0, _): return "比 \(upstream) 落后 \(behind) 个提交"
        default: return "和 \(upstream) 分叉了：本地多 \(ahead) 个，远端多 \(behind) 个"
        }
    }
}

struct RefBadge: View {
    let label: HistoryRefLabel
    let compare: (BranchOverview.Comparison.Side) -> Void
    var body: some View {
        let color: Color = switch label.kind {
        case .detached: .accentColor
        case .local: label.isCurrent ? .accentColor : .green
        case .remote: .purple
        case .tag: .yellow
        }
        let symbol = switch label.kind {
        case .tag: "tag"
        case .remote: "cloud"
        case .detached: "smallcircle.filled.circle"
        case .local: "arrow.triangle.branch"
        }
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 8, weight: .semibold))
            // On a narrow history row the name truncates in the middle, keeping the prefix and the end readable;
            // the remote's name gives way before it, and the counts never do.
            Text(label.text).themedFont(.caption2.weight(label.isCurrent ? .semibold : .medium), points: 10)
                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
            if let remote = label.syncedRemote {
                Image(systemName: "cloud").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 2)
                Text(remote).themedFont(.caption2, points: 10).foregroundStyle(.secondary).lineLimit(1)
            }
            if label.ahead > 0 || label.behind > 0 {
                BranchDistanceButtons(branch: label.text, ahead: label.ahead, behind: label.behind, compare: compare)
                    .layoutPriority(2)
            }
        }
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(color.opacity(label.isCurrent ? 0.25 : 0.14), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(label.isCurrent ? 0.6 : 0), lineWidth: 1))
        .help(label.help)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct BranchDistanceButtons: View {
    let branch: String
    let ahead: Int
    let behind: Int
    let compare: (BranchOverview.Comparison.Side) -> Void

    var body: some View {
        HStack(spacing: 3) {
            if ahead > 0 {
                Button("↑\(ahead)") { compare(.local) }
                    .accessibilityLabel("\(branch) 独有 \(ahead) 个提交")
                    .help("查看 \(branch) 比上游多出的 \(ahead) 个提交")
            }
            if behind > 0 {
                Button("↓\(behind)") { compare(.upstream) }
                    .foregroundStyle(.orange)
                    .accessibilityLabel("\(branch) 的上游独有 \(behind) 个提交")
                    .help("查看上游比 \(branch) 多出的 \(behind) 个提交")
            }
        }
        .buttonStyle(.plain)
        .themedFont(.caption2.monospacedDigit().weight(.semibold), points: 10)
        .fixedSize()
    }
}

private struct RemoteChangesButton: View {
    let remote: String
    let changes: [RemoteBranchChange]
    @State private var presented = false

    var body: some View {
        Button("\(changes.count) 个更新") { presented.toggle() }
            .buttonStyle(.plain).foregroundStyle(.tint)
            .themedFont(.caption2.monospacedDigit().weight(.medium), points: 10)
            .fixedSize().padding(.trailing, 8)
            .help("查看 \(remote) 最近一次取回的分支变化")
            .accessibilityLabel("\(remote) 本次取回有 \(changes.count) 个分支更新")
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(remote) 上次取回的分支变化").themedFont(.headline, points: 13)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(changes) { change in
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(changeTitle(change.kind)).foregroundStyle(.secondary)
                                    Text(change.name).textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .frame(height: min(270, CGFloat(changes.count) * 28))
                }
                .themedFont(.callout, points: 12).padding(12).frame(width: 300, alignment: .leading)
            }
    }

    private func changeTitle(_ kind: RemoteBranchChange.Kind) -> String {
        switch kind {
        case .added: "新增"
        case .updated: "更新"
        case .deleted: "已删除"
        }
    }
}

/// The history page's left column: local branches, remote branches by remote, and tags. Clicking one selects its
/// commit; the checkbox puts it in the graph or takes it out.
struct HistoryBranchList: View {
    @Bindable var model: FolmiModel
    @State private var query = ""
    /// Folded groups ("local/codex", "origin/codex", "tags"); groups start folded unless they hold a shown branch.
    @State private var opened: Set<String> = []
    @State private var closed: Set<String> = []
    @State private var sectionsCache = SectionsCache()
    @State private var compareBranch: BranchOverview.Ref?

    private struct Group: Identifiable {
        let id: String
        let title: String
        let refs: [BranchOverview.Ref]
    }

    private struct Section: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let loose: [BranchOverview.Ref]
        let groups: [Group]
        var remote: String?
        var count: Int { loose.count + groups.reduce(0) { $0 + $1.refs.count } }
    }

    private final class SectionsCache {
        var revision: UInt64?
        var query = ""
        var changedRemotes: Set<String> = []
        var sections: [Section] = []
    }

    var body: some View {
        let overview = model.branchOverview
        let shown = model.shownHistoryRefs
        let changes = Dictionary(grouping: model.remoteFetchChanges, by: \.remote)
        let sections = sections(overview, revision: model.branchOverviewRevision, changes: changes)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选分支", text: $query).textFieldStyle(.plain)
                    .accessibilityIdentifier("history-branch-filter")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除分支筛选")
                }
            }
            .themedFont(.system(size: 12), points: 12).padding(.horizontal, 10).frame(height: 32)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(sections) { section in
                        sectionView(section, shown: shown, overview: overview, changes: section.remote.flatMap { changes[$0] } ?? [])
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .accessibilityIdentifier("history-branch-list")
        .sheet(item: $compareBranch) { ref in
            if let repository = model.repository {
                BranchComparisonSheet(repository: repository, overview: overview, selected: ref, layout: model.diffLayout)
                    .folmiSheetStyle()
            }
        }
    }

    @ViewBuilder private func sectionView(_ section: Section, shown: Set<String>, overview: BranchOverview,
                                          changes: [RemoteBranchChange]) -> some View {
        let searching = !query.isEmpty
        let open = searching || isOpen(section.id, defaultOpen: section.id != "tags")
        HStack(spacing: 0) {
            header(section.title, symbol: section.symbol, count: section.count, open: open, id: section.id, indent: 0)
            if let remote = section.remote, !changes.isEmpty {
                RemoteChangesButton(remote: remote, changes: changes)
            }
        }
        if open {
            ForEach(section.loose) { ref in row(ref, title: ref.branch, indent: 1, shown: shown, overview: overview) }
            ForEach(section.groups) { group in
                let groupOpen = searching || isOpen(group.id, defaultOpen: group.refs.contains { shown.contains($0.ref) && model.historyMode != .all })
                header(group.title + "/", symbol: "folder", count: group.refs.count, open: groupOpen, id: group.id, indent: 1)
                if groupOpen {
                    ForEach(group.refs) { ref in
                        row(ref, title: String(ref.branch.dropFirst(group.title.count + 1)), indent: 2, shown: shown, overview: overview)
                    }
                }
            }
        }
    }

    private func isOpen(_ id: String, defaultOpen: Bool) -> Bool {
        opened.contains(id) || (defaultOpen && !closed.contains(id))
    }

    private func header(_ title: String, symbol: String, count: Int, open: Bool, id: String, indent: Int) -> some View {
        Button {
            if open { closed.insert(id); opened.remove(id) } else { opened.insert(id); closed.remove(id) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                    .foregroundStyle(.secondary).frame(width: 10)
                Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
                Text(title).themedFont(indent == 0 ? .caption.weight(.semibold) : .caption, points: indent == 0 ? 10 : 11)
                    .foregroundStyle(indent == 0 ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(count)").themedFont(.caption2.monospacedDigit(), points: 10).foregroundStyle(.tertiary)
            }
            .padding(.leading, 8 + CGFloat(indent) * 14).padding(.trailing, 10).frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)，\(count) 个，\(open ? "已展开" : "已收起")")
    }

    private func row(_ ref: BranchOverview.Ref, title: String, indent: Int, shown: Set<String>, overview: BranchOverview) -> some View {
        let isCurrent = ref.ref == overview.current
        let inGraph = model.historyMode == .all || shown.contains(ref.ref)
        let selected = model.selectedCommitID == ref.commit
        let upstream = ref.upstream.flatMap { overview.ref($0) }
        return HStack(spacing: 6) {
            Toggle("", isOn: Binding(get: { inGraph }, set: { _ in model.toggleHistoryRef(ref.ref) }))
                .toggleStyle(.checkbox).controlSize(.small).labelsHidden()
                .help(inGraph ? "从提交图里去掉这个分支" : "在提交图里显示这个分支")
                .accessibilityLabel(inGraph ? "在图中隐藏 \(ref.name)" : "在图中显示 \(ref.name)")
            Button { model.revealHistoryRef(ref.ref) } label: {
                HStack(spacing: 6) {
                    Text(query.isEmpty ? title : ref.branch)
                        .themedFont(.system(size: 12, weight: isCurrent ? .semibold : .regular), points: 12)
                        .foregroundStyle(inGraph ? .primary : .secondary)
                        .lineLimit(1).truncationMode(.middle)
                    if isCurrent {
                        Text("当前").themedFont(.caption2.weight(.semibold), points: 9).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 4).background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help(ref, upstream: upstream))
            if ref.kind == .local { distance(ref, upstream: upstream) }
        }
        .padding(.leading, 8 + CGFloat(indent) * 14).padding(.trailing, 10).frame(height: 24)
        .background(ThemeColor(token: .selectedFill, opacity: selected ? 1 : 0))
        .contentShape(Rectangle())
        .contextMenu { menu(ref, isCurrent: isCurrent, inGraph: inGraph) }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func distance(_ ref: BranchOverview.Ref, upstream: BranchOverview.Ref?) -> some View {
        if upstream == nil {
            Image(systemName: ref.upstreamGone ? "icloud.slash" : "icloud.and.arrow.up")
                .font(.system(size: 9)).foregroundStyle(.tertiary)
        } else if (ref.ahead ?? 0) > 0 || (ref.behind ?? 0) > 0 {
            BranchDistanceButtons(branch: ref.name, ahead: ref.ahead ?? 0, behind: ref.behind ?? 0) { side in
                model.setHistoryComparison(.init(localRef: ref.ref, side: side))
            }
        }
    }

    private func help(_ ref: BranchOverview.Ref, upstream: BranchOverview.Ref?) -> String {
        let point = "点一下跳到它指向的提交。"
        switch ref.kind {
        case .remote: return "远端分支 \(ref.name)。" + point
        case .tag: return "标签 \(ref.name)。" + point
        case .local:
            let state = upstream.map { HistoryRefLabel.distance(ahead: ref.ahead ?? 0, behind: ref.behind ?? 0, upstream: $0.name) }
                ?? (ref.upstreamGone ? "跟踪的远端分支已被删除" : "还没有推送到远端")
            return "本地分支 \(ref.name)：\(state)。" + point
        }
    }

    @ViewBuilder private func menu(_ ref: BranchOverview.Ref, isCurrent: Bool, inGraph: Bool) -> some View {
        Button("跳到这个提交") { model.revealHistoryRef(ref.ref) }
        Button("只看这个分支") { model.showOnlyHistoryRef(ref.ref) }
        if ref.kind != .tag {
            Button(!isCurrent && model.branchOverview.current != nil ? "与当前分支对比…" : "与其他分支对比…") { compareBranch = ref }
                .disabled(!model.branchOverview.refs.contains { $0.kind != .tag && $0.ref != ref.ref })
        }
        Button(inGraph ? "从提交图里去掉" : "在提交图里显示") { model.toggleHistoryRef(ref.ref) }
        if ref.kind == .local, !isCurrent {
            Divider()
            Button("切换到这个分支") { model.checkout(ref.branch) }
                .disabled(model.busy || model.branchSwitchBlocker != nil)
        }
        Divider()
        Button("拷贝名称") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ref.name, forType: .string)
        }
    }

    private func sections(_ overview: BranchOverview, revision: UInt64, changes: [String: [RemoteBranchChange]]) -> [Section] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let changedRemotes = Set(changes.keys.filter { remote in
            words.isEmpty || changes[remote, default: []].contains { change in
                let name = remote + "/" + change.name
                return words.allSatisfy { name.localizedCaseInsensitiveContains($0) }
            }
        })
        if sectionsCache.revision == revision, sectionsCache.query == query, sectionsCache.changedRemotes == changedRemotes {
            return sectionsCache.sections
        }
        var locals: [BranchOverview.Ref] = []
        var remotes: [String: [BranchOverview.Ref]] = [:]
        var tags: [BranchOverview.Ref] = []
        for ref in overview.refs {
            guard words.allSatisfy({ ref.name.localizedCaseInsensitiveContains($0) }) else { continue }
            switch ref.kind {
            case .local: locals.append(ref)
            case .remote: if let remote = ref.remote { remotes[remote, default: []].append(ref) }
            case .tag: tags.append(ref)
            }
        }
        var result: [Section] = []
        // The current branch first, then by name.
        locals.sort { a, b in
            if (a.ref == overview.current) != (b.ref == overview.current) { return a.ref == overview.current }
            return a.branch.localizedStandardCompare(b.branch) == .orderedAscending
        }
        if !locals.isEmpty { result.append(section("local", "本地分支", "laptopcomputer", locals, current: overview.current)) }
        // A fetch may delete this remote's last branch. Keep its update list visible for this check.
        for remote in Set(remotes.keys).union(changedRemotes).sorted() {
            let branches = remotes[remote, default: []].sorted { $0.branch.localizedStandardCompare($1.branch) == .orderedAscending }
            var group = section("remote:" + remote, "远端 " + remote, "cloud", branches, current: nil)
            group.remote = remote
            result.append(group)
        }
        tags.sort { $0.date > $1.date }
        if !tags.isEmpty { result.append(Section(id: "tags", title: "标签", symbol: "tag", loose: tags, groups: [])) }
        sectionsCache.revision = revision
        sectionsCache.query = query
        sectionsCache.changedRemotes = changedRemotes
        sectionsCache.sections = result
        return result
    }

    /// Branches sharing a prefix ("codex/…") fold into a group once there are two or more of them.
    private func section(_ id: String, _ title: String, _ symbol: String, _ refs: [BranchOverview.Ref], current: String?) -> Section {
        var byPrefix: [String: [BranchOverview.Ref]] = [:]
        for ref in refs where ref.ref != current {
            if let slash = ref.branch.firstIndex(of: "/") { byPrefix[String(ref.branch[..<slash]), default: []].append(ref) }
        }
        let prefixes = Set(byPrefix.filter { $0.value.count > 1 }.keys)
        let loose = refs.filter { ref in
            ref.ref == current || !ref.branch.contains("/") || !prefixes.contains(String(ref.branch[..<ref.branch.firstIndex(of: "/")!]))
        }
        let groups = prefixes.sorted().map { Group(id: id + "/" + $0, title: $0, refs: byPrefix[$0] ?? []) }
        return Section(id: id, title: title, symbol: symbol, loose: loose, groups: groups)
    }
}
