import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { access, chmod, cp, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { createInterface } from 'node:readline';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

async function resolveSwiftEngine() {
  const candidates = [
    path.join(root, '.build/OpenCU.app/Contents/MacOS/opencu-engine'),
    path.join(root, 'native/.build/release/opencu-engine'),
  ];
  for (const candidate of candidates) {
    try {
      await access(candidate);
      return candidate;
    } catch {}
  }
  return null;
}

const PNG_100x80 = (() => {
  const buf = Buffer.alloc(24);
  buf.set([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]);
  buf.writeUInt32BE(100, 16);
  buf.writeUInt32BE(80, 20);
  return buf.toString('base64');
})();

const JPEG_120x90 = (() => {
  const bytes = [
    0xff, 0xd8,
    0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 90, 0x00, 120, 0x03, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0,
    0xff, 0xda, 0x00, 0x0c, 0x03, 1, 0, 2, 0, 3, 0, 0, 0x3f, 0,
    0x12, 0xff, 0x00, 0x34,
    0xff, 0xd9,
  ];
  return Buffer.from(bytes).toString('base64');
})();

const FIXTURE_STATE = {
  app: { id: 'dev.opencu.fixture', displayName: 'Fixture', pid: 4242, isActive: false },
  text: 'App: "Fixture"\nWindow: "Contract Window"\n[1] button OK\n[2] text field Value="hello"',
};

const FIXTURE_IMAGE_STATE = {
  ...FIXTURE_STATE,
  screenshot: { data: PNG_100x80, mimeType: 'image/png', width: 100, height: 80 },
};

const FIXTURE_JPEG_STATE = {
  ...FIXTURE_STATE,
  screenshot: { data: JPEG_120x90, mimeType: 'image/jpeg', width: 120, height: 90 },
};

/**
 * Minimal language-agnostic stdio JSON-RPC 2.0 client (no MCP SDK assumptions)
 * so both Node and Swift servers are tested against the exact wire contract.
 */
class RawStdioClient {
  constructor(command, args, env = {}) {
    this.child = spawn(command, args, {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...process.env, ...env },
    });
    this.stderr = '';
    this.child.stderr.on('data', chunk => { this.stderr += chunk.toString(); });
    this.pending = new Map();
    this.unmatched = [];
    this.unmatchedWaiters = [];
    this.nextID = 1;
    this.closed = new Promise(resolve => this.child.once('close', (code, signal) => resolve({ code, signal })));
    this.rl = createInterface({ input: this.child.stdout });
    this.rl.on('line', line => {
      if (!line.trim()) return;
      const msg = JSON.parse(line);
      if (msg.id !== undefined && msg.id !== null && this.pending.has(msg.id)) {
        const { resolve, timer } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        clearTimeout(timer);
        resolve(msg);
      } else if (this.unmatchedWaiters.length) {
        this.unmatchedWaiters.shift()(msg);
      } else {
        this.unmatched.push(msg);
      }
    });
  }

  sendRaw(raw) {
    this.child.stdin.write(raw);
  }

  notify(method, params) {
    const msg = { jsonrpc: '2.0', method, ...(params !== undefined ? { params } : {}) };
    this.child.stdin.write(JSON.stringify(msg) + '\n');
  }

  request(method, params, timeoutMs = 8000) {
    const id = this.nextID++;
    const msg = { jsonrpc: '2.0', id, method, ...(params !== undefined ? { params } : {}) };
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Timeout waiting for ${method} (id=${id}). stderr=${this.stderr}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, timer });
      this.child.stdin.write(JSON.stringify(msg) + '\n');
    });
  }

  requestWithID(id, method, params, timeoutMs = 8000) {
    const msg = { jsonrpc: '2.0', id, method, ...(params !== undefined ? { params } : {}) };
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Timeout waiting for ${method} (id=${id}). stderr=${this.stderr}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, timer });
      this.child.stdin.write(JSON.stringify(msg) + '\n');
    });
  }

  nextUnmatched(timeoutMs = 5000) {
    if (this.unmatched.length) return Promise.resolve(this.unmatched.shift());
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`Timeout waiting for unmatched error frame. stderr=${this.stderr}`)), timeoutMs);
      this.unmatchedWaiters.push(msg => { clearTimeout(timer); resolve(msg); });
    });
  }

  async initialize(protocolVersion = '2025-03-26') {
    const res = await this.request('initialize', {
      protocolVersion,
      capabilities: {},
      clientInfo: { name: 'opencu-contract-suite', version: '1.0.0' },
    });
    this.notify('notifications/initialized');
    return res;
  }

  callTool(name, args = {}, timeoutMs = 8000) {
    return this.request('tools/call', { name, arguments: args }, timeoutMs);
  }

  async close() {
    this.child.stdin.end();
    const timer = setTimeout(() => this.child.kill('SIGTERM'), 3000);
    const outcome = await this.closed;
    clearTimeout(timer);
    return outcome;
  }
}

