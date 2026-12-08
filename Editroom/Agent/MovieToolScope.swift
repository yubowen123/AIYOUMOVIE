import Foundation

@MainActor
final class MovieToolScope {
    @TaskLocal static var current: MovieToolScope?

    enum TurnEnd: String {
        case finished, failed, cancelled

        func notice(code: String?) -> String {
            if code == "CONTENT_REFUSED" {
                return "模型拒绝继续本轮。已保留草案，时间线未改动。"
            }
            switch self {
            case .failed: return "Agent 本轮运行中断。已保留草案，时间线未改动。"
            case .cancelled: return "Agent 本轮已停止。已保留草案，时间线未改动。"
            case .finished: return "本轮已结束，草案尚未提交。已保留草案，时间线未改动。"
            }
        }
    }

    let token = UUID().uuidString + UUID().uuidString
    weak var model: EditorModel?
    weak var agent: MovieAgent?
    var acceptsTools = false
    private(set) var runningTool = false
    private(set) var role: MagicShow.CrewRole = .cut

    private struct Output {
        let name: String
        let args: [String: Any]
    }

    private struct HistoryStep {
        let redo: Bool
        let target: Project

        var label: String {
            redo ? MovieLanguage.text("重做正式时间线", "Redo on the timeline")
                 : MovieLanguage.text("撤销正式时间线", "Undo on the timeline")
        }
    }

    @MainActor
    private final class Pending {
        let draft: MCPDraft
        let goal: String
        var preparedAssets = Set<UUID>()
        var outputs: [Output] = []
        var history: HistoryStep?
        var exportJobs: [UUID] = []
        var phase: MovieAgent.PlanPhase = .planning
        var playback: MagicPlan?
        var interruption: String?
        var resumeArmed = false
        var session: String?
        var turn: Int?
        var executionProgress: MovieExecutionProgress?

        init(draft: MCPDraft, goal: String) {
            self.draft = draft
            self.goal = goal
        }

