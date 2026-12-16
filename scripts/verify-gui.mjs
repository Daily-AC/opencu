#!/usr/bin/env node
// Real desktop acceptance using two disposable, locally built AppKit apps.
// Requires the user's existing Accessibility and Screen Recording grants.
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, rm, readFile, writeFile, copyFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as pause } from 'node:timers/promises';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const area = path.join(root, '.cache/opencu-gui-acceptance');
await mkdir(area, { recursive: true });
const fixtureArea = await mkdtemp(path.join(area, 'run-'));
const owned = [];
const checks = [];
let client;
let sequence = 0;
let tree = '';
// Call timing is reported on failure to locate intermittent focus changes.
const trace = [];
const report = {
  timestamp: new Date().toISOString(),
  test: 'independent-background-gui',
  backend: process.env.OPENCU_USE_NODE === '1' ? 'node' : 'pure-swift',
  checks,
};
const engine = path.join(root, '.build/OpenCU.app/Contents/MacOS/opencu-engine');
report.engine_sha256 = createHash('sha256').update(await readFile(engine)).digest('hex');

async function buildFixture(name, identifier, executable) {
  const app = path.join(area, name + '.app');
  const contents = path.join(app, 'Contents');
  await mkdir(path.join(contents, 'MacOS'), { recursive: true });
  await writeFile(path.join(contents, 'Info.plist'), `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>${identifier}</string>
<key>CFBundleExecutable</key><string>OpenCUFixture</string><key>CFBundleName</key><string>${name}</string>
<key>CFBundlePackageType</key><string>APPL</string><key>NSHighResolutionCapable</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string></dict></plist>`);
  await copyFile(executable, path.join(contents, 'MacOS/OpenCUFixture'));
  execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', '--identifier', identifier, app], { stdio: 'pipe' });
  return app;
}

async function readState(file) {
  return JSON.parse(await readFile(file, 'utf8'));
}

async function waitUntil(predicate, label, attempts = 50) {
  for (let attempt = 0; attempt < attempts; attempt++) {
    try { if (await predicate()) return; } catch {}
    await pause(100);
  }
  throw new Error('Timed out: ' + label);
}

// macOS 14+ may refuse a background-launched app's own activation request.
// If the fixture is not frontmost within 3 s, ask LaunchServices to bring it
// forward (no redirected streams; fixtures only).
async function bringForward(appPath, file, pid, label) {
  try { await waitUntil(async () => (await readState(file)).frontmostPID === pid, label, 30); return; } catch {}
  execFileSync('/usr/bin/open', ['-a', appPath]);
  await waitUntil(async () => (await readState(file)).frontmostPID === pid, label);
}

async function stop(child) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  const done = new Promise(resolve => child.once('exit', resolve));
  child.kill('SIGTERM');
  await done;
}

