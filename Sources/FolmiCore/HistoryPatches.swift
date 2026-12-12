import Foundation

/// An immutable preview. Only the canonical diff between the two private trees can reach the work tree.
public struct HistoryPatch: Sendable {
    public let files: [CommitFileChange]
    public let data: Data
    public let blocker: String?
    public let fingerprint: String
    fileprivate let root: URL
    fileprivate let before: UndoStep?

    public var paths: [String] { files.flatMap(\.paths) }
}

public struct PatchExport: Sendable {
    public struct Part: Sendable, Identifiable {
        public let id: Int
        public let path: String
        public let header: String?
        public let content: Data
        fileprivate let prefix: Data
    }

    public let parts: [Part]

    /// Keep the file header just once when exporting several hunks from the same file.
    public func data(keeping selection: Set<Int>) -> Data {
        var result = Data()
        var previous: String?
        for part in parts where selection.contains(part.id) {
            if part.path != previous { result.append(part.prefix) }
            result.append(part.content)
            previous = part.path
        }
        return result
    }
}

public struct ReflogEntry: Sendable, Identifiable {
    public let id: Int
    public let commit: String
    public let ref: String
    public let action: String
    public let subject: String
}

extension GitRepository {
    public func recentRefChanges(limit: Int = 250) async throws -> [ReflogEntry] {
        try await read { git in
            let output = try git.run(["reflog", "show", "--all", "--date=iso", "-z", "-n", String(max(1, limit)),
                                      "--format=%H%x00%gd%x00%gs%x00%s", "--"])
            let fields = output.text.components(separatedBy: "\0")
            return stride(from: 0, to: fields.count - 3, by: 4).map { i in
                ReflogEntry(id: i, commit: fields[i], ref: fields[i + 1], action: fields[i + 2], subject: fields[i + 3])
            }
        }
    }

    /// Use a private index for the entire sequence. The original index can include unrelated staged changes.
    static func withPrivateIndex<T>(_ git: GitProcess, copying index: URL? = nil, _ work: (GitProcess) throws -> T) throws -> T {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-preview-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let index, FileManager.default.fileExists(atPath: index.path) {
            try FileManager.default.copyItem(at: index, to: temporary)
        }
        let isolated = GitProcess(directory: git.directory, environment: git.environment.merging(["GIT_INDEX_FILE": temporary.path]) { _, new in new })
        return try work(isolated)
    }

    static func includingNewFiles<T>(_ paths: [String], git: GitProcess, index: URL? = nil,
                                     _ work: (GitProcess) throws -> T) throws -> T {
        guard !paths.isEmpty else { return try work(git) }
        let indexURL: URL
        if let index { indexURL = index }
        else {
            let path = try git.run(["rev-parse", "--git-path", "index"]).text.trimmingCharacters(in: .newlines)
            indexURL = URL(fileURLWithPath: path, relativeTo: git.directory)
        }
        return try withPrivateIndex(git, copying: indexURL) { isolated in
            _ = try isolated.run(["-c", "core.hooksPath=/dev/null", "add", "-N", "--pathspec-from-file=-", "--pathspec-file-nul"],
                                 input: pathspecs(paths))
            return try work(isolated)
        }
    }

    private static func patchArguments(_ area: ChangeArea = .working) -> [String] {
        diffArguments(area) + ["--binary", "--src-prefix=a/", "--dst-prefix=b/"]
    }

    /// Export complete files for metadata changes and binary content. Only ordinary text modifications can split.
    public func exportPatch(_ files: [FileChange], area: ChangeArea, expectedFingerprint: String) async throws -> PatchExport {
        let current = try require(expectedFingerprint)
        let available = Set(current.files.filter { area == .working ? $0.hasWorking : $0.hasStaged })
        guard !files.isEmpty, Set(files).count == files.count, files.allSatisfy(available.contains),
              !files.contains(where: { $0.isConflict || $0.isSubmodule }) else { throw FolmiError.invalidSelection }
        let index = try gitPaths(runner()).index
        let result = try await read { git in
            let additions = area == .working ? files.filter { $0.isUntracked || $0.worktreeCode == "R" }.map(\.path) : []
            return try Self.includingNewFiles(additions, git: git, index: index) { isolated in
                var parts: [PatchExport.Part] = []
                for file in files {
                    let status = area == .working ? file.worktreeCode : file.indexCode
                    let paths = status == "R" ? [file.originalPath, file.path].compactMap { $0 } : [file.path]
                    let patch = try isolated.run(Self.patchArguments(area) + ["--"] + paths).stdout
                    guard !patch.isEmpty else { throw FolmiError.staleSnapshot }
                    let raw = UTF8Text.decode(patch)
                    if status == "M", let raw, let first = raw.range(of: "\n@@ "),
                       !raw.contains("\nold mode "), !raw.contains(" 120000\n"), !raw.contains(" 160000\n") {
                        // A full-blob index line would advertise the wrong postimage after deselecting a hunk.
                        let header = raw[..<first.lowerBound].components(separatedBy: "\n").filter { !$0.hasPrefix("index ") }
                        let prefix = Data((header.joined(separator: "\n") + "\n").utf8)
                        let hunks = raw[first.upperBound...].components(separatedBy: "\n@@ ")
                        for (i, hunk) in hunks.enumerated() {
                            let text = "@@ " + hunk + (i + 1 == hunks.count ? "" : "\n")
                            parts.append(.init(id: parts.count, path: file.path, header: text.components(separatedBy: "\n")[0],
                                               content: Data(text.utf8), prefix: prefix))
                        }
                    } else {
                        parts.append(.init(id: parts.count, path: file.path, header: nil, content: patch, prefix: Data()))
                    }
                }
                return PatchExport(parts: parts)
            }
        }
        _ = try require(expectedFingerprint)
        return result
    }

