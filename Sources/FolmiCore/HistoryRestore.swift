import Foundation

/// Rows pair a replacement's two sides. Applying a subset must preserve the order of
/// *unselected* lines too, even in a run of several adjacent replacements.
public struct HistoryRestorePlan: Sendable {
    public struct Row: Identifiable, Sendable {
        public let id: Int
        public let historical: Int?
        public let current: Int?
    }
    public struct Block: Identifiable, Sendable {
        public let id: Int
        public let rows: [Row]
        fileprivate let range: Range<Int>
    }

    public let blocks: [Block]
    public let historical: [String]
    public let current: [String]
    fileprivate let file: WorktreeFile
    fileprivate let fingerprint: String
    fileprivate let permissions: Int

    fileprivate init(source: Data, file: WorktreeFile, fingerprint: String, permissions: Int) throws {
        // Split on the LF byte, not a Swift Character, so CRLF and a missing final LF survive.
        func lines(_ data: Data) throws -> [String] {
            guard !data.contains(0), let text = UTF8Text.decode(data) else {
                throw FolmiError.unsupported("只能按行恢复 UTF-8 文本文件。")
            }
            var result = [String]()
            var start = text.utf8.startIndex
            while let lf = text.utf8[start...].firstIndex(of: 10) {
                let end = text.utf8.index(after: lf)
                result.append(String(text[start..<end]))
                start = end
            }
            if start < text.endIndex { result.append(String(text[start...])) }
            return result
        }
        self.file = file
        self.fingerprint = fingerprint
        self.permissions = permissions
        historical = try lines(source)
        current = try lines(file.data ?? Data())
        var next = 0
        blocks = LineDiff.changes(old: historical, new: current).map { change in
            let first = next
            let rows = (0..<max(change.old.count, change.new.count)).map { offset in
                defer { next += 1 }
                return Row(id: next, historical: offset < change.old.count ? change.old.lowerBound + offset : nil,
                           current: offset < change.new.count ? change.new.lowerBound + offset : nil)
            }
            return Block(id: first, rows: rows, range: change.new)
        }
    }

    public func result(selecting ids: Set<Int>) throws -> String {
        guard !ids.isEmpty, let last = blocks.last?.rows.last, ids.allSatisfy({ (0...last.id).contains($0) }) else {
            throw FolmiError.invalidSelection
        }
        var result = "", cursor = 0
        let separator = current.first?.hasSuffix("\r\n") == true ? "\r\n" : "\n"
        func append(_ line: String) {
            if !result.isEmpty, result.utf8.last != 10 { result += separator }
            result += line
        }
        for block in blocks {
            for line in current[cursor..<block.range.lowerBound] { append(line) }
            for row in block.rows {
                if ids.contains(row.id) {
                    if let n = row.historical { append(historical[n]) }
                } else if let n = row.current { append(current[n]) }
            }
            cursor = block.range.upperBound
        }
        for line in current[cursor...] { append(line) }
        return result
    }
}

extension GitRepository {
    public func historyRestorePlan(path: String, commit: String, expectedFingerprint: String) async throws -> HistoryRestorePlan {
        let state = try require(expectedFingerprint)
        guard !state.files.contains(where: { $0.path == path && $0.isConflict }) else {
            throw FolmiError.unsupported("请先解决这个文件的冲突。")
        }
        return try await read { git in
            let id = try self.verifiedCommit(commit, git: git)
            let entry = try git.run(["ls-tree", "-z", id, "--", path]).text
            guard let tab = entry.firstIndex(of: "\t"), entry[entry.index(after: tab)...] == path + "\0",
                  entry.hasPrefix("100644 ") || entry.hasPrefix("100755 ") else {
                throw FolmiError.unsupported("此版本中没有这个普通文件。")
            }
            let file = try Self.readWorktreeFile(path, root: git.directory)
            guard file.linkDestination == nil else { throw FolmiError.unsupported("不能按行恢复符号链接。") }
            let data = try git.run(["cat-file", "--filters", id + ":" + path], stdoutLimit: 4 * 1024 * 1024).stdout
            return try HistoryRestorePlan(source: data, file: file, fingerprint: expectedFingerprint,
                                          permissions: file.permissions ?? (entry.hasPrefix("100755 ") ? 0o755 : 0o644))
        }
    }

    public func restoreLines(_ plan: HistoryRestorePlan, selecting ids: Set<Int>) async throws -> UndoStep {
        let text = try plan.result(selecting: ids)
        _ = try require(plan.fingerprint)
        let root = try runner().directory
        let path = plan.file.path
        guard try Self.readWorktreeFile(path, root: root) == plan.file else { throw FolmiError.staleSnapshot }
        try Self.writeWorktreeFile(WorktreeFile(path: path, data: Data(text.utf8), permissions: plan.permissions), root: root)
        return .worktree([plan.file])
    }
}
