// The touch controls (web/zigame-touch.js, docs/WEB.md -> "Touch controls"), in two phases:
//
//   node tools/web/touch_check.mjs                                   # 1. the logic, no browser
//   node tools/web/touch_check.mjs --zigame zig-out/bin/zigame --wasm zig-out/web/zigame.wasm \
//                                  --chrome <path> [--out <dir>]     # 1, then 2. the page as a phone
//
// 1. logic    under Node with fake DOM objects: where a stick points and what it presses as a
//             d-pad or as keys; where the buttons sit (none overlaps); the virtual pad's report,
//             a tap that lasts until a step, a key sent once; nothing built on a desktop until a
//             touch, at once where the pointer is coarse, nothing for `"touch": false`; the stick
//             and a button at once; the lowest pad index no real pad has; touchcancel, blur and a
//             hidden tab let go of everything, a key puts the controls away; every touch on a
//             control has its default prevented (no scroll, no zoom, no mouse emulation).
// 2. browser  the top-down template packaged by `zigame build --web` in headless Chromium
//             (WebGPU): as a desktop (no touch) there are no controls, even after a click and a
//             key; as a phone (844 x 390, mobile, touch emulation, Input.dispatchTouchEvent)
//             they are there, a tap on Play reaches the game's own menu, holding the stick moves
//             the game away from an untouched run's digest, the stick and the primary button
//             press together, touchcancel lets go of both, a swipe and a pinch move neither the
//             page nor its zoom — and the page's recording of all of it (`?record=1`) replays
//             natively (`zigame run --replay --digest`) to the page's digest on EVERY frame.
//             Screenshots (phone.png, portrait.png) land in --out for reading.
//
// Offline and headless (docs/TESTING.md -> "What to run"): run it inside `unshare -rn`.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { repoRoot } from "./zig.mjs";
import { serveFolder, launchChrome } from "./chrome.mjs";
import { nativeDigests } from "./replay.mjs";
import { connectInput } from "../../web/zigame.js";
import { readTouchLayout, stickVector, stickDirections, buttonPlaces, touchUnit, skipSend, TouchPad, connectTouch, dpadButtons, stickReach } from "../../web/zigame-touch.js";

const args = process.argv.slice(2);
const option = (name, fallback = null) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : fallback;
};
const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-touch")));

const results = [];
async function test(name, body) {
  try {
    await body();
    results.push({ name, ok: true });
    console.log(`ok   ${name}`);
  } catch (error) {
    results.push({ name, ok: false });
    console.log(`FAIL ${name}\n     ${(error.stack || String(error)).split("\n").slice(0, 6).join("\n     ")}`);
  }
}
function check(name, ok, detail = "") {
  results.push({ name, ok: Boolean(ok) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
  return Boolean(ok);
}

// ---- 1. the logic, with fake DOM objects ---------------------------------------------------------

/** An event target that bubbles to its `parentNode`, like the DOM's. */
class FakeTarget {
  constructor() {
    this.listeners = new Map();
    this.parentNode = null;
  }
  addEventListener(type, handler) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(handler);
  }
  removeEventListener(type, handler) {
    const list = this.listeners.get(type) ?? [];
    const at = list.indexOf(handler);
    if (at >= 0) list.splice(at, 1);
  }
  dispatch(type, fields = {}) {
    const event = { type, target: this, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; }, ...fields };
    for (let node = this; node; node = node.parentNode) for (const handler of [...(node.listeners.get(type) ?? [])]) handler(event);
    return event;
  }
  listenerCount() {
    let count = 0;
    for (const list of this.listeners.values()) count += list.length;
    return count;
  }
}

class FakeElement extends FakeTarget {
  constructor(tag) {
    super();
    this.tagName = tag;
    this.children = [];
    this.style = { setProperty(name, value) { this[name] = value; } };
    this.dataset = {};
    this.attributes = {};
    this.hidden = false;
    this.className = "";
    this.textContent = "";
    this.id = "";
    this.rect = { left: 0, top: 0, width: 136, height: 136 };
    const element = this;
    this.classList = {
      toggle(name, on) {
        const names = new Set(element.className.split(" ").filter(Boolean));
        if (on) names.add(name);
        else names.delete(name);
        element.className = [...names].join(" ");
      },
      contains: (name) => element.className.split(" ").includes(name),
    };
  }
  setAttribute(name, value) {
    this.attributes[name] = String(value);
  }
  appendChild(child) {
    child.parentNode = this;
    this.children.push(child);
    return child;
  }
  remove() {
    if (!this.parentNode) return;
    this.parentNode.children.splice(this.parentNode.children.indexOf(this), 1);
    this.parentNode = null;
  }
  getBoundingClientRect() {
    return this.rect;
  }
  *walk() {
    yield this;
    for (const child of this.children) yield* child.walk();
  }
  find(predicate) {
    for (const node of this.walk()) if (predicate(node)) return node;
    return null;
  }
}

function fakePage({ coarse = false } = {}) {
  const document = new FakeTarget();
  document.head = new FakeElement("head");
  document.body = new FakeElement("body");
  document.visibilityState = "visible";
  document.createElement = (tag) => new FakeElement(tag);
  document.getElementById = (id) => document.head.find((node) => node.id === id) ?? document.body.find((node) => node.id === id);
  const view = new FakeTarget();
  view.matchMedia = (query) => ({ matches: query === "(pointer: coarse)" && coarse });
  const calls = [];
  const exports = {
    zigame_web_gamepad: (...report) => calls.push(["pad", ...report]),
    zigame_web_key: (index, down) => calls.push(["key", index, down]),
  };
  const overlay = () => document.body.find((node) => node.classList.contains("zigame-touch"));
  const byAction = (action) => overlay()?.find((node) => node.dataset.action === action) ?? null;
  const stickZone = () => overlay()?.find((node) => node.className === "zigame-touch-stick") ?? null;
  return { document, view, exports, calls, overlay, byAction, stickZone };
}

