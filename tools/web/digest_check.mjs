// Is the web build the same game? One command (docs/TESTING.md -> "The web
// build's digest check", docs/WEB.md):
//
//   node tools/web/digest_check.mjs --template top_down_2d --physics 2d
//   node tools/web/digest_check.mjs --project <dir> --replay <file.replay>
//        [--wasm zig-out/web/zigame.wasm] [--zigame zig-out/bin/zigame]
//        [--native <digests.txt>] [--wasi node|page] [--verbose]
//
// `--template` makes a fresh project from a template in a temp directory
// (`zigame new`), `--physics 2d` switches it to Box2D (`zigame physics set`;
// the web build has no Jolt), and the replay defaults to
// tools/web/fixtures/<template>.replay. `--wasi page` runs the module over the
// page's own in-memory WASI (web/zigame.js, the project read into memory)
// instead of Node's, which is how that file is tested outside a browser.
//
// Runs the recording natively (`zigame run <dir> --replay <file> --digest`,
// the replay op in a second Session) and through the wasm32-wasi module under
// Node, feeding every row through the page's ABI (`zigame_web_key`,
// `zigame_web_gamepad`, `zigame_web_pointer`) one 1/60 s frame at a time, and
// compares the state digest of every frame. Equal on every frame is the claim;
// the first frame that differs is the answer otherwise. Exit 0 equal, 1
// diverged, 2 could not run.
//
// The web game starts the way a page starts it: the project's default scene,
// playing, with its start screens up — so the recording should name that
// scene and list those screens in its header (`zigame run --record` writes
// both). Rows are raw input (keys, gamepad buttons and axes, the pointer); an
// `action` row has no browser equivalent and is refused.

import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import process from "node:process";
import { loadGame, note } from "./wasi_game.mjs";
import { defaultZigame, makeProject, nativeDigests, parseReplay, rowFeeder } from "./replay.mjs";

function fail(message) {
  note(`digest_check: ${message}`);
  process.exit(2);
}

const options = { wasm: "zig-out/web/zigame.wasm", zigame: defaultZigame, verbose: false, wasi: "node" };
const argv = process.argv.slice(2);
for (let index = 0; index < argv.length; index += 1) {
  const flag = argv[index];
  const value = () => argv[++index] ?? fail(`${flag} needs a value`);
  switch (flag) {
    case "--project": options.project = value(); break;
    case "--template": options.template = value(); break;
    case "--physics": options.physics = value(); break;
    case "--replay": options.replay = value(); break;
    case "--wasm": options.wasm = value(); break;
    case "--zigame": options.zigame = value(); break;
    case "--native": options.native = value(); break;
    case "--wasi": options.wasi = value(); break;
    case "--verbose": options.verbose = true; break;
    default: fail(`unknown argument ${flag}`);
  }
}

try {
  if (!options.project && options.template) {
    const made = makeProject({ zigame: options.zigame, template: options.template, physics: options.physics, replay: options.replay });
    options.project = made.project;
    options.replay = made.replay;
  }
} catch (error) {
  fail(error.message);
}
if (!options.project || !options.replay) fail("usage: --template <name> [--physics 2d] | --project <dir> --replay <file.replay> [--wasm …] [--zigame …] [--native …]");
const replayPath = path.isAbsolute(options.replay) ? options.replay : path.join(options.project, options.replay);
if (!existsSync(replayPath)) fail(`no replay at ${replayPath}`);

let replay;
let native;
try {
  replay = parseReplay(readFileSync(replayPath, "utf8"));
  native = nativeDigests({ zigame: options.zigame, project: options.project, replayPath, from: options.native });
} catch (error) {
  fail(error.message);
}

// ─── Web: the same rows through the ABI ─────────────────────────────────────

async function webDigests() {
  const [width, height] = replay.header.viewport ?? [1280, 720];
  let game;
  try {
    game = await loadGame({ wasm: options.wasm, project: options.project, width, height, wasi: options.wasi });
  } catch (error) {
    fail(`the web game: ${error.message}`);
  }
  let feeder;
  try {
    feeder = rowFeeder(replay, {
      key: (name, down) => game.key(name, down),
      pointer: (x, y, buttons) => game.pointer(x, y, buttons),
      text: (typed) => game.text(typed),
      resize: (w, h) => game.resize(w, h),
    });
  } catch (error) {
    fail(error.message);
  }
  const digests = [];
  const checkpoints = [];
  for (let frame = 0; frame <= replay.last; frame += 1) {
    const digest = game.digest();
    digests[frame] = digest;
    for (const expected of await feeder.apply(frame)) checkpoints.push({ frame, expected, got: digest });
    const pad = feeder.padReport();
    if (pad) game.gamepad(0, pad);
    const steps = game.frame(1000 / 60);
    if (steps !== 1) fail(`frame ${frame}: the web game ran ${steps} steps for one 1/60 s frame`);
  }
  return { digests, final: game.digest(), checkpoints };
}

// ─── Compare ────────────────────────────────────────────────────────────────

const web = await webDigests();
const frames = replay.last + 1;
if (native.digests.length < frames) fail(`the native run printed ${native.digests.length} digests for ${frames} frames`);

let diverged = null;
for (let frame = 0; frame < frames; frame += 1) {
  if (options.verbose) console.log(`${frame} ${web.digests[frame]} ${native.digests[frame]}${web.digests[frame] === native.digests[frame] ? "" : "  <- differs"}`);
  if (diverged === null && web.digests[frame] !== native.digests[frame]) diverged = frame;
}
for (const checkpoint of web.checkpoints) {
  if (checkpoint.expected !== checkpoint.got) console.log(`frame ${checkpoint.frame}: the recording's digest row says ${checkpoint.expected}, the web game has ${checkpoint.got}`);
}
const distinct = new Set(web.digests).size;
if (diverged === null && web.final === native.final) {
  console.log(`web == native: ${frames} frames of ${path.basename(replayPath)} (${replay.rows.length} rows, ${distinct} distinct states), every digest equal; final ${web.final}`);
  process.exit(0);
}
if (diverged === null) {
  console.log(`web != native: every frame equal but the final digest differs (web ${web.final}, native ${native.final})`);
} else {
  console.log(`web != native: frame ${diverged} of ${frames}: web ${web.digests[diverged]}, native ${native.digests[diverged]} (frame ${diverged - 1} was ${diverged > 0 ? web.digests[diverged - 1] : "-"} in both)`);
}
process.exit(1);
