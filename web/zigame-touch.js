// Touch controls over the game (docs/WEB.md -> "Touch controls"). A phone has no keys and no
// pad, so on a touch screen the page draws a stick and the game's buttons over the canvas and
// plays them as a **virtual Standard Gamepad**: the stick is the pad's left (or right) stick,
// analogue, and each button presses the pad button, trigger or key the input map binds to its
// action. The game needs no touch code; its input map works unchanged; what the overlay sends
// is the same input a pad would, so a recording holds it like any other (`zigame_web_record`).
//
// Which controls is the game's to say (`project.json` -> `web.touch`); the module hands the page
// that layout already resolved, in the page's numbers (`zigame_web_touch()`, src/web/touch.zig):
//
//   {"enabled":true, "stick":{"kind":"axes","side":"left"} | {"kind":"dpad"} |
//                            {"kind":"keys","keys":[l,r,u,d]} | null,
//    "buttons":[{"action","label","pad"|"trigger"|"key"}], "top":[…], "skip":"Skip",
//    "theme":{accent,surface,text},
//    "size":1.3, "opacity":0.6, "mirrored":true}      (the player's own, each when they changed it)
//
// While a film is on that may be skipped, the top row has a button for it, `skip`; the film says
// what that presses (`zigame_web_touch_skip()`, asked before every frame).
//
// The player's own controls and options (docs/CONTROLS.md) can change while the game runs:
// `zigame_web_touch_revision()` moves then, and the controls are drawn again from a fresh layout.
//
// The controls appear only on a touch screen — at once where the primary pointer is coarse
// (`(pointer: coarse)`: phones, tablets), else at the first `touchstart` — never on a desktop
// with a mouse; a key the game hears hides them again until the next touch. Nothing scrolls,
// zooms or selects under them (`touch-action: none`, every touch's default prevented), they keep
// clear of a notch and the home bar (`env(safe-area-inset-*)`), and everything held is let go on
// `touchcancel`, on the window's `blur` and when the tab is hidden.

/** The Standard Gamepad's d-pad buttons (`src/web/pads.zig` `standard_buttons`). */
export const dpadButtons = { up: 12, down: 13, left: 14, right: 15 };

/** The pad index the controls report as (`src/web/pads.zig` `touch_pad`): its own, so they are always player 1's. */
export const touchPad = 4;

/** How far the stick's knob travels from its centre, in layout units (one unit is about a CSS pixel on a phone). */
export const stickReach = 52;

/**
 * The module's touch layout (`zigame_web_touch()`), or null when the module has no such export
 * (an older build, the stand-in), answers nothing, or answers what is not JSON.
 */
export function readTouchLayout(exports, decoder = new TextDecoder()) {
  if (typeof exports?.zigame_web_touch !== "function" || typeof exports.zigame_web_touch_len !== "function") return null;
  const pointer = exports.zigame_web_touch() >>> 0;
  if (pointer === 0) return null;
  const length = exports.zigame_web_touch_len() >>> 0;
  try {
    return JSON.parse(decoder.decode(new Uint8Array(exports.memory.buffer, pointer, length)));
  } catch {
    return null;
  }
}

/**
 * Where a stick held `dx`, `dy` screen pixels from its centre points, with `reach` pixels its
 * full travel: `[x, y]` in -1..1, inside the unit circle, down positive (as the Gamepad API
 * gives it). The engine's dead zone applies after, as for a real stick.
 */
export function stickVector(dx, dy, reach) {
  if (!(reach > 0) || !Number.isFinite(dx) || !Number.isFinite(dy)) return [0, 0];
  let x = dx / reach;
  let y = dy / reach;
  const length = Math.hypot(x, y);
  if (length > 1) {
    x /= length;
    y /= length;
  }
  return [x, y];
}

/**
 * The directions a stick vector presses as a d-pad (or as keys): eight ways, none inside
 * `deadZone`; a direction counts once the vector leans past 22.5° towards it, so a diagonal
 * presses two.
 */
export function stickDirections(x, y, deadZone = 0.3) {
  const none = { left: false, right: false, up: false, down: false };
  const length = Math.hypot(x, y);
  if (!(length > deadZone)) return none;
  const lean = Math.sin(Math.PI / 8) * length;
  return { left: x < -lean, right: x > lean, up: y < -lean, down: y > lean };
}

