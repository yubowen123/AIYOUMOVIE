import AppKit
import Combine
import Darwin
import Foundation
import WebKit

extension Notification.Name {
    static let movieConfigureAgentModels = Self("movieConfigureAgentModels")
}

/// Runs the official DSH Web profile for one editor project.
@MainActor
final class MovieWorkbench: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    enum State: Equatable {
        case idle, starting, ready, failed(String)
    }

    enum Provider { case deepSeek, openCode }

    struct OpenCodeSetupProgress: Decodable, Equatable {
        enum Phase: String, Decodable { case downloading, verifying, installing }

        let phase: Phase
        let received: Int64
        let total: Int64?

        static let starting = OpenCodeSetupProgress(phase: .downloading, received: 0, total: nil)

        static func parse(_ payload: Substring) -> Self? {
            guard payload.utf8.count <= 512,
                  let progress = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)),
                  progress.received >= 0,
                  progress.total.map({ $0 > 0 && $0 >= progress.received }) ?? true
            else { return nil }
            return progress
        }
    }

    @Published private(set) var state: State = .idle
    let provider: Provider = .deepSeek
    @Published private(set) var openCodeSetupProgress: OpenCodeSetupProgress?
    @Published private(set) var skillNotice: String?
    @Published private(set) var credentialUnavailable = false
    @Published private(set) var canRefreshSkills = false
    private static let cardWorld = WKContentWorld.world(name: "AIYOUMOVIEChatCards")
    private lazy var deepSeekView = makeView(showNativeCards: true)
    private lazy var openCodeView = makeView(showNativeCards: false)
    var view: WKWebView { provider == .deepSeek ? deepSeekView : openCodeView }

    private func makeView(showNativeCards: Bool) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if showNativeCards, let file = Bundle.main.url(forResource: "MovieChatCards", withExtension: "js"),
           let source = try? String(contentsOf: file, encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(
                source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.cardWorld
            ))
            configuration.userContentController.addScriptMessageHandler(
                MovieChatCardBridge(owner: self), contentWorld: Self.cardWorld, name: "aiyoumovieChatCard"
            )
        }
        let page = WKWebView(frame: .zero, configuration: configuration)
        page.navigationDelegate = self
        page.uiDelegate = self
        return page
    }

    private weak var model: EditorModel?
    private weak var agent: MovieAgent?
    private let directoryID: String
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var errors: Pipe?
    private var scope: MovieToolScope?
    private var startup: Task<Void, Never>?
    private var skillRefresh: Task<Void, Never>?
    private var generation = UUID()
    private var startupOutput = Data()
    private var webPort: Int?
    private var deepSeekLoginPopup: WKWebView?
    private var cardFeed: AnyCancellable?
    private var languageFeed: AnyCancellable?
    private var language = MovieLanguage.current
    private var cards: [MovieChatCard] = []
    private var archive: [MovieChatCard] = []
    private var cardUpdateQueued = false
    private var modelSettingsRequested = false

    var runningTool: Bool { scope?.runningTool ?? false }
    var openCodePlanScope: String? { provider == .openCode ? scope?.token : nil }

    init(model: EditorModel, agent: MovieAgent) {
        self.model = model
        self.agent = agent
        directoryID = agent.documentID.uuidString
        super.init()
        if let data = try? Data(contentsOf: cardArchive),
           let saved = try? JSONDecoder().decode([MovieChatCard].self, from: data) {
            archive = Array(saved.filter(\.terminal).suffix(24))
        }
        cardFeed = agent.$planCards.sink { [weak self] cards in self?.updateCards(cards) }
        languageFeed = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.setLanguage(MovieLanguage.current) }
    }

    func setLanguage(_ language: MovieLanguage) {
        guard self.language != language else { return }
        self.language = language
        if process?.isRunning == true, let input {
            try? input.fileHandleForWriting.write(contentsOf: Data((language.dshLocale + "\n").utf8))
        }
        sendCards()
    }

    func openModelSettings() {
        guard MovieActivation.shared.permits(.agent), Workspace.shared.active === model else { return }
        modelSettingsRequested = true
        show()
        sendModelSettingsRequest()
    }

    private func sendModelSettingsRequest() {
        guard modelSettingsRequested, state == .ready, Workspace.shared.active === model,
              let url = view.url, isLocal(url) else { return }
        modelSettingsRequested = false
        view.evaluateJavaScript("""
            globalThis.__aiyoumovieConfigureModels = true;
            document.dispatchEvent(new Event('aiyoumovie:configure-models'));
            """, completionHandler: nil)
    }

    func approveEditingPlan(_ plan: MovieAgent.PlanProgress) async {
        if scope?.token == plan.scope { await scope?.approvePlan(plan.id) }
    }

    func cancelEditingPlan(_ plan: MovieAgent.PlanProgress) {
        if scope?.token == plan.scope { scope?.cancelPlan(plan.id) }
    }

    func armPlanResume(_ plan: MovieAgent.PlanProgress) -> Bool {
        scope?.token == plan.scope && scope?.armPlanResume(plan.id) == true
    }

    func show() {
        guard MovieActivation.shared.permits(.agent) else { return }
        switch state {
        case .idle, .failed: break
        case .starting, .ready: return
        }
        guard let model, let agent, let runtime = MovieAgentRuntime.shared.runtimeURL else { return }
        stop(preservingPlans: true)
        state = .starting
        let id = generation
        let scope = self.scope ?? MovieToolScope(model: model, agent: agent)
        self.scope = scope
        startup = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await MovieAgentRuntime.validate(runtime: runtime)
                guard generation == id else { return }
                let defaultsReady = await prepareDefaultEditingSkills(runtime: runtime)
                guard generation == id else { return }
                setDefaultSkillStatus(defaultsReady)
                let endpoint = try await MCPServer.shared.movieEndpoint(scope: scope)
                guard generation == id else { return }
                try launch(runtime: runtime, id: id, endpoint: endpoint, token: scope.token, projectTitle: model.title)
                try await Task.sleep(for: .seconds(provider == .openCode ? 1_080 : 45))
                if generation == id, state == .starting {
                    fail(provider == .openCode ? MovieLanguage.text("OpenCode 启动超时，请检查网络后重试。", "OpenCode timed out. Check your connection and retry.")
                                               : MovieLanguage.text("DSH 工作台启动超时。", "The DSH workbench timed out while starting."))
                }
            } catch is CancellationError {
                return
            } catch {
                if generation == id { fail(error.localizedDescription) }
            }
        }
    }

    func stop(preservingPlans: Bool = false) {
        generation = UUID()
        startup?.cancel()
        startup = nil
        skillRefresh?.cancel()
        skillRefresh = nil
        if let scope {
            scope.acceptsTools = false
            if !preservingPlans { scope.cancelPlans() }
            MCPServer.shared.removeMovieScope(scope)
        }
        if !preservingPlans {
            modelSettingsRequested = false
            scope = nil
            cards = []
        }
        output?.fileHandleForReading.readabilityHandler = nil
        errors?.fileHandleForReading.readabilityHandler = nil
        output = nil
        errors = nil
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        openCodeSetupProgress = nil
        discardLoginPopup()
        credentialUnavailable = false
        startupOutput.removeAll(keepingCapacity: false)
        if webPort != nil {
            view.stopLoading()
            view.loadHTMLString("", baseURL: nil)
        }
        webPort = nil
        state = .idle
    }

    private var home: URL {
        MovieAgent.support.appendingPathComponent("Workbench", isDirectory: true)
            .appendingPathComponent(directoryID, isDirectory: true)
    }

    private var workspace: URL { home.appendingPathComponent("Workspace", isDirectory: true) }
    private var agentsHome: URL { home.appendingPathComponent(".agents", isDirectory: true) }
    private var openCodeHome: URL { home.appendingPathComponent("OpenCode", isDirectory: true) }
    private var cardArchive: URL { home.appendingPathComponent("ChatCards.json") }

    private func updateCards(_ plans: [MovieAgent.PlanProgress]) {
        guard let scope else { return }
        cards = plans.filter { $0.scope == scope.token }.compactMap(MovieChatCard.init)
        let completed = cards.filter(\.terminal)
        let archivedIDs = Set(archive.map(\.id))
        let updatedArchive = archive.map { saved in completed.first(where: { $0.id == saved.id }) ?? saved }
        let saved = Array((updatedArchive + completed.filter { !archivedIDs.contains($0.id) }).suffix(24))
        if archive != saved {
            archive = saved
            if let data = try? JSONEncoder().encode(archive) {
                try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                try? data.write(to: cardArchive, options: .atomic)
            }
        }
        sendCards()
    }

    private func sendCards() {
        guard provider == .deepSeek, state == .ready, !cardUpdateQueued else { return }
        cardUpdateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            cardUpdateQueued = false
            guard provider == .deepSeek, state == .ready, let url = view.url, isLocal(url) else { return }
            let ids = Set(cards.map(\.id))
            let visible = archive.filter { !ids.contains($0.id) } + cards
            guard let data = try? JSONEncoder().encode(visible),
                  let json = try? JSONSerialization.jsonObject(with: data) else { return }
            view.callAsyncJavaScript("globalThis.aiyoumovieRenderChatCards?.(cards, language)",
                                     arguments: ["cards": json, "language": language.rawValue],
                                     in: nil, in: Self.cardWorld, completionHandler: nil)
        }
    }

    fileprivate func handleCardAction(_ message: WKScriptMessage) -> String? {
        guard provider == .deepSeek, state == .ready, message.webView === view, message.frameInfo.isMainFrame,
              let url = message.frameInfo.request.url, isLocal(url),
              message.frameInfo.securityOrigin.`protocol` == "http",
              message.frameInfo.securityOrigin.host == "127.0.0.1",
              message.frameInfo.securityOrigin.port == webPort,
              let data = message.body as? [String: Any], let action = data["action"] as? String,
              let id = data["id"] as? String, let session = data["session"] as? String, let turn = data["turn"] as? Int,
              let model, Workspace.shared.active === model, let agent, let scope,
              let plan = agent.planCards.first(where: {
                  $0.id == id && $0.session == session && $0.turn == turn && $0.scope == scope.token
              }) else { return MovieLanguage.text("剪辑计划已更新。请在当前工程的会话中重试。", "The edit plan has changed. Try again in the current project's conversation.") }
        switch (action, plan.phase) {
        case ("execute", .awaiting):
            if let error = scope.approvalError(id) { return error }
            agent.approveEditingPlan(plan)
        case ("resume", .interrupted):
            return agent.copyPlanResume(plan)
        case ("cancel", .planning), ("cancel", .interrupted), ("cancel", .awaiting), ("cancel", .executing):
            agent.cancelEditingPlan(plan)
        default:
            return MovieLanguage.text("这项操作已不可用。", "This action is no longer available.")
        }
        return nil
    }

    func importSkill() {
        guard provider == .deepSeek, MovieActivation.shared.permits(.agent), Workspace.shared.active === model else { return }
        let panel = NSOpenPanel()
        panel.title = MovieLanguage.text("导入 Skill", "Import Skill")
        panel.message = MovieLanguage.text("选取包含 SKILL.md 的文件夹。", "Choose a folder that contains SKILL.md.")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let source = panel.url, let self, MovieActivation.shared.permits(.agent),
                  Workspace.shared.active === model else { return }
            do {
                let files = FileManager.default
                guard files.fileExists(atPath: source.appendingPathComponent("SKILL.md").path) else {
                    throw MovieAgentError(MovieLanguage.text("所选文件夹的根目录需要有 SKILL.md。", "The selected folder must have SKILL.md at its root."))
                }
                let parent = workspace.appendingPathComponent(".agents/skills", isDirectory: true)
                try files.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let destination = parent.appendingPathComponent(source.lastPathComponent, isDirectory: true)
                guard !files.fileExists(atPath: destination.path) else { throw MovieAgentError(MovieLanguage.text("此工程已有同名 Skill。", "This project already has a Skill with that name.")) }
                try files.copyItem(at: source, to: destination)
                skillNotice = MovieLanguage.text("已添加 \(source.lastPathComponent)。刷新后可在 DSH 输入框用 / 选择。", "Added \(source.lastPathComponent). Refresh, then type / in the DSH composer to select it.")
                canRefreshSkills = true
            } catch {
                skillNotice = error.localizedDescription
            }
        }
    }

    func refreshSkills() {
        guard state == .ready, skillRefresh == nil, let runtime = MovieAgentRuntime.shared.runtimeURL else { return }
        if runningTool {
            skillNotice = MovieLanguage.text("剪辑工具正在运行，请在动作完成后刷新。", "Refresh after the current editing action finishes.")
            return
        }
        let id = generation
        skillRefresh = Task { @MainActor [weak self] in
            guard let self else { return }
            let defaultsReady = await prepareDefaultEditingSkills(runtime: runtime)
            guard generation == id, state == .ready else { return }
            skillRefresh = nil
            if runningTool {
                skillNotice = MovieLanguage.text("剪辑工具正在运行，请在动作完成后刷新。", "Refresh after the current editing action finishes.")
                return
            }
            setDefaultSkillStatus(defaultsReady)
            if provider == .openCode, defaultsReady {
                stop(preservingPlans: true)
                show()
            } else {
                view.reload()
            }
        }
    }

    private func prepareDefaultEditingSkills(runtime: URL) async -> Bool {
        let cache = MovieAgent.support.appendingPathComponent("Components/EditingSkills", isDirectory: true)
        return await MovieAgentRuntime.prepareDefaultEditingSkills(runtime: runtime, cache: cache, agentsHome: agentsHome)
    }

    private func setDefaultSkillStatus(_ ready: Bool) {
        canRefreshSkills = !ready
        skillNotice = ready ? nil : MovieLanguage.text("部分默认剪辑 Skills 暂未下载，可刷新重试。",
                                                      "Some default editing skills are unavailable. Refresh to retry.")
    }

    private func launch(runtime: URL, id: UUID, endpoint: URL, token: String, projectTitle: String) throws {
        try MovieActivation.shared.require(.agent)
        let node = runtime.appendingPathComponent("bin/node")
        let child = Process()
        child.executableURL = node
        if provider == .openCode {
            try configureOpenCode(child, endpoint: endpoint, token: token)
        } else {
            try configureDeepSeek(child, runtime: runtime, endpoint: endpoint, token: token, projectTitle: projectTitle)
        }

        let output = Pipe()
        let errors = Pipe()
        child.standardOutput = output
        child.standardError = errors
        self.output = output
        self.errors = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { self?.readStartup(data, id: id) }
        }
        // Startup data may include a private login URL. Raw logs stay out of the editor UI.
        errors.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
        child.terminationHandler = { [weak self] info in
            let status = info.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.generation == id else { return }
                let text = self.provider == .openCode
                    ? MovieLanguage.text("OpenCode 已退出（\(status)）。请检查网络后重试。", "OpenCode exited (\(status)). Check your connection and retry.")
                    : MovieLanguage.text("DSH 工作台已退出（\(status)）。", "The DSH workbench exited (\(status)).")
                self.fail(text)
            }
        }
        process = child
        try child.run()
    }

    private func configureOpenCode(_ child: Process, endpoint: URL, token: String) throws {
        guard let helper = Bundle.main.url(forResource: "MovieOpenCode", withExtension: "cjs") else {
            throw MovieAgentError(MovieLanguage.text("缺少 OpenCode 安装组件。", "The OpenCode setup component is missing."))
        }
        let components = MovieAgent.support.appendingPathComponent("Components/OpenCode", isDirectory: true)
        let skills = agentsHome.appendingPathComponent("skills", isDirectory: true)
        try FileManager.default.createDirectory(at: openCodeHome, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        child.arguments = [helper.path, "serve", components.path, openCodeHome.path, endpoint.absoluteString, skills.path]
        child.currentDirectoryURL = openCodeHome
        let allowed = Set(["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy", "LANG", "LC_ALL"])
        var env = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        let bypass = ["localhost", "127.0.0.1", "::1", env["NO_PROXY"], env["no_proxy"]].compactMap { $0 }.joined(separator: ",")
        env["NO_PROXY"] = bypass
        env["no_proxy"] = bypass
        env["HOME"] = openCodeHome.path
        env["PATH"] = "/usr/bin:/bin"
        env["NODE_USE_ENV_PROXY"] = "1"
        env["AIYOUMOVIE_OPENCODE_MCP_TOKEN"] = token
        child.environment = env
        child.standardInput = FileHandle.nullDevice
    }

    private func configureDeepSeek(_ child: Process, runtime: URL, endpoint: URL, token: String, projectTitle: String) throws {
        let cli = runtime.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
        let overlay = MovieAgentRuntime.profileURL("movie-web.patch.yml", runtime: runtime)
        let files = FileManager.default
        guard files.fileExists(atPath: cli.path),
              files.fileExists(atPath: overlay.path) else { throw MovieAgentError(MovieLanguage.text("找不到已安装的 DSH 工作台组件。", "The installed DSH Workbench component could not be found.")) }

        let dshHome = home.appendingPathComponent("DSH", isDirectory: true)
        for folder in [dshHome, workspace] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        child.arguments = [cli.path, "--profile", "web", "--patch", overlay.path, "--no-open",
                           "--host", "127.0.0.1", "--port", "0"]
        child.currentDirectoryURL = workspace
        var env = ProcessInfo.processInfo.environment
        env["DSH_HOME"] = dshHome.path
        env["HOME"] = home.path
        env["DSH_AGENTS_HOME"] = agentsHome.path
        env["DSH_TELEMETRY_DISABLED"] = "1"
        env["NO_COLOR"] = "1"
        env["AIYOUMOVIE_MCP_URL"] = endpoint.absoluteString
        env["DSH_AIYOUMOVIE_MCP_TOKEN"] = token
        env["AIYOUMOVIE_PROJECT_TITLE"] = projectTitle
        language = MovieLanguage.current
        env["AIYOUMOVIE_LOCALE"] = language.dshLocale
        do {
            if let key = try MovieAgentCredentials.current() { env["DEEPSEEK_API_KEY"] = key }
        } catch { credentialUnavailable = true }
        child.environment = env

        let input = Pipe()
        // The process may close stdin just before a native setting changes.
        if fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 {
            child.standardInput = input
            self.input = input
        } else {
            child.standardInput = FileHandle.nullDevice
        }
    }

    private func readStartup(_ data: Data, id: UUID) {
        guard generation == id, state == .starting, !data.isEmpty else { return }
        startupOutput.append(data)
        while let boundary = startupOutput.firstIndex(of: 0x0a) {
            let line = String(decoding: startupOutput[..<boundary], as: UTF8.self)
            startupOutput.removeSubrange(...boundary)
            if provider == .openCode {
                if line == "opencode downloading" {
                    openCodeSetupProgress = .starting
                    continue
                }
                let prefix = "opencode progress "
                if line.hasPrefix(prefix) {
                    if let progress = OpenCodeSetupProgress.parse(line.dropFirst(prefix.count)),
                       progress != openCodeSetupProgress {
                        openCodeSetupProgress = progress
                    }
                    continue
                }
            }
            guard let marker = line.range(of: "dsh web:") else { continue }
            let raw = line[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: raw), url.scheme == "http", url.host == "127.0.0.1",
                  url.user == nil, url.password == nil,
                  provider == .deepSeek || url.path.hasPrefix("/auth/connect/"),
                  let port = url.port, port > 0 else { continue }
            webPort = port
            openCodeSetupProgress = nil
            scope?.acceptsTools = true
            startupOutput.removeAll()
            view.load(URLRequest(url: url))
            return
        }
        if startupOutput.count > 128 * 1024 { startupOutput.removeAll(keepingCapacity: true) }
    }

    private func fail(_ detail: String) {
        scope?.planningTurnEnded(.failed)
        stop(preservingPlans: true)
        state = .failed(detail)
    }

    private func isLocal(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil && url.port == webPort
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === view, let url = webView.url, isLocal(url) {
            startup?.cancel()
            startup = nil
            state = .ready
            sendCards()
            sendModelSettingsRequest()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === view, state == .starting, (error as NSError).code != NSURLErrorCancelled {
            fail(provider == .openCode ? MovieLanguage.text("无法打开本机 OpenCode 工作台。", "Could not open the local OpenCode Workbench.")
                                       : MovieLanguage.text("无法打开本机 DSH 工作台。", "Could not open the local DSH Workbench."))
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === view, state == .ready { webView.reload() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if webView === deepSeekLoginPopup {
            decideLoginPopupPolicy(for: action, decisionHandler: decisionHandler)
            return
        }
        guard webView === view, let url = action.request.url else { decisionHandler(.cancel); return }
        if requestsDeepSeekLoginPopup(action) {
            decisionHandler(.allow)
        } else if action.shouldPerformDownload && (isLocal(url) || ["blob", "data"].contains(url.scheme ?? "")) {
            decisionHandler(.download)
        } else if isLocal(url) || (url.absoluteString == "about:blank" && webPort == nil) {
            decisionHandler(.allow)
        } else {
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? "") {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard webView === view, let url = action.request.url else { return nil }
        if requestsDeepSeekLoginPopup(action) {
            // DSH preopens a blank tab during the click, then navigates it after auth_init.
            discardLoginPopup()
            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.navigationDelegate = self
            popup.uiDelegate = self
            deepSeekLoginPopup = popup
            return popup
        }
        guard action.navigationType == .linkActivated else { return nil }
        if isLocal(url) { webView.load(action.request) }
        else if ["http", "https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }

    private func requestsDeepSeekLoginPopup(_ action: WKNavigationAction) -> Bool {
        let source = action.sourceFrame.securityOrigin
        return provider == .deepSeek && state == .ready && MovieActivation.shared.permits(.agent)
            && action.sourceFrame.isMainFrame && source.protocol == "http"
            && source.host == "127.0.0.1" && source.port == webPort
            && action.targetFrame == nil && action.navigationType == .other
            && action.request.url?.absoluteString == "about:blank"
    }

    private func decideLoginPopupPolicy(for action: WKNavigationAction,
                                        decisionHandler: (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url,
              provider == .deepSeek, state == .ready,
              MovieActivation.shared.permits(.agent), action.targetFrame?.isMainFrame == true else {
            decisionHandler(.cancel)
            discardLoginPopup()
            return
        }
        if url.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        discardLoginPopup()
        guard let destination = URLComponents(url: url, resolvingAgainstBaseURL: false),
              destination.scheme == "https", destination.host == "platform.deepseek.com",
              destination.port == nil || destination.port == 443,
              destination.user == nil, destination.password == nil, destination.fragment == nil,
              destination.percentEncodedPath == "/dsh/authorize",
              action.request.httpMethod == "GET" else { return }
        NSWorkspace.shared.open(url)
    }

    private func discardLoginPopup() {
        deepSeekLoginPopup?.stopLoading()
        deepSeekLoginPopup?.navigationDelegate = nil
        deepSeekLoginPopup?.uiDelegate = nil
        deepSeekLoginPopup = nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView === deepSeekLoginPopup { discardLoginPopup() }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = !parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.begin { result in completionHandler(result == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.begin { result in completionHandler(result == .OK ? panel.url : nil) }
    }
}

private struct MovieChatCard: Codable, Equatable {
    struct Progress: Codable, Equatable {
        let completed: Int
        let total: Int
        let activities: [String]
    }

    let id: String
    let session: String
    let turn: Int
    let phase: String
    let goal: String
    let steps: [String]
    let message: String?
    let progress: Progress?

    var terminal: Bool { phase == "finished" || phase == "failed" }

    init?(_ plan: MovieAgent.PlanProgress) {
        guard let session = plan.session, let turn = plan.turn else { return nil }
        self.session = session
        self.turn = turn
        id = plan.id
        phase = plan.phase.rawValue
        goal = plan.goal
        steps = plan.steps
        message = plan.message
        progress = plan.progress.map { Progress(completed: $0.completed, total: $0.total, activities: $0.activities) }
    }
}

@MainActor
private final class MovieChatCardBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: MovieWorkbench?

    init(owner: MovieWorkbench) { self.owner = owner }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        replyHandler(owner?.handleCardAction(message), nil)
    }
}
