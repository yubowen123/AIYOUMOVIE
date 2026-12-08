import AppKit
import SwiftUI

/// AIYOUMOVIE > Settings… (⌘,).
struct SettingsView: View {
    @ObservedObject var workspace: Workspace

    enum Tab: String, CaseIterable, Identifiable {
        case general = "General", shortcuts = "Shortcuts", agent = "Agent", updates = "Updates"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .shortcuts: "keyboard"
            case .agent: "sparkle.magnifyingglass"
            case .updates: "arrow.down.circle"
            }
        }
        var title: String {
            switch self {
            case .updates: MovieLanguage.text("更新", "Updates")
            default: MovieLanguage.localized(rawValue)
            }
        }
        var key: String { rawValue.lowercased() }
    }

    @AppStorage("settingsTab") private var tabKey = "general"
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese
    @State private var hovered: Tab?
    /// A new theme rebuilds these views, so every colour is read again.
    @ObservedObject private var themes = ThemeStore.shared
    /// General was called Appearance, and may still be the tab kept from then.
    private var tab: Tab {
        if tabKey == "magic" { return .agent }
        return Tab.allCases.first { $0.key == tabKey } ?? .general
    }

    var body: some View {
        VStack(spacing: 0) {
            // Our own tab row, like a Mac app's Settings toolbar: icon over name, a soft backing on the
            // chosen one (the native toolbar would draw it in the system accent colour).
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { tabButton($0) }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            Divider().overlay(Theme.stroke)

            // Each tab is a page: its title is the first thing in it and scrolls away with the rest.
            VStack(alignment: .leading, spacing: 0) {
                switch tab {
                case .general: GeneralSettings()
                case .shortcuts: ShortcutSettings()
                case .agent:
                    let model = workspace.active
                    MovieAgentSettings(model: model, workbench: model.movieAgent.workbench(for: model))
                case .updates: MovieSoftwareUpdateSettings()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .id(themes.look)
        .frame(width: 600, height: 640)
        .background(Theme.panel)
        .environment(\.locale, movieLanguage.locale)
        .navigationTitle(MovieLanguage.localized("Settings"))
        .preferredColorScheme(Theme.scheme)
    }

    private func tabButton(_ item: Tab) -> some View {
        let selected = tab == item
        return Button { tabKey = item.key } label: {
            VStack(spacing: 3) {
                Image(systemName: item.symbol).font(.system(size: 20)).frame(width: 28, height: 26)
                Text(item.title).font(.system(size: 13))
            }
            .foregroundStyle(selected ? Theme.text : Theme.textDim)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.ink.opacity(selected ? 0.1 : hovered == item ? 0.05 : 0),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? item : (hovered == item ? nil : hovered) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A settings page's name, at the top of what scrolls (the tab above already says where you are).
private struct PageTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(MovieLanguage.localized(text))
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(Theme.text)
            .padding(.top, 4)
            .padding(.bottom, 16)
    }
}

private struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(MovieLanguage.localized(text).uppercased()).font(Theme.label()).kerning(1.4).foregroundStyle(Theme.textFaint)
    }
}

// MARK: General

/// The themes, each shown as a small picture of the editor in its colours; how media and times are shown;
/// and whether projects save themselves.
private struct GeneralSettings: View {
    @ObservedObject var themes = ThemeStore.shared
    @ObservedObject private var activation = MovieActivation.shared
    @AppStorage(MediaLayout.key) private var mediaLayout = MediaLayout.thumbnails
    @AppStorage(EditorModel.autosaveKey) private var autosave = true
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 0) {
        PageTitle("General")
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection(MovieLanguage.text("账号", "Account")) {
                SettingsRow("AIYOU", detail: activation.account ?? MovieLanguage.text("已登录", "Signed in")) {
                    Button(MovieLanguage.text("退出登录", "Sign out"), role: .destructive) { activation.signOut() }
                        .accessibilityIdentifier("movieSettingsSignOut")
                }
            }
            SettingsSection("Language") {
                SettingsRow("Interface language") {
                    SegmentedChoice(options: MovieLanguage.allCases.map { ($0, $0.name) }, selection: $movieLanguage)
                }
            }
            SettingsSection("Theme") {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(AppTheme.allCases) { theme in
                        ThemeChoice(theme: theme, selected: themes.theme == theme) { themes.theme = theme }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 12)
                .padding(.bottom, 10)
            }
            SettingsSection("View") {
                SettingsRow("Media") {
                    SegmentedChoice(options: MediaLayout.allCases.map { ($0, $0.name) }, selection: $mediaLayout)
                }
                Divider().overlay(Theme.stroke)
                SettingsRow("Show time as") {
                    SegmentedChoice(options: [(TimeStyle.timecode, "00:00:05:15"), (TimeStyle.simple, "0:05.50")],
                                    selection: $themes.timeStyle, mono: true)
                }
            }
            SettingsSection("Saving") {
                SettingsRow("Auto-save", detail: autosave
                    ? MovieLanguage.text("编辑后会自动保存已有工程。", "Save existing projects shortly after editing.")
                    : MovieLanguage.text("按 ⌘S 保存工程。", "Press ⌘S to save changes.")) {
                    Toggle("", isOn: $autosave)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                        .tint(Theme.accent)
                }
            }
            SettingsSection("Transcription") {
                SpeechLanguageRow()
            }
        }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        }
    }
}

