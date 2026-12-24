// Some models fill every optional schema field with a placeholder (x: 0, y: 0, key: "NONE").
// Drop those placeholders so an indexed click is not mistaken for a coordinate click.
const emptyKeys = new Set(['', 'none', 'null', 'undefined']);

export function normalizeAction(action) {
  const normalized = { ...action };
  const hasNamedTarget = normalized.element_index !== undefined || normalized.target !== undefined
    || (normalized.method === 'click' && normalized.ocrTarget !== undefined);
  if (['click', 'scroll'].includes(normalized.method) && hasNamedTarget
    && normalized.x === 0 && normalized.y === 0) {
    delete normalized.x;
    delete normalized.y;
  }
  // Element indexes start at 1, so 0 or a negative index next to coordinates, semantic target, or OCR target is a placeholder.
  if (['click', 'scroll'].includes(normalized.method) && Number.isInteger(normalized.element_index) && normalized.element_index < 1
    && ((normalized.x !== undefined && normalized.y !== undefined) || normalized.target !== undefined
      || (normalized.method === 'click' && normalized.ocrTarget !== undefined))) {
    delete normalized.element_index;
  }
  if (typeof normalized.key === 'string' && normalized.method === 'click' && emptyKeys.has(normalized.key.trim().toLowerCase())) {
    delete normalized.key;
  }
  return normalized;
}

export function checkTarget(action) {
  const hasSemantic = action.target !== undefined;
  const hasOCR = action.method === 'click' && action.ocrTarget !== undefined;
  if (['set_value', 'select_text', 'perform_secondary_action'].includes(action.method)) {
    if (hasSemantic && action.element_index !== undefined) {
      throw new Error(`Received semantic target together with element_index ${action.element_index}. Provide either element_index or target, not both. No actions were sent.`);
    }
    if (!hasSemantic && action.element_index === undefined) {
      throw new Error(`Provide element_index or semantic target for ${action.method}. No actions were sent.`);
    }
    return;
  }
  if (!['click', 'scroll'].includes(action.method)) return;
  const hasPoint = action.x !== undefined || action.y !== undefined;
  if (hasSemantic && hasOCR) {
    throw new Error('Received semantic target together with ocrTarget. Provide either target or ocrTarget, not both. No actions were sent.');
  }
  if (hasSemantic && action.element_index !== undefined) {
    throw new Error(`Received semantic target together with element_index ${action.element_index}. Provide either element_index or target, not both. No actions were sent.`);
  }
  if (hasSemantic && hasPoint) {
    throw new Error(`Received semantic target together with x=${action.x}, y=${action.y}. To use semantic matching, omit x and y. No actions were sent.`);
  }
  if (hasOCR && action.element_index !== undefined) {
    throw new Error(`Received ocrTarget together with element_index ${action.element_index}. Provide either element_index or ocrTarget, not both. No actions were sent.`);
  }
  if (hasOCR && hasPoint) {
    throw new Error(`Received ocrTarget together with x=${action.x}, y=${action.y}. To use OCR targeting, omit x and y. No actions were sent.`);
  }
  if (action.element_index !== undefined && hasPoint) {
    throw new Error(`Received element_index ${action.element_index} together with x=${action.x}, y=${action.y}. To use the element, omit x and y; to use screenshot coordinates, omit element_index. No actions were sent.`);
  }
  if (!hasSemantic && !hasOCR && action.element_index === undefined && (action.x === undefined || action.y === undefined)) {
    throw new Error('Provide element_index or both x and y from the latest app state. No actions were sent.');
  }
}

export function normalizeArguments(name, args) {
  if (name === 'run_actions') {
    const actions = (args.actions ?? []).map(normalizeAction);
    actions.forEach(checkTarget);
    return { ...args, actions };
  }
  const { method, ...rest } = normalizeAction({ method: name, ...args });
  checkTarget({ method, ...rest });
  return rest;
}
