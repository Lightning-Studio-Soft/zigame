// The web game's sound in a real browser, one command (docs/WEB.md -> "Sound"):
//
//   node tools/web/audio_check.mjs [--zigame zig-out/bin/zigame] [--wasm zig-out/web/zigame.wasm]
//                                  [--chrome <path>] [--out <dir>] [--seconds 3]
//
// 1. tone     a project that makes a steady sound — `zigame new --template empty`, a looping
//             440 Hz sine written to assets/tone.wav, one entity playing it (`zigame scene spawn`)
//             — packaged with `zigame build --web`, served, and played in headless Chrome: the
//             context waits for the player (the autoplay rule), a real key press (DevTools Input)
//             starts it, and over N seconds the worklet played blocks whose RMS is the tone's, with
//             the underruns counted and the lead the page kept read back;
// 2. digest   the same page driven frame by frame, once pulling the mix and once with `?audio=off`,
//             the same key typed in both: the same digest (pulling the mix never moves the game);
// 3. music    a looping 3 s Music track (Music always streams, a 1 s page at a time) played for
//             4 s is still sounding at the end: the pages after the first two were decoded;
// 4. silence  a project with no sound (the top-down template, the gate's site) plays silence —
//             blocks played, every sample zero — with no error.
//
// `soundChecks` is what tools/web/gate.mjs calls (phase 6); run alone, this builds the top-down
// site itself. It needs the engine's module: the stand-in has no sound.
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { repoRoot } from "./zig.mjs";
import { serveFolder, launchChrome } from "./chrome.mjs";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function run(file, argv) {
  return execFileSync(file, argv, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 << 20 });
}

/** A 16-bit PCM mono WAVE of `seconds` of a `frequency` Hz sine at `amplitude` (whole cycles: it loops cleanly). */
export function sineWav({ rate = 48000, seconds = 1, frequency = 440, amplitude = 0.5 } = {}) {
  const frames = Math.round(rate * seconds);
  const bytes = Buffer.alloc(44 + frames * 2);
  bytes.write("RIFF", 0);
  bytes.writeUInt32LE(36 + frames * 2, 4);
  bytes.write("WAVEfmt ", 8);
  bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20);
  bytes.writeUInt16LE(1, 22);
  bytes.writeUInt32LE(rate, 24);
  bytes.writeUInt32LE(rate * 2, 28);
  bytes.writeUInt16LE(2, 32);
  bytes.writeUInt16LE(16, 34);
  bytes.write("data", 36);
  bytes.writeUInt32LE(frames * 2, 40);
  for (let frame = 0; frame < frames; frame++) {
    bytes.writeInt16LE(Math.round(Math.sin((2 * Math.PI * frequency * frame) / rate) * amplitude * 32000), 44 + frame * 2);
  }
  return bytes;
}

/** The tone's RMS as the mix plays it: a flat mono source at volume 1 reaches both channels unchanged. */
export const toneRms = (0.5 * 32000) / 32768 / Math.SQRT2;

/**
 * A project made from the empty template with `assets/tone.wav` (`seconds` of the sine) and one
 * entity carrying `components`, packaged for the web under `outDir`: `{ project, root }` (root is
 * the web folder). Throws with the tool's words when a step fails.
 */
function buildSoundSite({ zigame, module, outDir, name, seconds, components }) {
  const project = path.join(outDir, name.toLowerCase());
  const site = path.join(outDir, `${name.toLowerCase()}-site`);
  fs.rmSync(project, { recursive: true, force: true });
  fs.rmSync(site, { recursive: true, force: true });
  run(zigame, ["new", project, "--template", "empty", "--name", name]);
  fs.mkdirSync(path.join(project, "assets"), { recursive: true });
  fs.writeFileSync(path.join(project, "assets", "tone.wav"), sineWav({ seconds }));
  run(zigame, ["scene", project, "spawn", name, JSON.stringify(components)]);
  run(zigame, ["build", project, "--web", "--wasm", module, "--out", site]);
  return { project, root: path.join(site, `${name}-web`) };
}

