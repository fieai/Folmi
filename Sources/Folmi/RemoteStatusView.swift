import FolmiCore
import SwiftUI

struct RemoteToolbarButton: View {
    let model: FolmiModel

    var body: some View {
        if let snapshot = model.snapshot {
            Group {
                if snapshot.remotes.isEmpty {
                    Button("添加远端…") { model.showRemotes = true }
                        .help("为这个项目添加可取回的远端")
                } else if model.fetching {
                    Button(action: model.checkRemote) { WaitingLabel(title: "正在检查…", waiting: true) }
                        .disabled(true)
                } else if let problem = model.fetchProblem {
                    Button(action: model.checkRemote) { Label("重试检查", systemImage: "exclamationmark.icloud") }
                        .help("上次检查远端失败。\n\(problem)")
                } else if let upstream = snapshot.upstream, let behind = snapshot.behind, behind > 0 {
                    Button("↓\(behind) 拉取…", action: model.preparePull)
                        .help("检查 \(upstream) 并预览要拉取到 \(snapshot.branch) 的提交")
                        .accessibilityLabel("从 \(upstream) 拉取 \(behind) 个提交")
                } else {
                    Button(action: model.checkRemote) { Label("检查远端", systemImage: "arrow.clockwise") }
                        .help(checkHelp(snapshot))
                }
            }
            .labelStyle(.titleAndIcon)
            .fixedSize()
            .disabled(model.busy)
            .accessibilityIdentifier("toolbar-remote-action")
        }
    }

    private func checkHelp(_ snapshot: RepositorySnapshot) -> String {
        let last = model.lastFetch.map {
            "\(snapshot.upstreamComparison) · 上次检查 \($0.formatted(date: .abbreviated, time: .shortened))"
        } ?? "尚未检查远端"
        return "\(last)\n取回远端分支的最新记录。"
    }
}

/// A clean worktree can be known even while the remote is unreachable.
struct RemoteCheckStatus: View {
    let model: FolmiModel