const touchAt = (identifier, clientX, clientY) => ({ changedTouches: [{ identifier, clientX, clientY }] });

/** The default layout the module hands a template's page (src/web/touch_tests.zig). */
const defaultLayout = () => ({
  enabled: true,
  stick: { kind: "axes", side: "left" },
  buttons: [{ action: "jump", label: "Jump", pad: 0 }, { action: "fire", label: "Fire", pad: 2 }, { action: "interact", label: "Interact", pad: 3 }],
  top: [{ action: "pause", label: "Pause", pad: 9 }],
  theme: { accent: "#528df1", surface: "#212534", text: "#eceff6" },
});

async function logic() {
  await test("logic: the stick points where the finger is, down positive, never past the rim", () => {
    assert.deepEqual(stickVector(26, 0, 52), [0.5, 0]);
    assert.deepEqual(stickVector(0, -52, 52), [0, -1]);
    const [x, y] = stickVector(300, 400, 52);
    assert.ok(Math.abs(Math.hypot(x, y) - 1) < 1e-9 && Math.abs(x - 0.6) < 1e-9 && Math.abs(y - 0.8) < 1e-9);
    assert.deepEqual(stickVector(Number.NaN, 3, 52), [0, 0]);
    assert.deepEqual(stickVector(3, 3, 0), [0, 0]);
  });

  await test("logic: as a d-pad the stick presses eight ways, nothing inside the dead zone", () => {
    assert.deepEqual(stickDirections(0.1, 0.1), { left: false, right: false, up: false, down: false });
    assert.deepEqual(stickDirections(1, 0), { left: false, right: true, up: false, down: false });
    assert.deepEqual(stickDirections(0, -1), { left: false, right: false, up: true, down: false });
    assert.deepEqual(stickDirections(-0.7, 0.7), { left: true, right: false, up: false, down: true });
    // 15° off the horizontal is still only right.
    assert.deepEqual(stickDirections(Math.cos(Math.PI / 12), -Math.sin(Math.PI / 12)), { left: false, right: true, up: false, down: false });
  });

  await test("logic: up to six buttons sit around the corner, the first biggest, none overlapping another", () => {
    for (let count = 1; count <= 8; count++) {
      const places = buttonPlaces(count);
      assert.equal(places.length, Math.min(count, 6));
      assert.ok(places.every((place, at) => at === 0 || place.size < places[0].size));
      for (const place of places) assert.ok(place.right >= place.size / 2 && place.bottom >= place.size / 2, `inside the corner: ${JSON.stringify(place)}`);
      for (let a = 0; a < places.length; a++) {
        for (let b = a + 1; b < places.length; b++) {
          const gap = Math.hypot(places[a].right - places[b].right, places[a].bottom - places[b].bottom) - (places[a].size + places[b].size) / 2;
          assert.ok(gap >= 8, `${count} buttons: ${a} and ${b} are ${gap.toFixed(1)} apart`);
        }
      }
      // Beside the stick's 196-unit corner, 8 apart, on a phone held upright (420 units wide).
      assert.ok(places.every((place) => place.right + place.size / 2 + 8 + 196 <= 420), `${count} buttons reach the stick`);
    }
  });

  await test("logic: the virtual pad reports nothing at rest, the stick as the left stick's axes, a button by its bit", () => {
    const pad = new TouchPad(defaultLayout());
    assert.equal(pad.report(), null);
    pad.stickTo(0.5, -0.25);
    assert.deepEqual(pad.report(), { buttons: 0, leftx: 0.5, lefty: -0.25, rightx: 0, righty: 0, lefttrigger: 0, righttrigger: 0 });
    const fire = pad.layout.buttons[1];
    pad.press(fire);
    assert.equal(pad.report().buttons, 1 << 2);
    pad.stickRelease();
    pad.release(fire);
    pad.afterFrame(1);
    assert.equal(pad.report(), null, "let go after a step: at rest");
    const right = new TouchPad({ ...defaultLayout(), stick: { kind: "axes", side: "right" } });
    right.stickTo(-1, 0);
    assert.equal(right.report().rightx, -1);
    assert.equal(right.report().leftx, 0);
  });

  await test("logic: a tap shorter than a frame still reaches the game: it reads as down until a frame has stepped", () => {
    const layout = defaultLayout();
    const pad = new TouchPad(layout);
    pad.press(layout.buttons[0]);
    pad.release(layout.buttons[0]);
    assert.equal(pad.report()?.buttons, 1, "tapped between two frames");
    pad.afterFrame(0);
    assert.equal(pad.report()?.buttons, 1, "a frame with no step keeps it");
    pad.afterFrame(1);
    assert.equal(pad.report(), null);
  });

  await test("logic: a d-pad stick presses the Standard d-pad buttons, a trigger pulls all the way", () => {
    const layout = { ...defaultLayout(), stick: { kind: "dpad" }, buttons: [{ action: "gas", label: "Gas", trigger: "right" }] };
    const pad = new TouchPad(layout);
    pad.stickTo(-0.7, -0.7);
    assert.equal(pad.report().buttons, (1 << dpadButtons.left) | (1 << dpadButtons.up));
    assert.equal(pad.report().leftx, 0, "a d-pad moves no axis");
    pad.press(layout.buttons[0]);
    assert.equal(pad.report().righttrigger, 1);
  });

  await test("logic: a keys stick and a key button send each key once on a change, and let go of them all", () => {
    const sent = [];
    const layout = { ...defaultLayout(), stick: { kind: "keys", keys: [10, 11, 12, -1] }, buttons: [{ action: "dash", label: "Dash", key: 40 }] };
    const pad = new TouchPad(layout, { key: (index, down) => sent.push([index, down]) });
    pad.stickTo(0.9, 0);
    pad.stickTo(1, 0.05);
    pad.stickTo(0.7, -0.7);
    pad.press(layout.buttons[0]);
    assert.deepEqual(sent, [[11, true], [12, true], [40, true]]);
    assert.equal(pad.report(), null, "keys are no pad report");
    pad.releaseAll();
    assert.deepEqual(sent.slice(3).sort(), [[11, false], [12, false], [40, false]].sort());
  });

  await test("logic: the module's layout is read from its memory; no export, nothing or not JSON is no layout", () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const text = new TextEncoder().encode(JSON.stringify(defaultLayout()));
    new Uint8Array(memory.buffer).set(text, 64);
    assert.deepEqual(readTouchLayout({ memory, zigame_web_touch: () => 64, zigame_web_touch_len: () => text.length }), defaultLayout());
    assert.equal(readTouchLayout({ memory }), null);
    assert.equal(readTouchLayout({ memory, zigame_web_touch: () => 0, zigame_web_touch_len: () => 0 }), null);
    assert.equal(readTouchLayout({ memory, zigame_web_touch: () => 64, zigame_web_touch_len: () => 3 }), null);
  });

  await test("logic: a desktop gets no controls until a touch; a coarse pointer gets them at once; \"touch\": false gets none", () => {
    const desktop = fakePage();
    const touch = connectTouch({ exports: desktop.exports, layout: defaultLayout(), document: desktop.document, window: desktop.view });
    assert.equal(desktop.overlay(), null, "nothing built on a desktop");
    assert.equal(touch.shown(), false);
    desktop.view.dispatch("keydown");
    desktop.view.dispatch("pointerdown");
    assert.equal(desktop.overlay(), null, "a key or a click builds nothing");
    desktop.view.dispatch("touchstart", touchAt(1, 10, 10));
    assert.ok(desktop.overlay() && !desktop.overlay().hidden && touch.shown(), "the first touch shows them");
    assert.ok(desktop.byAction("jump") && desktop.byAction("pause") && desktop.stickZone(), "the stick, Jump and Pause");
    assert.ok(desktop.document.getElementById("zigame-touch-style"), "their style sheet");

    const phone = fakePage({ coarse: true });
    connectTouch({ exports: phone.exports, layout: defaultLayout(), document: phone.document, window: phone.view });
    assert.ok(phone.overlay() && !phone.overlay().hidden, "shown at once on a coarse pointer");

    const off = fakePage({ coarse: true });
    assert.equal(connectTouch({ exports: off.exports, layout: { enabled: false }, document: off.document, window: off.view }), null);
    assert.equal(connectTouch({ exports: off.exports, layout: null, document: off.document, window: off.view }), null);
    assert.equal(off.overlay(), null);
  });

  await test("logic: the controls are as large, as clear and on the side the player wants them, and as they always were otherwise", () => {
    const plain = fakePage({ coarse: true });
    connectTouch({ exports: plain.exports, layout: defaultLayout(), document: plain.document, window: plain.view });
    assert.deepEqual([plain.overlay().className, plain.overlay().style["--zigame-touch-unit"], plain.overlay().style.opacity], ["zigame-touch", undefined, undefined]);
    assert.ok(plain.byAction("jump").style.right && plain.byAction("jump").style.left === undefined);

    const own = fakePage({ coarse: true });
    connectTouch({ exports: own.exports, layout: { ...defaultLayout(), size: 1.5, opacity: 0.6, mirrored: true }, document: own.document, window: own.view });
    const overlay = own.overlay();
    assert.ok(overlay.classList.contains("zigame-touch-mirrored"));
    assert.equal(overlay.style.opacity, "0.6");
    assert.match(overlay.style["--zigame-touch-unit"], /\* 1\.5\)/);
    assert.ok(own.byAction("jump").style.left && own.byAction("jump").style.right === undefined);
    // On a phone held upright they grow only until the stick and the buttons meet.
    const across = (layout) => Number(/100vw \/ (\d+)/.exec(touchUnit(layout))[1]);
    assert.equal(across(defaultLayout()), 420);
    const largest = Math.max(...buttonPlaces(3).map((place) => place.right + place.size / 2));
    assert.ok(across({ ...defaultLayout(), size: 2 }) < 420 && across({ ...defaultLayout(), size: 2 }) >= 166 + largest);
    assert.equal(across({ ...defaultLayout(), size: 0.7 }), 420);
  });

  await test("logic: the controls are drawn again when the player changed theirs, and what was held is let go", () => {
    const phone = fakePage({ coarse: true });
    let revision = 4;
    let layout = defaultLayout();
    let asked = 0;
    const memory = { buffer: new ArrayBuffer(4096) };
    Object.assign(phone.exports, {
      memory,
      zigame_web_touch_revision: () => revision,
      zigame_web_touch: () => {
        asked++;
        const bytes = new TextEncoder().encode(JSON.stringify(layout));
        new Uint8Array(memory.buffer).set(bytes, 16);
        phone.exports.zigame_web_touch_len = () => bytes.length;
        return 16;
      },
      zigame_web_touch_len: () => 0,
    });
    const touch = connectTouch({ exports: phone.exports, layout: defaultLayout(), document: phone.document, window: phone.view });
    touch.beforeFrame();
    assert.equal(asked, 0, "nothing changed: the module is not asked");
    phone.byAction("jump").dispatch("touchstart", touchAt(1, 0, 0));
    // An option that is not about them moved the revision: the same controls stay.
    const before = phone.overlay();
    revision++;
    touch.beforeFrame();
    assert.equal(phone.overlay(), before);
    assert.equal(touch.pad.held.size, 1);
    // Another button for the jump, on the other side.
    layout = { ...defaultLayout(), buttons: [{ action: "jump", label: "Jump", pad: 3 }], mirrored: true, skip: "Passer" };
    revision++;
    phone.exports.zigame_web_touch_skip = () => 2;
    touch.beforeFrame();
    assert.notEqual(phone.overlay(), before);
    assert.ok(!phone.byAction("skip").hidden && phone.byAction("skip").textContent === "Passer", "a film goes on: its button is drawn again too");
    assert.equal(phone.document.body.children.length, 1);
    assert.equal(touch.pad.held.size, 0);
    assert.equal(phone.byAction("fire"), null);
    phone.calls.length = 0;
    phone.byAction("jump").dispatch("touchstart", touchAt(2, 0, 0));
    touch.beforeFrame();
    assert.deepEqual(phone.calls.filter((call) => call[0] === "pad"), [["pad", 4, 1 << 3, 0, 0, 0, 0, 0, 0]]);
    // Put away by a key, it stays away when it is drawn again.
    phone.view.dispatch("keydown");
    layout = defaultLayout();
    revision++;
    touch.beforeFrame();
    assert.equal(phone.overlay().hidden, true);
  });

  await test("logic: the game is told of a finger on the controls and on its picture, and never of a mouse", () => {
    const desk = fakePage();
    desk.exports.zigame_web_finger = (place, down) => desk.calls.push(["finger", place, down]);
    const touch = connectTouch({ exports: desk.exports, layout: defaultLayout(), document: desk.document, window: desk.view });
    touch.beforeFrame();
    assert.deepEqual(desk.calls, []);
    desk.view.dispatch("touchstart");
    assert.deepEqual(desk.calls, [["finger", 1, 0]], "this screen can be touched");
    desk.byAction("fire").dispatch("touchstart", touchAt(1, 0, 0));
    touch.beforeFrame();
    touch.beforeFrame();
    desk.byAction("fire").dispatch("touchend", touchAt(1, 0, 0));
    touch.beforeFrame();
    touch.afterFrame(1);
    touch.beforeFrame();
    assert.deepEqual(desk.calls.filter((call) => call[0] === "finger"), [["finger", 1, 0], ["finger", 1, 1], ["finger", 1, 0]]);

    const canvas = new FakeElement("canvas");
    Object.assign(canvas, { width: 400, height: 200, focus() {} });
    const told = [];
    const exports = { zigame_web_pointer() {}, zigame_web_key() {}, zigame_web_finger: (place, down) => told.push([place, down]) };
    const view = new FakeTarget();
    connectInput({ exports, keys: new Map(), target: view, canvas });
    canvas.dispatch("pointerdown", { clientX: 5, clientY: 5, buttons: 1, pointerType: "mouse" });
    canvas.dispatch("pointerup", { clientX: 5, clientY: 5, buttons: 0, pointerType: "mouse" });
    canvas.dispatch("pointerdown", { clientX: 5, clientY: 5, buttons: 1, pointerType: "mouse" });
    view.dispatch("blur");
    assert.deepEqual(told, []);
    canvas.dispatch("pointerdown", { clientX: 5, clientY: 5, buttons: 1, pointerType: "touch" });
    canvas.dispatch("pointermove", { clientX: 9, clientY: 5, buttons: 1, pointerType: "touch" });
    canvas.dispatch("pointerup", { clientX: 9, clientY: 5, buttons: 0, pointerType: "touch" });
    assert.deepEqual(told, [[0, 1], [0, 0]]);
  });

  await test("logic: the stick and a button at once are one pad report, under the controls' own index", () => {
    const phone = fakePage({ coarse: true });
    const touch = connectTouch({ exports: phone.exports, layout: defaultLayout(), document: phone.document, window: phone.view });
    const zone = phone.stickZone();
    const base = zone.children[0];
    base.rect = { left: 30, top: 200, width: 136, height: 136 }; // centre (98, 268)
    const start = zone.dispatch("touchstart", touchAt(7, 98 + stickReach, 268));
    const press = phone.byAction("jump").dispatch("touchstart", touchAt(8, 700, 300));
    assert.ok(start.defaultPrevented && press.defaultPrevented, "no scroll, zoom or mouse emulation from a control");
    touch.beforeFrame();
    assert.deepEqual(phone.calls.at(-1), ["pad", 4, 1, 1, 0, 0, 0, 0, 0]);
    assert.ok(phone.byAction("jump").classList.contains("zigame-touch-down"), "Jump looks pressed");
    const moved = zone.dispatch("touchmove", touchAt(7, 98, 268 - stickReach / 2));
    assert.ok(moved.defaultPrevented);
    touch.beforeFrame();
    assert.deepEqual(phone.calls.at(-1), ["pad", 4, 1, 0, -0.5, 0, 0, 0, 0]);
    // The finger on the stick lifts: the button stays.
    zone.dispatch("touchend", touchAt(7, 98, 268));
    touch.beforeFrame();
    assert.deepEqual(phone.calls.at(-1), ["pad", 4, 1, 0, 0, 0, 0, 0, 0]);
  });

  await test("logic: while a film can be skipped there is a button for it, which presses what the film says and goes with it", () => {
    assert.equal(skipSend(0), null);
    assert.deepEqual([skipSend(2), skipSend(101), skipSend(102), skipSend(1042)], [{ pad: 1 }, { trigger: "left" }, { trigger: "right" }, { key: 41 }]);
    const phone = fakePage({ coarse: true });
    let code = 0;
    phone.exports.zigame_web_touch_skip = () => code;
    const touch = connectTouch({ exports: phone.exports, layout: { ...defaultLayout(), skip: "Passer" }, document: phone.document, window: phone.view });
    const button = phone.byAction("skip");
    touch.beforeFrame();
    assert.ok(button.hidden && button.textContent === "Passer", "no film: no button");
    code = 2;
    touch.beforeFrame();
    assert.ok(!button.hidden);
    button.dispatch("touchstart", touchAt(5, 10, 10));
    touch.beforeFrame();
    assert.deepEqual(phone.calls.at(-1), ["pad", 4, 1 << 1, 0, 0, 0, 0, 0, 0]);
    touch.afterFrame(1);
    // The film is over with the finger still down: nothing stays pressed.
    const told = phone.calls.length;
    code = 0;
    touch.beforeFrame();
    assert.ok(button.hidden && phone.calls.length === told, "the pad is at rest");
    // Another film with a key of its own, and a finger that comes back.
    code = 1042;
    touch.beforeFrame();
    button.dispatch("touchend", touchAt(5, 10, 10));
    button.dispatch("touchstart", touchAt(6, 10, 10));
    assert.deepEqual(phone.calls.at(-1), ["key", 41, 1]);
    code = 0;
    touch.beforeFrame();
    assert.deepEqual(phone.calls.at(-1), ["key", 41, 0]);
    // A module that does not know of it (an older build) has none.
    const old = fakePage({ coarse: true });
    connectTouch({ exports: old.exports, layout: defaultLayout(), document: old.document, window: old.view }).beforeFrame();
    assert.ok(old.byAction("skip").hidden);
  });

  await test("logic: touchcancel, the window's blur and a hidden tab let go of everything; a key puts the controls away", () => {
    for (const [what, letGo] of [
      ["touchcancel", (page) => page.byAction("jump").dispatch("touchcancel", { changedTouches: [] })],
      ["blur", (page) => page.view.dispatch("blur")],
      ["hidden", (page) => {
        page.document.visibilityState = "hidden";
        page.document.dispatch("visibilitychange");
      }],
      ["keydown", (page) => page.view.dispatch("keydown")],
    ]) {
      const phone = fakePage({ coarse: true });
      const layout = { ...defaultLayout(), buttons: [...defaultLayout().buttons, { action: "dash", label: "Dash", key: 40 }] };
      const touch = connectTouch({ exports: phone.exports, layout, document: phone.document, window: phone.view });
      phone.stickZone().dispatch("touchstart", touchAt(1, 500, 500));
      phone.byAction("jump").dispatch("touchstart", touchAt(2, 700, 300));
      phone.byAction("dash").dispatch("touchstart", touchAt(3, 650, 300));
      assert.ok(touch.pad.report(), `${what}: something held first`);
      letGo(phone);
      assert.equal(touch.pad.report(), null, `${what}: the pad is at rest`);
      assert.deepEqual(phone.calls.filter((call) => call[0] === "key"), [["key", 40, 1], ["key", 40, 0]], `${what}: the key went up`);
      assert.ok(!phone.byAction("jump").classList.contains("zigame-touch-down"), `${what}: nothing looks pressed`);
      assert.equal(phone.overlay().hidden, what === "keydown", `${what}: hidden only for a key`);
    }
  });

  await test("logic: a tap on the game itself lands — a lifted finger's pointerleave does not take the pointer away before the frame", () => {
    // A touch is pointerdown, pointerup, then pointerleave, all before the next frame: had the
    // leave cleared the pointer, the frame would see no pointer and the tap would press nothing.
    const canvas = new FakeElement("canvas");
    Object.assign(canvas, { width: 1688, height: 780, focus() {} });
    canvas.rect = { left: 0, top: 0, width: 844, height: 390 };
    const calls = [];
    const exports = { zigame_web_pointer: (x, y, buttons) => calls.push([x, y, buttons]), zigame_web_key() {} };
    const input = connectInput({ exports, keys: new Map(), target: new FakeTarget(), canvas });
    canvas.dispatch("pointerdown", { clientX: 422, clientY: 200, buttons: 1, pointerType: "touch" });
    canvas.dispatch("pointerup", { clientX: 422, clientY: 200, buttons: 0, pointerType: "touch" });
    canvas.dispatch("pointerleave", { clientX: 422, clientY: 200, buttons: 0, pointerType: "touch" });
    assert.deepEqual(calls, [[844, 400, 1], [844, 400, 0]]);
    // A mouse leaving the canvas still leaves.
    canvas.dispatch("pointerleave", { clientX: 900, clientY: 200, buttons: 0, pointerType: "mouse" });
    assert.deepEqual(calls.at(-1), [-1, -1, 0]);
    input.detach();
  });

  await test("logic: a touch's end lets the sound start; detach takes every listener and the controls away", () => {
    const phone = fakePage({ coarse: true });
    let gestures = 0;
    const touch = connectTouch({ exports: phone.exports, layout: defaultLayout(), document: phone.document, window: phone.view, gesture: () => gestures++ });
    phone.byAction("fire").dispatch("touchstart", touchAt(1, 0, 0));
    phone.byAction("fire").dispatch("touchend", touchAt(1, 0, 0));
    assert.equal(gestures, 1);
    touch.detach();
    assert.equal(phone.overlay(), null);
    assert.equal(phone.view.listenerCount() + phone.document.listenerCount(), 0);
  });
}

