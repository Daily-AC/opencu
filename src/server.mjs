#!/usr/bin/env node
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import path from 'node:path';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { toolError } from './opencu-runtime.mjs';
import { AgentDesktopRuntime, agentDesktopSetupCommand } from './agent-desktop.mjs';
import { normalizeArguments } from './tool-arguments.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const { version } = JSON.parse(readFileSync(path.join(root, 'package.json'), 'utf8'));
const isDarwin = process.platform === 'darwin';

const darwinInstructions = [
  'Control macOS apps locally with OpenCU. Read get_app_state first; prefer element indexes; set includeScreenshot before coords, or includeOCR (+ ocrSinceSignature) on custom-drawn windows.',
  'Actions return state; run_actions runs 1-16 steps in-process with target (MACRO_DRIFT), ocrTarget (OCR_AMBIGUOUS), guard (MACRO_GUARD_FAILED), and until; wait_for_change waits <=30s. Unconfirmed AX actions stop without replay; read get_app_state first.',
  'Use paste for Unicode/multiline; verify results; input runs in background (activate_app only if foreground needed); avoid concurrent sessions per app.',
  'STOPPED_BY_PERSON latches this connection: never reconnect/retry without permission (text-only reads stay allowed outside agent_desktop).',
  'agent_desktop opens a virtual display + watch-only preview; explicit get_app_state asks per-window consent; admitted opaque windows allow guarded input (OPAQUE_FOCUS_STOLE latches on steal); denied/expired stay read-only. No activate_app in desktop mode; stop when done (5m idle -> AGENT_DESKTOP_IDLE_STOPPED); pauses while locked.',
].join(' ');

const defaultInstructions = 'Control desktop applications with the independent OpenCU engine. Read get_app_state before input. Use observed element indexes; request screenshots before coordinate input. Actions normally return updated state, and run_actions executes a short known sequence before one final read. An unconfirmed accessibility action instead returns an unknown-outcome notice and stops the batch; explicitly read get_app_state before continuing. Use paste for Unicode or multiline text. Verify the actual result before reporting success. Activate an app only when foreground focus is needed. Do not operate the same app concurrently from different sessions. Respect user authorization and your host approval rules. Input is never automatically replayed. On STOPPED_BY_PERSON the person stopped this macOS connection: never reconnect or retry on your own; wait for explicit permission. Text-only state may continue only outside agent desktop mode. On macOS, input normally runs in the background. agent_desktop start automatically opens a virtual display and watch-only preview. An explicit get_app_state asks the person before moving each exact window by default; denied/expired windows remain read-only. Do not call activate_app in desktop mode. Call agent_desktop stop as soon as the task no longer needs it; an unused macOS desktop stops itself after 5 idle minutes and the next app call returns AGENT_DESKTOP_IDLE_STOPPED. Closing or minimizing the macOS preview only tucks it into the Dock; a person Stop (preview, menu bar or macOS Stop Sharing) latches the whole connection; only status/cleanup remain available. macOS pauses while locked, and opaque foreground-only apps remain unsupported outside admitted agent desktop windows. On Windows, agent_desktop start opens a visible separate session after one-time setup; all app tools then run there while the person uses their own desktop. Closing that window permanently stops this connection. Never bypass a stop by switching desktops or reconnecting. Ordinary Windows input requires verified foreground focus within its selected session. Exception: only in an agent desktop whose parent is locked, indexed single-left unmodified click, set_value via ValuePattern, and listed perform_secondary_action use control patterns without foreground or synthetic input; other input returns SCREEN_LOCKED. A pattern success with no observed accessibility change is an unknown outcome; read get_app_state and do not replay. If the target is not foreground, input and activate_app can bring it forward only after 10 seconds without human keyboard or mouse activity; otherwise they return PERSON_ACTIVE without changing foreground or sending input. Stop on PERSON_ACTIVE and never retry it. Windows supports drag and plain-text paste, but not select_text. Physical Escape latches USER_STOPPED on Windows: never reconnect or retry without explicit permission. Linux (X11) follows the same foreground rules: input brings the target window forward only after 10 seconds without human keyboard or mouse input, human input during a call returns PERSON_ACTIVE, and physical Escape latches USER_STOPPED. Linux supports select_text and plain-text paste. OpenCU runs locally, respects OS permissions, and requires no account or particular agent identity.';