    var body: some View {
        if let snapshot = model.snapshot {
            VStack(spacing: 4) {
                if snapshot.remotes.isEmpty {
                    Text("尚未添加远端")
                } else if model.fetching {
                    WaitingLabel(title: "正在检查远端…", waiting: true)
                } else if let problem = model.fetchProblem {
                    HStack(spacing: 6) {
                        Label("检查远端失败", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.themed(.modified))
                        Button("重试", action: model.checkRemote).controlSize(.small)
                            .disabled(model.busy)
                    }
                    Text(problem).lineLimit(2).help(problem)
                    if let date = model.lastFetch {
                        Text("上次成功检查 \(date.formatted(date: .abbreviated, time: .shortened))")
                    }
                } else if let date = model.lastFetch {
                    TimelineView(.periodic(from: date, by: 60)) { context in
                        let age = context.date.timeIntervalSince(date) < 60 ? "刚刚"
                            : date.formatted(.relative(presentation: .numeric).locale(Locale(identifier: "zh_CN")))
                        Text("\(snapshot.upstreamComparison) · \(age)检查")
                    }
                } else {
                    Text("尚未检查远端")
                }
            }
            .themedFont(.caption, points: 11)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Editing a file doesn't change the journal. A switch, a new commit or a fetch can change either tip.
struct UpstreamRange: Hashable {
    let root: URL
    let branch: String
    let upstream: String
    let head: String
    let remoteHead: String
    let ahead: Int
    let behind: Int

    init?(_ snapshot: RepositorySnapshot) {
        guard let head = snapshot.head, let upstream = snapshot.upstream,
              let ahead = snapshot.ahead, let behind = snapshot.behind, ahead > 0 || behind > 0,
              let remote = snapshot.remoteBranches?.first(where: { $0.id == upstream }) else { return nil }
        self.root = snapshot.root
        self.branch = snapshot.branch
        self.upstream = upstream
        self.head = head
        self.remoteHead = remote.object
        self.ahead = ahead
        self.behind = behind
    }

    func tip(_ side: BranchOverview.Comparison.Side) -> String {
        side == .upstream ? remoteHead : head
    }

    func commits(_ side: BranchOverview.Comparison.Side, in repository: GitRepository) async throws -> [TransferPreview.Commit] {
        guard (side == .upstream ? behind : ahead) > 0 else { return [] }
        return try await repository.recentTransferCommits(tip: tip(side), other: side == .upstream ? head : remoteHead, limit: 2)
    }
}

struct UpstreamJournal: View {
    let model: FolmiModel
    let range: UpstreamRange
    @State private var expanded = true
    @State private var incoming: [TransferPreview.Commit] = []
    @State private var outgoing: [TransferPreview.Commit] = []
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9))
                        Text(range.upstream).truncationMode(.middle)
                        if let error = model.fetchProblem {
                            Image(systemName: "exclamationmark.icloud").foregroundStyle(.themed(.modified))
                                .help("上次检查远端失败，显示本地已有的记录。\n\(error)")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(range.branch) 与 \(range.upstream) · " + (expanded ? "收起提交记录" : "展开提交记录"))
                if range.behind > 0 { countButton(.upstream, count: range.behind) }
                if range.ahead > 0 { countButton(.local, count: range.ahead) }
            }
            if expanded {
                if let problem {
                    Text("未能读取提交标题，点数量查看历史").foregroundStyle(.secondary).help(problem)
                } else if incoming.isEmpty && outgoing.isEmpty {
                    WaitingIndicator().controlSize(.mini)
                } else {
                    rows(incoming, side: .upstream)
                    rows(outgoing, side: .local)
                }
            }
        }
        .lineLimit(1).themedFont(.caption, points: 11)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .accessibilityIdentifier("changes-upstream-journal")
        .task(priority: .utility) {
            guard let repository = model.repository else { return }
            do {
                async let remote = range.commits(.upstream, in: repository)
                async let local = range.commits(.local, in: repository)
                (incoming, outgoing) = try await (remote, local)
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func countButton(_ side: BranchOverview.Comparison.Side, count: Int) -> some View {
        let title = side == .upstream ? "待拉取" : (model.inReviewCount > 0 ? "本地独有" : "待推送")
        return Button("\(title) \(count)") { model.showTransferHistory(side, commit: range.tip(side)) }
            .buttonStyle(.themedLink).fixedSize().disabled(model.busy)
            .help("查看\(title)的全部 \(count) 个提交")
    }

    private func rows(_ commits: [TransferPreview.Commit], side: BranchOverview.Comparison.Side) -> some View {
        ForEach(commits) { commit in
            let subject = commit.subject.isEmpty ? "没有提交说明" : commit.subject
            Button { model.showTransferHistory(side, commit: commit.id) } label: {
                HStack(spacing: 5) {
                    Image(systemName: side == .upstream ? "arrow.down" : "arrow.up")
                        .foregroundStyle(ThemeColor(token: side == .upstream ? .modified : .accent))
                    Text(String(commit.id.prefix(7))).themedFont(.caption.monospaced(), points: 10)
                        .foregroundStyle(.secondary).fixedSize()
                    Text(subject).truncationMode(.tail)
                    if side == .local, model.reviewWatches.contains(where: { $0.commit == commit.id && $0.remote + "/" + $0.branch == range.upstream }) {
                        Text("评审中").foregroundStyle(.secondary).fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 17, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(model.busy)
            .help("\(subject)\n\(commit.id)\n查看提交差异")
            .accessibilityLabel("\(side == .upstream ? "上游独有" : "本地独有")，\(subject)")
        }
    }
}

private extension RepositorySnapshot {
    var upstreamComparison: String {
        guard let upstream else { return "未设置上游分支" }
        guard let ahead, let behind else { return "尚未取得 \(upstream) 的比较结果" }
        if behind > 0 { return ahead > 0 ? "与 \(upstream) 已分叉" : "落后于 \(upstream)" }
        return ahead > 0 ? "领先 \(upstream) \(ahead) 个提交" : "与 \(upstream) 一致"
    }
}