async function createFakeBackendFixture(t, scriptBody) {
  const dir = await mkdtemp(path.join(tmpdir(), 'opencu-contract-'));
  t.after(async () => { await rm(dir, { recursive: true, force: true }); });
  const callsFile = path.join(dir, 'calls.jsonl');
  const startsFile = path.join(dir, 'starts.log');
  const backendPath = path.join(dir, 'fake-backend');
  const script = `#!${process.execPath}
import { appendFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
appendFileSync(${JSON.stringify(startsFile)}, process.pid + '\\n');
const callsFile = ${JSON.stringify(callsFile)};
const STATE = ${JSON.stringify(FIXTURE_STATE)};
const IMAGE_STATE = ${JSON.stringify(FIXTURE_IMAGE_STATE)};
const JPEG_STATE = ${JSON.stringify(FIXTURE_JPEG_STATE)};
const send = obj => process.stdout.write(JSON.stringify(obj) + '\\n');
let holdId = null;
const rl = createInterface({ input: process.stdin });
rl.on('line', line => {
  if (!line.trim()) return;
  const q = JSON.parse(line);
  appendFileSync(callsFile, line + '\\n');
  ${scriptBody}
});
`;
  await writeFile(backendPath, script);
  await chmod(backendPath, 0o700);
  return {
    dir,
    backendPath,
    calls: async () => (await readFile(callsFile, 'utf8').catch(() => '')).trim().split('\n').filter(Boolean).map(JSON.parse),
    starts: async () => (await readFile(startsFile, 'utf8').catch(() => '')).trim().split('\n').filter(Boolean).map(Number),
  };
}

async function spawnTarget(t, target, fixture, extraSwiftArgs = []) {
  if (target === 'swift') {
    const engine = await resolveSwiftEngine();
    assert.ok(engine, 'Swift opencu-engine binary must be built before running contract tests');
    const args = ['mcp', ...(fixture ? ['--test-fake-backend', fixture.backendPath] : []), ...extraSwiftArgs];
    const client = new RawStdioClient(engine, args, { HOME: fixture?.dir ?? tmpdir() });
    t.after(() => client.close());
    return client;
  }
  if (!fixture) {
    const client = new RawStdioClient(process.execPath, [path.join(root, 'src/server.mjs')]);
    t.after(() => client.close());
    return client;
  }
  const nodeRoot = path.join(fixture.dir, 'node-root');
  await cp(path.join(root, 'src'), path.join(nodeRoot, 'src'), { recursive: true });
  await symlink(path.join(root, 'node_modules'), path.join(nodeRoot, 'node_modules'), 'dir');
  await writeFile(path.join(nodeRoot, 'package.json'), JSON.stringify({ type: 'module', version: '0.9.4' }));
  const engineSlot = path.join(nodeRoot, '.build/OpenCU.app/Contents/MacOS/opencu-engine');
  await mkdir(path.dirname(engineSlot), { recursive: true });
  await symlink(fixture.backendPath, engineSlot);
  const client = new RawStdioClient(process.execPath, [path.join(nodeRoot, 'src/server.mjs')], { HOME: fixture.dir });
  t.after(() => client.close());
  return client;
}