const server = new McpServer(
  { name: 'opencu', version },
  { instructions: isDarwin ? darwinInstructions : defaultInstructions },
);
const runtime = new AgentDesktopRuntime({ root });

// Only a host notification, never a tool. Do not count display hints as use.
if (isDarwin) server.server.setNotificationHandler(z.object({
  method: z.literal('notifications/opencu/preview'),
  params: z.strictObject({ preview: z.uuid(), sequence: z.int().positive(), active: z.boolean() }),
}), ({ params }) => runtime.preview(params));

// Raw base schemas for deduplicated secondary tools and run_actions union branches.
const rawApp = z.string().min(1);
const rawElementIndex = z.number().int();
const rawDuration = z.number().finite().min(0).max(30).optional();
const rawScope = z.number().int().min(1).optional();
const rawCoord = z.number().finite().optional();
const strictRegion = z.object({
  x: z.number().finite().min(0),
  y: z.number().finite().min(0),
  width: z.number().finite().positive(),
  height: z.number().finite().positive(),
}).strict();
const rawRegion = strictRegion.optional();
const compactObject = z.looseObject({});
const compactRegionCondition = z.union([z.boolean(), compactObject]);
const compactOCRTarget = z.union([z.string().min(1), compactObject]);
const rawStateOptions = {
  scope: rawScope,
  disableDiff: z.boolean().optional(),
  includeScreenshot: z.boolean().optional(),
  lossless: z.boolean().optional(),
  region: isDarwin ? compactObject.optional() : rawRegion,
  includeOCR: z.boolean().optional(),
  ocrSinceSignature: z.string().min(1).optional(),
  waitForText: z.string().min(1).optional(),
  waitTimeoutMs: z.number().int().min(0).max(15000).optional(),
};

// Full strict runtime validators for semantic targets, OCR targets, step guards, and wait conditions.
const semanticTarget = z.object({
  role: z.string().min(1).optional(),
  title: z.string().min(1).optional(),
  identifier: z.string().min(1).optional(),
}).strict().refine(value => Boolean(value.role || value.title || value.identifier), {
  message: 'Semantic target requires at least one of role, title, or identifier.',
});
const nonEmptyTrimmedString = z.string().refine(value => value.trim().length > 0, {
  message: 'Expected nonempty string.',
});
const nonEmptyStringOrList = z.union([nonEmptyTrimmedString, z.array(nonEmptyTrimmedString).min(1)]);
const strictOCRTarget = z.union([
  nonEmptyTrimmedString,
  z.object({
    text: nonEmptyTrimmedString,
    match: z.enum(['contains', 'exact', 'regex']).optional(),
    region: strictRegion.optional(),
  }).strict().superRefine((value, ctx) => {
    if (value.match === 'regex') {
      try { new RegExp(value.text.trim()); }
      catch (err) { ctx.addIssue({ code: 'custom', message: `ocrTarget regex is invalid: ${err.message}` }); }
    }
  }),
]);
const strictStepGuard = z.object({
  ocrContains: nonEmptyStringOrList.optional(),
  ocrExact: nonEmptyTrimmedString.optional(),
  ocrNotContains: nonEmptyStringOrList.optional(),
  region: strictRegion.optional(),
  regionChanged: z.boolean().optional(),
  threshold: z.number().finite().gt(0).lte(1).optional(),
}).strict().refine(
  value => Boolean(value.ocrContains || value.ocrExact || value.ocrNotContains || value.regionChanged === true),
  { message: 'guard requires at least one active assertion (ocrContains, ocrExact, ocrNotContains, or regionChanged: true).' },
);
const regionROIFields = {
  x: z.number().finite().min(0).optional(),
  y: z.number().finite().min(0).optional(),
  width: z.number().finite().positive().optional(),
  height: z.number().finite().positive().optional(),
  threshold: z.number().finite().gt(0).lte(1).optional(),
  coordSpace: z.enum(['normalized', 'pixel']).optional(),
};
const regionChangedValidator = z.union([z.boolean(), z.object(regionROIFields).strict()]);
const regionSettledValidator = z.union([z.boolean(), z.object({
  ...regionROIFields,
  settleMs: z.number().int().min(0).max(30000).optional(),
  requireChange: z.boolean().optional(),
}).strict()]);
const waitPredicateFields = {
  textAppears: z.array(z.string().min(1)).min(1).optional(),
  textGone: z.array(z.string().min(1)).min(1).optional(),
  elementEnabled: semanticTarget.optional(),
  elementGone: semanticTarget.optional(),
  newDialog: z.boolean().optional(),
  regionChanged: regionChangedValidator.optional(),
  regionSettled: regionSettledValidator.optional(),
};
const strictWaitPredicate = z.object(waitPredicateFields).strict();
const strictWaitCondition = z.object({
  ...waitPredicateFields,
  anyOf: z.array(strictWaitPredicate).min(1).optional(),
  timeoutMs: z.number().int().min(0).max(30000).optional(),
  pollIntervalMs: z.number().int().min(25).max(1000).optional(),
  coalesceMs: z.number().int().min(0).max(500).optional(),
}).strict();

