// The game as itch.io serves it, one command (docs/WEB.md -> "On itch.io"):
//
//   node tools/web/embed_check.mjs [--zigame zig-out/bin/zigame] [--wasm <module>] [--zip <built -web.zip>]
//                                  [--chrome <path>] [--out <dir>] [--only run,focus,keys,saves,allow,profiles]
//                                  [--page web]   (the page's files from a folder over the zip's)
//
// An itch.io HTML5 game is the uploaded ZIP, unpacked on itch's CDN (html-classic.itch.zone) and
// embedded by the game page on itch.io in an iframe of the developer's size, behind a "Run game"
// button — a cross-site iframe: its own process, keys only once it has the focus, features gated
// by the iframe's `allow=`, storage partitioned by the top-level site. This check builds that
// shape locally (tools/web/itch_host.mjs says where each detail comes from) and plays the
// unmodified top-down template in it with the engine's module, in headless Chrome at a device
// pixel ratio of 2:
//
// 1. zip        `zigame build --web` of a fresh top-down template; its ZIP (not the folder) read in
//               memory, every CRC checked, index.html at its root; served under /html/<id>/ on
//               127.0.0.1 the way itch's CDN serves it (gzip, 403 for a missing file)
// 2. run        a game page on http://localhost (another site): nothing loads before "Run game"; a
//               real click on it loads the game into a 960x600 iframe; the module starts there with
//               every import answered and no WebGPU error, keeps real time, draws at the iframe's
//               box x the ratio; every request stays under the upload's folder; itch's focus reaches
//               the game, so Enter starts it with no click on it; a click elsewhere on the page takes
//               the keyboard away (the key goes to the page, the game says "Click to play") and a
//               click on the game gives it back; fullscreen by itch's button and from inside the
//               iframe (itch's button keeps the keyboard on the page: "Click to play"); a resize of
//               the embed reaches the surface
// 2b. focus     the game page's focus landing just after the game started (itch's 100 ms against a
//               cached reload): no "Click to play" over a game that has the keys, the first key heard
// 3. keys       driven frame by frame (`?drive=manual`): keys typed while the page around the game
//               has the focus leave the digest where no input leaves it; after a click on the iframe
//               the same keys move it; the title's Play works with a click at the rectangle the
//               engine's layout gives it
// 4. saves      Save on the pause screen, a RELOAD of the game page, "Run game" again: the title
//               offers Continue; the same origin as a top-level page does not see that save (Chrome
//               partitions an iframe's storage by the top-level site)
// 5. allow      without `gamepad` and `autoplay` in `allow=`, and with the gamepad feature denied
//               (`gamepad 'none'`): the game keeps running; what the Gamepad API and an AudioContext
//               answer in each is reported
// 6. profiles   third-party cookies blocked (Incognito's default): saves still come back; all site
//               data blocked: the game still starts, and says its saves last for the visit
//
// Captures land in --out (default .zig-cache/web-embed/): host.png, embedded.png, unfocused.png,
// fullscreen.png, continue.png, blocked.png, result.json.
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { repoRoot } from "./zig.mjs";
import { launchChrome } from "./chrome.mjs";
import { decodePng } from "./png.mjs";
import { readZip, serveCdn, serveHost, itchAllow } from "./itch_host.mjs";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : fallback;
};
const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-embed")));
const exe = process.platform === "win32" ? "zigame.exe" : "zigame";
const zigame = path.resolve(option("--zigame", path.join(repoRoot, "zig-out", "bin", exe)));
const ratio = 2;
const view = { width: 1280, height: 960, scale: ratio, args: [`--force-device-scale-factor=${ratio}`] };
const embed = { width: 960, height: 600 };