const DEFAULT_HANDLER = `
  if (q.method === 'list_apps') return send({ id: q.id, result: [{ id: 'dev.opencu.fixture', displayName: 'Fixture', pid: 4242, isActive: false }] });
  if (q.method === 'agent_desktop_start') return send({ id: q.id, result: { state: 'running', stoppedByPerson: false, parentLocked: false } });
  if (q.method === 'agent_desktop_status') return send({ id: q.id, result: { state: 'running', stoppedByPerson: false, parentLocked: false, consent: holdId ? { window: 'Hold' } : null } });
  if (q.method === 'agent_desktop_stop') {
    if (holdId !== null) { send({ id: holdId, error: { code: 'ENGINE_ERROR', message: 'stopped' } }); holdId = null; }
    return send({ id: q.id, result: { state: 'inactive', stoppedByPerson: false, cleanup: { ok: true } } });
  }
  if (q.method === 'agent_desktop_cancel' || q.method === 'cancel_request') {
    if (holdId !== null) { send({ id: holdId, error: { code: 'ENGINE_ERROR', message: 'cancelled' } }); holdId = null; }
    return send({ id: q.id, result: { ok: true } });
  }
  if (q.method === 'get_app_state') {
    if (q.params.app === 'HoldConsent') { holdId = q.id; return; }
    if (q.params.app === 'TriggerStopEvent') {
      send({ event: 'agent_desktop', state: 'stopped', generation: 7, stoppedByPerson: true, parentLocked: false });
      return send({ id: q.id, error: { code: 'STOPPED_BY_PERSON', message: 'The person stopped this macOS connection.' } });
    }
    if (q.params.app === 'ProtectedApp' && (q.params.includeScreenshot || q.params.includeOCR)) {
      return send({ id: q.id, error: { code: 'SCREEN_CAPTURE_PROTECTED', message: 'Window sets NSWindowSharingNone (kCGWindowSharingState=0).', data: { sharingState: 0, reason: 'window_sharing_none', screenRecordingGranted: true } } });
    }
    const base = q.params.includeScreenshot ? (q.params.lossless ? IMAGE_STATE : JPEG_STATE) : STATE;
    if (q.params.includeOCR || q.params.ocrSinceSignature) {
      const unchanged = q.params.ocrSinceSignature === 'ocr1:deadbeef00000001';
      const ocr = unchanged
        ? { changed: false, ocrSignature: 'ocr1:deadbeef00000001', lineCount: 2, elapsedMs: 3, source: 'hot_frame', summaryText: 'OCR unchanged (signature: ocr1:deadbeef00000001, 2 lines).' }
        : { changed: true, ocrSignature: 'ocr1:deadbeef00000001', lineCount: 2, elapsedMs: 18, source: 'hot_frame', lines: [{ text: '林小夏', x: 40, y: 60, width: 70, height: 20, confidence: 0.99 }], summaryText: 'OCR (signature: ocr1:deadbeef00000001, 2 lines, 18 ms, source: hot_frame):\\n  "林小夏" @(40, 60, 70x20, conf=0.99)' };
      return send({ id: q.id, result: { ...base, ocr } });
    }
    return send({ id: q.id, result: base });
  }
  if (q.method === 'wait_for_change') {
    if (q.params.app === 'HoldWait') { holdId = q.id; return; }
    const base = q.params.includeScreenshot ? (q.params.lossless ? IMAGE_STATE : JPEG_STATE) : STATE;
    return send({ id: q.id, result: { matched: true, reason: 'text_appears', elapsedMs: 12, deltaSummary: 'Matched OK', ...base } });
  }
  if (q.method === 'run_actions') {
    const acts = q.params.actions ?? [];
    if (acts.some(a => a.method === 'press_key' && a.key === 'TriggerPersonStop')) {
      return send({ id: q.id, error: { code: 'STOPPED_BY_PERSON', message: 'The person stopped OpenCU.' } });
    }
    if (acts.some(a => a.method === 'click' && a.target?.title === 'MissingButton')) {
      return send({ id: q.id, error: { code: 'MACRO_DRIFT', message: 'Action 1 failed: Semantic target matched 0 live elements.', data: { stepsCompleted: 0, failedStep: 1, driftReason: 'missing', matchCount: 0 } } });
    }
    if (acts.some(a => a.guard?.ocrContains === 'WrongHeader')) {
      return send({ id: q.id, error: { code: 'MACRO_GUARD_FAILED', message: 'Action 2 local guard failed: Expected OCR text "WrongHeader" was not found.', data: { stepsCompleted: 1, failedStep: 2, guardReason: 'ocr_missing', observedOCR: ['产品讨论群'] } } });
    }
    if (acts.some(a => a.method === 'click' && a.element_index === 99)) {
      return send({ id: q.id, result: { ok: true, outcome: 'unknown', code: 'ACTION_OUTCOME_UNKNOWN', stepsCompleted: 0, actionsAttempted: 1, failedStep: 1, app: STATE.app, message: 'The app did not confirm the action. Read state before continuing; do not repeat the action automatically.' } });
    }
    const finalState = q.params.includeScreenshot ? (q.params.lossless ? IMAGE_STATE : JPEG_STATE) : STATE;
    return send({ id: q.id, result: { ok: true, stepsCompleted: acts.length, actionsAttempted: acts.length, app: STATE.app, state: finalState } });
  }
  if (q.method === 'click' && q.params.app === 'OpaqueStealer') {
    return send({ id: q.id, error: { code: 'OPAQUE_FOCUS_STOLE', message: 'This custom-drawn window stole foreground focus during background input.' } });
  }
  if (q.method === 'press_key' && q.params.key === 'TriggerPersonStop') {
    return send({ id: q.id, error: { code: 'STOPPED_BY_PERSON', message: 'The person stopped OpenCU.' } });
  }
  if (q.method === 'click' && q.params.element_index === 99) {
    return send({ id: q.id, result: { ok: true, outcome: 'unknown', app: STATE.app, message: 'The app did not confirm the action. Read state before continuing; do not repeat the action automatically.' } });
  }
  if (q.method === 'wait') return setTimeout(() => send({ id: q.id, result: { ok: true } }), Math.min(q.params.ms, 50));
  send({ id: q.id, result: { ok: true, synchronous: true } });
`;

