// The WebGPU bridge's check, one command (docs/WEB.md -> "The WebGPU bridge"):
//
//   node tools/web/check.mjs [--zigame zig-out/bin/zigame] [--chrome <path>] [--out <dir>]
//   node tools/web/check.mjs --no-browser      1 and 2 alone: no Chrome, no graphics card and no zigame
//
//  1. layout   src/web/wgpu.zig and web/wgpu-layout.js are what the pinned headers give
//              (tools/web/gen-wgpu.mjs --check), and the wasm32 layout tests pass under Node
//  2. imports  every wgpu* import of the test programs, and every wgpu* call in src/gpu,
//              src/runtime, src/platform, src/assets and dvui's wgpu backend, is implemented by
//              web/zigame-webgpu.js with the import's own arity (all 228 checked through
//              src/web/wgpu_imports_probe.zig)
//  3. native   `zigame screenshot` of the top-down template (its HUD and screens removed) —
//              gpu/headless.zig, the reference picture
//  4. browser  headless Chrome with WebGPU runs tools/web/gpu-check/: test (a) clears, draws,
//              uploads and samples, computes, maps, pops an error scope and draws into the canvas
//              through the bridge; test (b) is the engine's WorldRenderer on the same scene, at
//              the target's size and at half its side (`rendering.resolution`); the page's
//              pixels come back here and are compared with the native pictures
//  5. light    the same for a courtyard with its light bounced, a still: the shaders that trace rays
//
// Captures land in --out (default .zig-cache/web-gpu-check/): smoke-*.png, web-render.png,
// native.png, render-diff.png (|web - native| x 8), the same three of the smaller scene
// (*-scaled.png), web-surface.png and page.png (the page as a person sees it); native-light.png,
// web-light.png and light-diff.png are the courtyard. The compilers are called directly
// (tools/web/zig.mjs), never the build runner.
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn, execFileSync } from "node:child_process";
import { repoRoot, zig } from "./zig.mjs";
import { zigTestWasi } from "./zig-test-wasi.mjs";
import { readWasm } from "./wasm-imports.mjs";
import { encodePng, decodePng } from "./png.mjs";
import { gpuSwitches } from "./chrome.mjs";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : fallback;
};
const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-gpu-check")));
const size = { width: 400, height: 300 };
/** The side of the smaller scene's picture against the target's. */
const scale = 0.5;
// Native vs browser, same GPU, same shaders: different compilers (naga vs Tint) and drivers
// paths may round a last bit differently, nothing more.
const tolerance = { meanAbs: 1.0, over8Percent: 0.5 };

