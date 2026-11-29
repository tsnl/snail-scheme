// The browser host for a `snail-scheme` application built with (snail shell app). It owns no
// game rules: DOM listeners queue events; the loop runs as a `snail-scheme` task,
// draws on the canvas through the `Gpu` capability, shows its HUD in the overlay
// through the `Dom` capability, reads files through the `Fetch` capability, takes the files its user
// drops or picks through `files`, and
// waits on storage by ticket.

import {createDom} from './dom.mjs';
import {createGpu} from './gpu.mjs';
import {createFetch} from './fetch.mjs';
import {createFiles} from './files.mjs';
import {loadSave, storeSave} from './storage.mjs';
import {createRuntime} from './runtime.mjs';
import {startPage, reportApplicationError} from './application.mjs';

// ---- Input encoding ----

// Input kinds and named keys match `decode-input` and the key constants in
// src/snail/shell/app.sld.
const KEY_DOWN = 1, KEY_UP = 2, POINTER_DOWN = 3, POINTER_MOVE = 4, POINTER_UP = 5, POINTER_CANCEL = 6;
const WHEEL = 7, RESIZE = 8, POINTER_DELTA = 18, POINTER_LOCK = 19, STICK_MOVE = 20;
const namedKeys = {ArrowLeft: 1, ArrowRight: 2, ArrowUp: 3, ArrowDown: 4, Shift: 16, Escape: 27, Enter: 13, ' ': 32};

function keyCode(event) {
  if (event.key in namedKeys) return namedKeys[event.key];
  return [...event.key].length === 1 ? event.key.toLowerCase().codePointAt(0) : 0;
}

// ---- Application ----

export async function startApplication({url, canvas, overlay, storageKey, pointerLock = false, gamepad = false}) {
  let stickX = 0, stickY = 0;
  function sampleStick() {
    let pad;
    try {
      if (!document.hidden) pad = Array.from(navigator.getGamepads?.() ?? []).find(p => p?.connected && p.axes.length >= 2);
    } catch { /* The embedding page can disable the Gamepad API. */ }
    const active = pad && Math.hypot(pad.axes[0], pad.axes[1]) > 0.10;
    const x = active ? Math.round(1000 * pad.axes[0]) : 0;
    const y = active ? Math.round(-1000 * pad.axes[1]) : 0;
    if (x !== stickX || y !== stickY) {
      runtime.send(STICK_MOVE, x, y);
      stickX = x; stickY = y;
    }
  }
  const requestFrame = callback => requestAnimationFrame(now => { sampleStick(); callback(now); });
  const runtime = createRuntime({storageKey, size: () => [canvas.clientWidth, canvas.clientHeight], seed: (Math.random() * 65536) | 0,
    load: () => loadSave(storageKey), store: bytes => storeSave(storageKey, bytes),
    frames: {request: gamepad ? requestFrame : requestAnimationFrame.bind(globalThis), cancel: cancelAnimationFrame.bind(globalThis)},
    initial: () => [[8, canvas.clientWidth, canvas.clientHeight], [11, 0]],
    reportError: reportApplicationError});
  const dom = createDom(overlay, runtime), gpu = createGpu(canvas, runtime), requests = createFetch(runtime);
  const files = createFiles(runtime);
  attachInput(canvas, runtime, pointerLock);
  return startPage({runtime,
    imports: {...runtime.imports, 'snail.runtime.browser.dom': dom.imports, 'snail.runtime.gpu': gpu.imports,
      'snail.runtime.browser.fetch': requests.imports, 'snail.runtime.browser.files': files.imports},
    reset() { dom.reset(); gpu.reset(); requests.reset(); files.reset(); }}, url);
}

// Wheel deltas arrive in pixels, lines or pages; the application gets pixels.
function wheelPixels(event) {
  return Math.round(event.deltaY * [1, 16, innerHeight][event.deltaMode]);
}

function attachInput(canvas, runtime, pointerLock) {
  const locked = () => document.pointerLockElement === canvas;
  const send = (kind, a = 0, b = 0, c = 0, d = 0) => runtime.send(kind, a | 0, b | 0, c | 0, d | 0);
  // A key held with Ctrl, Alt or Meta belongs to the browser, so shortcuts
  // such as reloading keep working; Shift travels with the key. Keys typed
  // into a field stay there.
  addEventListener('keydown', event => {
    if (event.ctrlKey || event.altKey || event.metaKey || (event.key === 'Escape' && locked())) return;
    if (event.target.closest?.('input, textarea, select') || (event.target instanceof HTMLButtonElement && (event.key === 'Enter' || event.key === ' '))) return;
    const code = keyCode(event);
    if (pointerLock && event.repeat) return;
    if (code === 112 && pointerLock && locked()) document.exitPointerLock();
    if (code) { send(KEY_DOWN, code, event.shiftKey ? 1 : 0); event.preventDefault(); }
  });
  addEventListener('keyup', event => { const code = keyCode(event); if (code) send(KEY_UP, code); });
  canvas.addEventListener('pointerdown', event => {
    if (pointerLock && event.pointerType === 'mouse' && event.button === 0 && !locked() && canvas.requestPointerLock) {
      canvas.focus();
      canvas.requestPointerLock()?.catch(() => {});
      return; // The activation click only captures. The next click reaches the game.
    }
    if (!locked()) canvas.setPointerCapture?.(event.pointerId);
    send(POINTER_DOWN, event.pointerId, event.offsetX, event.offsetY, event.button);
  });
  canvas.addEventListener('pointermove', event => {
    if (pointerLock && event.pointerType === 'mouse' && (locked() || (event.buttons & 2))) {
      send(POINTER_DELTA, event.movementX, event.movementY);
    } else send(POINTER_MOVE, event.pointerId, event.offsetX, event.offsetY);
  });
  if (pointerLock) {
    document.addEventListener('pointerlockchange', () => send(POINTER_LOCK, Number(locked())));
    addEventListener('blur', () => {
      if (locked()) document.exitPointerLock();
      send(POINTER_LOCK, 0);
    });
  }
  canvas.addEventListener('pointerup', event => send(POINTER_UP, event.pointerId, event.offsetX, event.offsetY));
  canvas.addEventListener('pointercancel', event => send(POINTER_CANCEL, event.pointerId));
  canvas.addEventListener('wheel', event => { send(WHEEL, wheelPixels(event)); event.preventDefault(); }, {passive: false});
  canvas.addEventListener('contextmenu', event => event.preventDefault());
  // A hidden canvas, as in a closed dock, keeps its last size.
  new ResizeObserver(() => { if (canvas.clientWidth && canvas.clientHeight) send(RESIZE, canvas.clientWidth, canvas.clientHeight); }).observe(canvas);
}
