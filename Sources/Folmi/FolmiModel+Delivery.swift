import AppKit
import Foundation
import FolmiCore
import SwiftUI

/// 交付: pushing or running a delivery script, with saved profiles and a preflight check.
extension FolmiModel {
    var deliveryRange: DeliveryRange? {
        let branch = deliveryBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard deliveryKind != .script, let state = snapshot, let head = state.head,
              state.remotes.contains(deliveryRemote), Self.isValidDeliveryBranch(branch) else { return nil }
        let target: String?
        if let plan = deliveryPlan {
            target = plan.base?.commit
        } else {
            target = state.remoteBranches?.first { $0.remote == deliveryRemote && $0.name == branch }?.object
        }
        return DeliveryRange(root: state.root, remote: deliveryRemote, branch: branch, head: head, target: target)
    }

    func prepareDelivery() {
        guard !busy, snapshot != nil else { return }
        deliveryPlan = nil; showDelivery = true
        Task {
            await loadDeliveryTargets()
            guard showDelivery else { return }
            await refreshGitHubForDelivery()
        }
    }

    /// The current branch's upstream split into remote and branch ("origin/feature/x" → origin, feature/x), when that
    /// remote is one of the project's.
    var upstreamTarget: (remote: String, branch: String)? {
        guard let snapshot, let upstream = snapshot.upstream else { return nil }
        // Longest remote name first: a remote may itself contain a slash.
        guard let remote = snapshot.remotes.sorted(by: { $0.count > $1.count }).first(where: { upstream.hasPrefix($0 + "/") }) else { return nil }
        return (remote, String(upstream.dropFirst(remote.count + 1)))
    }

    /// Fills what the push sheet starts with, without overwriting what the user picked or typed: the remote of the
    /// branch's upstream (else origin), and the branch it tracks there; with no upstream, a push goes to a branch of
    /// the same name and a review to the remote's default branch. Then lists the remote's branches for the menu.
    func loadDeliveryTargets() async {
        guard let snapshot, let root = repositoryURL else { return }
        if deliveryRemote.isEmpty || !snapshot.remotes.contains(deliveryRemote) {
            deliveryRemote = upstreamTarget?.remote ?? (snapshot.remotes.contains("origin") ? "origin" : snapshot.remotes.first ?? "")
        }
        let remote = deliveryRemote
        guard !remote.isEmpty, !remote.hasPrefix("-") else { deliveryRemoteBranches = []; return }
        let listed = (try? await CommandRunner.git(["for-each-ref", "--format=%(refname:lstrip=3)", "refs/remotes/\(remote)/"], at: root, environment: commandEnvironment)) ?? ""
        let branches = listed.components(separatedBy: "\n").filter { !$0.isEmpty && $0 != "HEAD" }.sorted()
        let head = (try? await CommandRunner.git(["symbolic-ref", "--quiet", "--short", "refs/remotes/\(remote)/HEAD"], at: root, environment: commandEnvironment))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard repositoryURL == root, deliveryRemote == remote else { return }
        deliveryRemoteBranches = branches
        guard deliveryBranch.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if let upstream = upstreamTarget, upstream.remote == remote {
            deliveryBranch = upstream.branch
        } else if deliveryKind == .push, !snapshot.branch.isEmpty, snapshot.branch != "(detached)", snapshot.branch != "HEAD" {
            deliveryBranch = snapshot.branch
        } else if let head, head.hasPrefix(remote + "/") {
            deliveryBranch = String(head.dropFirst(remote.count + 1))
        } else if let main = ["main", "master"].first(where: branches.contains) {
            deliveryBranch = main
        }
    }

    /// The push sheet starts where the last push from this project went: a branch or a Gerrit review. Never pushed
    /// from here: a review when the repository has Gerrit's commit-msg hook (it adds the Change-Id), else a branch.
    nonisolated static func startingDeliveryKind(_ settings: ProjectPreferences, root: URL) -> DeliveryKind {
        if let kind = settings.lastDeliveryKind, kind != .script { return kind }
        return usesGerrit(root: root) ? .gerrit : .push
    }

