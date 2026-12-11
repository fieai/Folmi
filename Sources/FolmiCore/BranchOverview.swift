import Foundation

/// Every local branch, remote branch and tag, for the history page's branch list and its focused view.
public struct BranchOverview: Sendable, Equatable {
    public struct Ref: Identifiable, Sendable, Hashable {
        public enum Kind: Sendable, Hashable { case local, remote, tag }
        /// Full ref name, e.g. refs/heads/main; what the history scope is given.
        public let ref: String
        public let kind: Kind
        /// The remote for a remote branch ("origin"), nil otherwise.
        public let remote: String?
        /// The name without the remote: "main" for both refs/heads/main and refs/remotes/origin/main.
        public let branch: String
        /// The commit it points to (annotated tags are peeled).
        public let commit: String
        public let date: Date
        /// A local branch's upstream (full ref name) and how far it is ahead / behind; nil without one.
        public let upstream: String?
        public let ahead: Int?
        public let behind: Int?
        /// The upstream is configured but no longer exists on the remote.
        public let upstreamGone: Bool

        public var id: String { ref }
        /// The name `git log --decorate=short` uses: "main", "origin/main", "v1".
        public var name: String { remote.map { $0 + "/" + branch } ?? branch }

        public init(ref: String, kind: Kind, remote: String? = nil, branch: String, commit: String, date: Date = Date(timeIntervalSince1970: 0),
                    upstream: String? = nil, ahead: Int? = nil, behind: Int? = nil, upstreamGone: Bool = false) {
            self.ref = ref; self.kind = kind; self.remote = remote; self.branch = branch; self.commit = commit; self.date = date
            self.upstream = upstream; self.ahead = ahead; self.behind = behind; self.upstreamGone = upstreamGone
        }
    }

    /// A history filter on the commits reachable from just one side of a branch and its configured upstream.
    public struct Comparison: Hashable, Sendable {
        public enum Side: Hashable, Sendable { case local, upstream }
        public let localRef: String
        public let side: Side

        public init(localRef: String, side: Side) {
            self.localRef = localRef
            self.side = side
        }

        public func branches(in overview: BranchOverview) -> (local: Ref, upstream: Ref)? {
            guard let local = overview.ref(localRef), local.kind == .local,
                  let upstream = local.upstream.flatMap({ overview.ref($0) }) else { return nil }
            return (local, upstream)
        }
    }

    public let refs: [Ref]
    /// The checked-out branch (full ref name); nil when HEAD is detached.
    public let current: String?
    /// The refs of the focused history: the current branch, its upstream and the branch it will be merged into
    /// (the remote's default branch). Shows where the current work stands without every other branch around it.
    public let focus: [String]

    public init(refs: [Ref], current: String?, focus: [String]) {
        self.refs = refs; self.current = current; self.focus = focus
    }

    public static let empty = BranchOverview(refs: [], current: nil, focus: [])

    public func ref(_ id: String) -> Ref? { refs.first { $0.ref == id } }

    /// Looks up a name from `CommitNode.refs` ("main", "origin/main", "tag: v1"); local branches win a clash.
    public func ref(decorated name: String) -> Ref? {
        if name.hasPrefix("tag: ") { return ref("refs/tags/" + name.dropFirst(5)) }
        return ref("refs/heads/" + name) ?? ref("refs/remotes/" + name)
    }

    static let format = "%(refname)%00%(objectname)%00%(*objectname)%00%(creatordate:unix)%00%(upstream)%00%(upstream:track,nobracket)%00%(symref)"