test('Node and Swift MCP servers match exact 15-tool contract (names, required, property types, enums, annotations, <=16 KB bootstrap)', async t => {
  const nodeClient = await spawnTarget(t, 'node', null);
  const swiftClient = await spawnTarget(t, 'swift', null);

  const [nodeInit, swiftInit] = await Promise.all([nodeClient.initialize(), swiftClient.initialize()]);
  assert.equal(nodeInit.result.serverInfo.name, 'opencu');
  assert.equal(swiftInit.result.serverInfo.name, 'opencu');
  assert.equal(swiftInit.result.protocolVersion, '2025-03-26');
  assert.equal(swiftInit.result.instructions, nodeInit.result.instructions, 'Swift and Darwin Node instructions must match 1-to-1');
  assert.ok(swiftInit.result.instructions.includes('STOPPED_BY_PERSON'));
  assert.ok(swiftInit.result.instructions.includes('OPAQUE_FOCUS_STOLE'));
  assert.ok(swiftInit.result.instructions.includes('MACRO_DRIFT'));

  const [nodeList, swiftList] = await Promise.all([nodeClient.request('tools/list'), swiftClient.request('tools/list')]);
  assert.equal(nodeList.result.tools.length, 15);
  assert.equal(swiftList.result.tools.length, 15);
  assert.deepEqual(swiftList.result.tools.map(x => x.name), nodeList.result.tools.map(x => x.name));

  // Verify <= 16 KB total bootstrap payload on BOTH targets!
  for (const [label, init, list] of [['node', nodeInit, nodeList], ['swift', swiftInit, swiftList]]) {
    const totalBytes = Buffer.byteLength(init.result.instructions, 'utf8') + Buffer.byteLength(JSON.stringify(list.result), 'utf8');
    assert.ok(totalBytes <= 16384, `${label}: bootstrap payload ${totalBytes} B exceeds 16 KB`);
  }

  for (let i = 0; i < 15; i++) {
    const nt = nodeList.result.tools[i];
    const st = swiftList.result.tools[i];
    assert.equal(st.name, nt.name);
    assert.equal(st.description, nt.description, `${st.name} description`);
    assert.deepEqual(st.annotations, nt.annotations, `${st.name} annotations`);
    assert.deepEqual(st.execution, nt.execution, `${st.name} execution`);
    assert.deepEqual([...(st.inputSchema.required ?? [])].sort(), [...(nt.inputSchema.required ?? [])].sort(), `${st.name} required`);
    assert.deepEqual(Object.keys(st.inputSchema.properties).sort(), Object.keys(nt.inputSchema.properties).sort(), `${st.name} properties`);
    assert.equal(st.inputSchema.additionalProperties, nt.inputSchema.additionalProperties, `${st.name} additionalProperties`);
    for (const [prop, nProp] of Object.entries(nt.inputSchema.properties)) {
      const sProp = st.inputSchema.properties[prop];
      assert.equal(sProp.type, nProp.type, `${st.name}.${prop} type`);
      if (nProp.enum) assert.deepEqual(sProp.enum, nProp.enum, `${st.name}.${prop} enum`);
      if (nProp.minimum !== undefined) assert.equal(sProp.minimum, nProp.minimum, `${st.name}.${prop} minimum`);
      if (nProp.maximum !== undefined) assert.equal(sProp.maximum, nProp.maximum, `${st.name}.${prop} maximum`);
      if (nProp.exclusiveMinimum !== undefined) assert.equal(sProp.exclusiveMinimum, nProp.exclusiveMinimum, `${st.name}.${prop} exclusiveMinimum`);
    }
  }
  // Verify run_actions oneOf variants match 1-to-1
  const nVariants = nodeList.result.tools.find(x => x.name === 'run_actions').inputSchema.properties.actions.items.oneOf;
  const sVariants = swiftList.result.tools.find(x => x.name === 'run_actions').inputSchema.properties.actions.items.oneOf;
  assert.deepEqual(sVariants.map(v => v.properties.method.const), nVariants.map(v => v.properties.method.const));
  for (let i = 0; i < nVariants.length; i++) {
    assert.deepEqual([...sVariants[i].required].sort(), [...nVariants[i].required].sort(), `run_actions variant ${i} required`);
    assert.deepEqual(Object.keys(sVariants[i].properties).sort(), Object.keys(nVariants[i].properties).sort(), `run_actions variant ${i} properties`);
    assert.equal(sVariants[i].additionalProperties, false);
  }
});

