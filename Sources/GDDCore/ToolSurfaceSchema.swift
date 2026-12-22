import Foundation

public struct MCPToolDefinition: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

extension Tools {
    private static let strOrObjItems: JSONValue = .object([
        "anyOf": .array([.object(["type": .string("string")]), .object(["type": .string("object")])])
    ])
    private static let strOrBoolAnyOf: [JSONValue] = [
        .object(["type": .string("string")]), .object(["type": .string("boolean")]),
    ]

    private static func p(
        _ type: String? = nil, _ desc: String, values: [String]? = nil, min: Int? = nil, max: Int? = nil,
        items: String? = nil, itemsSchema: JSONValue? = nil, anyOf: [JSONValue]? = nil
    ) -> JSONValue {
        var d: [String: JSONValue] = ["description": .string(desc)]
        if let type { d["type"] = .string(type) }
        if let values { d["enum"] = .array(values.map(JSONValue.string)) }
        if let min { d[type == "array" ? "minItems" : "minimum"] = .int(min) }
        if let max { d[type == "array" ? "maxItems" : "maximum"] = .int(max) }
        if let itemsSchema {
            d["items"] = itemsSchema
        } else if let items {
            d["items"] = .object(["type": .string(items)])
        }
        if let anyOf { d["anyOf"] = .array(anyOf) }
        return .object(d)
    }

    private static func tool(_ name: String, _ desc: String, _ props: [String: JSONValue]) -> MCPToolDefinition {
        MCPToolDefinition(
            name: name, description: desc,
            inputSchema: .object(["type": .string("object"), "properties": .object(props)]))
    }

    public static let definitions: [MCPToolDefinition] = [
        tool(
            "dispatch",
            "Unified macOS Gemini.app desktop dispatch (Ask/Task/Image with anti-downgrade & anti-cross-talk "
                + "guards, 6-slot File Bus git/pack builds, 1..12 FIFO queueing, >16KB escalation, 2x auto-resume, "
                + "and optional review_gate).",
            [
                "prompt": p("string", "Prompt text or @g/@g2 command."),
                "tasks": p(
                    "array",
                    "1-12 parallel prompts or {prompt, output_file?, aspect_ratio?, input_files?, "
                        + "connected_app?, role?} objects.",
                    min: 1, max: 12, itemsSchema: strOrObjItems),
                "intent": p(
                    "string", "Semantic intent.", values: ["auto", "quick", "deep", "brainstorm", "review", "build"]),
                "parallel": p("boolean", "Force/disable parallel tracks."),
                "mode": p("string", "Gemini.app mode.", values: ["ask", "task"]),
                "model": p("string", "Model override."),
                "level": p("string", "Ask thinking level: low | medium | high."),
                "folder": p("string", "Authorized Task folder."),
                "source_repo": p("string", "Local git repo for isolated slot clone."),
                "slot_mode": p("string", "Isolated slot mode.", values: ["git", "pack", "none"]),
                "command": p("string", "Desktop image generation command.", values: ["image"]),
                "connected_app": p(
                    "string",
                    "Connected App name to invoke via Gemini.app '@' popover "
                        + "(e.g. 'Gemini Notebook', 'Google Pomelli', 'Verify AI'). "
                        + "Mutually exclusive with command='image' and Task/slot modes."),
                "aspect_ratio": p(
                    "string",
                    "Image generation aspect ratio (1:1, 16:9, 9:16, 21:9, 4:3, 3:4, 3:2, 2:3, 4:5, 5:4)."),
                "input_files": p(
                    "array", "Reference image paths for desktop Ask/image/connected_app (max 6, <=20MB each).",
                    items: "string"),
                "output_dir": p(
                    "string", "Directory for desktop image generation batch outputs and manifest.json."),
                "verify": p(
                    "string", "Verification profile.", values: ["none", "auto", "build", "test", "html_check"]),
                "review_gate": p(
                    "boolean", "Run independent blind review after slot verify (Neon; Carbon fallback on cooldown)."),
                "detach": p("boolean", "Run detached without waiting."),
                "files": p(
                    "array", "Context file paths or {path, start_line?, end_line?, as_name?}.",
                    itemsSchema: strOrObjItems),
                "repo": p("string", "Local repo path."), "diff": p(nil, "Git diff selector.", anyOf: strOrBoolAnyOf),
                "output_file": p("string", "Explicit atomic output path."),
                "session_id": p("string", "Optional host session ID."),
                "wait_seconds": p("integer", "Wait timeout (15..1800s).", min: 15, max: 1800),
            ]),
        tool(
            "continue",
            "Continue active/queued/interrupted runs: single or batch wait (job_id / job_ids, wait_mode all|any, "
                + "auto-drains FIFO queue), follow-up reply, exact human-approved button click, resume, harvest, "
                + "or cancel.",
            [
                "action": p(
                    "string", "Inferred if omitted.",
                    values: ["wait", "reply", "approve", "tick", "harvest", "cancel", "resume"]),
                "job_id": p("string", "Single job ID."), "job_ids": p("array", "Batch job IDs.", items: "string"),
                "wait_mode": p("string", "Batch wait wakeup mode.", values: ["all", "any"]),
                "conversation_id": p("string", "Conversation ID."), "prompt": p("string", "Follow-up or resume text."),
                "approve_button": p("string", "Exact approval button label."),
                "files": p(
                    "array", "Context files or {path, start_line?, end_line?, as_name?}.",
                    itemsSchema: strOrObjItems),
                "input_files": p(
                    "array", "Reference image paths for Ask/image/connected_app follow-up (max 6, <=20MB each).",
                    items: "string"),
                "connected_app": p(
                    "string", "Connected App name to invoke via Gemini.app '@' popover on follow-up."),
                "aspect_ratio": p("string", "Aspect ratio override for image follow-up."),
                "repo": p("string", "Local repo path."), "diff": p(nil, "Git diff selector.", anyOf: strOrBoolAnyOf),
                "output_file": p("string", "Explicit output path."),
                "detach": p("boolean", "Return immediately after submitting reply/approve/resume without waiting."),
                "wait_seconds": p("integer", "Wait timeout (15..1800s).", min: 15, max: 1800),
            ]),
        tool(
            "inspect",
            "Fast SQLite WAL summary, Gemini.app doctor diagnostics, 6-slot pool actions, "
                + "and routing profile configuration (balanced | power | fast).",
            [
                "scope": p("string", "Inspection scope.", values: ["summary", "doctor", "slots", "profile"]),
                "include_models": p("boolean", "Include discovered models/levels."),
                "list_folders": p("boolean", "Read authorized folders zero-UI."),
                "live_smoke": p(
                    "boolean",
                    "Run non-destructive 4-step live UI smoke check (zero send, zero focus steal)."),
                "set_profile": p("string", "Update routing profile.", values: ["balanced", "power", "fast"]),
                "slot_action": p("string", "Slot pool action.", values: ["init", "status", "release"]),
                "slot": p("string", "Slot ID or lease_id."),
            ]),
    ]
}