const checks = [];
const notes = { allow: [] };
function check(name, ok, detail = "") {
  checks.push({ name, ok: Boolean(ok), detail: String(detail) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
  return Boolean(ok);
}
/** A check this browser cannot measure at all, with why: neither a pass nor a failure. */
function skip(name, why) {
  checks.push({ name, ok: true, skipped: true, detail: why });
  console.log(`skip ${name} — ${why}`);
}
function note(name, value) {
  notes[name] = value;
  console.log(`     ${name}: ${typeof value === "string" ? value : JSON.stringify(value)}`);
}
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const only = option("--only")?.split(",") ?? null;

/** Run one phase; a throw is a failed check naming the phase, and the next phase still runs. */
async function phase(name, body) {
  if (only && !only.includes(name)) return;
  try {
    await body();
  } catch (error) {
    check(`${name}: the phase ran to the end`, false, (error.stack || error.message).split("\n").slice(0, 4).join(" | "));
  }
}

// ---- 1. zip -------------------------------------------------------------------------------------
function buildZip() {
  const given = option("--zip");
  if (given) return path.resolve(given);
  const module = path.resolve(option("--wasm", path.join(repoRoot, "zig-out", "web", "zigame.wasm")));
  if (!fs.existsSync(module)) throw new Error(`no web module at ${module}: build it (\`zig build web\`) or pass --wasm`);
  if (!fs.existsSync(zigame)) throw new Error(`no ${zigame}: build zigame first, or pass --zigame`);
  const project = path.join(outDir, "top_down");
  const site = path.join(outDir, "site");
  fs.rmSync(project, { recursive: true, force: true });
  fs.rmSync(site, { recursive: true, force: true });
  const run = (argv) => execFileSync(zigame, argv, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 << 20 });
  run(["new", project, "--template", "top_down_2d", "--name", "Top Down"]);
  run(["build", project, "--web", "--wasm", module, "--out", site]);
  return path.join(site, "Top Down-web.zip");
}

const pageFiles = ["fonts/Geist-Bold.ttf", "fonts/Geist-Regular.ttf", "fonts/GeistMono-Regular.ttf", "game.tar", "index.html", "wgpu-layout.js", "zigame-audio.js", "zigame-net.js", "zigame-touch.js", "zigame-typing.js", "zigame-ui.js", "zigame-webgpu.js", "zigame.js", "zigame.wasm"];
// The zip also carries the licence and notices every package ships (docs/PACKAGING.md -> "Licences and notices"); the page never fetches them.
const zipFiles = [...pageFiles, "THIRD_PARTY_NOTICES.md", "zigame-LICENSE.txt"].sort();

// ---- the iframe, over the DevTools protocol ------------------------------------------------------
/**
 * Every cross-site iframe the page opens is its own target (site isolation): attach to each in
 * flat mode, and evaluate in the newest. `evaluate` throws while there is none; `until` waits.
 */
const focusRecorder = `window.embedFocus = []; for (const type of ["focus", "blur"]) addEventListener(type, (event) => {
  if (event.target === window) embedFocus.push(\`\${type} at \${Math.round(performance.now())} ms\`); });`;

async function trackFrames(chrome) {
  const { page } = chrome;
  const frames = new Map();
  let latest = null;
  page.on((message) => {
    if (message.method === "Target.attachedToTarget") {
      const { sessionId, targetInfo } = message.params;
      const run = () => page.send("Runtime.runIfWaitingForDebugger", {}, sessionId).catch(() => {});
      if (targetInfo.type !== "iframe") return void run();
      frames.set(sessionId, targetInfo);
      latest = sessionId;
      // Every focus and blur the game's window sees, from its first line on (a check's detail reads it).
      Promise.all([
        page.send("Runtime.enable", {}, sessionId),
        page.send("Page.enable", {}, sessionId),
        page.send("Page.addScriptToEvaluateOnNewDocument", { source: focusRecorder }, sessionId),
      ]).catch(() => {}).then(run);
    } else if (message.method === "Target.detachedFromTarget") {
      frames.delete(message.params.sessionId);
      if (latest === message.params.sessionId) latest = null;
    }
  });
  await page.send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });
  const evaluate = async (expression, { userGesture = false } = {}) => {
    if (!latest) throw new Error("no iframe target (is the game in a cross-site iframe?)");
    const answer = await page.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true, userGesture }, latest);
    if (answer.exceptionDetails) throw new Error(`in the iframe: ${answer.exceptionDetails.exception?.description ?? answer.exceptionDetails.text}`);
    return answer.result.value;
  };
  return {
    count: () => frames.size,
    evaluate,
    async until(expression, what, timeout = 60000) {
      const deadline = Date.now() + timeout;
      for (;;) {
        const value = await evaluate(expression).catch(() => null);
        if (value) return value;
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
        await sleep(50);
      }
    },
  };
}

async function launch(extra = {}) {
  const chrome = await launchChrome({ chrome: option("--chrome"), ...view, ...extra });
  chrome.frame = await trackFrames(chrome);
  return chrome;
}

async function click(chrome, x, y) {
  const at = { x: Math.round(x), y: Math.round(y) };
  await chrome.page.send("Input.dispatchMouseEvent", { type: "mouseMoved", ...at });
  await chrome.page.send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, button: "left", buttons: 1, clickCount: 1 });
  await chrome.page.send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, button: "left", buttons: 0, clickCount: 1 });
}

/** The CSS box of `selector` on the game page: [left, top, width, height]. */
const box = (chrome, selector) => chrome.evaluate(`(() => { const r = document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect(); return [r.left, r.top, r.width, r.height]; })()`);
const clickCentre = async (chrome, selector) => {
  const [left, top, width, height] = await box(chrome, selector);
  await click(chrome, left + width / 2, top + height / 2);
};

/** The texts of this frame's `zigame_web_ui()` (labels and widgets). */
const uiTexts = `(() => { const z = globalThis.zigame; const at = z.abi.zigame_web_ui() >>> 0; if (!at) return [];
  const ui = JSON.parse(new TextDecoder().decode(new Uint8Array(z.abi.memory.buffer, at, z.abi.zigame_web_ui_len())));
  return [...ui.labels.map((l) => l.text), ...ui.widgets.map((w) => w.text)].filter(Boolean); })()`;
const started = "globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state";
/** Whether the game shows its "Click to play" hint (web/zigame.js `focusHint`). */
const hintShown = "(() => { const hint = document.getElementById('zigame-focus'); return Boolean(hint && !hint.hidden && getComputedStyle(hint).display !== 'none'); })()";

/** Navigate the game page, press "Run game" (a real click) and wait for the game in the iframe. */
async function runGame(chrome, host, query = "") {
  await chrome.navigate(`${host.url}${query}`);
  await clickCentre(chrome, ".load_iframe_btn");
  return chrome.frame.until(started, "the game in the iframe to start (or say why not)");
}