private struct MovieAgentSettings: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var workbench: MovieWorkbench
    @ObservedObject private var runtime = MovieAgentRuntime.shared
    @ObservedObject private var mcpServer = MCPServer.shared
    @State private var newKey = ""
    @State private var keyStatus = KeyStatus.missing
    @State private var keyFeedback: KeyFeedback?
    @State private var pendingWorkbenchReload = false

    private enum KeyStatus { case missing, saved, unavailable }

    private enum KeyFeedback {
        case saved, removed, saveFailed, removeFailed, finishTurn, applied, reopen

        var text: String {
            switch self {
            case .saved: MovieLanguage.text("DeepSeek API Key 已保存。", "DeepSeek API key saved.")
            case .removed: MovieLanguage.text("已移除此设备保存的 DeepSeek API Key。", "This device’s saved DeepSeek API key was removed.")
            case .saveFailed: MovieLanguage.text("无法保存 DeepSeek API Key。请检查 macOS 钥匙串后重试。", "The DeepSeek API key could not be saved. Check macOS Keychain and try again.")
            case .removeFailed: MovieLanguage.text("无法移除 DeepSeek API Key。请检查 macOS 钥匙串后重试。", "The DeepSeek API key could not be removed. Check macOS Keychain and try again.")
            case .finishTurn: MovieLanguage.text("等当前操作结束后，再重启 DSH。", "Restart DSH when the current task finishes.")
            case .applied: MovieLanguage.text("正在重新连接 DSH。", "Reconnecting DSH.")
            case .reopen: MovieLanguage.text("下次打开 DeepSeek 工作台时生效。", "The change takes effect when you next open the DeepSeek workbench.")
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle("Agent")
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSection(MovieLanguage.text("工作台", "Workbench")) {
                        SettingsRow(MovieLanguage.text("当前剪辑工程", "Current Editing Project"), detail: model.title) {
                            Text(connectionStatus).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                                .accessibilityIdentifier("movieSettingsAgentConnection")
                        }
                        Divider().overlay(Theme.stroke)
                        workbenchSetup
                    }
                    SettingsSection(MovieLanguage.text("模型", "Models")) {
                        SettingsRow(MovieLanguage.text("DSH 模型与登录", "DSH Models and Sign-in"),
                                    detail: MovieLanguage.text("登录 DeepSeek 或配置其他模型提供商。",
                                                               "Sign in to DeepSeek or configure another model provider.")) {
                            Button(MovieLanguage.text("配置模型", "Configure Models"), action: openModels)
                                .disabled(runtime.state != .ready)
                                .accessibilityIdentifier("movieSettingsConfigureModels")
                        }
                        Divider().overlay(Theme.stroke)
                        credentials
                    }
                    SettingsSection("Skills") {
                        projectSkills
                        Divider().overlay(Theme.stroke)
                        cloudSkills
                    }
                    SettingsSection("MCP") {
                        SettingsRow(MovieLanguage.text("本机 MCP 工具连接", "Local MCP Tool Connection"),
                                    detail: MovieLanguage.text("允许本机 MCP 客户端调用剪辑工具。",
                                                               "Allow local MCP clients to call editing tools.")) {
                            Toggle(MovieLanguage.text("本机 MCP 工具连接", "Local MCP Tool Connection"),
                                   isOn: $mcpServer.enabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .onAppear {
            runtime.refresh()
            refreshKeyStatus()
        }
        .onDisappear { newKey = "" }
    }

    private var keySummary: String {
        if MovieAgentCredentials.usesEnvironmentKey {
            return MovieLanguage.text("当前使用 DEEPSEEK_API_KEY 环境变量。", "This session uses the DEEPSEEK_API_KEY environment variable.")
        }
        if workbench.credentialUnavailable && !pendingWorkbenchReload {
            return MovieLanguage.text("无法读取本机保存的 DeepSeek API Key，可在下方重新填写。",
                                      "The saved DeepSeek API key could not be read. You can enter it again below.")
        }
        switch keyStatus {
        case .missing: return MovieLanguage.text("此设备尚未配置。", "No key is saved on this device.")
        case .saved: return MovieLanguage.text("已保存在 macOS 钥匙串。", "Saved in macOS Keychain.")
        case .unavailable: return MovieLanguage.text("无法读取旧凭证，请重新填写 DeepSeek API Key。", "The saved credential could not be read. Enter your DeepSeek API key again.")
        }
    }

    private var connectionStatus: String {
        switch workbench.state {
        case .idle: MovieLanguage.text("未打开", "Closed")
        case .starting: MovieLanguage.text("正在连接剪辑工具…", "Connecting Editing Tools…")
        case .ready: MovieLanguage.text("已连接剪辑工具", "Editing Tools Connected")
        case .failed: MovieLanguage.text("连接失败", "Connection Failed")
        }
    }

    private var workbenchSetup: some View {
        SettingsRow("DSH", detail: runtimeStatus) {
            if runtime.isInstalling {
                ProgressView().controlSize(.small)
                Button(MovieLanguage.text("取消", "Cancel"), action: runtime.cancelInstallation)
                    .accessibilityIdentifier("movieSettingsCancelDSH")
            } else if runtime.state != .ready {
                Button(runtime.hasInstalledComponent ? MovieLanguage.text("修复 DSH", "Repair DSH")
                    : MovieLanguage.text("下载并安装", "Download and Install")) {
                    runtime.install(repair: runtime.hasInstalledComponent)
                }
                .accessibilityIdentifier("movieSettingsInstallDSH")
            }
        }
    }

    private var runtimeStatus: String {
        switch runtime.state {
        case .missing: MovieLanguage.text("首次使用时安装工作台及其依赖。", "Install the workbench and its dependencies before first use.")
        case .downloading: MovieLanguage.text("正在下载工作台运行环境…", "Downloading the workbench runtime…")
        case .installing: MovieLanguage.text("正在安装 DSH 及其依赖…", "Installing DSH and its dependencies…")
        case .ready: MovieLanguage.text("已安装", "Installed")
        case .failed(let detail): detail
        }
    }

    @ViewBuilder private var projectSkills: some View {
        SettingsRow(MovieLanguage.text("本机 Skills", "Local Skills"),
                    detail: MovieLanguage.text("导入包含 SKILL.md 的文件夹，供当前工程使用。",
                                               "Import a folder with SKILL.md for the current project.")) {
            if workbench.canRefreshSkills {
                Button(MovieLanguage.text("刷新 Skills", "Refresh Skills"), action: workbench.refreshSkills)
                    .disabled(workbench.state != .ready)
                    .accessibilityIdentifier("movieSettingsRefreshProjectSkills")
            }
            Button(MovieLanguage.text("导入本机 Skill", "Import Local Skill"), action: workbench.importSkill)
                .accessibilityIdentifier("movieSettingsImportLocalSkill")
        }
        if let notice = workbench.skillNotice { settingsFeedback(notice) }
    }

    private func openModels() {
        guard MovieActivation.shared.permits(.agent), Workspace.shared.active === model else { return }
        NotificationCenter.default.post(name: .movieConfigureAgentModels, object: model)
        workbench.openModelSettings()
        if let editorWindow = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            editorWindow.makeKeyAndOrderFront(nil)
        }
    }

    @ViewBuilder private var credentials: some View {
        SettingsRow(MovieLanguage.text("DeepSeek API Key 状态", "DeepSeek API Key Status"), detail: keySummary) {
            if keyStatus != .missing {
                Button(MovieLanguage.text("移除已保存 Key", "Remove Saved Key"), role: .destructive, action: removeKey)
                    .accessibilityIdentifier("movieSettingsDeepSeekRemove")
            }
        }
        Divider().overlay(Theme.stroke)
        HStack(spacing: 10) {
            SecureField(MovieLanguage.text("输入 DeepSeek API Key", "Enter a DeepSeek API key"), text: $newKey)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("movieSettingsDeepSeekKey")
                .onSubmit(saveKey)
            Button(MovieLanguage.text("保存 Key", "Save Key"), action: saveKey)
                .disabled(newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("movieSettingsDeepSeekSave")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        if pendingWorkbenchReload {
            Divider().overlay(Theme.stroke)
            SettingsRow(MovieLanguage.text("应用 DeepSeek API Key 更改", "Apply DeepSeek API Key Changes"),
                        detail: MovieLanguage.text("新打开的 DeepSeek 工作台会读取当前设置。",
                                                   "New DeepSeek workbenches use the current setting.")) {
                Button(MovieLanguage.text("重启当前 DSH", "Restart current DSH"), action: reconnectWorkbench)
                    .accessibilityIdentifier("movieSettingsDeepSeekReconnect")
            }
        }
        if let keyFeedback { settingsFeedback(keyFeedback.text) }
    }

    @ViewBuilder private var cloudSkills: some View {
        SettingsRow(MovieLanguage.text("云端 Skills", "Cloud Skills"),
                    detail: MovieLanguage.text("下载或更新 AIYOUMOVIE 的官方剪辑技能。",
                                               "Download or update AIYOUMOVIE’s official editing skills.")) {
            if runtime.isUpdatingCloudSkills {
                ProgressView().controlSize(.small)
                if case .updating = runtime.cloudSkillsState {
                    Button(MovieLanguage.text("取消", "Cancel"), action: runtime.cancelCloudSkillsUpdate)
                        .accessibilityIdentifier("movieSettingsCancelCloudSkills")
                }
            } else {
                Button(MovieLanguage.text("更新 Skills", "Update Skills"), action: runtime.startCloudSkillsUpdate)
                    .disabled(runtime.state != .ready)
                    .accessibilityIdentifier("movieSettingsCloudSkillsUpdate")
            }
        }
        switch runtime.cloudSkillsState {
        case .idle, .updating: EmptyView()
        case .cancelling: settingsFeedback(MovieLanguage.text("正在取消 Skills 更新…", "Cancelling the Skills update…"))
        case .cancelled: settingsFeedback(MovieLanguage.text("已取消 Skills 更新。", "The Skills update was cancelled."))
        case .finished(let result):
            settingsFeedback(MovieLanguage.text(
                "已更新 \(result.installed) 项，已有 \(result.present) 项，\(result.unavailable) 项暂不可用。",
                "Updated \(result.installed), already installed \(result.present), unavailable \(result.unavailable)."
            ))
        case .failed:
            settingsFeedback(MovieLanguage.text("Skills 更新失败，请检查网络和 Agent 组件后重试。",
                                                "Skills could not be updated. Check your connection and Agent runtime, then try again."))
        }
    }

    private func refreshKeyStatus() {
        do { keyStatus = try MovieAgentCredentials.hasSavedKey() ? .saved : .missing }
        catch { keyStatus = .unavailable }
    }

    private func saveKey() {
        guard MovieActivation.shared.permits(.agent), !newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try MovieAgentCredentials.save(newKey)
            newKey = ""
            keyStatus = .saved
            keyFeedback = .saved
            pendingWorkbenchReload = !MovieAgentCredentials.usesEnvironmentKey
        } catch { keyFeedback = .saveFailed }
    }

    private func removeKey() {
        guard MovieActivation.shared.permits(.agent) else { return }
        do {
            try MovieAgentCredentials.removeSavedKey()
            newKey = ""
            keyStatus = .missing
            keyFeedback = .removed
            pendingWorkbenchReload = !MovieAgentCredentials.usesEnvironmentKey
        } catch { keyFeedback = .removeFailed }
    }

    private func reconnectWorkbench() {
        guard MovieActivation.shared.permits(.agent) else { return }
        guard Workspace.shared.active === model else { return }
        let agent = model.movieAgent
        guard workbench.provider == .deepSeek, workbench.state == .ready else {
            pendingWorkbenchReload = false
            keyFeedback = .reopen
            return
        }
        let editing = agent.planCards.contains { $0.phase == .planning || $0.phase == .executing }
        guard !editing, !agent.busy, !agent.runningTool, !model.movieExecutionActive, !MagicShow.isRunning else {
            keyFeedback = .finishTurn
            return
        }
        // Hosted turns may be waiting for an upstream model, so a restart is always an explicit action.
        workbench.stop(preservingPlans: true)
        workbench.show()
        pendingWorkbenchReload = false
        keyFeedback = .applied
    }

}

private struct MovieSoftwareUpdateSettings: View {
    @ObservedObject private var updates = MovieAppUpdates.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle(MovieLanguage.text("软件更新", "Software update"))
                SettingsSection(MovieLanguage.text("AIYOUMOVIE 版本", "AIYOUMOVIE version")) {
                    SettingsRow(MovieLanguage.text("当前版本", "Installed version"), detail: updates.currentVersion) {
                        if updates.busy { ProgressView().controlSize(.small) }
                        Button(MovieLanguage.text("检查更新", "Check for updates"), action: updates.check)
                            .disabled(updates.busy)
                            .accessibilityIdentifier("movieSettingsCheckUpdate")
                    }
                    if let update = updates.available {
                        Divider().overlay(Theme.stroke)
                        SettingsRow(MovieLanguage.text("版本 \(update.version) 可用", "Version \(update.version) is available"),
                                    detail: ByteCountFormatter.string(fromByteCount: update.size, countStyle: .file)) {
                            Button(MovieLanguage.text("下载并打开安装包", "Download and open installer"), action: updates.downloadAndOpen)
                                .buttonStyle(.borderedProminent)
                                .tint(Theme.accent)
                                .accessibilityIdentifier("movieSettingsDownloadUpdate")
                        }
                    }
                    if case .downloading = updates.status {
                        Divider().overlay(Theme.stroke)
                        SettingsRow(MovieLanguage.text("下载更新", "Downloading Update")) {
                            Button(MovieLanguage.text("取消下载", "Cancel Download"), action: updates.cancelDownload)
                                .accessibilityIdentifier("movieSettingsCancelUpdate")
                        }
                    }
                    if let status { settingsFeedback(status) }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
    }

    private var status: String? {
        switch updates.status {
        case .idle, .available: nil
        case .checking: MovieLanguage.text("正在检查更新…", "Checking for updates…")
        case .current: MovieLanguage.text("当前已是最新版本。", "You have the latest version.")
        case .downloading(let release):
            MovieLanguage.text("正在下载并验证 \(release.version)…", "Downloading and verifying \(release.version)…")
        case .cancelling: MovieLanguage.text("正在取消更新下载…", "Cancelling the update download…")
        case .cancelled: MovieLanguage.text("已取消更新下载。", "The update download was cancelled.")
        case .opened:
            MovieLanguage.text("安装包已打开。退出当前应用后，将新版拖入「应用程序」完成更新。",
                               "The installer is open. Quit the current app, then move the new version to Applications.")
        case .failed(let error, _): error.errorDescription
        }
    }
}

private func settingsFeedback(_ text: String) -> some View {
    Text(text).font(.system(size: 11)).foregroundStyle(Theme.textDim)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
}

/// The language what's said in clips is heard in (captions, cutting by what's said, search, AI apps): the Mac's
/// own by default, or one picked here. Languages this Mac can't hear are said, not guessed at.
private struct SpeechLanguageRow: View {
    @AppStorage(Transcripts.languageKey) private var chosen = ""
    @State private var languages: [Locale] = []
    @State private var unavailable: [String] = []

    private static func name(_ l: Locale) -> String { MovieLanguage.current.locale.localizedString(forIdentifier: l.identifier) ?? l.identifier }
    private var macLanguage: String {
        MovieLanguage.current.locale.localizedString(forLanguageCode: Locale.current.language.languageCode?.identifier ?? "")
            ?? Locale.current.identifier
    }

    private var detail: String {
        var lines = [chosen.isEmpty
            ? MovieLanguage.text("自动使用 Mac 的语言（\(macLanguage)）。", "Automatic uses your Mac's language (\(macLanguage)).")
            : MovieLanguage.text("字幕和搜索采用此语音语言。", "Captions and search recognize speech in this language.")]
        if !unavailable.isEmpty {
            let names = unavailable.joined(separator: MovieLanguage.text("、", ", "))
            lines.append(MovieLanguage.text("此 Mac 无法转录这些语言：\(names)。", "This Mac cannot transcribe \(names)."))
        }
        return lines.joined(separator: " ")
    }

    var body: some View {
        SettingsRow("Speech language", detail: detail) {
            Picker("", selection: $chosen) {
                Text("Automatic").tag("")
                Divider()
                ForEach(languages, id: \.identifier) { l in Text(Self.name(l)).tag(l.identifier) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .task {
            let supported = await Transcripts.supportedLanguages()
            languages = supported.sorted { Self.name($0).localizedCompare(Self.name($1)) == .orderedAscending }
            // The Mac's other languages that can't be heard (Vietnamese, say), so it's clear before captions are tried.
            let codes = Set(supported.compactMap { $0.language.languageCode?.identifier })
            var seen = Set<String>()
            unavailable = Locale.preferredLanguages.compactMap { id -> String? in
                guard let code = Locale(identifier: id).language.languageCode?.identifier, !codes.contains(code), seen.insert(code).inserted else { return nil }
                return Locale.current.localizedString(forLanguageCode: code)
            }
        }
        .onChange(of: chosen) { _, _ in Transcripts.shared.languageChanged() }
    }
}

/// A small grey label over a rounded box of settings, like the inspector's section names.
private struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(MovieLanguage.localized(title).uppercased())
                .font(Theme.label())
                .kerning(1.5)
                .foregroundStyle(Theme.textFaint)
                .padding(.leading, 2)
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.field))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
        }
    }
}

/// One setting: its name (and a line on what it does) on the left, its control on the right.
private struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(MovieLanguage.localized(title)).font(.system(size: 13)).foregroundStyle(Theme.text)
                if let detail { Text(MovieLanguage.localized(detail)).font(.system(size: 11)).foregroundStyle(Theme.textDim) }
            }
            Spacer(minLength: 0)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// A segmented switch in Editroom's own greys (the system one is drawn in the system's colours).
private struct SegmentedChoice<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value
    var mono = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { value, name in
                Button { selection = value } label: {
                    Text(MovieLanguage.localized(name))
                        .font(mono ? Theme.mono(11.5) : .system(size: 12))
                        .foregroundStyle(selection == value ? Theme.text : Theme.textDim)
                        .padding(.horizontal, 11)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(selection == value ? Theme.ink.opacity(0.16) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.ink.opacity(0.06)))
        .fixedSize()
    }
}

