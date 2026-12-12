import CryptoKit
import SwiftUI
import FolmiCore

/// The default history lives in this project session. Persistence is opt-in per file, so a save of a secret
/// does not silently make a second copy on disk. The store never receives unsaved drafts.
@MainActor
final class EditorHistory {
    struct Version: Identifiable, Codable, Equatable {
        let id: UUID
        let date: Date
        let text: String
    }

    private let root: URL
    private let directory: URL
    private let manager = FileManager.default
    private var memory: [String: [Version]] = [:]
    private static let maximumBytes = 8 * 1_024 * 1_024

    init(root: URL, directory: URL = WorkspaceStore.defaultURL.deletingLastPathComponent().appendingPathComponent("EditorHistory")) {
        self.root = root
        self.directory = directory
    }

    private func file(_ path: String) -> URL {
        let key = SHA256.hash(data: Data((root.path + "\0" + path).utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key + ".plist")
    }

    func persists(_ path: String) -> Bool { manager.fileExists(atPath: file(path).path) }

    func versions(_ path: String) throws -> [Version] {
        guard persists(path) else { return memory[path] ?? [] }
        let url = file(path)
        try checkDirectory()
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? Int ?? Int.max) <= 2 * Self.maximumBytes + 8192 else { throw FileEditorError.unsafePath }
        let records = try PropertyListDecoder().decode([Version].self, from: Data(contentsOf: url))
        guard records.count <= 20, records.allSatisfy({ !$0.text.contains("\0") && $0.text.utf8.count <= 2 * 1_024 * 1_024 }) else {
            throw FileEditorError.unsupportedText
        }
        return records
    }

    private func checkDirectory() throws {
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let mode = attributes[.posixPermissions] as? Int, mode & 0o077 == 0,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw FolmiError.unsupported("本地历史目录的权限不安全，未读取或写入。")
        }
    }

    private func write(_ records: [Version], path: String) throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        let destination = file(path)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(records).write(to: destination, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    func setPersistent(_ enabled: Bool, path: String) throws {
        let current = try versions(path)
        if enabled {
            try write(current, path: path)
            memory[path] = nil
        } else {
            try clear(path)
            remember(current, path: path)
        }
    }

    func clear(_ path: String) throws {
        if persists(path) {
            try checkDirectory()
            guard try manager.attributesOfItem(atPath: file(path).path)[.type] as? FileAttributeType == .typeRegular else {
                throw FileEditorError.unsafePath
            }
            try manager.removeItem(at: file(path))
        }
        memory[path] = nil
    }

    func saved(path: String, before: String, after: String) throws {
        var records = try versions(path)
        for text in [before, after] where records.first?.text != text {
            records.insert(Version(id: UUID(), date: Date(), text: text), at: 0)
        }
        var bytes = 0
        records = Array(records.prefix(20).prefix { bytes += $0.text.utf8.count; return bytes <= Self.maximumBytes })
        if persists(path) { try write(records, path: path) }
        else { remember(records, path: path) }
    }

    private func remember(_ records: [Version], path: String) {
        memory[path] = records
        var size = memory.values.flatMap { $0 }.reduce(0) { $0 + $1.text.utf8.count }
        while size > 4 * Self.maximumBytes, let oldest = memory.min(by: {
            ($0.value.first?.date ?? .distantPast) < ($1.value.first?.date ?? .distantPast)
        }) {
            memory[oldest.key] = nil
            size -= oldest.value.reduce(0) { $0 + $1.text.utf8.count }
        }
    }
}

struct EditorHistorySheet: View {
    let workspace: EditorWorkspace
    let document: EditorDocument
    @State private var records: [EditorHistory.Version] = []
    @State private var selected: UUID?
    @State private var persistent = false
    @State private var error: String?
    @State private var confirmClear = false
    @State private var confirmRestore = false
    @State private var confirmStorage = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let version = records.first { $0.id == selected }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本地保存历史").font(.headline)
                Text(document.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Toggle("退出后保留这个文件的历史", isOn: Binding(get: { persistent }, set: { _ in confirmStorage = true }))
                Spacer()
                Button("清除历史…", role: .destructive) { confirmClear = true }.disabled(records.isEmpty)
            }
            Text(persistent ? "历史在这台 Mac 上以明文保留，最多 20 个版本、8 MiB。" :
                     "默认仅在当前项目会话中保留，最多 20 个版本、8 MiB。只记录成功保存的文本。")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            if records.isEmpty {
                ContentUnavailableView("暂无保存记录", systemImage: "clock.arrow.circlepath",
                                       description: Text("在编辑器里保存一次，即可回看保存前后的文字。"))
            } else {
                HSplitView {
                    List(records, selection: $selected) { record in
                        VStack(alignment: .leading) {
                            Text(record.date.formatted(date: .abbreviated, time: .standard))
                            Text(record.text == document.text ? "与当前内容相同" : "\(record.text.utf8.count) 字节")
                                .font(.caption).foregroundStyle(.secondary)
                        }.tag(record.id)
                    }.frame(minWidth: 160, idealWidth: 182, maxWidth: 230)
                    if let version { comparison(version).id(version.id) }
                }
            }
            HStack {
                Text("先恢复为草稿，按 ⌘S 才会写入磁盘。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("恢复为草稿…") { confirmRestore = true }.disabled(version == nil || version?.text == document.text)
            }
        }
        .padding(18).frame(minWidth: 720, idealWidth: 900, minHeight: 410, idealHeight: 550)
        .onAppear { load() }
        .alert("恢复为草稿？", isPresented: $confirmRestore) {
            Button("恢复") {
                guard let version else { return }
                do { try workspace.restoreHistory(document, version: version); dismiss() }
                catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(document.isDirty ? "会替换未保存的文字。继续编辑或保存之前，可从「更多」里取回原草稿。" : "不会改动磁盘文件，可在「更多」里撤回。")
        }
        .alert(persistent ? "移除这台 Mac 上保留的历史？" : "允许在这台 Mac 上保留该文件的历史？", isPresented: $confirmStorage) {
            Button(persistent ? "移除" : "允许保留") { load { try workspace.history.setPersistent(!persistent, path: document.id) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(persistent ? "历史仅保留在当前会话中。" : "现有和将来的保存版本会以明文写到项目外的用户专用目录。含密钥或个人信息的文件请保持关闭。")
        }
        .alert("清除这个文件的历史？", isPresented: $confirmClear) {
            Button("清除", role: .destructive) { load { try workspace.history.clear(document.id) } }
            Button("取消", role: .cancel) {}
        } message: { Text("此操作会移除所有本地保存记录并关闭退出后保留，不会改动当前文件。此操作无法撤回。") }
    }

    private func comparison(_ version: EditorHistory.Version) -> some View {
        let changes = GutterDiff.changes(base: version.text, current: document.text)
        return HStack {
            VStack {
                Text("历史版本").font(.caption)
                ReadOnlyCodeText(text: version.text, changed: changes.map(\.old), tint: .systemRed)
            }
            VStack {
                Text("当前内容").font(.caption)
                ReadOnlyCodeText(text: document.text, changed: changes.map(\.new), tint: .systemGreen)
            }
        }
    }

    private func load(_ action: () throws -> Void = {}) {
        do {
            try action()
            records = try workspace.history.versions(document.id)
            persistent = workspace.history.persists(document.id)
            selected = records.first(where: { $0.text != document.text })?.id ?? records.first?.id
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