// Compact schema representations keep total macOS bootstrap <= 16 KB while the
// tool handler enforces strict validators on every call.
const app = isDarwin
  ? rawApp
  : rawApp.describe('App name or full app path; macOS bundle ID; macOS and Windows pid:<pid>; Windows process name, window title fragment, or Start-menu shortcut name; Linux desktop entry name, executable name or window title fragment');
const primaryApp = isDarwin
  ? rawApp.describe('Name, bundle ID, path, or pid:<pid>')
  : app;
const element_index = isDarwin
  ? rawElementIndex
  : rawElementIndex.describe('Element index from the latest returned app state');
const duration = isDarwin
  ? rawDuration
  : rawDuration.describe('Seconds to hold before releasing, from 0 to 30. Windows press_key defaults to 0.05 seconds when omitted; explicit 0 remains allowed.');
const scope = isDarwin
  ? rawScope
  : rawScope.describe('macOS and Windows: element index from the latest returned state. Read only its retained subtree, renumbered from [1], including after actions. If it disappears, return the whole window with a notice. Linux returns INVALID_ARGUMENT.');
const primaryStateOptions = isDarwin ? {
  scope: rawScope.describe('Subtree root'),
  disableDiff: z.boolean().optional(),
  includeScreenshot: z.boolean().optional().describe('1x <=1280px JPEG'),
  lossless: z.boolean().optional().describe('PNG'),
  region: rawRegion.describe('ROI (0-1 or pt)'),
  includeOCR: z.boolean().optional().describe('Vision OCR'),
  ocrSinceSignature: z.string().min(1).optional(),
  waitForText: z.string().min(1).optional(),
  waitTimeoutMs: z.number().int().min(0).max(15000).optional(),
} : {
  scope,
  disableDiff: z.boolean().optional(),
  includeScreenshot: z.boolean().optional().describe('Default false. Use true for visual content or coordinate input; omit for indexed controls, menus, dialogs and text editing.'),
  lossless: z.boolean().optional().describe('Capture lossless PNG instead of JPEG when supported.'),
  region: rawRegion.describe('Optional ROI crop in normalized 0-1 or window-local points.'),
  includeOCR: z.boolean().optional().describe('macOS only: run local Apple Vision OCR and return lines with window-local coordinates and signature.'),
  ocrSinceSignature: z.string().min(1).optional().describe('macOS only: previous ocrSignature to suppress unchanged OCR lines or emit text diffs.'),
  waitForText: z.string().min(1).optional().describe('Wait for exact, case-sensitive text in element lines only (within scope when supplied), excluding headers and window summaries, without UI actions. Use only a known expected label during a real load; omit on ordinary reads.'),
  waitTimeoutMs: z.number().int().min(0).max(15000).optional().describe('Polling deadline for waitForText; defaults to 5000 ms. Native call timeouts remain separate.'),
};
const secondaryStateOptions = isDarwin ? rawStateOptions : primaryStateOptions;

const point = isDarwin ? {
  element_index: rawElementIndex.optional(),
  x: rawCoord,
  y: rawCoord,
} : {
  element_index: element_index.optional(),
  x: rawCoord.describe('X pixel coordinate in the most recently returned app-window screenshot; requires a screenshot after the last UI action.'),
  y: rawCoord.describe('Y pixel coordinate in that same app-window screenshot.'),
};

