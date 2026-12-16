// Does a project's own Zig run in the browser? One command (D30 (9), docs/WEB.md ->
// "Native code"), offline:
//
//   node tools/web/native_check.mjs [--zigame zig-out/bin/zigame] [--wasm zig-out/web/zigame.wasm]
//        [--chrome <path>] [--no-browser] [--out .zig-cache/web-native-check]
//
//   unshare -rn bash -c 'ip link set lo up && exec unshare --user --map-user=1000 --map-group=100 \
//     node tools/web/native_check.mjs --chrome <chromium>'
//
// 1. makes the top-down template on Box2D (`zigame new`, in the web tools' own user files),
//    gives it the example's src/root.zig (the `Wobble` component and its system, the file
//    the native tests build) and a "Buoy" with a Wobble in scenes/main.json;
// 2. `zigame build --web` links src/ into the module with the engine archive beside
//    --wasm (`zig build web` installs both): the module the build wrote is the one checked;
// 3. the template's recording, played natively (`zigame run --replay --digest`) and through
//    that module under Node's WASI (`digest_check.mjs`): every frame's digest equal;
// 4. the controls: the same project with its system taken out (`systems = .{}`) parts from
//    those digests where the Buoy would move, not at frame 0, and the engine's own module
//    (no project code) does not play it;
// 5. unless --no-browser, the linked module in the real page in headless Chrome
//    (`play_check.mjs`: frame 0 against `zigame screenshot`, every digest, no WebGPU error).
//
// The project is trusted for these runs only (ZIGAME_TRUST=1, the store in
// .zig-cache/web-user/, never the person's own): native code builds only for a trusted
// project, in the browser build as on the desktop. Exit 0 passed, 1 a check failed,
// 2 could not run.

import fs from "node:fs";
import path from "node:path";
import process from "node:process";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { defaultZigame, makeProject, nativeDigests } from "./replay.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..", "..");
const args = process.argv.slice(2);
const option = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
const zigame = path.resolve(option("--zigame", defaultZigame));
const engineModule = path.resolve(option("--wasm", path.join(repoRoot, "zig-out", "web", "zigame.wasm")));
const chrome = option("--chrome", null);
const browser = !args.includes("--no-browser");
const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-native-check")));
// The example the native tests build (src/native/native_build_tests.zig -> example_source).
const exampleSource = path.join(repoRoot, "src", "native", "example", "root.zig");
const buoy = { Transform: { position: [3, 1, 2], scale: [0.6, 0.6, 0.6] }, MeshRenderer: { mesh: "sphere", material: "blue" }, Wobble: { amplitude: 0.75, frequency: 0.5 } };
// Every zigame this check starts answers the trust question yes, for this run only.
process.env.ZIGAME_TRUST = "1";
const env = process.env;