// ---- 2. the packaged page in headless Chromium, as a phone -----------------------------------------

function run(file, argv) {
  return execFileSync(file, argv, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 << 20 });
}

/** The page's ready state after a navigation in manual drive. */
async function openPage(chrome, url) {
  await chrome.navigate(url);
  const state = await chrome.until("globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state", "the game to start", 60000);
  if (state !== "ready") throw new Error(`the page did not start: ${state} ${await chrome.evaluate("globalThis.zigame.error")}`);
}

/** Step `count` frames of 1/60 s in the page, noting the digest before each (by frame number). */
async function stepFrames(chrome, digests, count) {
  const seen = await chrome.evaluate(`(() => { const out = []; for (let i = 0; i < ${count}; i++) { out.push([zigame.frameCount(), zigame.digest()]); if (zigame.frame(1000 / 60) < 0) break; } out.push([zigame.frameCount(), zigame.digest()]); return out; })()`);
  for (const [frame, digest] of seen) digests[frame] = digest;
}

const frameUi = "JSON.parse(new TextDecoder().decode(new Uint8Array(zigame.abi.memory.buffer, zigame.abi.zigame_web_ui() >>> 0, zigame.abi.zigame_web_ui_len() >>> 0)))";

/** The Play button's centre in CSS pixels (the engine lays it out in canvas pixels). */
async function playCentre(chrome) {
  return chrome.evaluate(`(() => { const ui = ${frameUi}; const play = ui.widgets.find((w) => w.kind === "button" && w.text === "Play");
    if (!play) return null; const box = document.getElementById("zigame").getBoundingClientRect();
    return { x: box.left + (play.rect[0] + play.rect[2] / 2) * box.width / document.getElementById("zigame").width, y: box.top + (play.rect[1] + play.rect[3] / 2) * box.height / document.getElementById("zigame").height }; })()`);
}