/**
 * The tone project: a 1 s sine looping on a decoded `AudioSource`. A Spinner too, so the digest
 * moves every step once Play is pressed: the with/without-sound comparison then covers a game that
 * changes, not a still one.
 */
export function buildToneSite({ zigame, module, outDir }) {
  const tone = { Transform: {}, Spinner: { degrees_per_second: 90 }, AudioSource: { clip: "assets/tone.wav", looping: true, play_on_start: true } };
  return buildSoundSite({ zigame, module, outDir, name: "Tone", seconds: 1, components: tone });
}

/**
 * The music project: the same sine, 3 s long, as a looping `Music` track — which always STREAMS,
 * a page (1 s) of decoded audio at a time — so playing it for 4 s needs pages decoded after the
 * two a stream starts with (the web build's miniaudio has no job thread to decode them).
 */
export function buildMusicSite({ zigame, module, outDir }) {
  const music = { Music: { track: "assets/tone.wav", volume: 1, fade_in: 0, fade_out: 0, looping: true } };
  return buildSoundSite({ zigame, module, outDir, name: "Music", seconds: 3, components: music });
}

/** Open `url` (a built web folder's index.html, with `query`) and wait for the game to run. */
async function open(chrome, url, query, want) {
  await chrome.navigate(`${url}index.html${query}`);
  const state = await chrome.until("globalThis.zigame && globalThis.zigame.state !== 'loading' && globalThis.zigame.state", "the game to start", 60000);
  if (state !== want) throw new Error(`the page is ${state}, not ${want}: ${await chrome.evaluate("globalThis.zigame.error")}`);
}

/** The page's sound as numbers: the context, what the page pulled, the worklet's last report. */
const soundState = `(() => { const a = globalThis.zigame.audio; if (!a) return null;
  return { state: a.state, rate: a.rate, stats: { ...a.stats }, report: a.report ? { ...a.report } : null, errors: globalThis.zigame.bridge.errors.length }; })()`;

/**
 * Play the page at `url` for `seconds` of real time: the context must wait for a gesture, a real key
 * press starts it, then the worklet's numbers are read. Returns `{ before, started, after, seconds }`.
 */
export async function measureSound(chrome, url, { seconds = 3, key = "KeyX" } = {}) {
  await open(chrome, url, "?saves=off", "running");
  await sleep(300);
  const before = await chrome.evaluate(soundState);
  await chrome.key("down", key);
  await chrome.key("up", key);
  // Started = the worklet has its first block (it reports from its first quantum, before any).
  const started = await chrome.until(`globalThis.zigame.audio && globalThis.zigame.audio.state === 'running' && globalThis.zigame.audio.report !== null && globalThis.zigame.audio.report.received > 0`, "the sound to start after a key press", 10000)
    .then(() => true, () => false);
  const mark = await chrome.evaluate(soundState);
  await sleep(seconds * 1000);
  const after = await chrome.evaluate(soundState);
  return { before, started, mark, after, seconds };
}

/**
 * Drive the page frame by frame (the audio clock running between frames) and answer the digest:
 * Enter (the title's Play, and the gesture that starts the sound) before the first frame.
 */
async function drivenDigest(chrome, url, { sound, frames = 90, key = "Enter" }) {
  await open(chrome, url, `?drive=manual&saves=off${sound ? "" : "&audio=off"}`, "ready");
  const first = await chrome.evaluate("zigame.digest()");
  await chrome.key("down", key);
  await chrome.key("up", key);
  if (sound) await chrome.until("globalThis.zigame.audio && globalThis.zigame.audio.state === 'running'", "the sound to start", 10000);
  for (let frame = 0; frame < frames; frame++) {
    await chrome.evaluate("zigame.frame(1000 / 60)");
    await sleep(12);
  }
  return chrome.evaluate(`({ first: ${JSON.stringify(first)}, digest: zigame.digest(), frames: zigame.frameCount(), audio: ${soundState} })`);
}

