import Foundation

@MainActor
enum MovieEditPlans {
    static let instructions = """
    AIYOUMOVIE is a local video editor. Times are in seconds. Inspect the current project and media first.
    For any edit, import, save or export request, open one draft with begin_edit_plan, then put its plan_id
    on every planned operation and on reads of the draft. Reuse provisional IDs for dependent steps.
    Plan all requested edits and any requested save/export before submitting the draft once with
    submit_edit_plan. The draft remains invisible until the person explicitly clicks Execute in AIYOUMOVIE.
    That native button starts all edits together and then delivers requested outputs. Tool calls cannot approve.
    Use history with target "draft" to undo or redo planned work. For the published timeline, stage history
    with target "timeline" as the sole step in a new plan, then submit for native confirmation.
    For music and effects, search_audio_library returns licensed choices. Use import_audio_asset with the
    chosen audio_id and the plan_id, then pass its asset_id to add_clip. Keep the source credit for CC BY.
    Reply with the plan summary and tell the person where to confirm. Do not claim it has run at submission.
    get_edit_plan_status reads completed results. If asked only to plan, do not execute; respect the DSH
    plan-mode review workflow. Use discard_edit_plan to abandon a draft.
    If the user requests to continue a specific interrupted draft, call resume_edit_plan with the same
    plan_id after they enable it in the drawer. Read that draft with get_project and review what is
    complete before filling gaps. Never silently create a replacement draft or resume from a turn
    failure without a new user request.
    """

    static let changes: Set<String> = [
        "add_clip", "add_title", "move_clip", "trim_clip", "set_speed", "set_speed_ramp",
        "set_captions", "split_clip", "delete_clips", "set_grade", "set_audio", "set_transition",
        "add_track", "set_sequence", "set_marker", "delete_markers", "set_in_out", "set_transform",
        "set_title_style", "freeze_frame", "reverse_clip", "detach_audio", "duplicate_clip",
        "set_track", "add_solid", "set_solid_color", "remove_track", "close_gaps", "mix_audio",
        "import_media", "download_media", "import_audio_asset", "save_project", "export", "history", "cancel_export"
    ]

    static let draftTools: Set<String> = [
        "get_project", "list_media", "import_media", "download_media", "analyze_media", "look_at_media",
        "get_transcript", "get_frame", "search_media", "list_looks", "playback", "media_library"
    ]

    private static let planID = ["type": "string", "description": "Draft ID returned by begin_edit_plan."]

    static var definitions: [[String: Any]] {
        let editor = MCPTools.definitions.filter { tool in !["save_project", "auto_edit"].contains(tool["name"] as? String ?? "") } + MovieEditorTools.definitions
        let configured = editor.map { original -> [String: Any] in
            guard let name = original["name"] as? String, changes.contains(name) || draftTools.contains(name),
                  var schema = original["inputSchema"] as? [String: Any] else { return original }
            var tool = original
            var properties = schema["properties"] as? [String: Any] ?? [:]
            properties["plan_id"] = planID
            if name == "history" {
                properties["target"] = ["type": "string", "enum": ["draft", "timeline"],
                                        "description": "Draft is the default. Timeline requires its own approved plan."]
            }
            schema["properties"] = properties
            if changes.contains(name) {
                var required = schema["required"] as? [String] ?? []
                required.append("plan_id")
                schema["required"] = required
                tool["description"] = "Stage in an edit plan. " + (tool["description"] as? String ?? "")
                tool["annotations"] = ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]
            } else if name == "import_media" || name == "download_media" || name == "media_library" {
                tool["description"] = (tool["description"] as? String ?? "") + " For a timeline edit, use your plan_id to stage the asset changes."
            }
            tool["inputSchema"] = schema
            return tool
        }
        return [
            tool("begin_edit_plan", "Prepare a complete timeline edit on an invisible project draft. Use the returned ID to stage all changes before applying once.", [
                "goal": ["type": "string", "description": "A short summary of the editing request."]
            ], required: ["goal"], readOnly: true),
            tool("submit_edit_plan", "Present all staged edits and outputs to the person for confirmation. This never executes. Only the application's Execute button can approve it.", [
                "plan_id": planID
            ], required: ["plan_id"], readOnly: true),
            tool("resume_edit_plan", "Continue a preserved interrupted draft when the person has requested it and enabled resume in the editor drawer. Read the draft before continuing. This never submits or executes.", [
                "plan_id": planID
            ], required: ["plan_id"], readOnly: true),
            tool("get_edit_plan_status", "Read approval status and the latest confirmed result, including saved and exported files.", [
                "plan_id": planID
            ], required: ["plan_id"], readOnly: true),
            tool("discard_edit_plan", "Abandon a staged draft without changing the live timeline.", [
                "plan_id": planID
            ], required: ["plan_id"], readOnly: true)
        ] + configured
    }

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any],
                             required: [String], readOnly: Bool) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false] as [String: Any],
            "annotations": ["readOnlyHint": readOnly, "destructiveHint": false, "openWorldHint": false]
        ]
    }
}
