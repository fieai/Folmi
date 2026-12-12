import SwiftUI
import FolmiCore

struct ReviewPair: Identifiable {
    let previous: ReviewWatch
    let proposed: TransferPreview.Commit
    var id: String { previous.commit + ":" + proposed.id }

    static func matches(preview: TransferPreview, range: DeliveryRange, watches: [ReviewWatch]) -> [Self] {
        preview.commits.compactMap { commit in
            guard let change = commit.changeID, !change.isEmpty,
                  let last = watches.first(where: {
                      $0.changeID == change && $0.remote == range.remote && $0.branch == range.branch
                  }) else { return nil }
            return Self(previous: last, proposed: commit)
        }
    }
}

struct ReviewDeltaButton: View {
    let model: FolmiModel
    let range: DeliveryRange
    let preview: TransferPreview
    @State private var chosen: ReviewPair?

    var body: some View {
        let pairs = ReviewPair.matches(preview: preview, range: range, watches: model.reviewWatches)
        if let first = pairs.first {
            Group {
                if pairs.count == 1 {
                    Button("与上次送审对比…") { chosen = first }
                } else {
                    Menu("与上次送审对比（\(pairs.count) 笔）") {
                        ForEach(pairs) { pair in
                            Button("\(pair.proposed.id.prefix(7))  \(pair.proposed.subject)") { chosen = pair }
                        }
                    }.fixedSize()
                }
            }.controlSize(.small).help("按远端、分支和 Change-Id 匹配这台电脑的成功送审记录")
            .sheet(item: $chosen) { pair in
                if let repo = model.repository {
                    ReviewDeltaSheet(pair: pair, repository: repo, layout: model.diffLayout)
                        .environment(\.gitRepository, repo).folmiSheetStyle()
                }
            }
        } else if preview.count > 0 {
            Text("本机没有匹配此目标和 Change-Id 的上次送审记录。")
                .themedFont(.caption, points: 10).foregroundStyle(.secondary)
        }
    }
}

private struct ReviewDeltaSheet: View {
    let pair: ReviewPair
    let repository: GitRepository
    let layout: DiffLayout
    @Environment(\.dismiss) private var dismiss
    @State private var delta: ReviewDelta?
    @State private var error: String?
    @State private var selection: String?
    @State private var showMessage = false

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("上次送审 \(pair.previous.commit.prefix(7)) → 本次 \(pair.proposed.id.prefix(7))").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("\(pair.previous.remote)/\(pair.previous.branch) · \(pair.proposed.changeID ?? "") · 本机送审于 \(pair.previous.pushed.formatted())")
                .foregroundStyle(.secondary).textSelection(.enabled)
            if let delta {
                if let notice = delta.notice { Text(notice).foregroundStyle(ThemeColor(token: .modified)) }
                if delta.oldMessage != delta.newMessage {
                    DisclosureGroup("提交说明有变化", isExpanded: $showMessage) {
                        HStack {
                            ReadOnlyCodeText(text: delta.oldMessage)
                            ReadOnlyCodeText(text: delta.newMessage)
                        }.frame(height: 110)
                    }
                }
                Divider()
                if delta.files.isEmpty {
                    Text("本次没有新的文件差异。").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HSplitView {
                        List(delta.files, selection: $selection) { file in
                            Text("\(file.status)  \(file.displayPath)").lineLimit(1).truncationMode(.middle).help(file.displayPath).tag(file.path)
                        }.frame(minWidth: 180, idealWidth: 250, maxWidth: 360)
                        if let file = delta.files.first(where: { $0.path == selection }) ?? delta.files.first {
                            ReadOnlyChangePane(layout: layout, titles: ("上次送审", "本次送审")) {
                                try await repository.reviewDeltaDiff(delta, file: file)
                            }.id(file.path)
                        }
                    }
                }
            } else if let error { Text(error).textSelection(.enabled) }
            else { WaitingIndicator().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(16).frame(width: min(1140, screen.width - 80), height: min(700, screen.height - 100))
        .task {
            do { delta = try await repository.reviewDelta(previous: pair.previous.commit, current: pair.proposed.id) }
            catch { self.error = "无法从本地读取上次送审的提交。\(error.localizedDescription)" }
        }
    }
}

struct ReadOnlyChangePane: View {
    let layout: DiffLayout
    let titles: (String, String)
    let load: () async throws -> FileDiff
    @State private var diff: FileDiff?
    @State private var problem: String?
    var body: some View {
        GeometryReader { geo in
            ScrollView {
                if let diff {
                    SideBySideFile.history(diff, sideTitles: titles, unified: layout.usesUnified(width: geo.size.width),
                                           columnWidth: max(180, (geo.size.width - 1) / 2))
                } else if let problem { Text(problem).textSelection(.enabled).padding() }
                else { WaitingIndicator().padding() }
            }
        }
        .task {
            do { let value = try await load(); if !Task.isCancelled { diff = value } }
            catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