const describe = (numbers) => {
  const report = numbers?.report;
  if (!report) return "no report from the worklet";
  return `${report.received} blocks received, ${report.played} played, ${report.frames} frames (${(report.frames / numbers.rate).toFixed(2)} s), `
    + `rms ${report.rmsPlayed.toFixed(4)}, peak ${report.peak.toFixed(3)}, ${report.underruns} underruns, ${report.silent} frames of silence, `
    + `lead ${((report.queued / numbers.rate) * 1000).toFixed(0)} ms, ${numbers.rate} Hz`;
};

/**
 * The sound checks, over a browser the caller launched: the tone project (built here from
 * `zigame` and the `module`), and the silent page at `silentUrl` when given. `check(name, ok,
 * detail)` records each. Returns the numbers.
 */
export async function soundChecks({ chrome, check, zigame, module, outDir, silentUrl = null, seconds = 3 }) {
  const numbers = {};
  let tone;
  try {
    tone = buildToneSite({ zigame, module, outDir });
  } catch (error) {
    check("sound: the tone project builds for the web", false, `${error.stdout ?? ""}${error.stderr ?? error.message}`.trim().slice(0, 800));
    return numbers;
  }
  const server = await serveFolder(tone.root);
  try {
    const played = await measureSound(chrome, server.url, { seconds });
    numbers.tone = played;
    const { before, after } = played;
    check("sound: before the player does anything the context waits and nothing is pulled (the autoplay rule)",
      before !== null && before.state === "suspended" && before.stats.frames === 0, before ? `${before.state}, ${before.stats.frames} frames pulled` : "no sound on the page");
    check(`sound: a real key press starts it (${chrome.keyVia ?? "DevTools Input.dispatchKeyEvent"})`, played.started, after ? after.state : "no sound on the page");
    const report = after?.report;
    const heard = report !== null && report !== undefined;
    const playedSeconds = heard ? (report.frames - (played.mark?.report?.frames ?? 0)) / after.rate : 0;
    check(`sound: over ${seconds} s the worklet played the tone's blocks, at its loudness (rms within 10 % of ${toneRms.toFixed(3)})`,
      heard && playedSeconds > seconds * 0.9 && Math.abs(report.rmsPlayed - toneRms) < toneRms * 0.1, `${playedSeconds.toFixed(2)} s of it in the window; ${describe(after)}`);
    const quanta = heard ? (report.frames + report.silent) / 128 : 0;
    check("sound: the lead held — no more than 1 % of render quanta ran dry, and the page never ran ahead (queue under 150 ms)",
      heard && report.underruns <= quanta * 0.01 && report.queued / after.rate < 0.15, heard ? `${report.underruns} underruns in ${quanta.toFixed(0)} quanta; ${after.stats.blocks} blocks posted, ${after.stats.pulls} pulls` : "");
    check("sound: no WebGPU error while it played", after && after.errors === 0);

    const withSound = await drivenDigest(chrome, server.url, { sound: true });
    const without = await drivenDigest(chrome, server.url, { sound: false });
    numbers.digest = { withSound, without };
    check("sound: pulling the mix never moves the game — the same frames and key give the same digest with and without sound (and the game moved)",
      withSound.digest === without.digest && withSound.frames === without.frames && withSound.digest !== withSound.first
        && withSound.audio?.stats.frames > 0 && withSound.audio?.report?.rmsPlayed > toneRms * 0.9 && without.audio === null,
      `${withSound.first} -> ${withSound.digest} (sound: ${withSound.audio?.stats.frames ?? 0} frames pulled in ${withSound.audio?.stats.blocks ?? 0} blocks, rms ${withSound.audio?.report?.rmsPlayed?.toFixed(4)}) / ${without.digest} (audio=off) after ${withSound.frames} steps`);
  } catch (error) {
    check("sound: the tone checks ran to the end", false, error.stack || error.message);
  } finally {
    await server.close();
  }

  let music = null;
  try {
    music = buildMusicSite({ zigame, module, outDir });
  } catch (error) {
    check("sound: the music project builds for the web", false, `${error.stdout ?? ""}${error.stderr ?? error.message}`.trim().slice(0, 800));
  }
  if (music) {
    const musicServer = await serveFolder(music.root);
    try {
      // Enter: the title's Play — a Music track fades in with the world, which the title pauses.
      const streamed = await measureSound(chrome, musicServer.url, { seconds: 4, key: "Enter" });
      numbers.music = streamed;
      const report = streamed.after?.report;
      check("sound: a streamed Music track keeps playing past its first pages (4 s of a 3 s looping track at its loudness, still sounding at the end)",
        streamed.started && report && Math.abs(report.rmsPlayed - toneRms) < toneRms * 0.1 && report.rms > toneRms * 0.8,
        report ? `last window rms ${report.rms.toFixed(4)}; ${describe(streamed.after)}` : "no report from the worklet");
    } catch (error) {
      check("sound: the music checks ran to the end", false, error.stack || error.message);
    } finally {
      await musicServer.close();
    }
  }

  if (silentUrl) {
    try {
      const quiet = await measureSound(chrome, silentUrl, { seconds: 2 });
      numbers.silent = quiet;
      const report = quiet.after?.report;
      check("sound: a game with no sound plays silence — blocks played, every sample zero — with no error",
        quiet.started && report && report.frames > 0 && report.peak === 0 && report.rmsPlayed === 0 && quiet.after.errors === 0, describe(quiet.after));
    } catch (error) {
      check("sound: the silent page ran", false, error.stack || error.message);
    }
  }
  return numbers;
}