const checks = [];
function check(name, ok, detail = "") {
  checks.push({ name, ok: Boolean(ok), detail: String(detail) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}

// ---- 1. layout ---------------------------------------------------------------------------------
function layoutChecks() {
  try {
    const text = execFileSync(process.execPath, ["--no-warnings", path.join(repoRoot, "tools", "web", "gen-wgpu.mjs"), "--check"], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    check("layout: src/web/wgpu.zig and web/wgpu-layout.js are current", true, text.trim());
  } catch (error) {
    check("layout: src/web/wgpu.zig and web/wgpu-layout.js are current", false, (error.stderr || error.message).trim());
  }
}

async function wasmUnitTests() {
  const result = await zigTestWasi("src/web/wgpu_layout.zig");
  const summary = result.output.split("\n").filter((line) => /passed|failed|FAIL/.test(line)).join("; ");
  check("layout: the wasm32 layout tests pass under Node's WASI", result.ok, summary || result.output.slice(0, 400));
}

// ---- 2. programs and imports ----------------------------------------------------------------
function build() {
  const common = ["-target", "wasm32-wasi", "-OReleaseSmall", "-fno-entry", "-rdynamic", "--export-table", "--cache-dir", path.join(repoRoot, ".zig-cache")];
  const small = (name) => zig(["build-exe", ...common, "--dep", "wgpu", `-Mroot=src/web/${name}.zig`, "-Mwgpu=src/web/wgpu.zig", `-femit-bin=${path.join(outDir, `${name}.wasm`)}`]);
  small("wgpu_smoke");
  small("wgpu_imports_probe");
  zig(["build-exe", ...common, "--dep", "zigame", "--dep", "wgpu", "-Mroot=src/web/wgpu_render_check.zig",
    "--dep", "zmath", "--dep", "wgpu", "--dep", "shader_build", "--dep", "scripting_reference", "--dep", "testing_reference", "--dep", "project_format_doc", "-Mzigame=src/engine.zig",
    "--dep", "zmath_options", "-Mzmath=vendor/zmath/src/root.zig", "-Mzmath_options=tools/web/zmath_options.zig", "-Mshader_build=tools/web/shader_build.zig", "-Mwgpu=src/web/wgpu.zig",
    "-Mscripting_reference=docs/SCRIPTING.md", "-Mtesting_reference=docs/TESTING.md", "-Mproject_format_doc=docs/PROJECT_FORMAT.md",
    `-femit-bin=${path.join(outDir, "wgpu_render_check.wasm")}`]);
  for (const name of ["wgpu_smoke", "wgpu_imports_probe", "wgpu_render_check"]) {
    console.log(`     built ${name}.wasm (${fs.statSync(path.join(outDir, `${name}.wasm`)).size} bytes)`);
  }
}

/** A build.zig.zon dependency's pinned hash. */
function pinnedHash(zonFile, name) {
  const match = fs.readFileSync(zonFile, "utf8").match(new RegExp(`\\.${name}\\s*=\\s*\\.\\{[^}]*?\\.hash\\s*=\\s*"([^"]+)"`, "s"));
  if (!match) throw new Error(`no .${name} hash in ${zonFile}`);
  return match[1];
}

/**
 * What only a native build calls, behind `builtin.cpu.arch != .wasm32`: the GPU's clock and counters
 * (`gpu/passes.zig`) and a submission with an index (`gpu/submit.zig`). A program that did call one
 * in a browser fails the check of its own imports.
 */
const nativeOnly = new Set([
  "wgpuRenderPassEncoderBeginPipelineStatisticsQuery", "wgpuRenderPassEncoderEndPipelineStatisticsQuery",
  "wgpuCommandEncoderWriteTimestamp", "wgpuQueueGetTimestampPeriod", "wgpuDeviceCreateQuerySet", "wgpuQuerySetRelease",
  "wgpuCommandEncoderResolveQuerySet", "wgpuQueueSubmitForIndex",
]);

/** Every `wgpu.wgpuX` the engine and dvui's wgpu render backend call in a browser (the brief's grep). */
function engineCalls() {
  const files = [];
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (entry.name.endsWith(".zig")) files.push(full);
    }
  };
  for (const dir of ["gpu", "runtime", "platform", "assets"]) walk(path.join(repoRoot, "src", dir));
  const pkg = path.join(repoRoot, "zig-pkg");
  const dvuiDs = pinnedHash(path.join(repoRoot, "build.zig.zon"), "dvui_ds");
  const dvui = pinnedHash(path.join(pkg, dvuiDs, "build.zig.zon"), "dvui");
  files.push(path.join(pkg, dvui, "src", "backends", "render", "wgpu.zig"));
  const names = new Set();
  for (const file of files) for (const match of fs.readFileSync(file, "utf8").matchAll(/\bwgpu\.(wgpu[A-Z][A-Za-z]+)/g)) names.add(match[1]);
  return new Set([...names].filter((name) => !nativeOnly.has(name)));
}

async function importChecks() {
  const { createWebGpuBridge } = await import(new URL("../../web/zigame-webgpu.js", import.meta.url));
  const bridge = createWebGpuBridge({ adapter: {}, device: { addEventListener() {} } });
  const probe = readWasm(path.join(outDir, "wgpu_imports_probe.wasm")).imports.filter((entry) => entry.module === "wgpu");
  const wrongArity = [];
  const notBigInt = [];
  for (const entry of probe) {
    if (!bridge.implemented.has(entry.name)) continue;
    const fn = bridge.imports[entry.name];
    if (fn.length !== entry.params.length) wrongArity.push(`${entry.name} takes ${fn.length}, the import passes ${entry.params.length}`);
    if (entry.results[0] === "i64" && !/future\(\)|BigInt\(/.test(fn.toString())) notBigInt.push(entry.name);
  }
  const implementedCount = probe.filter((entry) => bridge.implemented.has(entry.name)).length;
  check("imports: every implemented function takes exactly the parameters its wasm import passes", wrongArity.length === 0,
    wrongArity.length ? wrongArity.join("; ") : `${implementedCount} of the module's ${probe.length} functions implemented`);
  check("imports: every function returning a wasm i64 returns a BigInt", notBigInt.length === 0, notBigInt.join(", "));
  const strays = [...bridge.implemented].filter((name) => !probe.some((entry) => entry.name === name));
  check("imports: the bridge implements nothing the module does not declare", strays.length === 0, strays.join(", "));
  for (const program of ["wgpu_smoke", "wgpu_render_check"]) {
    const wanted = readWasm(path.join(outDir, `${program}.wasm`)).imports.filter((entry) => entry.module === "wgpu");
    const lacking = wanted.filter((entry) => !bridge.implemented.has(entry.name)).map((entry) => entry.name);
    check(`imports: ${program}.wasm's ${wanted.length} wgpu imports are all implemented`, lacking.length === 0, lacking.join(", "));
  }
  const calls = engineCalls();
  const lacking = [...calls].filter((name) => !bridge.implemented.has(name));
  check(`imports: all ${calls.size} wgpu functions the engine and dvui's backend call are implemented`, lacking.length === 0, lacking.join(", "));

  // A uint64_t PARAMETER reaches JS as wasm's i64: a SIGNED BigInt. WGPU_WHOLE_SIZE (2^64-1)
  // is therefore -1n, and must still mean "the rest of the buffer" (the first browser run
  // handed WebGPU -1: "Value is outside the 'unsigned long long' value range").
  const recorded = [];
  const pass = bridge.handleFor({ setVertexBuffer: (...values) => recorded.push(values), setIndexBuffer: (...values) => recorded.push(values) }, "renderPassEncoder");
  const buffer = bridge.handleFor({ size: 64 }, "buffer");
  bridge.imports.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, buffer, 16n, -1n);
  bridge.imports.wgpuRenderPassEncoderSetIndexBuffer(pass, buffer, all.WGPUIndexFormat_Uint16, 0n, -1n);
  const [vertexCall, indexCall] = recorded;
  check("imports: WGPU_WHOLE_SIZE passed as wasm's signed -1n means the whole buffer, an offset stays an offset",
    vertexCall[2] === 16 && vertexCall[3] === undefined && indexCall[1] === "uint16" && indexCall[3] === undefined,
    `setVertexBuffer(${vertexCall.slice(2).join(", ")}), setIndexBuffer(${indexCall.slice(1).join(", ")})`);
}

const all = (await import(new URL("../../web/wgpu-layout.js", import.meta.url))).constants;

// ---- 3. native reference ------------------------------------------------------------------------
function zigameBinary() {
  const given = option("--zigame");
  if (given) return path.resolve(given);
  const exe = path.join(repoRoot, "zig-out", "bin", process.platform === "win32" ? "zigame.exe" : "zigame");
  return exe;
}

/**
 * The top-down template with its HUD `Label`s, `Screens` and `Script`s taken out: the world alone.
 * The scripts matter since the templates' behaviours became packages: a `Script` now stores
 * its package's field values, which only a registry that read the scripts knows, and the bare
 * registry this check's wasm program uses refused the whole scene (0 entities). A still frame
 * draws no script anyway.
 */
function prepareProject() {
  const project = path.join(outDir, "top_down");
  fs.rmSync(project, { recursive: true, force: true });
  fs.cpSync(path.join(repoRoot, "src", "templates", "top_down_2d"), project, { recursive: true });
  const scenePath = path.join(project, "scenes", "main.json");
  const scene = JSON.parse(fs.readFileSync(scenePath, "utf8"));
  for (const entity of scene.entities) {
    delete entity.components.Label;
    delete entity.components.Screens;
    delete entity.components.Script;
  }
  const text = `${JSON.stringify(scene, null, 2)}\n`;
  fs.writeFileSync(scenePath, text);
  fs.writeFileSync(path.join(outDir, "scene.json"), text);
  return { project, entities: scene.entities.length };
}

/** The project with its scene drawn at `scale`, as a person writes it into project.json. */
function drawSmaller(project) {
  const file = path.join(project, "project.json");
  const manifest = JSON.parse(fs.readFileSync(file, "utf8"));
  fs.writeFileSync(file, `${JSON.stringify({ ...manifest, rendering: { resolution: { scale } } }, null, 2)}\n`);
}

/**
 * A wall across the view, 2,400 boxes on the ground behind it and a row of them before it: most of
 * the scene is hidden, and nothing says so but the wall itself. Written beside the other scene.
 */
function prepareWall() {
  const entities = [];
  const place = (name, components) => entities.push({ id: entities.length, name, parent: null, components });
  const still = (position, scale) => ({ position, rotation: [0, 0, 0, 1], scale });
  place("Camera", { Transform: still([0, 3, 13], [1, 1, 1]), Camera: { mode: "perspective", fov: 60, near: 0.1, far: 200, active: true } });
  place("Sun", { Transform: { position: [0, 10, 0], rotation: [-0.4, 0.3, 0.1, 0.86] }, Light: { kind: "directional", color: [1, 0.95, 0.85, 1], intensity: 2, cast_shadows: true } });
  place("Ground", { Transform: still([0, 0, -20], [120, 1, 120]), MeshRenderer: { mesh: "plane", material: "#7d8a6a" } });
  place("Wall", { Transform: still([0, 4, 0], [15, 8, 0.6]), MeshRenderer: { mesh: "cube", material: "#b0674a" } });
  const colours = ["#d9b44a", "#4a7fd9", "#c95f8a", "#58b07a"];
  for (let row = 0; row < 40; row++) for (let column = 0; column < 60; column++) {
    const height = 0.5 + ((row * 7 + column * 13) % 10) * 0.12;
    place(`Box ${row} ${column}`, {
      Transform: still([(column - 29.5) * 1.2, height / 2, -3 - row * 1.2], [0.7, height, 0.7]),
      MeshRenderer: { mesh: "cube", material: colours[(row + column) % colours.length] },
    });
  }
  for (let column = 0; column < 9; column++) {
    place(`Ball ${column}`, { Transform: still([(column - 4) * 1.6, 0.5, 4], [1, 1, 1]), MeshRenderer: { mesh: "sphere", material: colours[column % colours.length] } });
  }
  fs.writeFileSync(path.join(outDir, "wall.json"), JSON.stringify({ zigame_scene: 1, entities }));
  return entities.length;
}

function nativeReference(project, name = "native") {
  const binary = zigameBinary();
  if (!fs.existsSync(binary)) {
    check("native: zigame screenshot of the same scene", false, `no ${binary} (build it, or pass --zigame)`);
    return null;
  }
  const out = path.join(outDir, `${name}.png`);
  fs.rmSync(out, { force: true });
  try {
    execFileSync(binary, ["screenshot", project, "--camera", "game", "--size", `${size.width}x${size.height}`, "--out", out], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  } catch (error) {
    check("native: zigame screenshot of the same scene", false, (error.stderr || error.message).trim().slice(0, 600));
    return null;
  }
  const image = decodePng(fs.readFileSync(out));
  check("native: zigame screenshot of the same scene", image.width === size.width && image.height === size.height, `${image.width}x${image.height} -> ${path.relative(repoRoot, out)}`);
  return image;
}

/**
 * The courtyard of tests/light, its light bounced. Its two textures are taken out: the page has no
 * files to read them from.
 */
function prepareLight() {
  const project = path.join(outDir, "light");
  fs.rmSync(project, { recursive: true, force: true });
  fs.cpSync(path.join(repoRoot, "tests", "light", "courtyard"), project, { recursive: true });
  const scenePath = path.join(project, "scenes", "main.json");
  const scene = JSON.parse(fs.readFileSync(scenePath, "utf8"));
  for (const entity of scene.entities) delete entity.components.Material?.base_color_texture;
  const text = `${JSON.stringify(scene, null, 2)}\n`;
  fs.writeFileSync(scenePath, text);
  fs.writeFileSync(path.join(outDir, "light.json"), text);
  return project;
}

// ---- 4. browser ----------------------------------------------------------------------------------
function chromePath() {
  const given = option("--chrome", process.env.CHROME);
  if (given) return given;
  const candidates = process.platform === "win32"
    ? ["C:/Program Files/Google/Chrome/Application/chrome.exe", "C:/Program Files (x86)/Google/Chrome/Application/chrome.exe", "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe"]
    : ["/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"];
  const found = candidates.find((candidate) => fs.existsSync(candidate));
  if (!found) throw new Error("no Chrome or Edge found: pass --chrome <path>");
  return found;
}

const contentTypes = { ".html": "text/html", ".js": "text/javascript", ".json": "application/json", ".wasm": "application/wasm" };

/** Serve /web/, /page/ and /out/; resolve `result` with the page's POST. */
function serve() {
  let deliver;
  const result = new Promise((resolve) => (deliver = resolve));
  const roots = { "/web/": path.join(repoRoot, "web"), "/page/": path.join(repoRoot, "tools", "web", "gpu-check"), "/out/": outDir };
  const server = http.createServer((request, response) => {
    if (request.method === "POST" && request.url === "/result") {
      const parts = [];
      request.on("data", (part) => parts.push(part));
      request.on("end", () => {
        response.end("ok");
        deliver(JSON.parse(Buffer.concat(parts).toString("utf8")));
      });
      return;
    }
    const prefix = Object.keys(roots).find((candidate) => request.url.startsWith(candidate));
    const file = prefix ? path.join(roots[prefix], decodeURIComponent(request.url.slice(prefix.length).split("?")[0])) : null;
    if (!file || !file.startsWith(roots[prefix]) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
      response.statusCode = 404;
      response.end();
      return;
    }
    response.setHeader("content-type", contentTypes[path.extname(file)] ?? "application/octet-stream");
    response.end(fs.readFileSync(file));
  });
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve({ server, port: server.address().port, result })));
}

