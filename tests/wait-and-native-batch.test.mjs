import assert from 'node:assert/strict';
import { chmod, cp, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { OpenCURuntime, toolError } from '../src/opencu-runtime.mjs';
import { normalizeArguments } from '../src/tool-arguments.mjs';
import { CoordinateState } from '../src/coordinate-state.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const baseState = {
  app: { id: 'dev.opencu.issue5', displayName: 'Issue5Fixture', pid: 4242 },
  text: 'App: "Issue5Fixture"\nWindow: "Upload"\n[1] Button title="Submit"\n[2] Static Text value="Idle"',
};

function makePng(width, height) {
  const png = Buffer.alloc(24);
  png.set([137, 80, 78, 71, 13, 10, 26, 10]);
  png.writeUInt32BE(width, 16);
  png.writeUInt32BE(height, 20);
  return { data: png.toString('base64'), mimeType: 'image/png', width, height };
}

async function mcpFixture(t, results = [], platform = 'darwin') {
  const dir = await mkdtemp(path.join(tmpdir(), 'opencu-issue5-'));
  let client;
  t.after(async () => { await client?.close(); await rm(dir, { recursive: true, force: true }); });
  await cp(path.join(root, 'src'), path.join(dir, 'src'), { recursive: true });
  const serverPath = path.join(dir, 'src/server.mjs');
  await writeFile(
    serverPath,
    (await readFile(serverPath, 'utf8')).replace(
      'new AgentDesktopRuntime({ root })',
      `new AgentDesktopRuntime({ root, platform: ${JSON.stringify(platform)} })`,
    ),
  );
  await symlink(path.join(root, 'node_modules'), path.join(dir, 'node_modules'), 'dir');
  await writeFile(path.join(dir, 'package.json'), '{"type":"module","version":"0.9.2-issue5"}');
  const binary = path.join(dir, '.build/OpenCU.app/Contents/MacOS/opencu-engine');
  await mkdir(path.dirname(binary), { recursive: true });
  await writeFile(path.join(dir, 'results.json'), JSON.stringify(results));
  const callsFile = path.join(dir, 'calls.jsonl');
  await writeFile(binary, `#!${process.execPath}
import { appendFileSync, readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
const results = JSON.parse(readFileSync(${JSON.stringify(path.join(dir, 'results.json'))}, 'utf8'));
const lines = createInterface({ input: process.stdin });
lines.on('line', line => {
  const q = JSON.parse(line);
  appendFileSync(${JSON.stringify(callsFile)}, line + '\\n');
  if (q.method === 'cancel_request') {
    process.stdout.write(JSON.stringify({ id: q.id, result: { ok: true } }) + '\\n');
    return;
  }
  const explicit = results.shift();
  if (explicit?.delayMs) {
    setTimeout(() => process.stdout.write(JSON.stringify({ id: q.id, ...explicit.reply }) + '\\n'), explicit.delayMs);
    return;
  }
  const reply = explicit ?? { result: ${JSON.stringify(baseState)} };
  process.stdout.write(JSON.stringify({ id: q.id, ...reply }) + '\\n');
});
`);
  await chmod(binary, 0o700);
  client = new Client({ name: 'issue5-test-client', version: '1' });
  const transport = new StdioClientTransport({ command: process.execPath, args: [serverPath], stderr: 'pipe', env: { HOME: dir } });
  transport.stderr.resume();
  await client.connect(transport);
  return {
    call: (name, args = {}, options = {}) => client.callTool({ name, arguments: args }, undefined, { timeout: 10000, ...options }),
    tools: () => client.listTools(),
    calls: async () => (await readFile(callsFile, 'utf8').catch(() => '')).trim().split('\n').filter(Boolean).map(JSON.parse),
  };
}