/** Luma statistics of `rect` (CSS pixels) in a screenshot taken at `ratio`. */
function regionStats(png, [left, top, width, height]) {
  const image = decodePng(png);
  const x0 = Math.round(left * ratio);
  const y0 = Math.round(top * ratio);
  const x1 = Math.min(image.width, Math.round((left + width) * ratio));
  const y1 = Math.min(image.height, Math.round((top + height) * ratio));
  let sum = 0;
  let squares = 0;
  let count = 0;
  const colours = new Set();
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const at = (y * image.width + x) * 4;
      const [red, green, blue] = image.pixels.subarray(at, at + 3);
      const luma = 0.2126 * red + 0.7152 * green + 0.0722 * blue;
      sum += luma;
      squares += luma * luma;
      count++;
      if (colours.size < 4096) colours.add((red << 16) | (green << 8) | blue);
    }
  }
  const mean = sum / Math.max(1, count);
  return { size: [x1 - x0, y1 - y0], mean, stddev: Math.sqrt(Math.max(0, squares / Math.max(1, count) - mean * mean)), colours: colours.size };
}
const describeStats = (stats) => `${stats.size.join("x")} px, mean luma ${stats.mean.toFixed(1)}, stddev ${stats.stddev.toFixed(1)}, ${stats.colours} colours`;
const shoot = async (chrome, name) => {
  const png = await chrome.screenshot();
  fs.writeFileSync(path.join(outDir, name), png);
  return png;
};

/** A key tapped for real: down, `hold` ms (or frames, when driven by hand), up. */
async function tapLive(chrome, code, hold = 80, after = 300) {
  await chrome.key("down", code);
  await sleep(hold);
  await chrome.key("up", code);
  await sleep(after);
}
async function tapManual(chrome, code, frames = 6) {
  await chrome.key("down", code);
  await chrome.frame.evaluate("zigame.frames(2)");
  await chrome.key("up", code);
  await chrome.frame.evaluate(`zigame.frames(${frames})`);
}

