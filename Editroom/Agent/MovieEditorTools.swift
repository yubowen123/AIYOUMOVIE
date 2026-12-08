import AppKit
import Foundation

@MainActor
enum MovieEditorTools {
    private static let string = ["type": "string"]
    private static let number = ["type": "number"]
    private static let strings: [String: Any] = ["type": "array", "items": string]

    static var definitions: [[String: Any]] {
        [
            tool("save_project", "Save the current project. For the first save or Save As, use an absolute .room path supplied by the user.", ["path": string]),
            tool("remove_track", "Remove a track and its clips. One video and one audio track must remain.", ["track": string], ["track"]),
            tool("close_gaps", "Ripple-close gaps on specified unlocked tracks (all unlocked tracks if omitted).", ["tracks": strings]),
            tool("mix_audio", "Normalize indexed clips to a similar level, or duck an audio track under another voice track.", [
                "action": ["type": "string", "enum": ["normalize", "duck", "unduck"]],
                "clip_ids": strings, "track": string, "under": string, "amount_db": number
            ], ["action"]),
            tool("media_library", "Remove assets from this library, relink a missing asset to a different file, or rescan linked folders. Remove never deletes source files.", [
                "action": ["type": "string", "enum": ["remove", "relink", "rescan"]],
                "asset_ids": strings, "asset_id": string, "path": string
            ], ["action"]),
            tool("review_timeline", "Read selection, select clips, fit the timeline, zoom by a factor, or step one frame.", [
                "action": ["type": "string", "enum": ["read", "select", "fit", "zoom", "next_frame", "previous_frame"]],
                "clip_ids": strings, "factor": number
            ], ["action"]),
            tool("search_audio_library", "Search licensed music and effects by title, mood or keyword. Catalog and downloaded work offline; Commons makes a keyless public search. Read license and attribution for the chosen result.", [
                "query": string,
                "kind": ["type": "string", "enum": ["bgm", "sfx"]],
                "source": ["type": "string", "enum": ["catalog", "commons", "downloaded"]],
                "limit": ["type": "integer", "minimum": 1, "maximum": 60]
            ], readOnly: true),
            tool("import_audio_asset", "Prepare a licensed track from search_audio_library for this draft. Return an asset_id to use with add_clip. The project library changes only after native confirmation.", ["audio_id": string], ["audio_id"]),
            tool("cancel_export", "Stage cancellation of an active export created by an approved plan in this Agent workbench.", ["file": string], ["file"])
        ]
    }

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any],
                             _ required: [String] = [], readOnly: Bool = false) -> [String: Any] {
        var definition: [String: Any] = [
            "name": name, "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false] as [String: Any]
        ]
        if readOnly { definition["annotations"] = ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": true] }
        return definition
    }

    static func call(_ name: String, _ args: [String: Any], model: EditorModel, draft: MCPDraft?) async throws -> [[String: Any]]? {
        guard let scope = MovieToolScope.current else { return nil }
        let project = draft?.project ?? model.project
        func stage(_ edits: [MagicEdit]) throws {
            guard let draft else { throw MCPToolError("需要正在规划的剪辑草案。") }
            guard scope.isDraftCurrent(draft) else { throw CancellationError() }
            draft.apply(edits)
        }
        switch name {
        case "search_audio_library":
            let words = String((args["query"] as? String ?? "").prefix(120))
            let kind = (args["kind"] as? String).flatMap(MovieAudioAsset.Kind.init(rawValue:))
            let source = (args["source"] as? String).flatMap(MovieAudioLibrary.Source.init(rawValue:)) ?? .catalog
            let library = MovieAudioLibrary.shared
            do {
                let matches = try await library.search(words, kind: kind, source: source, limit: args["limit"] as? Int ?? 16)
                let saved = Set(await library.library().map { $0.asset.id })
                return try json(["results": matches.map { entry -> [String: Any] in
                    var result: [String: Any] = [
                        "audio_id": entry.id, "kind": entry.kind.rawValue, "title": entry.displayTitle,
                        "category": entry.category, "tags": entry.tags, "source": entry.source,
                        "source_url": entry.sourceURL.absoluteString, "author": entry.author,
                        "license": entry.license, "license_url": entry.licenseURL.absoluteString,
                        "attribution": entry.creditText, "downloaded": saved.contains(entry.id)
                    ]
                    if let duration = entry.duration { result["duration"] = duration }
                    return result
                }])
            } catch let error as MovieAudioLibrary.Failure { throw MCPToolError(error.localizedDescription) }
        case "import_audio_asset":
            guard let draft, scope.isDraftCurrent(draft), let id = args["audio_id"] as? String,
                  let audio = await MovieAudioLibrary.shared.find(id) else {
                throw MCPToolError("请在当前剪辑草案中使用音频搜索返回的 audio_id。")
            }
            do {
                let path = try await MovieAudioLibrary.shared.download(audio)
                guard scope.isDraftCurrent(draft) else { throw CancellationError() }
                let result = try await model.stageMediaImport([path], in: draft, scope: scope)
                guard let asset = result.assets.first else { throw MCPToolError("无法将下载的音频加入草案。") }
                return try json(["audio_id": audio.id, "asset_id": asset.id.uuidString, "title": audio.displayTitle,
                                 "duration": asset.duration, "license": audio.license,
                                 "license_url": audio.licenseURL.absoluteString, "source_url": audio.sourceURL.absoluteString,
                                 "author": audio.author, "attribution": audio.creditText, "planned": true])
            } catch let error as MovieAudioLibrary.Failure { throw MCPToolError(error.localizedDescription) }
        case "save_project":
            let target = try args["path"].map { try fileURL($0, extension: "room") }
            guard target != nil || model.fileURL != nil else { throw MCPToolError("首次保存需要用户指定绝对 .room 路径。") }
            try await scope.cue(.delivery, "agentButton", "保存工程")
            return try json(["file": model.saveFromAgent(to: target).path])
        case "remove_track":
            let track = try trackID(args["track"], project)
            let video = project.videoTracks.contains { $0.id == track }
            guard project.tracks(video ? .video : .audio).count > 1, !project.isLocked(track) else {
                throw MCPToolError("至少保留一条同类轨道，锁定轨道需先解锁。")
            }
            try stage([.change(nil, "移除轨道") { $0.removeTrack(track) }])
            return try json(["removed": track.uuidString])
        case "close_gaps":
            let tracks = try (args["tracks"] as? [String]).map { names in try names.map { try trackID($0, project) } }
                ?? (project.videoTracks + project.audioTracks).map(\.id)
            let unlocked = tracks.filter { !project.isLocked($0) }
            guard !unlocked.isEmpty else { throw MCPToolError("没有可修改的轨道。") }
            try stage([.change(nil, "波纹收拢") { p in
                for track in unlocked { p.closeAllGaps(on: track) }
            }])
            return try json(["duration": (draft?.project ?? model.project).duration])
        case "mix_audio":
            switch args["action"] as? String {
            case "normalize":
                let selected = try ids(args["clip_ids"], required: false)
                let clips = project.clips.filter {
                    $0.kind == .audio && !project.isLocked($0.trackID) && (selected.isEmpty || selected.contains($0.id))
                }
                let gains = model.levelGains(of: clips)
                let edits: [MagicEdit] = clips.compactMap { clip in
                    gains[clip.id].map { .gain(clip.id, from: clip.gainDB, to: $0) }
                }
                guard !edits.isEmpty else { throw MCPToolError("没有可用的音频波形。") }
                try stage(edits)
                return try json(["adjusted": edits.count])
            case "duck", "unduck":
                let track = try trackID(args["track"], project, audioOnly: true)
                let duck = args["action"] as? String == "duck"
                let voice = try duck ? trackID(args["under"], project, audioOnly: true) : nil
                guard track != voice, !project.isLocked(track) else { throw MCPToolError("需要不同的两条音轨，且目标轨道必须解锁。") }
                let amount = (args["amount_db"] as? Double ?? -12).clamped(to: -60...0)
                try stage([.change(nil, duck ? "设置人声压低" : "关闭人声压低") { project in
                    project.updateTrack(track) { item in
                        item.duckUnder = voice
                        if voice != nil { item.duckDB = amount }
                    }
                }])
                return try json(["ducking": duck])
            default: throw MCPToolError("action 应为 normalize、duck 或 unduck。")
            }
        case "media_library":
            switch args["action"] as? String {
            case "remove":
                let selected = try ids(args["asset_ids"])
                guard selected.allSatisfy({ project.asset($0) != nil }) else { throw MCPToolError("素材 ID 在当前工程中不存在。") }
                try stage([.change(nil, "从素材库移除") { project in
                    let hidden = project.assets.filter { selected.contains($0.id) && project.linkedFolder(holding: $0.path) != nil }.map(\.path)
                    if !hidden.isEmpty { project.hiddenMedia = (project.hiddenMedia ?? []) + hidden }
                    project.clips.removeAll { $0.assetID.map(selected.contains) == true }
                    project.assets.removeAll { selected.contains($0.id) }
                    project.pruneFolders()
                }])
                return try json(["removed": selected.count])
            case "relink":
                guard draft == nil else { throw MCPToolError("重连素材是准备步骤，请在开始规划前完成。") }
                guard let raw = args["asset_id"] as? String, let id = UUID(uuidString: raw), project.asset(id) != nil else {
                    throw MCPToolError("素材 ID 在当前工程中不存在。")
                }
                let source = try fileURL(args["path"])
                guard FileManager.default.fileExists(atPath: source.path) else { throw MCPToolError("目标文件不存在。") }
                try await scope.cue(.media, "libraryList", "重新链接素材")
                guard await model.relink(id, to: source) else { throw MCPToolError("重新链接失败。") }
                return try json(["asset_id": id.uuidString, "file": source.path])
            case "rescan":
                guard draft == nil else { throw MCPToolError("同步目录是准备步骤，请在开始规划前完成。") }
                try await scope.cue(.media, "library", "同步链接目录")
                await model.syncFolders()
                return try json(["assets": model.project.assets.count])
            default: throw MCPToolError("action 应为 remove、relink 或 rescan。")
            }
        case "review_timeline":
            switch args["action"] as? String {
            case "read": break
            case "select":
                let selected = try ids(args["clip_ids"], required: false)
                guard selected.allSatisfy({ project.clip($0) != nil }) else { throw MCPToolError("片段 ID 在当前时间线中不存在。") }
                try await scope.cue(.cut, "agentTimeline", "选择时间线片段")
                model.selection = selected
            case "fit":
                try await scope.cue(.cut, "agentTimeline", "适合窗口")
                model.zoomToFit()
            case "zoom":
                guard let factor = args["factor"] as? Double, (0.1...10).contains(factor) else {
                    throw MCPToolError("factor 应在 0.1 至 10 之间。")
                }
                try await scope.cue(.cut, "agentTimeline", "缩放时间线")
                model.zoom(by: factor)
            case "next_frame", "previous_frame":
                try await scope.cue(.cut, "agentTimeline", "逐帧浏览")
                model.step(frames: args["action"] as? String == "next_frame" ? 1 : -1)
            default: throw MCPToolError("未知时间线操作。")
            }
            return try json(["selected": model.selection.map(\.uuidString).sorted(), "playhead": model.playhead])
        case "cancel_export":
            guard scope.exportOwner != nil, let path = args["file"] as? String,
                  let job = scope.activeAgentExport(named: path) else {
                throw MCPToolError("只能取消此工作台中由已确认计划创建的导出。")
            }
            try await scope.cue(.delivery, "agentExport", "取消导出")
            model.exports.cancel(job.id)
            return try json(["file": path, "status": "cancellation_requested"])
        default: return nil
        }
    }

    private static func trackID(_ value: Any?, _ project: Project, audioOnly: Bool = false) throws -> UUID {
        guard let name = (value as? String)?.uppercased(), let prefix = name.first,
              prefix == "A" || (!audioOnly && prefix == "V"), let index = Int(name.dropFirst()), index > 0 else {
            throw MCPToolError("轨道名应为 A1、V1 等，或对应的有效序号。")
        }
        let tracks = project.tracks(prefix == "A" ? .audio : .video)
        guard index <= tracks.count else { throw MCPToolError("轨道 \(name) 不存在。") }
        return tracks[index - 1].id
    }

    private static func fileURL(_ value: Any?, extension ext: String? = nil) throws -> URL {
        guard let path = value as? String, path.hasPrefix("/") else { throw MCPToolError("需要绝对文件路径。") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let ext, url.pathExtension.lowercased() != ext { throw MCPToolError("需要 .\(ext) 文件。") }
        return url
    }

    private static func ids(_ raw: Any?, required: Bool = true) throws -> Set<UUID> {
        if raw == nil, !required { return [] }
        guard let values = raw as? [String], !required || !values.isEmpty else { throw MCPToolError("需要 ID 列表。") }
        let parsed = values.compactMap(UUID.init(uuidString:))
        guard parsed.count == values.count else { throw MCPToolError("ID 格式无效。") }
        return Set(parsed)
    }

    private static func json(_ value: [String: Any]) throws -> [[String: Any]] {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return [["type": "text", "text": String(decoding: data, as: UTF8.self)]]
    }
}