private struct ThemeChoice: View {
    let theme: AppTheme
    let selected: Bool
    let pick: () -> Void
    @State private var hovering = false

    /// Auto: Light on the left, Dark on the right.
    @ViewBuilder private var preview: some View {
        if theme == .auto {
            ZStack {
                ThemePreview(palette: AppTheme.light.palette)
                ThemePreview(palette: AppTheme.dark.palette).mask(RightHalf())
            }
        } else {
            ThemePreview(palette: theme.palette)
        }
    }

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 7) {
                preview
                    .frame(height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Theme.ink.opacity(0.12), lineWidth: 1))
                    .padding(3)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(selected ? Theme.accent : (hovering ? Theme.ink.opacity(0.25) : .clear), lineWidth: 2))
                Text(MovieLanguage.localized(theme.name))
                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.text : Theme.textDim)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The right half of a box: Auto's Dark half.
private struct RightHalf: Shape {
    func path(in r: CGRect) -> Path {
        Path(CGRect(x: r.midX, y: r.minY, width: r.width / 2, height: r.height))
    }
}

/// The editor in miniature, in a theme's colours: Media, viewer and inspector over the timeline.
private struct ThemePreview: View {
    let palette: Palette

    private func c(_ hex: UInt32, _ a: Double = 1) -> Color { Color(hex: hex, alpha: a) }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let top = h * 0.11, split = h * 0.56
            ZStack(alignment: .topLeading) {
                c(palette.bg)
                // Title bar, with the Export pill.
                c(palette.panel).frame(width: w, height: top)
                Capsule().fill(c(palette.text)).frame(width: w * 0.12, height: top * 0.5)
                    .offset(x: w * 0.84, y: top * 0.25)
                // Media, with a few items.
                c(palette.panel).frame(width: w * 0.22, height: split - top).offset(y: top)
                ForEach(0..<3) { i in
                    RoundedRectangle(cornerRadius: 1.5).fill(c(palette.video))
                        .frame(width: w * 0.08, height: h * 0.07)
                        .offset(x: w * 0.025, y: top + h * 0.06 + CGFloat(i) * h * 0.11)
                    Capsule().fill(c(palette.textDim, 0.7)).frame(width: w * 0.08, height: 2)
                        .offset(x: w * 0.12, y: top + h * 0.085 + CGFloat(i) * h * 0.11)
                }
                // The viewer: black, in every theme.
                Color.black.frame(width: w * 0.42, height: split - top - h * 0.12)
                    .offset(x: w * 0.29, y: top + h * 0.05)
                Circle().fill(c(palette.text)).frame(width: h * 0.05, height: h * 0.05)
                    .offset(x: w * 0.5 - h * 0.025, y: split - h * 0.065)
                // Inspector.
                c(palette.panel).frame(width: w * 0.22, height: split - top).offset(x: w * 0.78, y: top)
                ForEach(0..<3) { i in
                    Capsule().fill(c(palette.ink, 0.12)).frame(width: w * 0.16, height: 2)
                        .offset(x: w * 0.81, y: top + h * 0.08 + CGFloat(i) * h * 0.09)
                }
                // Timeline: ruler, lanes and clips, and the playhead.
                c(palette.panel).frame(width: w, height: h * 0.07).offset(y: split)
                ForEach(0..<3) { i in
                    c(palette.lane).frame(width: w, height: h * 0.1).offset(y: split + h * 0.09 + CGFloat(i) * h * 0.12)
                }
                ForEach(Array([(0.04, 0.2), (0.25, 0.28), (0.54, 0.16)].enumerated()), id: \.offset) { _, clip in
                    RoundedRectangle(cornerRadius: 2).fill(c(palette.video))
                        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(c(palette.clipStroke)))
                        .frame(width: w * clip.1, height: h * 0.1)
                        .offset(x: w * clip.0, y: split + h * 0.09)
                    RoundedRectangle(cornerRadius: 2).fill(c(palette.audio))
                        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(c(palette.clipStroke)))
                        .frame(width: w * clip.1, height: h * 0.1)
                        .offset(x: w * clip.0, y: split + h * 0.21)
                }
                RoundedRectangle(cornerRadius: 2).fill(c(palette.audio))
                    .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(c(palette.clipStroke)))
                    .frame(width: w * 0.66, height: h * 0.1)
                    .offset(x: w * 0.04, y: split + h * 0.33)
                c(palette.accent).frame(width: 1.5, height: h - split).offset(x: w * 0.36, y: split)
            }
        }
    }
}