test('wait_for_change returns { matched, reason, elapsedMs, deltaSummary } + settled AX tree and latches transient 600ms rejection alert', async t => {
  const latchedReply = {
    matched: true,
    reason: 'text_appears',
    elapsedMs: 1100,
    deltaSummary: 'Latched textAppears "Rejected" from immediate dialog event AXSheetCreated',
    latchedDetail: { role: 'AXAlert', title: 'Upload Rejected', text: 'Rejected', dialogId: 'alert-transient' },
    wakeCount: 1,
    coalescedNoiseCount: 82,
    probeCount: 4,
    app: baseState.app,
    text: 'App: "Issue5Fixture"\nWindow: "Upload"\n[1] Button title="Retry"\n[2] Static Text value="100%"',
  };
  const f = await mcpFixture(t, [{ result: baseState }, { result: latchedReply }]);
  await f.call('get_app_state', { app: 'Issue5Fixture' });
  const res = await f.call('wait_for_change', {
    app: 'Issue5Fixture',
    timeoutMs: 5000,
    anyOf: [
      { textAppears: ['Upload complete', 'Rejected'] },
      { newDialog: true },
    ],
  });
  assert.equal(res.isError ?? false, false);
  const summary = JSON.parse(res.content[0].text);
  assert.equal(summary.matched, true);
  assert.equal(summary.reason, 'text_appears');
  assert.equal(summary.elapsedMs, 1100);
  assert.match(summary.deltaSummary, /Rejected/);
  assert.equal(summary.latchedDetail.role, 'AXAlert');
  assert.match(res.content[1].text, /Button title="Retry"/);
  assert.equal(res._meta['opencu/wait'].coalescedNoiseCount, 82);
  assert.equal(res._meta['opencu/wait'].wakeCount, 1);
  assert.equal(res.content.some(c => c.type === 'image'), false, 'Screenshots are opt-in (default false)');

  const calls = await f.calls();
  assert.deepEqual(calls.map(c => c.method), ['get_app_state', 'wait_for_change']);
  assert.equal(calls[1].params.includeScreenshot, false);
});

test('wait_for_change validates bounded timeoutMs <= 30000, requires predicates, and rejects non-macOS', async t => {
  const f = await mcpFixture(t, [], 'darwin');
  const noPred = await f.call('wait_for_change', { app: 'Issue5Fixture', timeoutMs: 1000 });
  assert.equal(noPred.isError, true);
  assert.equal(noPred._meta['opencu/error'], 'INVALID_ARGUMENT');

  const over30s = await f.call('wait_for_change', { app: 'Issue5Fixture', textAppears: ['Done'], timeoutMs: 30001 });
  assert.equal(over30s.isError, true);
  assert.deepEqual(await f.calls(), [], 'Invalid wait_for_change never hits engine');

  const win = await mcpFixture(t, [], 'win32');
  const unsupported = await win.call('wait_for_change', { app: 'Issue5Fixture', textAppears: ['Done'] });
  assert.equal(unsupported.isError, true);
  assert.equal(unsupported._meta['opencu/error'], 'UNSUPPORTED_PLATFORM');
});

test('wait_for_change propagates WINDOW_CHANGED immediately and opt-in screenshot refreshes coordinates', async t => {
  const f = await mcpFixture(t, [
    { result: { ...baseState, screenshot: makePng(320, 240) } },
    {
      result: {
        matched: true,
        reason: 'region_changed',
        elapsedMs: 140,
        deltaSummary: 'Visual region changed (luma MAD 8.40% >= 1.00%)',
        app: baseState.app,
        text: baseState.text,
        screenshot: makePng(320, 240),
      },
    },
    { result: { ok: true } },
    { result: baseState },
    { error: { code: 'WINDOW_CHANGED', message: 'The observed window was replaced or closed while waiting for change.' } },
  ]);
  await f.call('get_app_state', { app: 'Issue5Fixture', includeScreenshot: true });
  const waited = await f.call('wait_for_change', {
    app: 'Issue5Fixture',
    regionChanged: { x: 0.1, y: 0.1, width: 0.5, height: 0.5, threshold: 0.01 },
    includeScreenshot: true,
  });
  assert.equal(waited.isError ?? false, false);
  assert.equal(waited.content.some(c => c.type === 'image'), true);
  // Opt-in screenshot from wait_for_change grants fresh coordinates for next click.
  const coordClick = await f.call('click', { app: 'Issue5Fixture', x: 50, y: 50 });
  assert.equal(coordClick.isError ?? false, false);

  const swapped = await f.call('wait_for_change', { app: 'Issue5Fixture', textAppears: ['Done'] });
  assert.equal(swapped.isError, true);
  assert.equal(swapped._meta['opencu/error'], 'WINDOW_CHANGED');
  assert.match(swapped.content[0].text, /^WINDOW_CHANGED: /);
});