/** An element's centre in CSS pixels. */
const centreOf = (chrome, selector) => chrome.evaluate(`(() => { const e = document.querySelector(${JSON.stringify(selector)}); if (!e) return null; const r = e.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2, width: r.width, height: r.height }; })()`);

async function browser({ zigame, wasm, chromePath }) {
  fs.mkdirSync(outDir, { recursive: true });
  const project = path.join(outDir, "touch");
  const site = path.join(outDir, "site");
  fs.rmSync(project, { recursive: true, force: true });
  fs.rmSync(site, { recursive: true, force: true });
  run(zigame, ["new", project, "--template", "top_down_2d", "--name", "Touch"]);
  run(zigame, ["build", project, "--web", "--wasm", wasm, "--out", site]);
  const root = path.join(site, "Touch-web");
  check("build: the packaged page carries zigame-touch.js", fs.existsSync(path.join(root, "zigame-touch.js")));
  const server = await serveFolder(root);
  const page = `${server.url}index.html?drive=manual&saves=off`;
  try {
    // -- a desktop: a mouse, no touch screen.
    {
      const chrome = await launchChrome({ chrome: chromePath, width: 800, height: 450 });
      try {
        await openPage(chrome, page);
        await chrome.page.send("Input.dispatchMouseEvent", { type: "mousePressed", x: 400, y: 225, button: "left", clickCount: 1 });
        await chrome.page.send("Input.dispatchMouseEvent", { type: "mouseReleased", x: 400, y: 225, button: "left", clickCount: 1 });
        await chrome.key("down", "ArrowRight");
        await chrome.key("up", "ArrowRight");
        await chrome.evaluate("zigame.frames(3)");
        const desktop = await chrome.evaluate("({ element: document.querySelector('.zigame-touch') !== null, connected: Boolean(zigame.touch), shown: Boolean(zigame.touch && zigame.touch.shown()), coarse: matchMedia('(pointer: coarse)').matches })");
        check("desktop: no touch controls, even after a click and a key", desktop.connected && !desktop.element && !desktop.shown, JSON.stringify(desktop));
      } finally {
        await chrome.close();
      }
    }

    // -- a phone held sideways: mobile metrics, touch emulation, real touch events.
    const chrome = await launchChrome({ chrome: chromePath, width: 844, height: 390, scale: 2 });
    try {
      await chrome.page.send("Emulation.setDeviceMetricsOverride", { width: 844, height: 390, deviceScaleFactor: 2, mobile: true });
      await chrome.page.send("Emulation.setTouchEmulationEnabled", { enabled: true, maxTouchPoints: 5 });
      await openPage(chrome, `${page}&record=1`);
      const touch = (type, points) => chrome.page.send("Input.dispatchTouchEvent", { type, touchPoints: points.map(([id, x, y]) => ({ x, y, id, radiusX: 8, radiusY: 8, force: 1 })) });
      const pad = () => chrome.evaluate("zigame.touch.pad.report()");
      const coarse = await chrome.evaluate("matchMedia('(pointer: coarse)').matches");
      const shownAtOnce = await chrome.evaluate("Boolean(zigame.touch && zigame.touch.shown())");
      const recording = await chrome.evaluate("zigame.recording().length > 0");
      check("phone: the page records from frame 0 (`?record=1`)", recording);

      const digests = [];
      await chrome.evaluate("zigame.frame(0)");
      const play = await playCentre(chrome);
      check("phone: the title screen offers Play", play !== null);
      // A tap on the game itself (not a control) is the game's pointer: Play.
      await touch("touchStart", [[1, play.x, play.y]]);
      await touch("touchEnd", []);
      const shown = await chrome.evaluate("({ shown: zigame.touch.shown(), stick: document.querySelector('.zigame-touch-stick') !== null, buttons: [...document.querySelectorAll('.zigame-touch-button')].map((e) => e.textContent) })");
      check("phone: the touch controls are there — the stick, the template's buttons and Pause", shown.shown && shown.stick && ["Jump", "Fire", "Interact", "Pause"].every((label) => shown.buttons.includes(label)),
        `${JSON.stringify(shown.buttons)}; ${shownAtOnce ? "at once" : "at the first touch"} ((pointer: coarse) ${coarse})`);
      await stepFrames(chrome, digests, 3);
      check("phone: a tap on Play reaches the game's own menu (the title is gone)", (await playCentre(chrome)) === null);
      await stepFrames(chrome, digests, 20);
      const before = await chrome.evaluate("zigame.frameCount()");

      // Hold the stick right and a little up, sweeping round over 40 frames.
      const stick = await centreOf(chrome, ".zigame-touch-base");
      const reach = (stickReach * stick.width) / 136;
      await touch("touchStart", [[2, stick.x, stick.y]]);
      for (let at = 0; at < 40; at++) {
        const angle = -0.3 - at * 0.02;
        await touch("touchMove", [[2, stick.x + Math.cos(angle) * reach * 0.9, stick.y + Math.sin(angle) * reach * 0.9]]);
        await stepFrames(chrome, digests, 1);
      }
      const held = await pad();
      const lastAngle = -0.3 - 39 * 0.02;
      const near = (value, want) => held && Math.abs(value - want) < 0.02;
      check("phone: the stick held is the virtual pad's left stick, analogue: where the finger is, 0.9 of the way out", near(held?.leftx, Math.cos(lastAngle) * 0.9) && near(held?.lefty, Math.sin(lastAngle) * 0.9), JSON.stringify(held));

      // The primary button with the stick still held.
      const jump = await centreOf(chrome, '[data-action="jump"]');
      const stickNow = [2, stick.x + reach, stick.y];
      await touch("touchMove", [stickNow]);
      await touch("touchStart", [stickNow, [3, jump.x, jump.y]]);
      const both = await pad();
      const pressedLook = await chrome.evaluate(`document.querySelector('[data-action="jump"]').classList.contains("zigame-touch-down")`);
      check("phone: the stick and Jump at once (multi-touch): one report with both", both && both.leftx > 0.9 && (both.buttons & 1) === 1 && pressedLook, JSON.stringify(both));
      await stepFrames(chrome, digests, 12);
      fs.writeFileSync(path.join(outDir, "phone.png"), await chrome.screenshot());

      // The system takes the touches: everything is let go.
      await touch("touchCancel", []);
      const after = await chrome.evaluate(`({ report: zigame.touch.pad.report(), held: zigame.touch.pad.held.size, down: document.querySelectorAll(".zigame-touch-down").length })`);
      check("phone: touchcancel lets go of the stick and the button", after.report === null && after.held === 0 && after.down === 0, JSON.stringify(after));
      await stepFrames(chrome, digests, 10);

      // A swipe on the game and a pinch on the stick: the page neither scrolls nor zooms.
      await touch("touchStart", [[4, 420, 300]]);
      for (let at = 1; at <= 8; at++) await touch("touchMove", [[4, 420, 300 - at * 30]]);
      await touch("touchEnd", []);
      await touch("touchStart", [[5, stick.x - 10, stick.y], [6, stick.x + 10, stick.y]]);
      for (let at = 1; at <= 8; at++) await touch("touchMove", [[5, stick.x - 10 - at * 12, stick.y], [6, stick.x + 10 + at * 12, stick.y]]);
      await touch("touchEnd", []);
      await stepFrames(chrome, digests, 5);
      const still = await chrome.evaluate("({ x: scrollX, y: scrollY, top: document.scrollingElement.scrollTop, scale: visualViewport.scale, offset: visualViewport.offsetTop, selected: String(getSelection()) })");
      check("phone: a swipe on the game and a pinch on the stick neither scroll nor zoom the page", still.x === 0 && still.y === 0 && still.top === 0 && still.scale === 1 && still.offset === 0 && still.selected === "", JSON.stringify(still));

      // The recording replays natively to the page's digest on every frame.
      const text = await chrome.evaluate("zigame.recording()");
      fs.writeFileSync(path.join(project, "touch.replay"), text);
      const rows = text.split("\n").filter(Boolean).slice(1).map((line) => JSON.parse(line));
      const axisRows = rows.filter((row) => row.kind === "gamepad_axis" && row.name === "leftx").length;
      const southRows = rows.filter((row) => row.name === "south").length;
      // The tap on Play and the swipe: the game's pointer (MouseX/MouseY, Mouse1, mousedx…).
      const pointerRows = rows.filter((row) => /^mouse/i.test(String(row.name))).length;
      const last = await chrome.evaluate("zigame.frameCount()");
      const native = nativeDigests({ zigame, project, replayPath: "touch.replay" });
      let diverged = null;
      for (let frame = 0; frame <= last; frame++) {
        if (digests[frame] !== native.digests[frame]) {
          diverged = frame;
          break;
        }
      }
      check(`phone: the touch-played recording (${rows.length} rows: ${axisRows} left-stick x, ${southRows} south, ${pointerRows} pointer) replays natively to the page's digest on all ${last + 1} frames`,
        diverged === null && axisRows > 10 && southRows > 0 && pointerRows > 0, diverged === null ? `final ${digests[last]}` : `frame ${diverged}: page ${digests[diverged]}, native ${native.digests[diverged]}`);

      // The stick moved the game: an untouched run past the same Play tap is elsewhere at the same frame.
      await openPage(chrome, page);
      await chrome.evaluate("zigame.frame(0)");
      const again = await playCentre(chrome);
      await touch("touchStart", [[1, again.x, again.y]]);
      await touch("touchEnd", []);
      const idle = [];
      await stepFrames(chrome, idle, last);
      check("phone: holding the stick moved the game (the digest differs from an untouched run's at the same frames)", idle[before] === digests[before] && idle[last] !== digests[last],
        `frame ${before}: ${idle[before] === digests[before] ? "same before the stick" : "differs before the stick"}; frame ${last}: touched ${digests[last]}, untouched ${idle[last]}`);

      // Held upright: the controls keep to the corners.
      await chrome.page.send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
      await new Promise((resolve) => setTimeout(resolve, 500));
      await chrome.evaluate("zigame.frames(3)");
      fs.writeFileSync(path.join(outDir, "portrait.png"), await chrome.screenshot());
      const errors = await chrome.evaluate("zigame.bridge.errors.length");
      check("phone: no WebGPU error while the page drew every frame", errors === 0);
    } finally {
      await chrome.close();
    }
  } finally {
    await server.close();
  }
  await ownLayout({ zigame, wasm, chromePath, project });
}

