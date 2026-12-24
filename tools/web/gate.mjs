// The browser gate, one command (docs/WEB.md):
//
//   node tools/web/gate.mjs [--zigame zig-out/bin/zigame] [--wasm <module>] [--chrome <path>]
//                           [--out <dir>] [--site <built web folder>]
//
// 1. build    a fresh, unmodified top-down template (`zigame new`; 3D physics, Jolt) becomes a
//             page: `zigame build --web` writes <out>/site/Top Down-web/ and the zip itch.io takes
//             (checked: index.html at the zip's root, every page file there)
// 2. live     headless Chrome with WebGPU, device pixel ratio 2, plays it from a local static
//             server: the module started, the game keeps real time and draws frames, no WebGPU
//             error, no WASI call left unanswered, the canvas is its CSS box times the ratio and not
//             blank (pixel statistics of a screenshot), a real key press (DevTools Input) reaches
//             the module, a resize reaches the surface, focus loss releases the key
// 3. digest   the same page driven frame by frame (`?drive=manual&saves=off`): 120 steps with no
//             input and 120 with real keys (Enter at step 10, ArrowRight held 30 to 90) give different digests, and the
//             keyed run repeats to the same digest after a reload
// 4. native   with the engine's module: the title screen is painted over the world where the
//             engine's layout puts it, and the recording tools/web/fixtures/top_down_2d.replay,
//             played through the packaged page (keys as real keyboard events), gives the digest of
//             EVERY frame `zigame run --replay --digest` gives natively for the same project
// 5. saves    what the module writes under /saves is kept in localStorage: with the engine, the
//             pause screen's Save, then a reload, and the title offers Continue (it did not
//             before); with the stand-in, its visit counter read back by the next visit
// 6. sound    with the engine's module (tools/web/audio_check.mjs): a looping tone packaged the
//             same way waits for a key (the autoplay rule), then plays through the AudioWorklet
//             at its loudness with the lead held; the same digest with and without sound; a
//             streamed Music track still sounding after 4 s; and this top-down page plays silence
//
// The module is --wasm, else zig-out/web/zigame.wasm (the engine's, `zig build web`), else the
// stand-in (src/web/stub_game.zig, built here) — the report says which. Captures land in --out
// (default .zig-cache/web-gate/): live.png, key.png, resized.png, manual.png, result.json.
//
// `runGate({ launch })` is the same gate against another browser: `launch(view)` resolves with a
// driver that has chrome.mjs's members (tools/web/firefox_check.mjs passes bidi.mjs's Firefox).
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { repoRoot } from "./zig.mjs";
import { buildStub } from "./stub.mjs";
import { serveFolder, launchChrome } from "./chrome.mjs";
import { decodePng } from "./png.mjs";
import { nativeDigests, parseReplay, rowFeeder } from "./replay.mjs";
import { soundChecks } from "./audio_check.mjs";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : fallback;
};
// A browser other than Chrome gets its own default captures folder (`runGate({ out })`).
let outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-gate")));
const exe = process.platform === "win32" ? "zigame.exe" : "zigame";
const zigame = path.resolve(option("--zigame", path.join(repoRoot, "zig-out", "bin", exe)));
const view = { width: 640, height: 400, scale: 2 };

