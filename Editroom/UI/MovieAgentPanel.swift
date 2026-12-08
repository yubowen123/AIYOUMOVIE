import SwiftUI
import WebKit

struct MovieAgentPanel: View {
    @ObservedObject var model: EditorModel
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese
    let keyboardTest: Bool
    let isExpanded: Bool
    let toggleExpand: () -> Void
    let close: () -> Void

    private var expansionLabel: String {
        isExpanded ? MovieLanguage.text("恢复聊天宽度", "Restore Chat Width")
            : MovieLanguage.text("扩大聊天区域", "Expand Chat")
    }

    var body: some View {
        VStack(spacing: 0) {
            if keyboardTest {
                MoviePlanProgressView(agent: model.movieAgent)
                MovieAgentDrawer(agent: model.movieAgent, close: close)
            } else {
                HStack(spacing: 10) {
                    Text(MovieLanguage.text("AI 剪辑助理", "Editing Assistant")).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button(action: toggleExpand) {
                        Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.plain)
                    .help(expansionLabel)
                    .accessibilityLabel(expansionLabel)
                    Button(action: close) { Image(systemName: "sidebar.right") }
                        .buttonStyle(.plain)
                        .help(MovieLanguage.text("收起 Agent", "Hide Agent"))
                        .accessibilityLabel(MovieLanguage.text("收起 Agent", "Hide Agent"))
                }
                .padding(10)
                Divider()
                MovieWorkbenchPane(workbench: model.movieAgent.workbench(for: model))
            }
        }
        .foregroundStyle(Theme.text)
        .background(Theme.panel)
        .background(MagicAnchor(key: "agentDrawer"))
    }
}

private struct MoviePlanProgressView: View {
    @ObservedObject var agent: MovieAgent
    var requiredScope: String? = nil
    @State private var expanded = false
    @State private var resumeNotice: String?

    var body: some View {
        if let plan = agent.planProgress(for: requiredScope) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: plan.phase == .executing ? "cursorarrow.motionlines" : "list.bullet.clipboard")
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title(plan)).font(.system(size: 11, weight: .semibold))
                        Text(plan.goal).font(.system(size: 10)).foregroundStyle(Theme.textDim).lineLimit(2)
                    }
                    Spacer()
                    if plan.phase == .awaiting {
                        Button(MovieLanguage.text("取消", "Cancel")) { agent.cancelEditingPlan(plan) }
                            .buttonStyle(.borderless)
                        Button(MovieLanguage.text("执行", "Execute")) { agent.approveEditingPlan(plan) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("movieExecutePlan")
                    } else if plan.phase == .interrupted {
                        Button(MovieLanguage.text("放弃草案", "Discard Draft")) { agent.cancelEditingPlan(plan) }
                            .buttonStyle(.borderless)
                        Button(MovieLanguage.text("复制续排指令", "Copy Resume Prompt")) { resumeNotice = agent.copyPlanResume(plan) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("movieResumePlan")
                    } else if plan.phase == .executing || plan.phase == .planning {
                        Button(plan.phase == .executing ? MovieLanguage.text("停止执行", "Stop Editing") : MovieLanguage.text("取消规划", "Cancel Planning")) { agent.cancelEditingPlan(plan) }
                            .buttonStyle(.borderless)
                    }
                }
                if plan.phase == .interrupted, let message = plan.message {
                    Text(message).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
                if plan.phase == .interrupted, let resumeNotice {
                    Text(resumeNotice).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
                if (plan.phase == .awaiting || plan.phase == .interrupted) && !plan.steps.isEmpty {
                    DisclosureGroup(MovieLanguage.text("查看计划步骤", "View Plan Steps"), isExpanded: $expanded) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(plan.steps.enumerated()), id: \.offset) { index, step in
                                    Text("\(index + 1). \(step)").font(.system(size: 11))
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 135)
                    }.font(.system(size: 11))
                } else if plan.phase != .interrupted, let message = plan.message {
                    Text(message).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
            }
            .padding(10)
            .background(Theme.field)
            .onChange(of: plan.id) { _, _ in
                resumeNotice = nil
                expanded = false
            }
            .onChange(of: plan.phase) { _, _ in resumeNotice = nil }
        }
    }

    private func title(_ plan: MovieAgent.PlanProgress) -> String {
        switch plan.phase {
        case .planning: MovieLanguage.text("正在规划 · 已排 \(plan.steps.count) 步", "Planning · \(plan.steps.count) steps")
        case .interrupted: MovieLanguage.text("规划中断 · 已保留 \(plan.steps.count) 步", "Planning interrupted · \(plan.steps.count) saved steps")
        case .awaiting: MovieLanguage.text("计划已就绪 · \(plan.steps.count) 步待确认", "Plan ready · \(plan.steps.count) steps to approve")
        case .executing: MovieLanguage.text("正在执行 · \(plan.steps.count) 步", "Editing · \(plan.steps.count) steps")
        case .finished: MovieLanguage.text("计划已完成", "Edit complete")
        case .failed: MovieLanguage.text("计划已停止", "Edit stopped")
        }
    }
}

