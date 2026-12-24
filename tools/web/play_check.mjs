// The game in a browser tab, checked (docs/WEB.md -> "The page",
// docs/TESTING.md -> "The web build in a browser"). One command:
//
//   node tools/web/play_check.mjs --template top_down_2d --physics 2d
//        [--project <dir> --replay <file.replay>] [--wasm zig-out/web/zigame.wasm]
//        [--zigame zig-out/bin/zigame] [--chrome <path>] [--size 800x600] [--out <dir>]
//
// Headless Chrome with WebGPU opens the real page runtime (web/zigame.js)
// over the project (tools/web/serve.mjs), and the check then plays the recording
// through it: every key row is a REAL keyboard event (DevTools
// `Input.dispatchKeyEvent`, so `KeyboardEvent.code` -> the module's key table ->
// `zigame_web_key`), a pad row a Standard-Gamepad report, one 1/60 s
// `zigame_web_frame` per recorded frame — each of which also draws the world into
// the canvas through the WebGPU bridge. It checks:
//
//  1. the page starts the game (no refusal);
//  2. frame 0's world on the canvas (the screens' layer hidden) equals `zigame
//     screenshot` of the same scene without its HUD and screens — mean |diff| <= 1;
//  3. the title screen is painted over it where the engine's layout says (the
//     page paints the screens and the HUD from `zigame_web_ui()`, web/zigame-ui.js);
//  4. the digest of every frame equals the native `zigame run --replay --digest`;
//  5. after Play the HUD is up with its bound text resolved;
//  6. the bridge reported no WebGPU error while it drew every frame.
//
// Captures in --out (default .zig-cache/web-play-check/): native.png, web-world0.png,
// world0-diff.png (|web - native| x 8), web-frame0.png (with the title screen) and
// web-final.png (the last frame, HUD and all).
import fs from "node:fs";
import path from "node:path";
import process from "node:process";
import { execFileSync } from "node:child_process";
import { serveGame, repoRoot } from "./serve.mjs";
import { launchChrome, keyEventFor } from "./chrome.mjs";
import { defaultZigame, makeProject, nativeDigests, parseReplay, rowFeeder } from "./replay.mjs";
import { encodePng, decodePng } from "./png.mjs";

const args = process.argv.slice(2);
const option = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
const [width, height] = option("--size", "800x600").split("x").map(Number);
const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-play-check")));
const zigame = path.resolve(option("--zigame", defaultZigame));
const wasm = path.resolve(option("--wasm", path.join(repoRoot, "zig-out", "web", "zigame.wasm")));
const tolerance = { meanAbs: 1.0, over8Percent: 0.5 };
// Text from two rasterisers (FreeType through dvui, the browser's 2D canvas) over
// the same face: the glyph edges differ a little, never the words or the places.
const labelTolerance = { meanAbs: 1.0, inkMismatchPercent: 5 };