const checks = [];
function check(name, ok, detail = "") {
  checks.push({ name, ok: Boolean(ok), detail: String(detail) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
  return Boolean(ok);
}

function run(file, argv, options = {}) {
  return execFileSync(file, argv, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 << 20, ...options });
}

// ---- 1. build ------------------------------------------------------------------------------------
function chooseModule() {
  const given = option("--wasm");
  if (given) return { path: path.resolve(given), kind: "given" };
  const engine = path.join(repoRoot, "zig-out", "web", "zigame.wasm");
  if (fs.existsSync(engine)) return { path: engine, kind: "engine" };
  return { path: buildStub(path.join(outDir, "stub.wasm")), kind: "stub" };
}

/** The names in a zip's central directory. */
function zipNames(bytes) {
  const end = bytes.length - 22;
  if (bytes.readUInt32LE(end) !== 0x06054b50) throw new Error("not a zip (no end record where one should be)");
  const count = bytes.readUInt16LE(end + 10);
  let at = bytes.readUInt32LE(end + 16);
  const names = [];
  for (let index = 0; index < count; index++) {
    const nameLength = bytes.readUInt16LE(at + 28);
    const extraLength = bytes.readUInt16LE(at + 30);
    const commentLength = bytes.readUInt16LE(at + 32);
    names.push(bytes.toString("utf8", at + 46, at + 46 + nameLength));
    at += 46 + nameLength + extraLength + commentLength;
  }
  return names;
}

function buildSite(module) {
  if (!fs.existsSync(zigame)) throw new Error(`no ${zigame}: build zigame first, or pass --zigame`);
  const project = path.join(outDir, "top_down");
  const site = path.join(outDir, "site");
  fs.rmSync(project, { recursive: true, force: true });
  fs.rmSync(site, { recursive: true, force: true });
  // The template as `zigame new` makes it: 3D physics (Jolt is in the web build).
  run(zigame, ["new", project, "--template", "top_down_2d", "--name", "Top Down"]);
  let output;
  try {
    output = run(zigame, ["build", project, "--web", "--wasm", module.path, "--out", site]);
  } catch (error) {
    check("build: zigame build --web", false, `${error.stdout ?? ""}${error.stderr ?? error.message}`.trim().slice(0, 800));
    return null;
  }
  const root = path.join(site, "Top Down-web");
  const expected = ["THIRD_PARTY_NOTICES.md", "fonts/Geist-Bold.ttf", "fonts/Geist-Regular.ttf", "fonts/GeistMono-Regular.ttf", "game.tar", "index.html", "wgpu-layout.js", "zigame-LICENSE.txt", "zigame-audio.js", "zigame-net.js", "zigame-touch.js", "zigame-typing.js", "zigame-ui.js", "zigame-webgpu.js", "zigame.js", "zigame.wasm"];
  const present = expected.filter((file) => fs.existsSync(path.join(root, file)));
  check("build: zigame build --web writes the page, its faces, the module and game.tar", present.length === expected.length, `${present.length}/${expected.length} files in ${path.relative(repoRoot, root)}`);
  const zip = path.join(site, "Top Down-web.zip");
  const names = fs.existsSync(zip) ? zipNames(fs.readFileSync(zip)) : [];
  check("build: the zip for itch.io holds the same files with index.html at its root", JSON.stringify(names) === JSON.stringify(expected), names.join(", "));
  fs.writeFileSync(path.join(outDir, "build.txt"), output);
  return { project, root };
}

// ---- pixels -------------------------------------------------------------------------------------
/** Luma statistics of a PNG's pixels. */
function pixelStats(png) {
  const image = decodePng(png);
  const count = image.width * image.height;
  let sum = 0;
  let squares = 0;
  const colours = new Set();
  let blue = 0;
  for (let pixel = 0; pixel < count; pixel++) {
    const [red, green, bluePart] = image.pixels.subarray(pixel * 4, pixel * 4 + 3);
    const luma = 0.2126 * red + 0.7152 * green + 0.0722 * bluePart;
    sum += luma;
    squares += luma * luma;
    if (colours.size < 4096) colours.add((red << 16) | (green << 8) | bluePart);
    blue += bluePart;
  }
  const mean = sum / count;
  const middle = Array.from(image.pixels.subarray(((image.height >> 1) * image.width + (image.width >> 1)) * 4, ((image.height >> 1) * image.width + (image.width >> 1)) * 4 + 3));
  return { width: image.width, height: image.height, mean, stddev: Math.sqrt(Math.max(0, squares / count - mean * mean)), colours: colours.size, blueMean: blue / count, middle };
}

const describeStats = (stats) => `${stats.width}x${stats.height}, mean luma ${stats.mean.toFixed(1)}, stddev ${stats.stddev.toFixed(1)}, ${stats.colours} colours, centre [${stats.middle}]`;

// ---- 2. live ------------------------------------------------------------------------------------
async function live(chrome, url, module) {
  await chrome.navigate(`${url}index.html`);
  const state = await chrome.until("globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state", "the game to start (or say why not)", 60000);
  const error = await chrome.evaluate("globalThis.zigame.error");
  if (!check("live: the module started (zigame_web_start answered 0)", state === "running", error ?? state)) return;
  const mark = await chrome.evaluate("({ at: performance.now(), frames: zigame.stats.frames, steps: zigame.frameCount() })");
  await new Promise((resolve) => setTimeout(resolve, 2000));
  const first = await chrome.evaluate(`(() => { const z = globalThis.zigame; const c = document.getElementById('zigame');
    return { at: performance.now(), frames: z.stats.frames, steps: z.frameCount(), errors: z.bridge.errors.slice(0, 3), missingWasi: z.wasi.missing, missingWgpu: z.bridge.missing,
      canvas: [c.width, c.height], css: [c.clientWidth, c.clientHeight], ratio: devicePixelRatio, title: document.title }; })()`);
  // What this browser gives (a report line, not a check): its adapter and preferred canvas format.
  first.gpu = await chrome.evaluate(`(async () => { const adapter = await navigator.gpu.requestAdapter(); const info = adapter?.info ?? {};
    return { format: navigator.gpu.getPreferredCanvasFormat(), vendor: info.vendor, architecture: info.architecture, fallback: Boolean(info.isFallbackAdapter) }; })()`);
  console.log(`     gpu: ${[first.gpu.vendor, first.gpu.architecture].filter(Boolean).join(" ") || "adapter info hidden"}${first.gpu.fallback ? " (the fallback adapter)" : ""}, canvas format ${first.gpu.format}`);
  const seconds = (first.at - mark.at) / 1000;
  const stepRate = (first.steps - mark.steps) / seconds;
  const frameRate = (first.frames - mark.frames) / seconds;
  // The simulation keeps real time (fixed 1/60 s steps, several per slow frame): at least 80 % of 60
  // steps a second; the frame rate is what this machine's headless Chrome draws, reported.
  check("live: the game keeps real time (>= 48 of 60 steps a second) and draws frames (>= 10 a second)", stepRate >= 48 && frameRate >= 10,
    `${stepRate.toFixed(1)} steps/s, ${frameRate.toFixed(1)} frames/s over ${seconds.toFixed(2)} s at ${first.canvas.join("x")}`);
  check("live: no uncaptured WebGPU error, no WGSL error", first.errors.length === 0, first.errors.join(" | "));
  check("live: every WASI and wgpu import the module named is implemented", first.missingWasi.length === 0 && first.missingWgpu.length === 0, [...first.missingWasi, ...first.missingWgpu].join(", "));
  check("live: the canvas is its CSS box times devicePixelRatio", first.canvas[0] === first.css[0] * first.ratio && first.canvas[1] === first.css[1] * first.ratio, `${first.canvas.join("x")} for ${first.css.join("x")} at ${first.ratio}`);
  check("live: the page takes its title from the game's launch file", first.title === "Top Down", first.title);

  const shot = await chrome.screenshot();
  fs.writeFileSync(path.join(outDir, "live.png"), shot);
  const stats = pixelStats(shot);
  check("live: the canvas is not blank (neither black nor white)", stats.mean > 8 && stats.mean < 247, describeStats(stats));
  if (module.kind !== "stub") check("live: the scene draws more than one colour", stats.stddev >= 8 && stats.colours >= 16, describeStats(stats));

  // Real key presses, as the keyboard sends them: the browser's event -> the page -> the module.
  // Enter first — a game may open on a screen that takes the keys (the top-down title's Play).
  const before = await chrome.evaluate("globalThis.zigame.digest()");
  await chrome.key("down", "Enter");
  await new Promise((resolve) => setTimeout(resolve, 100));
  await chrome.key("up", "Enter");
  await new Promise((resolve) => setTimeout(resolve, 300));
  await chrome.key("down", "ArrowRight");
  await new Promise((resolve) => setTimeout(resolve, 400));
  const held = await chrome.evaluate("[...globalThis.zigame.input.held]");
  const keyShot = await chrome.screenshot();
  fs.writeFileSync(path.join(outDir, "key.png"), keyShot);
  // Focus loss while the key is still down: the page releases it.
  await chrome.evaluate("window.dispatchEvent(new Event('blur'))");
  const afterBlur = await chrome.evaluate("[...globalThis.zigame.input.held]");
  await chrome.key("up", "ArrowRight");
  const after = await chrome.evaluate("globalThis.zigame.digest()");
  check(`live: a real key press reaches the page's input (${chrome.keyVia})`, held.includes("ArrowRight"), `held: ${held.join(", ") || "nothing"}`);
  check("live: losing focus releases the held key", afterBlur.length === 0, `held after blur: ${afterBlur.join(", ") || "nothing"}`);
  check("live: the digest moved while it played", before !== after, `${before} -> ${after}`);
  if (module.kind === "stub") {
    const keyStats = pixelStats(keyShot);
    check("live: the module saw the key (the stand-in draws blue while a key is held)", keyStats.blueMean > 180 && keyStats.middle[2] > 200, describeStats(keyStats));
  }

  // A resize reaches the surface: the canvas follows its box, frames go on, no error.
  await chrome.resize(500, 300, view.scale);
  await new Promise((resolve) => setTimeout(resolve, 600));
  const resized = await chrome.evaluate(`(() => { const z = globalThis.zigame; const c = document.getElementById('zigame');
    return { canvas: [c.width, c.height], frames: z.stats.frames, errors: z.bridge.errors.length, state: z.state }; })()`);
  fs.writeFileSync(path.join(outDir, "resized.png"), await chrome.screenshot());
  check("live: after a resize the canvas is the new box times the ratio, still running, no error", resized.canvas[0] === 500 * view.scale && resized.canvas[1] === 300 * view.scale && resized.errors === 0 && resized.state === "running", `${resized.canvas.join("x")}, ${resized.frames} frames, state ${resized.state}`);
  await chrome.resize(view.width, view.height, view.scale);
  return first;
}

// ---- 3. digest ----------------------------------------------------------------------------------
async function manualRun(chrome, url, script) {
  // No saves carried from one run to the next: each starts from the same state.
  await chrome.navigate(`${url}index.html?drive=manual&saves=off`);
  const state = await chrome.until("globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state", "the game to start", 60000);
  if (state !== "ready") throw new Error(`the page did not wait for manual frames: ${state} ${await chrome.evaluate("globalThis.zigame.error")}`);
  let at = 0;
  for (const [frame, action] of script) {
    if (frame > at) await chrome.evaluate(`globalThis.zigame.frames(${frame - at})`);
    at = frame;
    if (action) await chrome.key(action.type, action.code, action.code);
  }
  return chrome.evaluate("({ digest: globalThis.zigame.digest(), frames: Number(globalThis.zigame.exports.zigame_web_frame_count()), errors: globalThis.zigame.bridge.errors.length })");
}

/** The stand-in's colour for frame `frame` with no key held (src/web/stub_game.zig `colour`). */
function stubColour(frame) {
  const phase = ((frame % 240) / 240) * Math.PI * 2;
  const channel = (value) => Math.round(Math.min(1, Math.max(0, value)) * 255);
  return [channel(0.5 + 0.3 * Math.sin(phase)), channel(0.45 + 0.3 * Math.sin(phase + 2.1)), channel(0.4 + 0.2 * Math.sin(phase + 4.2))];
}

async function digests(chrome, url, module) {
  const quiet = await manualRun(chrome, url, [[120, null]]);
  // Enter taps the title's Play; ArrowRight is then held from step 30 to 90.
  const keyed = [[10, { type: "down", code: "Enter" }], [12, { type: "up", code: "Enter" }], [30, { type: "down", code: "ArrowRight" }], [90, { type: "up", code: "ArrowRight" }], [120, null]];
  const pressed = await manualRun(chrome, url, keyed);
  const again = await manualRun(chrome, url, keyed);
  const shot = await chrome.screenshot();
  fs.writeFileSync(path.join(outDir, "manual.png"), shot);
  if (module.kind === "stub") {
    // The picture and the frame count agree: step 120's colour, to the rounding of an 8-bit clear.
    const centre = pixelStats(shot).middle;
    const want = stubColour(120);
    check("digest: the canvas shows step 120's frame (the stand-in's colour for it)", centre.every((value, index) => Math.abs(value - want[index]) <= 2), `centre [${centre}], want [${want}]`);
  }
  check("digest: 120 steps driven frame by frame, each run", quiet.frames === 120 && pressed.frames === 120 && again.frames === 120, `${quiet.frames}, ${pressed.frames}, ${again.frames}`);
  check("digest: real keys (Enter at step 10, ArrowRight held 30 to 90) change the digest", quiet.digest !== pressed.digest, `no input ${quiet.digest}, keys ${pressed.digest}`);
  check("digest: the same input after a reload gives the same digest", pressed.digest === again.digest, `${pressed.digest} / ${again.digest}`);
  check("digest: no WebGPU error while driving", quiet.errors + pressed.errors + again.errors === 0);
  return { quiet, pressed };
}

// ---- 4. native ----------------------------------------------------------------------------------
/** This frame's `zigame_web_ui()` document. */
const frameUi = "JSON.parse(new TextDecoder().decode(new Uint8Array(zigame.abi.memory.buffer, zigame.abi.zigame_web_ui() >>> 0, zigame.abi.zigame_web_ui_len())))";

async function nativeRun(chrome, url, project) {
  const fixture = path.join(repoRoot, "tools", "web", "fixtures", "top_down_2d.replay");
  fs.copyFileSync(fixture, path.join(project, "web.replay"));
  const replay = parseReplay(fs.readFileSync(fixture, "utf8"));
  const native = nativeDigests({ zigame, project, replayPath: "web.replay" });
  check("native: `zigame run --replay --digest` of the recording on the same project", native.digests.length > replay.last, `${native.digests.length} frames, final ${native.final}`);

  await chrome.navigate(`${url}index.html?drive=manual&saves=off`);
  const state = await chrome.until("globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state", "the game to start", 60000);
  if (state !== "ready") throw new Error(`the page did not start for the replay: ${await chrome.evaluate("globalThis.zigame.error")}`);

  // Frame 0: the title screen, painted by the page from the engine's own layout.
  await chrome.evaluate("zigame.frame(0)");
  const title = await chrome.evaluate(`(() => { const ui = ${frameUi}; const play = ui.widgets.find((w) => w.kind === "button" && w.text === "Play");
    if (!play) return { widgets: ui.widgets.length };
    const layer = document.querySelector(".zigame-ui"); const [x, y, w, h] = play.rect.map(Math.round);
    const data = layer.getContext("2d").getImageData(x, y, Math.max(1, w), Math.max(1, h)).data;
    let painted = 0; for (let at = 3; at < data.length; at += 4) if (data[at] > 0) painted++;
    return { rect: play.rect, painted: painted / (data.length / 4), widgets: ui.widgets.length, labels: ui.labels.length }; })()`);
  fs.writeFileSync(path.join(outDir, "title.png"), await chrome.screenshot());
  check("native: the title screen is painted over the world where the engine's layout puts it (the Play button's rectangle)", title.painted > 0.9,
    title.rect ? `Play at [${title.rect.map((value) => value.toFixed(0))}], ${(title.painted * 100).toFixed(1)}% of it painted; ${title.widgets} widgets, ${title.labels} labels` : `no Play button among ${title.widgets} widgets`);

  const codes = new Map();
  const codeFor = async (name) => {
    if (!codes.has(name)) {
      codes.set(name, await chrome.evaluate(`(() => { const read = (p) => { const b = new Uint8Array(zigame.abi.memory.buffer, p); let e = 0; while (b[e] !== 0) e++; return new TextDecoder().decode(b.subarray(0, e)); };
        for (let i = 0; i < zigame.abi.zigame_web_key_count(); i++) if (read(zigame.abi.zigame_web_key_name(i)).toLowerCase() === ${JSON.stringify(String(name).toLowerCase())}) return read(zigame.abi.zigame_web_key_code(i));
        return null; })()`));
    }
    const code = codes.get(name);
    if (!code) throw new Error(`no browser key is called "${name}"`);
    return code;
  };
  const feeder = rowFeeder(replay, {
    key: async (name, down) => chrome.key(down ? "down" : "up", await codeFor(name)),
    pointer: (x, y, buttons) => chrome.evaluate(`zigame.abi.zigame_web_pointer(${x}, ${y}, ${buttons})`),
    text: (typed) => chrome.evaluate(`zigame.type(${JSON.stringify(typed)})`),
    resize: () => {},
  });
  const digests = [];
  let badSteps = null;
  const started = Date.now();
  for (let frame = 0; frame <= replay.last; frame++) {
    digests[frame] = await chrome.evaluate("zigame.digest()");
    await feeder.apply(frame);
    const pad = feeder.padReport();
    const steps = await chrome.evaluate(`(${pad ? `zigame.gamepad(0, ${JSON.stringify(pad)}), ` : ""}zigame.frame(1000 / 60))`);
    if (steps !== 1 && badSteps === null) badSteps = `frame ${frame} ran ${steps} steps`;
  }
  const final = await chrome.evaluate("zigame.digest()");
  const seconds = (Date.now() - started) / 1000;
  fs.writeFileSync(path.join(outDir, "replayed.png"), await chrome.screenshot());
  let diverged = null;
  for (let frame = 0; frame <= replay.last; frame++) {
    if (digests[frame] !== native.digests[frame]) {
      diverged = frame;
      break;
    }
  }
  check("native: every recorded frame is one 1/60 s step", badSteps === null, badSteps ?? "");
  check(`native: the packaged page's digest equals the native one on every frame (${replay.last + 1} frames of the recording, keys typed as real keyboard events)`,
    diverged === null && final === native.final,
    diverged === null ? `${new Set(digests).size} distinct states; final ${final}; ${seconds.toFixed(1)} s in ${chrome.version}` : `frame ${diverged}: page ${digests[diverged]}, native ${native.digests[diverged]}`);
  const hud = await chrome.evaluate(`(() => { const ui = ${frameUi}; return [...ui.labels.map((l) => l.text), ...ui.widgets.map((w) => w.text)].filter(Boolean); })()`);
  check("native: after Play the HUD is up with its bound text resolved (a \"Pickups: n / 3\" line, no title)", !hud.includes("Play") && hud.some((text) => /^Pickups: \d+ \/ 3$/.test(text)), hud.slice(0, 4).map((text) => JSON.stringify(text)).join(", "));
  check("native: no WebGPU error while the page drew every frame", (await chrome.evaluate("zigame.bridge.errors.length")) === 0);
}

// ---- 5. saves -----------------------------------------------------------------------------------
/** The page, manual drive, saves kept in this browser's localStorage (the default). */
async function openKeeping(chrome, url) {
  await chrome.navigate(`${url}index.html?drive=manual`);
  const state = await chrome.until("globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state", "the game to start", 60000);
  if (state !== "ready") throw new Error(`the page did not start: ${await chrome.evaluate("globalThis.zigame.error")}`);
}

const savedKeys = "Object.keys(localStorage).filter((key) => key.startsWith('zigame-saves:'))";

async function savesRun(chrome, url, module) {
  // A clean slate: nothing saved in this origin yet.
  await openKeeping(chrome, url);
  await chrome.evaluate("localStorage.clear()");
  if (module.kind === "stub") {
    // The stand-in counts its visits in /saves/stub-game/visits.txt: a reload reads the last one.
    await openKeeping(chrome, url);
    await openKeeping(chrome, url);
    const lines = chrome.console.map((line) => line.text).filter((text) => /stub playing/.test(text)).slice(-2);
    const kept = await chrome.evaluate(savedKeys);
    check("saves: a save the module wrote under /saves is in localStorage, and the next visit reads it", /visit 1/.test(lines[0] ?? "") && /visit 2/.test(lines[1] ?? "") && kept.includes("zigame-saves:stub-game/visits.txt"),
      `${lines.map((text) => text.replace(/^.*stub playing /, "")).join(" | ")}; kept ${kept.join(", ")}`);
    return;
  }
  const ui = async () => chrome.evaluate(`(() => { const ui = ${frameUi}; return [...ui.widgets.map((w) => w.text)].filter(Boolean); })()`);
  const tap = async (code, frames = 6) => {
    await chrome.key("down", code);
    await chrome.evaluate("zigame.frames(2)");
    await chrome.key("up", code);
    await chrome.evaluate(`zigame.frames(${frames})`);
  };
  await openKeeping(chrome, url);
  await chrome.evaluate("zigame.frame(0)");
  const fresh = await ui();
  // Play, then the pause screen (Escape), then its second button, Save.
  await tap("Enter", 20);
  await tap("Escape", 10);
  const paused = await ui();
  await tap("ArrowDown");
  await tap("Enter", 10);
  const afterSave = await ui();
  const kept = await chrome.evaluate(savedKeys);
  check("saves: the pause screen's Save writes a save the page keeps in localStorage", kept.length > 0 && afterSave.includes("Saved"),
    `paused: ${paused.join(", ")}; after Save: ${afterSave.join(", ")}; kept ${kept.join(", ") || "nothing"}`);
  // A new visit: the title offers what the last one saved.
  await openKeeping(chrome, url);
  await chrome.evaluate("zigame.frame(0)");
  const again = await ui();
  fs.writeFileSync(path.join(outDir, "continue.png"), await chrome.screenshot());
  check("saves: after a reload the title offers Continue, read back from localStorage (it did not before the save)", !fresh.includes("Continue") && again.includes("Continue"),
    `first visit: ${fresh.join(", ")}; next visit: ${again.join(", ")}`);
}

// ---- main ---------------------------------------------------------------------------------------
/**
 * The whole gate against one browser: `launch(view)` resolves with a driver that has
 * chrome.mjs's members (`navigate`, `until`, `evaluate`, `screenshot`, `key`, `resize`,
 * `console`, `version`, `keyVia`, `close`); headless Chrome by default. `name` heads the summary
 * line; `out` is the captures' folder when --out is not given. Exits the process with 0 when
 * every check passed.
 */
export async function runGate({ name = "web gate", out = null, launch = (size) => launchChrome({ chrome: option("--chrome"), ...size }) } = {}) {
  if (out && !option("--out")) outDir = path.resolve(out);
  fs.mkdirSync(outDir, { recursive: true });
  const module = chooseModule();
  console.log(`     module: ${module.kind === "stub" ? "the stand-in (src/web/stub_game.zig) — the engine's own module is not built" : module.path} (${module.kind})`);
  // `--site <dir>`: gate a web folder that is already built (a release's, or a patched copy).
  const given = option("--site");
  const site = given ? { root: path.resolve(given) } : buildSite(module);
  if (!site) return finish(module, name);
  const server = await serveFolder(site.root);
  const chrome = await launch(view);
  console.log(`     browser: ${chrome.version}`);
  const result = { module: module.kind, browser: chrome.version };
  try {
    result.live = await live(chrome, server.url, module);
    result.digest = await digests(chrome, server.url, module);
    // The engine's module paints the screens (zigame_web_ui): the full claim, against native.
    if (module.kind !== "stub" && site.project) await nativeRun(chrome, server.url, site.project);
    await savesRun(chrome, server.url, module);
    // The stand-in has no sound; the engine's module plays it (tools/web/audio_check.mjs).
    if (module.kind !== "stub") result.sound = await soundChecks({ chrome, check, zigame, module: module.path, outDir, silentUrl: server.url });
  } catch (error) {
    check("the gate ran to the end", false, error.stack || error.message);
  } finally {
    result.console = chrome.console.slice(0, 200);
    await chrome.close();
    await server.close();
  }
  fs.writeFileSync(path.join(outDir, "result.json"), JSON.stringify({ ...result, checks }, null, 2));
  return finish(module, name);
}

function finish(module, name) {
  const failed = checks.filter((item) => !item.ok);
  console.log(`\n${name} (${module.kind} module): ${checks.length - failed.length}/${checks.length} passed; captures in ${path.relative(repoRoot, outDir) || outDir}`);
  process.exit(failed.length === 0 ? 0 : 1);
}

// Run as a command (not when another tool imports runGate).
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runGate().catch((error) => {
    console.error(`web gate: ${error.stack || error.message}`);
    process.exit(1);
  });
}
