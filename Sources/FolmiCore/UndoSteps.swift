import CryptoKit
import Darwin
import Foundation

/// What one undoable action changed, recorded before it ran. Undoing a step restores what it holds and returns the
/// step that redoes it, so undo and redo are the same operation.
public enum UndoStep: Sendable, Equatable {
    /// Work-tree files as they were, including links and paths that did not exist.
    case worktree([WorktreeFile])
    case linkedCheckout(WorktreeInfo, restore: Bool)
    /// Index entries as they were; `entry == nil` means the path was not in the index.
    case index([IndexSnapshot])
    /// Undo points `branch` (a full ref like `refs/heads/main`; nil: detached HEAD) at `restore` (nil: no commit
    /// yet), if HEAD is still on that branch and it still points at `current`. Index and work tree are left alone,
    /// like `git reset --soft`.
    case head(restore: String?, current: String?, branch: String?)
    /// Undo moves `branch` and the files back to `restore`, if HEAD is still on that branch at `current`: uncommitted
    /// changes (staged or not) are carried along, and git refuses, changing nothing, where they would be lost.
    case reset(restore: String, current: String, branch: String?)
    /// Undo points `ref` (a full ref such as `refs/heads/x` or `refs/tags/v1`) at `restore` (nil: deletes it), if it
    /// still points at `current` (nil: must not exist). Used for branches and tags made or removed.
    case ref(ref: String, restore: String?, current: String?)
    /// Undo renames branch `to` back to `from` (short names).
    case renameBranch(from: String, to: String)
    case branchSwitch(BranchSwitchUndo)
    /// Undo moves the work-tree file or folder at `current` back to `restore`, never over something already there.
    case move(restore: String, current: String)
    /// `path` was sent to the Trash and sits at `trashed` (an absolute path): undo puts it back. With `trashed == nil`
    /// it is in place again, and undo (the redo of putting it back) sends it to the Trash once more.
    case trash(path: String, trashed: String?)
    /// A stash action to take back (see `StashUndo`).
    case stash(StashUndo)
    /// Undo removes the remote `current` (nil: none) and adds back `restore` (nil: none) with its tracking branches.
    case remote(restore: RemoteRecord?, current: RemoteRecord?)
    /// Several steps that undo together, newest last.
    case group([UndoStep])

    public var paths: [String] {
        switch self {
        case .worktree(let files): return files.map(\.path)
        case .index(let entries): return entries.map(\.path)
        case .move(let restore, let current): return [restore, current]
        case .trash(let path, _): return [path]
        case .head, .reset, .stash, .ref, .renameBranch, .branchSwitch, .remote, .linkedCheckout: return []
        case .group(let steps): return steps.flatMap(\.paths)
        }
    }
}

public struct WorktreeFile: Sendable, Equatable, Codable {
    public let path: String
    public let data: Data?
    public let permissions: Int?
    public let linkDestination: String?
    // Large undo copies are private and live only as long as their undo entries.
    fileprivate var backup: WorktreeBackup? = nil
    private enum CodingKeys: String, CodingKey { case path, data, permissions, linkDestination }

    public init(path: String, data: Data?, permissions: Int?, linkDestination: String? = nil) {
        self.path = path; self.data = data; self.permissions = permissions; self.linkDestination = linkDestination
    }
}

private final class WorktreeBackup: Sendable, Equatable {
    private let directory: URL
    private let digest: SHA256Digest
    var file: URL { directory.appendingPathComponent("contents") }

