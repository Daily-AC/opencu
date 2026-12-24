import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { CoordinateState, imageSize, jpegSize } from '../src/coordinate-state.mjs';

const fixture = JSON.parse(await readFile(new URL('./fixtures/preview-window-response.json', import.meta.url), 'utf8'));
const app = 'com.apple.Preview';
const drag = { app, from_x: 100, from_y: 200, to_x: 400, to_y: 800 };
const observe = (guard, args = { app }, result = structuredClone(fixture.result)) => {
  guard.before('get_app_state', args);
  return guard.after('get_app_state', args, result);
};

test('a window screenshot defines bounds and an action expires its coordinates', () => {
  const guard = new CoordinateState();
  const state = observe(guard);
  assert.match(state.content.at(-1).text, /708 x 1054.*preview-coordinate-grid/);
  guard.before('drag', drag);
  assert.throws(() => guard.before('drag', drag), /fresh screenshot.*UI action.*No coordinate action was sent/);
  observe(guard);
  assert.doesNotThrow(() => guard.before('drag', drag));
});

test('closing an observed Inspector cannot reuse its screenshot through another app alias', () => {
  const guard = new CoordinateState();
  const inspector = structuredClone(fixture.inspector_result);
  inspector._meta = { 'opencu/app': { id: app } };
  observe(guard, { app: 'Preview' }, inspector);
  guard.before('click', { app, element_index: 6 });
  assert.throws(() => guard.before('drag', { ...drag, app: 'Preview' }), /fresh screenshot/);
});

