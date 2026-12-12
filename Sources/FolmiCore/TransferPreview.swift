import Foundation

/// Both tips are pinned. The list is the commits unique to tip, while the cumulative diff starts at the
/// common ancestor so a diverged branch never shows the other side's work as deletions.
public struct TransferPreview: Sendable, Equatable {
    public struct Commit: Sendable, Equatable, Identifiable {
        public let id: String
        public let subject: String
        public let changeID: String?
    }

    public let tip: String
    public let other: String?
    public let base: String?
    public let count: Int
    public let commits: [Commit]
    public let files: [CommitFileChange]
    public let localFileCount: Int
    public let workingOverlaps: Set<String>
    public let committedOverlaps: Set<String>
    public let mergeConflicts: [String]
    let fastForwardBlocked: Bool
}

extension GitRepository {
    public struct BranchComparison: Sendable {
        public let left: TransferPreview
        public let right: TransferPreview
        public let files: [CommitFileChange]
        /// Nil means mergeability could not be established, e.g. unrelated histories.
        public let conflicts: [String]?
    }

    /// Use the two displayed tips throughout. Neither branch needs to be checked out.
    public func compareBranches(left: String, right: String) async throws -> BranchComparison {
        try await read { git in
            let a = try self.verifiedCommit(left, git: git), b = try self.verifiedCommit(right, git: git)
            let first = try Self.transferPreview(tip: a, other: b, git: git)
            let second = try Self.transferPreview(tip: b, other: a, git: git)
            let conflicts: [String]?
            if first.count == 0 || second.count == 0 { conflicts = [] }
            else if first.base == nil { conflicts = nil }
            else { conflicts = try? Self.mergeConflicts(a, b, git: git) }
            return BranchComparison(left: first, right: second,
                                    files: try Self.commitFiles(base: a, target: b, git: git, detectRenames: true), conflicts: conflicts)
        }
    }

    /// With no tracking ref we can show the history the new branch will point at, but cannot claim
    /// these are all new commits on the server.
    public func outgoingPreview(head: String, target: String?) async throws -> TransferPreview {
        try await read { git in
            let tip = try self.verifiedCommit(head, git: git)
            let other = try target.map { try self.verifiedCommit($0, git: git) }
            return try Self.transferPreview(tip: tip, other: other, git: git)
        }
    }

    public func moreTransferCommits(_ preview: TransferPreview, offset: Int) async throws -> [TransferPreview.Commit] {
        try await read { git in
            try Self.transferCommits(tip: preview.tip, other: preview.other, offset: offset, git: git)
        }
    }

    /// The changes sidebar only needs subjects. No fetch, file list or merge simulation for these rows.
    public func recentTransferCommits(tip: String, other: String?, limit: Int) async throws -> [TransferPreview.Commit] {
        try await read { git in
            guard !tip.isEmpty, tip.allSatisfy(\.isHexDigit),
                  other.map({ !$0.isEmpty && $0.allSatisfy(\.isHexDigit) }) ?? true else {
                throw FolmiError.unsupported("无效的提交编号。")
            }
            return try Self.transferCommits(tip: tip, other: other, offset: 0, limit: max(0, limit), git: git)
        }
    }

    private static func transferCommits(tip: String, other: String?, offset: Int, limit: Int = 100, git: GitProcess) throws -> [TransferPreview.Commit] {
        let range = other.map { $0 + ".." + tip } ?? tip
        let format = "--format=%H%x00%s%x00%(trailers:key=Change-Id,valueonly,unfold)"
        let fields = try git.run(["log", "--no-show-signature", "--date-order", "-z", "--max-count=\(limit)",
                                  "--skip=\(offset)", format, range, "--"]).text.components(separatedBy: "\0")
        var commits: [TransferPreview.Commit] = []
        for i in stride(from: 0, to: fields.count - 2, by: 3) {
            let changeID = fields[i + 2].trimmingCharacters(in: .whitespacesAndNewlines)
            commits.append(.init(id: fields[i], subject: fields[i + 1], changeID: changeID.isEmpty ? nil : changeID))
        }
        return commits
    }

    static func transferPreview(tip: String, other: String?, incoming: State? = nil, count: Int? = nil,
                                git: GitProcess) throws -> TransferPreview {
        let commits = try transferCommits(tip: tip, other: other, offset: 0, git: git)
        let total: Int
        if let count { total = count }
        else if commits.count < 100 { total = commits.count }
        else {
            let range = other.map { $0 + ".." + tip } ?? tip
            let value = try git.run(["rev-list", "--count", range]).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let number = Int(value) else { throw FolmiError.unsupported("无法统计提交数量。") }
            total = number
        }
        var base: String?, files: [CommitFileChange] = []
        var working: Set<String> = [], committed: Set<String> = [], conflicts: [String] = []
        var blocked = false
        if let other, total > 0 {
            let result = try git.run(["merge-base", other, tip], allowFailure: true)
            if result.status == 0 {
                let start = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                base = start
                files = try commitFiles(base: start, target: tip, git: git, detectRenames: true)
                if let incoming {
                    let paths = Set(files.flatMap(\.paths))
                    let local = Set(incoming.files.map(\.path) + incoming.files.compactMap(\.originalPath))
                    working = overlappingPaths(paths, with: local)
                    if start != other {
                        let localFiles = try commitFiles(base: start, target: other, git: git)
                        committed = overlappingPaths(paths, with: Set(localFiles.map(\.path)))
                        conflicts = try mergeConflicts(other, tip, git: git)
                    } else if !working.isEmpty {
                        // A shared path alone is not a reason to block: the index may already contain the incoming blob.
                        let check = try git.run(["read-tree", "--dry-run", "-m", "-u", other, tip], allowFailure: true)
                        blocked = check.status != 0
                    }
                }
            }
        }
        return TransferPreview(tip: tip, other: other, base: base, count: total, commits: commits, files: files,
                               localFileCount: incoming?.files.count ?? 0, workingOverlaps: working,
                               committedOverlaps: committed, mergeConflicts: conflicts, fastForwardBlocked: blocked)
    }
}