// ---- 2. run -------------------------------------------------------------------------------------
async function runPhase(chrome, host, cdn) {
  await chrome.navigate(host.url);
  const before = await chrome.evaluate("({ iframes: document.querySelectorAll('iframe').length, button: document.querySelector('.load_iframe_btn')?.textContent })");
  const requestsBefore = cdn.requests.length;
  await shoot(chrome, "host.png");
  check("run: before \"Run game\" the page holds no iframe and the game is not downloaded", before.iframes === 0 && before.button === "Run game" && requestsBefore === 0,
    `${before.iframes} iframes, button "${before.button}", ${requestsBefore} requests to the CDN`);

  await clickCentre(chrome, ".load_iframe_btn");
  const state = await chrome.frame.until(started, "the game in the iframe to start (or say why not)");
  const error = await chrome.frame.evaluate("globalThis.zigame.error");
  if (!check("run: a real click on \"Run game\" loads the game into a cross-site iframe and the module starts", state === "running" && chrome.frame.count() >= 1, `${state}${error ? `: ${error}` : ""}; ${chrome.frame.count()} iframe target(s)`)) return;

  // The first frames build the pipelines (~0.5 s here, as at the top level); a frame longer than
  // the 250 ms cap loses that time, so the rate is measured after a second of play.
  await sleep(1000);
  const mark = await chrome.frame.evaluate("({ at: performance.now(), frames: zigame.stats.frames, steps: zigame.frameCount() })");
  await sleep(2000);
  const first = await chrome.frame.evaluate(`(() => { const z = globalThis.zigame; const c = document.getElementById('zigame');
    return { at: performance.now(), frames: z.stats.frames, steps: z.frameCount(), errors: z.bridge.errors.slice(0, 3), missing: [...z.wasi.missing, ...z.bridge.missing],
      canvas: [c.width, c.height], css: [c.clientWidth, c.clientHeight], ratio: devicePixelRatio, inner: [innerWidth, innerHeight],
      origin: location.origin, top: (() => { try { return top.location.href; } catch { return 'cross-origin'; } })() }; })()`);
  const seconds = (first.at - mark.at) / 1000;
  const stepRate = (first.steps - mark.steps) / seconds;
  const frameRate = (first.frames - mark.frames) / seconds;
  check("run: the game page cannot reach into the game (cross-origin), and the game runs on the CDN's origin", first.top === "cross-origin" && first.origin === cdn.origin, `${first.origin}, top: ${first.top}`);
  check("run: every WASI and wgpu import is answered, no WebGPU or WGSL error", first.missing.length === 0 && first.errors.length === 0, [...first.missing, ...first.errors].join(" | "));
  check("run: the game keeps real time (>= 48 of 60 steps a second) and draws frames (>= 10 a second)", stepRate >= 48 && frameRate >= 10,
    `${stepRate.toFixed(1)} steps/s, ${frameRate.toFixed(1)} frames/s over ${seconds.toFixed(2)} s`);
  check(`run: the canvas is the ${embed.width}x${embed.height} iframe times devicePixelRatio`, first.ratio === ratio && first.inner[0] === embed.width && first.inner[1] === embed.height
    && first.canvas[0] === embed.width * ratio && first.canvas[1] === embed.height * ratio, `${first.canvas.join("x")} for ${first.css.join("x")} CSS at ${first.ratio}, iframe viewport ${first.inner.join("x")}`);
  const frameBox = await box(chrome, "#game_drop");
  const stats = regionStats(await shoot(chrome, "embedded.png"), frameBox);
  check("run: the game draws inside the iframe on the game page (not blank, more than one colour)", stats.mean > 8 && stats.mean < 247 && stats.stddev >= 8 && stats.colours >= 16, describeStats(stats));
  const outside = cdn.requests.filter((request) => !request.path.startsWith(new URL(cdn.base).pathname) || request.status !== 200);
  const fetched = [...new Set(cdn.requests.map((request) => request.path.slice(new URL(cdn.base).pathname.length)))].sort();
  check("run: every URL the page asks for is relative to the upload's folder and there (no 403)", outside.length === 0 && pageFiles.every((file) => fetched.includes(file)),
    outside.length ? outside.map((request) => `${request.path} ${request.status}`).join(", ") : fetched.join(", "));

  // itch.io focuses the iframe 100 ms after "Run game"; the game focuses its canvas when it starts.
  // (The iframe was focused before the game's document loaded: `document.hasFocus()` in it answers
  // false until the first key arrives, though the keys already go there — reported, not required.)
  const focus = await chrome.frame.evaluate(`({ has: document.hasFocus(), active: document.activeElement?.id || document.activeElement?.tagName, hint: ${hintShown}, focusEvents: embedFocus })`);
  const hostActive = await chrome.evaluate("document.activeElement?.id || document.activeElement?.tagName");
  check("run: after \"Run game\" the keyboard is the game's (the game page's focus is the iframe, the game's its canvas; no \"Click to play\")", hostActive === "game_drop" && focus.active === "zigame" && !focus.hint,
    `game page: ${hostActive}; game: ${focus.active}, hint shown ${focus.hint}; document.hasFocus() in the game: ${focus.has}; its window's focus events: ${focus.focusEvents.join(", ") || "none"}`);
  const audioAtStart = await chrome.frame.evaluate("(() => { const c = new AudioContext(); const s = c.state; c.close(); return s; })()");
  await tapLive(chrome, "Enter");
  const afterEnter = await chrome.frame.evaluate(uiTexts);
  const focusAfterKey = await chrome.frame.evaluate("document.hasFocus()");
  check("run: Enter, with no click on the game, starts it from the title (Play)", !afterEnter.includes("Play") && afterEnter.some((text) => /^Pickups: \d+ \/ 3$/.test(text)),
    `${afterEnter.slice(0, 3).map((text) => JSON.stringify(text)).join(", ")}; document.hasFocus() after the key: ${focusAfterKey}`);
  const audioAfterKey = await chrome.frame.evaluate("(() => { const c = new AudioContext(); const s = c.state; c.close(); return s; })()");
  notes.allow.unshift({ allow: "itch.io's", gamepads: await chrome.frame.evaluate("(() => { try { return `answers (${navigator.getGamepads().length} slots)`; } catch (e) { return `throws ${e.name}`; } })()"), audioAtStart, audioAfterKey });

  // A click elsewhere on the game page takes the keyboard: the key goes to the page, not the game.
  await chrome.evaluate("hostKeys.length = 0");
  await clickCentre(chrome, "#description");
  await sleep(150);
  const away = await chrome.frame.evaluate("({ has: document.hasFocus(), hint: (() => { const h = document.getElementById('zigame-focus'); return h && !h.hidden && getComputedStyle(h).display !== 'none' ? h.textContent : null; })() })");
  await chrome.key("down", "ArrowRight");
  await sleep(300);
  const heldAway = await chrome.frame.evaluate("[...zigame.input.held]");
  await chrome.key("up", "ArrowRight");
  const hostKeys = await chrome.evaluate("[...hostKeys]");
  await shoot(chrome, "unfocused.png");
  check("run: after a click elsewhere on the game page a key goes to that page, not the game", !away.has && heldAway.length === 0 && hostKeys.includes("ArrowRight"),
    `game hasFocus ${away.has}; held in the game: ${heldAway.join(", ") || "nothing"}; the game page got: ${hostKeys.join(", ") || "nothing"}`);
  check("run: the game says it has lost the keyboard (\"Click to play\" over the canvas)", away.hint !== null && /click/i.test(away.hint), away.hint === null ? "nothing shown" : JSON.stringify(away.hint));

  // A click on the game (a corner of the canvas, away from any widget) gives it back.
  await click(chrome, frameBox[0] + 12, frameBox[1] + 12);
  await sleep(150);
  const back = await chrome.frame.evaluate(`({ has: document.hasFocus(), hint: ${hintShown} })`);
  await chrome.key("down", "ArrowRight");
  await sleep(300);
  const heldBack = await chrome.frame.evaluate("[...zigame.input.held]");
  await chrome.key("up", "ArrowRight");
  check("run: a click on the game gives it the keyboard back (the key reaches it, the hint goes)", back.has && heldBack.includes("ArrowRight") && !back.hint,
    `game hasFocus ${back.has}; held: ${heldBack.join(", ") || "nothing"}; hint shown: ${back.hint}`);

  // Whether this browser grants fullscreen to anything: headless Chrome on macOS refuses even a
  // plain page on a real click ("not granted", Chrome 155, 2026-11-12), so there the three
  // fullscreen checks below measure nothing and are skipped, saying why; Chrome's headless
  // shell grants it on macOS (`--only run` with CHROME set to it).
  const granted = await chrome.page.send("Runtime.evaluate", {
    expression: "document.body.requestFullscreen().then(() => document.exitFullscreen().then(() => 'granted'), (error) => `refused: ${error.message}`)",
    awaitPromise: true, returnByValue: true, userGesture: true,
  }).then((answer) => answer.result?.value ?? "no answer", (error) => `refused: ${error.message}`);
  if (granted !== "granted") {
    const why = `this browser grants no page fullscreen (a plain element of the game page, on a gesture: ${granted}); on macOS Chrome's headless shell does (docs/WEB.md -> "Browsers")`;
    skip("run: itch.io's fullscreen button puts the iframe in fullscreen and the game follows", why);
    skip("run: after itch.io's fullscreen button a click in fullscreen gives the keys back", why);
    skip("run: the iframe may go fullscreen itself (allow=\"fullscreen *\")", why);
  } else {
    await fullscreenChecks(chrome);
  }

  // The embed resized by the page around it (itch's maximise, a responsive layout).
  await chrome.evaluate("document.querySelector('.game_frame').style.cssText = 'width: 800px; height: 450px'");
  await sleep(700);
  const resized = await chrome.frame.evaluate("(() => { const c = document.getElementById('zigame'); return { canvas: [c.width, c.height], state: zigame.state, errors: zigame.bridge.errors.length }; })()");
  check("run: the embed resized to 800x450 reaches the surface (canvas 1600x900), still running, no error", resized.canvas[0] === 1600 && resized.canvas[1] === 900 && resized.state === "running" && resized.errors === 0,
    `${resized.canvas.join("x")}, ${resized.state}, ${resized.errors} errors`);
}