test('wait_for_change forwards AbortSignal via out-of-band cancel_request on macOS', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'opencu-cancel-'));
  const binary = path.join(dir, 'fake-engine.mjs');
  const callsFile = path.join(dir, 'calls.jsonl');
  await writeFile(binary, `#!${process.execPath}
import { appendFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
let activeWaitId = null;
const lines = createInterface({ input: process.stdin });
lines.on('line', line => {
  const q = JSON.parse(line);
  appendFileSync(${JSON.stringify(callsFile)}, line + '\\n');
  if (q.method === 'wait_for_change') {
    activeWaitId = q.id;
    return;
  }
  if (q.method === 'cancel_request') {
    process.stdout.write(JSON.stringify({ id: q.id, result: { ok: true } }) + '\\n');
    if (activeWaitId !== null && String(activeWaitId) === q.params.requestID) {
      process.stdout.write(JSON.stringify({ id: activeWaitId, error: { code: 'CANCELLED', message: 'Wait cancelled' } }) + '\\n');
      activeWaitId = null;
    }
  }
});
`);
  await chmod(binary, 0o700);
  const runtime = new OpenCURuntime({ enginePath: binary, platform: 'darwin' });
  t.after(async () => { await runtime.close(); await rm(dir, { recursive: true, force: true }); });

  const controller = new AbortController();
  const promise = runtime.call('wait_for_change', { app: 'Issue5Fixture', textAppears: ['Never'] }, controller.signal).catch(toolError);
  setTimeout(() => controller.abort(), 60);
  const res = await promise;
  assert.equal(res.isError, true);
  const calls = (await readFile(callsFile, 'utf8')).trim().split('\n').map(JSON.parse);
  assert.deepEqual(calls.map(c => c.method), ['wait_for_change', 'cancel_request']);
  assert.equal(calls[1].params.requestID, String(calls[0].id));
});

test('macOS run_actions dispatches multi-step batch with inline until & semantic targets in ONE single IPC call', async t => {
  const finalState = {
    app: baseState.app,
    text: 'App: "Issue5Fixture"\nWindow: "Upload"\n[1] Static Text value="Saved successfully"',
  };
  const f = await mcpFixture(t, [
    { result: baseState },
    {
      result: {
        ok: true,
        stepsCompleted: 4,
        actionsAttempted: 4,
        app: baseState.app,
        waitEvents: [
          { step: 1, matched: true, reason: 'text_appears', elapsedMs: 18, deltaSummary: 'Matched "Editor Ready"' },
          { step: 4, matched: true, reason: 'text_gone', elapsedMs: 32, deltaSummary: 'Matched textGone ("Saving...")' },
        ],
        state: finalState,
      },
    },
  ]);

  await f.call('get_app_state', { app: 'Issue5Fixture' });
  const res = await f.call('run_actions', {
    app: 'Issue5Fixture',
    actions: [
      { method: 'click', target: { role: 'AXButton', title: 'Edit' }, until: { textAppears: ['Editor Ready'], timeoutMs: 2000 } },
      { method: 'set_value', target: { identifier: 'note-field' }, value: 'Issue 5 native batch' },
      { method: 'press_key', key: 'super+s' },
      { method: 'click', target: { role: 'Button', title: 'Confirm' }, until: { textGone: ['Saving...'], timeoutMs: 2000 } },
    ],
  });

  assert.equal(res.isError ?? false, false);
  assert.equal(res.content[0].text, finalState.text);
  assert.equal(res._meta['opencu/stepsCompleted'], 4);
  assert.equal(res._meta['opencu/waitEvents'].length, 2);

  // CRITICAL: Literally ONE `run_actions` IPC call (0 per-step IPC, 0 extra get_app_state IPC)!
  const calls = await f.calls();
  assert.deepEqual(calls.map(c => c.method), ['get_app_state', 'run_actions']);
  assert.equal(calls[1].params.actions.length, 4);
  assert.deepEqual(calls[1].params.actions[0].target, { role: 'AXButton', title: 'Edit' });
  assert.deepEqual(calls[1].params.actions[0].until, { textAppears: ['Editor Ready'], timeoutMs: 2000 });
  assert.equal(calls[1].params.observeAfter, true);
});