// MARK: Shortcuts

/// Listens for the next key press while a shortcut is being changed.
@MainActor
private final class ShortcutRecorder: ObservableObject {
    @Published var note: String?
    private var monitor: Any?
    private var noteTimer: Timer?

    func start(_ action: ShortcutAction) {
        stop()
        ShortcutStore.shared.recording = action
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self, let action = ShortcutStore.shared.recording else { return e }
                // Escape cancels.
                if let combo = KeyCombo(event: e) {
                    if let taken = ShortcutStore.shared.set(action, to: combo) {
                        self.show("\(combo.display) was \(taken.title)'s shortcut, so \(taken.title) no longer has it.")
                    }
                }
                self.stop()
                return nil
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        ShortcutStore.shared.recording = nil
    }

    private func show(_ s: String) {
        note = s
        noteTimer?.invalidate()
        noteTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.note = nil }
        }
    }
}

private struct ShortcutSettings: View {
    @ObservedObject var keys = ShortcutStore.shared
    @StateObject private var recorder = ShortcutRecorder()
    @State private var search = ""

    /// The skimming choice under Play / Pause shows with it, and for searches about skimming.
    private var showsSkim: Bool {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return matches(.playPause) || (!q.isEmpty && ["skim", "playhead", "space"].contains { $0.hasPrefix(q) || q.hasPrefix($0) })
    }

