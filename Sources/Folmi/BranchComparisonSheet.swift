import SwiftUI
import FolmiCore

struct BranchComparisonSheet: View {
    private enum Mode { case tips, left, right }
    let repository: GitRepository
    let branches: [BranchOverview.Ref]
    let layout: DiffLayout
    @State private var left: BranchOverview.Ref
    @State private var right: BranchOverview.Ref
    @State private var mode = Mode.tips
    @State private var result: GitRepository.BranchComparison?
    @State private var problem: String?
    @State private var showConflicts = false
    @Environment(\.dismiss) private var dismiss

    init(repository: GitRepository, overview: BranchOverview, selected: BranchOverview.Ref, layout: DiffLayout) {
        self.repository = repository
        self.layout = layout
        let choices = overview.refs.filter { $0.kind != .tag }
        branches = choices
        let alternatives = choices.filter { $0.id != selected.id }
        _left = State(initialValue: alternatives.first { $0.id == overview.current } ?? alternatives.first ?? selected)
        _right = State(initialValue: selected)
    }

    private func picker(_ title: String, _ selection: Binding<BranchOverview.Ref>, excluding other: BranchOverview.Ref) -> some View {
        Picker(title, selection: selection) {
            ForEach(branches) { branch in
                Text("\(branch.kind == .local ? "本地" : "远端")  \(branch.name)  ·  \(branch.commit.prefix(7))")
                    .tag(branch).disabled(branch.id == other.id)
            }
        }.lineLimit(1)
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let pair = [left.commit, right.commit]
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                picker("左侧", $left, excluding: right)
                Button { (left, right) = (right, left) } label: { Image(systemName: "arrow.left.arrow.right") }
                    .help("交换两侧")
                picker("右侧", $right, excluding: left)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            Divider()
            if let result, result.left.tip == left.commit, result.right.tip == right.commit {
                HStack {
                    ThemedSegmented(options: [(.tips, "两端差异 \(result.files.count) 个文件"),
                                               (.left, "左侧独有 \(result.left.count) 笔"),
                                               (.right, "右侧独有 \(result.right.count) 笔")], selection: $mode)
                    Spacer()
                    if let paths = result.conflicts {
                        if paths.isEmpty { Text("预计无合并冲突").foregroundStyle(.secondary) }
                        else {
                            Button("预计 \(paths.count) 个文件有冲突") { showConflicts = true }
                                .popover(isPresented: $showConflicts) {
                                    List(paths, id: \.self) { Text($0).textSelection(.enabled) }
                                        .frame(width: 400, height: 240)
                                }
                        }
                    } else { Text("无法预判合并冲突").foregroundStyle(.secondary) }
                }.padding(10)
                Divider()
                let preview = mode == .left ? result.left : result.right
                if mode != .tips && preview.count == 0 {
                    Text("这一侧没有独有提交").foregroundStyle(.secondary).frame(maxHeight: .infinity)
                } else {
                    TransferBrowser(repository: repository, preview: preview, gerrit: false, layout: layout,
                                    selection: mode != .tips && preview.base == nil ? preview.commits.first?.id ?? "" : "",
                                    tipFiles: mode == .tips ? result.files : nil, conflicts: result.conflicts ?? [])
                        .id(mode).id(pair)
                }
            } else if let problem { Text(problem).padding().frame(maxHeight: .infinity) }
            else { WaitingIndicator().frame(maxHeight: .infinity) }
        }
        .frame(width: min(1190, screen.width - 80), height: min(740, screen.height - 100))
        .task(id: pair) {
            result = nil; problem = nil
            do {
                let value = try await repository.compareBranches(left: pair[0], right: pair[1])
                if !Task.isCancelled { result = value }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
