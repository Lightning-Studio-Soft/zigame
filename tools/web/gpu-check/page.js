// The browser half of `node tools/web/check.mjs`: runs test (a) — wgpu_smoke.wasm, a small
// program against the bridge — and test (b) — wgpu_render_check.wasm, the engine's own
// WorldRenderer — reading every answer back as pixels or bytes, then POSTs the results (and
// the pixels) to the check server. The engine's frame is left on the canvas for the screenshot.
import { acquireGpu, createWebGpuBridge } from "/web/zigame-webgpu.js";
import { structs } from "/web/wgpu-layout.js";
import { wasiImports } from "./wasi-min.js";

const results = { checks: [], images: {}, errors: [], warnings: [], missing: {}, info: {} };
const status = document.getElementById("status");

function check(name, ok, detail = "") {
  results.checks.push({ name, ok: Boolean(ok), detail: String(detail) });
  status.textContent += `\n${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`;
}

async function instantiate(url, bridge) {
  const module = await WebAssembly.compileStreaming(fetch(url));
  let instance = null;
  const wasi = wasiImports(module, () => instance.exports.memory);
  instance = await WebAssembly.instantiate(module, { wgpu: bridge.importsFor(module), wasi_snapshot_preview1: wasi });
  bridge.attach(instance);
  return instance.exports;
}

/**
 * Copy `texture` into a buffer and map it: RGBA8 rows, top to bottom (a BGRA texture swapped).
 * The copy is encoded and submitted BEFORE the first await, so a canvas texture is read in the
 * task that drew it.
 */
function readTexture(device, texture) {
  const { width, height } = texture;
  const bytesPerRow = Math.ceil((width * 4) / 256) * 256;
  const buffer = device.createBuffer({ size: bytesPerRow * height, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ });
  const encoder = device.createCommandEncoder();
  encoder.copyTextureToBuffer({ texture }, { buffer, bytesPerRow }, [width, height]);
  device.queue.submit([encoder.finish()]);
  const swap = texture.format.startsWith("bgra");
  return buffer.mapAsync(GPUMapMode.READ).then(() => {
    const mapped = new Uint8Array(buffer.getMappedRange());
    const pixels = new Uint8Array(width * height * 4);
    for (let row = 0; row < height; row++) pixels.set(mapped.subarray(row * bytesPerRow, row * bytesPerRow + width * 4), row * width * 4);
    buffer.unmap();
    buffer.destroy();
    if (swap) for (let at = 0; at < pixels.length; at += 4) [pixels[at], pixels[at + 2]] = [pixels[at + 2], pixels[at]];
    return { width, height, pixels, format: texture.format };
  });
}

/** The first `count` words of a buffer the GPU wrote. */
async function readWords(device, source, count) {
  const buffer = device.createBuffer({ size: count * 4, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ });
  const encoder = device.createCommandEncoder();
  encoder.copyBufferToBuffer(source, 0, buffer, 0, count * 4);
  device.queue.submit([encoder.finish()]);
  await buffer.mapAsync(GPUMapMode.READ);
  const words = new Uint32Array(buffer.getMappedRange()).slice();
  buffer.destroy();
  return words;
}

const pixelAt = (image, x, y) => Array.from(image.pixels.subarray((y * image.width + x) * 4, (y * image.width + x) * 4 + 4));
const near = (actual, expected, tolerance = 1) => actual.every((value, index) => Math.abs(value - expected[index]) <= tolerance);
const describe = (actual, expected) => `got [${actual}] want [${expected}]`;

function keep(name, image) {
  let binary = "";
  for (let at = 0; at < image.pixels.length; at += 0x8000) binary += String.fromCharCode(...image.pixels.subarray(at, at + 0x8000));
  results.images[name] = { width: image.width, height: image.height, rgba: btoa(binary) };
}