/**
 * Where the main buttons sit, in layout units from the bottom-right corner (inside the safe
 * area) to each button's centre: the first, the biggest, nearest the corner, under the thumb;
 * up to three more on an arc left of and above it, two more above those. All of it fits
 * beside the stick on a phone held upright (420 units: `--zigame-touch-unit` shrinks to fit).
 */
export function buttonPlaces(count) {
  const primary = { right: 74, bottom: 74, size: 84 };
  if (count <= 0) return [];
  const places = [primary];
  const others = Math.min(count, 6) - 1;
  const inner = Math.min(others, 3);
  const outer = others - inner;
  const innerAngles = [[], [145], [172, 104], [180, 135, 90]][inner];
  const outerAngles = [[], [110], [120, 95]][outer];
  const at = (angle, radius) => {
    const radians = (angle * Math.PI) / 180;
    return { right: primary.right - Math.cos(radians) * radius, bottom: primary.bottom + Math.sin(radians) * radius, size: 62 };
  };
  for (const angle of innerAngles) places.push(at(angle, 110));
  for (const angle of outerAngles) places.push(at(angle, 186));
  return places;
}

/** What the stick reaches to from its edge of the screen, in layout units (its ring, `styleSheet`). */
const stickWidth = 166;

/**
 * The controls' unit in CSS, `size` times the usual: as large as asked for, and no larger than
 * leaves the stick and the buttons side by side on a phone held upright. At the usual size that is
 * 420 units across, whatever the buttons.
 */
export function touchUnit(layout) {
  const size = Number(layout?.size) || 1;
  const reach = Math.max(0, ...buttonPlaces((layout?.buttons ?? []).length).map((place) => place.right + place.size / 2));
  const across = size > 1 ? Math.min(420, Math.ceil((layout?.stick ? stickWidth : 0) + reach + 14)) : 420;
  const usual = "clamp(0.8px, 0.26vmin, 1.3px)";
  return `min(${size === 1 ? usual : `calc(${usual} * ${size})`}, calc(100vw / ${across}))`;
}

/**
 * What the skip button presses, from `zigame_web_touch_skip()`: null for 0 (no film to skip),
 * else a pad button (its index and 1), a trigger (101 the left, 102 the right) or a key (its
 * place in the key table and 1001).
 */
export function skipSend(code) {
  if (!(code > 0)) return null;
  if (code > 1000) return { key: code - 1001 };
  if (code > 100) return { trigger: code === 101 ? "left" : "right" };
  return { pad: code - 1 };
}

/**
 * The controls' state with no DOM: the stick and every button held, as the pad report the
 * module takes (`zigame_web_gamepad`) and the keys it sends (`key(index, down)`, the key table's
 * index, as `zigame_web_key` takes it).
 *
 * A button tapped and let go between two frames still counts: it stays in the report until a
 * frame has stepped the game (`afterFrame(steps)` with steps > 0), as the module latches a tapped
 * key — a pad report is the state of one frame, and the module forgets it after that frame.
 */
export class TouchPad {
  constructor(layout, { key = () => {} } = {}) {
    this.layout = layout;
    this.key = key;
    this.stick = [0, 0];
    this.held = new Set();
    this.tapped = new Set();
    this.keysDown = new Set();
  }

  /** The stick now points at `x`, `y` (`stickVector`). */
  stickTo(x, y) {
    this.stick = [x, y];
    if (this.layout.stick?.kind === "keys") this.#stickKeys();
  }

  /** The stick is let go: back to the centre. */
  stickRelease() {
    this.stickTo(0, 0);
  }

  /** A button of `layout.buttons` or `layout.top` is pressed. */
  press(button) {
    if (this.held.has(button)) return;
    this.held.add(button);
    this.tapped.add(button);
    if (button.key !== undefined) this.#setKey(button.key, true);
  }

  /** A button is let go. */
  release(button) {
    if (!this.held.delete(button)) return;
    if (button.key !== undefined) this.#setKey(button.key, false);
  }