    public enum PatchSource: Sendable {
        case commits([String], files: Set<String>? = nil)
        case imported(Data)
    }

    public func previewPatch(_ source: PatchSource, expectedFingerprint: String) async throws -> HistoryPatch {
        let state = try require(expectedFingerprint)
        guard !state.files.contains(where: \.isConflict), try operationInProgress(runner()) == nil else {
            throw FolmiError.unsupported("请先完成当前 Git 操作或解决冲突。")
        }
        let result = try await read { git in
            try Self.withPrivateIndex(git) { isolated in
                let noHooks = ["-c", "core.hooksPath=/dev/null"]
                _ = try isolated.run(noHooks + ["read-tree", state.head ?? "--empty"])
                func tree() throws -> String {
                    try isolated.run(noHooks + ["write-tree"]).text.trimmingCharacters(in: .newlines)
                }
                func preview(_ files: [CommitFileChange], _ data: Data, _ blocker: String?, _ before: UndoStep? = nil) -> HistoryPatch {
                    HistoryPatch(files: files, data: data, blocker: blocker, fingerprint: expectedFingerprint, root: git.directory, before: before)
                }
                let start = try tree()
                switch source {
                case .commits(let ids, let selection):
                    guard !ids.isEmpty, Set(ids).count == ids.count, selection == nil || ids.count == 1 else {
                        throw FolmiError.invalidSelection
                    }
                    for id in ids {
                        let object = try self.verifiedCommit(id, git: git)
                        let parent = try self.parentOrEmptyTree(object, git: git)
                        let files = try Self.commitFiles(base: parent, target: object, git: git, detectRenames: true)
                            .filter { selection?.contains($0.path) ?? true }
                        guard selection == nil || (!files.isEmpty && selection?.count == files.count) else {
                            throw FolmiError.invalidSelection
                        }
                        if files.isEmpty { continue }
                        let paths = selection == nil ? [] : files.flatMap(\.paths)
                        let patch = try git.run(Self.patchArguments() + [parent, object, "--"] + paths).stdout
                        let check = try isolated.run(noHooks + ["apply", "--cached", "--3way", "--whitespace=nowarn", "-"],
                                                     input: patch, allowFailure: true)
                        if check.status != 0 {
                            let unresolved = try isolated.run(["diff", "--cached", "--diff-filter=U", "--name-only", "-z", "--"])
                            let conflicts = unresolved.text.split(separator: "\0").map(String.init)
                            let reason = conflicts.isEmpty ? "不能自动合并，请检查改动顺序和文件版本。" : "冲突文件 " + conflicts.joined(separator: "、")
                            return preview(files, patch, "挑选 \(object.prefix(7)) 时\(reason)")
                        }
                    }
                case .imported(let data):
                    guard !data.isEmpty, data.count <= 16 * 1024 * 1024 else { throw FolmiError.unsupported("请选择非空且不超过 16 MB 的补丁。") }
                    let output = try isolated.run(noHooks + ["apply", "--cached", "--whitespace=nowarn", "-"], input: data, allowFailure: true)
                    if output.status != 0 {
                        let reason = String(decoding: output.stderr.prefix(1024), as: UTF8.self)
                        return preview([], data, "补丁格式、路径或文件版本不匹配，无法导入。\n" + reason)
                    }
                }
                let end = try tree()
                guard end != start else { return preview([], Data(), "没有需要放进工作区的改动。") }
                let patch = try git.run(Self.patchArguments() + [start, end, "--"]).stdout
                let names = try git.run(["diff-tree", "-r", "--name-status", "-z", "--find-renames", start, end]).stdout
                guard let decoded = String(data: names, encoding: .utf8) else { throw FolmiError.unsupported("无法安全处理非 UTF-8 文件名。") }
                let files = Self.parseChangedFiles(decoded)
                let paths = Set(files.flatMap(\.paths))
                let local = Set(state.files.map(\.path) + state.files.compactMap(\.originalPath))
                let overlaps = Self.overlappingPaths(paths, with: local)
                guard overlaps.isEmpty else { return preview(files, patch, "请先处理本机改动 " + overlaps.sorted().joined(separator: "、")) }
                let raw = try git.run(["diff-tree", "-r", "--raw", "-z", "--no-renames", start, end]).text
                let modes = raw.split(separator: "\0").enumerated().filter { $0.offset.isMultiple(of: 2) }.map { $0.element }
                guard !modes.contains(where: { $0.hasPrefix(":160000 ") || $0.contains(" 160000 ") }) else {
                    return preview(files, patch, "补丁包含子模块，请在子模块中单独处理。")
                }
                let before = try paths.sorted().map { path in
                    guard !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { throw FolmiError.invalidSelection }
                    return try Self.readWorktreeFile(path, root: git.directory, allowLargeFiles: true)
                }
                let check = try git.run(["apply", "--check", "--whitespace=nowarn", "-"], input: patch, allowFailure: true)
                guard check.status == 0 else { return preview(files, patch, "工作区有同名文件或内容冲突，无法安全应用。") }
                return preview(files, patch, nil, .worktree(before))
            }
        }
        _ = try require(expectedFingerprint)
        return result
    }

    public func applyPatch(_ plan: HistoryPatch) async throws -> UndoStep {
        let git = try runner()
        guard plan.root == git.directory, plan.blocker == nil, let before = plan.before,
              try operationInProgress(git) == nil,
              try await captureWorktree(plan.paths, allowLargeFiles: true) == before else { throw FolmiError.staleSnapshot }
        _ = try require(plan.fingerprint)
        _ = try git.run(["apply", "--whitespace=nowarn", "-"], input: plan.data)
        return before
    }
}
