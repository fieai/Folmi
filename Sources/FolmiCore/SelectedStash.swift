import Foundation

extension GitRepository {
    /// A path-limited stash push can still put unrelated staged entries in the stash's
    /// second parent. Build the standard stash trees in a private index instead.
    public func stashSelected(_ selection: Set<String>, message: String, expectedFingerprint: String) async throws -> UndoStep {
        let current = try require(expectedFingerprint)
        let git = try runner()
        guard let head = current.head, !current.files.contains(where: \.isConflict), try operationInProgress(git) == nil else {
            throw FolmiError.unsupported("请先完成提交或当前的冲突处理。")
        }
        let files = current.files.filter { selection.contains($0.path) }
        guard !files.isEmpty, files.count == selection.count, !files.contains(where: \.isSubmodule) else {
            throw FolmiError.unsupported("请重新选择有改动的普通文件，暂不支持子模块。")
        }
        let untracked = files.filter(\.isUntracked).map(\.path)
        let tracked = files.filter { !$0.isUntracked }
        let paths = tracked.map(\.path) + tracked.compactMap(\.originalPath)
        let all = paths + untracked
        let untouched = current.files.filter { !selection.contains($0.path) }
        let otherPaths = Set(untouched.map(\.path) + untouched.compactMap(\.originalPath))
        guard Set(all).count == all.count, Self.overlappingPaths(Set(all), with: otherPaths).isEmpty else {
            throw FolmiError.unsupported("文件改名后原路径又有改动，请先处理原路径。")
        }
        guard case .index(let entries) = try await captureIndex(paths),
              case .worktree(let before) = try await captureWorktree(all, allowLargeFiles: true) else { throw FolmiError.staleSnapshot }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("folmi-selected-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let isolated = GitProcess(directory: git.directory, environment: git.environment.merging(["GIT_INDEX_FILE": temporary.path]) { _, new in new })
        func tree(adding names: [String]) throws -> String {
            if !names.isEmpty {
                _ = try isolated.run(["add", "-A", "-f", "--pathspec-from-file=-", "--pathspec-file-nul"], input: Self.pathspecs(names))
            }
            return try isolated.run(["write-tree"]).text.trimmingCharacters(in: .newlines)
        }
        _ = try isolated.run(["read-tree", head])
        try Self.restoreIndex(entries, git: isolated)
        let index = try stashCommit(tree: tree(adding: []), parents: [head], message: "Folmi index", git: git)
        let moves = tracked.filter { $0.worktreeCode == "R" }
        let work = try tree(adding: tracked.filter(\.hasWorking).map(\.path) + moves.compactMap(\.originalPath))
        var parents = [head, index]
        if !untracked.isEmpty {
            _ = try isolated.run(["read-tree", "--empty"])
            parents.append(try stashCommit(tree: tree(adding: untracked), parents: [], message: "Folmi untracked", git: git))
        }
        let subject = "On \(current.branch): " + (message.isEmpty ? "Folmi" : message)
        let object = try stashCommit(tree: work, parents: parents, message: subject, git: git)
        guard try await captureWorktree(all, allowLargeFiles: true) == .worktree(before),
              !(try stashList(git).contains { $0.id == object }) else { throw FolmiError.staleSnapshot }
        _ = try require(expectedFingerprint)
        _ = try git.run(["stash", "store", "--message", subject, object])
        guard try stashList(git).first?.id == object else { throw FolmiError.staleSnapshot }
        var touched = Set<String>()
        do {
            _ = try require(expectedFingerprint)
            let moved = Set(moves.map(\.path)).intersection(entries.filter { $0.mode == nil }.map(\.path))
            let restore = paths.filter { !moved.contains($0) }
            if !restore.isEmpty {
                touched.formUnion(restore)
                _ = try git.run(["restore", "--source=" + head, "--worktree", "--staged", "--no-recurse-submodules",
                                 "--pathspec-from-file=-", "--pathspec-file-nul"], input: Self.pathspecs(restore))
            }
            let newPaths = Set(untracked).union(moved)
            for file in before where newPaths.contains(file.path) {
                guard try Self.readWorktreeFile(file.path, root: git.directory, allowLargeFiles: true) == file else {
                    throw FolmiError.staleSnapshot
                }
                try Self.writeWorktreeFile(WorktreeFile(path: file.path, data: nil, permissions: nil), root: git.directory)
                touched.insert(file.path)
            }
        } catch {
            for file in before where touched.contains(file.path) { try Self.writeWorktreeFile(file, root: git.directory) }
            if !touched.isDisjoint(with: paths) { try restoreIndex(entries) }
            try drop(object, git: git)
            throw error
        }
        return .group([.stash(.drop(object: object, message: subject)), .index(entries), .worktree(before)])
    }

    /// Take the same version shown in each preview. Applying a patch without --index
    /// keeps the stash intact and cannot stage anything, even for a new file.
    private func selectedPatch(_ id: String, paths: Set<String>, expectedFingerprint: String, git: GitProcess) throws -> Data {
        let state = try require(expectedFingerprint)
        guard !paths.isEmpty, try stashList(git).contains(where: { $0.id == id }) else { throw FolmiError.staleSnapshot }
        guard state.head != nil, try operationInProgress(git) == nil, !state.files.contains(where: \.isConflict) else {
            throw FolmiError.unsupported("请先完成提交或当前的冲突处理。")
        }
        let local = Set(state.files.map(\.path) + state.files.compactMap(\.originalPath))
        let overlap = Self.overlappingPaths(paths, with: local)
        guard overlap.isEmpty else { throw FolmiError.unsupported("已有本机改动，请先处理 " + overlap.sorted().joined(separator: "、")) }
        let all = try stashedFiles(id, git: git)
        let files = all.filter { paths.contains($0.id) }
        guard files.count == paths.count else { throw FolmiError.staleSnapshot }
        // A pathspec for a file also matches its former children after a file/directory change.
        guard Self.overlappingPaths(paths, with: Set(all.map(\.id)).subtracting(paths)).isEmpty else {
            throw FolmiError.unsupported("这批改动包含文件和目录互换，无法单独拿回。")
        }
        var patch = Data()
        for file in files {
            _ = try Self.worktreeFileURL(file.id, root: git.directory)
            let output = try git.run(["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--binary", "--no-renames",
                                      "--src-prefix=a/", "--dst-prefix=b/", file.base, file.target, "--", file.id])
            let header = output.text.split(separator: "\n", maxSplits: 5).prefix(while: { !$0.hasPrefix("--- ") })
            guard !output.stdout.isEmpty, !header.contains(where: { $0.hasSuffix(" 160000") }) else {
                throw FolmiError.unsupported("无法单独拿回 \(file.id)。")
            }
            patch.append(output.stdout)
        }
        let check = try git.run(["apply", "--check", "--whitespace=nowarn", "-"], input: patch, allowFailure: true)
        guard check.status == 0 else { throw FolmiError.unsupported("所选文件与当前版本有冲突或同名文件，无法安全拿回。") }
        return patch
    }

    public func selectedStashBlocker(_ id: String, paths: Set<String>, expectedFingerprint: String) async -> String? {
        do {
            _ = try selectedPatch(id, paths: paths, expectedFingerprint: expectedFingerprint, git: runner())
            return nil
        } catch { return error.localizedDescription }
    }

    public func restoreSelectedStash(_ id: String, paths: Set<String>, expectedFingerprint: String) async throws -> UndoStep {
        let git = try runner()
        let patch = try selectedPatch(id, paths: paths, expectedFingerprint: expectedFingerprint, git: git)
        let before = try await captureWorktree(paths.sorted(), allowLargeFiles: true)
        _ = try require(expectedFingerprint)
        _ = try git.run(["apply", "--whitespace=nowarn", "-"], input: patch)
        return before
    }
}
