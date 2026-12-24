import Darwin
import Foundation

/// Pure Foundation + Darwin MCP JSON-RPC 2.0 codec, 15-tool compact macOS schema
/// catalog, strict argument validation/normalization, and bounded 4 MiB stdio framing.
/// Zero AppKit / NSApplication dependency.
enum MCPProtocol {
    static let latestProtocolVersion = "2025-11-25"
    static let supportedProtocolVersions: Set<String> = [
        "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05", "2024-10-07",
    ]
    static let maxFrameBytes = 4_194_304 // 4 MiB hard cap per JSON-RPC line
    static let readChunkBytes = 65_536

    enum ErrorCode {
        static let parseError = -32700
        static let invalidRequest = -32600
        static let methodNotFound = -32601
        static let invalidParams = -32602
        static let internalError = -32603
    }

    static var version: String {
        if let bundled = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !bundled.isEmpty {
            return bundled
        }
        return "0.9.4"
    }

    /// Compact macOS instructions matching `src/server.mjs` (Darwin) 1-to-1.
    static let instructions = [
        "Control macOS apps locally with OpenCU. Read get_app_state first; prefer element indexes; set includeScreenshot before coords, or includeOCR (+ ocrSinceSignature) on custom-drawn windows.",
        "Actions return state; run_actions runs 1-16 steps in-process with target (MACRO_DRIFT), ocrTarget (OCR_AMBIGUOUS), guard (MACRO_GUARD_FAILED), and until; wait_for_change waits <=30s. Unconfirmed AX actions stop without replay; read get_app_state first.",
        "Use paste for Unicode/multiline; verify results; input runs in background (activate_app only if foreground needed); avoid concurrent sessions per app.",
        "STOPPED_BY_PERSON latches this connection: never reconnect/retry without permission (text-only reads stay allowed outside agent_desktop).",
        "agent_desktop opens a virtual display + watch-only preview; explicit get_app_state asks per-window consent; admitted opaque windows allow guarded input (OPAQUE_FOCUS_STOLE latches on steal); denied/expired stay read-only. No activate_app in desktop mode; stop when done (5m idle -> AGENT_DESKTOP_IDLE_STOPPED); pauses while locked.",
    ].joined(separator: " ")

    // MARK: - JSON Type Helpers (distinguishing CFBoolean from NSNumber)