const checks = [];
function check(name, ok, detail = "") {
  checks.push({ name, ok: Boolean(ok), detail: String(detail) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}
function finish() {
  const failed = checks.filter((item) => !item.ok);
  console.log(`\nweb play check: ${checks.length - failed.length}/${checks.length} passed; captures in ${path.relative(repoRoot, outDir) || outDir}`);
  process.exit(failed.length === 0 ? 0 : 1);
}

/** A copy of `project` whose scenes lose their `Label`s and `Screens`: the world alone. */
function worldOnly(project) {
  const copy = path.join(outDir, "world-only");
  fs.rmSync(copy, { recursive: true, force: true });
  fs.cpSync(project, copy, { recursive: true, filter: (source) => !/[\\/]\.git([\\/]|$)/.test(source) });
  const scenes = path.join(copy, "scenes");
  for (const name of fs.readdirSync(scenes)) {
    if (!name.endsWith(".json")) continue;
    const file = path.join(scenes, name);
    const scene = JSON.parse(fs.readFileSync(file, "utf8"));
    for (const entity of scene.entities ?? []) {
      delete entity.components?.Label;
      delete entity.components?.Screens;
    }
    fs.writeFileSync(file, `${JSON.stringify(scene, null, 2)}\n`);
  }
  return copy;
}

function compare(web, native) {
  let sum = 0;
  let max = 0;
  let over8 = 0;
  const diff = new Uint8Array(web.pixels.length);
  const count = web.width * web.height;
  for (let pixel = 0; pixel < count; pixel++) {
    let worst = 0;
    for (let channel = 0; channel < 3; channel++) {
      const delta = Math.abs(web.pixels[pixel * 4 + channel] - native.pixels[pixel * 4 + channel]);
      sum += delta / 3;
      worst = Math.max(worst, delta);
      diff[pixel * 4 + channel] = Math.min(255, delta * 8);
    }
    diff[pixel * 4 + 3] = 255;
    max = Math.max(max, worst);
    if (worst > 8) over8++;
  }
  return { meanAbs: sum / count, max, over8Percent: (over8 / count) * 100, diff };
}

/**
 * Where text was painted, and whether the two agree there: a pixel is ink when
 * either frame differs from its own world-only frame by more than 24 in a
 * channel; it disagrees when the two framed-with-text pixels then differ by more
 * than 64. Anti-aliasing from two rasterisers stays under that; a label a few
 * pixels off does not (the whole-frame mean hides it: text is ~1% of a frame).
 */
function inkAgreement(web, webWorld, native, nativeWorld) {
  let inked = 0;
  let mismatched = 0;
  for (let at = 0; at < web.pixels.length; at += 4) {
    let webInk = false;
    let nativeInk = false;
    let far = false;
    for (let channel = 0; channel < 3; channel++) {
      if (Math.abs(web.pixels[at + channel] - webWorld.pixels[at + channel]) > 24) webInk = true;
      if (Math.abs(native.pixels[at + channel] - nativeWorld.pixels[at + channel]) > 24) nativeInk = true;
      if (Math.abs(web.pixels[at + channel] - native.pixels[at + channel]) > 64) far = true;
    }
    if (!webInk && !nativeInk) continue;
    inked++;
    if (far) mismatched++;
  }
  return { inked, mismatchPercent: inked === 0 ? 100 : (mismatched / inked) * 100 };
}

/** The page screenshot, cropped to the canvas at (0, 0). */
async function canvasShot(page, name) {
  const shot = await page.send("Page.captureScreenshot", { format: "png", clip: { x: 0, y: 0, width, height, scale: 1 } });
  const bytes = Buffer.from(shot.data, "base64");
  fs.writeFileSync(path.join(outDir, `${name}.png`), bytes);
  return decodePng(bytes);
}

async function main() {
  fs.mkdirSync(outDir, { recursive: true });
  let project = option("--project");
  let replayName = option("--replay");
  if (!project) {
    const made = makeProject({ zigame, template: option("--template", "top_down_2d"), physics: option("--physics"), replay: replayName });
    project = made.project;
    replayName = made.replay;
  }
  if (!replayName) throw new Error("pass --replay with --project");
  if (!fs.existsSync(wasm)) throw new Error(`no game module at ${wasm}: build it with \`tools/zig build web\``);
  const replayPath = path.isAbsolute(replayName) ? replayName : path.join(project, replayName);
  const replay = parseReplay(fs.readFileSync(replayPath, "utf8"));
  const native = nativeDigests({ zigame, project, replayPath });

  // The native picture of frame 0: the same scene, world only, from its game camera.
  const reference = path.join(outDir, "native.png");
  execFileSync(zigame, ["screenshot", worldOnly(project), "--camera", "game", "--size", `${width}x${height}`, "--out", reference], { stdio: ["ignore", "pipe", "pipe"] });
  const nativeImage = decodePng(fs.readFileSync(reference));
  // …and of the real project: the world with its HUD labels (no screen is up in
  // a screenshot), what the page's label painter is held to.
  const labelsReference = path.join(outDir, "native-labels.png");
  execFileSync(zigame, ["screenshot", project, "--camera", "game", "--size", `${width}x${height}`, "--out", labelsReference], { stdio: ["ignore", "pipe", "pipe"] });

  const { server, url } = await serveGame({ project, wasm, extraRoots: { "/check/": path.join(repoRoot, "tools", "web", "play-check") } });
  const browser = await launchChrome({ width, height, chrome: option("--chrome"), log: (line) => { if (!/\] info: /.test(line)) console.log(`     ${line}`); } });
  try {
    const { page, evaluate } = browser;
    await page.send("Page.navigate", { url: `${url}check/index.html?width=${width}&height=${height}` });
    let state = null;
    for (let turn = 0; turn < 600; turn++) {
      state = await evaluate("window.zigameCheck ? { ready: window.zigameCheck.ready, failed: window.zigameCheck.failed ?? null } : null").catch(() => null);
      if (state && (state.ready || state.failed)) break;
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    check("the page starts the game in the canvas (WebGPU bridge, in-memory WASI, zigame_web_start)", state?.ready === true, state?.failed ?? (state ? "" : "no answer in 30 s"));
    if (!state?.ready) return finish();

    // Frame 0: a frame of no time draws the world as loaded — first with the
    // screens' layer hidden (the world against the native world), then with it.
    await evaluate("zigameCheck.game.frame(0)");
    await evaluate("document.querySelector('.zigame-ui').style.visibility = 'hidden'");
    const world0 = await canvasShot(page, "web-world0");
    await evaluate("document.querySelector('.zigame-ui').style.visibility = 'visible'");
    const pixels = compare(world0, nativeImage);
    fs.writeFileSync(path.join(outDir, "world0-diff.png"), encodePng(width, height, pixels.diff));
    check(`frame 0's world on the canvas is the native render of the same scene (mean |diff| <= ${tolerance.meanAbs}, <= ${tolerance.over8Percent}% of pixels off by more than 8)`,
      pixels.meanAbs <= tolerance.meanAbs && pixels.over8Percent <= tolerance.over8Percent,
      `mean |diff| ${pixels.meanAbs.toFixed(3)}/255, max ${pixels.max}, ${pixels.over8Percent.toFixed(3)}% of pixels > 8`);

    // The HUD labels alone (the title screen's widgets left out) against the
    // native frame of the real project, which shows its labels and no screen:
    // where the text sits and how it looks, painted by the page vs by dvui.
    await evaluate("zigameCheck.game.paintUi({ labels: true, widgets: false })");
    const labels0 = await canvasShot(page, "web-labels0");
    await evaluate("zigameCheck.game.paintUi()");
    const labelsNative = decodePng(fs.readFileSync(labelsReference));
    const labelPixels = compare(labels0, labelsNative);
    fs.writeFileSync(path.join(outDir, "labels0-diff.png"), encodePng(width, height, labelPixels.diff));
    const ink = inkAgreement(labels0, world0, labelsNative, nativeImage);
    check(`frame 0's HUD labels, painted by the page, sit where dvui puts them in the native frame (of the pixels either one inks, <= ${labelTolerance.inkMismatchPercent}% differ by more than 64; frame mean |diff| <= ${labelTolerance.meanAbs})`,
      ink.inked > 0 && ink.mismatchPercent <= labelTolerance.inkMismatchPercent && labelPixels.meanAbs <= labelTolerance.meanAbs,
      `${ink.inked} inked pixels, ${ink.mismatchPercent.toFixed(1)}% of them differ by > 64; frame mean |diff| ${labelPixels.meanAbs.toFixed(3)}/255`);

    // The start screen, painted by the page from the engine's own layout: the
    // title's Play button is where the layout says, with its label inked in.
    const frame0 = await canvasShot(page, "web-frame0");
    const ui0 = await evaluate("JSON.parse(new TextDecoder().decode(new Uint8Array(zigameCheck.game.abi.memory.buffer, zigameCheck.game.abi.zigame_web_ui() >>> 0, zigameCheck.game.abi.zigame_web_ui_len())))");
    const play = ui0.widgets.find((widget) => widget.kind === "button" && widget.text === "Play");
    let inked = 0;
    let covered = 0;
    let area = 0;
    if (play) {
      const [left, top, w, h] = play.rect.map(Math.round);
      for (let y = Math.max(0, top); y < Math.min(height, top + h); y++) {
        for (let x = Math.max(0, left); x < Math.min(width, left + w); x++) {
          const at = (y * width + x) * 4;
          area++;
          const shown = [frame0.pixels[at], frame0.pixels[at + 1], frame0.pixels[at + 2]];
          const under = [world0.pixels[at], world0.pixels[at + 1], world0.pixels[at + 2]];
          if (shown.some((value, channel) => Math.abs(value - under[channel]) > 24)) covered++;
          if (shown[0] > 200 && shown[1] > 200 && shown[2] > 200) inked++;
        }
      }
    }
    check("the title screen is painted over the world where the engine's layout puts it (the Play button covers its rectangle, its label is inked)",
      // Ink as a share of the button, not a count: 17 pixels at 400x300 and 93 at 800x600
      // are the same label (a fixed "> 20" failed the smaller window); none is ~0.
      play && covered / area > 0.9 && inked / area > 0.01,
      play ? `Play at [${play.rect.map((value) => value.toFixed(0))}]: ${((covered / area) * 100).toFixed(1)}% of it painted, ${inked} label pixels; ${ui0.widgets.length} widgets, ${ui0.labels.length} labels` : "no Play button in zigame_web_ui()");

    const codes = new Map();
    const codeFor = async (name) => {
      if (!codes.has(name)) codes.set(name, await evaluate(`zigameCheck.codeFor(${JSON.stringify(name)})`));
      const code = codes.get(name);
      if (!code) throw new Error(`no browser key is called "${name}"`);
      return code;
    };
    const feeder = rowFeeder(replay, {
      async key(name, down) {
        const event = keyEventFor(await codeFor(name));
        await page.send("Input.dispatchKeyEvent", { type: down ? "keyDown" : "keyUp", ...event });
      },
      pointer: (x, y, buttons) => evaluate(`zigameCheck.game.abi.zigame_web_pointer(${x}, ${y}, ${buttons})`),
      text: (typed) => evaluate(`zigameCheck.game.type(${JSON.stringify(typed)})`),
      resize: () => {},
    });
    const digests = [];
    const started = Date.now();
    let badSteps = null;
    for (let frame = 0; frame <= replay.last; frame += 1) {
      digests[frame] = await evaluate("zigameCheck.game.digest()");
      await feeder.apply(frame);
      const pad = feeder.padReport();
      const steps = await evaluate(`(${pad ? `zigameCheck.game.gamepad(0, ${JSON.stringify(pad)}), ` : ""}zigameCheck.game.frame(1000 / 60))`);
      if (steps !== 1 && badSteps === null) badSteps = `frame ${frame} ran ${steps} steps`;
    }
    const seconds = (Date.now() - started) / 1000;
    const final = await evaluate("zigameCheck.game.digest()");
    await canvasShot(page, "web-final");
    let diverged = null;
    for (let frame = 0; frame <= replay.last; frame++) {
      if (digests[frame] !== native.digests[frame]) {
        diverged = frame;
        break;
      }
    }
    check("every recorded frame is one 1/60 s step", badSteps === null, badSteps ?? "");
    check(`the digest of every frame in the browser equals native \`zigame run --replay --digest\` (${replay.last + 1} frames, keys typed as real keyboard events)`,
      diverged === null && final === native.final,
      diverged === null ? `${new Set(digests).size} distinct states; final ${final}; ${seconds.toFixed(1)} s in Chrome` : `frame ${diverged}: browser ${digests[diverged]}, native ${native.digests[diverged]}`);
    const uiFinal = await evaluate("JSON.parse(new TextDecoder().decode(new Uint8Array(zigameCheck.game.abi.memory.buffer, zigameCheck.game.abi.zigame_web_ui() >>> 0, zigameCheck.game.abi.zigame_web_ui_len())))");
    const texts = [...uiFinal.labels.map((label) => label.text), ...uiFinal.widgets.map((widget) => widget.text)].filter(Boolean);
    check("after Play the HUD is up and its bound text resolved (no title, a \"Pickups: n / 3\" line)",
      !uiFinal.widgets.some((widget) => widget.text === "Play") && texts.some((text) => /^Pickups: \d+ \/ 3$/.test(text)),
      texts.slice(0, 4).map((text) => JSON.stringify(text)).join(", "));
    const errors = await evaluate("zigameCheck.bridgeErrors()");
    check("the WebGPU bridge reported no error while the game drew every frame", errors.length === 0, errors.slice(0, 3).join(" | "));
  } finally {
    server.close();
    await browser.close();
  }
  finish();
}

main().catch((error) => {
  console.error(`web play check: ${error.stack || error.message}`);
  process.exit(2);
});