    init(copying source: URL) throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("folmi-undo-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let copy = folder.appendingPathComponent("contents")
            try manager.copyItem(at: source, to: copy)
            guard try manager.attributesOfItem(atPath: copy.path)[.type] as? FileAttributeType == .typeRegular else {
                throw FolmiError.staleSnapshot
            }
            let handle = try FileHandle(forReadingFrom: copy); defer { try? handle.close() }
            var hash = SHA256()
            while let chunk = try handle.read(upToCount: 128 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
            directory = folder
            digest = hash.finalize()
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
    static func == (lhs: WorktreeBackup, rhs: WorktreeBackup) -> Bool { lhs.digest == rhs.digest }
}

public struct IndexSnapshot: Sendable, Equatable {
    public let path: String
    public let mode: String?
    public let object: String?
    let intentToAdd: Bool
    public init(path: String, mode: String?, object: String?, intentToAdd: Bool = false) {
        self.path = path; self.mode = mode; self.object = object; self.intentToAdd = intentToAdd
    }
}

extension GitRepository {
    // MARK: Capture

    /// The listed work-tree files as they are now. Large copies can be kept on disk for session-only undo.
    public func captureWorktree(_ paths: [String], allowLargeFiles: Bool = false) async throws -> UndoStep {
        .worktree(try Self.captureWorktreeFiles(paths, root: runner().directory, allowLargeFiles: allowLargeFiles))
    }

    /// The editor checks the disk bytes on save. Also check the index and the
    /// displayed patch, so an edit cannot silently apply to a different comparison.
    public func captureDiffEdit(_ diff: FileDiff) async throws -> UndoStep {
        guard diff.area == .working, !diff.file.isConflict, !diff.isBinary, !diff.file.isSubmodule else {
            throw FolmiError.unsupported("只能直接编辑工作区的文本差异。")
        }
        let fresh = try makeDiff(for: diff.file, area: .working)
        guard fresh.snapshotFingerprint == diff.snapshotFingerprint, fresh.fingerprint == diff.fingerprint,
              fresh.rawPatch == diff.rawPatch else { throw FolmiError.staleSnapshot }
        return try await captureWorktree([diff.file.path])
    }

    private static func captureWorktreeFiles(_ paths: [String], root: URL, allowLargeFiles: Bool) throws -> [WorktreeFile] {
        try Set(paths).sorted().map { try readWorktreeFile($0, root: root, allowLargeFiles: allowLargeFiles) }
    }

    static func readWorktreeFile(_ path: String, root: URL, allowLargeFiles: Bool = false) throws -> WorktreeFile {
        let url = try worktreeFileURL(path, root: root)
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // Only a file that is really not there is recorded as absent: undoing then removes it.
            return WorktreeFile(path: path, data: nil, permissions: nil)
        }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return WorktreeFile(path: path, data: nil, permissions: nil,
                                linkDestination: try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
        }
        // Anything else (no permission, an unreadable folder) is not "absent"; recording it so would delete it on undo.
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw FolmiError.unsupported("\(path) 不是普通文件，无法撤销。")
        }
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        if ((attributes[.size] as? NSNumber)?.intValue ?? 0) > 32 * 1024 * 1024 {
            guard allowLargeFiles else { throw FolmiError.unsupported("\(path) 超过 32 MiB，无法记录撤销。") }
            var file = WorktreeFile(path: path, data: nil, permissions: mode)
            file.backup = try WorktreeBackup(copying: url)
            return file
        }
        return WorktreeFile(path: path, data: try Data(contentsOf: url), permissions: mode)
    }

    /// The index entries of the listed paths as they are now. Conflicted paths (several stages) are refused.
    public func captureIndex(_ paths: [String]) async throws -> UndoStep {
        let git = try runner()
        var result: [IndexSnapshot] = []
        for path in Set(paths).sorted() {
            let records = try git.run(["ls-files", "-s", "-z", "--", path]).text.split(separator: "\0").map(String.init)
                .filter { record in record.firstIndex(of: "\t").map { String(record[record.index(after: $0)...]) == path } ?? false }
            if records.isEmpty { result.append(IndexSnapshot(path: path, mode: nil, object: nil)); continue }
            guard records.count == 1, let tab = records[0].firstIndex(of: "\t") else {
                throw FolmiError.unsupported("\(path) 处于冲突状态，无法记录撤销。")
            }
            let fields = records[0][..<tab].split(separator: " ")
            guard fields.count == 3, fields[2] == "0" else { throw FolmiError.unsupported("\(path) 处于冲突状态，无法记录撤销。") }
            let object = String(fields[1])
            result.append(IndexSnapshot(path: path, mode: String(fields[0]), object: object,
                                        intentToAdd: try Self.isIntentToAdd(path, object: object, git: git)))
        }
        return .index(result)
    }