        var steps: [String] {
            if let history { return [history.label] }
            let edits = draft.steps.map { $0.prefix(2).map(describe).joined(separator: "、") }
            return edits + outputs.map { action in
                if action.name == "save_project" {
                    if let path = action.args["path"] as? String {
                        return MovieLanguage.text("保存 ", "Save ") + URL(fileURLWithPath: path).lastPathComponent
                    }
                    return MovieLanguage.text("保存工程", "Save project")
                }
                if action.name == "cancel_export" {
                    let name = (action.args["file"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
                    return MovieLanguage.text("取消导出 ", "Cancel export ") + String(name.prefix(65))
                }
                if let name = action.args["name"] as? String { return MovieLanguage.text("导出 ", "Export ") + String(name.prefix(65)) }
                return MovieLanguage.text("导出视频或音频", "Export video or audio")
            }
        }

        private func describe(_ edit: MagicEdit) -> String {
            func time(_ value: Double) -> String { String(format: "%.2fs", value) }
            switch edit {
            case .place(let clips, let asset):
                guard let clip = clips.first else { return edit.label }
                let name = asset.flatMap { draft.project.asset($0)?.name } ?? draft.project.name(of: clip)
                let tracks = draft.project.tracks(clip.kind.trackKind)
                let at = tracks.firstIndex { $0.id == clip.trackID }
                let track = at.map { (clip.kind.trackKind == .video ? "V" : "A") + String($0 + 1) } ?? "轨道"
                return MovieLanguage.text("放入 ", "Place ") + "\(String(name.prefix(35))) · \(track) \(time(clip.start))–\(time(clip.end))"
            case .blade(_, let at, _, _):
                return MovieLanguage.text("切割 · ", "Split · ") + time(at)
            case .move(_, let from, let to, _):
                return MovieLanguage.text("移动 · ", "Move · ") + "\(time(from)) → \(time(to))"
            case .trimHead(_, let from, let to), .trimTail(_, let from, let to):
                return MovieLanguage.text("修剪 · ", "Trim · ") + "\(time(from)) → \(time(to))"
            case .remove(let ids, let ripple):
                return ripple ? MovieLanguage.text("波纹删除 \(ids.count) 个片段", "Ripple delete \(ids.count) clips")
                    : MovieLanguage.text("移除 \(ids.count) 个片段", "Remove \(ids.count) clips")
            default:
                return String(edit.label.prefix(65))
            }
        }

    }

    private var plans: [String: Pending] = [:]
    private var lastReceipt: (id: String, report: [String: Any], progress: MovieAgent.PlanProgress)?
    private var executionID: String?

    var exportOwner: ExportQueue.AgentOwner? {
        guard let executionID, plans[executionID]?.phase == .executing else { return nil }
        return ExportQueue.AgentOwner(scope: token, plan: executionID)
    }

    func registerQueuedExport(_ id: UUID) {
        if let executionID { plans[executionID]?.exportJobs.append(id) }
    }

    func activeAgentExport(named path: String) -> ExportQueue.Item? {
        model?.exports.items.first {
            $0.url.path == path && $0.agentOwner?.scope == token && ($0.status == .running || $0.status == .waiting)
        }
    }

    init(model: EditorModel, agent: MovieAgent) {
        self.model = model
        self.agent = agent
    }

    func call(_ name: String, _ args: [String: Any]) async throws -> [[String: Any]] {
        try MovieActivation.shared.require(.agent)
        try MovieActivation.shared.require(MCPTools.activationScope(for: name))
        guard acceptsTools, let model else { throw MCPToolError("此工程的 Agent 本轮已结束。") }
        guard Workspace.shared.active === model, !model.viewerOnly else {
            throw MCPToolError("原工程当前不在前台。请切回工程并退出全屏预览后再执行。")
        }
        let requestedID = args["plan_id"] as? String
        if name == "get_edit_plan_status" {
            if let requestedID, let pending = plans[requestedID] {
                var result: [String: Any] = ["plan_id": requestedID, "state": pending.phase.rawValue, "steps": pending.steps.count]
                if let interruption = pending.interruption { result["message"] = interruption }
                return try Self.json(result)
            }
            if let lastReceipt, lastReceipt.id == requestedID { return try Self.json(lastReceipt.report) }
            throw MCPToolError("找不到这个剪辑计划。")
        }
        guard !runningTool, !model.agentToolRunning, !model.movieExecutionActive, !MagicState.shared.busy, !MagicShow.isRunning else {
            throw MCPToolError("剪辑器正在执行另一个操作。请等待前一个工具完成。")
        }

        let pending = requestedID.flatMap { plans[$0] }
        if let requestedID, pending == nil {
            throw MCPToolError("剪辑计划 \(requestedID) 已失效。请读取当前工程并创建新草案。")
        }
        if name == "auto_edit" {
            throw MCPToolError("请用 begin_edit_plan 规划批量剪辑，经确认后执行。")
        }
        let needsPlan = MovieEditPlans.changes.contains(name)
            || (name == "media_library" && args["action"] as? String == "remove")
        if needsPlan && pending == nil {
            throw MCPToolError("此操作需要先调用 begin_edit_plan，并使用返回的 plan_id 规划整轮剪辑。")
        }
        if needsPlan, pending?.history != nil {
            throw MCPToolError("正式时间线的撤销或重做必须单独确认。请为其他剪辑新建草案。")
        }
        if let pending, pending.phase != .planning,
           !["get_project", "list_media", "get_frame", "discard_edit_plan", "resume_edit_plan"].contains(name) {
            if pending.phase == .interrupted {
                throw MCPToolError("规划已中断。用户可从抽屉复制续排指令，再调用 resume_edit_plan 继续。")
            }
            throw MCPToolError("计划已提交等待用户确认。要修改，可放弃并重新规划。")
        }
        if pending != nil, !MovieEditPlans.draftTools.contains(name), !MovieEditPlans.changes.contains(name),
           !["submit_edit_plan", "discard_edit_plan", "resume_edit_plan"].contains(name) {
            throw MCPToolError("此操作无法计入剪辑计划。")
        }
        runningTool = true
        let presentation = Self.presentation(name, args)
        role = presentation.role
        let label = pending != nil && needsPlan ? "规划 · " + presentation.label : presentation.label
        let action = agent?.startAction(label)
        var success = false
        defer {
            runningTool = false
            if let action { agent?.finishAction(action, success: success) }
            if let requestedID, let pending, plans[requestedID] == nil { releasePreparedAssets(pending) }
            publishPlans()
        }

        let output = try await Self.$current.withValue(self) {
            switch name {
            case "begin_edit_plan":
                guard !model.needsRestore else { throw MCPToolError("工程仍在加载。") }
                let goal = (args["goal"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !goal.isEmpty else { throw MCPToolError("请提供本轮剪辑目标。") }
                let draft = MCPDraft(project: model.project)
                draft.playhead = model.playhead
                plans[draft.token] = Pending(draft: draft, goal: String(goal.prefix(300)))
                lastReceipt = nil
                return try Self.json(["plan_id": draft.token, "state": "planning", "steps": 0])
            case "resume_edit_plan":
                guard let pending, pending.phase == .interrupted else {
                    throw MCPToolError("未找到可续排的剪辑草案。")
                }
                guard pending.resumeArmed else {
                    throw MCPToolError("请用户先在 AIYOUMOVIE 抽屉点击「复制续排指令」。")
                }
                guard pending.draft.base == model.project else {
                    throw MCPToolError("中断后工程已有修改。请查看旧草案，再根据当前时间线新建计划。")
                }
                pending.resumeArmed = false
                pending.interruption = nil
                pending.phase = .planning
                return try Self.json(["plan_id": pending.draft.token, "state": "planning", "steps": pending.steps.count])
            case "submit_edit_plan":
                guard let pending else { throw MCPToolError("请提供有效的 plan_id。") }
                guard !pending.steps.isEmpty else { throw MCPToolError("草案还没有可执行的步骤。") }
                guard pending.draft.base == model.project else {
                    plans.removeValue(forKey: pending.draft.token)
                    throw MCPToolError("时间线在规划期间已有修改。请重新读取工程并规划。")
                }
                let playback = pending.draft.crewPlan { model.media.transcript($0.id) }
                pending.playback = playback
                pending.phase = .awaiting
                let captionPlacements = playback.tasks.count { task in
                    if case .captionCue(let cue) = task.edit { return cue.kind == .place }
                    return false
                }
                return try Self.json(["plan_id": pending.draft.token, "state": "awaiting_confirmation",
                                      "steps": pending.steps.count, "playback_gestures": playback.tasks.count,
                                      "caption_placements": captionPlacements,
                                      "message": "请在 AIYOUMOVIE 的 Agent 抽屉点击「执行」。"])
            case "discard_edit_plan":
                guard let pending else { throw MCPToolError("请提供有效的 plan_id。") }
                cancelPlan(pending.draft.token)
                return try Self.json(["state": "cancelled"])
            case "history" where args["target"] as? String == "timeline":
                guard let pending, pending.steps.isEmpty,
                      let action = args["action"] as? String, action == "undo" || action == "redo",
                      let target = model.timelineHistoryTarget(redo: action == "redo") else {
                    throw MCPToolError("请新建独立计划并选择一个可用的正式时间线撤销或重做。")
                }
                pending.history = HistoryStep(redo: action == "redo", target: target)
                return try Self.json(["plan_id": pending.draft.token, "state": "draft", "steps": 1])
            case "save_project", "export", "cancel_export":
                guard let pending else { throw MCPToolError("请提供有效的 plan_id。") }
                if name == "cancel_export" {
                    guard let path = args["file"] as? String, activeAgentExport(named: path) != nil else {
                        throw MCPToolError("只能取消此工作台中由已确认计划创建的导出。")
                    }
                }
                if !pending.outputs.contains(where: { $0.name == name && NSDictionary(dictionary: $0.args).isEqual(to: args) }) {
                    pending.outputs.append(Output(name: name, args: args))
                }
                return try Self.json(["plan_id": pending.draft.token, "state": "planned_output",
                                      "steps": pending.steps.count])
            default:
                let draft = pending?.draft
                let result = try await runEditorTool(name, args, model: model, draft: draft)
                guard let draft else { return result }
                guard acceptsTools, plans[draft.token]?.draft === draft else { throw CancellationError() }
                return result + (try Self.json(["plan_id": draft.token, "state": "draft", "steps": draft.steps.count]))
            }
        }
        success = true
        return output
    }

    private func runEditorTool(_ name: String, _ args: [String: Any], model: EditorModel, draft: MCPDraft?) async throws -> [[String: Any]] {
        if let extra = try await MovieEditorTools.call(name, args, model: model, draft: draft) { return extra }
        return try await MCPTools.call(name, args, model: model, client: nil, draft: draft)
    }

    /// Entry point for the native confirmation button, outside the MCP tool interface.
    func approvalError(_ id: String) -> String? {
        guard MovieActivation.shared.permits(.agent), MovieActivation.shared.permits(.editing) else {
            return MovieActivation.AccessDenied().localizedDescription
        }
        guard let model, Workspace.shared.active === model, plans[id]?.phase == .awaiting,
              plans[id]?.playback != nil else {
            return MovieLanguage.text("该计划已不可执行，请查看当前工程。", "This plan is no longer available in the current project.")
        }
        guard !model.viewerOnly else {
            return MovieLanguage.text("请退出全屏预览后再执行。", "Exit full-screen preview before executing the plan.")
        }
        guard !runningTool, !model.agentToolRunning, !model.movieExecutionActive, !MagicState.shared.busy, !MagicShow.isRunning else {
            return MovieLanguage.text("请等当前操作结束后再执行。", "Wait for the current operation before executing the plan.")
        }
        return nil
    }

    func approvePlan(_ id: String) async {
        if let error = approvalError(id) {
            if let pending = plans[id], pending.phase == .awaiting {
                pending.interruption = error
                publishPlans()
            }
            return
        }
        guard let model, let pending = plans[id], let playback = pending.playback else { return }
        let steps = pending.steps
        let draft = pending.draft
        let action = agent?.startAction("执行已确认的剪辑计划")
        pending.phase = .executing
        pending.interruption = nil
        let taskCount = playback.tasks.count + (pending.history == nil ? 0 : 1)
        let total = taskCount + pending.outputs.count
        pending.executionProgress = MovieExecutionProgress(completed: 0, total: total, activities: [])
        let stagedDuration = playback.tasks.compactMap { task -> Double? in
            if case .place(let clips, _) = task.edit { return clips.map(\.end).max() }
            return nil
        }.max() ?? 0
        runningTool = true
        executionID = id
        publishPlans()
        var committed = false
        var ownsTimelineLock = false
        var receipts: [[String: Any]] = []
        var failure: String?
        var queuedDelivery = false
        func unlockTimeline() {
            guard ownsTimelineLock else { return }
            ownsTimelineLock = false
            model.endMovieExecution()
        }
        defer {
            unlockTimeline()
            runningTool = false
            executionID = nil
            plans.removeValue(forKey: id)
            releasePreparedAssets(pending)
            if let action { agent?.finishAction(action, success: failure == nil) }
            let state = failure == nil ? MovieAgent.PlanPhase.finished : .failed
            let summary = failure ?? (queuedDelivery
                ? MovieLanguage.text("已完成 \(steps.count) 步，导出已入队", "\(steps.count) steps completed, export queued")
                : MovieLanguage.text("已完成 \(steps.count) 步", "\(steps.count) steps completed"))
            let progress = MovieAgent.PlanProgress(id: id, scope: token, goal: pending.goal,
                                                   steps: steps, phase: state, message: summary,
                                                   session: pending.session, turn: pending.turn, progress: pending.executionProgress)
            lastReceipt = (id, ["plan_id": id, "state": state.rawValue, "steps": steps.count,
                                "timeline_committed": committed, "duration": model.project.duration,
                                "outputs": receipts, "message": summary], progress)
            publishPlans()
            model.finishDeferredAgentSwitch()
        }
        do {
            guard draft.base == model.project else {
                throw MCPToolError("确认前时间线已有变化。请读取最新工程并重新规划。")
            }
            if let history = pending.history {
                try await cue(.cut, "agentTimeline", history.label)
                guard draft.base == model.project, model.timelineHistoryTarget(redo: history.redo) == history.target else {
                    throw MCPToolError("撤销历史已有变化。请重新读取工程并规划。")
                }
                if history.redo { model.redo() } else { model.undo() }
                committed = true
            } else if !playback.tasks.isEmpty || !pending.outputs.isEmpty {
                model.beginMovieExecution(duration: max(playback.base.duration, playback.finalProject().duration, stagedDuration))
                ownsTimelineLock = true
            }
            if !playback.tasks.isEmpty {
                try await MagicShow.performCrewPlan(model: model, plan: playback, progress: { [self] batch in
                    pending.executionProgress = MovieExecutionProgress(completed: batch.completed, total: total, activities: batch.activities)
                    publishPlans()
                }) { [self] in
                    plans[id] === pending && Workspace.shared.active === model
                }
                committed = true
            }
            var deliveryWaits: [(job: UUID, receipt: Int)] = []
            try await Self.$current.withValue(self) {
                for output in pending.outputs {
                    guard plans[id] === pending else { throw CancellationError() }
                    let label = switch output.name {
                    case "export": MovieLanguage.text("提交导出", "Queue export")
                    case "cancel_export": MovieLanguage.text("取消导出", "Cancel export")
                    default: MovieLanguage.text("保存工程", "Save project")
                    }
                    pending.executionProgress = MovieExecutionProgress(completed: taskCount + receipts.count, total: total, activities: [label])
                    publishPlans()
                    var args = output.args
                    let waits = output.name == "export" && args["wait"] as? Bool == true
                    if output.name == "export" { args["wait"] = false }
                    let jobsBefore = pending.exportJobs.count
                    let content = try await runEditorTool(output.name, args, model: model, draft: nil)
                    if output.name == "export" {
                        if waits, pending.exportJobs.count > jobsBefore, let job = pending.exportJobs.last {
                            deliveryWaits.append((job, receipts.count))
                        } else { queuedDelivery = true }
                    }
                    receipts.append(["tool": output.name, "content": content])
                }
            }
            unlockTimeline()
            let deadline = ContinuousClock.now.advanced(by: .seconds(240))
            for (index, delivery) in deliveryWaits.enumerated() {
                pending.executionProgress = MovieExecutionProgress(completed: total - deliveryWaits.count + index,
                    total: total, activities: [MovieLanguage.text("等待后台导出", "Waiting for background export")])
                publishPlans()
                while true {
                    guard plans[id] === pending else { throw CancellationError() }
                    let status = model.exports.items.first(where: { $0.id == delivery.job })?.status
                    if status == .done {
                        Self.setDeliveryStatus("done", receipt: &receipts[delivery.receipt])
                        break
                    }
                    if case .failed(let reason) = status { throw MCPToolError(reason) }
                    if status == .cancelled { throw CancellationError() }
                    if status == nil || ContinuousClock.now >= deadline {
                        Self.setDeliveryStatus("still exporting; export_status says when it's done",
                                               receipt: &receipts[delivery.receipt])
                        queuedDelivery = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            pending.executionProgress = MovieExecutionProgress(completed: total, total: total, activities: [])
        } catch is CancellationError {
            failure = committed ? "已停止后续步骤，时间线改动可撤销。" : "已停止，时间线已恢复。"
        } catch {
            failure = (error as? MCPToolError)?.message ?? error.localizedDescription
        }
    }

    private static func setDeliveryStatus(_ status: String, receipt: inout [String: Any]) {
        guard var content = receipt["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String,
              var fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        fields["status"] = status
        guard let updated = try? json(fields) else { return }
        content[0] = updated[0]
        receipt["content"] = content
    }

    func isDraftCurrent(_ draft: MCPDraft) -> Bool {
        acceptsTools && plans[draft.token]?.draft === draft && plans[draft.token]?.phase == .planning
    }

    func registerDraftAsset(_ id: UUID, in draft: MCPDraft) -> Bool {
        guard isDraftCurrent(draft) else { return false }
        plans[draft.token]?.preparedAssets.insert(id)
        return true
    }

    func cancelPlan(_ id: String) {
        guard let pending = plans.removeValue(forKey: id) else { return }
        if pending.phase == .executing, let model {
            MagicShow.cancelCrew(model: model)
            model.exports.cancelAgentExports(ExportQueue.AgentOwner(scope: token, plan: id))
        }
        else { releasePreparedAssets(pending) }
        publishPlans()
    }

    /// A provider turn can stop without submitting the draft. Leave already submitted and
    /// executing edits under the native approval flow.
    func planningTurnEnded(_ outcome: TurnEnd, code: String? = nil, planIDs: Set<String>? = nil) {
        for (id, pending) in plans where pending.phase == .planning && (planIDs?.contains(id) ?? true) {
            pending.phase = .interrupted
            pending.resumeArmed = false
            pending.interruption = outcome.notice(code: code)
        }
        publishPlans()
    }

    func bindPlan(_ id: String, session: String, turn: Int) {
        guard let pending = plans[id], pending.session == nil else { return }
        pending.session = session
        pending.turn = turn
        publishPlans()
    }

    func armPlanResume(_ id: String) -> Bool {
        guard let pending = plans[id], pending.phase == .interrupted, let model,
              pending.draft.base == model.project, Workspace.shared.active === model else { return false }
        pending.resumeArmed = true
        return true
    }

    func cancelPlans() {
        for id in Array(plans.keys) { cancelPlan(id) }
        lastReceipt = nil
        publishPlans()
    }

    func cancelExecution() {
        if let executionID { cancelPlan(executionID) }
    }

    private func releasePreparedAssets(_ pending: Pending) {
        guard let model else { return }
        let liveIDs = Set(model.project.assets.map(\.id))
        pending.preparedAssets.subtracting(liveIDs).forEach(model.media.forget)
    }

    private func publishPlans() {
        var cards = plans.values.map {
            MovieAgent.PlanProgress(id: $0.draft.token, scope: token, goal: $0.goal,
                                    steps: $0.steps, phase: $0.phase, message: $0.interruption,
                                    session: $0.session, turn: $0.turn, progress: $0.executionProgress)
        }
        if let lastReceipt { cards.append(lastReceipt.progress) }
        agent?.updatePlans(token: token, cards: cards)
    }

    private static func json(_ value: [String: Any]) throws -> [[String: Any]] {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return [["type": "text", "text": String(decoding: data, as: UTF8.self)]]
    }

    func cue(_ role: MagicShow.CrewRole, _ anchor: String, _ label: String) async throws {
        func stillAllowed() -> Bool { executionID.map { plans[$0] != nil } ?? acceptsTools }
        guard stillAllowed(), let model else { throw CancellationError() }
        try await MagicShow.cueCrew(model: model, role: role, anchor: anchor, label: label)
        guard stillAllowed() else { throw CancellationError() }
    }

    private static func presentation(_ name: String, _ args: [String: Any]) -> (role: MagicShow.CrewRole, label: String) {
        switch name {
        case "begin_edit_plan": (.cut, "开始规划")
        case "resume_edit_plan": (.cut, "续排已保留草案")
        case "submit_edit_plan": (.cut, "提交剪辑计划供确认")
        case "discard_edit_plan": (.cut, "放弃剪辑计划")
        case "get_project": (.media, "读取当前时间线")
        case "list_media": (.media, "读取素材库")
        case "import_media": (.media, "导入素材")
        case "search_audio_library": (.sound, "搜索 BGM 和音效")
        case "import_audio_asset": (.sound, "准备音频素材")
        case "download_media": (.media, "下载素材")
        case "analyze_media", "look_at_media", "note_media", "search_media", "media_library":
            (.media, "检查或整理素材")
        case "get_transcript": (.titles, "读取对白转写")
        case "get_frame": (.cut, "检查画面")
        case "add_clip": (.media, "将素材拖入轨道")
        case "move_clip": (.cut, "移动片段")
        case "trim_clip": (.cut, "拖动剪辑边缘")
        case "split_clip": (.cut, "切割片段")
        case "delete_clips": (.cut, args["ripple"] as? Bool == true ? "波纹删除" : "删除片段")
        case "set_speed", "set_speed_ramp": (.cut, "调整片段速度")
        case "set_transition": (.cut, "设置转场")
        case "set_transform": (.grade, "调整构图")
        case "set_grade", "list_looks": (.grade, "处理色彩")
        case "add_title", "set_title_style": (.titles, "编辑标题")
        case "set_captions": (.titles, args["remove"] as? Bool == true ? "移除字幕" : "逐条编排或调整字幕")
        case "set_audio", "detach_audio", "mix_audio": (.sound, "调整音轨或混音")
        case "export", "export_status", "cancel_export": (.delivery, "处理导出")
        case "save_project": (.delivery, "保存工程")
        case "playback", "review_timeline": (.cut, "审看时间线")
        case "history": (.cut, args["action"] as? String == "redo" ? "重做" : "撤销")
        case "add_track", "set_track", "remove_track": (.cut, "编辑轨道")
        case "set_marker", "delete_markers", "set_in_out": (.cut, "编辑时间线标记")
        case "freeze_frame", "reverse_clip", "duplicate_clip", "close_gaps", "auto_edit": (.cut, "编辑时间线")
        default: (.cut, name)
        }
    }
}