/** The template's input map as project.json writes it, plus five more actions. */
const showcaseInput = {
  Horizontal: { kind: "axis", keys: ["D", "Right"], negative_keys: ["A", "Left"], buttons: ["dpright"], negative_buttons: ["dpleft"], axes: ["leftx"] },
  Vertical: { kind: "axis", keys: ["W", "Up"], negative_keys: ["S", "Down"], buttons: ["dpup"], negative_buttons: ["dpdown"], axes: ["-lefty"] },
  LookX: { kind: "axis", axes: ["rightx", "mousedx"], dead_zone: 0.2 },
  LookY: { kind: "axis", axes: ["-righty", "-mousedy"], dead_zone: 0.2 },
  left: { keys: ["A", "Left"], buttons: ["dpleft"] },
  right: { keys: ["D", "Right"], buttons: ["dpright"] },
  up: { keys: ["W", "Up"], buttons: ["dpup"] },
  down: { keys: ["S", "Down"], buttons: ["dpdown"] },
  jump: { keys: ["Space"], buttons: ["south"] },
  fire: { keys: ["Left Ctrl"], mouse: ["Mouse1"], buttons: ["west"], axes: ["righttrigger"], dead_zone: 0.3 },
  interact: { keys: ["E"], buttons: ["north"] },
  pause: { keys: ["Escape"], buttons: ["start"] },
  throw_bomb: { keys: ["Q"], buttons: ["east"] },
  dash: { keys: ["Left Shift"] },
  block: { buttons: ["leftshoulder"] },
  special: { axes: ["lefttrigger"] },
  map: { keys: ["M"] },
};

