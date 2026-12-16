# Tools

`list_apps`, `get_app_state`, `activate_app`, `click`, `drag`, `press_key`,
`type_text`, `paste`, `scroll`, `set_value`, `select_text`,
`perform_secondary_action`, `run_actions`, `wait_for_change` and `agent_desktop`.
`select_text` is macOS and Linux only; `wait_for_change` is macOS only; Linux has
no `agent_desktop`.

Start with `get_app_state`. It takes a bundle identifier, app name, `.app` path
or `pid:<pid>` (macOS), launches the app in the background if needed, and returns
indexed Accessibility elements, plus a screenshot when `includeScreenshot: true`.
On macOS, screenshots default to GPU-scaled `1x / <=1280px` JPEG (q=80); pass
`lossless: true` for full-resolution 2× PNG or `region: { x, y, width, height }`
(normalized `[0, 1]` or window-local points) for a zero-drift cropped ROI on
`get_app_state`, `activate_app`, `run_actions` and `wait_for_change`. Input tools
require a preceding observation of the same app and return the updated state.
Coordinates refer to the latest screenshot (validated strictly against PNG or
JPEG SOF0/SOF2 dimensions). `activate_app` brings the target to the front when a
step needs it.

`run_actions` runs up to 16 known actions and returns one final state. On macOS
it executes in-process inside the native Swift engine with zero per-step IPC and
supports optional semantic targets `target: { role?, title?, identifier? }`
(failing closed with `MACRO_DRIFT` when missing, disabled or ambiguous) plus
per-step inline `until` local wait predicates.

`wait_for_change` (macOS only) waits locally inside the native engine using
`AXObserver`, bounded scoped polling and a `160×120` luma MAD `FrameGate` before
returning `{ matched, reason, elapsedMs, deltaSummary }` plus the settled tree.
Supported predicates: `textAppears`, `textGone`, `elementEnabled`, `elementGone`,
`newDialog`, `regionChanged`, `regionSettled` and `anyOf`, with bounded
`timeoutMs` (up to 30000 ms) and MCP cancellation support.

On Windows, zero-size elements are omitted unless focused, while their children
remain traversable. Pass `scope: <element index>` on a read, input tool or batch
to return only that retained subtree, numbered from `[1]`; a missing root falls
back to the whole window with a notice. `scope` works on Windows and macOS; Linux
and Android refuse it.
`waitForText` searches numbered element lines, excluding headers and summaries.
Both platforms accept `{"method":"wait","ms":1500}` inside `run_actions`
(1–15000 ms, no input). Coordinates must precede every other action, including
wait. Windows `press_key` defaults to a 50 ms hold and state warns when an open
native IME may consume letter keys. v0.3.3 passed 40 fixture checks, including
the six new compact-state and wait cases, in three consecutive runs on a fresh
Windows 11 VM; a host-injected mouse move during a batch wait returned
`PERSON_ACTIVE` ([evidence](../evidence/opencu-windows-gui-2026-10-20-v0.3.3.json)).
On a public chess site in an Edge app window, a read dropped from an estimated
33,000 characters (the omitted zero-size lines added back) to 19,900, and to
13,000 when scoped to the page document.

Errors begin with a stable code that the agent sees, for example
`STOPPED_BY_PERSON:`; the same code is in `_meta["opencu/error"]`. The full
behavior is in the [engine contract](independent-engine-contract.md).
