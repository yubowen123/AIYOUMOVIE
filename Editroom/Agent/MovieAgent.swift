import AppKit
import CryptoKit
import Foundation

@MainActor
final class MovieAgent: ObservableObject {
    struct Message: Identifiable {
        let id = UUID()
        let isUser: Bool
        var text: String
    }

    struct Action: Identifiable {
        let id = UUID()
        let label: String
        var result: Bool?
    }

    enum PlanPhase: String, Codable {
        case planning
        case interrupted
        case awaiting = "awaiting_confirmation"
        case executing
        case finished
        case failed
    }

    struct PlanProgress {
        let id: String
        let scope: String
        let goal: String
        let steps: [String]
        let phase: PlanPhase
        let message: String?
        var session: String? = nil
        var turn: Int? = nil
        var progress: MovieExecutionProgress? = nil
    }

    @Published private(set) var planCards: [PlanProgress] = []
    var planProgress: PlanProgress? { planProgress(for: nil) }

    func planProgress(for scope: String?) -> PlanProgress? {
        for phase in [PlanPhase.executing, .awaiting, .planning, .interrupted, .failed, .finished] {
            if let plan = planCards.last(where: { $0.phase == phase && (scope == nil || $0.scope == scope) }) { return plan }
        }
        return nil
    }

    func updatePlans(token: String, cards: [PlanProgress]) {
        var updated = planCards
        let current = Set(cards.map(\.id))
        updated.removeAll { $0.scope == token && $0.phase != .finished && $0.phase != .failed && !current.contains($0.id) }
        for card in cards {
            if let index = updated.firstIndex(where: { $0.id == card.id }) {
                updated[index] = card
            } else {
                updated.append(card)
            }
        }
        let completed = updated.indices.filter { updated[$0].phase == .finished || updated[$0].phase == .failed }
        for index in completed.dropLast(24).reversed() { updated.remove(at: index) }
        planCards = updated
    }

    /// Connects the fixture to the same native approval button used by live plans.
    func attachPlanDemo(_ demo: MovieToolScope?) {
        guard CommandLine.arguments.contains("--agent-plan-test"),
              CommandLine.arguments.contains("--agent-plan-demo-manual") else { return }
        scope = demo
    }

    func approveEditingPlan(_ plan: PlanProgress) {
        Task { @MainActor in
            if scope?.token == plan.scope { await scope?.approvePlan(plan.id) }
            else { await hostedWorkbench?.approveEditingPlan(plan) }
        }
    }

    func cancelEditingPlan(_ plan: PlanProgress) {
        if scope?.token == plan.scope { scope?.cancelPlan(plan.id) }
        else { hostedWorkbench?.cancelEditingPlan(plan) }
    }