/** Let the browser run its queue: async answers (MapAsync, error scopes) arrive in later tasks. */
async function until(test, what, limit = 200) {
  for (let turn = 0; turn < limit; turn++) {
    if (test()) return true;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  throw new Error(`timed out waiting for ${what}`);
}

async function smoke(gpu, config) {
  const bridge = createWebGpuBridge(gpu);
  const smokeModule = await instantiate("/out/wgpu_smoke.wasm", bridge);
  results.missing.smoke = bridge.missing;
  check("smoke: the module imports no wgpu function the bridge lacks", bridge.missing.length === 0, bridge.missing.join(", "));
  check("smoke: adapter and device answer before RequestAdapter/RequestDevice return", smokeModule.smoke_init() === 1);

  const backend = smokeModule.smoke_adapter_backend();
  check("smoke: wgpuAdapterGetInfo says WebGPU, with the adapter's vendor string", backend === config.constants.WGPUBackendType_WebGPU && smokeModule.smoke_vendor_length() === (gpu.adapter.info?.vendor ?? "").length,
    `backend ${backend}, vendor "${gpu.adapter.info?.vendor}" (${smokeModule.smoke_vendor_length()} bytes)`);

  const limits = Object.keys(structs.WGPULimits).filter((name) => !name.startsWith("$") && name !== "nextInChain");
  const limitCount = smokeModule.smoke_limits();
  const wrongLimits = limits.filter((name, index) => smokeModule.smoke_limit(index) !== (gpu.device.limits[name] ?? 0));
  check("smoke: wgpuDeviceGetLimits gives every limit of the device in its own field", limitCount === limits.length && gpu.device.limits.maxBufferSize > 0 && wrongLimits.length === 0,
    wrongLimits.length ? wrongLimits.join(", ") : `${limitCount} limits, a texture's side ${gpu.device.limits.maxTextureDimension2D}, a buffer's size ${gpu.device.limits.maxBufferSize}`);

  const clear = bridge.lookup(smokeModule.smoke_clear(32, 32, 0.25, 0.5, 0.75, 1.0));
  const cleared = await readTexture(gpu.device, clear);
  keep("smoke-clear", cleared);
  const corners = [pixelAt(cleared, 0, 0), pixelAt(cleared, 31, 31), pixelAt(cleared, 16, 16)];
  check("smoke: clear to (0.25, 0.5, 0.75) reads back [64,128,191,255] ±1", corners.every((pixel) => near(pixel, [64, 128, 191, 255])), corners.map((pixel) => `[${pixel}]`).join(" "));

  const triangle = await readTexture(gpu.device, bridge.lookup(smokeModule.smoke_triangle(64)));
  keep("smoke-triangle", triangle);
  const centre = pixelAt(triangle, 32, 32);
  const corner = pixelAt(triangle, 2, 2);
  check("smoke: indexed triangle, green tinted by a uniform to (0,128,0) at the centre", near(centre, [0, 128, 0, 255]), describe(centre, [0, 128, 0, 255]));
  check("smoke: the triangle leaves the corner black", near(corner, [0, 0, 0, 255], 0), describe(corner, [0, 0, 0, 255]));

  const texturedHandle = smokeModule.smoke_textured(64);
  const textured = await readTexture(gpu.device, bridge.lookup(texturedHandle));
  keep("smoke-textured", textured);
  const quadrants = [[16, 16, [255, 0, 0, 255]], [48, 16, [0, 255, 0, 255]], [16, 48, [0, 0, 255, 255]], [48, 48, [255, 255, 255, 255]]];
  const sampled = quadrants.map(([x, y]) => pixelAt(textured, x, y));
  check("smoke: a 4x4 texture uploaded with WriteTexture samples back red/green/blue/white by quadrant", quadrants.every(([, , want], index) => near(sampled[index], want, 0)), sampled.map((pixel) => `[${pixel}]`).join(" "));

  smokeModule.smoke_copy_start(texturedHandle);
  await until(() => smokeModule.smoke_map_state() !== 1, "the texture copy to map");
  smokeModule.smoke_copy_finish();
  const texels = [0, 1, 2, 3].map((index) => {
    const word = smokeModule.smoke_copy_word(index) >>> 0;
    return [word & 0xff, (word >>> 8) & 0xff, (word >>> 16) & 0xff, word >>> 24];
  });
  const meeting = [pixelAt(textured, 31, 31), pixelAt(textured, 32, 31), pixelAt(textured, 31, 32), pixelAt(textured, 32, 32)];
  check("smoke: CopyTextureToBuffer from (31,31), rows 256 bytes apart, reads the four quadrants' corner texels", texels.every((texel, index) => near(texel, meeting[index], 0)) && near(texels[0], [255, 0, 0, 255], 0) && near(texels[3], [255, 255, 255, 255], 0),
    texels.map((texel) => `[${texel}]`).join(" "));
  smokeModule.smoke_release_texture(texturedHandle);

  smokeModule.smoke_compute_start();
  check("smoke: MapAsync does not answer inside the call (the browser's rule)", smokeModule.smoke_map_state() === 1, `state ${smokeModule.smoke_map_state()}`);
  await until(() => smokeModule.smoke_map_state() !== 1, "the compute readback to map");
  const computed = smokeModule.smoke_map_finish();
  check("smoke: a compute pass doubles-plus-one 0..63; the mapped readback sums to 4096", computed === 4096, `sum ${computed}`);

  smokeModule.smoke_mapped_at_creation_start();
  await until(() => smokeModule.smoke_map_state() !== 1, "the mapped-at-creation readback to map");
  const written = smokeModule.smoke_map_finish();
  check("smoke: bytes written through GetMappedRange of a mappedAtCreation buffer reach the GPU (sum 100)", written === 100, `sum ${written}`);

  smokeModule.smoke_error_scope();
  await until(() => smokeModule.smoke_scope_type() !== 0, "the error scope to pop");
  check("smoke: PopErrorScope calls back with a Validation error and its message", smokeModule.smoke_scope_type() === config.constants.WGPUErrorType_Validation && smokeModule.smoke_scope_message_length() > 0,
    `type ${smokeModule.smoke_scope_type()}, message ${smokeModule.smoke_scope_message_length()} bytes`);

  const before = smokeModule.smoke_census_textures();
  smokeModule.smoke_churn(50);
  const after = smokeModule.smoke_census_textures();
  check("smoke: 50 textures + views made and released leave the census flat", before === after, `${before} -> ${after} live textures`);

  const surfaceHandle = smokeModule.smoke_surface(config.width, config.height);
  const surfaceTexture = surfaceHandle ? bridge.lookup(surfaceHandle) : null;
  const surfaceRead = surfaceTexture ? readTexture(gpu.device, surfaceTexture) : null; // same task as the draw
  check("smoke: the canvas surface offers its formats and hands out this frame's texture", surfaceHandle !== 0 && smokeModule.smoke_surface_format_count() > 0,
    `${smokeModule.smoke_surface_format_count()} formats, ${surfaceTexture?.format}`);
  if (surfaceRead) {
    const canvasFrame = await surfaceRead;
    keep("smoke-surface", canvasFrame);
    const middle = pixelAt(canvasFrame, config.width >> 1, config.height >> 1);
    check("smoke: the canvas frame cleared to (0.9, 0.2, 0.1) reads back [230,51,26,255] ±1", near(middle, [230, 51, 26, 255]), describe(middle, [230, 51, 26, 255]));
    check("smoke: wgpuTextureGetFormat names the canvas format", smokeModule.smoke_texture_format(surfaceHandle) === config.formats[canvasFrame.format], `${smokeModule.smoke_texture_format(surfaceHandle)} for ${canvasFrame.format}`);
  }
  await gpu.device.queue.onSubmittedWorkDone();
  results.errors.push(...bridge.errors.map((error) => `smoke: ${error}`));
  check("smoke: no uncaptured WebGPU error and no WGSL error", bridge.errors.length === 0, bridge.errors.join(" | "));
}

/** Hand the engine the scene at `url`. Answers how many entities it made of it. */
async function load(exports, url) {
  const scene = new Uint8Array(await (await fetch(url)).arrayBuffer());
  const address = exports.render_check_alloc(scene.length);
  new Uint8Array(exports.memory.buffer, address, scene.length).set(scene);
  return exports.render_check_load(address, scene.length);
}

/**
 * What stands behind a wall is left out by the GPU before the frame is drawn, from draws that are
 * kept there (docs/RENDERING.md → "What hides what"): three compute shaders, a pyramid of depths
 * and draws whose instances the GPU counts. The picture is the one with all of it drawn.
 */
async function hidingCheck(gpu, config, bridge, exports) {
  const entities = await load(exports, "/out/wall.json");
  const draw = async () => {
    const handle = exports.render_check_render(config.width, config.height);
    if (handle === 0) throw new Error("the scene behind the wall did not render");
    const image = await readTexture(gpu.device, bridge.lookup(handle));
    exports.render_check_release(handle);
    return image;
  };
  exports.render_check_hide(0);
  const whole = await draw();
  exports.render_check_hide(1);
  await draw(); // everything is new to it: the next frame draws what this one kept
  const hidden = await draw();
  keep("web-wall", hidden);
  const instances = exports.render_check_instances();
  const written = exports.render_check_seen();
  let seen = 0;
  if (written !== 0) {
    const words = await readWords(gpu.device, bridge.lookup(written), exports.render_check_seen_draws() * 5);
    for (let at = 1; at < words.length; at += 5) seen += words[at];
  }
  let differing = 0;
  for (let at = 0; at < whole.pixels.length; at++) if (whole.pixels[at] !== hidden.pixels[at]) differing++;
  check("render: the GPU leaves out what a wall hides, and the picture is the one with all of it drawn",
    entities === config.wallEntities && differing === 0 && seen > 0 && seen * 2 < instances,
    `${seen} of ${instances} instances drawn, ${differing} bytes of the picture differ`);
}

/**
 * A project's own shader: the browser says in a later task whether it compiles, and until then the
 * engine does not draw with it (docs/WEB.md → "Shaders"). Last of all, since the bridge keeps every
 * mistake the compiler finds.
 */
async function shaderCheck(bridge, exports) {
  const ask = async (text) => {
    const source = new TextEncoder().encode(text);
    const address = exports.render_check_alloc(source.length);
    new Uint8Array(exports.memory.buffer, address, source.length).set(source);
    if (exports.render_check_shader(address, source.length) !== 1) throw new Error("the shader was not given to the compiler");
    const atOnce = exports.render_check_answer();
    const until = performance.now() + 30000;
    while (exports.render_check_answer() === 0 && performance.now() < until) await new Promise((resolve) => setTimeout(resolve, 10));
    const words = new Uint8Array(exports.memory.buffer, exports.render_check_answer_words(), exports.render_check_answer_length());
    return { atOnce, answer: exports.render_check_answer(), words: new TextDecoder().decode(words) };
  };
  const right = await ask("fn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(in.normal, 1.0);\n}\n");
  check("render: a project's own shader is taken once the browser has said that it compiles, not before", right.atOnce === 0 && right.answer === 1, right.words.slice(0, 300));
  const known = bridge.errors.length;
  const wrong = await ask("fn surface(in: Surface) -> vec4<f32> {\n    return no_such_function(in.uv);\n}\n");
  const strays = bridge.errors.slice(known).filter((line) => !line.startsWith("custom_material: "));
  check("render: the browser's words about one that does not compile reach the engine, and nobody else hears of an error",
    wrong.atOnce === 0 && wrong.answer === 2 && wrong.words.includes("no_such_function") && strays.length === 0, `${wrong.words.slice(0, 300)} ${strays.join(" | ")}`);
}

async function renderCheck(gpu, config) {
  // The surface offers BGRA8 alone, Chrome's preferred canvas format on Windows and macOS, so
  // render_check_present takes the engine's present pass everywhere. Chrome on Linux prefers
  // RGBA8, where a game draws straight into the canvas: render_check_surface is that route.
  const bridge = createWebGpuBridge({ ...gpu, surfaceFormats: ["bgra8unorm"] });
  const exports = await instantiate("/out/wgpu_render_check.wasm", bridge);
  results.missing.render = bridge.missing;
  check("render: the engine's WorldRenderer imports no wgpu function the bridge lacks", bridge.missing.length === 0, bridge.missing.join(", "));
  check("render: the engine initialises on the page's adapter and device", exports.render_check_init() === 1);

  const entities = await load(exports, "/out/scene.json");
  check("render: the top-down scene loads from its JSON", entities === config.entities, `${entities} entities, want ${config.entities}`);

  const started = performance.now();
  const handle = exports.render_check_render(config.width, config.height);
  const submitted = performance.now() - started;
  check("render: the world renders into an RGBA8 target", handle !== 0);
  if (handle !== 0) {
    const frame = await readTexture(gpu.device, bridge.lookup(handle));
    keep("web-render", frame);
    exports.render_check_release(handle);
  }
  // Frame time once pipelines exist: 30 frames, CPU time to encode and submit each.
  const times = [];
  for (let frame = 0; frame < 30; frame++) {
    const begin = performance.now();
    const again = exports.render_check_render(config.width, config.height);
    times.push(performance.now() - begin);
    if (again !== 0) exports.render_check_release(again);
  }
  await gpu.device.queue.onSubmittedWorkDone();
  times.sort((left, right) => left - right);
  results.info.firstFrameMs = Math.round(submitted * 10) / 10;
  results.info.frameMsMedian = Math.round(times[times.length >> 1] * 100) / 100;

  // The same world drawn smaller and enlarged. The third frame of three: a browser takes nothing
  // from the frames before, so it is the picture of a first one, which is what a screenshot is.
  exports.render_check_scale(config.scale);
  for (let frame = 0; frame < 3; frame++) {
    const scaled = exports.render_check_render(config.width, config.height);
    if (frame === 2) check("render: a smaller scene is enlarged into the same target", scaled !== 0);
    if (scaled === 0) continue;
    if (frame === 2) keep("web-scaled", await readTexture(gpu.device, bridge.lookup(scaled)));
    exports.render_check_release(scaled);
  }

  const presentHandle = exports.render_check_present(config.width, config.height);
  const presentRead = presentHandle ? readTexture(gpu.device, bridge.lookup(presentHandle)) : null; // same task
  check("render: offered only BGRA8, the canvas takes the engine's present pass", presentHandle !== 0 && exports.render_check_present_route() === 1,
    `route ${exports.render_check_present_route()}, canvas ${presentHandle ? bridge.lookup(presentHandle).format : "none"}`);
  if (presentRead) keep("web-present", await presentRead);

  // Last, so the page is left showing it: the frame drawn straight into an RGBA8 canvas.
  const surfaceHandle = exports.render_check_surface(config.width, config.height);
  const surfaceRead = surfaceHandle ? readTexture(gpu.device, bridge.lookup(surfaceHandle)) : null; // same task
  check("render: the same frame drawn straight into the canvas (RGBA8Unorm surface)", surfaceHandle !== 0);
  if (surfaceRead) keep("web-surface", await surfaceRead);

  await hidingCheck(gpu, config, bridge, exports);


  await gpu.device.queue.onSubmittedWorkDone();
  await new Promise((resolve) => setTimeout(resolve, 50)); // let WGSL compilation messages arrive
  results.errors.push(...bridge.errors.map((error) => `render: ${error}`));
  results.warnings.push(...bridge.warnings);
  check("render: no uncaptured WebGPU error and no WGSL error from the engine's shaders", bridge.errors.length === 0, bridge.errors.slice(0, 5).join(" | "));
  results.info.renderHandlesLive = { textures: bridge.census("texture"), buffers: bridge.census("buffer"), pipelines: bridge.census("renderPipeline") };
  await shaderCheck(bridge, exports);
}

/**
 * A courtyard with its light bounced (docs/RENDERING.md → "Bounced light"): the compute shaders that
 * trace rays and teach the probes, and the lit surfaces that read them. The default frame needs none
 * of these. The engine runs a second time for it, so it changes nothing about the frames above.
 */
async function lightCheck(gpu, config) {
  const bridge = createWebGpuBridge(gpu);
  const exports = await instantiate("/out/wgpu_render_check.wasm", bridge);
  if (exports.render_check_init() !== 1) throw new Error("the engine did not start for the courtyard");
  const scene = new Uint8Array(await (await fetch("/out/light.json")).arrayBuffer());
  const address = exports.render_check_alloc(scene.length);
  new Uint8Array(exports.memory.buffer, address, scene.length).set(scene);
  const entities = exports.render_check_load(address, scene.length);
  const handle = entities > 0 ? exports.render_check_still(config.width, config.height) : 0;
  if (handle !== 0) {
    keep("web-light", await readTexture(gpu.device, bridge.lookup(handle)));
    exports.render_check_release(handle);
  }
  await gpu.device.queue.onSubmittedWorkDone();
  await new Promise((resolve) => setTimeout(resolve, 50)); // let WGSL compilation messages arrive
  results.errors.push(...bridge.errors.map((error) => `light: ${error}`));
  check("light: a courtyard with its light bounced is drawn, and no shader that traces rays is refused", handle !== 0 && bridge.errors.length === 0,
    bridge.errors.slice(0, 5).join(" | ") || `${entities} entities`);
}

async function main() {
  const config = await (await fetch("/out/config.json")).json();
  try {
    const gpu = await acquireGpu();
    results.info.adapter = { vendor: gpu.adapter.info?.vendor, architecture: gpu.adapter.info?.architecture, fallback: gpu.adapter.info?.isFallbackAdapter ?? false };
    results.info.preferredCanvasFormat = navigator.gpu.getPreferredCanvasFormat();
    await smoke(gpu, config);
    await renderCheck(gpu, config);
    await lightCheck(gpu, config);
  } catch (error) {
    check("the page ran to the end", false, `${error.message}\n${error.stack}`);
  }
  await fetch("/result", { method: "POST", body: JSON.stringify(results) });
  document.title = "done";
}

main();