for (const target of ['node', 'swift']) {
  test(`[${target}] initialize, ping, invalid args, normalization, and zero lazy-worker spawn before first valid call`, async t => {
    const fixture = await createFakeBackendFixture(t, DEFAULT_HANDLER);
    const client = await spawnTarget(t, target, fixture);

    await client.initialize('2024-11-05');
    const pong = await client.request('ping');
    assert.deepEqual(pong.result, {});

    const unknownMethod = await client.request('unknown/method');
    assert.equal(unknownMethod.error.code, -32601);

    const invalidCalls = [
      ['nonexistent_tool', {}],
      ['click', { app: '' }],
      ['click', { app: 'Fixture' }],
      ['click', { app: 'Fixture', element_index: 3, x: 10, y: 0 }],
      ['drag', { app: 'Fixture', from_x: 1, from_y: 2 }],
      ['agent_desktop', { action: 'start', extra: true }],
      ['get_app_state', { app: 'Fixture', region: { x: -1, y: 0, width: 10, height: 10 } }],
      ['wait_for_change', { app: 'Fixture', timeoutMs: 1000 }],
      ['wait_for_change', { app: 'Fixture', textAppears: ['OK'], timeoutMs: 30001 }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'wait', ms: 0 }] }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'wait', ms: 15001 }] }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'press_key', key: 'a', duration: 31 }] }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'click', target: {} }] }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'click', x: 10, y: 10, guard: {} }] }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'click', x: 10, y: 10, guard: { regionChanged: false } }] }],
      ['click', { app: 'Fixture', ocrTarget: '   ' }],
      ['click', { app: 'Fixture', ocrTarget: 'OK', x: 10, y: 20 }],
      ['run_actions', { app: 'Fixture', actions: [{ method: 'bogus' }] }],
    ];
    for (const [name, args] of invalidCalls) {
      const res = await client.callTool(name, args);
      assert.equal(res.result.isError, true, `${target}: expected isError for ${name} ${JSON.stringify(args)}`);
    }
    assert.deepEqual(await fixture.starts(), [], `${target}: backend must stay unstarted across initialize/tools/list/ping/invalid-args`);

    // Placeholder normalization: x:0, y:0, key:"NONE" dropped for indexed click!
    const clickRes = await client.callTool('click', { app: 'Fixture', element_index: 2, x: 0, y: 0, key: 'NONE' });
    assert.equal(clickRes.result.isError ?? false, false);
    const calls = await fixture.calls();
    assert.equal(calls[0].method, 'click');
    assert.equal(calls[0].params.element_index, 2);
    assert.equal(calls[0].params.x, undefined);
    assert.equal(calls[0].params.y, undefined);
    assert.equal(calls[0].params.key, undefined);
  });

  test(`[${target}] CoordinateState fail-closed checks (JPEG default + lossless PNG + wait_for_change + OOB + stale)`, async t => {
    const fixture = await createFakeBackendFixture(t, DEFAULT_HANDLER);
    const client = await spawnTarget(t, target, fixture);
    await client.initialize();

    // 1. Coordinate click before any screenshot -> fail closed, 0 backend calls
    const noShot = await client.callTool('click', { app: 'Fixture', x: 10, y: 10 });
    assert.equal(noShot.result.isError, true);
    assert.equal(noShot.result._meta['opencu/error'], 'SCREENSHOT_REQUIRED');
    assert.equal((await fixture.calls()).length, 0);

    // 2. Default 1x JPEG screenshot -> appends 120 x 90 guidance
    const jpegShot = await client.callTool('get_app_state', { app: 'Fixture', includeScreenshot: true, region: { x: 0.1, y: 0.1, width: 0.5, height: 0.5 } });
    assert.equal(jpegShot.result.isError ?? false, false);
    assert.ok(jpegShot.result.content.some(c => c.type === 'text' && c.text.includes('120 x 90 pixels')));
    assert.equal(jpegShot.result._meta['opencu/app'].id, 'dev.opencu.fixture');

    // 3. Lossless PNG screenshot -> appends 100 x 80 guidance
    const pngShot = await client.callTool('get_app_state', { app: 'Fixture', includeScreenshot: true, lossless: true });
    assert.equal(pngShot.result.isError ?? false, false);
    assert.ok(pngShot.result.content.some(c => c.type === 'text' && c.text.includes('100 x 80 pixels')));

    // 4. Out-of-bounds coordinates rejected fail-closed WITHOUT consuming screenshot or dispatching to backend
    const callsBeforeOob = (await fixture.calls()).length;
    for (const pt of [{ x: -1, y: 10 }, { x: 100, y: 10 }, { x: 10, y: 80 }]) {
      const oob = await client.callTool('click', { app: 'Fixture', ...pt });
      assert.equal(oob.result.isError, true);
      assert.match(oob.result.content[0].text, /outside the last screenshot \(100 x 80 pixels/);
    }
    assert.equal((await fixture.calls()).length, callsBeforeOob);

    // 5. Valid in-bounds coordinate click succeeds (and triggers new screenshot)
    const okClick = await client.callTool('click', { app: 'Fixture', x: 50, y: 40 });
    assert.equal(okClick.result.isError ?? false, false);

    // 6. wait_for_change with includeScreenshot: true refreshes JPEG coordinates (120 x 90)
    const waited = await client.callTool('wait_for_change', { app: 'Fixture', textAppears: ['OK'], includeScreenshot: true });
    assert.equal(waited.result.isError ?? false, false);
    assert.equal(JSON.parse(waited.result.content[0].text).matched, true);
    assert.ok(waited.result.content.some(c => c.type === 'text' && c.text.includes('120 x 90 pixels')));
    const clickAfterWait = await client.callTool('click', { app: 'Fixture', x: 119, y: 89 });
    assert.equal(clickAfterWait.result.isError ?? false, false);

    // 7. Text-only get_app_state invalidates screenshot -> subsequent drag rejected fail-closed
    const textOnly = await client.callTool('get_app_state', { app: 'Fixture' });
    assert.equal(textOnly.result.isError ?? false, false);
    const staleDrag = await client.callTool('drag', { app: 'Fixture', from_x: 1, from_y: 1, to_x: 20, to_y: 20 });
    assert.equal(staleDrag.result.isError, true);
    assert.equal(staleDrag.result._meta['opencu/error'], 'SCREENSHOT_REQUIRED');

    // 8. Coordinates after wait in run_actions rejected before any backend call
    const callsBefore = (await fixture.calls()).length;
    const lateCoords = await client.callTool('run_actions', {
      app: 'Fixture',
      actions: [{ method: 'wait', ms: 10 }, { method: 'click', x: 5, y: 5 }],
    });
    assert.equal(lateCoords.result.isError, true);
    assert.equal(lateCoords.result._meta['opencu/error'], 'SCREENSHOT_REQUIRED');
    assert.equal((await fixture.calls()).length, callsBefore);
  });

  test(`[${target}] native single-IPC run_actions, MACRO_DRIFT, OPAQUE_FOCUS_STOLE, unknown AX outcome, and STOPPED_BY_PERSON`, async t => {
    const fixture = await createFakeBackendFixture(t, DEFAULT_HANDLER);
    const client = await spawnTarget(t, target, fixture);
    await client.initialize();

    // Diff suppression & disableDiff
    const r1 = await client.callTool('get_app_state', { app: 'Fixture' });
    assert.match(r1.result.content[0].text, /\[1\] button OK/);
    const r2 = await client.callTool('get_app_state', { app: 'Fixture' });
    assert.match(r2.result.content[0].text, /No accessibility changes\./);
    const r3 = await client.callTool('get_app_state', { app: 'Fixture', disableDiff: true });
    assert.match(r3.result.content[0].text, /\[1\] button OK/);

    // Native single-IPC run_actions with semantic target + until + region
    const beforeBatch = (await fixture.calls()).length;
    const batchOk = await client.callTool('run_actions', {
      app: 'Fixture',
      includeScreenshot: true,
      region: { x: 0, y: 0, width: 0.5, height: 0.5 },
      actions: [
        { method: 'click', target: { role: 'AXButton', title: 'OK' }, until: { textAppears: ['OK'], timeoutMs: 1000 } },
        { method: 'press_key', key: 'Return' },
      ],
    });
    assert.equal(batchOk.result.isError ?? false, false);
    assert.equal(batchOk.result._meta['opencu/stepsCompleted'], 2);
    const batchCalls = (await fixture.calls()).slice(beforeBatch);
    assert.deepEqual(batchCalls.map(c => c.method), ['run_actions'], `${target}: macOS run_actions must execute in ONE single IPC call`);
    assert.deepEqual(batchCalls[0].params.region, { x: 0, y: 0, width: 0.5, height: 0.5 });

    // MACRO_DRIFT fail-closed propagation
    const drift = await client.callTool('run_actions', {
      app: 'Fixture',
      actions: [{ method: 'click', target: { role: 'AXButton', title: 'MissingButton' } }],
    });
    assert.equal(drift.result.isError, true);
    assert.equal(drift.result._meta['opencu/error'], 'MACRO_DRIFT');
    assert.equal(drift.result._meta['opencu/errorDetails'].driftReason, 'missing');

    // OPAQUE_FOCUS_STOLE propagation (per-app error, does not kill other apps)
    const opaqueSteal = await client.callTool('click', { app: 'OpaqueStealer', element_index: 1 });
    assert.equal(opaqueSteal.result.isError, true);
    assert.equal(opaqueSteal.result._meta['opencu/error'], 'OPAQUE_FOCUS_STOLE');

    // Vision OCR payload, unchanged signature suppression (without hiding OCR behind AX diff), guarded batch & SCREEN_CAPTURE_PROTECTED
    const ocr1 = await client.callTool('get_app_state', { app: 'Fixture', includeOCR: true });
    assert.equal(ocr1.result.isError ?? false, false);
    assert.equal(ocr1.result._meta['opencu/ocr'].changed, true);
    assert.equal(ocr1.result._meta['opencu/ocr'].ocrSignature, 'ocr1:deadbeef00000001');
    assert.equal(ocr1.result._meta['opencu/ocr'].summaryText, undefined, 'summaryText is stripped from structured _meta');
    assert.match(ocr1.result.content[0].text, /林小夏/, 'OCR summary appended even when AX tree has no changes');

    const ocr2 = await client.callTool('get_app_state', { app: 'Fixture', includeOCR: true, ocrSinceSignature: 'ocr1:deadbeef00000001' });
    assert.equal(ocr2.result.isError ?? false, false);
    assert.equal(ocr2.result._meta['opencu/ocr'].changed, false);
    assert.equal(ocr2.result._meta['opencu/ocr'].lines, undefined);
    assert.match(ocr2.result.content[0].text, /OCR unchanged/);

    // Standalone ocrTarget click returns OCR tail read without forcing full screenshot
    const ocrClick = await client.callTool('click', { app: 'Fixture', ocrTarget: { text: '林小夏', match: 'exact' } });
    assert.equal(ocrClick.result.isError ?? false, false);
    assert.equal(ocrClick.result.content.some(c => c.type === 'image'), false);
    assert.equal(ocrClick.result._meta['opencu/ocr'].ocrSignature, 'ocr1:deadbeef00000001');

    // Guarded index > 0 coordinate step allowed with fresh screenshot; MACRO_GUARD_FAILED propagates cleanly
    await client.callTool('get_app_state', { app: 'Fixture', includeScreenshot: true });
    const guardedFail = await client.callTool('run_actions', {
      app: 'Fixture',
      actions: [
        { method: 'click', x: 10, y: 10 },
        { method: 'click', x: 20, y: 20, guard: { ocrContains: 'WrongHeader' } },
      ],
    });
    assert.equal(guardedFail.result.isError, true);
    assert.equal(guardedFail.result._meta['opencu/error'], 'MACRO_GUARD_FAILED');
    assert.equal(guardedFail.result._meta['opencu/errorDetails'].guardReason, 'ocr_missing');

    // SCREEN_CAPTURE_PROTECTED propagation
    const protectedErr = await client.callTool('get_app_state', { app: 'ProtectedApp', includeScreenshot: true });
    assert.equal(protectedErr.result.isError, true);
    assert.equal(protectedErr.result._meta['opencu/error'], 'SCREEN_CAPTURE_PROTECTED');
    assert.equal(protectedErr.result._meta['opencu/errorDetails'].sharingState, 0);

    // Unknown AX outcome stops batch & clears diff
    const unk = await client.callTool('run_actions', {
      app: 'Fixture',
      actions: [{ method: 'click', element_index: 99 }, { method: 'type_text', text: 'must-not-run' }],
    });
    assert.equal(unk.result.isError ?? false, false);
    assert.equal(unk.result._meta['opencu/actionOutcome'], 'unknown');
    assert.equal(unk.result._meta['opencu/actionsAttempted'], 1);
    const afterUnk = await client.callTool('get_app_state', { app: 'Fixture' });
    assert.match(afterUnk.result.content[0].text, /\[1\] button OK/, 'diff must be cleared after unknown outcome');

    // STOPPED_BY_PERSON outside desktop mode latches input/screenshots/wait_for_change while allowing text-only get_app_state
    const stopHit = await client.callTool('run_actions', {
      app: 'Fixture',
      actions: [{ method: 'press_key', key: 'TriggerPersonStop' }, { method: 'type_text', text: 'never' }],
    });
    assert.equal(stopHit.result.isError, true);
    assert.equal(stopHit.result._meta['opencu/error'], 'STOPPED_BY_PERSON');
    const startsBefore = (await fixture.starts()).length;
    for (const [tool, args] of [
      ['click', { app: 'Fixture', x: 5, y: 5 }],
      ['paste', { app: 'Fixture', text: 'hi', format: 'text' }],
      ['activate_app', { app: 'Fixture' }],
      ['wait_for_change', { app: 'Fixture', textAppears: ['OK'] }],
      ['get_app_state', { app: 'Fixture', includeScreenshot: true }],
      ['get_app_state', { app: 'Fixture', includeOCR: true }],
    ]) {
      const refused = await client.callTool(tool, args);
      assert.equal(refused.result.isError, true);
      assert.equal(refused.result._meta['opencu/error'], 'STOPPED_BY_PERSON');
    }
    const textRead = await client.callTool('get_app_state', { app: 'Fixture' });
    assert.equal(textRead.result.isError ?? false, false);
    assert.equal((await fixture.starts()).length, startsBefore, 'never reconnects after STOPPED_BY_PERSON');
  });

  test(`[${target}] agent_desktop out-of-band notifications/cancelled and full-connection STOPPED_BY_PERSON latch`, async t => {
    const fixture = await createFakeBackendFixture(t, DEFAULT_HANDLER);
    const client = await spawnTarget(t, target, fixture);
    await client.initialize();

    const startRes = await client.callTool('agent_desktop', { action: 'start' });
    assert.equal(JSON.parse(startRes.result.content[0].text).state, 'running');

    const holdReqID = 9001;
    const holdPromise = client.requestWithID(holdReqID, 'tools/call', { name: 'get_app_state', arguments: { app: 'HoldConsent' } }, 2000).catch(() => null);
    while (!(await fixture.calls()).some(c => c.method === 'get_app_state' && c.params.app === 'HoldConsent')) {
      await new Promise(r => setTimeout(r, 10));
    }
    assert.deepEqual((await client.request('ping')).result, {});
    const statusDuringConsent = await client.callTool('agent_desktop', { action: 'status' });
    assert.ok(JSON.parse(statusDuringConsent.result.content[0].text).consent);

    client.notify('notifications/cancelled', { requestId: holdReqID, reason: 'user cancelled' });
    let sawCancel = false;
    for (let i = 0; i < 40; i++) {
      if ((await fixture.calls()).some(c => c.method === 'agent_desktop_cancel')) { sawCancel = true; break; }
      await new Promise(r => setTimeout(r, 15));
    }
    assert.equal(sawCancel, true, `${target}: notifications/cancelled must forward agent_desktop_cancel out-of-band`);
    void holdPromise;

    const stopped = await client.callTool('get_app_state', { app: 'TriggerStopEvent' });
    assert.equal(stopped.result.isError, true);
    assert.equal(stopped.result._meta['opencu/error'], 'STOPPED_BY_PERSON');
    for (const [tool, args] of [['list_apps', {}], ['get_app_state', { app: 'Fixture' }], ['click', { app: 'Fixture', element_index: 1 }], ['wait_for_change', { app: 'Fixture', textAppears: ['OK'] }], ['agent_desktop', { action: 'start' }]]) {
      const refused = await client.callTool(tool, args);
      assert.equal(refused.result.isError, true);
      assert.equal(refused.result._meta['opencu/error'], 'STOPPED_BY_PERSON');
    }
    const statusAfter = await client.callTool('agent_desktop', { action: 'status' });
    assert.equal(JSON.parse(statusAfter.result.content[0].text).stoppedByPerson, true);
  });
}