private struct MovieWorkbenchPane: View {
    @ObservedObject var workbench: MovieWorkbench
    @ObservedObject private var runtime = MovieAgentRuntime.shared
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese

    var body: some View {
        VStack(spacing: 0) {
            if runtime.state == .ready {
                ZStack {
                    WebWorkbenchView(workbench: workbench)
                        .id(workbench.provider)
                        .opacity(workbench.state == .ready ? 1 : 0)
                        .accessibilityHidden(workbench.state != .ready)
                    switch workbench.state {
                    case .idle, .starting:
                        ProgressView(MovieLanguage.text("正在打开 DSH 工作台…", "Opening DSH Workbench…"))
                            .controlSize(.small)
                    case .failed(let error):
                        VStack(spacing: 12) {
                            Text(error).font(.system(size: 12)).multilineTextAlignment(.center)
                            Button(MovieLanguage.text("重试连接", "Retry Connection"), action: workbench.show)
                            if workbench.provider == .deepSeek, runtime.hasInstalledComponent {
                                Button(MovieLanguage.text("修复 DSH 组件", "Repair DSH Component"), action: repair)
                                    .accessibilityIdentifier("movieRepairDSH")
                            }
                        }.padding()
                    case .ready: EmptyView()
                    }
                }
            } else {
                installPane
            }
        }
        .background(Theme.panel)
        .onAppear {
            workbench.setLanguage(movieLanguage)
            runtime.refresh()
            workbench.show()
        }
        .onChange(of: movieLanguage) { _, language in workbench.setLanguage(language) }
        .onChange(of: runtime.state) { _, state in
            if state == .ready { workbench.show() }
        }
    }

    private var installPane: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.circle").font(.system(size: 25, weight: .light))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(MovieLanguage.text("安装 DSH 工作台", "Install DSH Workbench"))
                .font(.system(size: 16, weight: .semibold))
            Text(MovieLanguage.text("首次使用 Agent 时下载，安装期间可继续剪辑。", "Download once to use the Agent. You can continue editing during setup."))
                .foregroundStyle(Theme.textDim).font(.system(size: 12))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            switch runtime.state {
            case .missing, .failed:
                if case .failed(let error) = runtime.state {
                    Text(error).foregroundStyle(.orange).font(.system(size: 12))
                        .multilineTextAlignment(.center)
                }
                Button(installLabel, systemImage: "arrow.down") {
                    if runtime.hasInstalledComponent { repair() }
                    else { runtime.install() }
                }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("movieInstallDSH")
            case .downloading:
                ProgressView(MovieLanguage.text("正在下载 Node.js…", "Downloading Node.js…")).controlSize(.small)
            case .installing:
                ProgressView(MovieLanguage.text("正在安装 DSH 及其依赖…", "Installing DSH and its dependencies…")).controlSize(.small)
            case .ready: EmptyView()
            }
            if runtime.isInstalling {
                Button(MovieLanguage.text("取消安装", "Cancel Setup"), action: runtime.cancelInstallation)
                    .accessibilityIdentifier("movieCancelDSHSetup")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("movieDSHSetup")
    }

    private var installLabel: String {
        if runtime.hasInstalledComponent { return MovieLanguage.text("修复 DSH 组件", "Repair DSH Component") }
        if case .failed = runtime.state { return MovieLanguage.text("重试下载", "Retry Download") }
        return MovieLanguage.text("下载并安装 DSH", "Download and Install DSH")
    }

    private func repair() {
        workbench.stop(preservingPlans: true)
        runtime.install(repair: true)
    }
}

private struct WebWorkbenchView: NSViewRepresentable {
    let workbench: MovieWorkbench

    func makeNSView(context: Context) -> WKWebView { workbench.view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