const rawMouseButton = z.enum(['left', 'right', 'middle', 'l', 'r', 'm']).optional();
const rawClickCount = z.number().int().min(1).max(3).optional();
const rawClickKey = z.string().trim().min(1).optional();
const rawScrollDirection = z.enum(['up', 'down', 'left', 'right', 'u', 'd', 'l', 'r']);
const rawPages = z.number().positive().optional();
const rawPasteFormat = z.enum(['text', 'md', 'html']);
const rawSelectionType = z.enum(['text', 'cursor_before', 'cursor_after']).optional();

const definitions = {
  get_app_state: {
    description: isDarwin
      ? 'Read app state (launches if needed). Set includeScreenshot or includeOCR for visuals/text.'
      : 'Start here: read the requested app by name or platform-specific identifier; it launches if needed. A locked Windows agent desktop can launch without OpenCU activating the window. Windows elevation-required launches return LAUNCH_FAILED with guidance for the person; OpenCU never elevates the program. Text normally suffices for menus, dialogs, indexed controls and text editing. Request an image for visual content or coordinates. For separately saved edits, create and verify the destination copy before editing because apps may autosave the source. Verify the saved result and any required source preservation before reporting completion; an action success only confirms input was sent.',
    schema: { app: primaryApp, ...primaryStateOptions }, readOnly: true,
  },
  click: {
    description: isDarwin
      ? 'Click element_index, ocrTarget, or (x,y). Coords return screenshot; menu bar lists items.'
      : 'Click an observed control, including buttons and checkboxes, or a fresh screenshot coordinate. In a locked Windows agent desktop, use a single left indexed click without modifiers or duration. Returns updated state: indexed clicks return text; coordinate clicks also return a new screenshot for the next action. On macOS, clicking a menu bar item or submenu lists its items without displaying a menu; clicking a listed menu item runs its command.',
    schema: {
      app,
      ...point,
      ocrTarget: compactOCRTarget.optional(),
      mouse_button: rawMouseButton,
      click_count: rawClickCount,
      key: isDarwin ? rawClickKey : rawClickKey.describe('Modifier chord held during the click, such as Shift or super.'),
      duration,
    },
    batchSchema: {
      element_index: rawElementIndex.optional(),
      x: rawCoord,
      y: rawCoord,
      ocrTarget: compactOCRTarget.optional(),
      mouse_button: rawMouseButton,
      click_count: rawClickCount,
      key: rawClickKey,
      duration: rawDuration,
    },
  },
  drag: {
    description: isDarwin
      ? 'Drag in fresh screenshot; returns state + screenshot.'
      : 'Drag inside the fresh app-window screenshot and return a new screenshot and state. To crop a side while preserving height: zoom out for margins, Select All, then move only the middle left/right selection handle horizontally. Keep the existing top/bottom selection edges; verify dimensions in Inspector. Window borders resize the window.',
    schema: { app, from_x: z.number().finite(), from_y: z.number().finite(), to_x: z.number().finite(), to_y: z.number().finite() },
    batchSchema: { from_x: z.number().finite(), from_y: z.number().finite(), to_x: z.number().finite(), to_y: z.number().finite() },
  },
  paste: {
    description: isDarwin
      ? 'Paste text/md/html into focused field; restores clipboard.'
      : 'Paste text, Markdown, or HTML into the focused field (Windows and Linux: plain text only). Prefer this for Unicode or multiline text. Verify focus and the resulting value. Restores the previous clipboard unless another app changed it during the operation.',
    schema: { app, text: z.string(), format: rawPasteFormat },
    batchSchema: { text: z.string(), format: rawPasteFormat },
  },
  press_key: {
    description: isDarwin
      ? 'Send xdotool key/chord (e.g. Return, super+a; super=Command).'
      : 'Send a key or key combination to the app, using xdotool-style syntax such as Return or ctrl+a. super is Command on macOS, the Windows key on Windows and Super on Linux. Windows holds an omitted duration for 50 ms so frame-polled games can detect taps. If state warns of native IME mode, letter keys may reach the input method; type_text and paste are unaffected.',
    schema: { app, key: z.string().min(1), duration },
    batchSchema: { key: z.string().min(1), duration: rawDuration },
  },
  type_text: {
    description: isDarwin
      ? 'Type Unicode text (use paste for multiline).'
      : 'Type Unicode text into the observed app. Newlines may submit forms; use paste for multiline content. Verify the resulting value.',
    schema: { app, text: z.string() },
    batchSchema: { text: z.string() },
  },
  scroll: {
    description: isDarwin
      ? 'Scroll element_index or (x,y); coords return screenshot.'
      : 'Scroll an observed element or fresh screenshot coordinate. Returns current state: text for indexed input, plus a new screenshot for coordinate input.',
    schema: { app, ...point, direction: rawScrollDirection, pages: rawPages },
    batchSchema: { element_index: rawElementIndex.optional(), x: rawCoord, y: rawCoord, direction: rawScrollDirection, pages: rawPages },
  },
  set_value: {
    description: isDarwin
      ? 'Set value on a settable element.'
      : 'Set a value only on an element explicitly marked settable in the current tree, then return app state. Use click for buttons and checkboxes. In a locked-parent Windows agent desktop this requires ValuePattern; RangeValue is not available there. Verify the resulting value; web application input handlers may behave differently from typing or pasting.',
    schema: { app, element_index, value: z.string() },
    batchSchema: { element_index: rawElementIndex.optional(), value: z.string() },
  },
  select_text: {
    description: isDarwin
      ? 'Select text or place cursor in editable element.'
      : 'Not yet supported on Windows. Select matching text, or place the cursor beside it, in an observed editable element.',
    schema: { app, element_index, text: z.string(), prefix: z.string().optional(), suffix: z.string().optional(), selection_type: rawSelectionType },
    batchSchema: { element_index: rawElementIndex.optional(), text: z.string(), prefix: z.string().optional(), suffix: z.string().optional(), selection_type: rawSelectionType },
  },
  perform_secondary_action: {
    description: isDarwin
      ? 'Run exposed AX action from latest state.'
      : 'Perform an accessibility action exposed by the latest app state. Do not invent action names. A locked-parent Windows agent desktop calls the listed pattern directly without pointer fallback. On macOS, AXShowMenu and AXScrollToVisible are omitted from listings because nearly every element supports them.',
    schema: { app, element_index, action: z.string().min(1) },
    batchSchema: { element_index: rawElementIndex.optional(), action: z.string().min(1) },
  },
};