/** itch.io's fullscreen, by its button and from inside the iframe; the browser grants fullscreen. */
async function fullscreenChecks(chrome) {
  // Fullscreen, itch.io's way: its button (on the game page) requests it for the iframe.
  await clickCentre(chrome, ".fullscreen_btn");
  await sleep(800);
  const full = await chrome.evaluate("({ element: document.fullscreenElement?.id ?? null, screen: [innerWidth, innerHeight] })");
  const fullGame = await chrome.frame.evaluate("(() => { const c = document.getElementById('zigame'); return { canvas: [c.width, c.height], inner: [innerWidth, innerHeight], state: zigame.state, errors: zigame.bridge.errors.length }; })()");
  await shoot(chrome, "fullscreen.png");
  check("run: itch.io's fullscreen button puts the iframe in fullscreen and the game follows (canvas = the new box x the ratio)", full.element === "game_drop" && fullGame.canvas[0] === fullGame.inner[0] * ratio && fullGame.canvas[1] === fullGame.inner[1] * ratio
    && fullGame.inner[0] !== embed.width && fullGame.state === "running" && fullGame.errors === 0, `fullscreen element ${full.element}; game ${fullGame.inner.join("x")} CSS, canvas ${fullGame.canvas.join("x")}, ${fullGame.state}`);
  // The button is on the game page, so pressing it took the keyboard there (itch's handler does not
  // focus the iframe again): the game says so, and a click on it in fullscreen gives it back.
  const fullFocus = { hint: await chrome.frame.evaluate(hintShown) };
  const fullActive = await chrome.evaluate("document.activeElement?.className || document.activeElement?.id || document.activeElement?.tagName");
  await click(chrome, 40, 40);
  await sleep(150);
  await chrome.key("down", "ArrowLeft");
  await sleep(300);
  const heldFull = await chrome.frame.evaluate("[...zigame.input.held]");
  await chrome.key("up", "ArrowLeft");
  const hintAfterClick = await chrome.frame.evaluate(hintShown);
  check("run: after itch.io's fullscreen button the game says \"Click to play\" (the button kept the keyboard), and a click in fullscreen gives the keys back", fullFocus.hint && heldFull.includes("ArrowLeft") && !hintAfterClick,
    `the game page's focus after the button: ${fullActive}; hint ${fullFocus.hint}; after a click, held ${heldFull.join(", ") || "nothing"}, hint ${hintAfterClick}`);
  await chrome.evaluate("document.fullscreenElement ? document.exitFullscreen() : null");
  await sleep(500);

  // Fullscreen from inside the iframe: allowed by allow="fullscreen *" / allowfullscreen.
  const inside = await chrome.frame.evaluate("document.fullscreenEnabled ? document.getElementById('zigame').requestFullscreen().then(() => document.fullscreenElement?.id ?? null, (e) => `refused: ${e.message}`) : 'fullscreenEnabled is false'", { userGesture: true });
  await sleep(500);
  const insideGame = await chrome.frame.evaluate("(() => { const c = document.getElementById('zigame'); return { canvas: [c.width, c.height], state: zigame.state }; })()");
  check("run: the iframe may go fullscreen itself (allow=\"fullscreen *\"): the canvas is granted it", inside === "zigame" && insideGame.state === "running", `${inside}; canvas ${insideGame.canvas.join("x")}, ${insideGame.state}`);
  await chrome.frame.evaluate("document.fullscreenElement ? document.exitFullscreen() : null", { userGesture: true });
  await sleep(500);
}

// ---- 2b. the host's focus after the game's ---------------------------------------------------------
/**
 * itch.io focuses the iframe 100 ms after "Run game"; a game that is already up by then (a reload
 * with everything cached) has focused its canvas first. Reproduced on purpose: the game page's own
 * focus is turned off (`?focus=none`) and given the moment the game has started, three times.
 */