test('[swift] counterexample: malformed JSON and oversized (>4 MiB) JSON-RPC frames return clean JSON-RPC errors without crashing', async t => {
  const client = await spawnTarget(t, 'swift', null);
  await client.initialize();

  client.sendRaw('{not valid json\n');
  const parseErr = await client.nextUnmatched();
  assert.equal(parseErr.jsonrpc, '2.0');
  assert.equal(parseErr.id, null);
  assert.equal(parseErr.error.code, -32700);

  const oversized = '{"jsonrpc":"2.0","id":77,"method":"ping","params":{"pad":"' + 'x'.repeat(4_250_000) + '"}}\n';
  client.sendRaw(oversized);
  const sizeErr = await client.nextUnmatched();
  assert.equal(sizeErr.jsonrpc, '2.0');
  assert.equal(sizeErr.id, null);
  assert.equal(sizeErr.error.code, -32600);
  assert.match(sizeErr.error.message, /4194304|exceeds/i);

  const pong = await client.request('ping');
  assert.deepEqual(pong.result, {});
});

test('[swift] 5-min agent_desktop idle watchdog returns AGENT_DESKTOP_IDLE_STOPPED with zero backend dispatch', async t => {
  const fixture = await createFakeBackendFixture(t, DEFAULT_HANDLER);
  const client = await spawnTarget(t, 'swift', fixture, ['--test-idle-ms', '80']);
  await client.initialize();

  const started = await client.callTool('agent_desktop', { action: 'start' });
  assert.equal(JSON.parse(started.result.content[0].text).state, 'running');
  await new Promise(r => setTimeout(r, 240));
  const callsAfterIdle = (await fixture.calls()).length;
  assert.ok((await fixture.calls()).some(c => c.method === 'agent_desktop_stop'), 'idle watchdog must stop desktop');

  const refused = await client.callTool('get_app_state', { app: 'Fixture' });
  assert.equal(refused.result.isError, true);
  assert.equal(refused.result._meta['opencu/error'], 'AGENT_DESKTOP_IDLE_STOPPED');
  assert.equal((await fixture.calls()).length, callsAfterIdle, 'no call may reach backend after idle stop');
});