    private func matches(_ a: ShortcutAction) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        return a.title.lowercased().contains(q) || MovieLanguage.localized(a.title).lowercased().contains(q)
            || keys.combos(a).contains { $0.display.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
              VStack(alignment: .leading, spacing: 0) {
                PageTitle("Shortcuts")
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    TextField("Search shortcuts", text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.text)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.field))
                .padding(.bottom, 16)
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(ShortcutAction.Group.allCases, id: \.self) { group in
                        let actions = ShortcutAction.allCases.filter { $0.group == group && matches($0) }
                        let skim = group == .playback && showsSkim
                        if !actions.isEmpty || skim {
                            VStack(alignment: .leading, spacing: 4) {
                                SectionLabel(text: group.rawValue).padding(.leading, 10)
                                VStack(spacing: 0) {
                                    if skim && !actions.contains(.playPause) { SkimPlayRow() }
                                    ForEach(actions) { a in
                                        ShortcutRow(action: a, keys: keys, recorder: recorder)
                                        if a == .playPause, skim { SkimPlayRow() }
                                    }
                                }
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.field))
                            }
                        }
                    }
                }
              }
              .padding(.horizontal, 24)
              .padding(.vertical, 16)
            }

            Divider().overlay(Theme.stroke)
            HStack {
                Text(MovieLanguage.localized(recorder.note ?? (keys.recording != nil
                    ? "Press the new shortcut, or Esc to cancel." : "Click a shortcut to change it. Right-click for more.")))
                    .font(.system(size: 11.5))
                    .foregroundStyle(recorder.note != nil ? Theme.text : Theme.textDim)
                    .lineLimit(2)
                Spacer()
                PillButton(title: MovieLanguage.localized("Restore Defaults"), prominent: false) {
                    recorder.stop()
                    keys.resetAll()
                }
                .disabled(keys.changed.isEmpty)
            }
            .padding(.horizontal, 24)
            .frame(height: 52)
        }
        .onDisappear { recorder.stop() }
    }
}