    /// Parses `for-each-ref --format=<format>` over refs/heads, refs/remotes and refs/tags.
    /// `remotes` resolves a remote branch's remote when remote names contain a slash (longest match wins).
    static func parse(_ text: String, remotes: [String], current: String?) -> BranchOverview {
        let remoteNames = remotes.sorted { $0.count > $1.count }
        var refs: [Ref] = []
        var remoteHeads: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 7 else { continue }
            let name = fields[0], commit = fields[2].isEmpty ? fields[1] : fields[2]
            let date = Date(timeIntervalSince1970: TimeInterval(fields[3]) ?? 0)
            if name.hasPrefix("refs/heads/") {
                let track = Self.track(fields[5])
                refs.append(Ref(ref: name, kind: .local, branch: String(name.dropFirst(11)), commit: commit, date: date,
                                upstream: fields[4].isEmpty ? nil : fields[4], ahead: track.ahead, behind: track.behind, upstreamGone: track.gone))
            } else if name.hasPrefix("refs/remotes/") {
                let short = String(name.dropFirst(13))
                guard let remote = remoteNames.first(where: { short.hasPrefix($0 + "/") }) else { continue }
                let branch = String(short.dropFirst(remote.count + 1))
                // refs/remotes/origin/HEAD only names the default branch; it is not a branch of its own.
                if !fields[6].isEmpty { if branch == "HEAD" { remoteHeads[remote] = fields[6] }; continue }
                refs.append(Ref(ref: name, kind: .remote, remote: remote, branch: branch, commit: commit, date: date))
            } else if name.hasPrefix("refs/tags/") {
                refs.append(Ref(ref: name, kind: .tag, branch: String(name.dropFirst(10)), commit: commit, date: date))
            }
        }
        let known = Set(refs.map(\.ref))
        var focus: [String] = []
        func add(_ ref: String?) { if let ref, known.contains(ref), !focus.contains(ref) { focus.append(ref) } }
        let currentRef = current.flatMap { known.contains($0) ? $0 : nil }
        add(currentRef)
        let upstream = currentRef.flatMap { id in refs.first { $0.ref == id }?.upstream }
        add(upstream)
        // The branch it will be merged into: the upstream remote's default branch, else origin's, else a local main.
        let upstreamRemote = upstream.flatMap { up in refs.first { $0.ref == up }?.remote }
        let remoteHead = upstreamRemote.flatMap { remoteHeads[$0] } ?? remoteHeads["origin"] ?? remoteHeads.sorted { $0.key < $1.key }.first?.value
        if let remoteHead { add(remoteHead) } else {
            add(["refs/heads/main", "refs/heads/master"].first { known.contains($0) })
        }
        return BranchOverview(refs: refs, current: currentRef, focus: focus)
    }

    /// "ahead 2, behind 1", "ahead 2", "behind 1", "gone" or "" (in step with the upstream, or no upstream).
    static func track(_ text: String) -> (ahead: Int?, behind: Int?, gone: Bool) {
        if text == "gone" { return (nil, nil, true) }
        var ahead = 0, behind = 0
        for part in text.split(separator: ",") {
            let words = part.split(separator: " ")
            guard words.count == 2, let count = Int(words[1]) else { continue }
            if words[0] == "ahead" { ahead = count } else if words[0] == "behind" { behind = count }
        }
        return (ahead, behind, false)
    }
}

extension GitRepository {
    /// Local branches (with how far each is from its upstream), remote branches and tags. Reads refs only.
    public func branchOverview() async throws -> BranchOverview {
        try await read { try self.readBranchOverview(git: $0) }
    }

    nonisolated func readBranchOverview(git: GitProcess) throws -> BranchOverview {
        let outputs = try Self.runSideBySide(git, [
            (["for-each-ref", "--format=" + BranchOverview.format, "refs/heads/", "refs/remotes/", "refs/tags/"], false),
            (["remote"], false),
            (["symbolic-ref", "-q", "HEAD"], true)
        ])
        let current = outputs[2].trimmingCharacters(in: .whitespacesAndNewlines)
        return BranchOverview.parse(outputs[0], remotes: outputs[1].split(separator: "\n").map(String.init),
                                    current: current.isEmpty ? nil : current)
    }
}