/** A minimal DevTools-protocol client over Node's WebSocket. */
function devtools(url) {
  const socket = new WebSocket(url);
  let nextId = 1;
  const pending = new Map();
  const listeners = [];
  socket.addEventListener("message", (event) => {
    const message = JSON.parse(event.data);
    if (message.id && pending.has(message.id)) {
      const { resolve, reject } = pending.get(message.id);
      pending.delete(message.id);
      if (message.error) reject(new Error(message.error.message));
      else resolve(message.result);
    } else if (message.method) {
      for (const listener of listeners) listener(message);
    }
  });
  return new Promise((resolve, reject) => {
    socket.addEventListener("error", () => reject(new Error(`cannot connect to ${url}`)));
    socket.addEventListener("open", () => resolve({
      send(method, params = {}) {
        const id = nextId++;
        socket.send(JSON.stringify({ id, method, params }));
        return new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
      },
      on(listener) {
        listeners.push(listener);
      },
      close() {
        socket.close();
      },
    }));
  });
}

async function browser(config) {
  const { server, port, result } = await serve();
  fs.writeFileSync(path.join(outDir, "config.json"), JSON.stringify(config));
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-webgpu-chrome-"));
  const chrome = spawn(chromePath(), [
    "--headless=new", "--enable-unsafe-webgpu", "--remote-debugging-port=0", `--user-data-dir=${profile}`,
    "--no-first-run", "--no-default-browser-check", `--window-size=${size.width},${size.height + 200}`, ...gpuSwitches, "about:blank",
  ], { stdio: ["ignore", "ignore", "pipe"] });
  try {
    const endpoint = await new Promise((resolve, reject) => {
      let text = "";
      chrome.stderr.on("data", (part) => {
        text += part;
        const match = text.match(/DevTools listening on (ws:\/\/\S+)/);
        if (match) resolve(match[1]);
      });
      chrome.on("exit", (code) => reject(new Error(`Chrome exited (${code}) before it listened`)));
      setTimeout(() => reject(new Error("Chrome did not start in 30 s")), 30000);
    });
    const targets = await (await fetch(`http://127.0.0.1:${new URL(endpoint).port}/json/list`)).json();
    const page = await devtools(targets.find((target) => target.type === "page").webSocketDebuggerUrl);
    page.on((message) => {
      if (message.method === "Runtime.consoleAPICalled") {
        console.log(`     [page ${message.params.type}] ${message.params.args.map((arg) => arg.value ?? arg.description).join(" ")}`);
      } else if (message.method === "Runtime.exceptionThrown") {
        const details = message.params.exceptionDetails;
        console.log(`     [page exception] ${details.exception?.description ?? details.text}`);
      }
    });
    await page.send("Runtime.enable");
    await page.send("Page.enable");
    await page.send("Emulation.setDeviceMetricsOverride", { width: size.width, height: size.height + 200, deviceScaleFactor: 1, mobile: false });
    await page.send("Page.navigate", { url: `http://127.0.0.1:${port}/page/index.html` });
    const answer = await Promise.race([result, new Promise((_, reject) => setTimeout(() => reject(new Error("the page gave no result in 120 s")), 120000))]);
    const shot = await page.send("Page.captureScreenshot", { format: "png" });
    fs.writeFileSync(path.join(outDir, "page.png"), Buffer.from(shot.data, "base64"));
    page.close();
    return answer;
  } finally {
    server.close();
    chrome.kill();
    await new Promise((resolve) => (chrome.exitCode !== null ? resolve() : chrome.on("exit", resolve)));
    // Chrome's helpers can still write there for a moment. A folder that stays is no fault of what was checked.
    try {
      fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    } catch (error) {
      console.log(`     Chrome's profile folder stays: ${error.message}`);
    }
  }
}

