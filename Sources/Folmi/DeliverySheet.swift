import SwiftUI
import AppKit
import FolmiCore

/// 推送到远端: send what is already committed out — push a branch, open a Gerrit review, or run the team's own
/// release script. A push or review goes in one click (commit locked, target fetched, then pushed) and stops only when
/// the target branch moved on; a script is previewed first (预览命令 locks the commit), then run.
struct DeliverySheet: View {
    @Bindable var model: FolmiModel
    @Environment(\.dismiss) private var dismiss
    @State private var shownRange: DeliveryRange?
    @State private var preview: TransferPreview?
    @State private var previewProblem: String?
    @State private var formHeight: CGFloat = 440

    private var waitingForPreview: Bool {
        model.deliveryKind != .script && (model.deliveryRange == nil || shownRange != model.deliveryRange)
    }

    private var explanation: String {
        switch model.deliveryKind {
        case .push: return "更新目标分支。暂存区和工作区的改动不会随这次推送发出。"
        case .gerrit: return "在 Gerrit 上创建或更新评审，目标分支保持原样。"
        case .script: return "运行你指定的脚本（比如团队的发布脚本），参数原样传入，不经过 shell。"
        }
    }
    private var runTitle: String {
        switch model.deliveryKind {
        case .push: return model.githubDeliveryStatus?.pushTitle ?? "推送"
        case .gerrit: return "提交评审"
        case .script: return "运行脚本"
        }
    }
    /// The main button: after a plan stopped on a moved target it says what the next click does.
    private var buttonTitle: String {
        if model.deliveryPlan?.reviewReason != nil, model.deliveryPlan?.rebaseNeeded != true {
            return "确认" + runTitle
        }
        guard model.deliveryKind != .script, model.canDeliver, model.deliveryPlan?.rebaseNeeded == true else { return runTitle }
        return (model.deliveryRebaseFirst ? "变基并" : "直接") + runTitle
    }
    private var createPRTitle: String {
        guard model.canDeliver, model.deliveryPlan?.rebaseNeeded == true else { return "推送并创建 PR" }
        return model.deliveryRebaseFirst ? "变基、推送并创建 PR" : "直接推送并创建 PR"
    }
    private var placeholder: String {
        if model.deliveryKind == .script { return "点「预览命令」：锁定当前提交，并在这里列出命令。这一步什么都不会执行。" }
        let command = (try? model.makeDelivery())?.display ?? "填好远程和分支后，这里显示要执行的命令。"
        return command + "\n\n清单基于本地记录。点「\(runTitle)」时会取回目标分支，范围变化会停下来让你核对。"
    }

    var body: some View {
        let _ = PerfLog.body("DeliverySheet")
        Group {
            if let draft = model.visibleGitHubDraft, draft.created == nil,
               let binding = Binding($model.githubDraft) {
                VStack(alignment: .leading, spacing: 12) {
                    GitHubDraftView(draft: binding, busy: model.busy, canSubmit: model.canSubmitGitHubDraft) {
                        Task { await model.createGitHubPullRequest() }
                    }
                    GitHubDeliveryDetails(model: model, target: draft.target)
                    HStack {
                        Spacer()
                        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
                    }
                }
            } else {
                pushControls
            }
        }
        .padding(22)
        .frame(width: 650)
        // Another remote has other branches; switching to a review fills its default branch if none is set.
        .onChange(of: model.deliveryRemote) { _, _ in Task { await model.loadDeliveryTargets() } }
        .onChange(of: model.deliveryKind) { _, _ in Task { await model.loadDeliveryTargets() } }
        .task(id: model.deliveryRange) {
            let range = model.deliveryRange
            shownRange = nil; preview = nil; previewProblem = nil
            guard let range, let repository = model.repository else { return }
            do {
                // Typing a branch name should not walk the history for each prefix.
                if range.target == nil { try await Task.sleep(for: .milliseconds(150)) }
                let result = try await repository.outgoingPreview(head: range.head, target: range.target)
                guard !Task.isCancelled, model.deliveryRange == range else { return }
                preview = result
            } catch {
                guard !Task.isCancelled, model.deliveryRange == range else { return }
                previewProblem = error.localizedDescription
            }
            shownRange = range
        }
    }