    private static func isIntentToAdd(_ path: String, object: String, git: GitProcess) throws -> Bool {
        guard emptyBlobObjects.contains(object) else { return false }
        let output = try git.run(["ls-files", "--debug", "--", path]).text
        let flags = output.split(separator: "\n").last?.components(separatedBy: "\tflags: ").last.flatMap { UInt32($0, radix: 16) }
        return (flags ?? 0) & 0x2000_0000 != 0
    }

    private static let emptyBlobObjects: Set<String> = {
        let header = Data("blob 0\0".utf8)
        return [Insecure.SHA1.hash(data: header).map { String(format: "%02x", $0) }.joined(),
                SHA256.hash(data: header).map { String(format: "%02x", $0) }.joined()]
    }()

    /// The same paths captured again now, to tell whether anything touched them since a step was recorded.
    public func recapture(_ step: UndoStep) async throws -> UndoStep {
        switch step {
        case .worktree(let files): return try await captureWorktree(files.map(\.path), allowLargeFiles: true)
        case .index(let entries): return try await captureIndex(entries.map(\.path))
        case .head, .reset, .stash, .ref, .renameBranch, .branchSwitch, .move, .trash, .remote, .linkedCheckout: return step
        case .group(let steps):
            var result: [UndoStep] = []
            for step in steps { result.append(try await recapture(step)) }
            return .group(result)
        }
    }

    /// The branch HEAD is on, as a full ref (`refs/heads/main`), also before its first commit; nil when detached.
    public func currentBranchRef() async throws -> String? {
        try Self.branchRef(try runner())
    }