for (const definition of Object.values(definitions)) {
  if (!definition.readOnly) definition.schema.scope = scope;
}

const targetCapableInBatch = new Set(['click', 'scroll', 'set_value', 'select_text', 'perform_secondary_action']);
definitions.run_actions = {
  description: isDarwin
    ? 'Run 1-16 steps in-process before one read. Supports wait, target (MACRO_DRIFT), ocrTarget, guard (MACRO_GUARD_FAILED), until. Unguarded coords first.'
    : 'Run a short known sequence and return its final state. On macOS, executes in-process inside the native Swift engine with zero per-step IPC, supporting optional per-step inline `until` local waits, local pre-step `guard` assertions (MACRO_GUARD_FAILED), OCR target clicking (`ocrTarget`), and semantic `target` matching ({ role, title, identifier }, failing closed with MACRO_DRIFT if missing, disabled, or ambiguous). Single-action tools already return text state; use this for several known actions or an inline final screenshot. Accepts {"method":"wait","ms":N} for 1–15000 ms on every platform; wait sends no input and honours person stops. Unguarded coordinate input must be first (including before any wait) and use a fresh screenshot. Stops on error, unexpected dialog, window change, MACRO_DRIFT, MACRO_GUARD_FAILED, or an unknown accessibility action outcome without replay; earlier actions may have run.',
  schema: {
    app,
    actions: z.array(z.discriminatedUnion('method', Object.entries(definitions)
      .filter(([name, definition]) => !definition.readOnly && name !== 'activate_app')
      .map(([method, definition]) => {
        const fields = { ...(definition.batchSchema ?? Object.fromEntries(Object.entries(definition.schema).filter(([key]) => !['app', 'scope'].includes(key)))) };
        if (targetCapableInBatch.has(method)) {
          fields.target = compactObject.optional();
        }
        fields.guard = compactObject.optional();
        fields.until = compactObject.optional();
        return z.object({ method: z.literal(method), ...fields }).strict();
      }).concat([z.object({
        method: z.literal('wait'),
        ms: z.number().int().min(1).max(15000),
        until: compactObject.optional(),
      }).strict()]))).min(1).max(16),
    ...secondaryStateOptions,
  },
};

