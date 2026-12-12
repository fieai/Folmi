import Foundation
import CryptoKit
import Darwin

public actor GitRepository {
    private let initialURL: URL
    let environment: [String: String]
    private var resolvedRunner: GitProcess?
    private var knownPaths: GitPaths?
    private var cachedIndexDigest: IndexDigest?

    private struct IndexDigest: Sendable {
        let stamp: FileStamp
        let bytes: Data
    }
    /// See `GitProcess.largeRepository`; set per project by the app.
    private var largeRepository: Bool
    public func setLargeRepository(_ on: Bool) { largeRepository = on }
    /// How long the last `git status` took, so the app can offer 大仓库模式 when it is slow.
    public private(set) var lastStatusDuration: TimeInterval = 0
    public init(url: URL, environment: [String: String] = [:], largeRepository: Bool = false) {
        initialURL = url.standardizedFileURL; self.environment = environment; self.largeRepository = largeRepository
    }

    /// `git init` in a folder that has no repository yet, so any project can be reviewed. Creates only `.git`; files
    /// stay untracked and nothing is committed. Refuses when the folder already belongs to a repository.
    public static func initialize(at url: URL, environment: [String: String] = [:]) throws {
        let git = GitProcess(directory: url.standardizedFileURL, environment: environment)
        let inside = try git.run(["rev-parse", "--is-inside-work-tree"], allowFailure: true)
        guard inside.status != 0 else { throw FolmiError.unsupported("这个文件夹已经在 Git 仓库里了。") }
        _ = try git.run(["init", "--quiet"])
    }

    /// Files inside the Git directory that status and in-progress checks look at. Where they live never changes for
    /// a repository, so one `rev-parse` answers for its whole life instead of one per refresh.
    struct GitPaths: Sendable { let index, rebaseMerge, rebaseApply, mergeHead, attributes: URL }
    func gitPaths(_ git: GitProcess) throws -> GitPaths {
        if let knownPaths { return knownPaths }
        let names = ["index", "rebase-merge", "rebase-apply", "MERGE_HEAD", "info/attributes"]
        let lines = try git.run(["rev-parse"] + names.flatMap { ["--git-path", $0] }).text.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard lines.count == names.count else { throw FolmiError.unsupported("无法读取 Git 目录位置。") }
        let urls = lines.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : git.directory.appendingPathComponent($0) }
        let paths = GitPaths(index: urls[0], rebaseMerge: urls[1], rebaseApply: urls[2], mergeHead: urls[3], attributes: urls[4])
        knownPaths = paths
        return paths
    }

    func runner() throws -> GitProcess {
        if resolvedRunner == nil {
            var path = try GitProcess(directory: initialURL, environment: environment).run(["rev-parse", "--show-toplevel"]).text
            if path.hasSuffix("\n") { path.removeLast() }
            resolvedRunner = GitProcess(directory: URL(fileURLWithPath: path, isDirectory: true), environment: environment)
        }
        var process = resolvedRunner!
        process.largeRepository = largeRepository
        return process
    }

    // Git reads have no optional locks and can wait off the actor. Mutation preflights use the
    // synchronous helpers so there is no suspension between checking a snapshot and writing.
    func read<T: Sendable>(_ operation: @escaping @Sendable (GitProcess) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let git = try runner()
        let result = try await Self.performRead(operation, with: git)
        try Task.checkCancellation()
        return result
    }

    nonisolated static func performRead<T: Sendable>(_ operation: @escaping @Sendable (GitProcess) throws -> T,
                                                      with git: GitProcess) async throws -> T {
        let qos: DispatchQoS.QoSClass = Task.currentPriority <= .utility ? .utility : .userInitiated
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                continuation.resume(with: Result { try operation(git) })
            }
        }
    }

    struct State {
        let branch: String
        let head: String?
        let files: [FileChange]
        let fingerprint: String
        var upstream: String? = nil
        var ahead: Int? = nil
        var behind: Int? = nil
    }

    func state() throws -> State {
        let git = try runner()
        let (state, duration, indexDigest) = try Self.readState(git, paths: gitPaths(git), cachedIndexDigest: cachedIndexDigest)
        cachedIndexDigest = indexDigest
        lastStatusDuration = duration
        return state
    }

    private static func readState(_ git: GitProcess, paths: GitPaths, cachedIndexDigest: IndexDigest?) throws -> (State, TimeInterval, IndexDigest?) {
        let started = Date()
        let status = try git.run(["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all"]).stdout
        let statusDuration = Date().timeIntervalSince(started)
        guard let text = String(data: status, encoding: .utf8) else { throw FolmiError.unsupported("仓库包含非 UTF-8 文件名，当前版本无法安全显示。") }
        let records = text.components(separatedBy: "\0")
        var files: [FileChange] = [], branch = "HEAD", head: String?, i = 0
        var upstream: String?, ahead: Int?, behind: Int?
        var fileRecords: [String] = []
        while i < records.count {
            let record = records[i]; i += 1
            if record.hasPrefix("# branch.head ") { branch = String(record.dropFirst(14)) }
            else if record.hasPrefix("# branch.upstream ") { upstream = String(record.dropFirst(18)) }
            else if record.hasPrefix("# branch.ab ") {
                let parts = record.dropFirst(12).split(separator: " ")
                if parts.count == 2 { ahead = Int(parts[0].dropFirst()); behind = Int(parts[1].dropFirst()) }
            }
            else if record.hasPrefix("# branch.oid ") {
                let value = String(record.dropFirst(13)); head = value == "(initial)" ? nil : value
            } else if record.hasPrefix("1 ") || record.hasPrefix("2 ") || record.hasPrefix("u ") {
                let isRename = record.hasPrefix("2 "), conflict = record.hasPrefix("u ")
                let count = conflict ? 10 : (isRename ? 9 : 8)
                let fields = record.split(separator: " ", maxSplits: count, omittingEmptySubsequences: false)
                guard fields.count == count + 1, fields[1].count == 2 else { throw FolmiError.unsupported("无法安全解析 Git 状态。") }
                let codes = Array(fields[1]); var original: String?
                if isRename {
                    guard i < records.count else { throw FolmiError.unsupported("重命名状态缺少原文件名。") }
                    original = records[i]; i += 1
                }
                let path = String(fields[count])
                files.append(FileChange(path: path, originalPath: original, indexCode: String(codes[0]), worktreeCode: String(codes[1]),
                                        isSubmodule: fields[2].hasPrefix("S")))
                fileRecords.append(record + (original.map { "\0" + $0 } ?? ""))
            } else if record.hasPrefix("? ") {
                files.append(FileChange(path: String(record.dropFirst(2)), indexCode: "?", worktreeCode: "?"))
                fileRecords.append(record)
            }
        }
        let rootPath = git.directory.path + "/"
        let worktreeDevice = FileStamp.preciseDevice(at: git.directory.path)
        var hash = SHA256()
        hash.update(data: status)
        // Large-repository status may rewrite index stat/cache data. Its entries' Git object IDs
        // are already in porcelain, so that metadata write is excluded from the fingerprint.
        let indexDigest: IndexDigest?
        if git.largeRepository {
            indexDigest = nil
        } else {
            // A plain Git status may replace the index with identical bytes. The stat is a
            // shortcut for reusing the digest, so a replacement only matters if its bytes changed.
            let (bytes, reusable) = try digestIndex(paths.index, reusing: cachedIndexDigest)
            hash.update(data: bytes)
            indexDigest = reusable
        }
        let info = paths.attributes
        let infoAttributes = try fileIdentity(info.path, preciseDevice: FileStamp.preciseDevice(at: info.deletingLastPathComponent().path))

        // Attributes can change the patch of another file, including when only the index copy changed.
        let attributeRecords = Dictionary(uniqueKeysWithValues: files.indices.compactMap { offset -> (String, String)? in
            let path = files[offset].path
            guard path == ".gitattributes" || path.hasSuffix("/.gitattributes") else { return nil }
            return (path, fileRecords[offset])
        })
        var attributeStamps: [Substring: String] = [:]
        func effectiveAttributes(in folder: Substring) throws -> String {
            if let known = attributeStamps[folder] { return known }
            let name = folder.isEmpty ? ".gitattributes" : folder + "/.gitattributes"
            let stamp = try fileIdentity(rootPath + name, preciseDevice: worktreeDevice)
            let record = attributeRecords[name] ?? ""
            let parent = folder.lastIndex(of: "/").map { folder[..<$0] } ?? ""
            let inherited = folder.isEmpty ? infoAttributes : try effectiveAttributes(in: parent)
            let current = stamp.isEmpty && record.isEmpty ? inherited : inherited + "\0" + stamp + "\0" + record
            attributeStamps[folder] = current
            return current
        }
        var identities = ""
        identities.reserveCapacity(files.count * 64)
        for offset in files.indices {
            let file = files[offset]
            let stamp = try fileIdentity(rootPath + file.path, preciseDevice: worktreeDevice)
            let original = try file.originalPath.map { try fileIdentity(rootPath + $0, preciseDevice: worktreeDevice) } ?? ""
            identities += stamp + "\0" + original + "\0"
            if !file.isSubmodule {
                let path = file.path[...]
                let folder = path.lastIndex(of: "/").map { path[..<$0] } ?? ""
                let attributes = file.isUntracked ? "" : try effectiveAttributes(in: folder)
                files[offset].revision = fileRecords[offset] + "\0" + stamp + "\0" + original + "\0" + attributes
            }
        }
        hash.update(data: Data(identities.utf8))
        hash.update(data: Data(infoAttributes.utf8))
        if let renames = try? workingRenames(files, git: git, index: paths.index), !renames.isEmpty {
            let old = Set(renames.compactMap(\.originalPath))
            let revisions = Dictionary(uniqueKeysWithValues: files.filter { old.contains($0.path) }.map { ($0.path, $0.revision ?? "") })
            let pairs = Dictionary(uniqueKeysWithValues: renames.compactMap { file in file.originalPath.map { (file.path, $0) } })
            files = files.compactMap { file in
                if old.contains(file.path) { return nil }
                guard file.isUntracked, let source = pairs[file.path] else { return file }
                hash.update(data: Data((source + "\0" + file.path + "\0").utf8))
                var moved = FileChange(path: file.path, originalPath: source, indexCode: ".", worktreeCode: "R")
                moved.revision = (revisions[source] ?? "") + "\0" + (file.revision ?? "")
                return moved
            }
        }
        return (State(branch: branch, head: head, files: files, fingerprint: hash.finalize().map { String(format: "%02x", $0) }.joined(),
                      upstream: upstream, ahead: ahead, behind: behind), statusDuration, indexDigest)
    }

    /// Status normally reports unstaged moves as a deletion and an untracked file. Keep intent-to-add
    /// entries inside a private index, and fall back to the original rows for large imports.
    private static func workingRenames(_ files: [FileChange], git: GitProcess, index: URL) throws -> [CommitFileChange] {
        let removed = files.filter { $0.indexCode == "." && $0.worktreeCode == "D" && !$0.isSubmodule }.map(\.path)
        guard !removed.isEmpty else { return [] }
        let added = files.filter { $0.isUntracked && !$0.path.hasSuffix("/") }.map(\.path)
        guard !added.isEmpty, added.count + removed.count <= 1000 else { return [] }
        return try includingNewFiles(added, git: git, index: index) { isolated in
            let args = ["diff", "--find-renames", "--diff-filter=R", "--name-status", "-z", "--"] + removed + added
            let result = try parseChangedFiles(isolated.run(args).text)
            guard Set(result.map(\.path)).count == result.count, Set(result.compactMap(\.originalPath)).count == result.count else { return [] }
            return result.filter { added.contains($0.path) && removed.contains($0.originalPath ?? "") }
        }
    }

    private static func digestIndex(_ index: URL, reusing cached: IndexDigest?) throws -> (Data, IndexDigest?) {
        guard let stamp = try FileStamp(index.path) else { return (Data(), nil) }
        let device = FileStamp.preciseDevice(at: index.deletingLastPathComponent().path)
        let precise = stamp.hasPreciseChangeTime(on: device)
        if precise, let cached, cached.stamp == stamp { return (cached.bytes, cached) }
        var hash = SHA256()
        try addFile(index, to: &hash)
        let bytes = Data(hash.finalize())
        let reusable = try precise && FileStamp(index.path) == stamp
        return (bytes, reusable ? IndexDigest(stamp: stamp, bytes: bytes) : nil)
    }

    private static func fileIdentity(_ path: String, preciseDevice: Int32?) throws -> String {
        guard let stamp = try FileStamp(path) else { return "" }
        if stamp.hasPreciseChangeTime(on: preciseDevice) { return stamp.key }
        // A coarse or unfamiliar filesystem may report identical stat data across writes.
        var hash = SHA256()
        try addFile(URL(fileURLWithPath: path), to: &hash)
        return Data(hash.finalize()).base64EncodedString()
    }

    private static func addFile(_ url: URL, to hash: inout SHA256) throws {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { hash.update(data: Data("<missing>".utf8)); return }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            hash.update(data: Data(try FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8)); return
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { hash.update(data: Data("<directory>".utf8)); return }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        while let data = try handle.read(upToCount: 128 * 1024), !data.isEmpty { hash.update(data: data) }
    }

    /// The work tree plus the Git directories that hold its index and refs; a linked worktree keeps them outside the work tree.
    /// Untracked paths `.gitignore` covers, relative to `directory`. A folder that is ignored as a whole comes back
    /// once (in `directories`) instead of file by file, so `node_modules` costs one entry.
    public func ignoredPaths(in directory: URL) async throws -> IgnoredPaths {
        let git = GitProcess(directory: directory, environment: environment)
        return try await Self.performRead({ git in
            let output = try git.run(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"])
            var result = IgnoredPaths()
            for record in output.text.split(separator: "\0") where !record.isEmpty {
                if record.hasSuffix("/") { result.directories.insert(String(record.dropLast())) }
                else { result.files.insert(String(record)) }
            }
            return result
        }, with: git)
    }

    public func watchedDirectories() async throws -> [URL] {
        let git = try runner()
        let lines = try git.run(["rev-parse", "--absolute-git-dir", "--git-common-dir"]).text.components(separatedBy: "\n").filter { !$0.isEmpty }
        let gitDirectories = lines.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : git.directory.appendingPathComponent($0) }
        let rootPath = git.directory.standardizedFileURL.path + "/"
        return [git.directory] + gitDirectories.map(\.standardizedFileURL).filter { !($0.path + "/").hasPrefix(rootPath) }
    }

    /// Status plus branches, recent commits, remotes and stashes. With `previous`, when only work tree files changed
    /// (nothing under the Git directory), the ref-derived parts are kept if HEAD, branch and upstream still match,
    /// so a refresh is one `git status`. Otherwise the ref reads run side by side: each is mostly process start-up.
    public func load(reusing previous: RepositorySnapshot? = nil, refreshMonitorIndex: Bool = true) async throws -> RepositorySnapshot {
        var git = try runner()
        git.refreshMonitorIndex = refreshMonitorIndex
        let current: State
        if git.largeRepository && refreshMonitorIndex {
            current = try state()
        } else {
            let paths = try gitPaths(git)
            let cached = cachedIndexDigest
            let (state, duration, indexDigest) = try await Self.performRead({ try Self.readState($0, paths: paths, cachedIndexDigest: cached) }, with: git)
            cachedIndexDigest = indexDigest
            lastStatusDuration = duration
            current = state
        }
        if let previous, previous.remoteBranches != nil, previous.root == git.directory, previous.head == current.head, previous.branch == current.branch,
           previous.upstream == current.upstream, previous.ahead == current.ahead, previous.behind == current.behind {
            return RepositorySnapshot(root: git.directory, branch: current.branch, head: current.head, files: current.files, commits: previous.commits,
                                      branches: previous.branches, remotes: previous.remotes, fingerprint: current.fingerprint,
                                      upstream: current.upstream, ahead: current.ahead, behind: current.behind, unpushed: previous.unpushed,
                                      operation: try operationInProgress(git), stashCount: previous.stashCount, remoteBranches: previous.remoteBranches)
        }
        var jobs: [(arguments: [String], allowFailure: Bool)] = [
            (["for-each-ref", Self.branchRefFormat, "refs/heads/", "refs/remotes/"], false),
            (["remote"], false),
            (Self.stashListArguments, true)
        ]
        if let head = current.head {
            jobs.append((["log", "-40", "--format=%H%x00%h%x00%at%x00%s%x00"], false))
            jobs.append((Self.unpushedCountArguments(from: head), false))
        }
        let refJobs = jobs
        let outputs = try await Self.performRead({ try Self.runSideBySide($0, refJobs) }, with: git)
        let remotes = outputs[1].components(separatedBy: .newlines).filter { !$0.isEmpty }
        let stashCount = Self.parseStashList(outputs[2]).count
        let (branches, remoteBranches) = Self.parseBranchRefs(outputs[0], remotes: remotes)
        var commits: [CommitSummary] = []
        if current.head != nil {
            let log = outputs[3].components(separatedBy: "\0")
            var i = 0
            while i + 3 < log.count {
                let id = log[i].trimmingCharacters(in: .newlines)
                let date = TimeInterval(log[i + 2]).map { Date(timeIntervalSince1970: $0) }
                if !id.isEmpty { commits.append(CommitSummary(id: id, shortID: log[i + 1], subject: log[i + 3], date: date)) }
                i += 4
            }
        }
        var unpushed = current.ahead
        if current.head != nil, !remotes.isEmpty { unpushed = Int(outputs[4].trimmingCharacters(in: .whitespacesAndNewlines)) }
        return RepositorySnapshot(root: git.directory, branch: current.branch, head: current.head, files: current.files, commits: commits, branches: branches, remotes: remotes, fingerprint: current.fingerprint,
                                  upstream: current.upstream, ahead: current.ahead, behind: current.behind, unpushed: unpushed,
                                  operation: try operationInProgress(git), stashCount: stashCount, remoteBranches: remoteBranches)
    }

    static let branchRefFormat = "--format=%(refname)%09%(symref)%09%(objectname)"

    static func parseBranchRefs(_ output: String, remotes: [String]) -> (local: [String], remote: [RemoteBranch]) {
        let remoteNames = remotes.sorted { $0.count > $1.count }
        var local: [String] = [], tracking: [RemoteBranch] = []
        for row in output.split(separator: "\n") {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            let ref = fields[0]
            if ref.hasPrefix("refs/heads/") {
                local.append(String(ref.dropFirst(11)))
            } else if ref.hasPrefix("refs/remotes/"), fields[1].isEmpty {
                let short = ref.dropFirst(13)
                guard let remote = remoteNames.first(where: { short.hasPrefix($0 + "/") }) else { continue }
                tracking.append(RemoteBranch(name: String(short.dropFirst(remote.count + 1)), remote: remote, object: String(fields[2])))
            }
        }
        return (local, tracking)
    }

    /// A commit published to another remote branch still counts as ahead of its upstream for pulling.
    public static func unpushedCountArguments(from commit: String) -> [String] {
        ["rev-list", "--count", commit, "--not", "--remotes"]
    }

    /// Runs read-only Git commands at the same time and returns their output in order; the first failure is thrown.
    static func runSideBySide(_ git: GitProcess, _ jobs: [(arguments: [String], allowFailure: Bool)]) throws -> [String] {
        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var texts: [String]
            var error: Error?
            init(_ count: Int) { texts = Array(repeating: "", count: count) }
        }
        let results = Results(jobs.count)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            do {
                let text = try git.run(jobs[index].arguments, allowFailure: jobs[index].allowFailure).text
                results.lock.lock(); results.texts[index] = text; results.lock.unlock()
            } catch {
                results.lock.lock(); if results.error == nil { results.error = error }; results.lock.unlock()
            }
        }
        if let error = results.error { throw error }
        return results.texts
    }

    public func diff(for file: FileChange, area: ChangeArea) async throws -> FileDiff {
        var git = try runner()
        git.refreshMonitorIndex = false
        let paths = try gitPaths(git)
        let cached = cachedIndexDigest
        let (diff, indexDigest) = try await Self.performRead({ git in
            let (before, _, digest) = try Self.readState(git, paths: paths, cachedIndexDigest: cached)
            let result = try Self.readDiff(for: file, area: area, state: before, git: git)
            let (after, _, reusable) = try Self.readState(git, paths: paths, cachedIndexDigest: digest)
            guard after.fingerprint == before.fingerprint else { throw FolmiError.staleSnapshot }
            return (result, reusable)
        }, with: git)
        try Task.checkCancellation()
        cachedIndexDigest = indexDigest
        return diff
    }

    /// For showing a diff: trusts the snapshot the file came from instead of re-reading the whole status around the
    /// `git diff`. The result carries the snapshot's fingerprint, so staging from it still re-checks everything (a
    /// stale view is refused by `apply`).
    public func diff(for file: FileChange, area: ChangeArea, snapshotFingerprint: String) async throws -> FileDiff {
        try await read { git in
            try Self.readDiff(for: file, area: area, snapshotFingerprint: snapshotFingerprint, git: git)
        }
    }

    func makeDiff(for file: FileChange, area: ChangeArea) throws -> FileDiff {
        let before = try state()
        let diff = try Self.readDiff(for: file, area: area, state: before, git: runner())
        guard try state().fingerprint == before.fingerprint else { throw FolmiError.staleSnapshot }
        return diff
    }

    private static func readDiff(for file: FileChange, area: ChangeArea, state: State, git: GitProcess) throws -> FileDiff {
        guard let actual = state.files.first(where: { $0.path == file.path }) else { throw FolmiError.staleSnapshot }
        return try Self.readDiff(for: actual, area: area, snapshotFingerprint: state.fingerprint, git: git)
    }

    private static func readDiff(for actual: FileChange, area: ChangeArea, snapshotFingerprint: String,
                                 git: GitProcess, report: ReadStageReporter? = nil) throws -> FileDiff {
        guard area == .working ? actual.hasWorking : actual.hasStaged else { throw FolmiError.staleSnapshot }
        var raw = "", notice: String?
        if actual.isUntracked {
            let url = git.directory.appendingPathComponent(actual.path)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if attrs[.type] as? FileAttributeType == .typeRegular, (attrs[.size] as? NSNumber)?.intValue ?? 0 <= 1024 * 1024 {
                let data = try Data(contentsOf: url)
                if !data.contains(0), let value = UTF8Text.decode(data) { raw = value }
                else { notice = "二进制或非 UTF-8 文件，请按整个文件暂存。" }
            }
            notice = notice ?? "新文件请先按整个文件暂存。"
        } else {
            let rename = (area == .staged ? actual.indexCode : actual.worktreeCode) == "R"
            let paths = rename ? [actual.originalPath, actual.path].compactMap { $0 } : [actual.path]
            let args = diffArguments(area) + ["--find-renames", "--"] + paths
            let bytes = try Self.timeRead(.git, report: report) {
                try includingNewFiles(rename && area == .working ? [actual.path] : [], git: git) { try $0.run(args).stdout }
            }
            guard let value = UTF8Text.decode(bytes) else { throw FolmiError.unsupported("差异包含非 UTF-8 文本，请使用整个文件暂存。") }
            raw = value
        }
        return Self.timeRead(.parse, report: report) {
            Self.finishDiff(for: actual, area: area, raw: raw, notice: notice, snapshotFingerprint: snapshotFingerprint)
        }
    }

    private static func finishDiff(for actual: FileChange, area: ChangeArea, raw: String, notice initialNotice: String? = nil,
                                   snapshotFingerprint: String) -> FileDiff {
        var notice = initialNotice
        let hunks = actual.isUntracked ? [] : Patch.hunks(raw)
        if actual.isConflict { notice = "冲突文件暂不支持部分暂存，请先在编辑器中解决冲突。" }
        else if actual.originalPath != nil { notice = "重命名请使用整个文件操作。" }
        else if raw.components(separatedBy: "\n").contains(where: { $0.hasPrefix("index ") && $0.hasSuffix(" 120000") }) { notice = "符号链接请使用整个文件操作。" }
        else if raw.components(separatedBy: "\n").contains(where: { $0.hasPrefix("index ") && $0.hasSuffix(" 160000") }) { notice = "子模块请使用整个文件操作。" }
        else if raw.contains("Binary files ") || raw.contains("GIT binary patch") { notice = "二进制文件仅支持整个文件操作。" }
        else if raw.contains("\nnew file mode ") || raw.contains("\ndeleted file mode ") || raw.contains("\nold mode ") || raw.contains("\nnew mode ") { notice = "新增、删除或文件模式变化请使用整个文件操作。" }
        else if hunks.isEmpty, notice == nil { notice = "当前区域没有可操作的文本差异。" }
        let fingerprint = SHA256.hash(data: Data(((actual.revision ?? snapshotFingerprint) + "\0" + area.rawValue + "\0" + actual.path + "\0" + raw).utf8)).map { String(format: "%02x", $0) }.joined()
        return FileDiff(file: actual, area: area, rawPatch: raw, hunks: hunks, fingerprint: fingerprint, isPartialSupported: notice == nil,
                        notice: notice, versions: Self.versions(of: actual, area: area)).bound(to: snapshotFingerprint)
    }

    static func diffArguments(_ area: ChangeArea) -> [String] {
        ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--full-index", "--unified=3"]
            + (area == .staged ? ["--cached"] : [])
    }

    public enum ReadStage: Sendable { case git, parse }
    public typealias ReadStageReporter = @Sendable (ReadStage, Duration) -> Void

    private static func timeRead<T>(_ stage: ReadStage, report: ReadStageReporter?, _ work: () throws -> T) rethrows -> T {
        guard let report else { return try work() }
        let start = ContinuousClock.now
        defer { report(stage, ContinuousClock.now - start) }
        return try work()
    }

    /// Reads a small batch so callers can publish the first results while keeping Git process count low.
    public func diffs(for files: [FileChange], area: ChangeArea, snapshotFingerprint: String,
                      report: ReadStageReporter? = nil) async throws -> [String: FileDiff] {
        try await read { git in
            let tracked = files.filter { !$0.isUntracked && !$0.isConflict && !$0.isSubmodule && $0.originalPath == nil }
            var result: [String: FileDiff] = [:]
            if tracked.count > 1,
               let output = try? Self.timeRead(.git, report: report, {
                   try git.run(Self.diffArguments(area) + ["--raw", "-z", "--patch", "--"] + tracked.map(\.path))
               }) {
                Self.timeRead(.parse, report: report) {
                    guard let patches = Self.splitPatches(output.stdout) else { return }
                    for file in tracked {
                        guard let bytes = patches[file.path], let raw = UTF8Text.decode(bytes) else { continue }
                        result[file.path] = Self.finishDiff(for: file, area: area, raw: raw, snapshotFingerprint: snapshotFingerprint)
                    }
                }
            }
            // Unmerged/type-changed records need not map 1:1 to patches. Preserve the single-file
            // behavior for those, missing paths and batches that exceed Git's output limit.
            for file in files where result[file.path] == nil {
                result[file.path] = try? Self.readDiff(for: file, area: area, snapshotFingerprint: snapshotFingerprint, git: git, report: report)
            }
            return result
        }
    }

    private static func splitPatches(_ bytes: Data) -> [String: Data]? {
        if bytes.isEmpty { return [:] }
        var remaining = bytes[...]
        var paths: [String] = []
        while remaining.first == 58 { // :<mode> <mode> <oid> <oid> <status> NUL <path> NUL
            guard let headerEnd = remaining.firstIndex(of: 0), headerEnd > remaining.startIndex,
                  remaining[headerEnd - 1] != 84, remaining[headerEnd - 1] != 85 else { return nil }
            remaining = remaining.suffix(from: headerEnd + 1)
            guard let pathEnd = remaining.firstIndex(of: 0), let path = String(data: remaining.prefix(upTo: pathEnd), encoding: .utf8) else {
                return nil
            }
            paths.append(path)
            remaining = remaining.suffix(from: pathEnd + 1)
        }
        guard remaining.first == 0 else { return nil }
        remaining = remaining.dropFirst()
        let firstHeader = Data("diff --git ".utf8)
        let nextHeader = Data("\ndiff --git ".utf8)
        var result: [String: Data] = [:]
        for path in paths {
            guard remaining.starts(with: firstHeader), result[path] == nil else { return nil }
            let end = remaining.range(of: nextHeader).map { $0.lowerBound + 1 } ?? remaining.endIndex
            result[path] = remaining.prefix(upTo: end)
            remaining = remaining.suffix(from: end)
        }
        return remaining.isEmpty ? result : nil
    }

    /// Working area: the index against the file on disk. Staged: HEAD against the index.
    static func versions(of file: FileChange, area: ChangeArea) -> FileVersions {
        let oldPath = (area == .working && file.worktreeCode != "R") ? file.path : file.originalPath ?? file.path
        if area == .working {
            return FileVersions(old: file.isUntracked ? nil : .object(":" + oldPath),
                                new: file.worktreeCode == "D" ? nil : .worktree(file.path))
        }
        return FileVersions(old: file.indexCode == "A" ? nil : .object("HEAD:" + oldPath),
                            new: file.indexCode == "D" ? nil : .object(":" + file.path))
    }

    /// Lines added and removed per changed file, keyed `"<area>:<path>"` (`ChangeArea.rawValue`). Binary files are left
    /// out; an untracked file counts its own lines when it is at most `untrackedLimit` bytes.
    public func lineCounts(untracked: [String], untrackedLimit: Int = 512 * 1_024) async throws -> [String: LineCount] {
        try await read { git in
            var counts: [String: LineCount] = [:]
            let jobs = ChangeArea.allCases.map { area in
                (["diff", "--numstat", "-z", "--no-color", "--no-ext-diff", "--no-textconv"] + (area == .staged ? ["--cached"] : []), true)
            }
            for (area, output) in zip(ChangeArea.allCases, try Self.runSideBySide(git, jobs)) {
                for (path, count) in LineCount.parseNumstat(output) {
                    counts[area.rawValue + ":" + path] = count
                }
            }
            for path in untracked {
                guard let url = Self.workingFileURL(path, root: git.directory),
                      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= untrackedLimit,
                      let data = try? Data(contentsOf: url), !data.prefix(8_000).contains(0) else { continue }
                let newlines = data.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
                counts[ChangeArea.working.rawValue + ":" + path] = LineCount(added: newlines + (data.last == 10 || data.isEmpty ? 0 : 1), removed: 0)
            }
            return counts
        }
    }

    /// A regular file in the working tree at `path`, without reading it; nil when it is not there or the path (or a link
    /// on the way) leads outside the repository.
    public func workingFileURL(_ path: String) throws -> URL? {
        Self.workingFileURL(path, root: try runner().directory)
    }

    static func workingFileURL(_ path: String, root directory: URL) -> URL? {
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let url = directory.appendingPathComponent(path)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
              url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return url
    }

    /// A version's bytes, or nil when it does not exist there. Bigger than `limit` throws `outputLimit`.
    public func bytes(of version: FileVersion, limit: Int = 64 * 1_024 * 1_024) async throws -> Data? {
        if case .bytes(let data) = version { return data }
        return try await read { git in
            switch version {
            case .bytes(let data):
                return data
            case .worktree(let path):
                guard let url = Self.workingFileURL(path, root: git.directory) else { return nil }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= limit else { throw FolmiError.outputLimit }
                return try Data(contentsOf: url)
            case .object(let name):
                // A name with no ':' or starting with '-' is not one of ours.
                guard name.contains(":"), !name.hasPrefix("-") else { return nil }
                let size = try git.run(["cat-file", "-s", name], allowFailure: true)
                guard size.status == 0 else { return nil }
                guard let count = Int(size.text.trimmingCharacters(in: .whitespacesAndNewlines)), count <= limit else {
                    throw FolmiError.outputLimit
                }
                return try git.run(["cat-file", "blob", name], stdoutLimit: limit + 1).stdout
            }
        }
    }

    func require(_ fingerprint: String) throws -> State {
        let current = try state()
        guard current.fingerprint == fingerprint else { throw FolmiError.staleSnapshot }
        return current
    }

    public func stage(_ file: FileChange, expectedFingerprint: String) async throws {
        try await stage([file], expectedFingerprint: expectedFingerprint)
    }

    /// Stages several files in one `git add`; the paths go in on stdin, so any number of them fits.
    public func stage(_ files: [FileChange], expectedFingerprint: String) async throws {
        let current = try require(expectedFingerprint)
        let git = try runner()
        var paths: [String] = []
        for file in files {
            guard let actual = current.files.first(where: { $0.path == file.path }) else { throw FolmiError.staleSnapshot }
            // A staged move can have a new, unreviewed file at the old name. Only a work-tree move
            // needs to stage the deletion of its source.
            if actual.worktreeCode == "R", let original = actual.originalPath { paths.append(original) }
            paths.append(actual.path)
        }
        guard !paths.isEmpty else { return }
        _ = try git.run(["--literal-pathspecs", "add", "--pathspec-from-file=-", "--pathspec-file-nul"], input: Self.pathspecs(paths))
    }

    public func unstage(_ file: FileChange, expectedFingerprint: String) async throws {
        try await unstage([file], expectedFingerprint: expectedFingerprint)
    }

    public func unstage(_ files: [FileChange], expectedFingerprint: String) async throws {
        let current = try require(expectedFingerprint)
        var paths: [String] = []
        for file in files {
            guard let actual = current.files.first(where: { $0.path == file.path }), actual.hasStaged else { throw FolmiError.staleSnapshot }
            paths += actual.originalPath.map { [$0, actual.path] } ?? [actual.path]
        }
        guard !paths.isEmpty else { return }
        let git = try runner()
        if current.head == nil {
            let format = try git.run(["rev-parse", "--show-object-format"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
            let zero = String(repeating: "0", count: format == "sha256" ? 64 : 40)
            let removal = paths.map { "0 \(zero)\t\($0)\0" }.joined()
            _ = try git.run(["update-index", "-z", "--index-info"], input: Data(removal.utf8))
        }
        else { _ = try git.run(["--literal-pathspecs", "restore", "--staged", "--pathspec-from-file=-", "--pathspec-file-nul"], input: Self.pathspecs(paths)) }
    }

    /// NUL-separated paths for `--pathspec-from-file`; `--literal-pathspecs` keeps a name with `*` or `?` from
    /// matching other files.
    static func pathspecs(_ paths: [String]) -> Data {
        Data(paths.map { $0 + "\0" }.joined().utf8)
    }

    /// Stages or unstages part of a hunk by rewriting the file's index entry: read the index blob, apply the chosen
    /// lines to that text, write the result as a new blob and point the index at it. No patch is built, so there is
    /// no context matching or fuzz; any mismatch with the index is reported as a stale view.
    public func apply(diff: FileDiff, hunkID: String, selectedLineIDs: Set<Int>? = nil) async throws {
        guard diff.isPartialSupported else { throw FolmiError.unsupported(diff.notice ?? "此文件暂不支持部分操作。") }
        let fresh = try makeDiff(for: diff.file, area: diff.area)
        guard fresh.snapshotFingerprint == diff.snapshotFingerprint, fresh.fingerprint == diff.fingerprint, fresh.rawPatch == diff.rawPatch else { throw FolmiError.staleSnapshot }
        guard let hunk = fresh.hunks.first(where: { $0.id == hunkID }) else { throw FolmiError.invalidSelection }
        let git = try runner()
        let entry = try self.indexEntry(for: fresh.file.path, git: git)
        let blob = try git.run(["cat-file", "blob", entry.object]).stdout
        guard let indexText = UTF8Text.decode(blob) else { throw FolmiError.unsupported("暂存区内容不是 UTF-8 文本，请按整个文件操作。") }
        let updated = try Patch.indexContent(indexText, diff: fresh, hunk: hunk, selection: selectedLineIDs)
        // Blob form already: the diff shows clean-filtered text, so skip filters when writing it back.
        let object = try git.run(["hash-object", "-w", "--no-filters", "--stdin"], input: Data(updated.utf8)).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Re-check just before the write; Git takes its own index lock for update-index.
        guard try self.indexEntry(for: fresh.file.path, git: git) == entry else { throw FolmiError.staleSnapshot }
        let checked = try makeDiff(for: diff.file, area: diff.area)
        guard checked.snapshotFingerprint == fresh.snapshotFingerprint, checked.fingerprint == fresh.fingerprint else { throw FolmiError.staleSnapshot }
        _ = try git.run(["update-index", "--cacheinfo", "\(entry.mode),\(object),\(fresh.file.path)"])
    }

    /// One file's stage-0 entry in the index with its blob bytes, for comparing the editor buffer against the index.
    public struct IndexFile: Sendable, Equatable {
        public let path: String
        public let mode: String
        public let object: String
        public let data: Data
        public init(path: String, mode: String, object: String, data: Data) { self.path = path; self.mode = mode; self.object = object; self.data = data }
    }

    /// The file's index content, or nil when it is not tracked as a regular file (untracked, conflicted, symlink, submodule).
    public func indexFile(path: String) async throws -> IndexFile? {
        try await read { git in
            guard let entry = try? self.indexEntry(for: path, git: git) else { return nil }
            let data = try git.run(["cat-file", "blob", entry.object]).stdout
            return IndexFile(path: path, mode: entry.mode, object: entry.object, data: data)
        }
    }

    /// Points the file's index entry at new content, keeping its mode. Refuses when the entry moved since `expectedObject`.
    public func replaceIndexFile(path: String, data: Data, expectedObject: String) async throws {
        let git = try runner()
        let entry = try self.indexEntry(for: path, git: git)
        guard entry.object == expectedObject else { throw FolmiError.staleSnapshot }
        let object = try git.run(["hash-object", "-w", "--no-filters", "--stdin"], input: data).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard try self.indexEntry(for: path, git: git) == entry else { throw FolmiError.staleSnapshot }
        _ = try git.run(["update-index", "--cacheinfo", "\(entry.mode),\(object),\(path)"])
    }

    struct IndexEntry: Equatable { let mode: String; let object: String }

    nonisolated func indexEntry(for path: String, git: GitProcess) throws -> IndexEntry {
        let records = try git.run(["ls-files", "-s", "-z", "--", path]).text.split(separator: "\0").map(String.init)
        guard records.count == 1, let tab = records[0].firstIndex(of: "\t"), String(records[0][records[0].index(after: tab)...]) == path else {
            throw FolmiError.staleSnapshot
        }
        let fields = records[0][..<tab].split(separator: " ")
        guard fields.count == 3, fields[2] == "0", ["100644", "100755"].contains(fields[0]) else {
            throw FolmiError.unsupported("只能部分暂存普通文本文件。")
        }
        return IndexEntry(mode: String(fields[0]), object: String(fields[1]))
    }

    public func commit(message: String, amend: Bool, expectedFingerprint: String) async throws -> String {
        let current = try require(expectedFingerprint)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FolmiError.unsupported("提交信息不能为空。") }
        guard !current.files.contains(where: \.isConflict) else { throw FolmiError.unsupported("请先解决所有冲突后再提交。") }
        guard amend ? current.head != nil : current.files.contains(where: \.hasStaged) else { throw FolmiError.unsupported("没有可提交的暂存内容。") }
        var args = ["commit", "--cleanup=verbatim", "--file=-"]
        if amend { args.append("--amend") }
        _ = try runner().run(args, input: Data(message.utf8))
        return try runner().run(["rev-parse", "HEAD"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func stagedReviewPatch(limit: Int = 4_000_000, paths: [String]? = nil) async throws -> String {
        try await read { git in
            try Self.readStagedReviewPatch(git, limit: limit, paths: paths)
        }
    }

    private static func readStagedReviewPatch(_ git: GitProcess, limit: Int, paths: [String]? = nil) throws -> String {
        let args = ["-c", "core.quotePath=false", "diff", "--cached", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=2"]
        let patch = try git.run(args + (paths.map { ["--"] + $0 } ?? [])).text
        guard patch.utf8.count > limit else { return patch }
        return String(decoding: patch.utf8.prefix(limit), as: UTF8.self) + "\n…（diff 已截断）"
    }

    /// The staged change for writing a commit message: stat, then the patch cut at `limit` bytes.
    public func stagedPatch(limit: Int = 60_000) async throws -> (stat: String, patch: String, subjects: [String]) {
        try await read { git in
            let stat = try git.run(["diff", "--cached", "--no-color", "--stat=120"]).text
            let patch = try Self.readStagedReviewPatch(git, limit: limit)
            let subjects = try git.run(["log", "-20", "--format=%s"], allowFailure: true).text.components(separatedBy: "\n").filter { !$0.isEmpty }
            return (stat, patch, subjects)
        }
    }

    public func latestCommitMessage() async throws -> String {
        try await read { try $0.run(["show", "-s", "--format=%B", "HEAD"]).text }
    }

    // MARK: One file's history

    public struct FileRevision: Identifiable, Sendable, Equatable {
        public let id: String
        public let shortID: String
        public let date: Date
        public let subject: String
        public let author: String
        /// The file's path in that commit (it may have been renamed since).
        public let path: String
    }

    /// Commits that changed the file, newest first, following renames.
    public func fileHistory(path: String, limit: Int = 60) async throws -> [FileRevision] {
        try await read { git in
            guard try git.run(["rev-parse", "--verify", "--quiet", "HEAD"], allowFailure: true).status == 0 else { return [] }
            let text = try git.run(["log", "--follow", "-n", String(limit), "--name-only", "-z",
                                    "--format=%x01%H%x00%h%x00%at%x00%an%x00%s", "--", path]).text
            var result: [FileRevision] = []
            for record in text.components(separatedBy: "\u{1}") where !record.isEmpty {
                let fields = record.components(separatedBy: "\0").map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
                guard fields.count >= 6 else { continue }
                result.append(FileRevision(id: fields[0], shortID: fields[1], date: Date(timeIntervalSince1970: TimeInterval(fields[2]) ?? 0),
                                           subject: fields[4], author: fields[3], path: fields[5]))
            }
            return result
        }
    }

    /// The file's text in a commit; nil when it did not exist there or is not UTF-8.
    public func fileText(commit: String, path: String) async throws -> String? {
        try await read { git in
            let object = try self.verifiedCommit(commit, git: git)
            let result = try git.run(["show", "\(object):\(path)"], allowFailure: true)
            guard result.status == 0 else { return nil }
            return String(data: result.stdout, encoding: .utf8)
        }
    }
    /// The file as HEAD has it; nil on an unborn branch, when the file is not in HEAD, or when it is not UTF-8.
    public func headFileText(path: String) async throws -> String? {
        try await read { git in
            let result = try git.run(["show", "HEAD:" + path], allowFailure: true)
            guard result.status == 0 else { return nil }
            return UTF8Text.decode(result.stdout)
        }
    }
    /// The first parent of a commit, or nil for a root commit.
    public func parent(of commit: String) async throws -> String? {
        try await read { git in
            let parents = try git.run(["rev-list", "--parents", "-n", "1", try self.verifiedCommit(commit, git: git)]).text
                .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
            return parents.count > 1 ? String(parents[1]) : nil
        }
    }

    // MARK: History

    public enum HistoryScope: Hashable, Sendable {
        case allBranches, currentBranch
        /// The current branch, its upstream and the branch it will be merged into (`BranchOverview.focus`).
        case focus
        /// Only these refs (full names from `BranchOverview`); ones that no longer exist are skipped.
        case refs([String])
    }

    /// Commits reachable from the scope's refs (all: HEAD, local and remote branches and tags), newest first with
    /// children before parents. A path follows that file's renames on the current branch. A branch comparison
    /// shows only commits exclusive to the selected side, independent of the graph's normal scope.
    public func history(limit: Int = 500, path: String? = nil, scope: HistoryScope = .allBranches, search: String? = nil,
                        codeSearch: Bool = false, skip: Int = 0, overview: BranchOverview? = nil, comparison: BranchOverview.Comparison? = nil,
                        hasHead knownHead: Bool? = nil,
                        report: ReadStageReporter? = nil) async throws -> [CommitNode] {
        try await read { git in
            let hasHead = try knownHead ?? (self.refObject("HEAD", git: git) != nil)
            let format = "--format=%H%x00%P%x00%h%x00%an%x00%ae%x00%at%x00%D%x00%s"
            var args = ["log", "-z", "--decorate=short", "-n", String(max(1, limit)), "--skip=" + String(max(0, skip)), format]
            if let search, !search.isEmpty {
                if codeSearch {
                    // -G matches additions and removals, even when the number of occurrences stays the same.
                    args += [Self.codeSearchArgument(search)]
                } else {
                    args += ["--fixed-strings", "--regexp-ignore-case", "--grep=" + search]
                }
            }
            if let path {
                guard hasHead else { return [] }
                let output = try Self.timeRead(.git, report: report) { try git.run(args + ["--follow", "HEAD", "--", path]) }
                return Self.timeRead(.parse, report: report) { CommitNode.parse(output.stdout) }
            }
            let revisions: [String]
            if let comparison {
                let snapshot = try overview ?? self.readBranchOverview(git: git)
                guard let pair = comparison.branches(in: snapshot) else { return [] }
                // Use the same tips the displayed ahead/behind counts came from, even if another fetch is finishing.
                let local = pair.local.commit, upstream = pair.upstream.commit
                revisions = [comparison.side == .upstream ? local + ".." + upstream : upstream + ".." + local]
            } else {
                switch scope {
                case .allBranches:
                    revisions = (hasHead ? ["HEAD"] : []) + ["--branches", "--remotes", "--tags"]
                case .currentBranch:
                    revisions = hasHead ? ["HEAD"] : []
                case .focus:
                    revisions = (hasHead ? ["HEAD"] : []) + (try (overview ?? self.readBranchOverview(git: git)).focus)
                case .refs(let names):
                    let known = Set(try (overview ?? self.readBranchOverview(git: git)).refs.map(\.ref))
                    revisions = names.filter(known.contains)
                }
            }
            guard !revisions.isEmpty else { return [] }
            let output = try Self.timeRead(.git, report: report) { try git.run(args + ["--date-order"] + revisions + ["--"]) }
            return Self.timeRead(.parse, report: report) { CommitNode.parse(output.stdout) }
        }
    }

    private static func codeSearchArgument(_ search: String) -> String {
        let special = "\\.^$*+?()[]{}|".unicodeScalars
        return "-G" + search.unicodeScalars.map { special.contains($0) ? "\\" + String($0) : String($0) }.joined()
    }

    public func matchingCodeFiles(in id: String, search: String) async throws -> Set<String> {
        try await read { git in
            let target = try self.verifiedCommit(id, git: git)
            let base = try self.parentOrEmptyTree(target, git: git)
            let result = try git.run(["diff", "--no-ext-diff", "--find-renames", "--name-only", "-z",
                                      Self.codeSearchArgument(search), base, target, "--"])
            return Set(result.text.split(separator: "\0").map(String.init))
        }
    }

    /// The commit's message and the files it changed against its first parent.
    public func commitDetail(_ id: String) async throws -> CommitDetail {
        try await read { git in
            guard !id.isEmpty, id.allSatisfy(\.isHexDigit) else { throw FolmiError.unsupported("无效的提交编号。") }
            let meta = try git.run(["show", "-s", "--format=%H%x00%P%x00%cn%x00%ct%x00%B", id + "^{commit}"]).text
            let parts = meta.split(separator: "\0", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5 else { throw FolmiError.unsupported("无法读取提交信息。") }
            let object = parts[0]
            let base = try parts[1].split(separator: " ").first.map(String.init) ?? Self.emptyTree(git)
            var detail = CommitDetail(id: object, message: parts[4].trimmingCharacters(in: .newlines), committer: parts[2],
                                      committerDate: Date(timeIntervalSince1970: TimeInterval(parts[3]) ?? 0),
                                      files: try Self.commitFiles(base: base, target: object, git: git, detectRenames: true))
            detail.comparisonBase = base
            return detail
        }
    }

    // Mutation callers need one entry per path, even when Git finds a rename.
    static func commitFiles(base: String, target: String, git: GitProcess, detectRenames: Bool = false) throws -> [CommitFileChange] {
        let detection = detectRenames ? "--find-renames" : "--no-renames"
        return try parseChangedFiles(git.run(["diff-tree", "-r", "-z", detection, "--name-status", base, target]).text)
    }

    static func parseChangedFiles(_ output: String) -> [CommitFileChange] {
        let records = output.components(separatedBy: "\0")
        var files: [CommitFileChange] = []
        var index = 0
        while index + 1 < records.count {
            let status = records[index]
            if status.hasPrefix("R"), index + 2 < records.count {
                files.append(CommitFileChange(path: records[index + 2], status: "R", originalPath: records[index + 1]))
                index += 3
                continue
            }
            if !status.isEmpty { files.append(CommitFileChange(path: records[index + 1], status: String(status.prefix(1)))) }
            index += 2
        }
        return files
    }

    /// One file's change in a commit, against its first parent. Read only: `isPartialSupported` is always false.
    public func commitDiff(_ id: String, file: CommitFileChange) async throws -> FileDiff {
        try await read { git in
            let object = try self.verifiedCommit(id, git: git)
            let base = try self.parentOrEmptyTree(object, git: git)
            return try Self.readOnlyDiff(base: base, target: object, file: file, git: git)
        }
    }

    public func commitDiff(_ detail: CommitDetail, file: CommitFileChange) async throws -> FileDiff {
        if let local = detail.localComparison { return try await compareDiff(base: detail.id, local: local, file: file) }
        guard let base = detail.comparisonBase else { return try await commitDiff(detail.id, file: file) }
        return try await read { git in
            try Self.readOnlyDiff(base: base, target: detail.id, file: file, git: git, comparesCommits: detail.comparesCommits)
        }
    }

    static func readOnlyDiff(base: String, target: String, file: CommitFileChange, git: GitProcess, comparesCommits: Bool = false) throws -> FileDiff {
        let bytes = try git.run(diffArguments(.working) + ["--find-renames", base, target, "--"] + file.paths).stdout
        let key = base + "\0" + target + "\0" + file.path
        let versions = FileVersions(old: file.status == "A" && !comparesCommits ? nil : .object(base + ":" + (file.originalPath ?? file.path)),
                                    new: file.status == "D" && !comparesCommits ? nil : .object(target + ":" + file.path))
        return readOnlyDiff(bytes: bytes, file: file, area: .staged, key: key, versions: versions)
    }

    static func readOnlyDiff(bytes: Data, file: CommitFileChange, area: ChangeArea, key: String, versions: FileVersions) -> FileDiff {
        let change = FileChange(path: file.path, originalPath: file.originalPath, indexCode: area == .staged ? file.status : ".",
                                worktreeCode: area == .working ? file.status : ".")
        guard let raw = UTF8Text.decode(bytes) else {
            return FileDiff(file: change, area: area, rawPatch: "", hunks: [], fingerprint: key,
                            isPartialSupported: false, notice: "差异包含非 UTF-8 文本，无法显示。", versions: versions)
        }
        let hunks = Patch.hunks(raw)
        let notice: String? = raw.contains("Binary files ") || raw.contains("GIT binary patch") ? "二进制文件，无法显示文本差异。"
            : (hunks.isEmpty ? (file.originalPath == nil ? "没有文本差异（可能只是文件模式变化）。" : "文件已改名，内容没有变化。") : nil)
        return FileDiff(file: change, area: area, rawPatch: raw, hunks: hunks, fingerprint: key,
                        isPartialSupported: false, notice: notice, versions: versions)
    }

    nonisolated func verifiedCommit(_ id: String, git: GitProcess) throws -> String {
        guard !id.isEmpty, id.allSatisfy(\.isHexDigit) else { throw FolmiError.unsupported("无效的提交编号。") }
        return try git.run(["rev-parse", "--verify", "--quiet", id + "^{commit}"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated func parentOrEmptyTree(_ object: String, git: GitProcess) throws -> String {
        let parents = try git.run(["rev-list", "--parents", "-n", "1", object]).text
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        if parents.count > 1 { return String(parents[1]) }
        return try Self.emptyTree(git)
    }

    private static func emptyTree(_ git: GitProcess) throws -> String {
        return try git.run(["hash-object", "-t", "tree", "--stdin"], input: Data()).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