async function racePhase(chrome, host) {
  const rounds = [];
  for (let round = 0; round < 3; round++) {
    await chrome.navigate(`${host.url}?focus=none`);
    await clickCentre(chrome, ".load_iframe_btn");
    const deadline = Date.now() + 60000;
    while (!(await chrome.frame.evaluate(started).catch(() => null))) {
      if (Date.now() > deadline) throw new Error("the game did not start");
      await sleep(5);
    }
    await chrome.evaluate("document.getElementById('game_drop').focus()");
    await sleep(400);
    const state = await chrome.frame.evaluate(`({ hint: ${hintShown}, focus: embedFocus })`);
    await tapLive(chrome, "Enter");
    const played = !(await chrome.frame.evaluate(uiTexts)).includes("Play");
    rounds.push({ ...state, played });
  }
  check("focus: the game page focusing the iframe just after the game started (itch.io's 100 ms, a cached reload) leaves no \"Click to play\", and the first key reaches the game",
    rounds.every((round) => !round.hint && round.played),
    rounds.map((round, index) => `#${index}: hint ${round.hint}, Enter reached ${round.played}, window events [${round.focus.join(", ")}]`).join("; "));
}

// ---- 3. keys ------------------------------------------------------------------------------------
const keyed = [[10, { type: "down", code: "Enter" }], [12, { type: "up", code: "Enter" }], [30, { type: "down", code: "ArrowRight" }], [90, { type: "up", code: "ArrowRight" }], [120, null]];
const spy = "(() => { window.embedKeys = []; addEventListener('keydown', (event) => embedKeys.push(event.code), true); return true; })()";

async function drive(chrome, script) {
  let at = 0;
  for (const [frame, action] of script) {
    if (frame > at) await chrome.frame.evaluate(`zigame.frames(${frame - at})`);
    at = frame;
    if (action) await chrome.key(action.type, action.code);
  }
  return chrome.frame.evaluate("({ digest: zigame.digest(), frames: zigame.frameCount(), keys: [...embedKeys], errors: zigame.bridge.errors.length })");
}

/** The auto-starting embed (itch's "Click to Play" off), driven frame by frame, saves off. */
async function openManual(chrome, host) {
  await chrome.navigate(`${host.url}?autostart=1&query=${encodeURIComponent("drive=manual&saves=off")}`);
  const state = await chrome.frame.until(started, "the game in the iframe to start");
  if (state !== "ready") throw new Error(`the page did not wait for manual frames: ${state} ${await chrome.frame.evaluate("zigame.error")}`);
  await chrome.frame.evaluate(spy);
  // Nothing on the game page focuses an auto-starting embed: the game takes the keyboard itself.
  await chrome.until("document.activeElement?.id === 'game_drop'", "the auto-starting game to take the keyboard", 5000);
}

async function keysPhase(chrome, host) {
  // What happens with no Run button: nothing on the game page focuses the iframe, the game takes the
  // keyboard itself when it has started (its canvas.focus()).
  await openManual(chrome, host);
  const autostartFocus = { page: await chrome.evaluate("document.activeElement?.id || document.activeElement?.tagName"), game: await chrome.frame.evaluate("document.hasFocus()") };
  note("keys: an auto-starting embed, once the game has started, has the keyboard", autostartFocus);
  await clickCentre(chrome, "#description");
  const quiet = await drive(chrome, [[120, null]]);

  // Keys typed while the game page has the focus.
  await openManual(chrome, host);
  await clickCentre(chrome, "#description");
  await chrome.evaluate("hostKeys.length = 0");
  const unfocused = await drive(chrome, keyed);
  const pageGot = await chrome.evaluate("[...hostKeys]");
  check("keys: keys typed while the game page has the focus leave the digest where no input leaves it (120 steps)", unfocused.digest === quiet.digest && unfocused.frames === 120 && unfocused.keys.length === 0 && pageGot.includes("Enter"),
    `no input ${quiet.digest}, keys to the page ${unfocused.digest}; the game saw ${unfocused.keys.length} keydowns, the page ${pageGot.join(", ")}`);

  // A click on the game, nothing typed: where the click alone leaves it.
  await openManual(chrome, host);
  await clickCentre(chrome, "#description");
  const frameBox = await box(chrome, "#game_drop");
  await click(chrome, frameBox[0] + 12, frameBox[1] + 12);
  const clickOnly = await drive(chrome, [[120, null]]);

  // A click on the game, then the same keys.
  await openManual(chrome, host);
  await clickCentre(chrome, "#description");
  await click(chrome, frameBox[0] + 12, frameBox[1] + 12);
  const focused = await drive(chrome, keyed);
  const hud = await chrome.frame.evaluate(uiTexts);
  check("keys: after a click on the iframe the same real keys reach the game and move the digest (Enter took the title's Play)", focused.digest !== clickOnly.digest && focused.digest !== quiet.digest && focused.keys.includes("Enter") && focused.keys.includes("ArrowRight") && !hud.includes("Play"),
    `click alone ${clickOnly.digest}${clickOnly.digest === quiet.digest ? " (= no input)" : ""}, click + keys ${focused.digest}; the game saw ${focused.keys.join(", ")}`);
  check("keys: no WebGPU error while driving in the iframe", quiet.errors + unfocused.errors + clickOnly.errors + focused.errors === 0);

  // The title's Play with a click: the rectangle the engine's layout gives it, clicked for real.
  await openManual(chrome, host);
  await chrome.frame.evaluate("zigame.frame(0)");
  const play = await chrome.frame.evaluate(`(() => { const z = globalThis.zigame; const at = z.abi.zigame_web_ui() >>> 0;
    const ui = JSON.parse(new TextDecoder().decode(new Uint8Array(z.abi.memory.buffer, at, z.abi.zigame_web_ui_len())));
    const button = ui.widgets.find((w) => w.kind === "button" && w.text === "Play"); return button ? { rect: button.rect, ratio: devicePixelRatio } : null; })()`);
  if (!check("keys: the title shows its Play button", play !== null)) return;
  const [x, y, width, height] = play.rect.map((value) => value / play.ratio);
  await click(chrome, frameBox[0] + x + width / 2, frameBox[1] + y + height / 2);
  await chrome.frame.evaluate("zigame.frames(10)");
  const afterClick = await chrome.frame.evaluate(uiTexts);
  check("keys: a real click on the title's Play (at the rectangle the engine's layout gives it) starts the game", !afterClick.includes("Play") && afterClick.some((text) => /^Pickups: \d+ \/ 3$/.test(text)),
    `clicked at CSS [${(x + width / 2).toFixed(0)}, ${(y + height / 2).toFixed(0)}] in the iframe; then: ${afterClick.slice(0, 3).map((text) => JSON.stringify(text)).join(", ")}`);
}