    static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func asBool(_ value: Any?) -> Bool? {
        guard let value, let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func asFiniteNumber(_ value: Any?) -> Double? {
        guard let value, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let doubleValue = number.doubleValue
        return doubleValue.isFinite ? doubleValue : nil
    }

    static func asSafeInt(_ value: Any?) -> Int64? {
        guard let doubleValue = asFiniteNumber(value),
              doubleValue.rounded(.towardZero) == doubleValue,
              abs(doubleValue) <= 9_007_199_254_740_991.0 else { return nil }
        return Int64(doubleValue)
    }

    static func requestKey(for id: Any) -> String? {
        if let s = id as? String { return "s:\(s)" }
        if let i = asSafeInt(id) { return "i:\(i)" }
        if let d = asFiniteNumber(id) { return "d:\(d)" }
        return nil
    }

    static func isValidRequestID(_ id: Any?) -> Bool {
        guard let id else { return false }
        if id is NSNull { return true }
        if id is String { return true }
        return asFiniteNumber(id) != nil
    }

    // MARK: - Tool Result Envelope

    struct ToolResult {
        var content: [Arguments]
        var isError: Bool
        var meta: Arguments?

        var json: Arguments {
            var out: Arguments = ["content": content]
            if isError { out["isError"] = true }
            if let meta, !meta.isEmpty { out["_meta"] = meta }
            return out
        }

        static func error(_ error: Error) -> ToolResult {
            let opencu = error as? OpenCUError
            let code = opencu?.code ?? "RUNTIME_ERROR"
            let message = opencu?.message ?? error.localizedDescription
            var meta: Arguments = ["opencu/error": code]
            if let details = opencu?.details { meta["opencu/errorDetails"] = details }
            return ToolResult(
                content: [["type": "text", "text": "\(code): \(message)"]],
                isError: true,
                meta: meta
            )
        }
    }

    // MARK: - Full 15-Tool Compact macOS Catalog (1-to-1 with src/server.mjs on Darwin)

    private static let maxSafeInt: Int64 = 9_007_199_254_740_991
    private static let minSafeInt: Int64 = -9_007_199_254_740_991

    private static let rawAppSchema: Arguments = ["type": "string", "minLength": 1]
    private static let primaryAppSchema: Arguments = [
        "type": "string",
        "minLength": 1,
        "description": "Name, bundle ID, path, or pid:<pid>",
    ]
    private static let elementIndexSchema: Arguments = [
        "type": "integer",
        "minimum": minSafeInt,
        "maximum": maxSafeInt,
    ]
    private static let durationSchema: Arguments = [
        "type": "number",
        "minimum": 0,
        "maximum": 30,
    ]
    private static let rawScopeSchema: Arguments = [
        "type": "integer",
        "minimum": 1,
        "maximum": maxSafeInt,
    ]
    private static let regionSchema: Arguments = [
        "type": "object",
        "properties": [
            "x": ["type": "number", "minimum": 0],
            "y": ["type": "number", "minimum": 0],
            "width": ["type": "number", "exclusiveMinimum": 0],
            "height": ["type": "number", "exclusiveMinimum": 0],
        ],
        "required": ["x", "y", "width", "height"],
        "additionalProperties": false,
    ]
    private static let compactObjectSchema: Arguments = [
        "type": "object",
        "additionalProperties": Arguments(),
    ]
    private static let compactRegionConditionSchema: Arguments = [
        "anyOf": [
            ["type": "boolean"],
            compactObjectSchema,
        ],
    ]
    private static let compactOCRTargetSchema: Arguments = [
        "anyOf": [
            ["type": "string", "minLength": 1],
            compactObjectSchema,
        ],
    ]
    private static let primaryStateOptionSchemas: Arguments = [
        "scope": merged(rawScopeSchema, ["description": "Subtree root"]),
        "disableDiff": ["type": "boolean"],
        "includeScreenshot": ["type": "boolean", "description": "1x <=1280px JPEG"],
        "lossless": ["type": "boolean", "description": "PNG"],
        "region": merged(regionSchema, ["description": "ROI (0-1 or pt)"]),
        "includeOCR": ["type": "boolean", "description": "Vision OCR"],
        "ocrSinceSignature": ["type": "string", "minLength": 1],
        "waitForText": ["type": "string", "minLength": 1],
        "waitTimeoutMs": ["type": "integer", "minimum": 0, "maximum": 15000],
    ]
    private static let secondaryStateOptionSchemas: Arguments = [
        "scope": rawScopeSchema,
        "disableDiff": ["type": "boolean"],
        "includeScreenshot": ["type": "boolean"],
        "lossless": ["type": "boolean"],
        "region": compactObjectSchema,
        "includeOCR": ["type": "boolean"],
        "ocrSinceSignature": ["type": "string", "minLength": 1],
        "waitForText": ["type": "string", "minLength": 1],
        "waitTimeoutMs": ["type": "integer", "minimum": 0, "maximum": 15000],
    ]
    private static let mouseButtons = ["left", "right", "middle", "l", "r", "m"]
    private static let scrollDirections = ["up", "down", "left", "right", "u", "d", "l", "r"]
    private static let pasteFormats = ["text", "md", "html"]
    private static let selectionTypes = ["text", "cursor_before", "cursor_after"]
    private static let desktopActions = ["start", "stop", "status"]
    private static let targetCapableInBatch: Set<String> = [
        "click", "scroll", "set_value", "select_text", "perform_secondary_action",
    ]

    private static func merged(_ base: Arguments, _ extra: Arguments) -> Arguments {
        var out = base
        for (k, v) in extra { out[k] = v }
        return out
    }

    private static func objectSchema(properties: Arguments, required: [String]? = nil, additionalProperties: Bool? = nil) -> Arguments {
        var schema: Arguments = [
            "type": "object",
            "properties": properties,
            "$schema": "http://json-schema.org/draft-07/schema#",
        ]
        if let required, !required.isEmpty { schema["required"] = required }
        if let additionalProperties { schema["additionalProperties"] = additionalProperties }
        return schema
    }

    private static func actionVariant(_ method: String, properties: Arguments, required: [String] = []) -> Arguments {
        var props = properties
        props["method"] = ["type": "string", "const": method]
        if targetCapableInBatch.contains(method) {
            props["target"] = compactObjectSchema
        }
        if method != "wait" {
            props["guard"] = compactObjectSchema
        }
        props["until"] = compactObjectSchema
        return [
            "type": "object",
            "properties": props,
            "required": ["method"] + required,
            "additionalProperties": false,
        ]
    }

    private static func toolEntry(name: String, description: String, inputSchema: Arguments, readOnly: Bool) -> Arguments {
        [
            "name": name,
            "description": description,
            "inputSchema": inputSchema,
            "annotations": ["readOnlyHint": readOnly, "openWorldHint": true],
            "execution": ["taskSupport": "forbidden"],
        ]
    }

    static let toolNames: Set<String> = [
        "get_app_state", "click", "drag", "paste", "press_key", "type_text", "scroll",
        "set_value", "select_text", "perform_secondary_action", "run_actions",
        "wait_for_change", "list_apps", "activate_app", "agent_desktop",
    ]

    static let toolsCatalog: [Arguments] = {
        let clickProps: Arguments = [
            "element_index": elementIndexSchema,
            "x": ["type": "number"],
            "y": ["type": "number"],
            "ocrTarget": compactOCRTargetSchema,
            "mouse_button": ["type": "string", "enum": mouseButtons],
            "click_count": ["type": "integer", "minimum": 1, "maximum": 3],
            "key": ["type": "string", "minLength": 1],
            "duration": durationSchema,
        ]
        let dragProps: Arguments = [
            "from_x": ["type": "number"],
            "from_y": ["type": "number"],
            "to_x": ["type": "number"],
            "to_y": ["type": "number"],
        ]
        let pasteProps: Arguments = [
            "text": ["type": "string"],
            "format": ["type": "string", "enum": pasteFormats],
        ]
        let pressKeyProps: Arguments = [
            "key": ["type": "string", "minLength": 1],
            "duration": durationSchema,
        ]
        let typeTextProps: Arguments = ["text": ["type": "string"]]
        let scrollProps: Arguments = [
            "element_index": elementIndexSchema,
            "x": ["type": "number"],
            "y": ["type": "number"],
            "direction": ["type": "string", "enum": scrollDirections],
            "pages": ["type": "number", "exclusiveMinimum": 0],
        ]
        let setValueProps: Arguments = [
            "element_index": elementIndexSchema,
            "value": ["type": "string"],
        ]
        let selectTextProps: Arguments = [
            "element_index": elementIndexSchema,
            "text": ["type": "string"],
            "prefix": ["type": "string"],
            "suffix": ["type": "string"],
            "selection_type": ["type": "string", "enum": selectionTypes],
        ]
        let secondaryProps: Arguments = [
            "element_index": elementIndexSchema,
            "action": ["type": "string", "minLength": 1],
        ]
        let actionVariants: [Arguments] = [
            actionVariant("click", properties: clickProps),
            actionVariant("drag", properties: dragProps, required: ["from_x", "from_y", "to_x", "to_y"]),
            actionVariant("paste", properties: pasteProps, required: ["text", "format"]),
            actionVariant("press_key", properties: pressKeyProps, required: ["key"]),
            actionVariant("type_text", properties: typeTextProps, required: ["text"]),
            actionVariant("scroll", properties: scrollProps, required: ["direction"]),
            actionVariant("set_value", properties: setValueProps, required: ["value"]),
            actionVariant("select_text", properties: selectTextProps, required: ["text"]),
            actionVariant("perform_secondary_action", properties: secondaryProps, required: ["action"]),
            actionVariant("wait", properties: ["ms": ["type": "integer", "minimum": 1, "maximum": 15000]], required: ["ms"]),
        ]
        var activateOptions = secondaryStateOptionSchemas
        activateOptions.removeValue(forKey: "scope")

        let waitForChangeProps: Arguments = [
            "app": rawAppSchema,
            "textAppears": ["type": "array", "minItems": 1, "items": ["type": "string", "minLength": 1]],
            "textGone": ["type": "array", "minItems": 1, "items": ["type": "string", "minLength": 1]],
            "elementEnabled": compactObjectSchema,
            "elementGone": compactObjectSchema,
            "newDialog": ["type": "boolean"],
            "regionChanged": compactRegionConditionSchema,
            "regionSettled": compactRegionConditionSchema,
            "anyOf": ["type": "array", "minItems": 1, "items": compactObjectSchema],
            "timeoutMs": ["type": "integer", "minimum": 0, "maximum": 30000],
            "pollIntervalMs": ["type": "integer", "minimum": 25, "maximum": 1000],
            "coalesceMs": ["type": "integer", "minimum": 0, "maximum": 500],
            "scope": rawScopeSchema,
            "disableDiff": ["type": "boolean"],
            "includeScreenshot": ["type": "boolean"],
            "lossless": ["type": "boolean"],
            "region": compactObjectSchema,
            "includeOCR": ["type": "boolean"],
            "ocrSinceSignature": ["type": "string", "minLength": 1],
        ]

        return [
            toolEntry(
                name: "get_app_state",
                description: "Read app state (launches if needed). Set includeScreenshot or includeOCR for visuals/text.",
                inputSchema: objectSchema(properties: merged(["app": primaryAppSchema], primaryStateOptionSchemas), required: ["app"]),
                readOnly: true
            ),
            toolEntry(
                name: "click",
                description: "Click element_index, ocrTarget, or (x,y). Coords return screenshot; menu bar lists items.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], clickProps), ["scope": rawScopeSchema]), required: ["app"]),
                readOnly: false
            ),
            toolEntry(
                name: "drag",
                description: "Drag in fresh screenshot; returns state + screenshot.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], dragProps), ["scope": rawScopeSchema]), required: ["app", "from_x", "from_y", "to_x", "to_y"]),
                readOnly: false
            ),
            toolEntry(
                name: "paste",
                description: "Paste text/md/html into focused field; restores clipboard.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], pasteProps), ["scope": rawScopeSchema]), required: ["app", "text", "format"]),
                readOnly: false
            ),
            toolEntry(
                name: "press_key",
                description: "Send xdotool key/chord (e.g. Return, super+a; super=Command).",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], pressKeyProps), ["scope": rawScopeSchema]), required: ["app", "key"]),
                readOnly: false
            ),
            toolEntry(
                name: "type_text",
                description: "Type Unicode text (use paste for multiline).",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], typeTextProps), ["scope": rawScopeSchema]), required: ["app", "text"]),
                readOnly: false
            ),
            toolEntry(
                name: "scroll",
                description: "Scroll element_index or (x,y); coords return screenshot.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], scrollProps), ["scope": rawScopeSchema]), required: ["app", "direction"]),
                readOnly: false
            ),
            toolEntry(
                name: "set_value",
                description: "Set value on a settable element.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], setValueProps), ["scope": rawScopeSchema]), required: ["app", "element_index", "value"]),
                readOnly: false
            ),
            toolEntry(
                name: "select_text",
                description: "Select text or place cursor in editable element.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], selectTextProps), ["scope": rawScopeSchema]), required: ["app", "element_index", "text"]),
                readOnly: false
            ),
            toolEntry(
                name: "perform_secondary_action",
                description: "Run exposed AX action from latest state.",
                inputSchema: objectSchema(properties: merged(merged(["app": rawAppSchema], secondaryProps), ["scope": rawScopeSchema]), required: ["app", "element_index", "action"]),
                readOnly: false
            ),
            toolEntry(
                name: "run_actions",
                description: "Run 1-16 steps in-process before one read. Supports wait, target (MACRO_DRIFT), ocrTarget, guard (MACRO_GUARD_FAILED), until. Unguarded coords first.",
                inputSchema: objectSchema(
                    properties: merged(merged(["app": rawAppSchema], [
                        "actions": [
                            "type": "array",
                            "minItems": 1,
                            "maxItems": 16,
                            "items": ["oneOf": actionVariants],
                        ],
                    ]), secondaryStateOptionSchemas),
                    required: ["app", "actions"]
                ),
                readOnly: false
            ),
            toolEntry(
                name: "wait_for_change",
                description: "Bounded wait (<=30s) via AXObserver, 100ms poll, 160x120 FrameGate. Latches newDialog/textAppears; WINDOW_CHANGED on swap.",
                inputSchema: objectSchema(properties: waitForChangeProps, required: ["app"]),
                readOnly: true
            ),
            toolEntry(
                name: "list_apps",
                description: "List apps when target is unknown.",
                inputSchema: objectSchema(properties: [:]),
                readOnly: true
            ),
            toolEntry(
                name: "activate_app",
                description: "Bring app forward and return its state.",
                inputSchema: objectSchema(properties: merged(["app": rawAppSchema], activateOptions), required: ["app"]),
                readOnly: false
            ),
            toolEntry(
                name: "agent_desktop",
                description: "Start/stop/status virtual display (watch-only preview, 60s consent, 5m idle stop, person Stop latches).",
                inputSchema: objectSchema(properties: ["action": ["type": "string", "enum": desktopActions]], required: ["action"], additionalProperties: false),
                readOnly: false
            ),
        ]
    }()

    // MARK: - Argument Validation & Normalization (1-to-1 with server.mjs + tool-arguments.mjs)

    private static let emptyKeys: Set<String> = ["", "none", "null", "undefined"]

    private static func requireString(_ dict: Arguments, _ key: String, minLength: Int = 0, trim: Bool = false) throws -> String {
        guard let raw = dict[key] as? String else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: expected string at \(key)")
        }
        let value = trim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
        guard value.count >= minLength else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: expected string with >=\(minLength) characters at \(key)")
        }
        return value
    }

    private static func optionalString(_ dict: Arguments, _ key: String, minLength: Int = 0, trim: Bool = false) throws -> String? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        return try requireString(dict, key, minLength: minLength, trim: trim)
    }

    private static func requireEnum(_ dict: Arguments, _ key: String, allowed: [String]) throws -> String {
        let value = try requireString(dict, key)
        guard allowed.contains(value) else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be one of \(allowed.joined(separator: ", "))")
        }
        return value
    }

    private static func optionalEnum(_ dict: Arguments, _ key: String, allowed: [String]) throws -> String? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        return try requireEnum(dict, key, allowed: allowed)
    }

    private static func requireNumber(_ dict: Arguments, _ key: String, min: Double? = nil, max: Double? = nil, exclusiveMin: Double? = nil) throws -> Double {
        guard let value = asFiniteNumber(dict[key]) else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: expected finite number at \(key)")
        }
        if let min, value < min { throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be >= \(min)") }
        if let max, value > max { throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be <= \(max)") }
        if let exclusiveMin, value <= exclusiveMin { throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be > \(exclusiveMin)") }
        return value
    }

    private static func optionalNumber(_ dict: Arguments, _ key: String, min: Double? = nil, max: Double? = nil, exclusiveMin: Double? = nil) throws -> Double? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        return try requireNumber(dict, key, min: min, max: max, exclusiveMin: exclusiveMin)
    }

    private static func requireInt(_ dict: Arguments, _ key: String, min: Int64? = nil, max: Int64? = nil) throws -> Int64 {
        guard let value = asSafeInt(dict[key]) else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: expected integer at \(key)")
        }
        if let min, value < min { throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be >= \(min)") }
        if let max, value > max { throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be <= \(max)") }
        return value
    }

    private static func optionalInt(_ dict: Arguments, _ key: String, min: Int64? = nil, max: Int64? = nil) throws -> Int64? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        return try requireInt(dict, key, min: min, max: max)
    }

    private static func optionalBool(_ dict: Arguments, _ key: String) throws -> Bool? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let value = asBool(raw) else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: expected boolean at \(key)")
        }
        return value
    }

    private static func rejectExtraKeys(_ dict: Arguments, allowed: Set<String>, context: String) throws {
        for key in dict.keys where !allowed.contains(key) {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments for \(context): unrecognized key \"\(key)\"")
        }
    }

    private static func validateRegion(_ raw: Any?) throws -> Arguments? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: region must be an object with x, y, width and height")
        }
        try rejectExtraKeys(dict, allowed: ["x", "y", "width", "height"], context: "region")
        let x = try requireNumber(dict, "x", min: 0)
        let y = try requireNumber(dict, "y", min: 0)
        let width = try requireNumber(dict, "width", exclusiveMin: 0)
        let height = try requireNumber(dict, "height", exclusiveMin: 0)
        return ["x": x, "y": y, "width": width, "height": height]
    }

    private static func validateStateOptions(_ dict: Arguments, allowScope: Bool, into out: inout Arguments) throws {
        if allowScope, let scope = try optionalInt(dict, "scope", min: 1) { out["scope"] = Int(scope) }
        if let disableDiff = try optionalBool(dict, "disableDiff") { out["disableDiff"] = disableDiff }
        if let includeScreenshot = try optionalBool(dict, "includeScreenshot") { out["includeScreenshot"] = includeScreenshot }
        if let lossless = try optionalBool(dict, "lossless") { out["lossless"] = lossless }
        if let region = try validateRegion(dict["region"]) { out["region"] = region }
        if let includeOCR = try optionalBool(dict, "includeOCR") { out["includeOCR"] = includeOCR }
        if let ocrSince = try optionalString(dict, "ocrSinceSignature", minLength: 1) { out["ocrSinceSignature"] = ocrSince }
        if let waitForText = try optionalString(dict, "waitForText", minLength: 1) { out["waitForText"] = waitForText }
        if let waitTimeoutMs = try optionalInt(dict, "waitTimeoutMs", min: 0, max: 15000) { out["waitTimeoutMs"] = Int(waitTimeoutMs) }
    }

    private static func validateSemanticTarget(_ raw: Any, fieldName: String) throws -> Arguments {
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(fieldName) must be an object")
        }
        try rejectExtraKeys(dict, allowed: ["role", "title", "identifier"], context: fieldName)
        _ = try SemanticTarget.parse(dict, fieldName: fieldName)
        var out: Arguments = [:]
        if let r = try optionalString(dict, "role", minLength: 1) { out["role"] = r }
        if let t = try optionalString(dict, "title", minLength: 1) { out["title"] = t }
        if let id = try optionalString(dict, "identifier", minLength: 1) { out["identifier"] = id }
        return out
    }

    private static func validateRegionCondition(_ raw: Any, allowSettle: Bool, fieldName: String) throws -> Any {
        if let b = asBool(raw) { return b }
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(fieldName) must be a boolean or object")
        }
        var allowed: Set<String> = ["x", "y", "width", "height", "threshold", "coordSpace"]
        if allowSettle { allowed.formUnion(["settleMs", "requireChange"]) }
        try rejectExtraKeys(dict, allowed: allowed, context: fieldName)
        var out: Arguments = [:]
        if let x = try optionalNumber(dict, "x", min: 0) { out["x"] = x }
        if let y = try optionalNumber(dict, "y", min: 0) { out["y"] = y }
        if let w = try optionalNumber(dict, "width", exclusiveMin: 0) { out["width"] = w }
        if let h = try optionalNumber(dict, "height", exclusiveMin: 0) { out["height"] = h }
        if let th = try optionalNumber(dict, "threshold", max: 1, exclusiveMin: 0) { out["threshold"] = th }
        if let cs = try optionalEnum(dict, "coordSpace", allowed: ["normalized", "pixel"]) { out["coordSpace"] = cs }
        if allowSettle {
            if let sm = try optionalInt(dict, "settleMs", min: 0, max: 30000) { out["settleMs"] = Int(sm) }
            if let rc = try optionalBool(dict, "requireChange") { out["requireChange"] = rc }
        }
        return out
    }

    private static func validateStringArray(_ dict: Arguments, _ key: String) throws -> [String]? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let arr = raw as? [Any], !arr.isEmpty else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) must be a nonempty array of strings")
        }
        var result: [String] = []
        result.reserveCapacity(arr.count)
        for item in arr {
            guard let s = item as? String, !s.isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: \(key) entries must be nonempty strings")
            }
            result.append(s)
        }
        return result
    }

    private static func validateWaitPredicate(_ dict: Arguments, strictKeys: Bool, context: String) throws -> Arguments {
        if strictKeys {
            try rejectExtraKeys(dict, allowed: [
                "textAppears", "textGone", "elementEnabled", "elementGone",
                "newDialog", "regionChanged", "regionSettled",
            ], context: context)
        }
        var out: Arguments = [:]
        if let ta = try validateStringArray(dict, "textAppears") { out["textAppears"] = ta }
        if let tg = try validateStringArray(dict, "textGone") { out["textGone"] = tg }
        if let ee = dict["elementEnabled"], !(ee is NSNull) {
            out["elementEnabled"] = try validateSemanticTarget(ee, fieldName: "elementEnabled")
        }
        if let eg = dict["elementGone"], !(eg is NSNull) {
            out["elementGone"] = try validateSemanticTarget(eg, fieldName: "elementGone")
        }
        if let nd = try optionalBool(dict, "newDialog") { out["newDialog"] = nd }
        if let rc = dict["regionChanged"], !(rc is NSNull) {
            out["regionChanged"] = try validateRegionCondition(rc, allowSettle: false, fieldName: "regionChanged")
        }
        if let rs = dict["regionSettled"], !(rs is NSNull) {
            out["regionSettled"] = try validateRegionCondition(rs, allowSettle: true, fieldName: "regionSettled")
        }
        return out
    }

    private static func validateWaitCondition(_ dict: Arguments, strictKeys: Bool, context: String) throws -> Arguments {
        let allowed: Set<String> = [
            "textAppears", "textGone", "elementEnabled", "elementGone",
            "newDialog", "regionChanged", "regionSettled",
            "anyOf", "timeoutMs", "pollIntervalMs", "coalesceMs",
        ]
        if strictKeys { try rejectExtraKeys(dict, allowed: allowed, context: context) }
        var out = try validateWaitPredicate(dict, strictKeys: false, context: context)
        if let rawAnyOf = dict["anyOf"], !(rawAnyOf is NSNull) {
            guard let list = rawAnyOf as? [Any], !list.isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: anyOf must be a nonempty array of predicate objects")
            }
            var validated: [Arguments] = []
            validated.reserveCapacity(list.count)
            for item in list {
                guard let sub = item as? Arguments else {
                    throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: anyOf entries must be predicate objects")
                }
                validated.append(try validateWaitPredicate(sub, strictKeys: true, context: "\(context).anyOf"))
            }
            out["anyOf"] = validated
        }
        if let t = try optionalInt(dict, "timeoutMs", min: 0, max: 30000) { out["timeoutMs"] = Int(t) }
        if let p = try optionalInt(dict, "pollIntervalMs", min: 25, max: 1000) { out["pollIntervalMs"] = Int(p) }
        if let c = try optionalInt(dict, "coalesceMs", min: 0, max: 500) { out["coalesceMs"] = Int(c) }
        // Confirm at least one active predicate & WaitSpec invariants.
        _ = try WaitSpec.parse(out)
        return out
    }

    private static func validateActionBody(_ method: String, _ dict: Arguments, inBatch: Bool) throws -> Arguments {
        var out: Arguments = ["method": method]
        var allowed: Set<String> = ["method"]
        if inBatch {
            allowed.insert("until")
            if method != "wait" { allowed.insert("guard") }
            if targetCapableInBatch.contains(method) { allowed.insert("target") }
        }
        switch method {
        case "click":
            allowed.formUnion(["element_index", "x", "y", "ocrTarget", "mouse_button", "click_count", "key", "duration"])
            if let idx = try optionalInt(dict, "element_index") { out["element_index"] = Int(idx) }
            if let x = try optionalNumber(dict, "x") { out["x"] = x }
            if let y = try optionalNumber(dict, "y") { out["y"] = y }
            if let rawOCR = dict["ocrTarget"], !(rawOCR is NSNull) {
                let parsed = try OCRTarget.parse(rawOCR, fieldName: "ocrTarget")
                out["ocrTarget"] = (rawOCR is String) ? parsed.text : parsed.json
            }
            if let mb = try optionalEnum(dict, "mouse_button", allowed: mouseButtons) { out["mouse_button"] = mb }
            if let cc = try optionalInt(dict, "click_count", min: 1, max: 3) { out["click_count"] = Int(cc) }
            if let key = try optionalString(dict, "key", minLength: 1, trim: true) { out["key"] = key }
            if let dur = try optionalNumber(dict, "duration", min: 0, max: 30) { out["duration"] = dur }
        case "drag":
            allowed.formUnion(["from_x", "from_y", "to_x", "to_y"])
            out["from_x"] = try requireNumber(dict, "from_x")
            out["from_y"] = try requireNumber(dict, "from_y")
            out["to_x"] = try requireNumber(dict, "to_x")
            out["to_y"] = try requireNumber(dict, "to_y")
        case "paste":
            allowed.formUnion(["text", "format"])
            out["text"] = try requireString(dict, "text")
            out["format"] = try requireEnum(dict, "format", allowed: pasteFormats)
        case "press_key":
            allowed.formUnion(["key", "duration"])
            out["key"] = try requireString(dict, "key", minLength: 1)
            if let dur = try optionalNumber(dict, "duration", min: 0, max: 30) { out["duration"] = dur }
        case "type_text":
            allowed.formUnion(["text"])
            out["text"] = try requireString(dict, "text")
        case "scroll":
            allowed.formUnion(["element_index", "x", "y", "direction", "pages"])
            if let idx = try optionalInt(dict, "element_index") { out["element_index"] = Int(idx) }
            if let x = try optionalNumber(dict, "x") { out["x"] = x }
            if let y = try optionalNumber(dict, "y") { out["y"] = y }
            out["direction"] = try requireEnum(dict, "direction", allowed: scrollDirections)
            if let pages = try optionalNumber(dict, "pages", exclusiveMin: 0) { out["pages"] = pages }
        case "set_value":
            allowed.formUnion(["element_index", "value"])
            if inBatch {
                if let idx = try optionalInt(dict, "element_index") { out["element_index"] = Int(idx) }
            } else {
                out["element_index"] = Int(try requireInt(dict, "element_index"))
            }
            out["value"] = try requireString(dict, "value")
        case "select_text":
            allowed.formUnion(["element_index", "text", "prefix", "suffix", "selection_type"])
            if inBatch {
                if let idx = try optionalInt(dict, "element_index") { out["element_index"] = Int(idx) }
            } else {
                out["element_index"] = Int(try requireInt(dict, "element_index"))
            }
            out["text"] = try requireString(dict, "text")
            if let prefix = try optionalString(dict, "prefix") { out["prefix"] = prefix }
            if let suffix = try optionalString(dict, "suffix") { out["suffix"] = suffix }
            if let st = try optionalEnum(dict, "selection_type", allowed: selectionTypes) { out["selection_type"] = st }
        case "perform_secondary_action":
            allowed.formUnion(["element_index", "action"])
            if inBatch {
                if let idx = try optionalInt(dict, "element_index") { out["element_index"] = Int(idx) }
            } else {
                out["element_index"] = Int(try requireInt(dict, "element_index"))
            }
            out["action"] = try requireString(dict, "action", minLength: 1)
        case "wait":
            allowed.formUnion(["ms"])
            out["ms"] = Int(try requireInt(dict, "ms", min: 1, max: 15000))
        default:
            throw OpenCUError("INVALID_ARGUMENT", "Unknown action method: \(method)")
        }
        if inBatch {
            try rejectExtraKeys(dict, allowed: allowed, context: method)
            if let rawTarget = dict["target"], !(rawTarget is NSNull) {
                out["target"] = try validateSemanticTarget(rawTarget, fieldName: "target")
            }
            if let rawGuard = dict["guard"], !(rawGuard is NSNull) {
                _ = try StepGuard.parse(rawGuard, fieldName: "guard")
                out["guard"] = rawGuard
            }
            if let rawUntil = dict["until"], !(rawUntil is NSNull) {
                guard let untilDict = rawUntil as? Arguments else {
                    throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: until must be a wait condition object")
                }
                out["until"] = try validateWaitCondition(untilDict, strictKeys: true, context: "\(method).until")
            }
        }
        return out
    }

    static func normalizeAction(_ action: Arguments) -> Arguments {
        var normalized = action
        let method = normalized["method"] as? String ?? ""
        let hasNamedTarget = normalized["element_index"] != nil
            || normalized["target"] != nil
            || (method == "click" && normalized["ocrTarget"] != nil)
        if (method == "click" || method == "scroll"),
           hasNamedTarget,
           asFiniteNumber(normalized["x"]) == 0,
           asFiniteNumber(normalized["y"]) == 0 {
            normalized.removeValue(forKey: "x")
            normalized.removeValue(forKey: "y")
        }
        if (method == "click" || method == "scroll"),
           let idx = asSafeInt(normalized["element_index"]), idx < 1,
           ((normalized["x"] != nil && normalized["y"] != nil) || normalized["target"] != nil
            || (method == "click" && normalized["ocrTarget"] != nil)) {
            normalized.removeValue(forKey: "element_index")
        }
        if method == "click", let key = normalized["key"] as? String,
           emptyKeys.contains(key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            normalized.removeValue(forKey: "key")
        }
        return normalized
    }

    static func checkTarget(_ action: Arguments) throws {
        let method = action["method"] as? String ?? ""
        let hasSemantic = action["target"] != nil
        let hasOCR = method == "click" && action["ocrTarget"] != nil
        if ["set_value", "select_text", "perform_secondary_action"].contains(method) {
            if hasSemantic, let idx = action["element_index"] {
                throw OpenCUError("INVALID_ARGUMENT",
                    "Received semantic target together with element_index \(idx). Provide either element_index or target, not both. No actions were sent.")
            }
            if !hasSemantic && action["element_index"] == nil {
                throw OpenCUError("INVALID_ARGUMENT",
                    "Provide element_index or semantic target for \(method). No actions were sent.")
            }
            return
        }
        guard method == "click" || method == "scroll" else { return }
        let hasPoint = action["x"] != nil || action["y"] != nil
        if hasSemantic && hasOCR {
            throw OpenCUError("INVALID_ARGUMENT",
                "Received semantic target together with ocrTarget. Provide either target or ocrTarget, not both. No actions were sent.")
        }
        if hasSemantic, let idx = action["element_index"] {
            throw OpenCUError("INVALID_ARGUMENT",
                "Received semantic target together with element_index \(idx). Provide either element_index or target, not both. No actions were sent.")
        }
        if hasSemantic && hasPoint {
            let xDesc = action["x"].map { "\($0)" } ?? "undefined"
            let yDesc = action["y"].map { "\($0)" } ?? "undefined"
            throw OpenCUError("INVALID_ARGUMENT",
                "Received semantic target together with x=\(xDesc), y=\(yDesc). To use semantic matching, omit x and y. No actions were sent.")
        }
        if hasOCR, let idx = action["element_index"] {
            throw OpenCUError("INVALID_ARGUMENT",
                "Received ocrTarget together with element_index \(idx). Provide either element_index or ocrTarget, not both. No actions were sent.")
        }
        if hasOCR && hasPoint {
            let xDesc = action["x"].map { "\($0)" } ?? "undefined"
            let yDesc = action["y"].map { "\($0)" } ?? "undefined"
            throw OpenCUError("INVALID_ARGUMENT",
                "Received ocrTarget together with x=\(xDesc), y=\(yDesc). To use OCR targeting, omit x and y. No actions were sent.")
        }
        if let idx = action["element_index"], hasPoint {
            let xDesc = action["x"].map { "\($0)" } ?? "undefined"
            let yDesc = action["y"].map { "\($0)" } ?? "undefined"
            throw OpenCUError("INVALID_ARGUMENT",
                "Received element_index \(idx) together with x=\(xDesc), y=\(yDesc). To use the element, omit x and y; to use screenshot coordinates, omit element_index. No actions were sent.")
        }
        if !hasSemantic && !hasOCR && action["element_index"] == nil && (action["x"] == nil || action["y"] == nil) {
            throw OpenCUError("INVALID_ARGUMENT",
                "Provide element_index or both x and y from the latest app state. No actions were sent.")
        }
    }

    static func validateAndNormalize(tool name: String, arguments: Arguments) throws -> Arguments {
        switch name {
        case "list_apps":
            return [:]
        case "agent_desktop":
            try rejectExtraKeys(arguments, allowed: ["action"], context: "agent_desktop")
            let action = try requireEnum(arguments, "action", allowed: desktopActions)
            return ["action": action]
        case "get_app_state":
            var out: Arguments = ["app": try requireString(arguments, "app", minLength: 1)]
            try validateStateOptions(arguments, allowScope: true, into: &out)
            return out
        case "activate_app":
            var out: Arguments = ["app": try requireString(arguments, "app", minLength: 1)]
            try validateStateOptions(arguments, allowScope: false, into: &out)
            return out
        case "wait_for_change":
            var out: Arguments = ["app": try requireString(arguments, "app", minLength: 1)]
            let validatedCond = try validateWaitCondition(arguments, strictKeys: false, context: "wait_for_change")
            for (k, v) in validatedCond { out[k] = v }
            if let scope = try optionalInt(arguments, "scope", min: 1) { out["scope"] = Int(scope) }
            if let disableDiff = try optionalBool(arguments, "disableDiff") { out["disableDiff"] = disableDiff }
            if let includeScreenshot = try optionalBool(arguments, "includeScreenshot") { out["includeScreenshot"] = includeScreenshot }
            if let lossless = try optionalBool(arguments, "lossless") { out["lossless"] = lossless }
            if let region = try validateRegion(arguments["region"]) { out["region"] = region }
            if let includeOCR = try optionalBool(arguments, "includeOCR") { out["includeOCR"] = includeOCR }
            if let ocrSince = try optionalString(arguments, "ocrSinceSignature", minLength: 1) { out["ocrSinceSignature"] = ocrSince }
            return out
        case "run_actions":
            var out: Arguments = ["app": try requireString(arguments, "app", minLength: 1)]
            guard let rawActions = arguments["actions"] as? [Any], !rawActions.isEmpty, rawActions.count <= 16 else {
                throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: actions must be an array of 1 to 16 action objects")
            }
            var validated: [Arguments] = []
            validated.reserveCapacity(rawActions.count)
            for item in rawActions {
                guard let dict = item as? Arguments, let method = dict["method"] as? String else {
                    throw OpenCUError("INVALID_ARGUMENT", "Invalid arguments: each action must be an object with a valid method")
                }
                let body = try validateActionBody(method, dict, inBatch: true)
                let normalized = normalizeAction(body)
                try checkTarget(normalized)
                validated.append(normalized)
            }
            out["actions"] = validated
            try validateStateOptions(arguments, allowScope: true, into: &out)
            return out
        default:
            guard toolNames.contains(name) else {
                throw OpenCUError("INVALID_ARGUMENT", "Tool \(name) not found")
            }
            let app = try requireString(arguments, "app", minLength: 1)
            let body = try validateActionBody(name, arguments, inBatch: false)
            var normalized = normalizeAction(body)
            try checkTarget(normalized)
            normalized.removeValue(forKey: "method")
            normalized["app"] = app
            if let scope = try optionalInt(arguments, "scope", min: 1) { normalized["scope"] = Int(scope) }
            return normalized
        }
    }

    // MARK: - JSON-RPC Framing (Bounded 4 MiB Line Reader + Thread-Safe Writer)

    enum FrameEvent {
        case line(Data)
        case oversized
        case eof
    }

    /// Reads newline-delimited frames from a file descriptor with a hard per-line byte limit.
    /// Oversized lines are discarded cleanly without unbounded allocation and reported as `.oversized`.
    final class BoundedLineReader {
        private let fd: Int32
        private let maxBytes: Int
        private var chunk = [UInt8](repeating: 0, count: MCPProtocol.readChunkBytes)
        private var pending = [UInt8]()
        private var readPos = 0
        private var discarding = false
        private var current = [UInt8]()
        private var hitEOF = false

        init(fd: Int32 = STDIN_FILENO, maxBytes: Int = MCPProtocol.maxFrameBytes) {
            self.fd = fd
            self.maxBytes = maxBytes
            self.pending.reserveCapacity(MCPProtocol.readChunkBytes)
            self.current.reserveCapacity(4096)
        }

        func nextFrame() -> FrameEvent {
            while true {
                if readPos < pending.count {
                    if let nl = pending[readPos...].firstIndex(of: 10) {
                        let slice = pending[readPos..<nl]
                        readPos = nl + 1
                        if readPos == pending.count {
                            pending.removeAll(keepingCapacity: true)
                            readPos = 0
                        }
                        if discarding {
                            discarding = false
                            current.removeAll(keepingCapacity: true)
                            return .oversized
                        }
                        if current.count + slice.count > maxBytes {
                            current.removeAll(keepingCapacity: true)
                            return .oversized
                        }
                        current.append(contentsOf: slice)
                        if current.last == 13 { current.removeLast() }
                        let lineData = Data(current)
                        current.removeAll(keepingCapacity: true)
                        return .line(lineData)
                    } else {
                        let remaining = pending[readPos...]
                        if !discarding {
                            if current.count + remaining.count > maxBytes {
                                discarding = true
                                current.removeAll(keepingCapacity: true)
                            } else {
                                current.append(contentsOf: remaining)
                            }
                        }
                        pending.removeAll(keepingCapacity: true)
                        readPos = 0
                    }
                }
                if hitEOF {
                    if discarding {
                        discarding = false
                        return .oversized
                    }
                    if !current.isEmpty {
                        if current.last == 13 { current.removeLast() }
                        let lineData = Data(current)
                        current.removeAll(keepingCapacity: true)
                        return .line(lineData)
                    }
                    return .eof
                }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    pending.append(contentsOf: chunk[0..<n])
                } else if n == 0 {
                    hitEOF = true
                } else if errno == EINTR {
                    continue
                } else {
                    hitEOF = true
                }
            }
        }
    }

    final class StdioWriter: @unchecked Sendable {
        private let fd: Int32
        private let lock = NSLock()
        private var closed = false

        private let input: Int32
        private let onDisconnect: () -> Void

        init(fd: Int32 = STDOUT_FILENO, input: Int32 = STDIN_FILENO, onDisconnect: @escaping () -> Void = {}) {
            self.fd = fd
            self.input = input
            self.onDisconnect = onDisconnect
        }

        // The input loop itself sends catalog and ping replies. If its write
        // blocks, it cannot read EOF and cancel a concurrent desktop wait.
        // Give a draining client priority, including after a half-close. Check
        // for hangup only when output makes no progress. Never consume input.
        private func canResumeWrite() -> Bool {
            var output = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var source = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            while true {
                let ready = Darwin.poll(&output, 1, 250)
                if ready > 0 { return output.revents & Int16(POLLOUT) != 0 }
                if ready < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if Darwin.poll(&source, 1, 0) < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if source.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return false }
            }
        }

        @discardableResult
        func sendJSON(_ object: Arguments) -> Bool {
            guard var data = try? JSONSerialization.data(withJSONObject: object, options: []) else {
                return false
            }
            data.append(10)
            return writeAll(data)
        }

        @discardableResult
        func sendResult(id: Any, result: Any) -> Bool {
            sendJSON(["jsonrpc": "2.0", "id": id, "result": result])
        }

        @discardableResult
        func sendError(id: Any, code: Int, message: String, data: Any? = nil) -> Bool {
            var error: Arguments = ["code": code, "message": message]
            if let data { error["data"] = data }
            return sendJSON(["jsonrpc": "2.0", "id": id, "error": error])
        }

        private func writeAll(_ data: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return false }
            guard let flags = try? WorkerTransport.nonblocking(fd) else {
                closed = true
                onDisconnect()
                return false
            }
            defer { _ = fcntl(fd, F_SETFL, flags) }
            return data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n > 0 { written += n; continue }
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 && errno == EAGAIN && canResumeWrite() { continue }
                    closed = true
                    onDisconnect()
                    return false
                }
                return true
            }
        }
    }
}