definitions.wait_for_change = {
  description: isDarwin
    ? 'Bounded wait (<=30s) via AXObserver, 100ms poll, 160x120 FrameGate. Latches newDialog/textAppears; WINDOW_CHANGED on swap.'
    : 'Opt-in bounded local wait (max 30s) on one previously observed macOS window using AXObserver notifications, bounded 100 ms scoped fallback polling, and optional 160x120 luma MAD FrameGate for canvas regions. Coalesces noisy progress ticks while immediately latching new AXSheet/AXDialog/AXAlert and textAppears without debounce. Immediately terminates with WINDOW_CHANGED if the observed window is replaced. Returns { matched, reason, elapsedMs, deltaSummary } plus the settled accessibility tree (screenshots opt-in).',
  schema: {
    app,
    textAppears: z.array(z.string().min(1)).min(1).optional(),
    textGone: z.array(z.string().min(1)).min(1).optional(),
    elementEnabled: compactObject.optional(),
    elementGone: compactObject.optional(),
    newDialog: z.boolean().optional(),
    regionChanged: compactRegionCondition.optional(),
    regionSettled: compactRegionCondition.optional(),
    anyOf: z.array(compactObject).min(1).optional(),
    timeoutMs: z.number().int().min(0).max(30000).optional(),
    pollIntervalMs: z.number().int().min(25).max(1000).optional(),
    coalesceMs: z.number().int().min(0).max(500).optional(),
    scope: rawScope,
    disableDiff: z.boolean().optional(),
    includeScreenshot: z.boolean().optional(),
    lossless: z.boolean().optional(),
    region: isDarwin ? compactObject.optional() : rawRegion,
    includeOCR: z.boolean().optional(),
    ocrSinceSignature: z.string().min(1).optional(),
  },
  readOnly: true,
};

definitions.list_apps = {
  description: isDarwin
    ? 'List apps when target is unknown.'
    : 'Discover app names and running state when the target is unknown. If the task names an app, start with get_app_state directly.',
  schema: {}, readOnly: true,
};
definitions.activate_app = {
  description: isDarwin
    ? 'Bring app forward and return its state.'
    : 'Bring the requested app forward and return its state. Use when foreground interaction is required. On Windows and Linux, changing foreground requires 10 seconds without human keyboard or mouse activity; otherwise PERSON_ACTIVE is returned with no foreground change or input. Inspect the returned window before input and do not compete with user activity.',
  schema: { app, ...Object.fromEntries(Object.entries(secondaryStateOptions).filter(([key]) => key !== 'scope')) },
};
definitions.agent_desktop = {
  description: isDarwin
    ? 'Start/stop/status virtual display (watch-only preview, 60s consent, 5m idle stop, person Stop latches).'
    : `Start, stop or inspect a visible agent workspace. Windows: a separate child session for all app tools; the view is watch-only until clicked and returns to watch-only on deactivation. While the parent is locked, reads/screenshots and supported indexed single-left unmodified click (no duration), set_value via ValuePattern, and listed perform_secondary_action remain available; other input returns SCREEN_LOCKED. Status reports parentLocked; the child is invisible behind the lock screen and nothing is replayed on unlock. Stop logs off child apps, so unsaved work can be lost. First-time enablement: ${agentDesktopSetupCommand(process.platform === 'win32' ? root : undefined)}. Updates prepare helpers without elevation; never supply credentials. macOS: automatically opens a virtual monitor in the same session with an always watch-only preview. Only explicit get_app_state asks local per-window consent by default (60 seconds); denied/expired or nonmovable windows stay reduced/read-only. Already-present same-process windows inherit admission; other processes need approval. The person may keep using the Mac during start and moves. A move stops only if the person starts using that window (its app comes forward or a mouse button is held over it): AGENT_DISPLAY_PERSON_ACTIVE undoes only that move; do not retry automatically. Background-capable windows only, no activate_app; app launch may appear on the person's display. macOS pauses while locked and requires fresh state after unlock. Stop/EOF restores eligible moved windows and leaves apps/unsaved content open; windows that left the display are left alone. Stop the desktop when the task no longer needs it. macOS stops it after 5 minutes without calls (not while consent is pending or the Mac is locked); the next app call returns AGENT_DESKTOP_IDLE_STOPPED with no input sent, until agent_desktop is called again. A person stop permanently latches the connection: on Windows closing the window or physical Escape in the interactive view; on macOS the preview's Stop, menu Stop or system Stop Sharing (closing or minimizing the macOS preview only tucks it into the Dock, where the person can reopen it). Only status/cleanup remain; never restart or reconnect around a person stop. EOF cleans up; failures never fall back or replay input.`,
  schema: { action: z.enum(['start', 'stop', 'status']) },
};