test('negative, edge and out-of-range endpoints are rejected without consuming the screenshot', () => {
  const guard = new CoordinateState();
  observe(guard);
  for (const point of [{ from_x: -1 }, { from_x: 708 }, { to_x: 800 }, { to_y: 1054 }, { from_y: NaN }]) {
    assert.throws(() => guard.before('drag', { ...drag, ...point }), /outside the last screenshot \(708 x 1054 pixels.*No input was sent/);
  }
  assert.doesNotThrow(() => guard.before('drag', { ...drag, to_x: 707, to_y: 1053 }));
});

test('a coordinate action can supply the next fresh image, but a failed final capture cannot', () => {
  const guard = new CoordinateState();
  observe(guard);
  guard.before('drag', drag);
  guard.after('drag', drag, structuredClone(fixture.result));
  assert.doesNotThrow(() => guard.before('drag', drag));
  guard.after('drag', drag, { ...structuredClone(fixture.result), isError: true });
  assert.throws(() => guard.before('drag', drag), /fresh screenshot/);
});

test('a later coordinate action rejects the entire batch before consuming any state', () => {
  const guard = new CoordinateState();
  observe(guard);
  assert.throws(() => guard.before('run_actions', { app, actions: [
    { method: 'click', element_index: 6 }, { method: 'drag', ...drag },
  ] }), /Action 2 uses coordinates.*No actions were sent/);
  assert.doesNotThrow(() => guard.before('run_actions', { app, actions: [
    { method: 'click', x: 100, y: 200 }, { method: 'press_key', key: 'Escape' },
  ] }));
});

test('text-only reads, failed reads and separate connections cannot inherit an old screenshot', () => {
  for (const result of [
    { content: [{ type: 'text', text: 'Window: "General Info", App: Preview.' }] },
    { ...structuredClone(fixture.result), isError: true },
  ]) {
    const guard = new CoordinateState();
    observe(guard);
    observe(guard, { app }, result);
    assert.throws(() => guard.before('drag', drag), /fresh screenshot/);
  }
  observe(new CoordinateState());
  assert.throws(() => new CoordinateState().before('drag', drag), /No screenshot has been returned in this connection/);
});

test('a screenshot stays usable across app inventory reads but not another app or a failed mutation', () => {
  const guard = new CoordinateState();
  observe(guard);
  guard.before('list_apps', {});
  assert.throws(() => guard.before('drag', { ...drag, app: 'com.apple.finder' }), /different app identifier/);
  guard.before('press_key', { app, key: 'Escape' });
  guard.after('press_key', { app }, { isError: true });
  assert.throws(() => guard.before('drag', drag), /fresh screenshot/);
});

test('image sizes come from the PNG header and other or malformed headers fail closed', () => {
  const png = Buffer.from(fixture.result.content[1].data, 'base64');
  assert.deepEqual(imageSize(png), { width: 708, height: 1054 });
  const zeroWidth = Buffer.from('89504e470d0a1a0a0000000d494844520000000000000593', 'hex');
  const jpeg = Buffer.from('ffd8ffc0001108041e02c40301220002110103110100000000', 'hex');
  for (const bytes of [Buffer.alloc(0), png.subarray(0, 23), zeroWidth, jpeg]) {
    assert.equal(imageSize(bytes), undefined);
  }
});


test('missing, consumed, wrong-app and later-batch screenshots have a stable refusal code', () => {
  const guard = new CoordinateState();
  assert.throws(() => guard.before('click', { app, x: 1, y: 1 }), { code: 'SCREENSHOT_REQUIRED' });
  observe(guard);
  assert.throws(() => guard.before('click', { app: 'another', x: 1, y: 1 }), { code: 'SCREENSHOT_REQUIRED' });
  assert.throws(() => guard.before('run_actions', { app, actions: [
    { method: 'press_key', key: 'Tab' }, { method: 'click', x: 1, y: 1 },
  ] }), { code: 'SCREENSHOT_REQUIRED' });
  guard.before('get_app_state', { app });
  assert.throws(() => guard.before('drag', drag), { code: 'SCREENSHOT_REQUIRED' });
});

function buildSyntheticJpeg({ sofMarker = 0xc0, width = 1107, height = 806, components = 3, scans = 1, includeEoi = true, trailing = Buffer.alloc(0), entropy = Buffer.from([0x12, 0xff, 0x00, 0x34, 0xff, 0xd0, 0x56]) } = {}) {
  const parts = [Buffer.from([0xff, 0xd8])]; // SOI
  // APP0 JFIF segment
  const app0 = Buffer.from([0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00]);
  parts.push(app0);
  // SOF0 / SOF2 segment
  const sofLen = 8 + 3 * components;
  const sof = Buffer.alloc(2 + sofLen);
  sof[0] = 0xff; sof[1] = sofMarker;
  sof.writeUInt16BE(sofLen, 2);
  sof[4] = 8; // precision
  sof.writeUInt16BE(height, 5);
  sof.writeUInt16BE(width, 7);
  sof[9] = components;
  for (let c = 0; c < components; c++) {
    sof[10 + c * 3] = c + 1;
    sof[11 + c * 3] = 0x11;
    sof[12 + c * 3] = 0;
  }
  parts.push(sof);
  // One or more SOS scans (progressive SOF2 has multiple scans)
  for (let s = 0; s < scans; s++) {
    const sosLen = 6 + 2 * components;
    const sos = Buffer.alloc(2 + sosLen);
    sos[0] = 0xff; sos[1] = 0xda;
    sos.writeUInt16BE(sosLen, 2);
    sos[4] = components;
    for (let c = 0; c < components; c++) {
      sos[5 + c * 2] = c + 1;
      sos[6 + c * 2] = 0;
    }
    sos[5 + components * 2] = 0;
    sos[6 + components * 2] = 63;
    sos[7 + components * 2] = 0;
    parts.push(sos, entropy);
  }
  if (includeEoi) parts.push(Buffer.from([0xff, 0xd9]));
  if (trailing.length) parts.push(trailing);
  return Buffer.concat(parts);
}

test('valid SOF0 baseline and SOF2 progressive JPEGs parse exact dimensions and authorize coordinates', () => {
  const sof0 = buildSyntheticJpeg({ sofMarker: 0xc0, width: 1107, height: 806 });
  const sof2 = buildSyntheticJpeg({ sofMarker: 0xc2, width: 1280, height: 800, scans: 2 });
  const gray = buildSyntheticJpeg({ sofMarker: 0xc0, width: 400, height: 300, components: 1 });
  assert.deepEqual(imageSize(sof0, 'image/jpeg'), { width: 1107, height: 806 });
  assert.deepEqual(jpegSize(sof0), { width: 1107, height: 806 });
  assert.deepEqual(imageSize(sof2, 'image/jpeg'), { width: 1280, height: 800 });
  assert.deepEqual(imageSize(gray), { width: 400, height: 300 });

  const guard = new CoordinateState();
  const jpegResult = {
    content: [
      { type: 'text', text: 'App: "Preview"\nWindow: "Board"\nScreenshot: 1107 x 806 pixels.' },
      { type: 'image', data: sof0.toString('base64'), mimeType: 'image/jpeg' },
    ],
    _meta: { 'opencu/app': { id: app } },
  };
  const annotated = observe(guard, { app }, jpegResult);
  assert.match(annotated.content.at(-1).text, /1107 x 806 pixels.*Board/);
  assert.throws(() => guard.before('click', { app, x: 1107, y: 10 }), /outside the last screenshot \(1107 x 806 pixels/);
  assert.doesNotThrow(() => guard.before('click', { app, x: 1106, y: 805 }));
});

test('counterexample: truncated, corrupted, unsupported-SOF, and mime-mismatched JPEGs fail closed cleanly', () => {
  const valid = buildSyntheticJpeg({ sofMarker: 0xc0, width: 640, height: 480 });
  const noEoi = buildSyntheticJpeg({ includeEoi: false });
  const trailingGarbage = buildSyntheticJpeg({ trailing: Buffer.from([0x00]) });
  const zeroDim = buildSyntheticJpeg({ width: 0, height: 480 });
  const noScan = buildSyntheticJpeg({ scans: 0 });
  const sof3Lossless = buildSyntheticJpeg({ sofMarker: 0xc3, width: 640, height: 480 });
  const sof9Arith = buildSyntheticJpeg({ sofMarker: 0xc9, width: 640, height: 480 });
  const truncatedMidStream = valid.subarray(0, valid.length - 1);
  const truncatedAtFF = Buffer.concat([noEoi, Buffer.from([0xff])]);
  const badMarkerPadding = Buffer.from('ffd80000ffd9', 'hex');

  for (const bad of [noEoi, trailingGarbage, zeroDim, noScan, sof3Lossless, sof9Arith, truncatedMidStream, truncatedAtFF, badMarkerPadding]) {
    assert.equal(jpegSize(bad), undefined);
    assert.equal(imageSize(bad, 'image/jpeg'), undefined);
    const guard = new CoordinateState();
    observe(guard, { app }, {
      content: [
        { type: 'text', text: 'Window: "Corrupt"' },
        { type: 'image', data: bad.toString('base64'), mimeType: 'image/jpeg' },
      ],
      _meta: { 'opencu/app': { id: app } },
    });
    assert.throws(() => guard.before('click', { app, x: 10, y: 10 }), { code: 'SCREENSHOT_REQUIRED' });
  }
  // MIME mismatch must fail closed too.
  const png = Buffer.from(fixture.result.content[1].data, 'base64');
  assert.equal(imageSize(png, 'image/jpeg'), undefined);
  assert.equal(imageSize(valid, 'image/png'), undefined);
  assert.equal(imageSize(valid, 'image/webp'), undefined);
});

test('guarded later coordinate steps require a fresh pre-batch screenshot and stay bounded, while blind later coordinates stay rejected', () => {
  const guard = new CoordinateState();
  // ocrTarget requires zero screenshot even after earlier actions
  assert.doesNotThrow(() => guard.before('run_actions', {
    app,
    actions: [{ method: 'press_key', key: 'Tab' }, { method: 'click', ocrTarget: '发送' }],
  }));
  // Guarded later coords without fresh screenshot STILL fail closed with SCREENSHOT_REQUIRED
  assert.throws(() => guard.before('run_actions', {
    app,
    actions: [{ method: 'press_key', key: 'Tab' }, { method: 'click', x: 100, y: 200, guard: { ocrContains: '林小夏' } }],
  }), { code: 'SCREENSHOT_REQUIRED' });

  observe(guard);
  // Blind later coords STILL rejected even with a fresh screenshot!
  assert.throws(() => guard.before('run_actions', {
    app,
    actions: [{ method: 'click', x: 100, y: 200 }, { method: 'click', x: 300, y: 400 }],
  }), { code: 'SCREENSHOT_REQUIRED' });
  // Guarded later coords with out-of-bounds point STILL rejected without consuming screenshot!
  assert.throws(() => guard.before('run_actions', {
    app,
    actions: [{ method: 'click', x: 100, y: 200 }, { method: 'click', x: 900, y: 200, guard: { ocrContains: '林小夏' } }],
  }), /outside the last screenshot/);
  // Guarded later coords with in-bounds points succeed!
  assert.doesNotThrow(() => guard.before('run_actions', {
    app,
    actions: [
      { method: 'click', x: 100, y: 200 },
      { method: 'paste', text: '林小夏', format: 'text' },
      { method: 'click', x: 400, y: 600, guard: { ocrContains: '林小夏' } },
    ],
  }));
});