    private var pushControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                pushForm.padding(.horizontal, 3)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { formHeight = $0 }
            }
            .frame(height: min(formHeight, 620, (NSScreen.main?.visibleFrame.height ?? 850) - 170))
            Divider()
            actions
        }
    }

    private var pushForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("推送到远端").themedFont(.title3.weight(.semibold), points: 15)
                    Text("把\(model.repositoryTitle)里已经提交的改动送出去。本地提交不会因为推送失败而丢失。")
                        .themedFont(.caption, points: 10).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                ThemedSegmented(options: DeliveryKind.allCases.map { ($0, $0.title) }, selection: $model.deliveryKind, fillsWidth: true)
                Text(explanation).themedFont(.caption, points: 10).foregroundStyle(.secondary)
            }
            .disabled(model.busy)

            if model.deliveryKind == .script {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("脚本的完整路径", text: $model.scriptPath).themedTextField()
                        Button("选择…", action: model.chooseScript)
                    }
                    Text("参数（每行一个）").themedFont(.caption, points: 10).foregroundStyle(.secondary)
                    TextEditor(text: $model.scriptArguments)
                        .themedFont(.system(size: 12, design: .monospaced), points: 12)
                        .frame(height: 68)
                        .padding(4)
                        .themedEditorFrame()
                }
                .disabled(model.busy)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("远程").themedFont(.caption, points: 10).foregroundStyle(.secondary)
                        Picker("远程", selection: $model.deliveryRemote) {
                            Text("选择远程").tag("")
                            ForEach(model.snapshot?.remotes ?? [], id: \.self) { remote in Text(remote).tag(remote) }
                        }
                        .labelsHidden().frame(width: 170)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.deliveryKind == .gerrit ? "评审的目标分支" : "推到哪个分支").themedFont(.caption, points: 10).foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            TextField("例如 main", text: $model.deliveryBranch).themedTextField()
                            // The remote's branches to pick from; typing a new name still pushes to a new branch.
                            Menu {
                                if model.deliveryRemoteBranches.isEmpty {
                                    Text(model.deliveryRemote.isEmpty ? "先选择远程" : "\(model.deliveryRemote) 上还没有取回过的分支")
                                }
                                ForEach(model.deliveryRemoteBranches, id: \.self) { branch in
                                    Button { model.deliveryBranch = branch } label: {
                                        if branch == model.deliveryBranch { Label(branch, systemImage: "checkmark") } else { Text(branch) }
                                    }
                                }
                            } label: { Image(systemName: "chevron.down") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .help("选择 \(model.deliveryRemote) 上已有的分支（来自最近一次取回）；也可以直接输入新分支名")
                                .accessibilityLabel("选择远端分支")
                        }
                    }
                }
                .disabled(model.busy)
                outgoing
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("将要执行的命令", systemImage: "terminal").themedFont(.caption.weight(.medium), points: 10)
                // Where it goes first, as fixed rows, then the exact command wrapped from its start: both are
                // readable without scrolling sideways, and nothing opens scrolled to the middle.
                if model.deliveryPlan == nil {
                    Text(placeholder)
                        .themedFont(.system(size: 12), points: 12).foregroundStyle(ThemeColor(token: .secondaryText))
                        .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
                } else {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
                        ForEach(model.deliverySummary, id: \.label) { row in
                            GridRow {
                                Text(row.label).themedFont(.caption, points: 10).foregroundStyle(.secondary)
                                Text(row.value).themedFont(.system(size: 12, design: .monospaced), points: 12)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    Text(model.deliveryCommandsText)
                        .themedFont(.system(size: 12, design: .monospaced), points: 12)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(8)
                    .themedBackground(ThemeColor(token: .card), .control)
                    if let plan = model.deliveryPlan, plan.rebaseNeeded, let base = plan.base {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("先变基到 \(base.name) 最新，再\(runTitle)（推荐）", isOn: $model.deliveryRebaseFirst)
                                .themedFont(.caption.weight(.medium), points: 10)
                            Text(model.deliveryRebaseFirst
                                 ? (plan.kind == .gerrit
                                    ? "远端已经往前走了，基于旧版本的评审在 Gerrit 上合并时会冲突。先把你的提交挪到最新之上再推，同一个 Change-Id 会成为同一个评审的新补丁集。有冲突会停在中途，解决后这里会重新打开。⌥⌘Z 可回到变基前。"
                                    : "远端已经往前走了，直接推会被拒绝。先把你的提交挪到最新之上再推；有冲突会停在中途，解决后这里会重新打开。⌥⌘Z 可回到变基前。")
                                 : "按原样推送锁定的提交。")
                                .themedFont(.caption, points: 10).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .disabled(model.busy)
                    }
                    Text("只执行这一份计划。评审、CI、合并与部署需分别确认。").themedFont(.caption, points: 10).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .themedBackground(ThemeColor(token: .hover), .control)

            if model.deliveryKind == .gerrit {
                Text("推送成功只表示 Git 已接收；评审、CI 和合并要在 Gerrit 上确认。").themedFont(.caption, points: 10).foregroundStyle(.secondary)
            }

            if let target = model.githubDeliveryTarget, !model.isDemo {
                GitHubDeliveryDetails(model: model, target: target)
            }

            if let entry = model.currentActivity.first {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(systemName: entry.isError ? "exclamationmark.circle" : "clock")
                        Text(entry.title).fontWeight(.medium)
                        Spacer()
                        Text(entry.date, style: .time).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        Text(entry.details.isEmpty ? "操作记录已保存。" : entry.details)
                            .themedFont(.system(size: 11, design: .monospaced), points: 11)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 100)
                }
                .themedFont(.caption, points: 10)
                .foregroundStyle(entry.isError ? ThemeColor(token: .modified) : ThemeColor(token: .secondaryText))
            }

            DisclosureGroup("常用配置（可选）") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Picker("配置", selection: Binding(get: { model.selectedProfileID }, set: { model.activateProfile($0) })) {
                            Text("不使用").tag(nil as UUID?)
                            ForEach(model.profiles) { profile in Text(profile.name).tag(Optional(profile.id)) }
                        }.labelsHidden().frame(width: 200)
                        TextField("配置名称", text: $model.profileName).themedTextField()
                        Button("保存", action: model.saveDeliveryProfile)
                        Button("另存") { model.activateProfile(nil) }.help("保留上面的设置，另存为新配置")
                        Button(action: model.deleteDeliveryProfile) { Image(systemName: "trash") }.disabled(model.selectedProfileID == nil)
                    }
                    Text("把远程、分支或脚本存起来，下次直接选。只保存在本机的 Folmi 里，每个项目各自一份。")
                        .themedFont(.caption, points: 10).foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
            .themedFont(.caption, points: 10).disabled(model.busy)
        }
    }

    @ViewBuilder private var outgoing: some View {
        if let reason = model.deliveryPlan?.reviewReason {
            Label(reason, systemImage: "exclamationmark.circle")
                .themedFont(.subheadline, points: 12).foregroundStyle(ThemeColor(token: .modified))
        }
        if let range = model.deliveryRange {
            if range == shownRange, let preview {
                let gerrit = model.deliveryKind == .gerrit
                let destination = range.remote + "/" + range.branch
                if range.target == nil {
                    Text(gerrit ? "没有可对照的目标记录，送审前请确认分支存在。" : "没有可对照的目标记录。若远端确实没有此分支，推送将新建它。")
                        .themedFont(.caption, points: 11).foregroundStyle(ThemeColor(token: .modified))
                }
                let summary = range.target == nil ? "本地历史 \(preview.count) 个提交"
                    : (preview.count == 0 ? "没有新增提交" : "\(gerrit ? "待送审" : "待推送") \(preview.count) 个提交")
                TransferSummary(model: model, preview: preview, title: summary + " · " + destination, gerrit: gerrit)
                if gerrit { ReviewDeltaButton(model: model, range: range, preview: preview) }
            } else if range == shownRange, let previewProblem {
                Label("无法读取提交清单 · " + previewProblem, systemImage: "exclamationmark.circle")
                    .themedFont(.caption, points: 11).foregroundStyle(ThemeColor(token: .modified))
            } else {
                WaitingLabel(title: "读取提交清单…", waiting: true)
            }
        } else {
            Text("选择远程并填写有效的目标分支，查看这次会带上的提交。").foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        HStack {
            Spacer()
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
            if model.deliveryKind == .script {
                BusyButton("预览命令", busy: model.busy, action: model.preflightDelivery).disabled(model.busy)
                    .help("锁定当前提交并列出命令，不执行")
            }
            if let target = model.githubDeliveryTarget, let status = model.githubDeliveryStatus,
               model.visibleGitHubDraft == nil, status.pullRequest == nil {
                if status.canCreate(branch: target.branch) {
                    Button(createPRTitle, action: model.pushForGitHubPullRequest)
                        .disabled(model.busy || waitingForPreview || model.githubRequests[target] != nil)
                } else if case let .unavailable(reason, _) = status.access {
                    Button(createPRTitle, action: model.pushForGitHubPullRequest).disabled(true).help(reason)
                }
            }
            BusyButton(model.busy ? (model.deliveryKind == .script ? "正在运行…" : "正在推送…") : buttonTitle, busy: model.busy, action: model.deliver)
                .buttonStyle(.folmiProminent)
                .disabled(model.busy || waitingForPreview || (model.deliveryKind == .script && !model.canDeliver))
                .help(model.deliveryKind != .script ? "锁定当前提交，取回远端后推送" : model.canDeliver ? "执行上面列出的命令" : "先点「预览命令」")
        }
    }
}

struct ActivitySheet: View {
    @Bindable var model: FolmiModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let _ = PerfLog.body("ActivitySheet")
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("操作记录").themedFont(.title3.weight(.semibold), points: 15)
                Spacer()
                if model.busy { WaitingIndicator().controlSize(.small) }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("本次会话的命令、结果和错误输出。")
                .themedFont(.caption, points: 10)
                .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if model.activity.isEmpty {
                        Text("还没有操作记录。")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 150)
                    }
                    ForEach(model.currentActivity) { entry in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Image(systemName: entry.isError ? "exclamationmark.circle" : "checkmark.circle")
                                    .foregroundStyle(entry.isError ? ThemeColor(token: .modified) : ThemeColor(token: .secondaryText))
                                Text(entry.title).themedFont(.body.weight(.medium), points: 13)
                                Spacer()
                                Text(entry.date, style: .time)
                                    .themedFont(.caption, points: 10)
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.details)
                                .themedFont(.system(size: 11, design: .monospaced), points: 11)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(12)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 760, height: 560)
    }
}