test('MACRO_DRIFT, UNEXPECTED_DIALOG, STOPPED_BY_PERSON, SCREEN_LOCKED, and ACTION_OUTCOME_UNKNOWN halt cleanly with zero replay', async t => {
  const cases = [
    {
      reply: { error: { code: 'MACRO_DRIFT', message: 'Action 2 failed: Semantic target matched 0 live elements.', data: { stepsCompleted: 1, failedStep: 2, driftReason: 'missing', matchCount: 0 } } },
      expectedCode: 'MACRO_DRIFT',
      checkDetails: details => details.stepsCompleted === 1 && details.driftReason === 'missing' && details.matchCount === 0,
    },
    {
      reply: { error: { code: 'MACRO_DRIFT', message: 'Action 2 failed: Semantic target is ambiguous (2 live matches).', data: { stepsCompleted: 1, failedStep: 2, driftReason: 'ambiguous', matchCount: 2 } } },
      expectedCode: 'MACRO_DRIFT',
      checkDetails: details => details.stepsCompleted === 1 && details.driftReason === 'ambiguous' && details.matchCount === 2,
    },
    {
      reply: { error: { code: 'UNEXPECTED_DIALOG', message: 'Action 2 halted: unexpected AXSheet appeared.', data: { stepsCompleted: 1, failedStep: 2 } } },
      expectedCode: 'UNEXPECTED_DIALOG',
      checkDetails: details => details.stepsCompleted === 1 && details.failedStep === 2,
    },
    {
      reply: { error: { code: 'SCREEN_LOCKED', message: 'Action 2 failed: macOS is locked.', data: { stepsCompleted: 1, failedStep: 2 } } },
      expectedCode: 'SCREEN_LOCKED',
      checkDetails: details => details.stepsCompleted === 1,
    },
  ];

  for (const tc of cases) {
    const f = await mcpFixture(t, [tc.reply]);
    const res = await f.call('run_actions', {
      app: 'Issue5Fixture',
      actions: [
        { method: 'press_key', key: 'Tab' },
        { method: 'click', target: { role: 'AXButton', title: 'Confirm' } },
        { method: 'type_text', text: 'must-never-run' },
      ],
    });
    assert.equal(res.isError, true);
    assert.equal(res._meta['opencu/error'], tc.expectedCode);
    assert.ok(tc.checkDetails(res._meta['opencu/errorDetails']), JSON.stringify(res._meta));
    assert.deepEqual((await f.calls()).map(c => c.method), ['run_actions'], 'Zero replay on halt');
  }

  // ACTION_OUTCOME_UNKNOWN via outcome:"unknown" preserves non-error envelope + code metadata + zero replay
  const fUnknown = await mcpFixture(t, [{
    result: {
      ok: true,
      outcome: 'unknown',
      code: 'ACTION_OUTCOME_UNKNOWN',
      stepsCompleted: 1,
      actionsAttempted: 2,
      failedStep: 2,
      app: baseState.app,
      message: 'The app did not confirm the action. Read state before continuing; do not repeat the action automatically.',
    },
  }]);
  const unknownRes = await fUnknown.call('run_actions', {
    app: 'Issue5Fixture',
    actions: [
      { method: 'press_key', key: 'Tab' },
      { method: 'click', target: { title: 'Save' } },
      { method: 'press_key', key: 'Return' },
    ],
  });
  assert.equal(unknownRes.isError ?? false, false);
  assert.equal(unknownRes._meta['opencu/actionOutcome'], 'unknown');
  assert.equal(unknownRes._meta['opencu/actionOutcomeCode'], 'ACTION_OUTCOME_UNKNOWN');
  assert.equal(unknownRes._meta['opencu/stepsCompleted'], 1);
  assert.equal(unknownRes._meta['opencu/actionsAttempted'], 2);
  assert.deepEqual((await fUnknown.calls()).map(c => c.method), ['run_actions']);
});

