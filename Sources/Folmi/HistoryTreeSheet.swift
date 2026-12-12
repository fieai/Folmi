import SwiftUI
import FolmiCore

struct HistoryTreeSheet: View {
    let model: FolmiModel
    let repository: GitRepository
    let commit: CommitNode
    @Environment(\.dismiss) private var dismiss
    @State private var folder = ""
    @State private var entries: [HistoryEntry] = []
    @State private var selected: String?
    @State private var filter = ""
    @State private var problem: String?
    @State private var loading = true

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        VStack(spacing: 0) {
            HStack {
                Text(commit.shortID).monospaced()
                Text(commit.subject).lineLimit(1)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            Divider()
            HSplitView {
                VStack(spacing: 8) {
                    HStack {
                        Button { enter((folder as NSString).deletingLastPathComponent) } label: {
                            Image(systemName: "arrow.up")
                        }.disabled(folder.isEmpty).help("上一级")
                        Button { enter("") } label: { Image(systemName: "house") }
                            .disabled(folder.isEmpty).help("回到根目录")
                        Text(folder.isEmpty ? "根目录" : folder).lineLimit(1).truncationMode(.head).help(folder)
                        Spacer()
                    }.padding(.horizontal, 10).padding(.top, 10)
                    TextField("筛选当前目录", text: $filter).padding(.horizontal, 10)
                    if let problem { Text(problem).padding() }
                    else if loading { WaitingIndicator() }
                    List(entries.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) },
                         selection: $selected) { item in
                        if item.kind == .directory {
                            Button { enter(item.path) } label: {
                                HStack {
                                    Label(item.name, systemImage: "folder").lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        } else {
                            Label(item.name, systemImage: item.kind == .symlink ? "link" : item.kind == .submodule ? "shippingbox" : "doc")
                                .lineLimit(1).truncationMode(.middle).help(item.name).tag(item.path)
                        }
                    }.listStyle(.sidebar)
                }.frame(minWidth: 220, idealWidth: 300, maxWidth: 470)
                Group {
                    if let entry = entries.first(where: { $0.path == selected }) {
                        HistoryFilePreview(model: model, repository: repository, commit: commit.id, entry: entry).id(entry.path)
                    } else { Text("选择文件，查看此版本的内容").foregroundStyle(.secondary) }
                }.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: min(1140, screen.width - 80), height: min(720, screen.height - 100))
        .task(id: folder) {
            do {
                let children = try await repository.historyDirectory(commit: commit.id, path: folder)
                if !Task.isCancelled { entries = children; loading = false }
            } catch { if !Task.isCancelled { problem = error.localizedDescription; loading = false } }
        }
    }

    private func enter(_ path: String) {
        selected = nil; filter = ""; problem = nil; entries = []; loading = true
        folder = path
    }
}

private struct HistoryFilePreview: View {
    let model: FolmiModel
    @State private var restoring = false
    let repository: GitRepository
    let commit: String
    let entry: HistoryEntry
    @State private var text: String?
    @State private var preview: (URL, FilePreviewKind)?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(entry.path).lineLimit(1).truncationMode(.middle).help(entry.path).textSelection(.enabled)
                Spacer()
                Text("只读").foregroundStyle(.secondary)
                if text != nil && entry.kind == .file {
                    Button("恢复部分代码…") { restoring = true }.disabled(model.busy)
                }
            }.padding(10)
            Divider()
            Group {
                if entry.kind == .submodule { Text("子模块提交 " + entry.object).textSelection(.enabled) }
                else if let problem { Text(problem).foregroundStyle(.secondary) }
                else if let text { ReadOnlyCodeText(text: text) }
                else if let (url, kind) = preview { FilePreviewView(url: url, kind: kind, revision: entry.object) }
                else { WaitingIndicator() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $restoring) {
            HistoryRestoreSheet(model: model, request: .init(path: entry.path, commit: commit)).folmiSheetStyle()
        }
        .task {
            guard entry.kind != .submodule else { return }
            let version = FileVersion.object(commit + ":" + entry.path)
            if entry.kind == .file, let kind = FilePreviewKind(path: entry.path) {
                switch await ChangePreviewFiles.load(version, path: entry.path, repository: repository) {
                case let .file(url): preview = (url, kind)
                case .failed(let message): problem = message
                case .missing: problem = "此版本中找不到文件。"
                case .tooLarge: problem = "文件超过 64 MB，无法预览。"
                }
            } else {
                do {
                    guard let data = try await repository.bytes(of: version, limit: 4 * 1024 * 1024),
                          !data.contains(0), let source = String(data: data, encoding: .utf8) else {
                        problem = "无法以 UTF-8 文本预览此文件。"; return
                    }
                    text = entry.kind == .symlink ? "链接指向 " + source : source
                } catch FolmiError.outputLimit { problem = "文本超过 4 MB，无法预览。" }
                catch { problem = error.localizedDescription }
            }
        }
    }
}
