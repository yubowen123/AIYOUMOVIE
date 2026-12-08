import AppKit
import AVFoundation
import Combine
import Foundation

/// Exercises one real, approved batch on scratch media, including caption and audio composition.
@MainActor
enum MoviePlanTest {
    private static var started = false

    private enum Demo {
        case automatic
        case manual(marker: URL)
    }

    static func runIfRequested(_ model: EditorModel) async {
        let args = CommandLine.arguments
        guard !started, let i = args.firstIndex(of: "--agent-plan-test"), args.count > i + 1 else { return }
        started = true
        let directory = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        do {
            for _ in 0..<50 where TimelineCanvas.current?.window?.isVisible != true {
                try await Task.sleep(for: .milliseconds(100))
            }
            let demo: Demo?
            if args.contains("--agent-plan-demo-manual") {
                demo = .manual(marker: directory.appendingPathComponent("plan-ready"))
            } else {
                demo = args.contains("--agent-plan-demo") ? .automatic : nil
            }
            let result = try await withFixtures(in: directory, model: model, demo: demo, args: args)
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appendingPathComponent("plan-result.json"), options: .atomic)
            print("MOVIE PLAN TEST OK")
            exit(0)
        } catch {
            let detail = (error as? MCPToolError)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data("MOVIE PLAN TEST FAILED: \(detail)\n".utf8))
            exit(1)
        }
    }

    private static func withFixtures(in directory: URL, model: EditorModel, demo: Demo?, args: [String]) async throws -> [String: Any] {
        let defaults = UserDefaults.standard
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        let checkExecution = args.contains("--agent-plan-execution-checks")
        defer {
            if checkExecution { defaults.setVolatileDomain(argumentDomain, forName: UserDefaults.argumentDomain) }
        }
        let execution = checkExecution ? try configureExecution(args, argumentDomain: argumentDomain) : nil
        let files = FileManager.default
        let inputs = ["fixture.mp4", "music.m4a"].map { directory.appendingPathComponent($0) }
        try require(inputs.allSatisfy { files.fileExists(atPath: $0.path) }, "Provide fixture.mp4 with linked audio and music.m4a.")
        let temporary = directory.appendingPathComponent(".plan-fixtures-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: temporary) }
        let copies = inputs.map { temporary.appendingPathComponent($0.lastPathComponent) }
        for (source, copy) in zip(inputs, copies) { try files.copyItem(at: source, to: copy) }

        // Seed only this run's scratch copy through the same cache used by the caption tool.
        // This makes the three corrections reproducible across Mac speech languages and model downloads.
        let transcript = Transcript(words: [
            .init(start: 0.10, end: 0.26, text: "待校对一"),
            .init(start: 0.72, end: 0.97, text: "待校对二"),
            .init(start: 1.75, end: 2.08, text: "待校对三"),
        ], language: "")
        let source = copies[0].standardizedFileURL
        let cache = Transcripts.folder.appendingPathComponent(ReverseAudio.cacheName(for: source) + ".json")
        try JSONEncoder().encode(transcript).write(to: cache, options: .withoutOverwriting)
        defer { try? files.removeItem(at: cache) }

        return try await exercise(model, media: source, music: copies[1], directory: directory,
                                  demo: demo, execution: execution)
    }

    private static func configureExecution(_ args: [String], argumentDomain: [String: Any]) throws -> MovieExecutionSettings {
        func value(_ name: String) throws -> String? {
            guard let index = args.firstIndex(of: name) else { return nil }
            guard args.indices.contains(index + 1) else { throw MovieAgentError("Missing value for \(name).") }
            return args[index + 1]
        }
        let supportedSpeeds = [1.0, 1.5, 2.0, 5.0]
        let allowedWorkers = 1...16
        let speedValue = try value("--agent-plan-speed") ?? "2"
        let workerValue = try value("--agent-plan-workers") ?? "6"
        guard let speed = Double(speedValue), supportedSpeeds.contains(speed),
              let workers = Int(workerValue), allowedWorkers.contains(workers) else {
            throw MovieAgentError("Expected a speed of 1, 1.5, 2 or 5 and a worker cap from 1 through 16.")
        }
        try require(MovieExecutionSettings.defaultSpeed == 2 && MovieExecutionSettings.defaultLimit == 6 &&
                    MovieExecutionSettings.speeds == supportedSpeeds && MovieExecutionSettings.limits == allowedWorkers,
                    "The default pace, worker cap or supported settings changed.")
        var overrides = argumentDomain
        overrides["magicShowWork"] = true
        func read(speed: Double, workers: Int) -> MovieExecutionSettings {
            overrides[MovieExecutionSettings.speedKey] = speed
            overrides[MovieExecutionSettings.limitKey] = workers
            UserDefaults.standard.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
            return MovieExecutionSettings.current
        }
        let low = read(speed: 3, workers: 0)
        let high = read(speed: 5, workers: 17)
        try require(low.speed == 2 && low.maxCursors == 1 && high.speed == 5 && high.maxCursors == 16,
                    "The runtime did not fall back to 2x or clamp the worker cap.")
        let settings = read(speed: speed, workers: workers)
        try require(settings.speed == speed && settings.maxCursors == workers, "The runtime ignored the selected speed or worker cap.")
        try require(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && TimelineCanvas.current?.window?.isVisible == true,
                    "Execution interaction checks require a visible editor window and animations.")
        print("MOVIE PLAN SETTINGS speed \(settings.speed) cap \(settings.maxCursors)")
        fflush(stdout)
        return settings
    }

    private static func exercise(_ model: EditorModel, media: URL, music: URL, directory: URL, demo: Demo?,
                                 execution: MovieExecutionSettings?) async throws -> [String: Any] {
        let original = model.project
        let originallyDirty = model.isDirty
        let scope = MovieToolScope(model: model, agent: model.movieAgent)
        scope.acceptsTools = true
        if case .manual? = demo { model.movieAgent.attachPlanDemo(scope) }
        defer {
            scope.cancelPlans()
            if case .manual? = demo { model.movieAgent.attachPlanDemo(nil) }
        }
        try require(original.clips.isEmpty && original.assets.isEmpty && model.captionBlocks.isEmpty, "A blank test project is required.")

        do {
            _ = try await scope.call("add_solid", ["start": 0, "duration": 1])
            throw MovieAgentError("A timeline edit without a plan was accepted.")
        } catch is MCPToolError {}

        let planningStarted = ContinuousClock.now
        let planID = try await begin(scope, goal: "放置 12 个镜头，切割移动，逐条加字幕和独立配乐")
        let sessionID = "session-" + UUID().uuidString.lowercased()
        let turn = 7
        func bindPlan(session: String, turn: Int) {
            MCPHandler.handleMovieNotification(["jsonrpc": "2.0", "method": "movie/plan_bound", "params": [
                "plan_id": planID, "session_id": session, "turn": turn,
            ]], scope: scope)
        }
        func card() -> MovieAgent.PlanProgress? { model.movieAgent.planCards.first { $0.id == planID } }
        bindPlan(session: "invalid-session", turn: turn)
        bindPlan(session: sessionID, turn: 0)
        try require(card()?.phase == .planning && card()?.session == nil && card()?.turn == nil,
                    "The native plan card accepted an invalid conversation binding.")
        bindPlan(session: sessionID, turn: turn)
        bindPlan(session: UUID().uuidString, turn: turn + 1)
        try require(card()?.session == sessionID && card()?.turn == turn, "The native plan card lost its original conversation binding.")
        func stage(_ name: String, _ parameters: [String: Any]) async throws -> Any {
            var args = parameters
            args["plan_id"] = planID
            return try await call(scope, name, args)
        }
        let imported = try await stage("import_media", ["paths": [media.path, music.path]]) as? [String: Any]
        let assets = imported?["imported"] as? [[String: Any]] ?? []
        guard let video = assets.first(where: { $0["kind"] as? String == "video" }),
              let audio = assets.first(where: { $0["kind"] as? String == "audio" }),
              let videoID = video["id"] as? String, let audioID = audio["id"] as? String,
              video["has_audio"] as? Bool == true, (video["duration"] as? Double ?? 0) >= 3,
              (audio["duration"] as? Double ?? 0) >= 29 else {
            throw MovieAgentError("Expected ≥3 s video with decoded audio and ≥29 s independent audio.")
        }

        var shots: [String] = []
        for i in 0..<12 {
            let placed = try await stage("add_clip", ["asset_id": videoID, "track": "V1", "start": Double(i) * 2.5,
                                                       "source_start": i == 1 ? 1.5 : 0.0, "duration": 1.5])
            guard let id = clipID(in: placed, listKey: "added", track: "V1") else {
                throw MovieAgentError("No staged video ID for placement \(i).")
            }
            shots.append(id)
        }
        let split = try await stage("split_clip", ["clip_id": shots[0], "at": 0.5])
        guard let splitID = clipID(in: split, listKey: "right", track: "V1") else { throw MovieAgentError("No split ID.") }
        _ = try await stage("move_clip", ["clip_id": splitID, "start": 1.25])
        _ = try await stage("add_title", ["text": "规划完成", "track": "V2", "start": 2.5, "duration": 1.25])

        let cues = [
            (clipID: shots[0], time: 0.18, text: "镜头从这里开始"),
            (clipID: splitID, time: 1.55, text: "切到第二段画面"),
            (clipID: shots[1], time: 2.84, text: "下一镜保持连贯"),
        ]
        let expectedCaptions = cues.map(\.text)
        var stagedCaptions: [[String: Any]] = []
        for (index, cue) in cues.enumerated() {
            let response = try await stage("set_captions", [
                "clip_ids": [cue.clipID], "size": 74.0, "position": 0.82, "highlight": false,
                "edit": [["at": cue.time, "text": cue.text]]
            ]) as? [String: Any]
            let captionTrack = response?["captions"] as? [String: Any]
            stagedCaptions = captionTrack?["captions"] as? [[String: Any]] ?? []
            try require(stagedCaptions.compactMap { $0["text"] as? String } == Array(expectedCaptions.prefix(index + 1)),
                        "Caption \(index + 1) did not appear one at a time in the draft.")
            try require(model.captionBlocks.isEmpty && model.project == original, "Staging captions changed the live timeline.")
        }

        let musicLength = 29.0, gain = -14.0, headFade = 0.8, tailFade = 1.2, trackGain = -3.0, duck = -8.0
        let musicPlaced = try await stage("add_clip", ["asset_id": audioID, "track": "A2", "start": 0, "duration": musicLength])
        guard let bgm = clipID(in: musicPlaced, listKey: "added", track: "A2"), let bgmID = UUID(uuidString: bgm) else {
            throw MovieAgentError("No independent staged BGM clip.")
        }
        _ = try await stage("set_audio", ["clip_id": bgm, "gain_db": gain, "fade_in": headFade, "fade_out": tailFade])
        _ = try await stage("set_track", ["track": "A2", "gain_db": trackGain])
        _ = try await stage("mix_audio", ["action": "duck", "track": "A2", "under": "A1", "amount_db": duck])

        let draft = try await stage("get_project", [:]) as? [String: Any]
        let draftIDs = clipIDs(in: draft)
        try require(draftIDs.count == 28, "The draft did not contain 12 linked pairs, a split pair, a title, and an independent BGM clip.")
        try require(model.project == original && model.isDirty == originallyDirty && model.captionBlocks.isEmpty,
                    "Planning touched the real project.")
        do {
            _ = try await scope.call("export", ["name": "must-not-export"])
            throw MovieAgentError("Export was accepted before the draft was applied.")
        } catch is MCPToolError {}

        let submitted = try await call(scope, "submit_edit_plan", ["plan_id": planID]) as? [String: Any]
        let planningSeconds = seconds(planningStarted.duration(to: .now))
        try require(submitted?["state"] as? String == "awaiting_confirmation", "Did not request confirmation.")
        try require(card()?.phase == .awaiting && card()?.session == sessionID && card()?.turn == turn,
                    "The approval card did not stay with its conversation turn.")
        try require(submitted?["caption_placements"] as? Int == expectedCaptions.count,
                    "The approved plan did not contain a separate drag for every subtitle block.")
        try require(model.project == original && model.isDirty == originallyDirty, "Submission touched the real project before confirmation.")
        do {
            _ = try await scope.call("apply_edit_plan", ["plan_id": planID])
            throw MovieAgentError("An MCP call could bypass the confirmation button.")
        } catch is MCPToolError {}
        var observed: [MovieExecutionProgress] = []
        let observation = model.movieAgent.$planCards.sink { cards in
            guard let card = cards.first(where: { $0.id == planID }), card.phase == .executing,
                  card.session == sessionID, card.turn == turn, let progress = card.progress else { return }
            observed.append(progress)
        }
        let interaction: Task<Void, Error>? = if execution != nil {
            Task { try await inspectLiveExecution(model, planID: planID) }
        } else {
            nil
        }
        defer {
            observation.cancel()
            interaction?.cancel()
        }
        let receipt: [String: Any]?
        let applySeconds: Double
        if case .manual(let marker)? = demo {
            try Data(planID.utf8).write(to: marker, options: .atomic)
            print("MOVIE PLAN DEMO AWAITING")
            fflush(stdout)
            (receipt, applySeconds) = try await waitForManualApproval(scope, planID: planID)
        } else {
            if demo != nil {
                print("MOVIE PLAN DEMO AWAITING")
                fflush(stdout)
                try await Task.sleep(for: .seconds(2))
            }
            let started = ContinuousClock.now
            await scope.approvePlan(planID)
            applySeconds = seconds(started.duration(to: .now))
            receipt = try await call(scope, "get_edit_plan_status", ["plan_id": planID]) as? [String: Any]
        }
        let steps = receipt?["steps"] as? Int ?? 0
        try require(receipt?["state"] as? String == "finished" && receipt?["timeline_committed"] as? Bool == true &&
                    steps > 0 && steps == (submitted?["steps"] as? Int), "The confirmed plan was not executed in full.")
        observation.cancel()
        try await interaction?.value
        let gestures = submitted?["playback_gestures"] as? Int ?? 0
        try require(gestures > 0 && !model.movieExecutionActive && card()?.phase == .finished &&
                    card()?.session == sessionID && card()?.turn == turn && card()?.steps.count == steps &&
                    card()?.progress == MovieExecutionProgress(completed: gestures, total: gestures, activities: []),
                    "The terminal card lost its conversation, progress or receipt.")
        try require(observed.first == MovieExecutionProgress(completed: 0, total: gestures, activities: []) &&
                    observed.allSatisfy { $0.total == gestures && (0...gestures).contains($0.completed) } &&
                    zip(observed, observed.dropFirst()).allSatisfy { $0.completed <= $1.completed },
                    "Execution progress did not start at zero or moved backwards.")
        let peakActivities = observed.map { $0.activities.count }.max() ?? 0
        if let execution {
            try require((1...execution.maxCursors).contains(peakActivities) &&
                        observed.contains { $0.completed > 0 && $0.completed < gestures },
                        "The live plan did not publish bounded cursor activity and intermediate progress.")
        }
        if let raw = ProcessInfo.processInfo.environment["AIYOUMOVIE_PLAN_MAX_APPLY_SECONDS"] {
            guard let limit = Double(raw), limit.isFinite && limit > 0 else { throw MovieAgentError("Invalid apply time limit.") }
            try require(applySeconds <= limit, "Apply took \(applySeconds) s, above the supplied \(limit) s limit.")
        }

        let live = try await call(scope, "get_project", [:]) as? [String: Any]
        try require(snapshot(live).isEqual(snapshot(draft)), "Live timeline or settings diverged from the approved draft.")
        try require(clipIDs(in: live) == draftIDs && model.project.assets.count == 2 && model.project.clips.count == draftIDs.count,
                    "Final project differs from the plan.")
        try require(model.project.clips.contains { $0.id.uuidString == splitID && near($0.start, 1.25) },
                    "The dependent split/move targeted the wrong clip.")
        try require(model.project.clips.contains { $0.kind == .text && $0.text.string == "规划完成" }, "The title was not committed.")

        let blocks = model.captionBlocks
        try require(blocks.map(\.text) == expectedCaptions &&
                    zip(blocks, stagedCaptions).allSatisfy { block, planned in
                        near(block.start, planned["start"] as? Double ?? -1) && near(block.end, planned["end"] as? Double ?? -1)
                    }, "Committed caption text or timing diverged from the staged blocks.")
        let voices = model.project.audioTracks[0], bed = model.project.audioTracks[1]
        guard let musicClip = model.project.clip(bgmID) else { throw MovieAgentError("The BGM clip was not committed.") }
        try require(musicClip.assetID?.uuidString == audioID && musicClip.kind == .audio && musicClip.trackID == bed.id &&
                    musicClip.linkID == nil && musicClip.captioned != true, "BGM did not stay independent on its audio track.")
        try require(near(musicClip.gainDB, gain) && near(musicClip.fadeIn, headFade) && near(musicClip.fadeOut, tailFade) &&
                    near(bed.gainDB, trackGain) && bed.duckUnder == voices.id && near(bed.duckDB, duck),
                    "Clip volume, fades, track level or ducking were not committed.")
        let composition = try await verifyComposition(model, expectedCaptions: expectedCaptions, voice: voices.id,
                                                      music: bed.id, musicDuration: musicClip.duration)
        let clipCount = model.project.clips.count

        if demo != nil {
            model.seek(to: 0.18)
            print("MOVIE PLAN DEMO READY")
            fflush(stdout)
            try await Task.sleep(for: .seconds(10))
        }

        let scratch = media.deletingLastPathComponent()
        let savedURL = scratch.appendingPathComponent("caption-proof.room")
        model.saveForTest(to: savedURL)
        let portable = try Data(contentsOf: savedURL)
        let document = try JSONDecoder().decode(SavedDocument.self, from: portable)
        try require(document.portableCaptions == blocks.map(PortableCaption.init) && document.portableCaptionsIncomplete == nil,
                    "The native document did not contain its corrected, timed captions.")
        try portable.write(to: directory.appendingPathComponent("portable-review.room"), options: .atomic)

        try await verifyHistoryAndExportOwnership(scope, model: model, scratch: scratch)
        model.undo()
        var undone = model.project
        undone.assets = original.assets // Native undo retains imported library items by design.
        try require(undone == original && model.captionBlocks.isEmpty, "One Undo did not remove the editing batch and mixer changes.")

        let beforeCancel = model.project
        let discarded = try await begin(scope, goal: "验证取消草案")
        _ = try await scope.call("add_solid", ["plan_id": discarded, "duration": 2])
        scope.cancelPlans()
        try require(model.project == beforeCancel, "Cancelling a draft changed the live project.")

        let outdated = try await begin(scope, goal: "验证保护新的人工修改")
        _ = try await scope.call("add_solid", ["plan_id": outdated, "duration": 2])
        _ = try await scope.call("submit_edit_plan", ["plan_id": outdated])
        model.mutate { $0.width = 1600 }
        await scope.approvePlan(outdated)
        let failed = try await call(scope, "get_edit_plan_status", ["plan_id": outdated]) as? [String: Any]
        try require(failed?["state"] as? String == "failed", "A stale draft was not rejected.")
        try require(model.project.width == 1600 && model.project.clips.isEmpty, "The newer project was modified.")

        let interrupted = try await verifyInterruptedPlanning(scope, model: model)
        try require(card()?.phase == .finished && card()?.session == sessionID && card()?.turn == turn,
                    "Starting and finishing a later plan removed the earlier receipt from its turn.")
        var executionResult: [String: Any] = ["gestureCount": gestures, "progressUpdates": observed.count,
                                               "peakReportedActivities": peakActivities, "cardBoundThroughReceipt": true]
        if let execution {
            executionResult["speed"] = execution.speed
            executionResult["workerCap"] = execution.maxCursors
            executionResult["viewControlsDuringExecution"] = true
            executionResult["editAndUndoBlockedDuringExecution"] = true
        }
        return ["passed": true, "stagedSteps": steps, "liveClips": clipCount,
                "captionPlacements": submitted?["caption_placements"] ?? 0,
                "planningSeconds": planningSeconds, "applySeconds": applySeconds,
                "beforeApprovalUnchanged": true, "stagedEqualsExecuted": true, "singleUndo": true,
                "captionBlocks": stagedCaptions, "captionSource": "deterministic scratch transcript",
                "bgm": ["track": "A2", "gainDB": gain, "trackGainDB": trackGain, "fadeIn": headFade, "fadeOut": tailFade, "duckDB": duck],
                "composition": composition, "cancelledDraft": true, "conflictRejected": true, "execution": executionResult,
                "confirmedTimelineHistory": true, "draftHistory": true, "ownedExportCancel": true,
                "timelineUnlockedWhileExporting": true, "portableCaptionCueCount": document.portableCaptions?.count ?? 0,
                "interruptedPlanning": interrupted]
    }

    private static func verifyHistoryAndExportOwnership(_ scope: MovieToolScope, model: EditorModel, scratch: URL) async throws {
        let committed = model.project
        let committedIDs = Set(committed.clips.map { $0.id.uuidString })
        for target in ["draft", "timeline"] {
            do {
                _ = try await scope.call("history", ["action": "undo", "target": target])
                throw MovieAgentError("History was accepted without a plan.")
            } catch is MCPToolError {}
        }
        try require(model.project == committed, "Unconfirmed history changed the timeline.")

        let draft = try await begin(scope, goal: "Draft history")
        let args = ["plan_id": draft]
        _ = try await scope.call("add_solid", ["plan_id": draft, "track": "V1", "start": 33, "duration": 1])
        _ = try await scope.call("history", ["plan_id": draft, "action": "undo"])
        let undone = try await call(scope, "get_project", args) as? [String: Any]
        try require(clipIDs(in: undone) == committedIDs, "Draft undo changed the wrong timeline.")
        _ = try await scope.call("history", ["plan_id": draft, "action": "redo"])
        let redone = try await call(scope, "get_project", args) as? [String: Any]
        try require(clipIDs(in: redone).count == committedIDs.count + 1 && model.project == committed,
                    "Draft redo escaped to the live timeline.")
        _ = try await scope.call("discard_edit_plan", args)

        for action in ["undo", "redo"] {
            let plan = try await begin(scope, goal: "\(action) real timeline")
            let original = model.project
            let intended = model.timelineHistoryTarget(redo: action == "redo")?.clips
            _ = try await scope.call("history", ["plan_id": plan, "action": action, "target": "timeline"])
            _ = try await scope.call("submit_edit_plan", ["plan_id": plan])
            try require(model.project == original, "A history draft changed the timeline before approval.")
            await scope.approvePlan(plan)
            try require(model.project.clips == intended, "Approved timeline history did not apply the requested action.")
        }
        try require(model.project.clips == committed.clips, "Confirmed Undo then Redo did not restore the timeline.")

        var settings = ExportSettings()
        settings.height = 1080
        let manualURL = scratch.appendingPathComponent("manual-review.mp4")
        let manualID = model.exports.add(project: model.project, media: model.media, settings: settings, url: manualURL)
        defer { model.exports.cancel(manualID) }
        let plan = try await begin(scope, goal: "Owned export waiting and cancellation")
        do {
            _ = try await scope.call("cancel_export", ["plan_id": plan, "file": manualURL.path])
            throw MovieAgentError("The Agent could queue cancellation of a hand-started export.")
        } catch is MCPToolError {}
        _ = try await scope.call("export", ["plan_id": plan, "name": "owned-review", "wait": true])
        _ = try await scope.call("submit_edit_plan", ["plan_id": plan])
        let execution = Task { @MainActor in await scope.approvePlan(plan) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let owner = ExportQueue.AgentOwner(scope: scope.token, plan: plan)
        while ContinuousClock.now < deadline,
              model.movieExecutionActive || !model.exports.items.contains(where: { $0.agentOwner == owner }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let job = model.exports.items.first(where: { $0.agentOwner == owner }),
              !model.movieExecutionActive, scope.runningTool else {
            scope.cancelPlan(plan)
            await execution.value
            throw MovieAgentError("A queued Agent export kept the real timeline locked.")
        }
        scope.cancelPlan(plan)
        await execution.value
        let manual = model.exports.items.first { $0.id == manualID }
        try require(manual != nil && manual?.status != .cancelled, "Stopping the plan cancelled the hand-started export.")
        try require(model.exports.items.first { $0.id == job.id }?.status == .cancelled,
                    "Stopping the plan did not cancel its own queued export.")
    }

    private static func inspectLiveExecution(_ model: EditorModel, planID: String) async throws {
        while true {
            if model.movieExecutionActive, model.canUndo, model.project.clips.contains(where: { $0.kind == .video }) {
                break
            }
            let phase = model.movieAgent.planCards.first(where: { $0.id == planID })?.phase
            try require(phase == .awaiting || phase == .executing, "No partially applied timeline was visible during execution.")
            try await Task.sleep(for: .milliseconds(20))
        }
        let before = model.project
        let wasDirty = model.isDirty
        try require([ShortcutAction.playPause, .goToStart, .zoomIn].allSatisfy { MovieExecutionInput.allows($0) } &&
                    [ShortcutAction.delete, .split, .undo, .redo].allSatisfy { !MovieExecutionInput.allows($0) },
                    "Shared-view shortcuts and editing shortcuts were not handled separately.")

        let priorInteraction = model.movieExecutionViewInteraction
        model.seek(to: 0)
        model.play()
        try require(model.isPlaying, "The preview could not start playback while the plan was applying.")
        model.pause()
        try require(!model.isPlaying, "The preview could not pause while the plan was applying.")
        let time = before.snapFrame(0.25)
        model.seek(to: time)
        try require(near(model.playhead, time), "The playhead could not seek while the plan was applying.")
        let priorZoom = model.view.pps
        model.zoom(by: priorZoom >= TimelineViewState.maxPPS ? 0.75 : 1.25)
        try require(model.view.pps != priorZoom && model.movieExecutionViewInteraction > priorInteraction,
                    "Timeline zoom or the user-navigation timestamp did not change during execution.")

        var enteredEdit = false
        model.mutate { _ in enteredEdit = true }
        model.live { _ in enteredEdit = true }
        model.discardLive()
        model.undo()
        model.redo()
        try require(!enteredEdit && model.project == before && model.isDirty == wasDirty && model.canUndo,
                    "A direct edit or undo changed the partially applied timeline.")
    }

    private static func verifyInterruptedPlanning(_ scope: MovieToolScope, model: EditorModel) async throws -> [String: Any] {
        let base = model.project
        let originalDirty = model.isDirty
        let plan = try await begin(scope, goal: "验证供应商中断后保留和续排")
        let args = ["plan_id": plan]
        _ = try await scope.call("add_solid", ["plan_id": plan, "track": "V1", "start": 0, "duration": 1])

        func status(_ id: String) async throws -> [String: Any] {
            try await call(scope, "get_edit_plan_status", ["plan_id": id]) as? [String: Any] ?? [:]
        }
        func ended(_ kind: String, _ ids: [String], code: String? = nil) {
            var params: [String: Any] = ["kind": kind, "plan_ids": ids]
            if let code { params["code"] = code }
            MCPHandler.handleMovieNotification(["jsonrpc": "2.0", "method": "movie/turn_ended", "params": params],
                                               scope: scope)
        }

        ended("failed", ["not-a-plan-id"], code: "CONTENT_REFUSED")
        ended("failed", [String(repeating: "0", count: 32)], code: "CONTENT_REFUSED")
        let unaffected = try await status(plan)
        try require(unaffected["state"] as? String == "planning", "An invalid or unrelated terminal event interrupted the plan.")

        ended("failed", [plan], code: "CONTENT_REFUSED")
        let interrupted = try await status(plan)
        let staged = try await call(scope, "get_project", args) as? [String: Any]
        let retained = clipIDs(in: staged)
        let visible = model.movieAgent.planProgress
        try require(interrupted["state"] as? String == "interrupted" && interrupted["steps"] as? Int == 1 &&
                    visible?.id == plan && visible?.phase.rawValue == "interrupted" && visible?.steps.count == 1 &&
                    retained.count == 1 && model.project == base && model.isDirty == originalDirty,
                    "Provider interruption did not preserve an inspectable draft without applying it.")
        for tool in ["resume_edit_plan", "submit_edit_plan"] {
            do {
                _ = try await scope.call(tool, args)
                throw MovieAgentError("The interrupted plan accepted \(tool) before a native resume request.")
            } catch is MCPToolError {}
        }
        await scope.approvePlan(plan)
        let stillInterrupted = try await status(plan)
        try require(stillInterrupted["state"] as? String == "interrupted" && model.project == base, "Approval bypassed resume and submission.")

        let separate = try await begin(scope, goal: "验证新草案与保留草案隔离")
        let empty = try await call(scope, "get_project", ["plan_id": separate]) as? [String: Any]
        try require(separate != plan && clipIDs(in: empty) == Set(base.clips.map { $0.id.uuidString }),
                    "A new draft inherited unapproved changes from the interrupted one.")
        _ = try await scope.call("add_solid", ["plan_id": separate, "track": "V1", "start": 3, "duration": 1])
        ended("finished", [separate])
        let unfinishedSuccess = try await status(separate)
        let preserved = try await call(scope, "get_project", args) as? [String: Any]
        try require(unfinishedSuccess["state"] as? String == "interrupted" && clipIDs(in: preserved) == retained && model.project == base,
                    "An unfinished successful turn or a separate draft disturbed the retained plan.")
        _ = try await scope.call("discard_edit_plan", ["plan_id": separate])

        try require(scope.armPlanResume(plan), "The editor could not arm the preserved draft for resume.")
        let resumed = try await call(scope, "resume_edit_plan", args) as? [String: Any]
        try require(resumed?["state"] as? String == "planning" && resumed?["plan_id"] as? String == plan &&
                    resumed?["steps"] as? Int == 1, "Resume replaced the draft or lost its first step.")
        _ = try await scope.call("add_solid", ["plan_id": plan, "track": "V1", "start": 2, "duration": 1])
        let resumedDraft = try await call(scope, "get_project", args) as? [String: Any]
        let resumedIDs = clipIDs(in: resumedDraft)
        try require(resumedIDs.count == 2 && retained.isSubset(of: resumedIDs) && model.project == base,
                    "The resumed draft did not retain its original edit and stage the next edit in isolation.")

        let submitted = try await call(scope, "submit_edit_plan", args) as? [String: Any]
        ended("finished", [plan])
        ended("failed", [plan], code: "CONTENT_REFUSED")
        let stillAwaiting = try await status(plan)
        try require(submitted?["state"] as? String == "awaiting_confirmation" &&
                    stillAwaiting["state"] as? String == "awaiting_confirmation" && model.project == base,
                    "A terminal event hid or applied a draft already waiting for approval.")
        await scope.approvePlan(plan)
        let approved = try await status(plan)
        let applied = try await call(scope, "get_project", [:]) as? [String: Any]
        try require(approved["state"] as? String == "finished" && approved["timeline_committed"] as? Bool == true &&
                    clipIDs(in: applied) == resumedIDs, "The explicitly approved resumed plan did not commit its original and new edits.")
        model.undo()
        try require(model.project == base, "The approved resumed plan could not be undone in one step.")

        return ["wrongTerminalIgnored": true, "retainedSteps": 1, "separateDraft": true,
                "resumedSamePlan": true, "approvedSteps": 2, "singleUndo": true]
    }

    private static func waitForManualApproval(_ scope: MovieToolScope, planID: String) async throws -> ([String: Any], Double) {
        let confirmationDeadline = ContinuousClock.now.advanced(by: .seconds(150))
        var priorPoll = ContinuousClock.now
        var executionStart: ContinuousClock.Instant?
        while true {
            let now = ContinuousClock.now
            let result = try await call(scope, "get_edit_plan_status", ["plan_id": planID]) as? [String: Any] ?? [:]
            switch result["state"] as? String {
            case "executing":
                if executionStart == nil { executionStart = priorPoll }
            case "finished", "failed":
                return (result, seconds((executionStart ?? priorPoll).duration(to: now)))
            default:
                if executionStart == nil, now >= confirmationDeadline {
                    throw MovieAgentError("No approval was received from the demo drawer.")
                }
            }
            priorPoll = now
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func verifyComposition(_ model: EditorModel, expectedCaptions: [String], voice: UUID,
                                          music: UUID, musicDuration: Double) async throws -> [String: Any] {
        guard let timeline = CompositionBuilder.build(project: model.project, media: model.media,
                                                       renderSize: CGSize(width: 640, height: 360)),
              timeline.hasAudio, let voiceTrack = timeline.audioTracks[voice], let musicTrack = timeline.audioTracks[music],
              voiceTrack != musicTrack,
              let mix = timeline.audioMix?.inputParameters.first(where: { $0.trackID == musicTrack }),
              let instructions = timeline.videoComposition.instructions.first as? TimelineInstruction else {
            throw MovieAgentError("The real composition omitted a caption or mixer track.")
        }
        try require(instructions.captions.map { $0.words.joined(separator: " ") } == expectedCaptions,
                    "The compositor did not receive the three approved captions.")
        let audio = try await timeline.composition.loadTracks(withMediaType: .audio)
        let withMedia = Set(audio.compactMap { track -> CMPersistentTrackID? in
            guard let track = track as? AVCompositionTrack, track.segments.contains(where: { !$0.isEmpty }) else { return nil }
            return track.trackID
        })
        try require(withMedia.contains(voiceTrack) && withMedia.contains(musicTrack), "A mixer track had no inserted audio media.")

        func ramp(at time: Double) throws -> [Float] {
            var from: Float = 0, to: Float = 0
            let found = mix.getVolumeRamp(for: CompositionBuilder.time(time), startVolume: &from, endVolume: &to, timeRange: nil)
            try require(found, "The actual BGM mix lacked a volume ramp at \(time)s.")
            return [from, to]
        }
        let fadeIn = try ramp(at: 0.01)
        let fadeOut = try ramp(at: musicDuration - 0.01)
        try require(fadeIn[0] < fadeIn[1] && fadeOut[0] > fadeOut[1], "The audio composition did not render rising/falling BGM ramps.")
        return ["audioTracksWithMedia": withMedia.count, "renderCaptionCount": instructions.captions.count,
                "fadeInRamp": fadeIn, "fadeOutRamp": fadeOut]
    }

    private static func begin(_ scope: MovieToolScope, goal: String) async throws -> String {
        guard let result = try await call(scope, "begin_edit_plan", ["goal": goal]) as? [String: Any],
              let planID = result["plan_id"] as? String else { throw MovieAgentError("No plan ID.") }
        return planID
    }

    private static func call(_ scope: MovieToolScope, _ name: String, _ args: [String: Any]) async throws -> Any {
        let output = try await scope.call(name, args)
        guard let text = output.first?["text"] as? String else { throw MovieAgentError("No result from \(name).") }
        return try JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    private static func clipID(in value: Any, listKey: String, track: String) -> String? {
        let values = (value as? [String: Any])?[listKey] as? [[String: Any]]
        return values?.first(where: { $0["track"] as? String == track })?["id"] as? String
    }

    private static func clipIDs(in value: [String: Any]?) -> Set<String> {
        Set((value?["clips"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
    }

    private static func snapshot(_ value: [String: Any]?) -> NSDictionary {
        let keys = ["sequence", "tracks", "clips", "markers", "in_out", "captions"]
        return NSDictionary(dictionary: Dictionary(uniqueKeysWithValues: keys.map { ($0, value?[$0] ?? NSNull()) }))
    }

    private static func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.02 }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func require(_ condition: Bool, _ detail: String) throws {
        if !condition { throw MovieAgentError(detail) }
    }
}
