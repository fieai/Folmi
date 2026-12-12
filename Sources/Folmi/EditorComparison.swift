import SwiftUI
import FolmiCore

struct EditorComparison: Identifiable, Sendable {
    struct Side: Sendable {
        enum Content: Sendable {
            case text(String)
            case preview(URL, FilePreviewKind, String)
        }
        let title: String
        let path: String
        let content: Content
    }
    let id = UUID()
    let first: Side
    let second: Side

    static func clipboard(path: String, source: String, selection: Bool, clipboard: String?) throws -> Self {
        guard let clipboard else { throw FolmiError.unsupported("剪贴板里没有可对比的文字。") }
        guard clipboard.utf8.count <= 2 * 1_024 * 1_024 else { throw FileEditorError.tooLarge }
        guard let text = EditorWorkspace.readerText(Data(clipboard.utf8)) else { throw FileEditorError.unsupportedText }
        return Self(first: Side(title: selection ? path + "（选区）" : path, path: path, content: .text(source)),
                    second: Side(title: "剪贴板", path: path, content: .text(text)))
    }
}

struct EditorComparisonSheet: View {
    let comparison: EditorComparison
    var preferFields = false
    @State private var changes: [LineDiff.Change] = []
    @State private var fields: [StructuredDifference]?
    @State private var showFields = false
    @State private var ready = false
    @Environment(\.dismiss) private var dismiss

    private var canParse: Bool {
        StructuredDifference.supports(comparison.first.path) && StructuredDifference.supports(comparison.second.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("对比文件").font(.headline)
                if let fields {
                    Picker("对比方式", selection: $showFields) {
                        Text("文本").tag(false)
                        Text("字段 · \(fields.count)").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                } else if ready && canParse {
                    Text("无法按字段解析，已保留文本对比。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if !ready {
                WaitingIndicator("正在对比…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showFields, let fields {
                Text("\(comparison.first.title) → \(comparison.second.title)")
                    .lineLimit(1).truncationMode(.middle).font(.caption.monospaced())
                if fields.isEmpty {
                    ContentUnavailableView("没有发现字段值变化", systemImage: "equal",
                                           description: Text("可切到文本查看格式、注释和顺序变化。"))
                } else {
                    Table(fields) {
                        TableColumn("字段") { row in Text(row.path).help(row.path) }
                        TableColumn("原值") { row in fieldValue(row.before, color: .red) }
                        TableColumn("新值") { row in fieldValue(row.after, color: .green) }
                    }.font(.body.monospaced()).textSelection(.enabled)
                }
            } else {
                HSplitView {
                    side(comparison.first, ranges: changes.map(\.old), tint: .systemRed)
                    side(comparison.second, ranges: changes.map(\.new), tint: .systemGreen)
                }
                if case .text = comparison.first.content, case .text = comparison.second.content {
                    Text(changes.isEmpty ? "两侧文字相同，已忽略编码标记和换行格式。" : "共 \(changes.count) 处差异，左侧红色为原文，右侧绿色为新内容。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(18).frame(minWidth: 680, idealWidth: 900, minHeight: 400, idealHeight: 560)
        .task(id: comparison.id) {
            guard case .text(let old) = comparison.first.content, case .text(let new) = comparison.second.content else {
                ready = true
                return
            }
            let oldPath = comparison.first.path, newPath = comparison.second.path
            let result = await Task.detached(priority: .userInitiated) {
                (GutterDiff.changes(base: old, current: new),
                 StructuredDifference.compare(before: old, after: new, oldPath: oldPath, newPath: newPath))
            }.value
            guard !Task.isCancelled else { return }
            changes = result.0
            fields = result.1
            showFields = preferFields && fields != nil
            ready = true
        }
    }

    private func fieldValue(_ value: String?, color: Color) -> some View {
        Text(value ?? "不存在").foregroundStyle(value == nil ? Color.secondary : color)
            .lineLimit(2).help(value ?? "不存在")
    }

    private func side(_ side: EditorComparison.Side, ranges: [Range<Int>], tint: NSColor) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(side.title).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(side.title)
            switch side.content {
            case .text(let text): ReadOnlyCodeText(text: text, changed: ranges, tint: tint)
            case let .preview(url, kind, revision): FilePreviewView(url: url, kind: kind, revision: revision)
            }
        }.frame(minWidth: 245, maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Load full versions only when requested. A partial Git patch cannot reliably describe nested changes.
struct StructuredComparisonButton: View {
    let diff: FileDiff
    let titles: (old: String, new: String)?
    @Environment(\.gitRepository) private var repository
    @State private var comparison: EditorComparison?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        if let repository, let versions = diff.versions {
            HStack {
                Button("按字段对比…") {
                    loading = true
                    Task {
                        defer { loading = false }
                        do {
                            let path = diff.file.path
                            let first = try await text(versions.old, repository: repository)
                            let second = try await text(versions.new, repository: repository)
                            comparison = EditorComparison(first: .init(title: titles?.old ?? "原文件", path: path, content: .text(first)),
                                                          second: .init(title: titles?.new ?? path, path: path, content: .text(second)))
                        } catch { self.error = error.localizedDescription }
                    }
                }.controlSize(.small).disabled(loading)
                if loading { WaitingIndicator().controlSize(.small) }
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .sheet(item: $comparison) { EditorComparisonSheet(comparison: $0, preferFields: true) }
            .alert("无法按字段对比", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("知道了", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }

    private func text(_ version: FileVersion?, repository: GitRepository) async throws -> String {
        guard let version else { return "" }
        let limit = 2 * 1_024 * 1_024
        guard let data = try await repository.bytes(of: version, limit: limit), data.count <= limit,
              let text = EditorWorkspace.readerText(data) else { throw FileEditorError.unsupportedText }
        return text
    }
}