test('bin/opencu defaults to pure-Swift MCP on Darwin and supports OPENCU_USE_NODE=1 fallback', async t => {
  const engine = await resolveSwiftEngine();
  if (!engine || !engine.includes('.build/OpenCU.app/')) {
    t.skip('Requires built .build/OpenCU.app bundle');
    return;
  }
  const swiftViaBin = new RawStdioClient(path.join(root, 'bin/opencu'), ['mcp']);
  t.after(() => swiftViaBin.close());
  const swiftInit = await swiftViaBin.initialize();
  assert.equal(swiftInit.result.serverInfo.name, 'opencu');
  const swiftComm = execFileSync('/bin/ps', ['-o', 'comm=', '-p', String(swiftViaBin.child.pid)], { encoding: 'utf8' }).trim();
  assert.match(swiftComm, /opencu-engine$/);

  const nodeViaBin = new RawStdioClient(path.join(root, 'bin/opencu'), ['mcp'], { OPENCU_USE_NODE: '1' });
  t.after(() => nodeViaBin.close());
  const nodeInit = await nodeViaBin.initialize();
  assert.equal(nodeInit.result.serverInfo.name, 'opencu');
  const nodeComm = execFileSync('/bin/ps', ['-o', 'comm=', '-p', String(nodeViaBin.child.pid)], { encoding: 'utf8' }).trim();
  assert.match(nodeComm, /node$/);
});
