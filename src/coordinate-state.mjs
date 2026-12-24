// The native API interprets points in its last observed app-window screenshot.
// Keep that contract explicit; never refresh or replay a coordinate action.
const PNG_SIGNATURE = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const UNSUPPORTED_JPEG_SOF = new Set([0xc1, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf]);

function pngSize(bytes) {
  if (bytes.length < 24 || !bytes.subarray(0, 8).equals(PNG_SIGNATURE)) return undefined;
  const width = bytes.readUInt32BE(16);
  const height = bytes.readUInt32BE(20);
  return width && height ? { width, height } : undefined;
}

// Strict, fail-closed JPEG SOF0/SOF2 parser: validates marker framing, SOF
// dimensions/components, SOS scan header, entropy-coded marker framing, and
// clean EOI termination so truncated or corrupted JPEGs fail closed.
export function jpegSize(bytes) {
  if (!Buffer.isBuffer(bytes)) bytes = Buffer.from(bytes);
  if (bytes.length < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return undefined;
  let offset = 2;
  let size;
  let hasScan = false;
  while (offset < bytes.length) {
    if (bytes[offset] !== 0xff) return undefined;
    while (offset < bytes.length && bytes[offset] === 0xff) offset++;
    if (offset >= bytes.length) return undefined;
    const marker = bytes[offset++];
    if (marker === 0x00 || marker === 0xd8) return undefined;
    if (marker === 0xd9) {
      return size && hasScan && offset === bytes.length ? size : undefined;
    }
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
    if (UNSUPPORTED_JPEG_SOF.has(marker)) return undefined;
    if (offset + 2 > bytes.length) return undefined;
    const length = bytes.readUInt16BE(offset);
    if (length < 2 || offset + length > bytes.length) return undefined;
    if (marker === 0xc0 || marker === 0xc2) {
      if (length < 8) return undefined;
      const precision = bytes[offset + 2];
      const height = bytes.readUInt16BE(offset + 3);
      const width = bytes.readUInt16BE(offset + 5);
      const components = bytes[offset + 7];
      if ((precision !== 8 && precision !== 12) || !width || !height || components < 1 || components > 4
          || length !== 8 + 3 * components) {
        return undefined;
      }
      if (size && (size.width !== width || size.height !== height)) return undefined;
      size = { width, height };
      offset += length;
    } else if (marker === 0xda) {
      if (!size || length < 6) return undefined;
      const components = bytes[offset + 2];
      if (components < 1 || components > 4 || length !== 6 + 2 * components) return undefined;
      offset += length;
      hasScan = true;
      let foundMarker = false;
      while (offset < bytes.length) {
        const ff = bytes.indexOf(0xff, offset);
        if (ff === -1) return undefined;
        offset = ff;
        while (offset < bytes.length && bytes[offset] === 0xff) offset++;
        if (offset >= bytes.length) return undefined;
        const next = bytes[offset];
        if (next === 0x00 || (next >= 0xd0 && next <= 0xd7)) {
          offset++;
          continue;
        }
        offset = ff;
        foundMarker = true;
        break;
      }
      if (!foundMarker) return undefined;
    } else {
      offset += length;
    }
  }
  return undefined;
}

// The engine returns PNG or baseline/progressive JPEG window images; any other
// header, truncated stream, or malformed frame fails closed.
export function imageSize(bytes, mimeType) {
  if (!Buffer.isBuffer(bytes)) bytes = Buffer.from(bytes);
  if (mimeType === 'image/png') return pngSize(bytes);
  if (mimeType === 'image/jpeg') return jpegSize(bytes);
  if (mimeType !== undefined) return undefined;
  return pngSize(bytes) ?? jpegSize(bytes);
}

function points(method, args) {
  if (method === 'drag') return [[args.from_x, args.from_y], [args.to_x, args.to_y]];
  if (['click', 'scroll'].includes(method) && args.element_index === undefined && args.target === undefined
    && !(method === 'click' && args.ocrTarget !== undefined)) return [[args.x, args.y]];
  return [];
}

export class CoordinateState {
  #snapshot;
  #reason = 'No screenshot has been returned in this connection.';

  before(method, args) {
    const actions = method === 'run_actions' ? args.actions : [{ method, ...args }];
    for (const [index, action] of actions.entries()) {
      const coordinates = points(action.method, action);
      if (!coordinates.length) continue;
      if (index > 0 && action.guard === undefined) {
        throw Object.assign(new Error(`Action ${index + 1} uses coordinates after an earlier UI action or wait without a local guard. No actions were sent. End this batch before that action, call get_app_state with includeScreenshot: true, and inspect the new screenshot before continuing (or attach a local guard on macOS).`), { code: 'SCREENSHOT_REQUIRED' });
      }
      const snapshot = this.#snapshot;
      if (!snapshot || !snapshot.apps.includes(args.app)) {
        const reason = snapshot ? 'The last screenshot belongs to a different app identifier.' : this.#reason;
        throw Object.assign(new Error(`Coordinate input requires a fresh screenshot. ${reason} No coordinate action was sent. Call get_app_state with app ${JSON.stringify(args.app)} and includeScreenshot: true, inspect the returned window, then choose coordinates from that image.`), { code: 'SCREENSHOT_REQUIRED' });
      }
      for (const [x, y] of coordinates) {
        if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0 || x >= snapshot.width || y >= snapshot.height) {
          throw new Error(`Coordinate (${x}, ${y}) is outside the last screenshot (${snapshot.width} x ${snapshot.height} pixels${snapshot.window ? `, window ${JSON.stringify(snapshot.window)}` : ''}). Valid ranges: 0 <= x < ${snapshot.width}, 0 <= y < ${snapshot.height}. No input was sent. Use coordinates from that image, or request a new screenshot.`);
        }
      }
    }
    if (method !== 'list_apps') {
      this.#snapshot = undefined;
      this.#reason = method === 'get_app_state'
        ? 'The latest state read did not return a usable screenshot.'
        : 'A UI action was requested after the last screenshot; its window or contents may have changed.';
    }
  }

  after(method, args, result) {
    if (!['get_app_state', 'activate_app', 'run_actions', 'wait_for_change', 'click', 'drag', 'scroll'].includes(method) || result.isError) return result;
    const image = result.content?.find(item => item.type === 'image' && typeof item.data === 'string');
    const size = image && imageSize(Buffer.from(image.data, 'base64'), image.mimeType);
    if (!size) return result;
    const text = result.content.filter(item => item.type === 'text').map(item => item.text).join('\n');
    const window = text.match(/\bWindow: "(.*?)"/)?.[1];
    const canonical = result._meta?.['opencu/app']?.id;
    this.#snapshot = { ...size, window, apps: [args.app, canonical].filter(value => typeof value === 'string' && value) };
    result.content.push({ type: 'text', text: `Screenshot coordinates: ${size.width} x ${size.height} pixels${window ? `, window ${JSON.stringify(window)}` : ''}. Origin is the top-left of this app-window image. Use 0 <= x < ${size.width} and 0 <= y < ${size.height}. This image is current after the completed call. After further input, use that action's returned image or request a new screenshot before choosing coordinates.` });
    return result;
  }
}