// ---- 4. saves -----------------------------------------------------------------------------------
const savedKeys = "Object.keys(localStorage).filter((key) => key.startsWith('zigame-saves:'))";

/** Play, Escape to the pause screen, its second button (Save): the texts after. */
async function playAndSave(chrome) {
  await chrome.frame.evaluate("zigame.frame(0)");
  await tapManual(chrome, "Enter", 20);
  await tapManual(chrome, "Escape", 10);
  await tapManual(chrome, "ArrowDown");
  await tapManual(chrome, "Enter", 10);
  return chrome.frame.evaluate(uiTexts);
}

async function titleAfterRun(chrome, host, { reload = false } = {}) {
  let state;
  if (reload) {
    // The game page reloaded as a person reloads it, then "Run game" again.
    const loaded = new Promise((resolve) => chrome.page.on((message) => message.method === "Page.loadEventFired" && resolve()));
    await chrome.page.send("Page.reload", { ignoreCache: true });
    await loaded;
    await clickCentre(chrome, ".load_iframe_btn");
    state = await chrome.frame.until(started, "the game in the iframe to start after the reload");
  } else {
    state = await runGame(chrome, host, `?query=${encodeURIComponent("drive=manual")}`);
  }
  if (state !== "ready") throw new Error(`the game did not start: ${state} ${await chrome.frame.evaluate("zigame.error")}`);
  await chrome.frame.evaluate("zigame.frame(0)");
  return chrome.frame.evaluate(uiTexts);
}

async function savesPhase(chrome, host, cdn, label = "saves") {
  const fresh = await titleAfterRun(chrome, host);
  const afterSave = await playAndSave(chrome);
  const kept = await chrome.frame.evaluate(savedKeys);
  check(`${label}: after "Run game", the pause screen's Save is kept in the iframe's localStorage`, afterSave.includes("Saved") && kept.includes("zigame-saves:top-down/quick.json"),
    `after Save: ${afterSave.join(", ")}; kept ${kept.join(", ") || "nothing"}`);
  // A reload of the game page, and "Run game" again.
  const again = await titleAfterRun(chrome, host, { reload: true });
  if (label === "saves") await shoot(chrome, "continue.png");
  note(`${label}: the game's window after the reload`, await chrome.frame.evaluate(`({ focus: embedFocus, hasFocus: document.hasFocus(), hint: ${hintShown} })`));
  check(`${label}: after a reload of the game page and "Run game", the title offers Continue (it did not before the save)`, !fresh.includes("Continue") && again.includes("Continue"),
    `first: ${fresh.join(", ")}; after the reload: ${again.join(", ")}`);
  return again;
}

async function partitionPhase(chrome, cdn) {
  // The same origin as a top-level page: another storage partition (the top-level site differs).
  await chrome.navigate(`${cdn.base}index.html?drive=manual`);
  const state = await chrome.until(started, "the game as a top-level page to start");
  await chrome.evaluate("zigame.frame(0)");
  const texts = await chrome.evaluate(uiTexts);
  const kept = await chrome.evaluate(savedKeys);
  check("saves: the game's own origin as a top-level page does not see the save the iframe kept (storage partitioned by the top-level site)", state === "ready" && !texts.includes("Continue") && kept.length === 0,
    `${cdn.origin} top-level: ${texts.join(", ")}; kept ${kept.join(", ") || "nothing"}`);
}

// ---- 5. profiles --------------------------------------------------------------------------------
async function thirdPartyPhase(host, cdn) {
  const chrome = await launch({ preferences: { profile: { cookie_controls_mode: 1 } } });
  try {
    await runGame(chrome, host, `?query=${encodeURIComponent("drive=manual")}`);
    const cookie = await chrome.frame.evaluate("(document.cookie = 'probe=1; SameSite=None; Secure', document.cookie)");
    check("profiles: in a profile that blocks third-party cookies the iframe's cookie is refused", !cookie.includes("probe=1"), `document.cookie after setting one: ${JSON.stringify(cookie)}`);
    await savesPhase(chrome, host, cdn, "profiles (third-party cookies blocked)");
  } finally {
    await chrome.close();
  }
}