// ---- comparison ----------------------------------------------------------------------------------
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

const imageFrom = (entry) => ({ width: entry.width, height: entry.height, pixels: new Uint8Array(Buffer.from(entry.rgba, "base64")) });

/** How many of the checks passed, and the end of the program. */
function finish(also) {
  const failed = checks.filter((item) => !item.ok);
  console.log(`\nweb gpu check: ${checks.length - failed.length}/${checks.length} passed; ${also}`);
  process.exit(failed.length === 0 ? 0 : 1);
}

async function main() {
  fs.mkdirSync(outDir, { recursive: true });
  layoutChecks();
  await wasmUnitTests();
  build();
  await importChecks();
  if (args.includes("--no-browser")) finish("no browser was asked");
  const { project, entities } = prepareProject();
  const wallEntities = prepareWall();
  const native = nativeReference(project);
  const nativeLight = nativeReference(prepareLight(), "native-light");
  drawSmaller(project);
  const nativeScaled = nativeReference(project, "native-scaled");
  const constants = { WGPUBackendType_WebGPU: all.WGPUBackendType_WebGPU, WGPUErrorType_Validation: all.WGPUErrorType_Validation };
  const formats = { rgba8unorm: all.WGPUTextureFormat_RGBA8Unorm, bgra8unorm: all.WGPUTextureFormat_BGRA8Unorm };
  const page = await browser({ ...size, scale, entities, wallEntities, constants, formats });
  fs.writeFileSync(path.join(outDir, "page-result.json"), JSON.stringify({ ...page, images: Object.keys(page.images) }, null, 2));
  for (const item of page.checks) check(`browser ${item.name}`, item.ok, item.detail);
  for (const [name, entry] of Object.entries(page.images)) {
    fs.writeFileSync(path.join(outDir, `${name}.png`), encodePng(entry.width, entry.height, imageFrom(entry).pixels));
  }
  const pairs = [
    { drawn: "web-render", reference: native, diff: "render-diff", what: "the browser's WorldRenderer frame" },
    { drawn: "web-scaled", reference: nativeScaled, diff: "render-diff-scaled", what: `the browser's third frame of a scene drawn at ${scale} of the side` },
  ];
  for (const { drawn, reference, diff, what } of pairs) {
    if (!page.images[drawn] || !reference) continue;
    const web = imageFrom(page.images[drawn]);
    const result = compare(web, reference);
    fs.writeFileSync(path.join(outDir, `${diff}.png`), encodePng(web.width, web.height, result.diff));
    check(`compare: ${what} matches the native headless render (mean |diff| <= ${tolerance.meanAbs}, <= ${tolerance.over8Percent}% of pixels off by more than 8)`,
      result.meanAbs <= tolerance.meanAbs && result.over8Percent <= tolerance.over8Percent,
      `mean |diff| ${result.meanAbs.toFixed(3)}/255, max ${result.max}, ${result.over8Percent.toFixed(3)}% of pixels > 8`);
  }
  if (page.images["web-render"] && page.images["web-surface"]) {
    const result = compare(imageFrom(page.images["web-surface"]), imageFrom(page.images["web-render"]));
    check("compare: the canvas frame is the offscreen frame", result.max === 0, `max |diff| ${result.max}`);
  }
  if (page.images["web-render"] && page.images["web-present"]) {
    const result = compare(imageFrom(page.images["web-present"]), imageFrom(page.images["web-render"]));
    check("compare: the BGRA canvas the present pass filled is the offscreen frame, channel for channel", result.max === 0, `max |diff| ${result.max}`);
  }
  if (page.images["web-light"] && nativeLight) {
    const web = imageFrom(page.images["web-light"]);
    const result = compare(web, nativeLight);
    fs.writeFileSync(path.join(outDir, "light-diff.png"), encodePng(web.width, web.height, result.diff));
    // Learned from random rays, so one last bit rounded the other way makes other noise of the same size.
    check(`compare: bounced light in the browser is the native one (mean |diff| <= ${tolerance.meanAbs}, <= ${tolerance.over8Percent}% of pixels off by more than 8)`,
      result.meanAbs <= tolerance.meanAbs && result.over8Percent <= tolerance.over8Percent,
      `mean |diff| ${result.meanAbs.toFixed(3)}/255, max ${result.max}, ${result.over8Percent.toFixed(3)}% of pixels > 8`);
  }
  console.log(`     info: ${JSON.stringify(page.info)}`);
  if (page.warnings.length) console.log(`     WGSL warnings: ${page.warnings.length} (first: ${page.warnings[0]})`);
  finish(`captures in ${path.relative(repoRoot, outDir) || outDir}`);
}

main().catch((error) => {
  console.error(`web gpu check: ${error.stack || error.message}`);
  process.exit(1);
});