function validateNestedSchemas(name, args) {
  const fail = (message) => Object.assign(new Error(message), { code: 'INVALID_ARGUMENT' });
  if (args.region !== undefined && ['run_actions', 'activate_app', 'wait_for_change'].includes(name)) {
    const parsed = strictRegion.safeParse(args.region);
    if (!parsed.success) throw fail(`Invalid region: ${parsed.error.issues[0]?.message ?? 'invalid region'}`);
  }
  if (name === 'click' && args.ocrTarget !== undefined) {
    const parsed = strictOCRTarget.safeParse(args.ocrTarget);
    if (!parsed.success) throw fail(`Invalid ocrTarget: ${parsed.error.issues[0]?.message ?? 'invalid ocrTarget'}`);
  }
  if (name === 'wait_for_change') {
    const cond = {};
    for (const key of ['textAppears', 'textGone', 'elementEnabled', 'elementGone', 'newDialog', 'regionChanged', 'regionSettled', 'anyOf', 'timeoutMs', 'pollIntervalMs', 'coalesceMs']) {
      if (args[key] !== undefined) cond[key] = args[key];
    }
    const parsed = strictWaitCondition.safeParse(cond);
    if (!parsed.success) throw fail(`Invalid wait_for_change condition: ${parsed.error.issues[0]?.message ?? 'invalid arguments'}`);
  } else if (name === 'run_actions' && Array.isArray(args.actions)) {
    for (const [index, action] of args.actions.entries()) {
      if (action.target !== undefined) {
        const parsed = semanticTarget.safeParse(action.target);
        if (!parsed.success) throw fail(`Action ${index + 1} invalid target: ${parsed.error.issues[0]?.message ?? 'invalid target'}`);
      }
      if (action.ocrTarget !== undefined) {
        const parsed = strictOCRTarget.safeParse(action.ocrTarget);
        if (!parsed.success) throw fail(`Action ${index + 1} invalid ocrTarget: ${parsed.error.issues[0]?.message ?? 'invalid ocrTarget'}`);
      }
      if (action.guard !== undefined) {
        const parsed = strictStepGuard.safeParse(action.guard);
        if (!parsed.success) throw fail(`Action ${index + 1} invalid guard: ${parsed.error.issues[0]?.message ?? 'invalid guard'}`);
      }
      if (action.until !== undefined) {
        const parsed = strictWaitCondition.safeParse(action.until);
        if (!parsed.success) throw fail(`Action ${index + 1} invalid until condition: ${parsed.error.issues[0]?.message ?? 'invalid until'}`);
      }
    }
  }
}

// Linux has no agent desktop: an agent-owned Linux desktop is already separate from people.
if (process.platform === 'linux') delete definitions.agent_desktop;

for (const [name, definition] of Object.entries(definitions)) {
  const observedAction = !definition.readOnly && !['run_actions', 'activate_app', 'agent_desktop'].includes(name);
  server.registerTool(name, {
    description: definition.description + (!isDarwin && observedAction && !['click', 'drag', 'scroll'].includes(name) ? ' Returns the updated accessibility state after the action; a separate text-only get_app_state is normally unnecessary. Request a new screenshot before later coordinate input.' : ''),
    inputSchema: name === 'agent_desktop' ? z.strictObject(definition.schema) : definition.schema,
    annotations: { readOnlyHint: !!definition.readOnly, openWorldHint: true },
  }, async (args, extra) => {
    try {
      validateNestedSchemas(name, args);
      return await runtime.call(name, normalizeArguments(name, args), extra.signal);
    } catch (error) {
      return toolError(error);
    }
  });
}

const transport = new StdioServerTransport();
let shutdown;
const close = () => { shutdown ??= runtime.close().finally(() => process.exit(0)); };
server.server.onclose = close;
process.stdin.once('end', close);
for (const signal of ['SIGINT', 'SIGTERM']) {
  process.once(signal, close);
}
await server.connect(transport);