    nonisolated static func usesGerrit(root: URL) -> Bool {
        guard let gitDir = AIEventStore.locate(from: root)?.gitDir else { return false }
        var folders = [gitDir]
        // A linked worktree keeps its hooks in the main repository's .git.
        if let common = try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8) {
            let path = common.trimmingCharacters(in: .whitespacesAndNewlines)
            folders.append(path.hasPrefix("/") ? URL(fileURLWithPath: path) : gitDir.appendingPathComponent(path).standardized)
        }
        return folders.contains { folder in
            (try? String(contentsOf: folder.appendingPathComponent("hooks/commit-msg"), encoding: .utf8))?.contains("Change-Id") == true
        }
    }

    func chooseScript() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.title = "选择可执行的交付脚本"; panel.canChooseFiles = true; panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { scriptPath = url.path }
    }

    func activateProfile(_ id: UUID?) {
        guard !busy else { return }
        if let profile = profiles.first(where: { $0.id == id }) { applyProfile(profile) }
        else { selectedProfileID = nil; profileName = ""; deliveryPlan = nil }
        scheduleSave()
    }

    func applyProfile(_ profile: DeliveryProfile) {
        selectedProfileID = profile.id; profileName = profile.name; deliveryKind = profile.kind
        deliveryRemote = profile.remote; deliveryBranch = profile.branch; scriptPath = profile.scriptPath; scriptArguments = profile.scriptArguments
    }

    func saveDeliveryProfile() {
        guard !busy, let index = projects.firstIndex(where: { $0.rootPath == repositoryURL?.path }) else { return }
        let name = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { report(FolmiFailure(message: "填写交付配置名称。"), title: "未保存配置"); return }
        let profile = DeliveryProfile(id: selectedProfileID ?? UUID(), name: name, kind: deliveryKind, remote: deliveryRemote, branch: deliveryBranch, scriptPath: scriptPath, scriptArguments: scriptArguments)
        if let old = projects[index].deliveryProfiles.firstIndex(where: { $0.id == profile.id }) { projects[index].deliveryProfiles[old] = profile }
        else { projects[index].deliveryProfiles.append(profile) }
        selectedProfileID = profile.id
        do { try savePreferencesNow(); record("交付配置已保存", "\(name)\n\(store.url.path)") } catch { report(error, title: "保存交付配置失败") }
    }

    func deleteDeliveryProfile() {
        guard !busy, let id = selectedProfileID, let index = projects.firstIndex(where: { $0.rootPath == repositoryURL?.path }) else { return }
        projects[index].deliveryProfiles.removeAll { $0.id == id }; selectedProfileID = nil; profileName = ""; deliveryPlan = nil
        do { try savePreferencesNow() } catch { report(error, title: "保存配置失败") }
    }

    func makeDelivery(head: String = "HEAD", endpoint: String? = nil) throws -> DeliveryCommand {
        guard let state = snapshot else { throw FolmiFailure(message: "先打开项目。") }
        guard state.head != nil else { throw FolmiFailure(message: "项目还没有提交。") }
        if deliveryKind == .script {
            let path = scriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { throw FolmiFailure(message: "选择一个有执行权限的脚本，使用绝对路径。") }
            return DeliveryCommand(executable: URL(fileURLWithPath: path), arguments: scriptArguments.components(separatedBy: .newlines).filter { !$0.isEmpty })
        }
        guard state.remotes.contains(deliveryRemote), !deliveryRemote.hasPrefix("-"), !deliveryRemote.isEmpty else { throw FolmiFailure(message: "请选择项目已有的远程。") }
        let branch = deliveryBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidDeliveryBranch(branch) else { throw FolmiFailure(message: "填写有效的目标分支名称，例如 main 或 feature/topic。") }
        let target = deliveryKind == .gerrit ? "refs/for/\(branch)" : "refs/heads/\(branch)"
        return DeliveryCommand(executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["push", "--", endpoint ?? deliveryRemote, "\(head):\(target)"])
    }

    nonisolated static func isValidDeliveryBranch(_ branch: String) -> Bool {
        !branch.isEmpty && !branch.hasPrefix("-") && !branch.hasPrefix("/") && !branch.hasSuffix("/") && !branch.hasSuffix(".")
            && !branch.contains("..") && !branch.contains("//") && !branch.contains("@{")
            && !branch.contains(where: { $0.isWhitespace || $0.isNewline || "~^:?*[\\".contains($0) })
            && !branch.components(separatedBy: "/").contains(where: { $0.hasPrefix(".") || $0.hasSuffix(".lock") })
    }

    func resolveEndpoint(root: URL, remote: String) async throws -> String {
        let result = try await CommandRunner.git(["remote", "get-url", "--push", "--all", remote], at: root, environment: commandEnvironment)
        let urls = result.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard urls.count == 1, let value = urls.first, !value.contains("\0") else { throw FolmiFailure(message: "当前远程有零个或多个推送地址。请选择单一地址的远程，或使用明确的交付脚本。") }
        if let components = URLComponents(string: value), components.password != nil { throw FolmiFailure(message: "推送地址包含内嵌密码。请使用系统凭据或 SSH；工作台不会显示或保存该密码。") }
        return value
    }

    /// 预览命令 (scripts, or to look before a push): locks the commit and lists the command, runs nothing.
    func preflightDelivery() { Task { await planDelivery() } }

    /// The main button. A script runs the plan previewed before it. A push or a Gerrit review needs no separate
    /// preview: it is planned (commit locked, target fetched) and pushed in one go, unless the target branch moved on:
    /// then it stops with the plan on screen and the rebase choice, and the next click goes ahead.
    func deliver() { deliver(createPullRequest: false) }

    func pushForGitHubPullRequest() { deliver(createPullRequest: true) }

    private func deliver(createPullRequest: Bool) {
        if createPullRequest {
            guard let target = githubDeliveryTarget, githubDeliveryStatus?.canCreate(branch: target.branch) == true,
                  githubRequests[target] == nil else { return }
        }
        if deliveryKind == .script || (canDeliver && (deliveryPlan?.rebaseNeeded == true || deliveryPlan?.reviewReason != nil)) {
            runDelivery(createPullRequest: createPullRequest)
            return
        }
        let shown = deliveryRange
        Task {
            guard shown == deliveryRange, let plan = await planDelivery(quiet: true),
                  !plan.rebaseNeeded, plan.reviewReason == nil else { return }
            runDelivery(createPullRequest: createPullRequest)
        }
    }

    @discardableResult
    func planDelivery(quiet: Bool = false) async -> DeliveryPlan? {
        guard !busy, let repository, let root = repositoryURL else { return nil }
        do { _ = try makeDelivery() } catch { report(error, title: "交付参数无效"); return nil }
        let signature = formSignature, kind = deliveryKind, remote = deliveryRemote, shown = deliveryRange
        busy = true; deliveryPlan = nil
        defer { busy = false }
        do {
            var endpoint: String?
            var base: (name: String, commit: String)?, baseProblem: String?, behind = 0, missingBranch = false
            var reviewReason: String?
            if kind != .script {
                let branch = deliveryBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await CommandRunner.git(["check-ref-format", "--branch", branch], at: root, environment: commandEnvironment)
                endpoint = try await resolveEndpoint(root: root, remote: remote)
                // Before reading the state: the fetch moves a remote-tracking ref, which is part of the fingerprint.
                (base, baseProblem, missingBranch) = await fetchTarget(root: root, remote: remote, branch: branch)
            }
            let current = try await repository.load()
            guard self.repository === repository else { return nil }
            guard let head = current.head else { throw FolmiFailure(message: "项目还没有提交。") }
            snapshot = current
            if kind != .script {
                if base == nil && !missingBranch {
                    reviewReason = "未能确认目标分支，已暂停。请核对远端状态，再决定是否继续推送。"
                } else if shown?.head != head || shown?.target != base?.commit {
                    reviewReason = "本地提交或目标分支已变化，已暂停。请核对更新后的清单。"
                }
                if let base {
                    behind = Int(try await CommandRunner.git(["rev-list", "--count", "\(head)..\(base.commit)"], at: root, environment: commandEnvironment)
                        .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                }
            }
            guard signature == formSignature, repositoryURL == root else { throw FolmiFailure(message: "交付参数已变化，请重新预检。") }
            let command = try makeDelivery(head: head, endpoint: endpoint)
            let executableFingerprint = kind == .script ? try ExecutableFingerprint.read(command.executable) : nil
            let plan = DeliveryPlan(root: root, head: head, fingerprint: current.fingerprint, formSignature: signature, kind: kind, endpoint: endpoint, command: command,
                                    executableFingerprint: executableFingerprint, base: base, baseProblem: baseProblem, behind: behind, reviewReason: reviewReason)
            deliveryPlan = plan
            if let reviewReason { record("推送已暂停", reviewReason) }
            else if !quiet || plan.rebaseNeeded { record("交付预检通过", "已锁定提交 \(head)；尚未执行命令。") }
            return plan
        } catch { report(error, title: "交付预检失败"); return nil }
    }

    /// Fetches just the target branch into its remote-tracking ref, so the plan knows what the remote has now. A branch
    /// the remote does not have yet is distinct from a failed check, which requires another click to proceed.
    func fetchTarget(root: URL, remote: String, branch: String) async -> (base: (name: String, commit: String)?, problem: String?, missingBranch: Bool) {
        let tracking = "refs/remotes/\(remote)/\(branch)"
        let environment = commandEnvironment
        do {
            _ = try await Task.detached(priority: .utility) {
                try GitRepository.fetch(root: root, environment: environment, timeout: 60, target: (remote, branch))
            }.value
        } catch {
            if case let FolmiError.git(_, message) = error, message.contains("couldn't find remote ref") {
                return (nil, "\(remote) 上还没有 \(branch) 分支", true)
            }
            return (nil, "没能从 \(remote) 取回 \(branch)，没有检查远端是否有新提交", false)
        }
        guard let commit = try? await CommandRunner.git(["rev-parse", "--verify", "\(tracking)^{commit}"], at: root, environment: environment) else {
            return (nil, "没能读到 \(remote)/\(branch)", false)
        }
        return (("\(remote)/\(branch)", commit.trimmingCharacters(in: .whitespacesAndNewlines)), nil, false)
    }

    /// The review links Gerrit prints after a push ("remote:   https://…/c/project/+/123 subject [NEW]").
    static func reviewLinks(_ output: String) -> [String] {
        output.components(separatedBy: .newlines).filter { $0.hasPrefix("remote:") }.compactMap { line in
            line.range(of: #"https?://\S+"#, options: .regularExpression).map { String(line[$0]) }
        }
    }

    func runDelivery(createPullRequest: Bool = false) {
        guard canDeliver, let plan = deliveryPlan, let repository else { return }
        let rebaseFirst = plan.rebaseNeeded && deliveryRebaseFirst
        let remote = deliveryRemote, targetBranch = deliveryBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let githubTarget = plan.kind == .push && !isDemo ? GitHubTarget(root: plan.root, remote: remote, branch: targetBranch) : nil
        let draftStatus = createPullRequest ? githubDeliveryStatus : nil
        if createPullRequest {
            guard let draftStatus, draftStatus.canCreate(branch: targetBranch), draftStatus.endpoint == plan.endpoint else {
                report(FolmiFailure(message: "推送地址或 PR 状态已变化。请刷新 PR 状态后重试。"), title: "无法创建 PR")
                return
            }
        }
        busy = true
        Task {
            var delivered = false
            var pushedHead = plan.head
            do {
                let current = try await repository.load()
                guard current.fingerprint == plan.fingerprint, current.head == plan.head, repositoryURL == plan.root, formSignature == plan.formSignature else { throw FolmiFailure(message: "项目、文件或提交在预检后发生变化。请重新预检，不能直接执行旧计划。") }
                if plan.kind != .script {
                    let endpoint = try await resolveEndpoint(root: plan.root, remote: remote)
                    guard endpoint == plan.endpoint else { throw FolmiFailure(message: "远程推送地址已变化，请重新预检。") }
                }
                if let expected = plan.executableFingerprint,
                   try ExecutableFingerprint.read(plan.command.executable) != expected {
                    throw FolmiFailure(message: "交付脚本在预检后发生变化，请重新检查脚本并预检。")
                }
                var command = plan.command, head = plan.head
                if rebaseFirst, let base = plan.base {
                    let branch = try await repository.currentBranchRef()
                    switch try await repository.rebase(onto: base.commit, expectedFingerprint: plan.fingerprint, expectedHead: plan.head) {
                    case let .done(before, after):
                        pushUndo("变基到 \(base.name)", .reset(restore: before, current: after, branch: branch))
                        record("变基到 \(base.name)", "\(before.prefix(7)) → \(after.prefix(7))，取进 \(plan.behind) 个远端提交。⌥⌘Z 可回到变基前。")
                        head = after
                        command = try makeDelivery(head: after, endpoint: plan.endpoint)
                    case let .conflict(operation, files):
                        // Finish the rebase in the change list; the sheet comes back once it is done.
                        pullStartHeads[plan.root.path] = PullStart(head: plan.head, branch: branch)
                        deliveryAfterRebase.insert(plan.root.path)
                        showDelivery = false
                        showSideTab(.changes)
                        errorMessage = Self.conflictHelp(operation, files: files) + "\n\n变基完成后会重新打开「推送到远端」。"
                        throw FolmiFailure(message: "变基到 \(base.name) 时有冲突，停在中途：\n" + files.joined(separator: "\n"))
                    }
                }
                let result = try await CommandRunner.run(command, at: plan.root, environment: commandEnvironment)
                let review = plan.kind == .gerrit ? Self.reviewLinks(result.combined) : []
                let title = result.exitCode != 0 ? "交付命令失败" : plan.kind == .gerrit ? "已提交 Gerrit 评审" : "交付命令完成"
                record(title, (review.isEmpty ? "" : review.joined(separator: "\n") + "\n\n")
                       + "\(command.display)\n\n锁定提交：\(head)\n退出码：\(result.exitCode)\n\(result.combined)", isError: result.exitCode != 0)
                if result.exitCode != 0 { errorMessage = "交付命令退出码 \(result.exitCode)。本地提交仍然保留，详情见操作记录。" }
                delivered = result.exitCode == 0
                pushedHead = head
                if delivered, plan.kind != .script, let index = projects.firstIndex(where: { $0.rootPath == plan.root.path }),
                   projects[index].lastDeliveryKind != plan.kind {
                    projects[index].lastDeliveryKind = plan.kind
                    scheduleSave()
                }
                if delivered, plan.kind == .gerrit {
                    await watchReview(commit: head, remote: remote, branch: targetBranch, root: plan.root, base: plan.base?.commit)
                }
                if delivered, plan.kind == .push {
                    // Pushing to the pinned URL bypasses Git's update of the named remote's tracking ref.
                    let (base, problem, _) = await fetchTarget(root: plan.root, remote: remote, branch: targetBranch)
                    if base == nil {
                        let message = "提交已推送，但未能更新本地的 \(remote)/\(targetBranch) 状态。取回远端后会更新。"
                        record("推送后取回失败", problem ?? message, isError: true)
                        errorMessage = message
                    }
                }
            } catch { if !deliveryAfterRebase.contains(plan.root.path) { report(error, title: "交付失败") } else { record("交付暂停", error.localizedDescription, isError: true) } }
            deliveryPlan = nil
            do { try await reload() } catch { report(error, title: "交付后刷新失败") }
            if delivered, let githubTarget, let draftStatus, let endpoint = plan.endpoint {
                await refreshGitHub(githubTarget, afterMutation: true)
                var status = draftStatus
                if let refreshed = githubStatuses[githubTarget], case .ready = refreshed.access, refreshed.defaultBranch != nil {
                    status = refreshed
                }
                await prepareGitHubDraft(target: githubTarget, endpoint: endpoint, head: pushedHead, from: status)
            } else if delivered {
                showDelivery = false
                if let githubTarget {
                    Task { await refreshGitHub(githubTarget, afterMutation: true) }
                }
            }
            busy = false
        }
    }
}
