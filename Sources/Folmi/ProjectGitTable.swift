import SwiftUI
import FolmiCore

enum BoardDestination {
    case changes, conflict, ahead, behind, history
}

extension FolmiModel {
    func openGitRow(_ row: ProjectBoard.Row, at destination: BoardDestination) {
        guard !busy, !gitStartupState.blocksGit else { return }
        if row.path == repositoryURL?.path { revealBoardDestination(destination); return }
        let project = projects.first { $0.rootPath == row.path } ?? projects.first { $0.rootPath == row.parent }
        open(URL(fileURLWithPath: row.path), environment: project?.environment ?? [:], demo: project?.isDemo == true,
             boardDestination: destination)
    }

    func revealBoardDestination(_ destination: BoardDestination) {
        guard !busy, let snapshot else { return }
        switch destination {
        case .changes, .conflict:
            fileSearch = ""
            showSideTab(.changes)
            if destination == .conflict, let file = snapshot.files.first(where: \.isConflict) {
                selectFiles([file.id], in: file.hasWorking ? .working : .staged)
            } else {
                turnFilter = nil
                showContent(.allChanges)
            }
        case .ahead, .behind, .history:
            if destination != .history, let range = UpstreamRange(snapshot) {
                let side: BranchOverview.Comparison.Side = destination == .ahead ? .local : .upstream
                showTransferHistory(side, commit: range.tip(side))
            } else {
                historyPath = nil; historySearch = nil; historyCodeSearch = false
                historyComparison = nil
                selectedCommitID = snapshot.head
                showContent(.history)
                focusPane(.editor)
            }
        }
    }
}

struct ProjectGitTable: View {
    let model: FolmiModel
    @Environment(\.dismiss) private var dismiss
    @State private var issuesOnly = false
    @State private var query = ""

    var body: some View {
        let rows = model.board.rows.filter { row in
            (!issuesOnly || row.needsAttention || row.ownCommits > 0 || row.inReview > 0) &&
                (query.isEmpty || [row.name, row.path, row.branch, row.upstream ?? ""].contains { $0.localizedCaseInsensitiveContains(query) })
        }
        VStack(spacing: 8) {
            HStack {
                TextField("搜索项目、工作树或分支", text: $query).textFieldStyle(.roundedBorder)
                Toggle("只看待处理", isOn: $issuesOnly)
                Text("\(rows.count) 个目录").foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text("项目 / 工作树").frame(maxWidth: .infinity, alignment: .leading)
                Text("分支").frame(maxWidth: .infinity, alignment: .leading)
                Text("状态").frame(width: 72)
                ForEach(["改动", "冲突", "待推送", "待拉取", "评审中"], id: \.self) { Text($0).frame(width: 58) }
            }.font(.caption).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if rows.isEmpty { Text(model.board.refreshing ? "正在读取项目…" : "没有匹配的项目").padding().foregroundStyle(.secondary) }
                    ForEach(rows) { row in
                        tableRow(row)
                        Divider()
                    }
                }
            }
        }.padding(14)
    }

    private func open(_ row: ProjectBoard.Row, _ destination: BoardDestination) {
        dismiss()
        model.openGitRow(row, at: destination)
    }

    private func tableRow(_ row: ProjectBoard.Row) -> some View {
        let alert = row.error != nil || row.conflicts > 0
        return HStack(spacing: 8) {
            Button { open(row, .changes) } label: {
                HStack(spacing: 5) {
                    if row.parent != nil { Image(systemName: "arrow.turn.down.right").font(.caption2) }
                    Text(row.name).truncationMode(.middle)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(row.path)
            Button(row.branch.isEmpty ? "—" : row.branch) { open(row, .history) }
                .buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading).truncationMode(.middle)
                .help([row.branch, row.upstream].compactMap { $0 }.joined(separator: " → "))
            Text(row.gitStatus).frame(width: 72).foregroundStyle(alert ? Color.red : Color.secondary)
                .help(row.error ?? row.statusSummary)
            number(row.changes, row, .changes, "查看全部改动")
            number(row.conflicts, row, .conflict, "打开首个冲突文件")
            number(row.unpushed == nil && row.ahead == nil ? nil : row.pending, row, .ahead, "查看本地独有提交，包含已送审的提交")
            number(row.behind, row, .behind, "查看上游独有提交")
            number(row.inReview, row, .history, "打开提交历史查看送审状态")
        }
        .lineLimit(1).padding(.vertical, 9)
        .background(row.path == model.repositoryURL?.path ? Color.accentColor.opacity(0.08) : Color.clear)
        .disabled(model.busy || model.gitStartupState.blocksGit)
    }

    private func number(_ value: Int?, _ row: ProjectBoard.Row, _ destination: BoardDestination, _ title: String) -> some View {
        Group {
            if row.error != nil || value == nil { Text("—").foregroundStyle(.secondary) }
            else if let value, value > 0 {
                Button("\(value)") { open(row, destination) }.buttonStyle(.themedLink).help(title)
                    .accessibilityLabel("\(row.name) \(title) \(value)")
            } else { Text("0").foregroundStyle(.secondary) }
        }.monospacedDigit().frame(width: 58)
    }
}
