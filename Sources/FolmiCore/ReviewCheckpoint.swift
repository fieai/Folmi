import CryptoKit
import Foundation

/// Only content identities and existing Git object names go to project preferences.
/// Uncommitted text is never written to Git or the preferences by this comparison.
public struct ReviewCheckpoint: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        let disk: String
        let index: String?
        let original: String?
        let staged: Bool
        let working: Bool
        let accepted: Bool
    }
    public let date: Date
    public let head: String?
    public let branch: String
    public let files: [String: Item]

    public struct Change: Sendable, Identifiable, Equatable {
        public enum Kind: String, CaseIterable, Sendable {
            case revised = "收下后又改", added = "新增改动", updated = "继续修改", index = "暂存内容变化", reverted = "已还原"
        }
        public let path: String
        public let kind: Kind
        public var id: String { path }
    }

    public func changes(since old: ReviewCheckpoint) -> [Change]? {
        guard branch == old.branch, head == old.head else { return nil }
        var changes = [Change]()
        for path in files.keys.sorted() {
            guard let item = files[path] else { continue }
            guard let previous = old.files[path] else {
                changes.append(Change(path: path, kind: .added)); continue
            }
            if item.disk != previous.disk || item.original != previous.original {
                changes.append(Change(path: path, kind: previous.accepted ? .revised : .updated))
            } else if item.index != previous.index && (previous.staged || (item.staged && item.working)) {
                changes.append(Change(path: path, kind: .index))
            }
        }
        for path in old.files.keys.sorted() where files[path] == nil {
            changes.append(Change(path: path, kind: .reverted))
        }
        return changes
    }
}

public struct ReviewCapture: Sendable {
    public let checkpoint: ReviewCheckpoint
    public let fingerprint: String
    fileprivate let contents: [String: Data]
}

extension GitRepository {
    public func reviewCapture(expectedFingerprint: String, accepted: Set<String>) async throws -> ReviewCapture {
        let current = try require(expectedFingerprint)
        let result = try await read { git in
            var files = [String: ReviewCheckpoint.Item](), contents = [String: Data]()
            var budget = 24 * 1024 * 1024
            var index = [String: String]()
            let paths = Set(current.files.map(\.path))
            if !paths.isEmpty {
                for entry in try git.run(["ls-files", "-s", "-z"]).text.split(separator: "\0") {
                    guard let tab = entry.firstIndex(of: "\t") else { continue }
                    let path = String(entry[entry.index(after: tab)...])
                    guard paths.contains(path) else { continue }
                    index[path, default: ""] += String(entry[..<tab]) + "\n"
                }
            }
            for file in current.files {
                let path = file.path
                let url = git.directory.appendingPathComponent(path)
                let disk: String
                if file.isSubmodule {
                    disk = "submodule:" + (file.revision ?? file.worktreeCode)
                } else if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
                    let data = Data(target.utf8)
                    disk = "link:" + SHA256.hash(data: data).description
                    if data.count <= budget { contents[path] = data; budget -= data.count }
                } else if let regular = Self.workingFileURL(path, root: git.directory) {
                    let handle = try FileHandle(forReadingFrom: regular)
                    defer { try? handle.close() }
                    var hash = SHA256(), kept: Data? = Data()
                    while let chunk = try handle.read(upToCount: 128 * 1024), !chunk.isEmpty {
                        hash.update(data: chunk)
                        if (kept?.count ?? 0) + chunk.count <= min(budget, 4 * 1024 * 1024) { kept?.append(chunk) }
                        else { kept = nil }
                    }
                    disk = (FileManager.default.isExecutableFile(atPath: regular.path) ? "x:" : "f:") + hash.finalize().description
                    if let kept { contents[path] = kept; budget -= kept.count }
                } else if file.worktreeCode == "D" || file.indexCode == "D" {
                    disk = "-"
                } else {
                    throw FolmiError.unsupported("无法安全读取「\(path)」，请检查文件状态后再试。")
                }
                files[path] = .init(disk: disk, index: index[path], original: file.originalPath, staged: file.hasStaged,
                                    working: file.hasWorking, accepted: file.hasStaged && accepted.contains(path))
            }
            return ReviewCapture(checkpoint: ReviewCheckpoint(date: Date(), head: current.head, branch: current.branch, files: files),
                                 fingerprint: expectedFingerprint, contents: contents)
        }
        _ = try require(expectedFingerprint)
        return result
    }

    public func reviewChangeDiff(_ change: ReviewCheckpoint.Change, since old: ReviewCheckpoint,
                                 cached: ReviewCapture?, current: ReviewCapture) async throws -> FileDiff {
        let path = change.path, previous = old.files[path], now = current.checkpoint.files[path]
        _ = try require(current.fingerprint)
        let index = change.kind == .index
        func blob(_ item: ReviewCheckpoint.Item?) async throws -> Data? {
            guard let record = item?.index else { return nil }
            let fields = record.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, fields[2] == "0", fields[1].allSatisfy(\.isHexDigit) else {
                throw FolmiError.unsupported("存在未解决的冲突，请在改动列表查看。")
            }
            let object = String(fields[1])
            return try await read { git in try git.run(["cat-file", "blob", object], stdoutLimit: 16 * 1024 * 1024).stdout }
        }
        func base() async throws -> Data? {
            guard let head = old.head else { return nil }
            return try await bytes(of: .object(head + ":" + (now?.original ?? path)))
        }
        let before: Data?, after: Data?
        if index { before = try await blob(previous); after = try await blob(now) }
        else {
            if previous == nil { before = try await base() }
            else if previous?.disk == "-" { before = nil }
            else if let cached, cached.checkpoint.date == old.date, let data = cached.contents[path] { before = data }
            else if previous?.working == false { before = try await blob(previous) }
            else { throw FolmiError.unsupported("上次未暂存的原文只在当前会话保留，较大文件仅记录摘要。可打开当前差异查看。") }
            if now == nil { after = try await base() }
            else if now?.disk == "-" { after = nil }
            else if let data = current.contents[path] { after = data }
            else { after = try await bytes(of: .worktree(path), limit: 16 * 1024 * 1024) }
        }
        if before == after { throw FolmiError.unsupported("文件内容相同，路径、权限或暂存状态有变化。") }
        return try await contentDiff(path: path, before: before, after: after)
    }
}