const checks = [];
function check(name, ok, detail = "") {
  checks.push({ name, ok: Boolean(ok) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}
function cannot(message) {
  console.error(`native_check: ${message}`);
  process.exit(2);
}
function run(command, argv, options = {}) {
  return spawnSync(command, argv, { encoding: "utf8", env, maxBuffer: 64 * 1024 * 1024, ...options });
}
function lastLines(text, count = 3) {
  return (text ?? "").trim().split("\n").filter((line) => !line.startsWith("info(")).slice(-count).join(" | ");
}

if (!fs.existsSync(zigame)) cannot(`no zigame at ${zigame}: build it with \`tools/zig build\``);
if (!fs.existsSync(engineModule)) cannot(`no web game module at ${engineModule}: build it with \`tools/zig build web\``);
fs.rmSync(outDir, { recursive: true, force: true });
fs.mkdirSync(outDir, { recursive: true });

// 1. The project: the template, the example's Zig, a Buoy that wobbles.
let made;
try {
  made = makeProject({ zigame, template: "top_down_2d", physics: "2d" });
} catch (error) {
  cannot(error.message);
}
const { project, replay } = made;
fs.mkdirSync(path.join(project, "src"), { recursive: true });
fs.copyFileSync(exampleSource, path.join(project, "src", "root.zig"));
const spawned = run(zigame, ["scene", project, "spawn", "Buoy", JSON.stringify(buoy)]);
if (spawned.status !== 0) cannot(`spawning the Buoy failed (the native build?): ${lastLines(spawned.stdout + spawned.stderr)}`);
console.log(`project: ${project} (src/root.zig: Wobble; "Buoy" wobbles)`);

// 2. The browser build links src/.
const built = run(zigame, ["build", project, "--web", "--wasm", engineModule, "--out", path.join(outDir, "build")]);
const builtText = `${built.stdout}${built.stderr}`;
const into = /built .* for the browser into (.+)$/m.exec(builtText);
check("`zigame build --web` links the project's src/root.zig into the module with the engine archive", built.status === 0 && into && /src\/root\.zig linked/.test(builtText), built.status === 0 ? (builtText.split("\n").find((line) => line.includes("linked")) ?? "").trim() : lastLines(builtText));
if (!into) finish();
const linked = path.join(into[1].trim(), "zigame.wasm");

// 3. Native digests against the linked module, frame for frame.
const digest = (module) => run(process.execPath, [path.join(here, "digest_check.mjs"), "--project", project, "--replay", replay, "--wasm", module, "--zigame", zigame]);
const equal = digest(linked);
check("every frame's digest through the linked module equals the native run's (Node's WASI)", equal.status === 0, lastLines(equal.stdout, 1));

// 4. The controls: the project's system is what those digests hold. The same project
// and scene with the system taken out (`systems = .{}`, the same component and data)
// parts from them once the Buoy would have moved, not before; and without the
// project's code the game does not start.
const sameScene = "with the system taken out (same component, same scene) the game parts from those digests where the Buoy would move, not at frame 0";
try {
  const replayPath = path.isAbsolute(replay) ? replay : path.join(project, replay);
  const still = path.join(outDir, "still");
  fs.cpSync(project, still, { recursive: true, filter: (source) => !source.includes(`${path.sep}.zigame${path.sep}`) });
  const rootPath = path.join(still, "src", "root.zig");
  const source = fs.readFileSync(rootPath, "utf8");
  const declared = 'pub const systems = .{zigame.system("wobble", wobble)};';
  if (!source.includes(declared)) throw new Error(`the example no longer declares \`${declared}\``);
  fs.writeFileSync(rootPath, source.replace(declared, "pub const systems = .{};"));
  const moving = nativeDigests({ zigame, project, replayPath });
  const held = nativeDigests({ zigame, project: still, replayPath });
  const parts = moving.digests.findIndex((value, frame) => value !== held.digests[frame]);
  check(sameScene, parts > 0, parts >= 0 ? `first at frame ${parts} of ${moving.digests.length}` : "every frame equal");
} catch (error) {
  check(sameScene, false, error.message);
}
const control = digest(engineModule);
check("the engine's own module, with no project code, does not play this project", control.status !== 0 && control.status !== null, lastLines(`${control.stdout}${control.stderr}`, 1));

// 5. The real page in headless Chrome.
if (browser) {
  const playArgs = [path.join(here, "play_check.mjs"), "--project", project, "--replay", replay, "--wasm", linked, "--zigame", zigame, "--out", path.join(outDir, "play")];
  if (chrome) playArgs.push("--chrome", chrome);
  const played = run(process.execPath, playArgs, { stdio: ["ignore", "pipe", "pipe"] });
  fs.writeFileSync(path.join(outDir, "play_check.log"), `${played.stdout}${played.stderr}`);
  check("the page in headless Chrome plays the linked module: every play check passes", played.status === 0, lastLines(played.stdout, 1));
}
finish();

function finish() {
  const failed = checks.filter((item) => !item.ok);
  console.log(`\nnative check: ${checks.length - failed.length}/${checks.length} passed; logs in ${path.relative(repoRoot, outDir) || outDir}`);
  process.exit(failed.length === 0 ? 0 : 1);
}