try {
  const executable = path.join(area, 'OpenCUFixture');
  execFileSync('/usr/bin/xcrun', ['swiftc', path.join(root, 'tests/fixtures/OpenCUFixture.swift'),
    '-target', 'arm64-apple-macosx14.0', '-framework', 'AppKit', '-o', executable], { stdio: 'pipe' });
  const app = await buildFixture('OpenCU Test Target', 'dev.opencu.test.target', executable);
  const sentinelApp = await buildFixture('OpenCU Foreground Sentinel', 'dev.opencu.test.sentinel', executable);
  const targetFile = path.join(fixtureArea, 'target.json');
  const sentinelFile = path.join(fixtureArea, 'sentinel.json');
  const target = spawn(path.join(app, 'Contents/MacOS/OpenCUFixture'), ['--output', targetFile], { stdio: 'ignore' });
  owned.push(target);
  await bringForward(app, targetFile, target.pid, 'target launch');
  const sentinel = spawn(path.join(sentinelApp, 'Contents/MacOS/OpenCUFixture'), ['--output', sentinelFile], { stdio: 'ignore' });
  owned.push(sentinel);
  await bringForward(sentinelApp, targetFile, sentinel.pid, 'sentinel foreground');
  await pause(500);
  const baseline = await readState(targetFile);
  const sentinelBaseline = await readState(sentinelFile);
  const activationBaseline = baseline.activations.length;
  const caffeinate = spawn('/usr/bin/caffeinate', ['-d', '-i', '-w', String(target.pid)], { stdio: 'ignore' });
  owned.push(caffeinate);
  client = new Client({ name: 'ordinary-opencu-gui-client', version: '1.0' });
  const transport = new StdioClientTransport({
    command: path.join(root, 'bin/opencu'),
    env: { ...process.env },
    stderr: 'pipe',
  });
  transport.stderr.resume();
  await client.connect(transport);

  async function intactForeground() {
    await pause(120);
    const state = await readState(targetFile);
    const front = await readState(sentinelFile);
    assert.notEqual(state.frontmostPID, target.pid, 'target displaced the foreground app');
    assert.notEqual(front.frontmostPID, target.pid);
    assert.ok(state.activations.slice(activationBaseline).every(a => a.pid !== target.pid), 'target took foreground focus during the operation');
    assert.equal(front.text, sentinelBaseline.text, 'keyboard input reached the foreground app');
    assert.equal(front.notes, sentinelBaseline.notes);
    assert.equal(front.clicks, sentinelBaseline.clicks);
    assert.equal(front.newCommands, sentinelBaseline.newCommands);
    assert.equal(front.openCommands, sentinelBaseline.openCommands);
    assert.equal(front.probe.eventCount, sentinelBaseline.probe.eventCount, 'pointer input reached the foreground app');
    return state;
  }

  const index = identifier => {
    const line = tree.split('\n').find(line => line.includes('ID=' + JSON.stringify(identifier)));
    assert.ok(line, 'Missing observed fixture element ' + identifier);
    return Number(line.match(/^\s*\[(\d+)\]/)[1]);
  };

  async function call(name, args = {}) {
    // Monotonic seconds on the same clock as the fixtures' activation times.
    const entry = { name, args: JSON.stringify(args).slice(0, 80), started: Number(process.hrtime.bigint()) / 1e9 };
    trace.push(entry);
    let result;
    try { result = await client.callTool({ name, arguments: { app, ...args } }, undefined, { timeout: 90000 }); }
    finally { entry.ended = Number(process.hrtime.bigint()) / 1e9; }
    const text = result.content.filter(c => c.type === 'text').map(c => c.text).join('\n');
    const image = result.content.find(c => c.type === 'image');
    sequence++;
    await writeFile(path.join(area, `call-${sequence}.json`), JSON.stringify({ name, args, result }));
    if (image) {
      const ext = image.mimeType === 'image/jpeg' ? 'jpg' : 'png';
      await writeFile(path.join(area, `call-${sequence}.${ext}`), Buffer.from(image.data, 'base64'));
    }
    assert.ok(!result.isError, text);
    if (text.includes('[1]')) tree = text;
    await intactForeground();
    return result;
  }

  const jpegResult = await call('get_app_state', { includeScreenshot: true, disableDiff: true });
  report.jpeg_ms = Math.round((trace.at(-1).ended - trace.at(-1).started) * 1000);
  const jpegImage = jpegResult.content.find(c => c.type === 'image');
  assert.equal(jpegImage?.mimeType, 'image/jpeg');
  report.jpeg_bytes = Buffer.from(jpegImage.data, 'base64').length;
  assert.match(tree, /Screenshot: 700 x 782 pixels/);
  checks.push('background full-window 1x JPEG screenshot');

  const pngResult = await call('get_app_state', { includeScreenshot: true, lossless: true, disableDiff: true });
  report.png_ms = Math.round((trace.at(-1).ended - trace.at(-1).started) * 1000);
  const pngImage = pngResult.content.find(c => c.type === 'image');
  assert.equal(pngImage?.mimeType, 'image/png');
  report.png_bytes = Buffer.from(pngImage.data, 'base64').length;
  assert.match(tree, /Screenshot: 1400 x 1564 pixels/);
  checks.push('background full-window 2x lossless PNG screenshot');

  const probeTopX = baseline.probeInWindow.x;
  const probeTopY = baseline.windowFrame.height - (baseline.probeInWindow.y + baseline.probeInWindow.height);
  const roiX = 20;
  const roiY = Math.max(0, Math.floor(probeTopY) - 10);
  const roiResult = await call('get_app_state', {
    includeScreenshot: true,
    region: { x: roiX, y: roiY, width: 400, height: 220 },
    disableDiff: true,
  });
  const roiImage = roiResult.content.find(c => c.type === 'image');
  assert.equal(roiImage?.mimeType, 'image/jpeg');
  assert.match(tree, /Screenshot: 400 x 220 pixels \(region /);
  const targetLocalX = 200;
  const targetLocalY = 80;
  await call('click', {
    x: probeTopX + targetLocalX - roiX,
    y: probeTopY + targetLocalY - roiY,
  });
  const roiDown = (await readState(targetFile)).probe.events.findLast(e => e.kind === 'mouseDown');
  assert.ok(roiDown, 'ROI coordinate click did not reach inputProbe');
  const roiDrift = Math.hypot(roiDown.x - targetLocalX, roiDown.y - targetLocalY);
  report.roi_click_drift_px = Number(roiDrift.toFixed(3));
  assert.ok(Math.abs(roiDown.x - targetLocalX) < 1 && Math.abs(roiDown.y - targetLocalY) < 1,
    `ROI click drifted: got (${roiDown.x}, ${roiDown.y}), expected (${targetLocalX}, ${targetLocalY})`);
  checks.push('background ROI region crop coordinate click lands with 0 px drift');

  await call('click', { element_index: index('counterButton') });
  report.click_ms = Math.round((trace.at(-1).ended - trace.at(-1).started) * 1000);
  assert.equal((await readState(targetFile)).clicks, 1);
  checks.push('background AXPress');
  await call('set_value', { element_index: index('slider'), value: '37.5' });
  assert.equal((await readState(targetFile)).slider, 37.5);
  await call('perform_secondary_action', { element_index: index('slider'), action: 'AXIncrement' });
  assert.ok((await readState(targetFile)).slider > 37.5);
  checks.push('typed AX value and exposed secondary action');

  await call('click', { element_index: index('notes'), duration: 0.06 });
  await call('run_actions', { actions: [{ method: 'press_key', key: 'super+a' },
    { method: 'type_text', text: '后台中文 😀 世界' }] });
  assert.equal((await readState(targetFile)).notes, '后台中文 😀 世界');
  checks.push('background physical click, shortcut and Unicode typing');
  const clipboardBefore = execFileSync(executable, ['--clipboard-digest'], { encoding: 'utf8' }).trim();
  await call('run_actions', { actions: [{ method: 'press_key', key: 'super+a' },
    { method: 'paste', format: 'text', text: '你好 😀 世界\nSecond line' }] });
  assert.equal((await readState(targetFile)).notes, '你好 😀 世界\nSecond line');
  const clipboardAfter = execFileSync(executable, ['--clipboard-digest'], { encoding: 'utf8' }).trim();
  assert.equal(clipboardAfter, clipboardBefore, 'clipboard contents were not restored');
  checks.push('successful paste preserves all original clipboard items and types');
  await call('select_text', { element_index: index('notes'), text: '世界' });
  assert.deepEqual((await readState(targetFile)).selection.notes, { location: 6, length: 2 });
  checks.push('background paste and UTF-16 text selection');

  await call('click', { element_index: index('inputProbe'), duration: 0.35, key: 'Shift' });
  const mouse = (await readState(targetFile)).probe.events;
  const down = mouse.findLast(e => e.kind === 'mouseDown');
  const up = mouse.findLast(e => e.kind === 'mouseUp');
  assert.ok(down && up && down.shift && up.shift);
  assert.ok(Math.abs(down.x - 330) < 1 && Math.abs(down.y - 95) < 1);
  assert.ok(up.time - down.time >= 0.32 && up.time - down.time < 1);
  report.mouse_hold_ms = (up.time - down.time) * 1000;
  await call('press_key', { key: 'x', duration: 0.25 });
  const keys = (await readState(targetFile)).probe.events;
  const keyDown = keys.findLast(e => e.kind === 'keyDown');
  const keyUp = keys.findLast(e => e.kind === 'keyUp');
  assert.equal(keyDown.characters, 'x');
  assert.ok(keyUp.time - keyDown.time >= 0.23 && keyUp.time - keyDown.time < 1);
  report.key_hold_ms = (keyUp.time - keyDown.time) * 1000;
  checks.push('background pointer coordinates, modifiers and input hold durations');

  await call('get_app_state', { includeScreenshot: true });
  await call('drag', { from_x: 120, from_y: 459, to_x: 240, to_y: 474 });
  const marker = (await readState(targetFile)).probe.marker;
  assert.ok(Math.abs(marker.x - 220) < 1 && Math.abs(marker.y - 120) < 1);
  checks.push('background 1x JPEG coordinate drag');
  await call('scroll', { element_index: index('scrollArea'), direction: 'down', pages: 1 });
  assert.ok((await readState(targetFile)).scroll.y > 20);
  checks.push('background pixel scroll');
  const menuItem = label => {
    const line = tree.split('\n').find(line => line.includes(label));
    assert.ok(line, 'Missing fixture menu entry ' + label);
    return Number(line.match(/^\s*\[(\d+)\]/)[1]);
  };
  const requires = () => tree.split('\n').find(line => line.includes('Menu Item title="Requires checkbox"'));
  await call('click', { element_index: index('notes') });
  await call('click', { element_index: menuItem('Menu Bar Item title="Edit"') });
  assert.match(requires(), / disabled /, 'validation state missing from a closed menu');
  await call('click', { element_index: menuItem('Menu Item title="Requires checkbox"') });
  assert.equal((await readState(targetFile)).gatedActions, 0, 'a disabled menu item ran');
  await call('click', { element_index: menuItem('Menu Bar Item title="Edit"') });
  await call('click', { element_index: menuItem('Menu Item title="Select All"') });
  assert.equal((await readState(targetFile)).selection.notes.length, '你好 😀 世界\nSecond line'.length);
  await call('click', { element_index: index('checkbox') });
  await call('click', { element_index: menuItem('Menu Bar Item title="Edit"') });
  assert.doesNotMatch(requires(), / disabled /, 'a closed menu kept a stale disabled state');
  await call('click', { element_index: menuItem('Menu Item title="Requires checkbox"') });
  assert.equal((await readState(targetFile)).gatedActions, 1);
  await call('click', { element_index: menuItem('Menu Bar Item title="Edit"') });
  await call('click', { element_index: menuItem('Menu Item title="Fixture Actions"') });
  await call('click', { element_index: menuItem('Menu Item title="Add fixture click"') });
  assert.equal((await readState(targetFile)).clicks, 2);
  await call('click', { element_index: menuItem('Menu Bar Item title="Dynamic"') });
  await call('click', { element_index: menuItem('Menu Item title="Dynamic item ') });
  assert.equal((await readState(targetFile)).clicks, 3);
  assert.equal((await readState(targetFile)).menuTracking.length, 0, 'a background menu was displayed');
  checks.push('menus are listed without being displayed: validated, nested and delegate-filled items run; disabled items refused');
  async function refused(name, args, codes) {
    const result = await client.callTool({ name, arguments: { app, ...args } }, undefined, { timeout: 90000 });
    sequence++;
    await writeFile(path.join(area, `call-${sequence}.json`), JSON.stringify({ name, args, result }));
    assert.ok(result.isError, 'Unsafe action unexpectedly succeeded');
    assert.ok(codes.includes(result._meta?.['opencu/error']), JSON.stringify(result));
    await intactForeground();
    return result;
  }
  async function fileCommand(title) {
    await call('click', { element_index: menuItem('Menu Bar Item title="File"') });
    await call('click', { element_index: menuItem(`Menu Item title="${title}"`) });
  }
  const matchingIndex = expression => {
    const lines = tree.split('\n').filter(line => expression.test(line));
    assert.equal(lines.length, 1, `Expected one matching element: ${expression}\n${tree}`);
    return Number(lines[0].match(/^\s*\[(\d+)\]/)[1]);
  };

  // Real system panel: do not substitute a custom in-process dialog.
  await fileCommand('Save Fixture…');
  assert.equal((await readState(targetFile)).savePanelVisible, true);
  assert.match(tree, /(?:Window|Sheet).*ID="save-panel"/, 'System save-panel identity missing');
  let filename = matchingIndex(/Text Field.*value="fixture-default.txt"/);
  await call('set_value', { element_index: filename, value: 'fixture-edited.txt' });
  filename = matchingIndex(/Text Field.*value="fixture-edited.txt"/);
  await call('click', { element_index: filename });
  const clipboardState = () => JSON.parse(execFileSync(executable, ['--clipboard-state'], { encoding: 'utf8' }));
  const beforeRefusals = clipboardState();
  for (const [method, args] of [
    ['press_key', { key: 'super+a' }],
    ['type_text', { text: 'must-not-type.txt' }],
    ['paste', { format: 'text', text: 'must-not-paste.txt' }],
    ['run_actions', { actions: [{ method: 'press_key', key: 'super+a' },
      { method: 'type_text', text: 'must-not-type-in-batch.txt' }] }],
  ]) {
    const result = await refused(method, args, ['BACKGROUND_REMOTE_FOCUS']);
    const message = result.content.filter(c => c.type === 'text').map(c => c.text).join('\n');
    assert.match(message, /set_value/);
    assert.match(message, /AX actions/);
    assert.match(message, /activate_app/);
    assert.deepEqual(clipboardState(), beforeRefusals, 'refused keyboard input modified the clipboard');
    await call('get_app_state', { disableDiff: true });
    assert.match(tree, /Text Field.*value="fixture-edited.txt".*focused/);
  }
  checks.push('system file-panel identity refuses background keys, text, paste and batches regardless of proxy PID; field and clipboard change count stay unchanged');
  await call('set_value', { element_index: matchingIndex(/Text Field.*value="fixture-edited.txt"/), value: 'fixture-saved.txt' });
  assert.match(tree, /Text Field.*value="fixture-saved.txt"/);
  await call('perform_secondary_action', {
    element_index: matchingIndex(/Button.*(?:title|description)="Save"(?: |$)/), action: 'AXPress',
  });
  const saved = path.join(fixtureArea, 'saved/fixture-saved.txt');
  try { await waitUntil(async () => (await readState(targetFile)).savedPath === saved, 'save panel completion'); }
  catch (error) {
    await call('get_app_state', { disableDiff: true }).catch(() => {});
    throw new Error(`${error.message}; fixture ${JSON.stringify(await readState(targetFile))}\n${tree}`);
  }
  assert.equal(await readFile(saved, 'utf8'), 'OpenCU save-panel fixture\n');
  assert.equal((await readState(targetFile)).panelError, '');
  checks.push('NSSavePanel sheet: indexed set_value and AXPress on Save produce the exact temporary file in the background');

  await fileCommand('Save Fixture…');
  filename = matchingIndex(/Text Field.*value="fixture-default.txt"/);
  await writeFile(targetFile + '.command', 'dismiss-panel');
  await waitUntil(async () => !(await readState(targetFile)).savePanelVisible, 'panel dismissed outside the engine');
  await refused('set_value', { element_index: filename, value: 'must-not-save.txt' },
    ['STALE_ELEMENT', 'WINDOW_FOCUS_CHANGED', 'ACCESSIBILITY_ERROR']);
  await call('get_app_state', { disableDiff: true });
  checks.push('dismissed panel elements refused without a new observation');

  const previousField = index('textField');
  await writeFile(targetFile + '.command', 'other-window');
  await waitUntil(async () => (await readState(targetFile)).visibleWindows === 2, 'other window opened outside the engine');
  await refused('set_value', { element_index: previousField, value: 'must-not-reach-old-window' }, ['WINDOW_FOCUS_CHANGED']);
  await call('get_app_state', { disableDiff: true });
  assert.match(tree, /Other Fixture Window/);
  assert.ok(!tree.includes('ID="textField"'), 'another window leaked into the state');
  await refused('set_value', { app: sentinelApp, element_index: previousField, value: 'must-not-reach-sentinel' }, ['OBSERVATION_REQUIRED']);
  checks.push('cross-app input and old-window input refused');

  await fileCommand('Close All Windows');
  // An action's reply is read right after input; a window the app opens
  // asynchronously may appear only in the next observation.
  async function untilTree(text, label) {
    for (let attempt = 0; attempt < 20 && !tree.includes(text); attempt++) {
      await pause(100);
      await call('get_app_state', { disableDiff: true });
    }
    assert.ok(tree.includes(text), label);
  }
  async function windowless() {
    await call('get_app_state', { includeScreenshot: true, disableDiff: true });
    assert.match(tree, /No accessible window is open/);
    assert.match(tree, /Menu Bar Item title="File"/);
    assert.doesNotMatch(tree, /Screenshot:|ID="textField"|ID="otherWindowButton"/);
    assert.equal((await readState(targetFile)).visibleWindows, 0);
  }
  await windowless();
  await refused('type_text', { text: 'must-not-type' }, ['NO_ACCESSIBLE_WINDOW']);
  await refused('click', { x: 10, y: 10 }, ['SCREENSHOT_REQUIRED']);
  await fileCommand('New');
  assert.equal((await readState(targetFile)).newCommands, 1);
  await untilTree('ID="textField"', 'File > New window missing from the state');
  await fileCommand('Close All Windows');
  await windowless();
  await call('press_key', { key: 'super+n' });
  assert.equal((await readState(targetFile)).newCommands, 2);
  assert.ok((await readState(targetFile)).visibleWindows > 0, 'Cmd+N did not create a visible window');
  await untilTree('ID="textField"', 'Cmd+N window missing from the state');
  checks.push('windowless state exposes menus without a screenshot; indexed File > New and Cmd+N reopen a window');

  for (const viaMenu of [true, false]) {
    await fileCommand('Close All Windows');
    await windowless();
    if (viaMenu) await fileCommand('Open…');
    else await call('press_key', { key: 'super+o' });
    assert.equal((await readState(targetFile)).openCommands, viaMenu ? 1 : 2);
    assert.ok((await readState(targetFile)).visibleWindows > 0, 'Open did not present a panel');
    assert.match(tree, /(?:Window|Sheet).*ID="open-panel"/, 'System open-panel identity missing');
    await refused('press_key', { key: 'super+shift+g' }, ['BACKGROUND_REMOTE_FOCUS']);
    await call('get_app_state', { disableDiff: true });
    assert.match(tree, /(?:Window|Sheet).*ID="open-panel"/);
    await call('click', { element_index: matchingIndex(/Button.*(?:title|description)="Cancel"(?: |$)/) });
    await windowless();
    const newBefore = (await readState(targetFile)).newCommands;
    await call('press_key', { key: 'super+n' });
    const reopened = await readState(targetFile);
    assert.equal(reopened.newCommands, newBefore + 1, 'Cmd+N did not invoke New after panel cancellation');
    assert.ok(reopened.visibleWindows > 0, 'Cmd+N did not reopen a visible window');
    await untilTree('ID="textField"', 'reopened window missing from the state');
  }
  checks.push('windowless File > Open and Cmd+O present NSOpenPanel; indexed Cancel returns to a windowless state');

  const clicksBeforeBatch = (await readState(targetFile)).clicks;
  await call('run_actions', {
    actions: [
      {
        method: 'click',
        target: { role: 'button', identifier: 'counterButton' },
        until: { textAppears: [`Clicks: ${clicksBeforeBatch + 1}`], timeoutMs: 3000 },
      },
    ],
  });
  assert.equal((await readState(targetFile)).clicks, clicksBeforeBatch + 1);
  await refused('run_actions', {
    actions: [{ method: 'click', target: { role: 'button', identifier: 'nonexistentButton' } }],
  }, ['MACRO_DRIFT']);
  checks.push('native run_actions semantic target + inline until succeeds and nonexistent target fails closed with MACRO_DRIFT');

  const matchedWait = await call('wait_for_change', {
    textAppears: [`Clicks: ${clicksBeforeBatch + 1}`],
    timeoutMs: 3000,
    includeScreenshot: false,
  });
  report.wait_for_change_match_ms = Math.round((trace.at(-1).ended - trace.at(-1).started) * 1000);
  const waitText = matchedWait.content.filter(c => c.type === 'text').map(c => c.text).join('\n');
  assert.match(waitText, /matched|Clicks:/);

  const tWaitDrift = performance.now();
  const waitDrift = refused('wait_for_change', {
    textAppears: ['never-present-sentinel-text'],
    timeoutMs: 4000,
    includeScreenshot: false,
  }, ['WINDOW_CHANGED', 'WINDOW_FOCUS_CHANGED']);
  await pause(150);
  await writeFile(targetFile + '.command', 'other-window');
  await waitDrift;
  report.wait_for_change_drift_ms = Math.round(performance.now() - tWaitDrift);
  assert.ok(report.wait_for_change_drift_ms < 3000, `wait_for_change took too long to detect window drift: ${report.wait_for_change_drift_ms}ms`);
  checks.push('live wait_for_change matches textAppears and wakes early on async WINDOW_CHANGED');

  await intactForeground();
  checks.push('target never became foreground; no input delivered to foreground sentinel');
  await client.close();
  client = undefined;
  await waitUntil(async () => !(await readState(targetFile)).appActive, 'synthetic app activation released on disconnect');
  checks.push('disconnect releases synthetic activation');
  report.ok = true;
} catch (error) {
  report.ok = false;
  report.error = error.message;
  process.exitCode = 1;
  report.trace = trace;
  try { report.targetActivations = (await readState(targetFile)).activations; } catch {}
} finally {
  await client?.close();
  for (const child of owned.reverse()) await stop(child);
  await rm(fixtureArea, { recursive: true, force: true });
  await writeFile(path.join(area, 'report.json'), JSON.stringify(report, null, 2) + '\n');
  console.log(JSON.stringify(report, null, 2));
}