  /** Let go of everything at once: nothing stays held that no finger holds. */
  releaseAll() {
    for (const button of [...this.held]) this.release(button);
    this.tapped.clear();
    this.stickRelease();
    for (const index of [...this.keysDown]) this.#setKey(index, false);
  }

  /** After a frame: a tap is forgotten once the game has stepped with it. */
  afterFrame(steps) {
    if (steps > 0) this.tapped.clear();
  }

  /** Another layout in the old one's place (`releaseAll` first: the buttons are other ones). */
  change(layout) {
    this.layout = layout;
  }

  /** Whether a finger is on any of it, or was since the game last stepped. */
  get touched() {
    return this.held.size > 0 || this.tapped.size > 0 || this.keysDown.size > 0 || this.stick[0] !== 0 || this.stick[1] !== 0;
  }

  /** Whether `button` reads as down this frame (held, or tapped since the last step). */
  isDown(button) {
    return this.held.has(button) || this.tapped.has(button);
  }

  /**
   * This frame's virtual pad as `{ buttons, leftx, lefty, rightx, righty, lefttrigger,
   * righttrigger }`, or null when it presses nothing (no report: the pad is at rest).
   */
  report() {
    const report = { buttons: 0, leftx: 0, lefty: 0, rightx: 0, righty: 0, lefttrigger: 0, righttrigger: 0 };
    const [x, y] = this.stick;
    const stick = this.layout.stick;
    if (stick?.kind === "axes") {
      const side = stick.side === "right" ? "right" : "left";
      report[`${side}x`] = x;
      report[`${side}y`] = y;
    } else if (stick?.kind === "dpad") {
      const directions = stickDirections(x, y);
      for (const [direction, index] of Object.entries(dpadButtons)) if (directions[direction]) report.buttons |= 1 << index;
    }
    for (const button of new Set([...this.held, ...this.tapped])) {
      if (button.pad !== undefined) report.buttons |= 1 << button.pad;
      else if (button.trigger === "left") report.lefttrigger = 1;
      else if (button.trigger === "right") report.righttrigger = 1;
    }
    report.buttons >>>= 0;
    const idle = report.buttons === 0 && report.leftx === 0 && report.lefty === 0 && report.rightx === 0 && report.righty === 0 && report.lefttrigger === 0 && report.righttrigger === 0;
    return idle ? null : report;
  }

  #stickKeys() {
    const directions = stickDirections(this.stick[0], this.stick[1]);
    const keys = this.layout.stick.keys ?? [];
    ["left", "right", "up", "down"].forEach((direction, at) => {
      const index = keys[at];
      if (index === undefined || index < 0) return;
      this.#setKey(index, directions[direction]);
    });
  }

  #setKey(index, down) {
    if (down === this.keysDown.has(index)) return;
    if (down) this.keysDown.add(index);
    else this.keysDown.delete(index);
    this.key(index, down);
  }
}

/** `#rrggbb` as `rgba(r, g, b, alpha)`; a colour that is not one is `fallback`. */
export function rgba(hex, alpha, fallback = "#808080") {
  const match = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex ?? "") ?? /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(fallback);
  const [r, g, b] = match.slice(1).map((part) => parseInt(part, 16));
  return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}

const unit = (value) => `calc(var(--zigame-touch-unit) * ${Number(value.toFixed(2))})`;
const fromSide = (side, value) => `calc(env(safe-area-inset-${side}, 0px) + ${unit(value)})`;
const fromBottom = (value) => `calc(env(safe-area-inset-bottom, 0px) + ${unit(value)})`;