// ---- alone ----------------------------------------------------------------------------------------
async function main() {
  const args = process.argv.slice(2);
  const option = (name, fallback) => {
    const at = args.indexOf(name);
    return at >= 0 ? args[at + 1] : fallback;
  };
  const exe = process.platform === "win32" ? "zigame.exe" : "zigame";
  const zigame = path.resolve(option("--zigame", path.join(repoRoot, "zig-out", "bin", exe)));
  const module = path.resolve(option("--wasm", path.join(repoRoot, "zig-out", "web", "zigame.wasm")));
  const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-audio-check")));
  const seconds = Number(option("--seconds", "3"));
  for (const [what, file] of [["zigame", zigame], ["the web game module (`zig build web`)", module]]) {
    if (!fs.existsSync(file)) {
      console.error(`audio check: no ${what} at ${file}`);
      process.exit(1);
    }
  }
  fs.mkdirSync(outDir, { recursive: true });
  const checks = [];
  const check = (name, ok, detail = "") => {
    checks.push({ name, ok: Boolean(ok), detail: String(detail) });
    console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
  };
  // The silent page: the unmodified top-down template, as the gate builds it.
  const silentProject = path.join(outDir, "top_down");
  const silentSite = path.join(outDir, "top-down-site");
  fs.rmSync(silentProject, { recursive: true, force: true });
  fs.rmSync(silentSite, { recursive: true, force: true });
  run(zigame, ["new", silentProject, "--template", "top_down_2d", "--name", "Top Down"]);
  run(zigame, ["build", silentProject, "--web", "--wasm", module, "--out", silentSite]);
  const silentServer = await serveFolder(path.join(silentSite, "Top Down-web"));
  const chrome = await launchChrome({ chrome: option("--chrome"), width: 640, height: 400, scale: 1 });
  let numbers = {};
  try {
    numbers = await soundChecks({ chrome, check, zigame, module, outDir, silentUrl: silentServer.url, seconds });
  } finally {
    numbers.console = chrome.console.slice(0, 100);
    await chrome.close();
    await silentServer.close();
  }
  fs.writeFileSync(path.join(outDir, "result.json"), JSON.stringify({ ...numbers, checks }, null, 2));
  const failed = checks.filter((item) => !item.ok);
  console.log(`\naudio check: ${checks.length - failed.length}/${checks.length} passed; numbers in ${path.relative(repoRoot, path.join(outDir, "result.json"))}`);
  process.exit(failed.length === 0 ? 0 : 1);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    console.error(`audio check: ${error.stack || error.message}`);
    process.exit(1);
  });
}