async function blockedPhase(host) {
  const chrome = await launch({ preferences: { profile: { default_content_setting_values: { cookies: 2 } } } });
  try {
    await chrome.navigate(host.url);
    await clickCentre(chrome, ".load_iframe_btn");
    let state;
    try {
      state = await chrome.frame.until(started, "the game to start with site data blocked", 30000);
    } catch (error) {
      state = `still ${await chrome.frame.evaluate("globalThis.zigame?.state").catch(() => "unknown")} after 30 s`;
    }
    const lines = chrome.console.filter((line) => /localStorage|saved game|saves|Access is denied/i.test(line.text)).map((line) => `${line.type}: ${line.text}`).slice(0, 3);
    await shoot(chrome, "blocked.png");
    check("profiles: with all site data blocked the game still starts, and says its saves last for the visit", state === "running" && lines.some((line) => /warn/.test(line) && /visit|tab/.test(line)),
      `${state}; ${lines.join(" | ") || "no console line about storage"}`);
  } finally {
    await chrome.close();
  }
}

// ---- 6. allow -----------------------------------------------------------------------------------
async function allowPhase(chrome, host) {
  const variants = [
    { allow: itchAllow.split("; ").filter((item) => item !== "gamepad" && item !== "autoplay").join("; "), label: "itch.io's without gamepad and autoplay" },
    { allow: `${itchAllow.split("; ").filter((item) => item !== "gamepad").join("; ")}; gamepad 'none'`, label: "gamepad 'none' (a host that denies the Gamepad API)" },
  ];
  for (const variant of variants) {
    const state = await runGame(chrome, host, `?allow=${encodeURIComponent(variant.allow)}`);
    const audioAtStart = await chrome.frame.evaluate("(() => { const c = new AudioContext(); const s = c.state; c.close(); return s; })()").catch((error) => error.message);
    const mark = await chrome.frame.evaluate("zigame.stats.frames").catch(() => 0);
    await sleep(1000);
    const after = await chrome.frame.evaluate("({ state: zigame.state, error: zigame.error, frames: zigame.stats.frames })");
    const gamepads = await chrome.frame.evaluate("(() => { try { return `answers (${navigator.getGamepads().length} slots)`; } catch (e) { return `throws ${e.name}`; } })()");
    await tapLive(chrome, "Enter", 80, 200);
    const audioAfterKey = await chrome.frame.evaluate("(() => { const c = new AudioContext(); const s = c.state; c.close(); return s; })()").catch((error) => error.message);
    notes.allow.push({ allow: variant.label, gamepads, audioAtStart, audioAfterKey });
    check(`allow: with ${variant.label} the game keeps running`, state === "running" && after.state === "running" && after.frames > mark,
      `${after.state}${after.error ? `: ${after.error}` : ""}; ${after.frames - mark} frames in 1 s; Gamepad API ${gamepads}`);
  }
  note("allow: what the iframe's features answer", notes.allow);
}

// ---- main ---------------------------------------------------------------------------------------
async function main() {
  fs.mkdirSync(outDir, { recursive: true });
  const zip = buildZip();
  const files = readZip(fs.readFileSync(zip));
  const names = [...files.keys()].sort();
  // `--page <dir>`: the page's own files from a folder (web/, being worked on) over the zip's, so a
  // change to web/*.js is checked without rebuilding zigame (which embeds them).
  const pageDir = option("--page");
  if (pageDir) {
    for (const name of ["index.html", "zigame.js", "zigame-ui.js", "zigame-typing.js", "zigame-net.js", "zigame-touch.js", "zigame-audio.js", "zigame-webgpu.js", "wgpu-layout.js"]) files.set(name, fs.readFileSync(path.join(pageDir, name)));
    console.log(`     the page's files from ${path.resolve(pageDir)}, not the zip's`);
  }
  check("zip: the upload is the zip `zigame build --web` writes, read in memory (every CRC-32 checked), index.html at its root with every page file", JSON.stringify(names) === JSON.stringify(zipFiles),
    `${path.basename(zip)}: ${names.join(", ")}`);
  const cdn = await serveCdn(files);
  const host = await serveHost({ gameBase: cdn.base });
  console.log(`     CDN ${cdn.base}; game page ${host.url}`);
  const chrome = await launch();
  const result = { zip, cdn: cdn.base, host: host.url };
  try {
    await phase("run", () => runPhase(chrome, host, cdn));
    await phase("focus", () => racePhase(chrome, host));
    await phase("keys", () => keysPhase(chrome, host));
    await phase("saves", async () => {
      await savesPhase(chrome, host, cdn);
      await partitionPhase(chrome, cdn);
    });
    await phase("allow", () => allowPhase(chrome, host));
    await phase("profiles", () => thirdPartyPhase(host, cdn));
    await phase("profiles", () => blockedPhase(host));
  } finally {
    result.console = chrome.console.slice(0, 200);
    await chrome.close();
    await cdn.close();
    await host.close();
  }
  fs.writeFileSync(path.join(outDir, "result.json"), JSON.stringify({ ...result, notes, checks }, null, 2));
  const failed = checks.filter((item) => !item.ok);
  const skipped = checks.filter((item) => item.skipped);
  const measured = checks.length - skipped.length;
  console.log(`\nembed check: ${measured - failed.length}/${measured} passed${skipped.length ? `, ${skipped.length} not measurable here` : ""}; captures in ${path.relative(repoRoot, outDir) || outDir}`);
  process.exit(failed.length === 0 ? 0 : 1);
}

main().catch((error) => {
  console.error(`embed check: ${error.stack || error.message}`);
  process.exit(1);
});