/** The controls' style sheet, coloured by the game's theme. */
function styleSheet(theme) {
  const accent = theme?.accent;
  const surface = theme?.surface;
  const text = theme?.text;
  return `
.zigame-touch { position: fixed; inset: 0; z-index: 1; pointer-events: none; user-select: none; -webkit-user-select: none;
  -webkit-touch-callout: none; -webkit-tap-highlight-color: transparent;
  --zigame-touch-unit: ${touchUnit(null)}; font-family: "zigame-sans", system-ui, -apple-system, "Segoe UI", sans-serif; }
.zigame-touch[hidden] { display: none; }
.zigame-touch > * { pointer-events: auto; touch-action: none; position: absolute; box-sizing: border-box; }
.zigame-touch-stick { left: env(safe-area-inset-left, 0px); bottom: env(safe-area-inset-bottom, 0px); width: ${unit(196)}; height: ${unit(196)}; }
.zigame-touch-base { position: absolute; left: ${unit(30)}; top: ${unit(30)}; width: ${unit(136)}; height: ${unit(136)}; border-radius: 50%;
  background: ${rgba(surface, 0.38)}; border: ${unit(2)} solid ${rgba(text, 0.32)}; box-sizing: border-box; pointer-events: none; }
.zigame-touch-knob { position: absolute; left: 50%; top: 50%; width: ${unit(64)}; height: ${unit(64)}; margin: ${unit(-32)} 0 0 ${unit(-32)};
  border-radius: 50%; background: ${rgba(accent, 0.78)}; border: ${unit(2)} solid ${rgba(text, 0.7)}; box-sizing: border-box; }
.zigame-touch-button { display: flex; align-items: center; justify-content: center; text-align: center; border-radius: 50%; overflow: hidden;
  padding: ${unit(6)}; line-height: 1.1; font-weight: 700; color: ${rgba(text, 0.96)}; overflow-wrap: anywhere;
  background: ${rgba(surface, 0.5)}; border: ${unit(2)} solid ${rgba(text, 0.42)}; text-shadow: 0 1px 2px rgba(0, 0, 0, 0.55); }
.zigame-touch-button.zigame-touch-primary { background: ${rgba(accent, 0.5)}; border-color: ${rgba(text, 0.55)}; }
.zigame-touch-button.zigame-touch-down { background: ${rgba(accent, 0.88)}; border-color: ${rgba(text, 0.9)}; transform: scale(0.93); }
.zigame-touch-top { display: flex; gap: ${unit(8)}; top: calc(env(safe-area-inset-top, 0px) + ${unit(10)}); right: ${fromSide("right", 10)}; pointer-events: none; }
.zigame-touch-mirrored > .zigame-touch-stick { left: auto; right: env(safe-area-inset-right, 0px); }
.zigame-touch-mirrored .zigame-touch-base { left: auto; right: ${unit(30)}; }
.zigame-touch-mirrored > .zigame-touch-top { right: auto; left: ${fromSide("left", 10)}; }
.zigame-touch-top > .zigame-touch-button { position: static; pointer-events: auto; touch-action: none; border-radius: ${unit(18)};
  height: ${unit(38)}; min-width: ${unit(56)}; padding: 0 ${unit(14)}; font-size: ${unit(14)}; white-space: nowrap; }
.zigame-touch-top > .zigame-touch-button[hidden] { display: none; }
`;
}

/** The font size a round button's label gets, by its length: a short word large, a long one in two lines. */
function labelSize(label, size) {
  const length = [...String(label)].length;
  if (length <= 4) return size * 0.26;
  if (length <= 6) return size * 0.22;
  if (length <= 8) return size * 0.19;
  return size * 0.16;
}

/**
 * The touch controls on the page: built at the first touch (or at once on a coarse-pointer
 * device), fed to the module as a virtual pad each frame. `layout` is `readTouchLayout`'s; a
 * layout that is null or `{"enabled":false}` makes nothing. `gesture()` is called on a touch's
 * end, which lets the sound start (the canvas's own listeners never see a touch on a control).
 * The module is told that this screen is touched, and when a finger is on the controls
 * (`zigame_web_finger`): its prompts then show what is on the glass.
 *
 * Returns `{ pad, shown(), element(), show(), hide(), beforeFrame(), afterFrame(steps),
 * releaseAll(), detach() }`: call `beforeFrame` before each `zigame_web_frame`, and `afterFrame`
 * with the steps the frame made.
 */