    static func branchRef(_ git: GitProcess) throws -> String? {
        let result = try git.run(["symbolic-ref", "-q", "HEAD"], allowFailure: true)
        guard result.status == 0 else { return nil }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The ref an undo recorded on `branch` may move: refused when HEAD is now on another branch, even one at the
    /// same commit, since the step belongs to the branch it was recorded on.
    static func refToMove(_ branch: String?, _ git: GitProcess) throws -> String {
        let now = try branchRef(git)
        guard now == branch else {
            func name(_ ref: String?) -> String { ref.map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst(11)) : $0 } ?? "游离 HEAD" }
            throw FolmiError.unsupported("这一步记录在「\(name(branch))」上，现在在「\(name(now))」。切回「\(name(branch))」再撤销，免得改错分支。")
        }
        return branch ?? "HEAD"
    }

    public func currentHead() async throws -> String? {
        let result = try runner().run(["rev-parse", "--verify", "--quiet", "HEAD"], allowFailure: true)
        guard result.status == 0 else { return nil }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Undo

    /// Restores what `step` recorded and returns the step that puts back what was there just before.
    public func undo(_ step: UndoStep) async throws -> UndoStep {
        switch step {
        case let .linkedCheckout(info, restore): return try undoCheckout(info, restore: restore)
        case .worktree(let files):
            let root = try runner().directory
            let current = try files.map { try Self.readWorktreeFile($0.path, root: root, allowLargeFiles: true) }
            var touched: [WorktreeFile] = []
            do {
                for (file, previous) in zip(files, current) where file != previous {
                    touched.append(previous)
                    try Self.writeWorktreeFile(file, root: root)
                }
            } catch {
                for previous in touched.reversed() { try Self.writeWorktreeFile(previous, root: root) }
                throw error
            }
            return .worktree(current)
        case .index(let entries):
            guard case .index(let current) = try await captureIndex(entries.map(\.path)) else { return .index([]) }
            try restoreIndex(entries)
            return .index(current)
        case let .head(restore, current, branch):
            // update-ref checks the old value atomically; an empty old value means "must not exist yet".
            let git = try runner()
            let ref = try Self.refToMove(branch, git)
            if let restore { _ = try git.run(["update-ref", "-m", "Folmi：撤销", ref, restore, current ?? ""]) }
            else if let current { _ = try git.run(["update-ref", "-d", ref, current]) }
            return .head(restore: current, current: restore, branch: branch)
        case let .reset(restore, current, branch):
            let git = try runner()
            let ref = try Self.refToMove(branch, git)
            let head = try git.run(["rev-parse", "--verify", "--quiet", "HEAD"], allowFailure: true).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard head == current else { throw FolmiError.unsupported("之后又有了新的提交或切换，撤销会丢掉它们，所以没有执行。") }
            // The two-way merge a fast-forward does, backwards: files that differ between the commits are updated,
            // staged and unstaged changes elsewhere stay as they are, and any overlap is refused before writing.
            let result = try git.run(["read-tree", "-m", "-u", current, restore], allowFailure: true)
            guard result.status == 0 else {
                throw FolmiError.unsupported("没提交的改动和要恢复的文件有重叠，撤销会覆盖它们，所以没有执行。先提交或暂放改动。")
            }
            _ = try git.run(["update-ref", "-m", "Folmi：撤销", ref, restore, current])
            return .reset(restore: current, current: restore, branch: branch)
        case let .ref(ref, restore, current):
            let git = try runner()
            if let restore { _ = try git.run(["update-ref", "-m", "Folmi：撤销", ref, restore, current ?? ""]) }
            else if let current { _ = try git.run(["update-ref", "-d", ref, current]) }
            return .ref(ref: ref, restore: current, current: restore)
        case let .renameBranch(from, to):
            _ = try runner().run(["branch", "-m", "--", to, from])
            return .renameBranch(from: to, to: from)
        case .branchSwitch(let change):
            return try undoBranchSwitch(change)
        case let .move(restore, current):
            let root = try runner().directory
            let source = try Self.contained(current, root: root), destination = try Self.contained(restore, root: root)
            try Self.makeFolders(for: restore, root: root)
            try Self.move(source, to: destination, named: restore)
            return .move(restore: current, current: restore)
        case let .trash(path, trashed):
            guard let trashed else { return try await trashItem(path) }
            let root = try runner().directory
            guard FileManager.default.fileExists(atPath: trashed) else {
                throw FolmiError.unsupported("废纸篓里已经找不到 \(path) 了（可能已经清空或被放回），没法撤销。")
            }
            try Self.makeFolders(for: path, root: root)
            try Self.move(URL(fileURLWithPath: trashed), to: try Self.contained(path, root: root), named: path)
            return .trash(path: path, trashed: nil)
        case .stash(let change):
            return try await undoStash(change)
        case let .remote(restore, current):
            return try undoRemote(restore: restore, current: current)
        case .group(let steps):
            var inverses: [UndoStep] = []
            do {
                for step in steps.reversed() { inverses.append(try await undo(step)) }
            } catch {
                for inverse in inverses.reversed() { _ = try await undo(inverse) }
                throw error
            }
            return .group(inverses)
        }
    }

    func restoreIndex(_ entries: [IndexSnapshot]) throws {
        try Self.restoreIndex(entries, git: runner())
    }

    static func restoreIndex(_ entries: [IndexSnapshot], git: GitProcess) throws {
        guard !entries.isEmpty else { return }
        let format = try git.run(["rev-parse", "--show-object-format"]).text
        let zero = String(repeating: "0", count: format == "sha256\n" ? 64 : 40)
        let intents = entries.filter(\.intentToAdd)
        for intent in intents {
            let file = try Self.worktreeFileURL(intent.path, root: git.directory)
            let type = try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard type == .typeRegular || type == .typeSymbolicLink else {
                throw FolmiError.unsupported("找不到 \(intent.path)，无法恢复它的预添加状态。")
            }
        }
        var input = ""
        for entry in entries {
            input += "0 \(zero)\t\(entry.path)\0"
            if !entry.intentToAdd, let mode = entry.mode, let object = entry.object { input += "\(mode) \(object)\t\(entry.path)\0" }
        }
        _ = try git.run(["update-index", "-z", "--index-info"], input: Data(input.utf8))
        if !intents.isEmpty {
            _ = try git.run(["add", "--force", "--intent-to-add", "--pathspec-from-file=-", "--pathspec-file-nul"],
                            input: Self.pathspecs(intents.map(\.path)))
        }
    }

    static func writeWorktreeFile(_ file: WorktreeFile, root: URL) throws {
        let url = try worktreeFileURL(file.path, root: root)
        let manager = FileManager.default
        if file.linkDestination != nil || file.backup != nil {
            try makeFolders(for: file.path, root: root)
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".folmi-" + UUID().uuidString)
            defer { try? manager.removeItem(at: temporary) }
            if let destination = file.linkDestination {
                try manager.createSymbolicLink(atPath: temporary.path, withDestinationPath: destination)
            } else if let backup = file.backup {
                try manager.copyItem(at: backup.file, to: temporary)
                if let mode = file.permissions { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path) }
            }
            guard rename(temporary.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }
        guard let data = file.data else {
            // A dangling link is still a work-tree entry. Never remove a directory recursively.
            let attributes: [FileAttributeKey: Any]
            do { attributes = try manager.attributesOfItem(atPath: url.path) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
            guard attributes[.type] as? FileAttributeType != .typeDirectory else {
                throw FolmiError.unsupported("\(file.path) 现在是文件夹，不能把它当作文件移除。")
            }
            try manager.removeItem(at: url)
            return
        }
        try makeFolders(for: file.path, root: root)
        try data.write(to: url, options: .atomic)
        if let permissions = file.permissions { try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
    }

    static func worktreeFileURL(_ path: String, root: URL) throws -> URL {
        let url = try contained(path, root: root)
        var parent = root
        for component in path.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(component))
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: parent.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                    throw FolmiError.unsupported("\(component) 不是普通文件夹，不能操作其中的文件。")
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                break
            }
        }
        return url
    }

    /// A path inside the work tree, never through `..` or an absolute path.
    static func contained(_ path: String, root: URL) throws -> URL {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
            throw FolmiError.unsupported("路径不在项目内：\(path)")
        }
        return root.appendingPathComponent(path)
    }

    // MARK: Discard

    /// Restores tracked work-tree files from the index and removes the chosen untracked files.
    /// The index stays as the user reviewed it, even when a file has changes in both areas.
    public func discardFiles(_ files: [FileChange], expectedFingerprint: String) async throws -> UndoStep {
        let current = try require(expectedFingerprint)
        let git = try runner()
        let available = Set(current.files.filter(\.hasWorking))
        guard !files.isEmpty, files.allSatisfy(available.contains) else { throw FolmiError.staleSnapshot }
        guard !files.contains(where: { $0.isConflict || $0.isSubmodule }) else {
            throw FolmiError.unsupported("先解决冲突。子模块的改动请在子模块里处理。")
        }
        let possibleIntents = files.filter { ["A", "R", "C", "D"].contains($0.worktreeCode) }.map(\.path)
        guard case .index(let entries) = try await captureIndex(possibleIntents) else { throw FolmiError.staleSnapshot }
        let intents = entries.filter(\.intentToAdd)
        let intentPaths = Set(intents.map(\.path))
        let untrackedMoves = Set(entries.filter { $0.mode == nil }.map(\.path))
        if files.contains(where: { intentPaths.contains($0.path) && $0.worktreeCode == "D" }) {
            throw FolmiError.unsupported("预添加的文件已删除，请先取消预添加。")
        }
        var tracked: Set<String> = [], untracked: Set<String> = []
        for file in files {
            if file.isUntracked || intentPaths.contains(file.path) || (file.worktreeCode == "R" && untrackedMoves.contains(file.path)) {
                untracked.insert(file.path)
            }
            else { tracked.insert(file.path) }
            if file.worktreeCode == "R", let original = file.originalPath { tracked.insert(original) }
        }
        let root = git.directory
        let before = try Self.captureWorktreeFiles(Array(tracked.union(untracked)), root: root, allowLargeFiles: true)
        _ = try require(expectedFingerprint)
        var touched = tracked
        do {
            try restoreIndex(intents.map { IndexSnapshot(path: $0.path, mode: nil, object: nil) })
            if !tracked.isEmpty {
                _ = try git.run(["restore", "--worktree", "--no-recurse-submodules", "--pathspec-from-file=-", "--pathspec-file-nul"],
                                input: Self.pathspecs(tracked.sorted()))
            }
            for file in before where untracked.contains(file.path) {
                guard try Self.readWorktreeFile(file.path, root: root, allowLargeFiles: true) == file else { throw FolmiError.staleSnapshot }
                touched.insert(file.path)
                try Self.writeWorktreeFile(WorktreeFile(path: file.path, data: nil, permissions: nil), root: root)
            }
            // Undo and redo must be able to check the resulting files too.
            _ = try Self.captureWorktreeFiles(before.map(\.path), root: root, allowLargeFiles: true)
        } catch {
            for file in before.reversed() where touched.contains(file.path) {
                if (try? Self.readWorktreeFile(file.path, root: root, allowLargeFiles: true)) != file {
                    try Self.writeWorktreeFile(file, root: root)
                }
            }
            try restoreIndex(intents)
            throw error
        }
        return intents.isEmpty ? .worktree(before) : .group([.index(intents), .worktree(before)])
    }

    /// Takes one work-tree hunk (or the chosen lines of it) out of the file, after checking the view is current.
    /// Returns the step that brings it back.
    public func discard(diff: FileDiff, hunkID: String, selectedLineIDs: Set<Int>? = nil) async throws -> UndoStep {
        guard diff.area == .working, !diff.file.isUntracked else { throw FolmiError.unsupported("只能丢弃工作区里已跟踪文件的改动块。") }
        guard diff.isPartialSupported else { throw FolmiError.unsupported(diff.notice ?? "此文件暂不支持按块丢弃。") }
        let fresh = try makeDiff(for: diff.file, area: .working)
        guard fresh.snapshotFingerprint == diff.snapshotFingerprint, fresh.fingerprint == diff.fingerprint, fresh.rawPatch == diff.rawPatch else { throw FolmiError.staleSnapshot }
        guard let hunk = fresh.hunks.first(where: { $0.id == hunkID }) else { throw FolmiError.invalidSelection }
        let root = try runner().directory
        let before = try Self.readWorktreeFile(diff.file.path, root: root)
        guard let data = before.data, let text = UTF8Text.decode(data) else {
            throw FolmiError.unsupported("文件不是 UTF-8 文本，无法按块丢弃。")
        }
        let reverted: String
        do { reverted = try Patch.revertedWorktree(text, hunk: hunk, selection: selectedLineIDs) }
        catch FolmiError.staleSnapshot {
            // The diff shows clean-filtered text (line endings, filters); the file on disk differs from it.
            throw FolmiError.unsupported("文件经过换行或过滤器转换，无法安全按块丢弃；请在编辑器里修改。")
        }
        guard try Self.readWorktreeFile(diff.file.path, root: root) == before else { throw FolmiError.staleSnapshot }
        try Self.writeWorktreeFile(WorktreeFile(path: diff.file.path, data: Data(reverted.utf8), permissions: before.permissions), root: root)
        return .worktree([before])
    }
}
