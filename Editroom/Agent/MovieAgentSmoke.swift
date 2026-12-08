import AppKit
import Foundation

/// Drives the same controller as the drawer, with an isolated input and output directory.
@MainActor
enum MovieAgentSmoke {
    private static var started = false

    static func runIfRequested(_ model: EditorModel) async {
        let args = CommandLine.arguments
        guard !started, let i = args.firstIndex(of: "--agent-smoke"), args.count > i + 1 else { return }
        started = true
        let directory = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        let source = directory.appendingPathComponent("fixture-orange.mp4")
        let document = directory.appendingPathComponent("验证剪辑.room")
        let stem = "验证剪辑"
        let output = directory.appendingPathComponent(stem + ".mp4")
        let agent = model.movieAgent
        for _ in 0..<80 {
            if !model.needsRestore, let window = TimelineCanvas.current?.window, window.isVisible { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !model.needsRestore, model.project.clips.isEmpty, model.project.assets.isEmpty,
              FileManager.default.fileExists(atPath: source.path) else {
            finish(["passed": false, "error": "测试需要可见的空白工程和本地测试素材。"], directory)
            return
        }
        let staleSession = UUID().uuidString
        let verifiesResume = args.contains("--agent-smoke-stale")
        let sessionKey = MovieAgent.sessionKey(for: model.agentDocumentID)
        if verifiesResume {
            guard sessionKey.hasPrefix("movie.acp.home."), !FileManager.default.fileExists(atPath: document.path) else {
                finish(["passed": false, "error": "续接测试需要独立 DSH 存储和新工程路径。"], directory)
                return
            }
            model.saveForTest(to: document)
            guard model.fileURL == document else {
                finish(["passed": false, "error": "不能创建测试工程。"], directory)
                return
            }
            UserDefaults.standard.set(staleSession, forKey: sessionKey)
        }
        agent.prompt = """
        请执行真实剪辑工具。读取工程后先调用 begin_edit_plan，并将 plan_id 用于全部剪辑。所有剪辑和交付步骤排完后，调用一次 submit_edit_plan，返回等待人工确认。先在草案导入绝对路径「\(source.path)」，从 0 秒开始将前 2 秒拖入 V1。用导入和拖入回执的 ID，在 1 秒将画面切开。把第二段移到第 1.5 秒。在 V2 从第 0 秒放一个 1 秒的标题「开始剪辑」。将工程首次保存到「\(document.path)」。导出名为「\(stem)」的 MP4 原画幅 360p，wait 为 true。保存和导出都必须带同一 plan_id。随后提交完整计划，等待我点击执行。
        """
        agent.send()
        guard agent.busy else {
            finish(["passed": false, "error": agent.problem ?? "无法启动 Agent。"], directory)
            return
        }
        var requestedApproval = false
        for _ in 0..<1600 {
            if let plan = agent.planProgress {
                if plan.phase == .awaiting, !requestedApproval {
                    requestedApproval = true
                    if !args.contains("--agent-smoke-manual") { agent.approveEditingPlan(plan) }
                }
                if plan.phase == .finished || plan.phase == .failed {
                    if !agent.busy { break }
                }
            } else if !agent.busy { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        let cut = model.project.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
        let title = model.project.clips.contains { $0.kind == .text && $0.text.string == "开始剪辑" }
        let replaced = UserDefaults.standard.string(forKey: sessionKey)
        let resumeRecovered = verifiesResume && replaced != nil && replaced != staleSession
            && agent.messages.contains { !$0.isUser && $0.text.contains("旧会话记录已失效") }
        let succeeded = (!verifiesResume || resumeRecovered) && !agent.busy && cut.count == 2 && cut.last.map { abs($0.start - 1.5) < 0.04 } == true && title
            && model.fileURL == document && FileManager.default.fileExists(atPath: output.path)
            && model.exports.items.contains { $0.url == output && $0.status == .done }
        let applied = agent.actions.filter { $0.label == "执行已确认的剪辑计划" && $0.result == true }.count
        let steps = agent.actions.map { ["label": $0.label, "success": $0.result == true] as [String: Any] }
        let saved = ["passed": succeeded && applied == 1, "planApplications": applied, "actions": steps, "duration": model.project.duration,
                     "videoStarts": cut.map(\.start), "titleAdded": title,
                     "problem": agent.problem ?? "", "resumeRecovered": resumeRecovered, "replyReturned": agent.messages.contains { !$0.isUser }] as [String: Any]
        agent.disconnect()
        if verifiesResume { UserDefaults.standard.removeObject(forKey: sessionKey) }
        finish(saved, directory)
    }

    private static func finish(_ report: [String: Any], _ directory: URL) {
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("native-agent-result.json"), options: .atomic)
        }
        exit(report["passed"] as? Bool == true ? 0 : 1)
    }
}