export function connectTouch({ exports, layout: first, document: page, window: view = globalThis, gesture = () => {} }) {
  let layout = first;
  if (!layout || layout.enabled === false || !page?.body) return null;
  const pad = new TouchPad(layout, { key: (index, down) => exports.zigame_web_key(index, down ? 1 : 0) });
  const listeners = [];
  const listen = (on, type, handler, options) => {
    if (!on?.addEventListener) return;
    on.addEventListener(type, handler, options);
    listeners.push(() => on.removeEventListener(type, handler, options));
  };
  // What the module was told last: nothing, no finger on the controls, or one.
  let told = null;
  const tellFinger = (down) => {
    if (down === told || typeof exports.zigame_web_finger !== "function") return;
    told = down;
    exports.zigame_web_finger(1, down ? 1 : 0);
  };
  const revisionNow = () => (typeof exports.zigame_web_touch_revision === "function" ? exports.zigame_web_touch_revision() >>> 0 : 0);
  let revision = revisionNow();

  const active = { passive: false };
  let root = null;
  let knob = null;
  const elements = new Map();
  const skip = { action: "skip" };
  let skipCode = 0;

  const paintStick = () => {
    if (!knob) return;
    const [x, y] = pad.stick;
    knob.style.transform = `translate(${unit(x * stickReach)}, ${unit(y * stickReach)})`;
  };
  const paintButtons = () => {
    for (const [button, element] of elements) element.classList.toggle("zigame-touch-down", pad.held.has(button));
  };
  const releaseAll = () => {
    pad.releaseAll();
    paintStick();
    paintButtons();
  };
  // The skip button comes and goes with the film; what a finger still holds then is let go.
  const tendSkip = () => {
    const element = elements.get(skip);
    const code = exports.zigame_web_touch_skip?.() ?? 0;
    if (!element || code === skipCode) return;
    skipCode = code;
    pad.release(skip);
    for (const kind of ["pad", "trigger", "key"]) delete skip[kind];
    Object.assign(skip, skipSend(code));
    element.hidden = code === 0;
    paintButtons();
  };

  const build = () => {
    if (!page.getElementById("zigame-touch-style")) {
      const style = page.createElement("style");
      style.id = "zigame-touch-style";
      style.textContent = styleSheet(layout.theme);
      page.head?.appendChild(style) ?? page.body.appendChild(style);
    }
    root = page.createElement("div");
    root.className = `zigame-touch${layout.mirrored ? " zigame-touch-mirrored" : ""}`;
    root.setAttribute("aria-label", "Touch controls");
    if (Number(layout.size) > 0 && layout.size !== 1) root.style.setProperty("--zigame-touch-unit", touchUnit(layout));
    if (Number(layout.opacity) >= 0 && layout.opacity !== 1) root.style.opacity = String(layout.opacity);
    // The buttons keep to one side, the stick to the other.
    const side = layout.mirrored ? "left" : "right";

    if (layout.stick) {
      const zone = page.createElement("div");
      zone.className = "zigame-touch-stick";
      zone.setAttribute("aria-label", "Stick");
      const base = page.createElement("div");
      base.className = "zigame-touch-base";
      knob = page.createElement("div");
      knob.className = "zigame-touch-knob";
      base.appendChild(knob);
      zone.appendChild(base);
      root.appendChild(zone);
      let finger = null;
      const follow = (touch) => {
        const rect = base.getBoundingClientRect();
        const scale = rect.width > 0 ? rect.width / 136 : 1;
        pad.stickTo(...stickVector(touch.clientX - (rect.left + rect.width / 2), touch.clientY - (rect.top + rect.height / 2), stickReach * scale));
        paintStick();
      };
      listen(zone, "touchstart", (event) => {
        event.preventDefault();
        if (finger !== null) return;
        const touch = event.changedTouches[0];
        finger = touch.identifier;
        follow(touch);
      }, active);
      listen(zone, "touchmove", (event) => {
        event.preventDefault();
        for (const touch of event.changedTouches) if (touch.identifier === finger) follow(touch);
      }, active);
      listen(zone, "touchend", (event) => {
        event.preventDefault();
        for (const touch of event.changedTouches) {
          if (touch.identifier !== finger) continue;
          finger = null;
          pad.stickRelease();
          paintStick();
        }
        gesture();
      }, active);
      listen(zone, "touchcancel", () => {
        finger = null;
      });
    }

    const makeButton = (button, parent, place, primary) => {
      const element = page.createElement("div");
      element.className = `zigame-touch-button${primary ? " zigame-touch-primary" : ""}`;
      element.textContent = button.label;
      element.setAttribute("role", "button");
      element.setAttribute("aria-label", button.label);
      element.dataset.action = button.action;
      if (place) {
        Object.assign(element.style, {
          width: unit(place.size), height: unit(place.size), fontSize: unit(labelSize(button.label, place.size)),
          [side]: fromSide(side, place.right - place.size / 2), bottom: fromBottom(place.bottom - place.size / 2),
        });
      }
      const fingers = new Set();
      listen(element, "touchstart", (event) => {
        event.preventDefault();
        for (const touch of event.changedTouches) fingers.add(touch.identifier);
        pad.press(button);
        paintButtons();
      }, active);
      listen(element, "touchend", (event) => {
        event.preventDefault();
        for (const touch of event.changedTouches) fingers.delete(touch.identifier);
        if (fingers.size === 0) {
          pad.release(button);
          paintButtons();
        }
        gesture();
      }, active);
      listen(element, "touchcancel", () => fingers.clear());
      elements.set(button, element);
      parent.appendChild(element);
    };
    const buttons = layout.buttons ?? [];
    const places = buttonPlaces(buttons.length);
    buttons.slice(0, places.length).forEach((button, at) => makeButton(button, root, places[at], at === 0));
    // The row ends at the right edge: the one that comes and goes is first, and moves nothing.
    const top = page.createElement("div");
    top.className = "zigame-touch-top";
    skip.label = layout.skip || "Skip";
    skipCode = 0;
    makeButton(skip, top, null, false);
    elements.get(skip).hidden = true;
    for (const button of layout.top ?? []) makeButton(button, top, null, false);
    root.appendChild(top);
    // `touchcancel` (the system took the touches: a call, a gesture of the OS) lets go of all.
    listen(root, "touchcancel", releaseAll);
    // Nothing under the controls selects, opens a menu or starts a drag.
    for (const type of ["contextmenu", "selectstart", "dragstart"]) listen(root, type, (event) => event.preventDefault());
    page.body.appendChild(root);
  };

  const show = () => {
    if (!root) build();
    root.hidden = false;
    if (told === null) tellFinger(false);
  };
  // The player changed their controls or their options: the same controls anew, from what the
  // module says now. Nothing is drawn again for a change that is not about them.
  let drawn = JSON.stringify(layout);
  const followPlayer = () => {
    const now = revisionNow();
    if (now === revision) return;
    revision = now;
    const next = readTouchLayout(exports);
    if (!next || next.enabled === false || JSON.stringify(next) === drawn) return;
    drawn = JSON.stringify(next);
    releaseAll();
    layout = next;
    pad.change(next);
    if (!root) return;
    const hidden = root.hidden;
    elements.clear();
    root.remove();
    build();
    root.hidden = hidden;
  };
  const hide = () => {
    if (!root || root.hidden) return;
    releaseAll();
    root.hidden = true;
  };

  // A touch screen: the controls come with the first touch, or at once where the primary
  // pointer is a finger. A key the game hears puts them away (a keyboard plugged into a tablet).
  listen(view, "touchstart", show, { capture: true, passive: true });
  listen(view, "keydown", hide);
  listen(view, "blur", releaseAll);
  listen(page, "visibilitychange", () => {
    if (page.visibilityState === "hidden") releaseAll();
  });
  try {
    if (view.matchMedia?.("(pointer: coarse)").matches) show();
  } catch {
    // No media queries (a test's fake window): wait for a touch.
  }

  return {
    pad,
    shown: () => Boolean(root && !root.hidden),
    element: () => root,
    show,
    hide,
    releaseAll,
    beforeFrame() {
      followPlayer();
      if (root) tellFinger(pad.touched);
      tendSkip();
      const report = pad.report();
      if (!report) return;
      exports.zigame_web_gamepad(touchPad, report.buttons, report.leftx, report.lefty, report.rightx, report.righty, report.lefttrigger, report.righttrigger);
    },
    afterFrame(steps) {
      pad.afterFrame(steps);
    },
    detach() {
      releaseAll();
      for (const remove of listeners.splice(0)) remove();
      root?.remove();
      root = null;
    },
  };
}