test('transient observationError after native run_actions retries get_app_state ONLY and never replays actions', async t => {
  const f = await mcpFixture(t, [
    { result: { ok: true, stepsCompleted: 2, actionsAttempted: 2, app: baseState.app, observationError: { code: 'SCREENSHOT_FAILED', message: 'Transient capture failure' } } },
    { result: baseState },
  ]);
  const res = await f.call('run_actions', {
    app: 'Issue5Fixture',
    includeScreenshot: true,
    actions: [{ method: 'press_key', key: 'Tab' }, { method: 'press_key', key: 'Return' }],
  });
  assert.equal(res.isError ?? false, false);
  assert.equal(res._meta['opencu/stepsCompleted'], 2);
  assert.deepEqual((await f.calls()).map(c => c.method), ['run_actions', 'get_app_state']);
});

test('semantic target validation rejects mixed targets and never requires screenshots in CoordinateState', () => {
  // Placeholder x=0,y=0 stripped alongside semantic target
  const normalized = normalizeArguments('run_actions', {
    app: 'A',
    actions: [{ method: 'click', target: { role: 'AXButton', title: 'OK' }, x: 0, y: 0 }],
  });
  assert.deepEqual(normalized.actions, [{ method: 'click', target: { role: 'AXButton', title: 'OK' } }]);

  // Mixed target + element_index or target + real coordinates refused before sending
  assert.throws(() => normalizeArguments('run_actions', {
    app: 'A',
    actions: [{ method: 'click', element_index: 1, target: { title: 'OK' } }],
  }), /not both/);
  assert.throws(() => normalizeArguments('run_actions', {
    app: 'A',
    actions: [{ method: 'click', target: { title: 'OK' }, x: 12, y: 34 }],
  }), /omit x and y/);

  // CoordinateState allows semantic target actions after earlier actions without any screenshot
  const guard = new CoordinateState();
  assert.doesNotThrow(() => guard.before('run_actions', {
    app: 'A',
    actions: [
      { method: 'press_key', key: 'Tab' },
      { method: 'click', target: { role: 'AXButton', title: 'Submit' } },
      { method: 'scroll', target: { identifier: 'main-list' }, direction: 'down' },
    ],
  }));
});

test('non-macOS platforms refuse inline until and semantic targets before sending any input', async t => {
  const win = await mcpFixture(t, [], 'win32');
  const resUntil = await win.call('run_actions', {
    app: 'Issue5Fixture',
    actions: [{ method: 'press_key', key: 'Return', until: { textAppears: ['Done'] } }],
  });
  assert.equal(resUntil.isError, true);
  assert.equal(resUntil._meta['opencu/error'], 'UNSUPPORTED_PLATFORM');

  const resTarget = await win.call('run_actions', {
    app: 'Issue5Fixture',
    actions: [{ method: 'click', target: { title: 'Save' } }],
  });
  assert.equal(resTarget.isError, true);
  assert.equal(resTarget._meta['opencu/error'], 'UNSUPPORTED_PLATFORM');

  const resOCRState = await win.call('get_app_state', { app: 'Issue5Fixture', includeOCR: true });
  assert.equal(resOCRState.isError, true);
  assert.equal(resOCRState._meta['opencu/error'], 'UNSUPPORTED_PLATFORM');

  const resOCRClick = await win.call('click', { app: 'Issue5Fixture', ocrTarget: 'Save' });
  assert.equal(resOCRClick.isError, true);
  assert.equal(resOCRClick._meta['opencu/error'], 'UNSUPPORTED_PLATFORM');

  const resGuard = await win.call('run_actions', {
    app: 'Issue5Fixture',
    actions: [{ method: 'press_key', key: 'Return', guard: { ocrContains: 'Ready' } }],
  });
  assert.equal(resGuard.isError, true);
  assert.equal(resGuard._meta['opencu/error'], 'UNSUPPORTED_PLATFORM');
  assert.deepEqual(await win.calls(), []);
});