    func copyPlanResume(_ plan: PlanProgress) -> String {
        let allowed = if let scope, scope.token == plan.scope { scope.armPlanResume(plan.id) }
            else { hostedWorkbench?.armPlanResume(plan) == true }
        guard allowed else { return "工程已变化或草案已关闭，请检查当前时间线。" }
        let text = """
        请继续当前工程中保留的剪辑草案。先调用 resume_edit_plan，plan_id 为 \(plan.id)。用同一 plan_id 回读草案，检查已经完成的编辑，仅处理剩余可完成的步骤。完整审阅后再提交我确认。
        """
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            return "复制失败，请再点一次。"
        }
        return "已复制。粘贴到原会话并发送，即可从草案继续规划。"
    }

    struct ModelOption: Identifiable {
        let id: String
        let label: String
    }

    struct PermissionOption: Identifiable {
        let id: String
        let label: String
    }

    struct Permission {
        let id: Any
        let title: String
        let choices: [PermissionOption]
    }

    @Published var prompt = ""
    @Published private(set) var messages: [Message] = []
    @Published private(set) var actions: [Action] = []
    @Published private(set) var busy = false
    @Published private(set) var stopping = false
    @Published private(set) var connected = false
    @Published private(set) var problem: String?
    @Published private(set) var permission: Permission?
    @Published private(set) var modelOptions: [ModelOption] = []
    @Published private(set) var selectedModel: String?
    @Published private(set) var needsKey = false

    private weak var model: EditorModel?
    private var connection: ACPConnection?
    private var scope: MovieToolScope?
    private var session: String?
    private var turn: UUID?
    private var replyID: UUID?
    private var configuredKey: String?
    private var changingModel = false
    private var hostedWorkbench: MovieWorkbench?
    var runningTool: Bool { scope?.runningTool == true || hostedWorkbench?.runningTool == true }

    func workbench(for model: EditorModel) -> MovieWorkbench {
        if let hostedWorkbench { return hostedWorkbench }
        let workbench = MovieWorkbench(model: model, agent: self)
        hostedWorkbench = workbench
        return workbench
    }

    func closeWorkbench() { hostedWorkbench?.stop() }
    private var stopWatch: Task<Void, Never>?

    let documentID: UUID

    init(model: EditorModel) {
        self.model = model
        documentID = model.agentDocumentID
    }

    func configureKey() {
        guard !busy else { return }
        needsKey.toggle()
    }

    func saveKey(_ value: String) {
        do {
            try MovieAgentCredentials.save(value)
            disconnect()
            needsKey = false
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    func send() {
        guard MovieActivation.shared.permits(.agent) else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !changingModel, !text.isEmpty, let model else { return }
        let key = configuredKey ?? (try? MovieAgentCredentials.current())
        guard let key else {
            needsKey = true
            problem = "连接 DeepSeek 后即可让 Agent 开始剪辑。"
            return
        }
        prompt = ""
        problem = nil
        needsKey = false
        let message = Message(isUser: true, text: text)
        messages.append(message)
        actions.removeAll(keepingCapacity: true)
        replyID = nil
        busy = true
        stopping = false
        let id = UUID()
        turn = id
        Task { @MainActor [weak self, weak model] in
            guard let self, let model else { return }
            await run(message, key: key, model: model, id: id)
        }
    }

    private func run(_ message: Message, key: String, model: EditorModel, id: UUID) async {
        var promptSubmitted = false
        defer {
            if turn == id {
                scope?.acceptsTools = false
                turn = nil
                busy = false
                stopping = false
                permission = nil
                stopWatch?.cancel()
                stopWatch = nil
            }
        }
        do {
            try MovieActivation.shared.require(.agent)
            let client = try await connect(key: key, model: model, turnID: id)
            try MovieActivation.shared.require(.agent)
            guard turn == id, !stopping, let session, let scope else { return }
            scope.acceptsTools = true
            promptSubmitted = true
            let result = try await client.request("session/prompt", [
                "sessionId": session,
                "prompt": [["type": "text", "text": message.text]]
            ], seconds: 900)
            guard turn == id else { return }
            if result["stopReason"] as? String == "cancelled" || stopping {
                scope.planningTurnEnded(.cancelled)
                appendNotice("本轮已停止。未提交的剪辑草案仍可查看。")
            } else if let reason = result["stopReason"] as? String, reason != "end_turn" {
                scope.planningTurnEnded(.failed, code: reason)
                problem = "DSH 已结束本轮（\(reason)）。请查看工具执行记录。"
            } else {
                scope.planningTurnEnded(.finished)
                if replyID == nil { problem = "DSH 结束了本轮，但没有返回文字结果。请查看工具执行记录。" }
            }
        } catch {
            guard turn == id else { return }
            if stopping || error is CancellationError {
                scope?.planningTurnEnded(.cancelled)
                appendNotice("本轮已停止。未提交的剪辑草案仍可查看。")
            } else {
                scope?.planningTurnEnded(.failed)
                problem = error.localizedDescription
                if !promptSubmitted, prompt.isEmpty {
                    prompt = message.text
                    messages.removeAll { $0.id == message.id }
                }
            }
            if connection?.closed != false { disconnect(preservingPlans: true) }
        }
    }

    private func connect(key: String, model: EditorModel, turnID: UUID) async throws -> ACPConnection {
        if let connection, !connection.closed, session != nil { return connection }
        disconnect(preservingPlans: true)
        let scope = self.scope ?? MovieToolScope(model: model, agent: self)
        self.scope = scope
        let endpoint = try await MCPServer.shared.movieEndpoint(scope: scope)
        guard turn == turnID, !stopping else { throw CancellationError() }
        let directory = Self.support.appendingPathComponent("Workspace", isDirectory: true)
        guard let runtime = MovieAgentRuntime.shared.runtimeURL else {
            throw MovieAgentError(MovieLanguage.text("请先在 Agent 抽屉安装 DSH 组件。", "Install the DSH component from the Agent drawer first."))
        }
        try await MovieAgentRuntime.validate(runtime: runtime)
        guard turn == turnID, !stopping else { throw CancellationError() }
        let client = try ACPConnection(runtime: runtime, home: Self.support.appendingPathComponent("DSH", isDirectory: true),
                                       cwd: directory, apiKey: key)
        connection = client
        client.onUpdate = { [weak self] in self?.receive($0) }
        client.onPermission = { [weak self, weak client] id, params in
            guard let self, let client else { return }
            guard let active = self.session, params["sessionId"] as? String == active, self.busy, !self.stopping else {
                client.permission(id, option: nil)
                return
            }
            let call = params["toolCall"] as? [String: Any]
            let options = (params["options"] as? [[String: Any]] ?? []).compactMap { value -> PermissionOption? in
                guard let kind = value["kind"] as? String, ["allow_once", "reject_once"].contains(kind),
                      let id = value["optionId"] as? String, let name = value["name"] as? String else { return nil }
                return PermissionOption(id: id, label: name)
            }
            guard !options.isEmpty, self.permission == nil else { client.permission(id, option: nil); return }
            self.permission = Permission(id: id, title: call?["title"] as? String ?? "DSH 请求执行工具", choices: options)
        }
        do {
            let hello = try await client.request("initialize", [
                "protocolVersion": 1,
                "clientCapabilities": [:],
                "clientInfo": ["name": "AIYOUMOVIE", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"]
            ])
            guard hello["protocolVersion"] as? Int == 1 else { throw MovieAgentError("DSH ACP 协议版本不兼容。") }
            let capabilities = hello["agentCapabilities"] as? [String: Any] ?? [:]
            let transports = capabilities["mcpCapabilities"] as? [String: Any] ?? [:]
            guard transports["http"] as? Bool == true else { throw MovieAgentError("当前 DSH 构建未启用 HTTP MCP。") }
            guard turn == turnID, !stopping else { throw CancellationError() }
            let params: [String: Any] = [
                "cwd": directory.path,
                "mcpServers": [[
                    "name": "aiyoumovie", "type": "http", "url": endpoint.absoluteString,
                    "headers": [["name": "Authorization", "value": "Bearer \(scope.token)"]]
                ]]
            ]
            let defaults = UserDefaults.standard
            let storedKey = projectKey
            let previous = storedKey.flatMap(defaults.string(forKey:))
            let canResume = (capabilities["sessionCapabilities"] as? [String: Any])?["resume"] != nil
            var resumedID: String?
            let result: [String: Any]
            if let previous, canResume {
                var resumeParams = params
                resumeParams["sessionId"] = previous
                do {
                    result = try await client.request("session/resume", resumeParams)
                    resumedID = previous
                } catch let rejection as ACPRequestError where rejection.rejectsResume(of: previous) {
                    guard turn == turnID, !stopping else { throw CancellationError() }
                    if let storedKey, defaults.string(forKey: storedKey) == previous {
                        defaults.removeObject(forKey: storedKey)
                    }
                    result = try await client.request("session/new", params)
                    appendNotice("旧会话记录已失效。已创建当前工程的新会话，继续处理本次指令。")
                }
            } else {
                result = try await client.request("session/new", params)
            }
            guard turn == turnID, !stopping else { throw CancellationError() }
            guard let newSession = result["sessionId"] as? String ?? resumedID else {
                throw MovieAgentError("DSH 没有返回会话 ID。")
            }
            session = newSession
            configuredKey = key
            persistSession()
            updateOptions(result["configOptions"])
            connected = true
            return client
        } catch {
            disconnect(preservingPlans: true)
            throw error
        }
    }

    func stop() {
        guard busy, !stopping else { return }
        stopping = true
        scope?.acceptsTools = false
        scope?.planningTurnEnded(.cancelled)
        scope?.cancelExecution()
        if let permission { connection?.permission(permission.id, option: nil); self.permission = nil }
        guard let session, let client = connection else { disconnect(preservingPlans: true); return }
        client.notify("session/cancel", ["sessionId": session])
        stopWatch = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.disconnect(preservingPlans: true)
        }
    }

    func answer(_ option: String?) {
        guard let permission else { return }
        connection?.permission(permission.id, option: option)
        self.permission = nil
    }

    func selectModel(_ value: String) {
        guard !busy, !changingModel, let client = connection, let session else { return }
        changingModel = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { changingModel = false }
            do {
                let result = try await client.request("session/set_config_option", [
                    "sessionId": session, "configId": "model", "value": value
                ])
                updateOptions(result["configOptions"])
            } catch { problem = error.localizedDescription }
        }
    }

    func resetConversation() {
        guard !busy else { return }
        if let key = projectKey { UserDefaults.standard.removeObject(forKey: key) }
        disconnect()
        permission = nil
        messages.removeAll()
        actions.removeAll()
        problem = nil
    }

    func disconnect(preservingPlans: Bool = false) {
        scope?.acceptsTools = false
        if !preservingPlans { scope?.cancelPlans() }
        if let scope { MCPServer.shared.removeMovieScope(scope) }
        if !preservingPlans { scope = nil }
        connection?.close()
        connection = nil
        session = nil
        connected = false
        modelOptions = []
        selectedModel = nil
        configuredKey = nil
    }

    func persistSession() {
        if let key = projectKey, let session { UserDefaults.standard.set(session, forKey: key) }
    }

    static var support: URL {
        if let path = ProcessInfo.processInfo.environment["AIYOUMOVIE_AGENT_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIYOUMOVIE/Agent", isDirectory: true)
    }

    private var projectKey: String? { model?.fileURL == nil ? nil : Self.sessionKey(for: documentID) }

    static func sessionKey(for id: UUID) -> String { sessionKey(project: "document." + id.uuidString) }

    static func legacySessionKey(for url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let project = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return sessionKey(project: project)
    }

    private static func sessionKey(project: String) -> String {
        func digest(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if ProcessInfo.processInfo.environment["AIYOUMOVIE_AGENT_HOME"]?.isEmpty == false {
            let home = support.standardizedFileURL.resolvingSymlinksInPath().path
            return "movie.acp.home.\(digest(home)).\(project)"
        }
        return "movie.acp.\(project)"
    }

    private func receive(_ params: [String: Any]) {
        guard let session, (params["sessionId"] as? String) == session,
              let update = params["update"] as? [String: Any] else { return }
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            guard busy, let content = update["content"] as? [String: Any], let text = content["text"] as? String else { return }
            if let replyID, let index = messages.firstIndex(where: { $0.id == replyID }) { messages[index].text += text }
            else {
                let reply = Message(isUser: false, text: text)
                replyID = reply.id
                messages.append(reply)
            }
        case "config_option_update": updateOptions(update["configOptions"])
        default: break
        }
    }

    private func updateOptions(_ raw: Any?) {
        guard let all = raw as? [[String: Any]], let config = all.first(where: { $0["id"] as? String == "model" }),
              let options = config["options"] as? [[String: Any]] else { return }
        modelOptions = options.flatMap { value -> [[String: Any]] in
            (value["options"] as? [[String: Any]]) ?? [value]
        }.compactMap { value in
            guard let id = value["value"] as? String, let name = value["name"] as? String else { return nil }
            return ModelOption(id: id, label: name)
        }
        selectedModel = config["currentValue"] as? String
    }

    private func appendNotice(_ text: String) { messages.append(Message(isUser: false, text: text)) }

    func startAction(_ label: String) -> UUID {
        let action = Action(label: label)
        actions.append(action)
        return action.id
    }

    func finishAction(_ id: UUID, success: Bool) {
        if let index = actions.firstIndex(where: { $0.id == id }) { actions[index].result = success }
    }
}
