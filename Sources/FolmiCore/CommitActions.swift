import Foundation

/// What the history page can do with a commit. Every action keeps the user's work safe: revert and cherry-pick land
/// in the staging area (to be read and committed like any other change) and only on a clean work tree, so a conflict
/// can be rolled back without touching anything of theirs; rewording is limited to the latest, unpushed commit.
extension GitRepository {
    public struct CommitAbilities: Sendable, Equatable {
        /// Already part of the current branch (cherry-pick would do nothing useful).
        public let onCurrentBranch: Bool
        /// Some remote branch contains it, so rewriting it would diverge from what others have.
        public let pushed: Bool
        public let isHead: Bool
        public let isMerge: Bool
    }

    public func abilities(of id: String) async throws -> CommitAbilities {
        try await read { try self.readAbilities(of: id, git: $0) }
    }

    private nonisolated func readAbilities(of id: String, git: GitProcess) throws -> CommitAbilities {
        let object = try self.verifiedCommit(id, git: git)
        let head = try git.run(["rev-parse", "--verify", "--quiet", "HEAD"], allowFailure: true).text.trimmingCharacters(in: .whitespacesAndNewlines)
        let onBranch = try !head.isEmpty && (head == object || git.run(["merge-base", "--is-ancestor", object, head], allowFailure: true).status == 0)
        let remotes = try git.run(["for-each-ref", "--contains=" + object, "--count=1", "--format=%(refname)", "refs/remotes/"], allowFailure: true)
        let parents = try git.run(["rev-list", "--parents", "-n", "1", object]).text.split(separator: " ").count - 1
        return CommitAbilities(onCurrentBranch: onBranch, pushed: !remotes.stdout.isEmpty, isHead: object == head, isMerge: parents > 1)
    }