/**
 * The game's own `web.touch` block and theme reach the page: a d-pad, six buttons (a key, a
 * trigger, a label of its own), two on top, in the game's accent colour — upright and sideways.
 */
async function ownLayout({ zigame, wasm, chromePath, project: template }) {
  const project = path.join(outDir, "own");
  const site = path.join(outDir, "own-site");
  fs.rmSync(project, { recursive: true, force: true });
  fs.rmSync(site, { recursive: true, force: true });
  fs.cpSync(template, project, { recursive: true });
  const manifestPath = path.join(project, "project.json");
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  manifest.input = showcaseInput;
  manifest.theme = { ...(manifest.theme ?? {}), accent: "#e0663aff" };
  manifest.web = { touch: { stick: "dpad", buttons: ["jump", "fire", { action: "throw_bomb", label: "Throw bomb" }, "dash", "block", "special"], top: ["pause", "map"] } };
  fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
  run(zigame, ["build", project, "--web", "--wasm", wasm, "--out", site]);
  const server = await serveFolder(path.join(site, `${manifest.name}-web`));
  const chrome = await launchChrome({ chrome: chromePath, width: 390, height: 844, scale: 2 });
  try {
    await chrome.page.send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
    await chrome.page.send("Emulation.setTouchEmulationEnabled", { enabled: true, maxTouchPoints: 5 });
    await openPage(chrome, `${server.url}index.html?drive=manual&saves=off`);
    await chrome.evaluate("zigame.touch.show(), zigame.frames(2)");
    const seen = await chrome.evaluate(`({ layout: zigame.touch.pad.layout,
      buttons: [...document.querySelectorAll(".zigame-touch-button")].map((e) => { const r = e.getBoundingClientRect(); return { label: e.textContent, x: r.left, y: r.top, w: r.width, h: r.height, fill: getComputedStyle(e).backgroundColor }; }),
      stick: (() => { const r = document.querySelector(".zigame-touch-base").getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; })() })`);
    const labels = seen.buttons.map((button) => button.label);
    const sends = seen.layout.buttons.map((button) => button.pad ?? button.trigger ?? `key ${button.key}`);
    check("own layout: the game's web.touch reaches the page — a d-pad, six buttons by key, trigger and pad, its own label, two on top",
      seen.layout.stick?.kind === "dpad" && JSON.stringify(labels) === JSON.stringify(["Jump", "Fire", "Throw bomb", "Dash", "Block", "Special", "Pause", "Map"]) && typeof seen.layout.buttons[3].key === "number" && seen.layout.buttons[5].trigger === "left",
      `${JSON.stringify(labels)}; sends ${JSON.stringify(sends)}`);
    const overlap = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
    const crowded = [];
    for (let a = 0; a < seen.buttons.length; a++) {
      if (overlap(seen.buttons[a], seen.stick)) crowded.push(`${seen.buttons[a].label} on the stick`);
      for (let b = a + 1; b < seen.buttons.length; b++) if (overlap(seen.buttons[a], seen.buttons[b])) crowded.push(`${seen.buttons[a].label} on ${seen.buttons[b].label}`);
      const button = seen.buttons[a];
      if (button.x < 0 || button.y < 0 || button.x + button.w > 390 || button.y + button.h > 844) crowded.push(`${button.label} off the screen`);
    }
    check("own layout: upright (390 x 844), every control on the screen and none on another", crowded.length === 0, crowded.join(", ") || `smallest button ${Math.min(...seen.buttons.map((button) => button.w)).toFixed(0)} px`);
    const primary = seen.buttons[0].fill;
    check("own layout: the primary button wears the game's accent (#e0663a)", /^rgba?\(224, 102, 58/.test(primary), primary);
    fs.writeFileSync(path.join(outDir, "own-portrait.png"), await chrome.screenshot());
    await chrome.page.send("Emulation.setDeviceMetricsOverride", { width: 844, height: 390, deviceScaleFactor: 2, mobile: true });
    await new Promise((resolve) => setTimeout(resolve, 500));
    await chrome.evaluate("zigame.frames(3)");
    fs.writeFileSync(path.join(outDir, "own-landscape.png"), await chrome.screenshot());
  } finally {
    await chrome.close();
    await server.close();
  }
}

await logic();
const zigame = option("--zigame");
const wasm = option("--wasm");
const chromePath = option("--chrome");
if (zigame && wasm) {
  try {
    await browser({ zigame: path.resolve(zigame), wasm: path.resolve(wasm), chromePath });
  } catch (error) {
    check("browser: the phone run finished", false, error.stack || error.message);
  }
} else {
  console.log("(browser phase skipped: pass --zigame, --wasm and --chrome)");
}
const failed = results.filter((result) => !result.ok);
console.log(`\ntouch check: ${results.length - failed.length}/${results.length} passed${zigame && wasm ? `; captures in ${path.relative(repoRoot, outDir) || outDir}` : ""}`);
process.exit(failed.length === 0 ? 0 : 1);