/// Under Play / Pause: where space plays from while skimming.
private struct SkimPlayRow: View {
    @AppStorage(EditorModel.playFromSkimmerKey) private var fromSkimmer = true

    var body: some View {
        HStack(spacing: 8) {
            Text("↳  While skimming, play from")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textDim)
            Spacer()
            SegmentedChoice(options: [(false, "Playhead"), (true, "Skimmer")], selection: $fromSkimmer)
        }
        .padding(.leading, 24)
        .padding(.trailing, 12)
        .frame(height: 34)
    }
}

private struct ShortcutRow: View {
    let action: ShortcutAction
    @ObservedObject var keys: ShortcutStore
    @ObservedObject var recorder: ShortcutRecorder
    @State private var hovering = false

    private var recording: Bool { keys.recording == action }

    var body: some View {
        HStack(spacing: 8) {
            Text(MovieLanguage.localized(action.title))
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.text)
            if keys.isChanged(action) {
                Circle().fill(Theme.accent).frame(width: 5, height: 5).help("Changed from the default")
            }
            Spacer()
            if recording {
                Text("Press keys…")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(Capsule().fill(Theme.accent.opacity(0.25)))
                    .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.8)))
            } else if keys.combos(action).isEmpty {
                Text("None").font(.system(size: 11.5)).foregroundStyle(Theme.textFaint)
            } else {
                HStack(spacing: 4) {
                    ForEach(keys.combos(action), id: \.self) { KeyCap(text: $0.display) }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.ink.opacity(hovering || recording ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { recording ? recorder.stop() : recorder.start(action) }
        .contextMenu {
            Button("Change Shortcut") { recorder.start(action) }
            Button("Remove Shortcut") { keys.clear(action) }
                .disabled(keys.combos(action).isEmpty)
            let defaults = action.defaults.map(\.display).joined(separator: ", ")
            Button(MovieLanguage.text("恢复默认（\(defaults)）", "Restore Default (\(defaults))")) { keys.reset(action) }
                .disabled(!keys.isChanged(action))
        }
    }
}

private struct KeyCap: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 7)
            .frame(minWidth: 24, minHeight: 22)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.ink.opacity(0.1)))
    }
}