    /// Changes the latest commit's message only; staged changes stay staged and out of the commit.
    public func reword(_ id: String, message: String, expectedFingerprint: String) async throws -> String {
        _ = try require(expectedFingerprint)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FolmiError.unsupported("提交说明不能为空。") }
        let ability = try readAbilities(of: id, git: runner())
        guard ability.isHead else { throw FolmiError.unsupported("只能修改当前分支最新一个提交的说明。") }
        guard !ability.pushed else { throw FolmiError.unsupported("这个提交已经推送到远端，修改说明会和远端分叉，没有修改。") }
        let git = try runner()
        _ = try git.run(["commit", "--amend", "--only", "--allow-empty", "--cleanup=verbatim", "--file=-"], input: Data(message.utf8))
        return try git.run(["rev-parse", "HEAD"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public enum ApplyKind: Sendable { case revert, cherryPick }

    /// Applies the commit's change (or its inverse) to the work tree and index without committing. Needs a clean
    /// work tree; on a conflict everything is put back as it was and the error says so.
    /// `intoWorkTree` leaves the result unstaged, to be reviewed and accepted like any other change; otherwise it is
    /// staged, as `git revert --no-commit` leaves it. Returns the paths it changed.
    public func applyCommit(_ id: String, kind: ApplyKind, expectedFingerprint: String, intoWorkTree: Bool = false) async throws -> [String] {
        let current = try require(expectedFingerprint)
        guard current.files.isEmpty else { throw FolmiError.unsupported("工作区和暂存区要先清空（提交或丢弃现有改动），才能\(kind == .revert ? "撤回" : "挑选")提交。") }
        let git = try runner()
        let object = try self.verifiedCommit(id, git: git)
        let ability = try readAbilities(of: object, git: git)
        if kind == .cherryPick, ability.onCurrentBranch { throw FolmiError.unsupported("这个提交已经在当前分支上了。") }
        if kind == .revert, !ability.onCurrentBranch { throw FolmiError.unsupported("只能撤回当前分支上的提交。") }
        var args = [kind == .revert ? "revert" : "cherry-pick", "--no-commit"]
        if ability.isMerge { args += ["-m", "1"] }
        args.append(object)
        let result = try git.run(args, allowFailure: true)
        if result.status != 0 {
            // The tree was clean, so going back to HEAD loses nothing.
            _ = try? git.run([kind == .revert ? "revert" : "cherry-pick", "--quit"], allowFailure: true)
            _ = try git.run(["reset", "--hard", "--quiet", "HEAD"])
            throw FolmiError.unsupported("\(kind == .revert ? "撤回" : "挑选")时有冲突，已恢复原样，没有改动。")
        }
        // Without committing, git still leaves its sequencer note behind; drop it so the next commit is a plain one.
        _ = try? git.run([kind == .revert ? "revert" : "cherry-pick", "--quit"], allowFailure: true)
        for ref in ["REVERT_HEAD", "CHERRY_PICK_HEAD"] { _ = try? git.run(["update-ref", "-d", ref], allowFailure: true) }
        let paths = try git.run(["diff", "--cached", "--name-only", "-z"]).text.components(separatedBy: "\0").filter { !$0.isEmpty }
        // The tree was clean before, so the index can go back to HEAD as a whole: the result stays in the files only
        // (a file the commit added shows as new, one it removed as deleted).
        if intoWorkTree { _ = try git.run(["reset", "--quiet"]) }
        return paths
    }

    /// The message git would write for a revert or a cherry-pick, to prefill the commit box.
    public func suggestedMessage(for id: String, kind: ApplyKind) async throws -> String {
        try await read { git in
            let object = try self.verifiedCommit(id, git: git)
            let body = try git.run(["show", "-s", "--format=%B", object]).text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch kind {
            case .cherryPick: return body + "\n\n(cherry picked from commit \(object))\n"
            case .revert:
                let subject = body.components(separatedBy: "\n").first ?? ""
                return "Revert \"\(subject)\"\n\nThis reverts commit \(object).\n"
            }
        }
    }

    public func createBranch(_ name: String, at id: String, expectedFingerprint: String? = nil) async throws {
        let git = try runner()
        let object = try self.verifiedCommit(id, git: git)
        let check = try git.run(["check-ref-format", "--branch", name], allowFailure: true)
        guard check.status == 0, !name.hasPrefix("-"), check.text == name + "\n" else {
            throw FolmiError.unsupported("「\(name)」不是有效的分支名。")
        }
        let exists = try git.run(["rev-parse", "--verify", "--quiet", "refs/heads/" + name], allowFailure: true).status == 0
        guard !exists else { throw FolmiError.unsupported("分支「\(name)」已经存在。") }
        if let expectedFingerprint { _ = try require(expectedFingerprint) }
        _ = try git.run(["branch", "--", name, object])
    }

    /// Files that differ between two commits (base → target), for comparing any two points in history.
    public func compareDetail(base: String, target: String) async throws -> CommitDetail {
        try await read { git in
            let from = try self.verifiedCommit(base, git: git), to = try self.verifiedCommit(target, git: git)
            var detail = try Self.comparisonDetail(to, files: Self.commitFiles(base: from, target: to, git: git, detectRenames: true), git: git)
            detail.comparisonBase = from
            detail.comparesCommits = true
            return detail
        }
    }

    private static func comparisonDetail(_ id: String, files: [CommitFileChange], git: GitProcess) throws -> CommitDetail {
        let meta = try git.run(["show", "-s", "--format=%cn%x00%ct", id]).text.split(separator: "\0").map(String.init)
        return CommitDetail(id: id, message: "", committer: meta.first ?? "",
                            committerDate: Date(timeIntervalSince1970: TimeInterval(meta.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0),
                            files: files)
    }

    /// The selected commit is the fixed side. The worktree includes both staged and unstaged changes on disk.
    public func compareDetail(base: String, area: ChangeArea, snapshot: RepositorySnapshot) async throws -> CommitDetail {
        try await read { git in
            guard git.directory == snapshot.root else { throw FolmiError.staleSnapshot }
            if area == .staged, snapshot.files.contains(where: \.isConflict) {
                throw FolmiError.unsupported("请先解决冲突，再对比暂存区。")
            }
            let from = try self.verifiedCommit(base, git: git)
            let args = Self.diffArguments(area) + ["--find-renames", "--name-status", "-z", from, "--"]
            let moves = area == .working ? snapshot.files.filter { $0.worktreeCode == "R" }.map(\.path) : []
            var files = try Self.includingNewFiles(moves, git: git) { try Self.parseChangedFiles($0.run(args).text) }
            for i in files.indices where files[i].status != "R" && moves.contains(files[i].path) {
                files[i].untracked = true
            }
            if area == .working {
                // Git omits untracked files. A path removed from the index and recreated on disk
                // is a single modification (or no change), never a deletion plus a second row.
                let untracked = Set(snapshot.files.lazy.filter { $0.isUntracked && !$0.path.hasSuffix("/") }.map(\.path))
                if !untracked.isEmpty {
                    let removed = Set(files.filter { $0.status == "D" }.map(\.path))
                    files.removeAll { untracked.contains($0.path) }
                    for path in untracked {
                        let existed = removed.contains(path)
                        if existed, try Self.untrackedDiff(path, base: from, git: git, quiet: true).status == 0 { continue }
                        var file = CommitFileChange(path: path, status: existed ? "M" : "A")
                        file.untracked = true
                        files.append(file)
                    }
                    files.sort { $0.path < $1.path }
                }
            }
            var detail = try Self.comparisonDetail(from, files: files, git: git)
            detail.localComparison = .init(area: area, fingerprint: snapshot.fingerprint)
            return detail
        }
    }

    public func compareDiff(base: String, local: CommitDetail.LocalComparison, file: CommitFileChange) async throws -> FileDiff {
        try await read { git in
            guard !base.isEmpty, base.allSatisfy(\.isHexDigit) else { throw FolmiError.unsupported("无效的提交编号。") }
            let bytes: Data
            if file.untracked {
                bytes = try Self.untrackedDiff(file.path, base: file.status == "A" ? nil : base, git: git).stdout
            } else {
                let additions = local.area == .working && file.status == "R" ? [file.path] : []
                bytes = try Self.includingNewFiles(additions, git: git) {
                    try $0.run(Self.diffArguments(local.area) + ["--find-renames", base, "--"] + file.paths).stdout
                }
            }
            let new: FileVersion = local.area == .working ? .worktree(file.path) : .object(":" + file.path)
            let versions = FileVersions(old: file.status == "A" ? nil : .object(base + ":" + (file.originalPath ?? file.path)),
                                        new: file.status == "D" ? nil : new)
            let key = [base, local.area.rawValue, local.fingerprint, file.path].joined(separator: "\0")
            return Self.readOnlyDiff(bytes: bytes, file: file, area: local.area, key: key, versions: versions)
        }
    }

    private static func untrackedDiff(_ path: String, base: String?, git: GitProcess, quiet: Bool = false) throws -> GitOutput {
        let url = try worktreeFileURL(path, root: git.directory)
        let type = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        guard type == .typeRegular || type == .typeSymbolicLink else { throw FolmiError.staleSnapshot }
        let old = try base.map { try git.run(["cat-file", "blob", $0 + ":" + path]).stdout }
        var args = diffArguments(.working) + ["--no-index"]
        if quiet { args.append("--quiet") }
        let output = try git.run(args + ["--", old == nil ? "/dev/null" : "-", "./" + path], input: old, allowFailure: true)
        // --no-index reports a difference with exit status 1.
        guard output.status <= 1 else { throw FolmiError.git(exitCode: output.status, message: String(decoding: output.stderr, as: UTF8.self)) }
        return output
    }

    /// One file's change between two commits. Read only.
    public func compareDiff(base: String, target: String, file: CommitFileChange) async throws -> FileDiff {
        try await read { git in
            let from = try self.verifiedCommit(base, git: git), to = try self.verifiedCommit(target, git: git)
            return try Self.readOnlyDiff(base: from, target: to, file: file, git: git, comparesCommits: true)
        }
    }
}
