import Foundation

/// Compare two submissions locally. Replay the earlier patch on the new parent so
/// edits pulled from upstream are not attributed to the author of this change.
public struct ReviewDelta: Sendable {
    public let files: [CommitFileChange]
    public let oldMessage: String
    public let newMessage: String
    public let notice: String?
    fileprivate let base: String
    fileprivate let target: String
}

extension GitRepository {
    public func reviewDelta(previous: String, current: String) async throws -> ReviewDelta {
        try await read { git in
            let old = try self.verifiedCommit(previous, git: git)
            let new = try self.verifiedCommit(current, git: git)
            let a = try self.parentOrEmptyTree(old, git: git)
            let b = try self.parentOrEmptyTree(new, git: git)
            var base = old, notice: String?
            if a != b {
                let replay = try git.run(["merge-tree", "--write-tree", "--no-messages", "--merge-base=" + a,
                                          b, old], allowFailure: true)
                let tree = replay.text.trimmingCharacters(in: .newlines)
                if replay.status == 0, !tree.isEmpty, tree.allSatisfy(\.isHexDigit) {
                    base = tree
                    notice = "两次送审的起点不同。已把上次改动放到本次起点上对比，排除上游变化。"
                } else {
                    notice = "无法自动排除上游变化。这里对比的是两次提交的完整文件，可能包含上游改动。"
                }
            }
            return ReviewDelta(files: try Self.commitFiles(base: base, target: new, git: git, detectRenames: true),
                               oldMessage: try git.run(["show", "-s", "--no-show-signature", "--format=%B", old]).text,
                               newMessage: try git.run(["show", "-s", "--no-show-signature", "--format=%B", new]).text,
                               notice: notice, base: base, target: new)
        }
    }

    public func reviewDeltaDiff(_ delta: ReviewDelta, file: CommitFileChange) async throws -> FileDiff {
        try await read { git in
            try Self.readOnlyDiff(base: delta.base, target: delta.target, file: file, git: git)
        }
    }
}
