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

private extension RepositorySnapshot {
    var upstreamComparison: String {
        guard let upstream else { return "未设置上游分支" }
        guard let ahead, let behind else { return "尚未取得 \(upstream) 的比较结果" }
        if behind > 0 { return ahead > 0 ? "与 \(upstream) 已分叉" : "落后于 \(upstream)" }
        return ahead > 0 ? "领先 \(upstream) \(ahead) 个提交" : "与 \(upstream) 一致"
    }
}
