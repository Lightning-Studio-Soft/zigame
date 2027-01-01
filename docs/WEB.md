# zigame — the browser seam

The browser build plays a game (never the editor, which hosts a child process): the game as a
**`wasm32-wasi`** module, the engine's own `wgpu*` calls bridged to WebGPU by the page. The core
stays browser-clean, so the seam never regresses silently.

Two halves, two checks:

- **The browser-clean core** (`web-check`, below): the pure tier compiles for
  `wasm32-freestanding` and imports nothing. The same step reads the whole web game for the
  compiler's errors (no module comes out, so it takes seconds): a thread, a process spawn or a
  64-bit count where the browser's `usize` has 32 is named there.
- **The web game** ([The web game](#the-web-game)): Lua, then the engine,
  for `wasm32-wasi`, with its own tests run as wasm under Node (`web-test`), played by
  [the page](#the-page) — [with sound](#sound) — and packaged by
  [`zigame build --web`](#building-for-the-web); the
  gate harness plays the packaged top-down template in headless Chrome
  and holds every frame's digest to the native run's.

```
tools/zig build web-check
```

Compiles `src/core_web.zig` for **`wasm32-freestanding`** (ReleaseSmall, `-fno-entry`,
`rdynamic`) into `zig-out/web/zigame_core.wasm`, then asserts the artefact **imports
nothing**:

```
web-check: zig-out/web/zigame_core.wasm  363880 bytes  0 imports  4 exports
```

(The size moves with the tree — it is the whole pure tier plus the embedded project
templates and the Lua reference `project/agent_files.zig` carries. The 124 KB
measurement was a demo root that called the serializers, not the tier entire.)

Zero imports is the whole claim. A wasm module lists everything it needs from its host
in its import section; an empty one means the code needs no libc, no WASI shim, no
Emscripten and no JS glue beyond whatever a page chooses to call. The step runs in CI
on both runners, after the core tests.

## What is covered

`src/core_web.zig` is the module list. Everything in it is compiled *and emitted* for
the browser target (see "How the check works" — analysis alone is not enough).

| Module | Why it is browser-clean |
| --- | --- |
| `math/vec.zig`, `math/transform.zig` | pure math over `zmath`, the one import the module gets |
| `ecs/` — `sparse_set`, `world`, `component_meta`, `component_registry`, `erased_store`, `field_access` | allocator in, data out; no `Io` anywhere |
| `components/mod.zig` | every built-in component and `registerBuiltins` |
| `scene_mod.zig` | cameras, lights, the mesh primitives, the scene builder |
| `scene/serialization.zig` — **byte-slice half** | `worldToJson`, `worldFromJson(+Diag)`, `worldFromValueDiag`, `componentToJson`, `entityComponentsToJson`, `applyComponentJson(+Diag/Text)`, the `write*` writers |
| `schema/schema.zig` — **byte-slice half** | `componentSchema`, `sceneSchema`, `writeComponentBody`, `writeFieldSchema` |
| `assets/gltf.zig` — **byte-slice half** | `parse`, `encodeGlb`, `percentDecode`, `Model`/`Primitive`/`Material`/`Image`/`Resolver`/`Diag` |
| `assets/fixtures.zig` | builds sample glTF/GLB/PNG **bytes** (only `fixtures_main.zig` writes them out) |
| `assets/asset_path.zig` | path *strings*, not path *IO* |
| `image/png.zig`, `image/jpeg.zig`, `image/picture.zig` | dependency-free decoders over slices (and the PNG encoder); `picture` picks by the bytes |
| `ops/api.zig`, `ops/log_buffer.zig`, `ops/mailbox.zig` | the contract, the log ring (a spinlock, no `Io`), the thread hop |
| `project/manifest.zig`, `project/templates.zig`, `project/agent_files.zig` | parse and generate bytes; the embedded templates come from `@embedFile` |
| `cli/args.zig` | a pure parser over an argv slice |
| `runtime/input_map.zig` | key names and derived axes, no SDL |
| `util/thread_pool.zig` | compiles single-threaded; a browser gets one thread and that is fine |

## What is left out, and why

Everything below fails `wasm32-freestanding` today — measured, not assumed (the
spike probed each root separately). None of it is in a shipped game's frame loop.

| Left out | The seam |
| --- | --- |
| `util/blocking_io.zig` | its `std.Io.Threaded` reads `posix.system.getrandom`, which freestanding has not got |
| `project/project.zig` | `std.Io.Dir.PATH_MAX` (a `@compileError` on freestanding) and `std.process.run` |
| `project/validate.zig` | walks the project directory |
| `project/watcher.zig` | `std.Thread.spawn` ("cannot spawn thread when building in single-threaded mode") plus 64-bit atomics, which wasm32 does not have |
| `ops/ops.zig` (`Session`) | owns a `Project`, the watcher thread and screenshots — all four of the above at once |
| `serialization.saveScene` / `loadScene` / `loadSceneDiag`, `schema.exportAll`, `gltf.loadFile` / `FileResolver` | the path-taking wrappers over their pure halves; the byte-slice functions beside them are in |
| `scripting/` (Lua) | Lua 5.4 builds for `wasm32-wasi` (see [Lua on wasm32-wasi](#lua-on-wasm32-wasi)), never for freestanding (`setjmp` needs a libc and the exception-handling proposal) |
| `physics/` (Jolt), `audio/` (miniaudio) | C libraries — both run in the web game (`wasm32-wasi`), not in this freestanding tier; Jolt through a one-thread shim ([Jolt on the web](#jolt-on-the-web)) |
| `gpu/`, `platform/`, `editor/`, `agent/`, `mcp/`, `package/` | wgpu-native has no browser form, and the editor is explicitly out of scope |
| `procgen/` | not a browser question — the SDF/meshing tier is CPU-pure and would port, but the generators worth having are GPU compute (`procgen/gpu/`), and `util/thread_pool.zig` spawns real threads. (It DOES compile now: the tree was out of every build until 2026-09-06, docs/TESTING.md -> "A test file nobody imports") |

## Keeping a new module browser-clean

The rule, in one line: **every subsystem that reads files keeps a byte-slice
API beside the path one.**

1. Put the logic in a function that takes `[]const u8` (or writes into a `std.Io.Writer`
   over a fixed buffer) and returns bytes. `worldToJson` / `saveScene` is the shape.
2. The path wrapper — `std.Io.Dir`, `blocking_io.io()` — goes at the very edge of the
   file, calling the pure function. It may live in the same file; the check references
   only the pure decls (`serialization`, `schema` and `gltf` in `core_web.zig` are the
   worked examples).
3. Do not reach for `std.Thread`, `std.process`, `std.Io.Dir` or a C library in the pure
   tier. In the browser the host has none of them, and 64-bit atomics do not exist on
   wasm32 either.
4. Never log through `std.log.defaultLog` on this path (see the gotchas below).
5. Add the module to the `tier` tuple in `src/core_web.zig` and run `zig build web-check`.
   If it cannot be split, leave it out and add a row to the table above.

## How the check works

- `src/core_web.zig` is a module root with exactly **one** import wired in `build.zig`:
  `zmath`. `CoreDeps.addTo` is deliberately *not* called — zlua, zphysics, box2d and
  miniaudio all need a host, and handing them to this module would hide the regression
  the step exists to catch.
- `zigame_web_link_check()` (exported, never called) walks the tier and takes the
  address of every concrete function, which forces the linker to **emit** it. This
  matters: a comptime-only reference block *analyses* the tier and produces a 101-byte
  artefact that imports nothing because it contains nothing. An unresolved symbol —
  a stray libc `memcpy`, a C library, a JS callback — only becomes a wasm import once
  code generation has happened.
- `src/core_web_tests.zig` `@embedFile`s the produced `.wasm` (wired by `build.zig` to
  the emitted binary) and parses its import and export sections, so the assertion runs
  on the host with no Node, no browser and no second toolchain. The spike asked the
  same question with `WebAssembly.Module.imports()` in Node.
- `zigame_web_version()` is the only real export today: the handshake a future shim
  reads first. The rest of the ABI arrives with the shim.

### When it goes red

The compile error names a *std* file (`Io/Threaded.zig`, `posix.zig`, `Io/Dir.zig`),
not ours. Re-run with a reference trace and the chain names the culprit:

```
tools/zig build web-check -freference-trace=25
```

The trace reads bottom-up from `core_web.zig` to the exact function
(`release → setKey → report → util/log.warn → …` is what caught `input_map` logging).

## The WebGPU bridge

The browser build is rendered with **the engine's own `wgpu*` calls**: the game is a
`wasm32-wasi` module that imports every `wgpu*` function from wasm module `"wgpu"`, and
`web/zigame-webgpu.js` implements them over the browser's WebGPU. `src/gpu` does not know it
is in a browser. One command checks all of it:

```
node tools/web/check.mjs            # [--zigame zig-out/bin/zigame] [--chrome <path>] [--out <dir>]
node tools/web/check.mjs --no-browser   # layout and imports alone: no Chrome, no graphics card, no zigame
```

GitHub runs the second for every change that can reach the browser build, so the programs of the check go on
compiling between two runs of the whole. A function that the engine calls and the bridge has not got stops a game
in the browser at that call and nowhere else: `src/web/bridge_tests.zig` (core tier) holds every `wgpu.wgpu…` call
in `src/` against the bridge as text, with a list of what only a native build calls and why.

| File | What it is |
| --- | --- |
| `src/web/wgpu.zig` | **generated** — the wasm32 `wgpu` module: `zig translate-c -target wasm32-wasi` of the pinned `webgpu.h` + `wgpu.h` (the headers zwgpu translates natively), every `wgpu*` function `extern "wgpu"` |
| `src/web/wgpu_web.zig` | hand-written additions, re-exported by the generated file: Emscripten's canvas surface source and three exports the bridge calls (`zigame_wgpu_alloc`, `zigame_wgpu_free`, `zigame_wgpu_layout_hash`) |
| `src/web/wgpu_layout.zig`, `wgpu_layout_gen.zig` | every extern struct's size/align/field offsets and every `WGPU*` constant, as the compiler lays them out for the target |
| `web/wgpu-layout.js` | **generated** — that table for wasm32, the only place the bridge gets an offset from |
| `web/zigame-webgpu.js` | the bridge: `acquireGpu()` and `createWebGpuBridge()` |
| `tools/web/gen-wgpu.mjs` | regenerates both generated files (`--check` fails when either is stale) |
| `tools/web/check.mjs`, `tools/web/gpu-check/` | the check: Node + headless Chrome, no npm packages |
| `src/web/wgpu_smoke.zig`, `wgpu_render_check.zig`, `wgpu_imports_probe.zig` | the programs the check compiles and runs |
| `tools/web/shader_build.zig`, `zmath_options.zig` | the modules that `build.zig` makes for those programs, for the check calls the compiler itself |
| `src/web/bridge_tests.zig` | the bridge has what the engine calls, on any machine |

### Using it from a page

```js
import { acquireGpu, createWebGpuBridge } from "./zigame-webgpu.js";
const gpu = await acquireGpu();                 // adapter + device, BEFORE the module runs
const bridge = createWebGpuBridge(gpu);
const module = await WebAssembly.compileStreaming(fetch("game.wasm"));
const instance = await WebAssembly.instantiate(module, { wgpu: bridge.importsFor(module), wasi_snapshot_preview1: wasi });
bridge.attach(instance);                        // memory, function table, heap, layout handshake
```

The module must be linked with `--export-table` (Zig: `exe.export_table = true`) and
`-rdynamic` (`exe.rdynamic = true`) against `src/web/wgpu.zig` as its `wgpu` module; the three
`zigame_wgpu_*` exports come with the module. `attach` refuses anything else with a sentence.

### The ABI

- **Imports** — module `"wgpu"`, the pinned `webgpu.h` C signatures with wasm32 layouts:
  pointers and `size_t` are one i32; `uint64_t` is one i64 (a **signed** BigInt in JS —
  `WGPU_WHOLE_SIZE` arrives as `-1n`, which is why every u64 parameter goes through
  `BigInt.asUintN(64, …)`); a struct passed by value (`WGPUStringView`, every callback info,
  `WGPUAdapterInfo`) is one i32 pointer to a copy; `WGPUFuture` returns as one i64.
  `WGPUStringView` is `{ptr, len}` with `len = WGPU_STRLEN` (2^32-1 on wasm32) meaning
  NUL-terminated and `{0, WGPU_STRLEN}` meaning absent.
- **Handles** are indices into one table of JS objects; 0 is null. `Release` drops the handle
  at a count of zero and never destroys the GPU object (a view outlives its texture's handle
  exactly as in wgpu-native); only `wgpu*Destroy` destroys.
- **The adapter and device** are acquired by the page before the module starts, so
  `wgpuInstanceRequestAdapter` / `wgpuAdapterRequestDevice` call their callback *before they
  return* and the engine's synchronous init (`gpu/device.zig`, `gpu/headless.zig`) runs
  unchanged. The device descriptor's limits and features are not re-requested: pass them to
  `acquireGpu({ requiredLimits, requiredFeatures })`.
- **Every other async answer** — `MapAsync`, `PopErrorScope`, `OnSubmittedWorkDone`, device
  lost, uncaptured errors — calls back through the module's exported function table from a
  **later task**. A loop that polls for one inside a call never ends in a browser; the
  engine's only such loops (`headless.readback`, `compute.zig`'s readback, dvui's
  screenshot) are off the frame path. `wgpuInstanceProcessEvents` is a no-op and
  `wgpuDevicePoll` returns 1.
- **Memory the C side reads** (adapter strings, surface capability lists, callback
  messages, mapped ranges) is taken from the module with `zigame_wgpu_alloc` and given back
  by the matching `…FreeMembers` / `Unmap` / the end of the callback. A mapped range is a
  COPY in module memory; `Unmap` writes it back when the mapping could be written.
- **The surface** is a `<canvas>`: chain `WGPUEmscriptenSurfaceSourceCanvasHTMLSelector`
  (`sType = WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector`, 0x00040000, selector
  `"#zigame"`) onto `WGPUSurfaceDescriptor`. Capabilities offer **only** the browser's preferred
  canvas format (`bgra8unorm` in Chrome and Firefox on this machine — offered `rgba8unorm` too,
  the engine took it, and Firefox's software compositor aborts on it: [Browsers](#browsers)),
  Fifo, opaque or premultiplied; `Configure` sizes the canvas's drawing buffer; `GetCurrentTexture` hands out
  this frame's texture, **owned by the surface** (the engine never releases it, and
  releasing it is a no-op); `Present` is a no-op — the browser presents when the task ends.
- **Errors do not abort.** wgpu-native aborts on an uncaptured validation error; a browser
  reports it. The bridge logs every uncaptured error and every WGSL compilation error and
  keeps them in `bridge.errors`, which the check requires to be empty.
- **`wgpuGenerateReport`** counts the bridge's live handles per kind, so `CensusGuard`-style
  "N cycles leak nothing" checks mean the same thing in a page.

### The layout rule

No offset in the bridge is typed by hand. `web/wgpu-layout.js` is printed by
`src/web/wgpu_layout_gen.zig` **compiled for wasm32** (run in Node's WASI), and three guards
keep it honest:

1. `node tools/web/gen-wgpu.mjs --check` re-translates the pinned headers (following
   `build.zig.zon` → dvui_ds → zwgpu → its archive, never whichever archive `zig-pkg/`
   happens to hold) and fails when `src/web/wgpu.zig` or `web/wgpu-layout.js` differs.
2. `zigame_wgpu_layout_hash()` (FNV-1a over every name, size, offset and constant) must equal
   the JS's `layoutHash`, or `attach` refuses: *"the module's wgpu layout (hash …) is not the
   one web/wgpu-layout.js describes"*.
3. The table is read through a guard: naming a struct or field it has not got throws
   (*"WGPUBufferDescriptor has no field mappedAtCreation"*) instead of reading garbage.

`src/web/wgpu_layout_tests.zig` pins the ABI's wasm32 facts (a 4-byte `size_t`,
`WGPUStringView` = 8 bytes, `usage` at 16 in `WGPUBufferDescriptor`, `WGPU_STRLEN` =
2^32-1); `test:all`'s `src/web/wgpu_tests.zig` holds the generated module to the native one
(every type, field, constant and function name), so a zwgpu bump that changes `webgpu.h`
fails until `node tools/web/gen-wgpu.mjs` is run.

**Never `@import` a file of the web `wgpu` module from `src/`.** A web build makes
`src/web/wgpu.zig` the engine's `wgpu` module, and a file belongs to one module only —
Zig finds imports eagerly, even in an unanalysed `test {}` block (*"file exists in modules
'wgpu' and 'zigame'"*). `test:all` gets it as the separate module `wgpu_web` (build.zig).

### Shaders

Browsers compile WGSL with Tint, which enforces the spec's **uniformity** rule: a
`textureSample` (or `dpdx`/`dpdy`) after a branch on a per-fragment value refuses the whole
module. wgpu-native's naga never checks it, so only the browser finds it: `pbr.wgsl` sampled
the metallic-roughness and normal maps after `if (in.unlit > 0.5) { return … }` (*"error at
719:30: 'textureSample' must only be called from uniform control flow"*). Take every
implicit-derivative read above the first per-fragment branch (the `…Level` and `…Compare…
Level` variants are exempt), and let `node tools/web/check.mjs` compile them: its render check
fails on any WGSL error. It draws the top-down template, and a courtyard with its light bounced
(`tests/light/courtyard`, for the shaders that trace rays). What neither of them draws, it does not
compile.

**Every shader the GPU tests draw with is read by Chrome.** With `ZIGAME_SHADER_TEXTS=<folder>` a run
of the GPU tests writes the text of each shader it makes into that folder, once for each form, and
`tools/web/shader_check.mjs` hands them all to a headless Chrome, which reads a hundred in a few
seconds with its software adapter and draws nothing. A fault is told with its place in `src/shaders`:

```bash
mkdir /tmp/shaders && ZIGAME_SHADER_TEXTS=/tmp/shaders tools/zig build test:engine -Dtest-filter=fur_render -Dtest-times=/tmp/times
node tools/web/shader_check.mjs /tmp/shaders
```

`-Dtest-times` has the tests run even where the build kept their result. A pull request does this with
the tests nearest its change, and the nightly run with the whole GPU tier (the job `gpu ubuntu
shaders`, which a release waits for too), there with `--every`: a file of `src/shaders` that no GPU test
draws with fails. Two kinds of text aren't written: one that wgpu refuses too, which a test broke on
purpose, and one with `not for a browser` in it, which a test's own shader says of itself. The check
finds what a browser refuses to read, not what it draws differently.

**A game's own shader** can be refused as well, on a page that draws the engine's without a word. The
browser answers an error scope in a later task of the page (`wgpuInstanceProcessEvents` has nothing to
do here), so the engine keeps the place for its answer with the material and draws the surface without
the shader until it is in; then with it, or magenta, with the browser's words in the log
(docs/RENDERING.md → "Custom materials"). An `Internal` scope lies round the `Validation` one, for what
the graphics driver's compiler refuses. A camera's `PostProcess.shader` waits for the
same answer. While waiting or on refusal the rest of the picture is drawn as usual
(docs/RENDERING.md → "Screen shaders").

### What the check does, and what it measured

On a test machine (Chrome 154 headless, NVIDIA Lovelace adapter, not the fallback;
preferred canvas format `bgra8unorm`), 37 checks, and since then the wall and the smaller scene:

- **layout** — the generated files are current; the wasm32 layout tests pass (6/6).
- **imports** — every implemented function's JS arity equals its wasm import's (all 228
  through `wgpu_imports_probe.zig`), every i64 result is a BigInt, all 103 functions `src/gpu`,
  `src/runtime`, `src/platform`, `src/assets` and dvui's wgpu backend call are implemented,
  and a `-1n` size means the whole buffer.
- **(a) `wgpu_smoke.wasm`** (13 KB) — adapter and device before their calls return; every limit
  of the device in its own field; a clear
  reads back `[64,127,191,255]`; an indexed triangle tinted by a uniform `[0,127,0]` at the
  centre, black corners; a 4×4 `WriteTexture` sampled nearest gives exact red/green/blue/white
  quadrants, and `CopyTextureToBuffer` of the 2×2 block where they meet (rows 256 bytes
  apart, `gpu/headless.zig`'s readback) reads those four texels back from the module's side;
  a compute pass + `MapAsync` sums to 4096 (and does not answer inside the call); a
  `mappedAtCreation` buffer's bytes reach the GPU; `PopErrorScope` answers Validation with a
  248-byte message; 50 textures made and released leave the census at 3; the canvas surface
  clears to `[229,51,25]`.
- **(b) `wgpu_render_check.wasm`** (671 KB) — the engine's `WorldRenderer` (every shader in
  `src/shaders/`) draws the top-down template's scene (HUD and screens removed) from its game
  camera at 400×300 into an RGBA8 target, and into the canvas. Against `zigame screenshot` of
  the same scene (`gpu/headless.zig`): **mean |diff| 0.000/255, max 1, one pixel of 120 000
  differs**; the tolerance is mean ≤ 1.0 and ≤ 0.5 % of pixels off by more than 8. The canvas
  frame equals the offscreen frame exactly. Offered only `bgra8unorm` (a browser, like Mesa's
  Vulkan, that will not take RGBA), `surface_format.choose` puts the engine on its present
  pass (`gpu/surface_present.zig`, `present.wgsl` through Tint) and the BGRA canvas equals
  the offscreen frame channel for channel. A frame encodes and submits in ~0.2 ms (median
  of 30, pipelines built). Then the same scene at half the side (`rendering.resolution`): the
  third frame in a row is the native screenshot too (mean 0.000, max 0), since a browser takes
  nothing from the frames before.
- **the wall** (the same program, `hidingCheck` in `page.js`) — 2,400 boxes behind a wall, drawn
  whole, then kept on the GPU with what the wall hides left out by it
  (docs/RENDERING.md → "What hides what"): 624 of the 1,911 instances in view are drawn, and no byte
  of the picture differs. Drawing with arguments the GPU wrote takes no feature a browser may lack:
  the first instance is always 0, and a draw's instances are bound where they begin.
- **a project's own shader** (the same program, `shaderCheck` in `page.js`) — one that compiles and one
  that does not are given to the browser: neither is answered for in the call, the first is taken and
  the second refused a moment later, with the browser's words, and no error is left uncaught.

**On Linux and macOS too**: 38/38 with the wall on a Radeon 8060S (Chromium 154 headless on
NixOS, adapter `amd rdna-3`) and, before the wall was one of them, 37/37 on an Apple M5
(Chrome 155 headless, `apple metal-3`), the browser's frame equal to `zigame screenshot`
(mean 0.000, max 0) on both. Chrome on Linux
leaves its Vulkan path off, and without it the page gets SwiftShader, the software fallback,
on which test (b)'s readback failed; so every web tool passes `--enable-features=Vulkan
--use-angle=vulkan --ignore-gpu-blocklist` there (`tools/web/chrome.mjs` → `gpuSwitches`).
Chrome on Linux also prefers `rgba8unorm`, where a game draws straight into the canvas, so
the page offers the present-pass check `bgra8unorm` itself and that route is tested on every
platform.

Captures land in `.zig-cache/web-gpu-check/`: `native.png`, `web-render.png`,
`render-diff.png` (|web − native| × 8), the same three of the smaller scene (`*-scaled.png`),
the courtyard's `native-light.png`, `web-light.png` and `light-diff.png`, `web-surface.png`,
`web-present.png`, `smoke-*.png` and `page.png` (the page as a person sees it, taken over the
DevTools protocol).

### Not implemented

109 of the module's 228 functions are stubs that throw *"wgpuX is not implemented by the
WebGPU bridge"* — the engine and dvui call none in a browser: labels (`*SetLabel`), debug markers
and groups, render bundles, query sets and timestamps, occlusion and pipeline-statistics
queries, multi-draw, `ClearTexture`, async pipeline creation,
`ShaderModuleGetCompilationInfo` (the bridge reads compilation messages itself),
`InstanceWaitAny`, `QueueSubmitForIndex`, an adapter's limits, feature and WGSL-feature enumeration,
`BufferRead/WriteMappedRange`, external textures, immediates (push constants), SPIR-V and
the native-only extras (Metal handles, graphics-debugger capture, log callbacks,
`EnumerateAdapters`). `bridge.missing` lists what a module imported that the bridge stubbed.

## The web game

The game as a `wasm32-wasi` module (Proposed): WASI gives `std.Io` real file calls,
so `Session` and `Project` open a project as they do natively, from the files the page
serves; Lua runs through the exception-handling proposal; the renderer is the engine's
own `wgpu*` calls, imported from the page. Built step by step; what exists
today is below.

```
tools/zig build web               # zig-out/web/zigame.wasm: the game module a page loads (ReleaseSmall)
tools/zig build web-test          # the core tier's browser tests, as a wasm32-wasi binary, under Node's WASI
```

`web` builds `src/web/host.zig` for `wasm32-wasi` (+`exception_handling`) as a WASI
*reactor* (no `main`; the page calls `_initialize`, then the exports below) over
`src/engine.zig` and the generated `wgpu` module: about 9.2 MB in ReleaseSmall with Jolt (3.0 MB
gzipped, 2026-12-13), importing
33 `wasi_snapshot_preview1` functions and 49 `"wgpu"` ones (the engine's own calls, which
the page's WebGPU bridge implements), exporting its function table for the bridge. `-Dweb-optimize=safe` (or `debug`,
26 MB) builds it with safety checks, for a panic message out of a trap.

`web-test` needs `node` 22 or later on `PATH` (nothing else in the build does). It compiles
`src/core_wasi_tests.zig` — the core tier's tests that the web build could break and a
native run could not see — for `wasm32-wasi` (ReleaseSmall, the web mode) and runs it with
`tools/web/run_wasi.mjs`. The native `zig build test` runs every one of them too.

### What the engine leaves out on the web

Each gate is a `comptime` constant in the file that owns the concern, so native builds
compile exactly what they did before:

| Gate | Where | On the web |
| --- | --- | --- |
| no threads | `project/watcher.zig` -> `available` (`!builtin.single_threaded`) | no file watcher, so no hot reload (nothing edits a web game's files under the tab); `Session.open` starts none, as when `init` fails |
| Jolt, single-threaded | `physics/world.zig` -> `has_jolt` (the web build's `web_build.jolt`) | Jolt runs (below, "Jolt on the web"). Built `-Dweb-jolt=false` the 3D variant is `noreturn`, so no `.three_d` prong is ever analysed and `zphysics` is never imported; asking for 3D logs `jolt_unavailable` and fails, and **a 3D project whose start scene has physics bodies is refused**: `zigame_web_start` answers -2 with that sentence in the log |
| no audio device | `audio/engine.zig` -> `has_device_io` (asked of the translated header) | miniaudio is built `MA_NO_DEVICE_IO` + `MA_NO_THREADING`; the `no_device` engine every headless host runs, so the web digest sees the audio state a native headless run does — made at the page's rate, and the page pulls its mix into an AudioWorklet ([Sound](#sound)) |
| no `realpath` | `project/project.zig` -> `canonicalRoot` | a project is opened by the absolute path of a preopened directory (`/game`), taken as given |
| read-only project | `src/web/host.zig` -> `setSideFilesDefault(false)` | a shipped game never writes into its folder: no `.zigame/schema` export |
| no files only the editor uses | `project/templates.zig`, `blender/scripts.zig`, `project/engine_docs.zig`, `web/page.zig` and the other lists `src/web/download_tests.zig` adds up | empty: the templates' models, the art pipeline's Python, the docs and the page itself are not in a player's download (4.5 MB less, 1.2 MB gzipped). A new file an op writes into a project joins that test |
| no moving pictures of effects | `effects/sheets.zig` -> `carried` | the sheets of smoke, fire and a blast (1.6 MB that gzip makes no smaller) come with a game whose effects need them, in its `game.tar` (`package/web_pictures.zig`); `tools/web/serve.mjs` serves them beside a loose project |
| no answers about zigame itself | `project/features.zig` and `project/facts.zig` -> `all`, `documented` (`src/web/download_tests.zig`) | empty: nobody asks a game in a page what zigame can do |
| no job threads | `util/jobs.zig` -> `defaultThreadCount` (`builtin.single_threaded`) | the chunks of a planet or a volume are built and joined on the page's one thread, within the same time a frame, so what a fast camera comes to is drawn later than natively; a `seamless` one is about twice the work, and a game can turn that off (docs/PROCGEN.md → "Where detail levels meet") |
| no SDL | `src/web/` never imports it | the page owns the canvas, keys and pads; the renderer is the engine's `wgpu*` calls over the page's WebGPU (below) |
| no picture rebuilt over time | `gpu/render_scale.zig` -> `rebuilt` | with `rendering.resolution` every frame is enlarged by itself (`spatial`), and no frame rate is held ([RENDERING.md](RENDERING.md) → "Render scale") |

Everything else in the core tier compiles for WASI as it is — including the ops
vtable's git and packaging paths, which fail at run time with an error if anything asked
(the web host never does). miniaudio's `stb_vorbis` needs one more define on WASI:
`alloca=__builtin_alloca` (`ma_web_defines` in `build.zig`), because it includes
`<alloca.h>` only for the platforms it names.

### The ABI

`src/web/host.zig` is the module root: the exports and nothing else; what they do is
`src/web/game_host.zig` (`web.Host`), in the core tier, where the native suite covers it.
Imports are WASI preview 1 and the `"wgpu"` functions; the COMMON contract reserves
`"zigame"` for anything else a host needs from the page — nothing yet.

| Export | Meaning |
| --- | --- |
| `zigame_web_version() u32` | the ABI version (`web.abi_version`, 1): the first thing a page reads |
| `zigame_web_start(width u32, height u32) i32` | open the project at the WASI preopen `/game`, load its default scene and start the game as `zigame run` does (playing, start screens up) for a `width` x `height` canvas. 0 ok; -1 no project there (or a broken `project.json`); -2 a 3D-physics project and a module built without Jolt; -3 anything else; -4 already started. The log says which |
| `zigame_web_frame(dt_ms f64) i32` | one animation frame: this frame's input to the scripts, the fixed 1/60 s steps `dt_ms` makes (`Session.advance`; a stall is clamped to 0.25 s), then the world drawn into the canvas. Answers the steps run (0 is normal on a fast display), -1 before a start, -2 once a `quit_game` row ran |
| `zigame_web_key(code u32, down u32)` | key `code` went down (`down` != 0) or up. A tap shorter than a frame still reaches one step |
| `zigame_web_key_count() u32`, `zigame_web_key_code(index u32) ptr`, `zigame_web_key_name(index u32) ptr` | the key table (`src/web/keys.zig`): `code` is an index into it, and the page builds its `KeyboardEvent.code -> index` map from the module (NUL-terminated strings in its memory; 0 past the end), so there is one table |
| `zigame_web_key_print(code u32, character u32)` | this person's keyboard has `character` (a Unicode code point) printed on key `code`: what a prompt shows for it (docs/CONTROLS.md → "Button prompts"). A key keeps its name in the input map, which is where it is on a US keyboard. The page tells it from `navigator.keyboard` where the browser has that list, and from the first press of each key everywhere |
| `zigame_web_pointer(x f32, y f32, buttons u32)` | the pointer at canvas pixels (physical), `buttons` as `MouseEvent.buttons` (1 left, 2 right, 4 middle); negative or non-finite: it left the canvas. The engine sees `MouseX`/`MouseY`/`MouseInside`, `Mouse1..3`, and `mousedx`/`mousedy` from the movement between frames |
| `zigame_web_wheel(notches f32)` | the wheel turned that many notches over the canvas, more than 0 away from the person; turns add up until a step reads them (`MouseWheel`). A page may leave it out: older modules have no such export |
| `zigame_web_text_block() ptr`, `zigame_web_text_room() u32`, `zigame_web_text(len u32)` | typed or pasted: the page writes UTF-8 at the block (`room` bytes at most) and says how much; it goes into the field that is typed in ([Typing](#typing)) |
| `zigame_web_compose(len u32, start u32, length u32)` | the same block, what an input method has so far, of which `length` characters from `start` are being chosen; 0 bytes when it is done |
| `zigame_web_chosen() ptr`, `zigame_web_chosen_len() u32` | what is chosen in the field, for the page to copy; 0 when nothing is, or in a password |
| `zigame_web_gamepad(pad u32, buttons u32, left_x, left_y, right_x, right_y, left_trigger, right_trigger f32)` | pad `pad` (0-3; 4 is the touch controls, the keyboard's player: 1, or the seat it took on the join screen) this frame: `buttons` bit `i` is **W3C Standard Gamepad** button `i`; sticks -1..1 with down positive, triggers 0..1 (`buttons[6/7].value`). Report every connected pad once per animation frame before `zigame_web_frame`; a pad not reported is released |
| `zigame_web_gamepad_about(pad u32, maker u32, motors u32)` | what the page knows of pad `pad` beside what is held on it: who made it (0 it cannot tell, 1 Xbox, 2 PlayStation, 3 Nintendo, 4 Steam Deck), which is what its buttons look like in a prompt, and the motors the browser can reach (1 those in the hands, 2 those in the triggers, 3 both). Before the pad's first report, and again when it changes |
| `zigame_web_rumble(pad u32) ptr` | the rumble the game has asked of pad `pad` since the last call: five `f32` in the module's memory until the next call (the heavy motor, the light one, the left trigger's, the right one's, each 0..1, and the seconds; all 0 stops it), or 0 for none |
| `zigame_web_ui() ptr`, `zigame_web_ui_len() u32` | this frame's HUD labels and screen widgets as JSON (`src/web/ui_frame.zig`), in the module's memory until the next call; the page paints it over the canvas (0 before a start). `colors`, there only while the player has their colours changed, is what the page does to both canvases and the controls on the glass |
| `zigame_web_model(picture u32) u32` | put that picture of a 3D model on the screens into the canvas `#zigame-models`, where the page copies it from before its task ends; 0 when there is none ([3D models on the screens](#3d-models-on-the-screens)) |
| `zigame_web_spoken() ptr`, `zigame_web_spoken_len() u32` | the next line for a player who has the menus read aloud, in the module's memory until the next call; asked after each frame until it answers 0. `!` before the words cuts the last line short and alone is only quiet, `+` waits for it (docs/CONTROLS.md → "Read aloud") |
| `zigame_web_finger(place u32, down u32)` | a finger is, or is no longer, on the game's picture (`place` 0) or on its touch controls (1). What it presses comes as the pointer's or the virtual pad's; this is for the prompts, which then show what is on the glass. The first call says the screen can be touched, and the player's settings get a page for it |
| `zigame_web_touch_revision() u32` | moves when `zigame_web_touch` may answer something else: the player changed their controls or their options |
| `zigame_web_touch() ptr`, `zigame_web_touch_len() u32` | the touch controls as JSON (`src/web/touch.zig`): the stick, each button's label and the Standard Gamepad button, trigger or key-table index it sends, the game's colours; `{"enabled":false}` for `"touch": false` (0 before a start; [Touch controls](#touch-controls)) |
| `zigame_web_touch_skip() u32` | what the touch controls' Skip button presses now: 0 while no film is on that the player may skip (no button), else a Standard Gamepad button (its index and 1), 101 or 102 for the left or right trigger, or a key (its place in the key table and 1001). Ask before each frame ([Touch controls](#touch-controls)) |
| `zigame_web_record() i32` | record what the page feeds the game from now on, as `zigame run --record` does (`Replay.recordHostInput`): 0 recording; -1 not started; -2 the game has already stepped (call it before the first frame: a replay starts from the scene as loaded); -3 out of memory |
| `zigame_web_recording() ptr`, `zigame_web_recording_len() u32` | the recording so far as a `.replay` file, ending with a row of this frame's digest, so `zigame run <dir> --replay <file>` runs to here and checks it (0 when nothing is recording) |
| `zigame_web_resize(width u32, height u32)` | the canvas is now that many physical pixels (the screens lay out for it) |
| `zigame_web_edges(left f32, top f32, right f32, bottom f32)` | how much of the canvas a phone covers from each of its sides, in physical pixels (`env(safe-area-inset-*)`, less what the page itself keeps free there): widgets with `safe_area`, open lists and tooltips keep clear of it (docs/UI.md → "Every window"). The runtime says it again when the canvas is another size or the phone is turned. A page may leave it out |
| `zigame_web_languages(len u32)` | which languages the person reads, the first one first (`navigator.languages`, `de-AT,en`), as `len` bytes in `zigame_web_text_block`, right after `zigame_web_start`: a game that speaks several begins in one of them for a player who has not chosen (docs/UI.md → "In more than one language") |
| `zigame_web_less_motion(is_less u32)` | the person's system asks for less movement (`prefers-reduced-motion`): what moves on the screens keeps still for a player who has not said otherwise (docs/UI.md → "Movement"). A page may leave it out |
| `zigame_web_digest() u64` | the state digest now: what `zigame run --replay --digest` prints for the same frame |
| `zigame_web_frame_count() u64` | simulation steps since the start (a replay's frame number) |
| `zigame_web_audio_rate(rate u32) u32` | the mix rate. Called **before** `zigame_web_start` with the page's `AudioContext.sampleRate`: the mixer is made at `rate` when miniaudio mixes it (8–192 kHz), else at 48 kHz; `rate` 0 only asks. After the start the rate is fixed and `rate` is ignored. Answers the rate the mix is (or will be) made at — the page's context must run at exactly that — and, once started, 0 for a game with no mixer |
| `zigame_web_audio(frames u32) u32` | mix the next `frames` frames (clamped to 8192, `game_host.max_audio_frames`) into the mix buffer, **interleaved stereo f32**, and answer how many it wrote (0 before a start or without a mixer). The mix only advances when this is called, and calling it never changes the game ([Sound](#sound)) |
| `zigame_web_audio_buffer() ptr` | the mix buffer's address in the module's memory (static: valid for the module's life) |
| `zigame_web_join*`, `zigame_web_net_*` | joining a match a native host runs over the page's WebSocket: [Joining a match](#joining-a-match) |

**Keys** are physical keys named as SDL names them on a US layout (`KeyW` -> `"W"`,
`Enter` -> `"Return"`, `ShiftLeft` -> `"Left Shift"`, `Numpad0` -> `"Keypad 0"`), so the
input map in `project.json` needs nothing for the web; on another layout the web keeps the
position (WASD stays under the left hand on AZERTY) where a native build follows the
printed letter. The table is append-only. **Pads** map Standard Gamepad buttons 0-5, 8-16
to `south east west north leftshoulder rightshoulder back start leftstick rightstick dpup
dpdown dpleft dpright guide`, and button 17, which not every controller has, to `touchpad` on a
PlayStation controller and `misc1` (share, capture) on the others, with the native noise floor
(0.02) and NaN read as 0 (`src/web/pads.zig`). The page tells who made a controller from the
number or the name in its `id`, so a prompt shows what is printed on it, and plays the game's
rumble through its `vibrationActuator`, the triggers' own motors too where the browser reaches
them (`trigger-rumble`); where there is none the game plays without. The Gamepad API knows
nothing of a controller's back paddles, its light, the resistance of its triggers or its gyro.
**Logs** are WASI stderr lines (`[scope] level: text`), and a panic
writes `[web] panic: <reason>` before it traps, so a page's console shows why.

### Drawing

`src/web/canvas_view.zig` (part of the host module, so it reaches the engine only through
the `zigame` module) is `zigame run`'s frame for a canvas: the adapter and device the page
acquired (both requests answer before they return), the `<canvas id="zigame">` as a
surface through Emscripten's selector chain, a format the canvas offers
(`surface_format.choose` — RGBA8Unorm straight in, else the present pass), and each
`zigame_web_frame` ends with the world from its game camera in the canvas's texture. The
module is linked `--export-table` + `-rdynamic` against `src/web/wgpu.zig` (the WebGPU
bridge's contract); `zigame_web_resize` reconfigures the surface. With no WebGPU behind the
`wgpu` imports (`wgpuCreateInstance` answers null — Node's harness gives the module
`headlessWgpu` stubs) the game plays without drawing and says so once.

### Jolt on the web

Zig's libc++ for `wasm32-wasi` is single-threaded, so
`std::mutex` and `std::thread` do not exist — and routed 3D physics to Emscripten later.
Measured instead: **the vendored Jolt 5.3.1 builds for `wasm32-wasi`
single-threaded, and the top-down template, which is a 3D-physics game (`CharacterVirtual`
under a `PlayerController`, static walls, pickups), runs in the browser digest-equal to
native on all 601 frames of its fixture** — in Node and in headless Chrome, with a pickup
collected ("Pickups: 1 / 3"). `zig build web` builds it in (4.6 MB, +1.2 MB);
`-Dweb-jolt=false` does not. `build.zig` → `webJolt` compiles `vendor/zphysics/libs` itself:

| Piece | What it takes |
| --- | --- |
| `src/web/jolt/wasi_threads.h`, force-included | `std::mutex`, `std::shared_mutex`, `std::shared_lock`, `std::thread` (`hardware_concurrency()` = 1; constructing one aborts), `std::condition_variable` (a wait aborts), `std::this_thread` — for a libc++ with no threads. Jolt's files then compile unchanged; without it, `Mutex.h: no member named 'mutex' in namespace 'std'` |
| `src/web/jolt/joltc_wasi.cpp` | compiles `JoltPhysicsC.cpp` with `JobSystemThreadPool` renamed to a holder of Jolt's `JobSystemSingleThreaded` (same job limit; zigame asks for zero worker threads natively anyway) |
| `src/web/jolt/joltc_extensions_wasi.cpp` | compiles the extensions without their compile-time layout asserts: two (the character settings) are stale for 5.3.1 and fail at 32-bit pointers; zigame never uses those C structs and checks its own at run time |
| `JPH_PLATFORM_WASM` | Jolt recognises only Emscripten as wasm |
| `vendor/zphysics/src/zphysics.zig` | one `@intCast`: a `u48` size as a 32-bit slice length (PORTING.md #13) |
| `physics/jolt_world.zig` | `CharacterVirtualSettingsAbi` flattened: the C++ class is not POD, so the ABI packs `mID` into the base's tail padding — offset 60 with 4-byte pointers, where an embedded extern struct put it at 64. The run-time check caught it on the web ("defaults landed in the wrong fields"; 7 wasm tests failed); flat, the layout is right at both widths |
| `-ffp-contract=off`, native and web (PORTING.md #12) | the digests parted at frame 151: native Jolt fused multiply-adds on the host's FMA; docs/PHYSICS.md → "Determinism" |

`web-test` runs Jolt's own physics tests as wasm when the build has it (bodies falling and
colliding, the character standing, walking, jumping, stepping, teleported): 99/99. Physics
that goes back a few ticks runs there as well, in both engines (`physics/rewind_tests.zig`): a
rollback match in a page stands on it (docs/PHYSICS.md → "Going back a few ticks"). The
match keeps 16 MB of the page's memory for this, and up to nine copies of the part in use.
`-include` has to name the shim relative to the build root: found through `-I`, the
depfile keeps a bare name and Zig's C cache fails every file ("CacheCheckFailed").

### The screens and the HUD

Natively dvui paints both over SDL (`gpu/hud_dvui.zig`); a browser has neither. So the
page paints them — **from the same lists**: `zigame_web_ui()` answers this frame's HUD
labels (`gpu/hud.zig` → `collect`) and screen widgets (`Session.presentationNodes`, the
one route `gpu/screen_overlay.zig` now takes too: a UI scene's layout, or every shown
screen, then a scene fade) as JSON (`src/web/ui_frame.zig` — every number finite and every
string UTF-8, since `JSON.parse` refuses `inf` and std.json writes a non-UTF-8 string as an
array of numbers; either used to stop the web game —; a drawn button's shapes are in `pictures`, a
list that is there only when a text has one; a player's change of colours is in `colors`, twelve
numbers of a matrix over linear light, which `web/zigame.js` puts on both canvases and the controls on
the glass as a filter of the
page's own, docs/CONTROLS.md → "Colours"), and `web/zigame-ui.js` paints
it with a 2D context on a canvas laid over the WebGPU one (clicks pass through), rule for
rule after `hud_dvui.zig`: labels first, widgets over them in layout order; a panel's fill
and inside border, a bar's fill rectangle, a button's fill, focus ring and centred label,
text wrapped greedily, centred in its box, outlined with round joins over a shadow; a widget on its
way (docs/UI.md → "Movement") as it stands at rest under the canvas's own transform and alpha: its
`drawn` says how many times its size, how many pixels away and how much of it is seen; an
`Image` from the project's files, fitted, its tint until it loads. Faces: the design
system's Geist (served from the pinned dvui_ds package at `fonts/`) and the project's own
(`project.json` → `fonts`; a bundled face a theme named is one of these, copied into the project, so
zigame.wasm carries none: docs/ASSETS.md -> "Bundled fonts"). Vertical metrics are FreeType's as dvui reads them (box =
ascent + descent, baseline at `trunc(ascent)`), so a label lands on the same rows; widths
differ by the hinting FreeType does and a canvas does not (a long centred line, ~2 px).

Before painting, the host resolves the bindings (`Session.resolveBindings`, as `zigame
screenshot` does), so a frame with no step shows "Pickups: 0 / 3", never "{coins}" — a
display-only write the digest does not see. Measured (`play_check`, 800×600): of the 3108
pixels either the page or dvui inks for the HUD labels, **1.8 % differ by more than 64**
(a label one pixel off is 9.7 %, three pixels 22.9 %; the check fails above 5 %); frame
mean |diff| 0.210/255; the title's Play button covers 99.3 % of the rectangle the layout
gives it.

### 3D models on the screens

A `ModelView` (docs/UI.md → "A 3D model on a screen") is drawn by the module as it is for a window
(`gpu/model_views.zig`), into a picture of its own. Its widget in the document says which picture that is
and which drawing of it (`"model": [3, 812]`). When the second number is a new one the page calls
`zigame_web_model(3)`: the module puts the picture into a canvas that is in no document
(`src/web/model_canvas.zig`; the bridge makes it for the name `#zigame-models`), and the page copies it
from there into one it keeps (`modelPictures` in `web/zigame.js`) and paints that where the widget is. One
canvas does for all of them, because each copy is taken before the task ends. A model that stands still
is copied once, and a page or a module without that call leaves the panel empty.

### Typing

A text field of the game (docs/UI.md → "Typing") is drawn by the engine, its caret and what is
chosen in it too; what makes text of the keys is the browser, and it does that only for an element
of the page. So while the document of `zigame_web_ui` has a `typing` (`caret`, a rectangle on the
canvas; `secret`, `multiline`; `pad` while the game's own keyboard is up) an invisible `<textarea>`
laid at the caret has the keyboard (`web/zigame-typing.js`). Input methods show their list there, a
phone brings up its keyboard (from inside the tap on the field, the only moment a phone allows it),
and copy, cut and paste are the browser's own, so no page asks for the clipboard. The keys of a real
keyboard go to the module as they always do and the engine answers arrows, Backspace and Ctrl+Z; the
textarea never holds what the field holds. With a pad in hand `inputMode` is `none`: the game's
keyboard is up, and a phone's would cover it. A page or a module without these exports plays as before.

### The page

`web/index.html` + `web/zigame.js` are the page — the one `zigame build --web` ships (no
bundler, no npm; plain ES modules). Everything it does is `startGame()`:

1. **WebGPU, or a sentence.** Without `navigator.gpu` the page says "This browser cannot run
   the game: it has no WebGPU. Use a current Chrome, Edge or Firefox, or Safari 26 or later,
   then reload this page. On Linux it also depends on the graphics card." ([which browsers
   have it](#browsers)). The adapter and device are acquired (the bridge's
   `acquireGpu()`) while the files and the module download, before the module runs.
2. **The game's files, into memory**, from one of: `game.tar` beside the page (the packaged
   folder, [below](#building-for-the-web)); `?project=<url>` — its `files.json` listing and
   every file in it (`tools/web/serve.mjs`), and only a folder of the page's OWN origin
(`sameOriginProject`: a link to a published game with `?project=https://elsewhere/p` ran a
stranger's project under the game's address and its saves); `files` handed in. `game.tar` is the single-file
   payload's ustar (`src/package/archive.zig`): `zigame-launch.json` first — the page takes
   its title from it — then the project under `game/`; a damaged header, a download cut
   short and an unsafe path (`..`, absolute, a drive letter) are each refused with a
   sentence.
3. **WASI preview 1**, in the same file (`createWasi`): `/game` read-only from those files
   and `/saves` writable and kept ([Saves](#saves)); stdout and stderr to the console a line
   at a time (an engine `error:` line as `console.error`), clocks, `random_get`, args and
   environ, `proc_exit`; `path_open` (an absolute path by its preopen, as wasi-libc splits
   it; a relative one never leaves the mount its directory is in), `read`, `pread`, `write`,
   `pwrite`, `seek`, `tell`, stats, `readdir` with cookies (a short buffer asks again),
   `mkdir`, `rmdir`, `unlink`, `rename`, `prestat`; `poll_oneoff` answers at once (a page
   cannot block). A WASI function it lacks answers `ENOSYS` and is listed in
   `zigame.wasi.missing`.
4. **The module**: attached to the bridge when it imports from `"wgpu"` (a simulation-only
   build runs without it), the ABI version checked, `_initialize`, the design system's faces
   loaded (`fonts/`, and the project's own — every face made from its bytes, never a `url()`:
   [Browsers](#browsers)), the sound's `AudioContext` made and its rate handed to
   `zigame_web_audio_rate` ([Sound](#sound)), then `zigame_web_start` at the canvas's
   physical size — a refusal in words (`startErrors`), with the module's last error line
   under it.
5. **The first pictures, and no time yet.** A browser makes the pipelines a picture needs after the
   calls that ask for them have returned, one after the other, and the next picture waits for all of
   them. On a first visit that was a standstill of 1.4 s right after the first picture, in which the
   game made 16 of 80 steps. So the page draws pictures with no time passing (`zigame_web_frame(0)`:
   no step), waits after each until the card has done its work (`queue.onSubmittedWorkDone()`), and
   starts the clock once a picture asks for no new pipeline (`pipelinesReady`, `runLoop`'s `ready`).
   ⚠ One picture isn't enough: the second has pipelines of its own. "Loading…" stays until then,
   `state` is `loading`, and the game's canvases are there but can't be seen, so that it doesn't lie over the
   title and its buttons; a page that joins a match says how far the match is, over the game. What is pressed
   meanwhile counts at the first step, as in any frame without one. No sound is mixed, but a key or a
   click already unlocks it. It never waits for ever: a lost device, a wait that fails (also
   because the browser still has an older `zigame-webgpu.js`), 20 s for one picture or eight pictures end
   it, and the game goes on as it is. A page driven frame by frame (`?drive=manual`) doesn't wait.
6. **Every animation frame**: every connected Standard-mapping pad (a non-standard one is
   ignored, with one warning; a page whose host denies the Gamepad API — `getGamepads()`
   throws — warns once and plays without pads), `zigame_web_frame(dt)` with `dt` capped at 250 ms, then the
   screens and the HUD painted over the canvas from `zigame_web_ui()`
   ([The screens and the HUD](#the-screens-and-the-hud), `web/zigame-ui.js`), then the sound's
   lead topped up with the mix ([Sound](#sound), `web/zigame-audio.js`). Keys go by
   `KeyboardEvent.code` through the module's own key table (a repeat is swallowed; a game
   key never scrolls the page; Ctrl/Cmd with a letter stays the browser's), the pointer in
   canvas pixels, a `ResizeObserver` keeps the canvas at its box times `devicePixelRatio`,
   and focus loss or a hidden tab releases every held key. The canvas takes the keyboard when
   the game has started. While the window has not got it (its `blur`: a click elsewhere on the
   page around an embedded game, another window) **"Click to play"** (`#zigame-focus`,
   `focusHint`) sits over the top of the canvas; its `focus`, a key or a press on the canvas
   takes it away, and a press on the hint focuses the canvas without reaching anything under
   it. A `blur` in the first half second after the start is the page around the game focusing
   its iframe late, and takes the keyboard back instead ([On itch.io](#on-itchio)). A trap,
   a `proc_exit` or the game quitting (-2) stops the loop and says so on the page.

`globalThis.zigame` is the running game: `state` (`loading` until its clock starts,
`running`, `ready`, `ended`, `failed`), `error`, `log`, `digest()`, `frameCount()`, `abi`,
`bridge`, `wasi`, `stats`, `audio` (null when silent; its `state`, `rate`, `stats` and the worklet's last `report`),
`key(code, down)`, `gamepad(pad, report)`, `paintUi(layers)`, `saves()`, `stop()`, `touch` (the
touch controls, null for `"touch": false`; [Touch controls](#touch-controls)), `recording()`.
`?drive=manual` (or `startGame({ drive: "manual" })`, `autoplay: false`) starts no animation
loop: the caller steps with `frame(ms)` / `frames(n)` and types real keys between them —
how `tools/web/play_check.mjs` and `tools/web/gate.mjs` drive it. `?audio=off` (or
`startGame({ audio: false })`) makes no `AudioContext` at all.
`?record=1` (or `startGame({ record: true })`) records what the page feeds the game from the
first frame; `recording()` is the `.replay` so far ([Touch controls](#touch-controls)).

```
node tools/web/page-tests.mjs           # the page's runtime under Node: tar, the WASI shim call by call, input, the loop, sound, what an embed refuses, where a label's line goes, the faces, the canvas formats, the 2026-09-26 review's five, the screens' painter, typing, the canvas a 3D model on a screen is drawn to, the clock that waits for the pipelines (85 tests)
node tools/web/serve.mjs <project>      # http://127.0.0.1:8080/?project=game: the page over zig-out/web/zigame.wasm and the project's loose files
                                        # (127.0.0.1 only; a Host other than 127.0.0.1/localhost is a 403, a path stays under its
                                        # root — not `mygame-private` beside `mygame` — .git/.zigame are never served, a bad URL is a 400)
```

The page tests run `src/web/stub_game.zig` — a small `wasm32-wasi` reactor with every
export of the ABI but sound, whose `std.Io` file calls go through wasi-libc exactly as the
engine's do (it reads `/game/project.json`, lists `scenes/`, counts its visits in `/saves`
with an atomic write) — over the shim, plus the shim call by call against a bare memory, the
input and the loop against fake DOM objects, and the sound against a fake `AudioContext` /
`AudioWorkletNode` and the worklet processor itself. The stand-in is also what the gate
harness plays when the engine's module is not built.

### Touch controls

A phone has no keys and no pad. The layout of the stick and buttons a page draws over the
game is the game's (`project.json` → `web.touch`, docs/PROJECT_FORMAT.md → "Touch
controls"), read by `project/touch_layout.zig` over the input map — or derived from the
input map when absent — and handed to the page in its own numbers by `zigame_web_touch()`
(`src/web/touch.zig`): each button sends a **Standard Gamepad** button, a trigger or a key,
so the page needs no input map and the game no touch code.

**The overlay** (`web/zigame-touch.js`, started by `startGame` as `zigame.touch`):

- **Only on a touch screen.** It is built at once where the primary pointer is a finger
  (`(pointer: coarse)`: phones, tablets), else at the first `touchstart`; a desktop with a
  mouse never gets one. A key the game hears puts it away until the next touch.
- **A virtual pad.** The stick (bottom-left) is the pad's left stick, analogue, or the d-pad,
  or keys; the buttons (bottom-right, the first biggest under the thumb, up to six) and the top
  row (up to three: pause, a map) press their Standard Gamepad button, trigger or key. The pad
  is reported with `zigame_web_gamepad` each frame under an index of its own, 4, which drives the keyboard's player — player 1, or the seat
  a first touch took on the join screen (docs/PROJECT_FORMAT.md → "The join screen"): a real controller and the overlay play together, and with two players at the
  machine the controllers can be players of their own (docs/PROJECT_FORMAT.md → "Gamepads"). A tap shorter than a frame is held in the
  report until a frame has stepped.
- **Skip, while a film is on.** The top row then has one button more, first in the row, which
  presses the film's own `skip_action` (`zigame_web_touch_skip()`, asked before each frame) and
  goes when the film does or when nobody may skip it (docs/STORY.md → "Skipping"). It says
  `touch.skip` of `strings.json`, or "Skip".
- **Multi-touch:** the stick and any buttons at once, each finger tracked by its identifier. A
  touch anywhere else is the game's pointer (a menu's Play). A lifted finger stays where it
  was lifted: a touch's `pointerleave` comes straight after its `pointerup`, before the frame
  that would see the tap, and clearing the pointer there made every tap on the game press
  nothing (`connectInput`; a mouse that leaves still leaves).
- **Held still it is the right button:** on a widget with a menu (docs/UI.md → "Menus and questions";
  the `menus` of `zigame_web_ui`, rectangles on the canvas) a finger's press waits for half a second.
  Lifted before that it is a tap, moved by more than 10 CSS pixels a drag, and still there it is the
  right button, which opens the menu. Everywhere else a finger presses at once.
- **Nothing moves under it:** every touch on a control has its default prevented and the
  controls are `touch-action: none` (no scroll, no zoom, no emulated mouse); the page's body
  neither scrolls, bounces nor selects (`index.html`); the controls keep clear of a notch and
  the home bar (`viewport-fit=cover`, `env(safe-area-inset-*)`).
- **Let go:** `touchcancel`, the window's `blur` and a hidden tab release everything held.
- **The player's own.** The layout is made over the map player 1 plays with, so a button sends
  what they gave its action, and it has the options `touch.size`, `touch.opacity` and
  `touch.mirrored` (docs/CONTROLS.md → "The options"). The page asks
  `zigame_web_touch_revision()` before each frame and draws the controls again when they are
  other ones. Larger buttons grow until the stick and the buttons meet, no further.
- **Look:** sized from the screen (a unit is `clamp(0.8px, 0.26vmin, 1.3px)`, and no more than
  `100vw / 420`, so the stick and six buttons fit side by side on a phone held upright: a
  136-unit stick, an 84-unit primary button, 62-unit others, the fifth and sixth above),
  coloured by the game's theme (accent, surface, text), the pressed button filled with the
  accent. A touch on a control also lets the sound start.

```
node tools/web/touch_check.mjs [--zigame zig-out/bin/zigame --wasm zig-out/web/zigame.wasm --chrome <path>] [--out <dir>]
```

`tools/web/touch_check.mjs` checks the logic under Node with fake DOM objects, then (given a
browser) the packaged top-down template in headless Chromium as a desktop (no controls, even
after a click and a key) and as a phone (844 x 390, `mobile`, `Emulation.setTouchEmulationEnabled`,
real `Input.dispatchTouchEvent` touches): the controls are there at once (`(pointer: coarse)`
matches under touch emulation), a tap on Play reaches the game's menu, the stick held is the
virtual pad's analogue left stick and moves the game off an untouched run's digest, the stick
and Jump press together, `touchcancel` lets go of both, a swipe and a pinch neither scroll nor
zoom — and the page's recording of it all (`?record=1`: 99 rows, 42 of them the left stick's x,
13 the pointer's) replays natively to the page's digest on **all 91 frames**. A second project
with its own `web.touch` (a d-pad, six buttons sent as pad buttons, a key and a trigger, a label
of its own, two on top) and accent shows that block reaching the page, every control on a
390 x 844 screen and none on another. Chromium 155 headless, offline: **29/29**,
about 10 s; the screenshots (`phone.png`, `portrait.png`, `own-portrait.png`,
`own-landscape.png`) land in `.zig-cache/web-touch/`.

**The same recorded input.** `zigame_web_record()` before the first frame makes the module
record what the page feeds the game — the touch overlay's virtual pad included — through
`Replay.recordHostInput`, the function `zigame run --record` and the editor's Record button
share (docs/TESTING.md → "Replays"); `zigame_web_recording()` is the `.replay` so far, ending
with the page's own digest. `src/web/game_host_tests.zig` plays a stick held at changing
angles and depths with the primary button under it, and the recording replays natively to
the same digest on all 202 frames.
### Joining a match

A page joins a match a native zigame hosts, over the page's own `WebSocket`
(docs/NETWORKING.md -> "The browser transport"). The host runs
`zigame net host <game> --ws-port 4243` (beside its UDP port; one match takes both kinds of
joiner), or a dedicated server runs `zigame serve <game> --ws-port 4243` (state sync, players
coming and going; docs/NETWORKING.md -> "A dedicated server"), and the page is opened with the
host's address:

```
index.html?join=ws://192.168.1.20:4243
```

- **The same game**: the page must carry the project the host runs (the same `project.json`,
  its name aside, and scene); a host refuses another game's packets, as over UDP.
- **The host's model, by itself**: a link names no sync model. The page's hello names none,
  the host's welcome names the host's, and the page plays it — lockstep, rollback or state
  sync, with the host's delay and digest interval — so a shared link can never carry the wrong
  one. `&model=lockstep|rollback|state_sync` still names one, and a host on
  another refuses the join and says which it plays (docs/NETWORKING.md -> "Sessions"); an
  unknown name is refused on the page before anything opens.
- **The address**: `join=` is a `ws://` or `wss://` URL, or a bare `host:port`, which takes the
  page's own security (`ws://` on an http page, `wss://` on an https one). An **https page
  can only open `wss://`**, and the native host speaks plain `ws://`: a page served over
  https reaches the host through a TLS proxy in front of it, and an https page given a
  `ws://` address says exactly that before it opens anything.
- **When**: right after `zigame_web_start` and before the first frame, so the match starts
  from the world the host's starts from.
- **What the page says** (`#zigame-message`): "Joining the game at …" while the socket opens;
  "Joined … Waiting for the host to start the match…" until every player is in; nothing while
  playing; "Could not reach the host at … Is it running (zigame net host <game> --ws-port
  <port>), and can this device reach that address?" when the socket closes before it opened;
  "The host has left the game: the connection closed." when it closes after; "The host at …
  refused the join: <why>." when the host turns it away — for another sync model "…: the host
  plays state_sync, and this joined as lockstep. Open the link without &model= to join it: the
  page then plays the host's.", for a host with another version of the game which of the two is
  older and who updates (docs/NETWORKING.md → "Two versions that meet"), for a full match "…: the
  match is full." —; "The
  match stopped: <why>" for a player leaving or a desync.

The module imports nothing for it (its imports stay WASI and `"wgpu"`, so every harness that
instantiates it unchanged keeps working). `web/zigame-net.js` holds the socket
(`binaryType = "arraybuffer"`) and moves the bytes through these exports; the decisions (the
join, the queues, the status) are `src/web/net.zig`'s `Browser`, a `Transport` in the core
tier that `src/web/net_tests.zig` drives against a real host:

| Export | Meaning |
| --- | --- |
| `zigame_web_join_url() ptr` | where the page writes the join URL (512 bytes) |
| `zigame_web_join(len u32, model u32) i32` | join the match at that URL with model 0 lockstep, 1 rollback, 2 state sync, or 3 the host's (a link without `&model=`; the welcome names it). 0 joining; -1 before a start; -2 not a `ws://`/`wss://` URL or an unknown model; -3 a match is already live; -4 anything else (the log says) |
| `zigame_web_net_block() ptr` | the one 1200-byte datagram block both ways (static) |
| `zigame_web_net_out() i32` | the next datagram to send, copied into the block: its length, or -1 when none waits. Only once the socket is open: what the session sends before that waits in the module (64 datagrams each way, the newest dropped past that) |
| `zigame_web_net_in(len u32)` | a binary message of `len` bytes arrived, in the block. Longer than 1200 is not a zigame host's and is dropped (the page drops text messages) |
| `zigame_web_net_socket(state u32)` | the socket: 0 connecting, 1 open, 2 closed after it opened, 3 closed before it ever opened |
| `zigame_web_net_state() u32` | what to tell the person: 0 no join, 1 connecting, 2 waiting for the host, 3 playing, 4 unreachable, 5 the host is gone, 6 stopped, 7 the host refused the join |
| `zigame_web_net_note() ptr`, `zigame_web_net_note_len() u32` | why the match stopped or the host refused, in a few words |

After every frame the page sends each datagram `zigame_web_net_out` hands it as one binary
message, and each message that arrives goes in through `zigame_web_net_in` as it comes. The
`globalThis.zigame` controller has `net` (`{ url, state(), note(), times }`: `times` holds
`performance.now()` at the join, the socket open, joined and playing).

`node tools/web/net_check.mjs` checks it in two processes, offline (`unshare -rn`, its header
has the command): the page's side against a fake module and socket (17 checks), then a native
`zigame net host <game> --headless --port 0 --ws-port 0` and headless Chromium opening the
page with `?join=ws://127.0.0.1:<port>` (no model: the page plays the host's `--model`, and its
log says so) — the join time (under 10 s is the bar), the digest
both sides log every 300 ticks, equal at every tick both logged with a key held on the page
across tick 300, no DESYNC line, the page's message when the host stops (killed by its PID)
and when nothing listens at the port. `--firefox [path]` opens the page in headless Firefox
instead (tools/web/bidi.mjs finds it as firefox_check.mjs does).
Measured 2026-12-08, every link without `&model=` (Chromium 156 headless on the Linux machine,
the ReleaseFast host, the fighter `afterimage`): **27/27** under lockstep and under rollback, the
page logging "the host plays lockstep" / "the host plays rollback"; page open to joined 461 /
432 ms and to playing 564 / 535 ms; the digests equal at ticks 300 and 600 (lockstep
`4e5e5eeb4f229ccd`, `8c816da3363a3c85`); the page said the host had left 3 / 5 ms after its
process ended. Headless Firefox 157 under rollback: **27/27**, joined 380 ms, playing 1,105 ms,
the host gone 44 ms. Rollback with physics in the scene, measured 2026-12-23 (Chrome 159
headless on a machine that draws in software): `--example knockabout`, whose workers are
ragdolls, and `--example swarmfall`, **27/27** each.

With `--serve` the second part is a dedicated server instead: `zigame serve <game> --bind
127.0.0.1 --port 0 --ws-port 0`, a bot joined over UDP and one over `ws://` (neither naming a
model), and the page
opened from `?join=ws://127.0.0.1:<port>` on a game the check makes (a floor,
four player bodies, two crates; the server logs where each body is every second). It measures
page open to playing (under 10 s), the bots and the page playing the server's state sync, the
page's held key moving its own body on the server, the page's corrections (under 10 cm), no
DESYNC anywhere, a `&model=lockstep` page refused with the server's model named and the link
without `&model=` offered, the page joining again, and its message when the server stops.
Measured 2026-12-08, the page in Chromium 156 and in Firefox 157: **28/28** each; open to
playing 367 / 469 ms, again 133 / 220 ms; the page's body from x 1 to 12.84 / 12.94 m on the
server for two seconds of D held (6 m/s: D is the `right` action and the Horizontal axis); its
corrections at most 0.06 cm (mean 0.01–0.02 cm, 279 / 241 snapshots by tick 600), the bots' at
most 0.11 cm; the page said the host had left 2 ms after the server's process ended. Where a
machine draws in software the page can fall behind the server's clock and jumps forward while the
key is held: its corrections are a metre or two then, and that check fails (Chrome 159, 2026-12-23).

With `--module` there is no browser: Node plays the page's module (`tools/web/net_module.mjs`, over
wasi_game.mjs and the page's own `web/zigame-net.js`), pressing keys all the while, against a native
host and `--bots <n>` bots, or on a dedicated server (`--serve`). It checks that the match reaches
tick 660 (`--ticks`), that nobody says DESYNC, and in lockstep and rollback that the module's digests
are the host's and every bot's, and it prints how much memory the module took. `--project <dir>`
plays a copy of your own game: the quick way to see whether it has room in a page. `--again <ticks>`
has the game begin its level again that often, as one with several levels does.

### The same game: digests across targets

The web game's claim is numeric: the same recording reaches the same state digest,
frame for frame, as a native run. `node tools/web/digest_check.mjs --template top_down_2d
--physics 2d` checks it in one command (docs/TESTING.md → "The web build's digest check"):
the top-down template on Box2D, its Lua scripts (`math.sin` bobbing the pickups, the
counter), the title screen, keys and a stick — **601 frames, 591 distinct states, every
digest equal**, over Node's WASI and over the page's own
(`--wasi page`); and the unmodified template on Jolt, likewise 601/601 (final
`4a9b817bed7228ba`). **In a browser**, `node tools/web/play_check.mjs --template top_down_2d` plays the same
recording through the real page in headless Chrome with every
key typed as a keyboard event, the world drawn every frame: frame 0 on the canvas against
`zigame screenshot` of the same scene **mean |diff| 0.000/255, max 1**; every one of the
601 digests equal to native; no WebGPU error (docs/TESTING.md → "The web build in a
browser"). Box2D steps identically on x86_64 (SSE2) and wasm32 (its
scalar path): it is built with `-ffp-contract=off` for exactly this.

**The digest across targets.** The first run differed at frame 0 — before any step —
because `harness/digest.zig` hashed a row table's count as a `usize`, which is four bytes on
wasm32 and eight natively. It is a `u64` now (native digests unchanged: same bytes), and
`harness/digest_tests.zig` pins a world with row tables to one number that
`src/core_wasi_tests.zig` checks as wasm too. Anything hashed for a digest must have a
fixed width.

### Saves

A browser has no home directory and no environment, so a web game's saves live under the
WASI preopen **`/saves`**, one folder per game (`save/paths.zig` → `webSaveDir`:
`/saves/<slug>`). The page keeps them in the origin's **localStorage**: one key per file,
`zigame-saves:<path under /saves>`, holding its bytes in base64 (an empty folder is
`zigame-saves:<path>/` → ""), written whenever a file under `/saves` is closed after a
write, renamed, deleted, or a folder is made or removed, and read back into `/saves` before
the module starts. `?saves=off` (or `startGame({ storage: null })`) keeps them for the visit
only — what a check that must start from the same state every time asks for.

Why localStorage and not IndexedDB: WASI calls are synchronous and so is localStorage, so a
save is kept before `fd_close` returns, with nothing to await inside a frame; a game's saves
are kilobytes against the ~5 MB an origin gets. (Not with fur that scripts change: one mesh
changed all over, with maps of 1024 by 1024, takes 4 MB there. A second has no room, and that
save lasts until the tab closes.) A save is written in place, not beside the old one as
elsewhere: the storage changes a key whole or not at all, and two copies would need twice the
room. One origin may host many games (itch.io
serves every HTML5 upload from one host): the engine's `/saves/<slug>` keeps their FILES apart by
the project's name, and **a page only changes the keys it read or wrote itself** — until
2026-09-26 `save` deleted every `zigame-saves:` key its own game did not hold, another game's
saves on the same origin (or a second tab's newer one) included, and one key that was not
base64 failed the whole load and was then deleted. An unreadable key is
skipped and left alone. (Two games whose names have no ASCII letter or digit share the slug
`game`.) A browser that will not store (the quota, a private window) logs one
warning and the save lasts until the tab closes; so does one that refuses the storage
outright — a person who blocks site data makes *reading* `localStorage` throw, and
`browserStorage()` turns that into no storage and one warning instead of a page stuck on
"Loading…". Embedded, the storage is the iframe's **partition**: Chrome keys it by the
top-level site too, so a game on itch.io keeps its saves across reloads of its page there
and nowhere else ([On itch.io](#on-itchio)). Proven end to end by the gate harness:
Save on the pause screen, reload, and the title offers Continue.

### Sound

The web game's mixer is the `no_device` engine every headless host runs (miniaudio built
`MA_NO_DEVICE_IO` + `MA_NO_THREADING`): it mixes only when asked, and the page asks — the
route: the `noDevice` engine feeding an AudioWorklet. The log still says `audio:
no_device, <rate> Hz`; the page's `AudioContext` is the device.

- **The rate.** Before `zigame_web_start` the page makes its `AudioContext` and hands its
  `sampleRate` to `zigame_web_audio_rate`; `Host.start` makes the mixer at that rate
  (`game_host.zig` → `retuneAudio`: a new engine with the old one's buses, moved into the
  Session and the scripts before the scene loads, so nothing playing is lost). The only
  resampling is miniaudio's, per clip; nothing resamples the mix. A rate outside 8–192 kHz is
  answered with 48 kHz and the page makes its context again at that.
- **The autoplay rule.** A context made before the player has done anything starts
  `suspended` in every browser (Chrome and Firefox log a warning saying so). The page resumes
  it on the first `keydown`, `pointerdown`, `pointerup` or `touchend`, and tries on a gamepad
  press (browsers differ on whether that counts). Nothing is pulled while it is suspended, so
  a sound that started on the title is heard from its start with the first key.
- **The lead.** After every animation frame (`pump`), while the context runs and the tab is
  visible, the page keeps **80 ms** of mix queued ahead of the audio clock: it pulls exactly
  the frames the lead is short of — never more, or the mix would run ahead of the game —
  through `zigame_web_audio` into one `Float32Array` and posts it to the worklet
  **transferred** (`postMessage(message, [block.buffer])`: no copy). Where the worklet's
  queue ends is known exactly, not estimated: every 8 render quanta (~21 ms) the worklet
  reports the context frame it reached, the frames it still holds and the last block it
  received, and the blocks posted since come on top. A queue that ran dry (a stall) is refilled
  to the whole lead from now.
- **The worklet** (`web/zigame-audio.js`, processor `"zigame-mix"`, one stereo output) plays
  the blocks in order, 128 frames a quantum, and outputs **silence** when it has none: an
  underrun is counted, never filled by repeating a block. Its reports carry what it played —
  blocks received and finished, frames, frames of silence, underruns, the RMS and peak of the
  last window, `rmsPlayed` over every block frame since the start — and `zigame.audio.report`
  is the last one, which is what a check reads.
- **A hidden tab** suspends the context and pulls nothing (the game stops with
  `requestAnimationFrame` anyway); visible again resumes it. A context that never ran (no
  gesture yet) is not resumed by coming back.
- **Streams need their jobs run.** `MA_NO_THREADING` also takes away the resource manager's
  job thread, and a STREAMED sound — every `Music` track — posts a job to decode each page (1 s)
  after its first two. Nobody ran them, so a track fell silent after 2 s in the browser
  (measured: the last window's RMS 0.0000 after 4 s of a looping 3 s track). `readFrames` now
  runs the queued jobs before it mixes when the build has no threads (`audio/engine.zig` →
  `has_threading`, `runPendingJobs`: non-blocking, at most 16 a pull) — what miniaudio's own
  Emscripten device callback does. A decoded clip (an `AudioSource`'s default) never needed it.
- **One-way.** Nothing in `audio/engine.zig` writes the world and scripts cannot read
  playback, so pulling the mix never moves a digest: `game_host_tests.zig` plays the top-down
  template with a looping tone twice, pulling every frame and never, and the digests are equal
  on all 241 frames (a pull that wrote one field fails it at frame 1); the gate's 601-frame
  replay runs with the mix pulled from its first key.

A module without the three audio exports (an older build, the stand-in) or a browser without
Web Audio plays silent; `?audio=off` makes no context at all.

```
node tools/web/audio_check.mjs          # [--wasm <module>] [--zigame …] [--seconds 3]; also the gate's phase 6
```

Measured 2026-09-25 (Chrome 154 headless, a 48 kHz context): a project that makes a steady
sound — `zigame new --template empty`, a looping 440 Hz sine at `assets/tone.wav` on one
entity (with a `Spinner`, so its digest moves), `zigame build --web` — waits suspended with
nothing pulled; a real key press starts it; over 3 s the worklet played **3.05 s of the
tone's blocks at RMS 0.3453** (the tone is 0.345), peak 0.488, **0 underruns in 1152
quanta**, the lead read at 61–69 ms; the first block reaches it 20–160 ms after the key.
Driven frame by frame with sound and with `?audio=off`, the same key before the first frame:
the same digest after 90 steps (`a661f775…` → `2228f873…`, 74 368 frames pulled in the sound
run). A looping 3 s `Music` track (streamed) played 4.04 s at RMS 0.3453, the last window at
0.3438 — still sounding past its first two pages. The top-down template, which has no sound,
plays 2 s of blocks with every sample zero and no error. The module grew by 15.5 KB
(4 832 213 → 4 847 680 bytes, ReleaseSmall).

### Lua on wasm32-wasi

Every Lua error is a `longjmp` back to the `setjmp` in `luaD_rawrunprotected`: a script's
`error()`, a failed `pcall`, a Zig binding raising an error, the instruction budget's count
hook stopping a runaway loop. WebAssembly has no stack switching, so in wasm that pair is
the **exception-handling proposal**: LLVM lowers `setjmp` to a `try` and `longjmp` to a
`throw` of the `__c_longjmp` tag. Node 22 and every current browser run it.

The web Lua is `build.zig -> webLua`: the **same pinned Lua 5.4.8 tarball** zlua builds
natively (reached through zlua's own dependency, so they cannot drift), compiled by our
build rather than zlua's, with zlua's Zig binding (`src/lib.zig`) reused unmodified over our
own translation of `lua_all.h` for the target. Not a vendored fork: zlua's build script
defines `LUA_USE_POSIX` for every OS it does not name, which on WASI pulls `popen`,
`mkstemp` and `<sys/wait.h>` — none of which exist — and a define added from outside
cannot take one away. So the web Lua is ISO C Lua plus exactly what WASI needs. Each fix
was measured as the error it removes (Zig `0.17.0-dev.1963`):

| Fix | Without it |
| --- | --- |
| target feature `+exception_handling` | `setjmp.h: error: Setjmp/longjmp support requires Exception handling support` |
| `-mllvm -wasm-enable-sjlj` on the Lua sources | `wasm-ld: ldo.o: undefined symbol: setjmp` (and `longjmp`) — Zig does not pass it for you |
| `src/web/lua_wasi_support.c` defines the `__c_longjmp` tag | `wasm-ld: libc.a(rt.o): undefined symbol: __c_longjmp` — neither LLVM nor Zig's wasi-libc defines the tag on this pin |
| `src/web/lua_wasi_support.c` defines `tmpfile`, `tmpnam`, `system` (each fails the way C allows) | `wasm-ld: liolib.o: undefined symbol: tmpfile` (and `loslib.o`: `system`, `tmpnam`) as soon as anything opens `io`/`os` — the play-test runner opens every library; wasi-libc declares them and defines none |
| `-D_WASI_EMULATED_SIGNAL` | `signal.h: error: "wasm lacks signal support"`, then `lstate.h: unknown type name 'sig_atomic_t'` |
| `-DL_tmpnam=20` | `loslib.c: use of undeclared identifier 'L_tmpnam'` |

`LUA_USE_POSIX` unset also costs nothing the engine uses: a game script never sees
`io`, `os`, `package` or `debug` (`scripting/bindings.zig`). The play-test runner does
open them, so they link: `io.tmpfile()`, `os.tmpname()` and `os.execute()` answer with an
ordinary Lua failure instead (`os.clock` needs no stub — wasi-libc's `clock` links).
`src/web/lua_wasi_tests.zig` is the proof, run as wasm: a script's `error()` caught by
`protectedCall`, `pcall` inside a script, an error raised from a Zig binding unwinding
through the Zig frame, and the count hook stopping `while true do end` with the state
still usable afterwards.

### Running the web tier headless

`tools/web/run_wasi.mjs` runs any `wasm32-wasi` command module under Node's WASI, with no
npm package:

```
node tools/web/run_wasi.mjs <module.wasm> [--dir <guest>=<host>]... [-- <args>...]
```

It passes the module's exit code on, and a trap (an `unreachable`, an uncaught wasm
exception) exits 4 with the reason instead of a JS stack. `--dir /game=<path>` preopens
a real folder, the way the web host sees its project.

`tools/web/wasi_game.mjs` loads the game module itself the way a page does — WASI with the
project at `/game`, `_initialize`, the key table read from the module, `zigame_web_start`
— and wraps the ABI (`key`, `pointer`, `gamepad`, `resize`, `frame`, `digest`) for Node
scripts; `tools/web/digest_check.mjs` is built on it. Node's `console.log` is asynchronous
on a pipe: a trap that ends the process swallows the lines before it, so these scripts
write with `writeSync`.

## Building for the web

```
zigame build <dir> --web [--wasm <path>] [--out <path>] [--name X]
```

```
<out>/<Name>-web/          the page, for any static host
  index.html               the canvas and the message line
  zigame.js                the page's runtime (above)
  zigame-ui.js             paints the screens and the HUD
  zigame-typing.js         typing into the game's text fields ([Typing](#typing))
  zigame-touch.js          the touch controls on a phone ([Touch controls](#touch-controls))
  zigame-audio.js          the AudioWorklet processor the sound plays through
  zigame-net.js            joins a match over the page's WebSocket (`?join=ws://host:port`)
  zigame-webgpu.js         the WebGPU bridge
  wgpu-layout.js           the bridge's wasm32 struct offsets
  fonts/Geist-Regular.ttf, Geist-Bold.ttf, GeistMono-Regular.ttf
  zigame.wasm              the game module (`zig build web`)
  game.tar                 the project, the single-file payload's layout
<out>/<Name>-web.zip       the same files with index.html at the zip's root — itch.io's rule for an HTML5 upload
```

(`<out>` defaults to `<dir>/dist`, as for every build.) `src/package/web.zig` does it, and
there is no compile step: the page files are embedded in the zigame binary (`web/page.zig`,
the `web_page` module — a module can embed only files under its own folder, so it lives
beside them); the faces are the design system's Geist, which dvui_ds already embeds
(`src/web/faces.zig` picks them at comptime and `main.zig` hands them to the core layer,
which cannot import the design system; a test binary ships none and the build says the
page's text will fall back to the browser's sans-serif); `game.tar` is
`src/package/web_archive.zig` — `zigame-launch.json` first, then the project under `game/`,
sorted, times zeroed, the folder bundle's skip rules (`.zigame/`, `.git/`, `dist/`, the agent
files, players' sample saves in `tests/saves/`, `.blend` sources, signing certificates; a nested
`.zigame/` or `.git/` never even entered).

**The module** is `--wasm <path>`, else `ZIGAME_WEB_WASM`, else `web/zigame.wasm` beside the
running zigame's folder (`zig-out/web/` from `zig-out/bin/`, where `zig build web` puts it;
the prefix is taken by name, never through `<exe dir>/..`, which Linux resolves through the
folder itself), else the module this engine pins ("The browser module in a release" below).
It is checked before anything is written — WebAssembly, every export the
page calls (and the bridge's four when it imports from `"wgpu"`), imports only from WASI and
`"wgpu"` — and a wrong file is refused with what it lacks ("it does not export
zigame_web_start, which the page calls (is it the web build of the engine, `zig build
web`?)"). The check runs where `usize` is 32 bits too: the publish op reaches it inside the
web build (`package/web_wasm_tests.zig`, in `web-test`).

A project with native code is linked into the module (below, "Native code"). Refused, like every build: a project
`check` refuses; a folder that is not a previous web build (never emptied). A 3D-physics game builds like any other — the module has Jolt; one
built with `-Dweb-jolt=false` refuses it when it starts, and the page says so. `--web`
builds on its own (with `--single-file` and the platform flags it says so and stops).

**Where it plays.** A page opened from a file cannot fetch its game (`file://`): serve the
folder over http — any static host, or `npx serve`, or the gate harness's server. On
itch.io: a new upload of kind HTML, the zip, and "This file will be played in the browser"
ticked once on the page; `/publish`'s **Web** target builds the same zip into a release and
`butler push`es it to the `html5` channel (docs/PACKAGING.md → "Web").

### The browser module in a release

A downloaded editor has no source tree to run `zig build web` in, so the engine's release
carries the module and the engine pins it like a runtime (docs/PACKAGING.md →
"Cross-packaging"):

- **The release.** `.github/workflows/release.yml`'s `web` job runs `zig build web`
  (ReleaseSmall, Jolt in), builds a `top_down_2d` template for the browser with it as a smoke
  test (and links a project's own Zig into it), and attaches it as `zigame.wasm`
  with its size and SHA-256, and the engine archive beside it as `libzigame-web.a`. The `runtime` jobs run after it and write both
  entries into the version's pin before they build, so every downloaded editor already names
  the module and the archive of its own release; the `pin` job puts the same entries in
  `runtimes.json` (a warning in the run's summary when the archive's job failed), and the
  Linux job builds the smoke project with `--web` and no `--wasm`, which downloads the
  module from the release the way a player's editor would, and a project with
  `src/root.zig` with `--web --trust`, which downloads the archive and links it.
- **The pin.** `src/package/runtimes/<engine>.json` gains a top-level `"web"` entry beside
  `"targets"` (`url`, `size`, `sha256`, held to the runtimes' rules), and a `"web_archive"`
  entry for the engine archive; a pin without either still parses (a zigame older than the
  archive refuses a pin that names one, so pin a release with the zigame of that release).
  `zigame runtimes pin <tag>` downloads and checks both, and `zigame runtimes ls` lists them
  as `web` and `web_archive`.
- **The lookup.** `zigame build --web` and `/publish`'s **Web** target take `--wasm`, then
  `ZIGAME_WEB_WASM`, then `web/zigame.wasm` beside zigame, and only then the pinned module:
  from the per-user cache (`<cache>/web-<first 16 hex of the digest>/zigame.wasm`, re-hashed
  on every use) or downloaded once and checked for size, SHA-256 and WebAssembly's magic
  before it is renamed into place (`runtimes.ensureWeb`). The CLI prints `web module:
  downloading <size> from <url>` and then where it came from; the sheet's plan says "downloads the
  pinned browser module first". Offline with nothing cached, the target says why.
- **The archive's lookup.** For a trusted project with `src/root.zig`, `zigame build --web`
  and the **Web** target take `libzigame-web.a` beside the module they use, else the pinned
  archive, cached at `<cache>/web_archive-<16 hex>/libzigame-web.a` and checked the same way
  (an ar archive's `!<arch>` magic, `runtimes.ensureWebFile(.archive)`). The CLI prints
  `engine archive: downloading <size> from <url>`; the plan says "downloads the pinned engine
  archive first".
- **Tests** (`runtimes_tests.zig`, `publish_ops_tests.zig`) use a fake fetcher, never the
  network: fetched once then cached, a wrong digest, size or format refused with nothing left
  in the cache, a pin without the module, the canonical form, `pinFromRelease` checking it,
  and the Web target publishing from the pinned module; the same for the archive (its own
  cache folder, the wrong format, a pin without one), and the exact `runtimes.json`
  release.yml writes parsing and rendering back byte for byte.

### Native code

A project's Zig (`src/root.zig`, docs/PROJECT_FORMAT.md → "Native code") is a
shared library everywhere else, and a page cannot load one. So the browser build **links it**
`zigame build --web` and `/publish`'s **Web** target compile `src/` into the
module itself, and the page runs its components and systems with the desktop's digests.

**How it is built.**

1. **The engine archive.** `zig build web` installs `web/libzigame-web.a` beside
   `zigame.wasm`: the host (`src/web/host.zig`), the engine, Lua, Box2D, Jolt and miniaudio as
   one wasm32-wasi archive. A Zig static library holds its own object and its modules' C (Lua)
   but not the libraries it links, so `build.zig` merges those in with `zig ar qcLs`; libc,
   libc++ and compiler_rt come from the pinned Zig at the link. **`zigame.wasm` itself is
   linked from that archive** (no project, one forced export), so the engine is compiled
   once and every `zig build web` proves the archive links. A release ships the archive and
   the engine pins it, so a downloaded zigame links too ("The browser module in a release").
2. **The entry is a weak symbol.** On wasm the engine refers to `zigame_native_module`
   through `@extern(?Entry, .{ .linkage = .weak })` (`native.zig` → `linkedEntry`): null
   when nothing is linked, so the engine's own module behaves exactly as before (the same 51
   exports, no new import). When a project is linked in, the Session's native code
   (`Native.create`) finds the entry and `start` installs it with `installLinked`, the path a
   loaded library takes after `LoadLibrary`, minus the library.
3. **The link** (`native/web_link.zig`): the pinned Zig (found as `build_native` finds it)
   compiles the same three modules as the desktop build (the SDK, the generated root and
   `src/root.zig`) and links them with the archive: `build-exe -fno-entry
   -mexec-model=reactor -rdynamic --export-table`, an `--export=` for each symbol the page
   calls (nothing in the project refers to the engine, so they pull its objects in),
   `-target wasm32-wasi -mcpu generic+exception_handling -O ReleaseSafe -fstrip`, `-lc
   -lc++`. The result goes to `.zigame/native/web/<hash>/zigame.wasm`, keyed by the sources,
   the target and the archive's bytes: an unchanged project is not compiled again. It is held
   to `web.checkModule` like any module before anything is written.
4. **Validation** builds the project's components for this machine first (as the desktop
   bundle does), so a scene that uses them checks out.

**Refused, in a sentence, before anything is written:**

- a project this person has not trusted (`Session.trusted`; the CLI settles it as every
  command that could run a project's code does: `--trust`, the terminal's question, or
  untrusted). Its Zig is never built, for the browser either;
- no `libzigame-web.a` beside the module and none pinned (a release made before 2026-12-09,
  or a build whose `pin` job warned it had none): build both with `zig build web` and name
  that module with `--wasm`;
- no pinned Zig, with where it looked; a `src/` that does not compile, with its
  `src/root.zig:<line>` errors.

The publish plan says the first two before a build (`webLauncher`).

**What changes at run time:** there is no setjmp guard on wasm, so a panic in a native system
traps the module (the page shows the trap and the game stops) instead of faulting it; an error
a system returns still faults it (`Native.tick` reads the failure it was told about). There is
no rebuild in a tab: the linked module is the build.

**Checked.** `zig build web-test` runs `native/native_tests.zig` as wasm32-wasi: a module
compiled into the binary registers after the built-ins, ticks deterministically, faults on a
returned error and swaps with the world kept. The core tier refuses an untrusted project, a
missing archive and a missing compiler (`package/native_package_tests.zig`). End to end, offline:

```
node tools/web/native_check.mjs [--zigame zig-out/bin/zigame] [--wasm zig-out/web/zigame.wasm] [--chrome <path>] [--no-browser]
```

It makes the top-down template on Box2D, gives it the example's `src/root.zig` (`Wobble`) and
a "Buoy" that wobbles, builds it with `zigame build --web`, and holds the linked module to the
native run frame for frame. 2026-12-09 on Linux (Chromium 155 headless, `unshare -rn`):
**601 frames, 591 distinct states, every digest equal** (final `800433641d7a278a`) over Node's
WASI; the same project with its system taken out parts from them at frame 11, the first
frame after Play, so the system is in those digests; the engine's own module does not start
the project (`zigame_web_start` answers -3: it has no `Wobble`); and `play_check` passes 8/8
on the linked module in the real page.

## On itch.io

```
node tools/web/embed_check.mjs [--zigame zig-out/bin/zigame] [--wasm <module>] [--zip <built -web.zip>] [--out <dir>] [--only run,focus,keys,saves,allow,profiles] [--page web]
```

(`--page web` serves the working tree's page files over the zip's: a change to `web/*.js` is
checked without rebuilding zigame, which embeds them.)

The gate plays the folder as a plain tab. itch.io serves it another way, and the embed check
builds that shape locally and plays the unmodified top-down template in it (headless Chrome at
a device pixel ratio of 2, `--force-device-scale-factor` so the iframe gets the ratio too). What
itch.io does was read from its own pages on 2026-09-25 (`tools/web/itch_host.mjs` cites each):

- **The upload is the zip, unpacked on its CDN** (`html-classic.itch.zone/html/<id>/`): the
  page asks for every file by a relative URL; a file that is not there is a **403**, not a 404;
  `html js css svg wasm wav glb pck` are gzipped on the way. The check reads the zip `zigame
  build --web` wrote — in memory, every CRC checked — and serves it that way on `127.0.0.1`.
- **The game page embeds it in an iframe** of the developer's size (`index.html?v=<n>`) with
  `allow="autoplay; fullscreen *; geolocation; microphone; camera; midi; monetization;
  xr-spatial-tracking; gamepad; gyroscope; accelerometer; xr; cross-origin-isolated;
  web-share"` and `allowfullscreen`, behind **"Run game"** (its "Click to Play", on by
  default). The button swaps a placeholder for the iframe and **focuses the iframe 100 ms
  later**; the generated **Fullscreen** button requests fullscreen *for the iframe*, from the
  game page, and focuses nothing. The check's game page is on `http://localhost` — another
  *site* from `127.0.0.1`, so the game is a cross-site iframe: its own process (a separate
  DevTools target), its own storage partition.

What that changes, and what the page does about it:

| The embed | Measured | The page |
| --- | --- | --- |
| the keyboard | keys go to whichever document has the focus. After "Run game" itch's focus reaches the game: Enter on the title starts it with no click on it. Chrome's `document.hasFocus()` in the game answers **false** until that first key although the keys already arrive, so it cannot say where the keyboard is. A click anywhere else on the game page — or on itch's Fullscreen button — takes the keys (Space and the arrows scroll that page) | **"Click to play"** over the top of the canvas on the window's `blur`, gone on a key, a click or its `focus` (`focusHint`) |
| itch's focus after the game's | when the game is up before itch's 100 ms focus (a reload with everything cached), the game has focused its canvas first, and Chrome hands it itch's focus as a `blur` with no `focus` while the keys still come: "Click to play" came up over a game that had the keys (3 rounds of 3, reproduced with `?focus=none` and the focus given the moment the game started). Waiting 300 ms before the game's own focus instead was tried and lost keys: a fresh profile's pause-screen keys after the first went nowhere | a `blur` in the first 500 ms after the start focuses the canvas again, no hint (`focusHint`'s settle window); later a blur shows the hint |
| "Click to Play" off | nothing on the game page focuses the iframe; the game takes the keyboard itself once started (Chrome lets a cross-origin iframe focus itself), so keys typed while it loads go to the game page | — |
| storage | an iframe's `localStorage` is partitioned by the top-level site: Save, a reload of the game page and "Run game" again bring Continue back; the same origin opened as a top-level page sees no save. **Third-party cookies blocked** (Incognito's default): the cookie is refused, the saves still come back. **All site data blocked**: reading `localStorage` throws a `SecurityError` — the page stayed on "Loading…" | `browserStorage()`: no storage and one warning; the game starts and its saves last for the visit |
| `allow=` | itch's list: the Gamepad API answers. Chrome 154 lets a cross-origin iframe have the Gamepad API without `gamepad` in `allow=` too; a host that **denies** it (`gamepad 'none'`, a `Permissions-Policy` header) makes `getGamepads()` throw — the game stopped on its first frame | `pollGamepads` asks once, warns, plays without pads |
| autoplay | with itch's `autoplay` the "Run game" click counts for the iframe: an `AudioContext` made in it starts `running`; without `autoplay` it starts `suspended` and runs after a key in the game. The page makes no sound yet (miniaudio has no device on the web), so nothing depends on it today | — |
| the size | the canvas is the 960×600 iframe × the ratio (1920×1200); itch's Fullscreen button and the game's own `requestFullscreen()` (allowed by `fullscreen *`) both reach the surface (2560×1920); the embed resized to 800×450 gives 1600×900 | the `ResizeObserver` (unchanged) |

Measured 2026-09-25 (Chrome 154 headless, NVIDIA, the engine's module from master 463458b):
**33/33** — nothing downloaded before "Run game"; 60.1 steps and 60.1 frames a second in the
iframe after the first second (the first frames build the pipelines, ~0.5 s, as at the top
level); all ten files asked for by relative URL, none missing; keys typed while the game page
had the focus left the digest at the no-input `baa5720e6ae3df10`, the same keys after a click
on the iframe gave `b7bf98a84e2d5775` (what the gate's keyed run gives); a real click on the
title's Play at the rectangle the engine's layout gave it started the game. Captures in `--out`
(default `.zig-cache/web-embed/`): `host.png` (the game page before "Run game"),
`embedded.png`, `unfocused.png` ("Click to play"), `fullscreen.png`, `continue.png`,
`blocked.png`, `result.json`.

**What only a real upload can show:** itch's own CDN headers (its content types for `.tar` and
`.ttf`, caching, the gzip it really applies) and https (localhost stands in for a secure
context); the rest of itch's game page (its scripts, ads, theme, the real button styles —
the check reproduces the embed only); its "SharedArrayBuffer support" option (COOP/COEP; the
single-threaded module does not need it); a phone, where itch launches every HTML5 game in
fullscreen (touch arrives as the pointer; there are no on-screen keys); and Firefox and
Safari, whose focus and storage rules the check did not drive.

## Browsers

The page needs WebGPU. Browsers that have it switched on, with the version it came in, as
the group that makes WebGPU
[lists them](https://github.com/gpuweb/gpuweb/wiki/Implementation-Status):

- **Windows:** Chrome and Edge 113, Firefox 141.
- **macOS:** Chrome and Edge 113, Safari with macOS 26, Firefox 147 on Apple silicon.
- **Linux:** Chrome alone, and it depends on the graphics card: a newer Intel one from 144
  on, NVIDIA on Wayland from 147 on. Firefox has it switched off.
- **iPhone and iPad:** Safari with iOS 26 and iPadOS 26.
- **Android:** Chrome 121, on most phones from Android 12 on.

Everywhere else the page says that the browser has no WebGPU, and which ones to use.

Which browsers play the packaged game — measured on a test machine (Windows 11, NVIDIA
Lovelace), 2026-09-25, over the same `zigame build --web` folder of the unmodified top-down
template:

| Browser | WebGPU | Measured by | Result |
| --- | --- | --- | --- |
| Chrome 154, headless | yes; prefers `bgra8unorm` | `node tools/web/gate.mjs` | **34/34** |
| Firefox 156.0.1, headless | yes, with two preferences (below); prefers `bgra8unorm` | `node tools/web/firefox_check.mjs` | **34/34** |
| WebKit — Playwright 1.63.0's Windows build (revision 2359), **not Safari** | no: `navigator.gpu` is missing | `node tools/web/webkit_probe.mjs` | the page's no-WebGPU sentence |
| Safari 26.6 (macOS 26.6, Apple M5), a real window | yes, on by default; prefers `bgra8unorm` | `node tools/web/safari_check.mjs` | **34/34** with the screen awake and unlocked; the 601 replayed frames equal to native ([Safari](#safari)) |

Re-measured for the 1.0 release, 2026-12-05, on the Linux workstation (Radeon 8060S, Mesa), offline
(`unshare -rn`), over the 1.0 candidate's module: **Chromium 155 headless** `gate.mjs` **34/34** and
`embed_check.mjs` **33/33**, **Firefox 157.0 headless** `firefox_check.mjs` **34/34** (601 recorded frames, every
digest equal to the native build's), and `page-tests.mjs` **44/44**. On the Mac (Apple M5), 2026-12-06, the
same module in **Safari 26.6** over classic WebDriver (`safari_check.mjs`): **34/34** (601 recorded frames, every
digest equal to the native build's; [Safari](#safari)).

On Linux and macOS, over the same tools: **Chromium 154 headless on NixOS**
(Radeon 8060S, with `chrome.mjs`'s Vulkan switches; prefers `rgba8unorm`) passes the gate
34/34, the itch.io embed 33/33, the play check 8/8, sound 8/8 and the digest check; **Chrome
155 headless on an Apple M5** (prefers `bgra8unorm`) passes the gate 34/34, the play check
8/8, sound 8/8 and the digest check, and the embed 30/30 with its three fullscreen checks
not measurable: headless Chrome on macOS grants no fullscreen, not even to a plain page on a
real click ("not granted", screen locked or not), so `embed_check.mjs` asks the browser
first and skips them, saying why, where it refuses. A Chrome with a real window, started in
the background on an otherwise empty screen, refused it the same way (tried 2026-11-12;
the run phase's other 15 checks passed in it). **Chrome's headless shell** grants it,
and on it those three pass on the M5 (itch's button: the game follows to 1280x960 CSS, a
2560x1920 canvas, still running; a click in fullscreen gives the keys back; the iframe's own
request is granted):

```
npx --yes @puppeteer/browsers install chrome-headless-shell@stable --path .zig-cache/web-browsers   # a download, nothing installed
CHROME=<that chrome-headless-shell> node tools/web/embed_check.mjs --only run
```

The shell renders in software unless given `--enable-gpu` and keeps a cross-site iframe in
the page's process unless given `--site-per-process`; `chrome.mjs` passes both (desktop
Chrome does both already). It ignores a profile's cookie settings, so the embed's two
blocked-cookie checks belong to Chrome itself.

### Firefox

```
npx --yes @puppeteer/browsers install firefox@stable --path .zig-cache/web-browsers   # a download, nothing installed
node tools/web/firefox_check.mjs [--firefox <path>] [--zigame …] [--wasm <module>] [--site <built web folder>] [--out <dir>]
```

The gate's phases, unchanged (`gate.mjs` → `runGate`, sound included), with headless Firefox driven over
**WebDriver BiDi** by `tools/web/bidi.mjs` — Node's own `WebSocket`, no npm: `session.new`,
`browsingContext.navigate` / `setViewport` (the device pixel ratio and the resize) /
`captureScreenshot`, `script.evaluate` (its `RemoteValue` turned back into plain data),
`input.performActions` for real key events (a `KeyboardEvent.code` becomes the WebDriver key
value — Enter is U+E006; U+E007 would be NumpadEnter) and `log.entryAdded` for the console.
Firefox is `--firefox`, `$FIREFOX`, the newest one in `$ZIGAME_BROWSERS` (default
`.zig-cache/web-browsers/`) or an installed one; its profile is a fresh folder in
`$ZIGAME_PROFILES` (else the OS temp folder), removed afterwards. Captures in
`.zig-cache/web-firefox/`.

**Measured: 34/34** (master 407305c's page and module, sound in) — 60.3 steps and 59.8 frames a
second at 1280×800 (headless Firefox paces animation frames at 60); the keyed 120-step digest
`b7bf98a84e2d5775`, the same as Chrome's; all 601 frames of the recording equal to native (591
distinct states, final `4a9b817bed7228ba`, 1.5 s); Play at [544,402,192,42] 100 % painted;
"Pickups: 1 / 3"; a save read back as Continue. **Sound:** the `AudioContext` waits
`suspended` with nothing pulled until the first key — a WebDriver key counts as the gesture —
then the AudioWorklet plays 3.05 s of the tone at RMS 0.3453, peak 0.488, 0 underruns in 1152
quanta, the lead at 69 ms (48 kHz); the same digest with and without sound (`a661f775…` →
`2228f873…`); a streamed `Music` track still at RMS 0.3472 after 4 s; the top-down page plays
zeros. (Before the merge of the sound: 26/26, the same numbers.) Against Chrome's captures of
the same frames: mean |diff| 0.037/255 (the replayed frame) to 0.075/255 (the Continue title),
0.12–0.25 % of pixels off by more than 8 — text edges on the 2D layer.

What Firefox found, each measured, and what changed:

- **No adapter headless.** `requestAdapter()` answers null with the defaults. A headless
  Firefox has no GPU process (hardware compositing is "blocked by headless mode"), so WebGPU
  has to be let into the parent process — `dom.webgpu.allow-in-parent` (without it: *"WebGPU
  is disabled by blocklist."*) — and on Windows its D3D12 backend then looks for the adapter
  the compositor uses, which a software compositor has not got (*"Failed to find D3D12 adapter
  with the same LUID that the compositor is using!"*): `dom.webgpu.wgpu-backend = "vulkan"`.
  With both (`bidi.mjs` → `firefoxPrefs`) the hardware adapter draws, not the fallback, and the
  canvas is in `captureScreenshot`. A person's Firefox needs neither.
- **An `rgba8unorm` canvas takes the whole browser down.** Firefox's software compositor
  (`RenderCompositorSWGL` — headless, and any Firefox on software WebRender: a blocklisted
  GPU, a VM, a remote desktop) aborts with *"MOZ_RELEASE_ASSERT(false) (Unhandled external
  image format)"* (the crash annotation, `MOZ_CRASHREPORTER_NO_REPORT=1`); a bare page that
  clears one `rgba8unorm` canvas reproduces it, a `bgra8unorm` one does not. The bridge offered
  both formats and `surface_format.choose` took RGBA straight in. It now offers only
  `getPreferredCanvasFormat()`, so a BGRA-preferring browser gets the engine's present pass
  (`check.mjs` holds that route equal to the offscreen frame; 37/37 after the change). Test:
  page-tests "bridge: the canvas surface offers only the browser's preferred format".
- **A second visit never started.** On the next page load (the gate's `?drive=manual`), a
  `url()` face's `FontFace.load()` never settled — Firefox made no request — and `startGame`
  waited on it forever with the module already playing (`state` stuck at `loading`). The page
  now fetches each face's bytes and builds the `FontFace` from them, as it already did for the
  project's own fonts. Test: page-tests "faces: every face is made from its bytes".
- **A new profile asks Windows to pin Firefox to the taskbar** on its first start (the
  onboarding message `PIN_FIREFOX_TASKBAR_WIN_OS_PROMPT`; a headed run logged the WinRT
  `RequestPin` failing). `firefoxPrefs` turns the onboarding messages off.
- **The focus hint** (measured with the merged page, not a check): hidden at the start, "Click to
  play" after a `blur` past the settle window, gone on a key, and a real BiDi click on it hides
  it and gives the canvas the focus. Headless Firefox's `document.hasFocus()` answers false the
  whole time while the keys arrive — one more reason the page reads the events, never that.
- Noted, not changed: Firefox warns once that the module's legacy exception-handling `try` is
  deprecated (*"recompile to use the 'try_table' instruction"*) — Lua's setjmp/longjmp
  lowering; it runs. Firefox hides `adapter.info` (empty strings: the report line says
  "adapter info hidden"). Headed, `browsingContext.setViewport` never answers (Firefox 156,
  Windows), so `bidi.mjs` is headless only. Running any Firefox creates an empty
  `%LOCALAPPDATA%\Mozilla\Firefox` and writes its crash helper's store under
  `%APPDATA%\Mozilla\Firefox\Crash Reports\glean` (and `LastCrash` there when it crashes),
  throwaway profile or not.
- Tracing: `ZIGAME_BIDI_DEBUG=1` prints every BiDi message and Firefox's own stdout and stderr
  (synchronously — a run killed by a timeout keeps its last lines); `MOZ_CRASHREPORTER_NO_REPORT=1`
  keeps a crash's minidump and its `.extra` annotations (`MozCrashReason`) in the profile's
  `minidumps/`.

### Safari

```
node tools/web/safari_check.mjs [--driver <safaridriver | chromedriver>] [--webdriver <http://127.0.0.1:port>] [--chrome <path>]
                                [--zigame …] [--wasm <module>] [--site <built web folder>] [--out <dir>]
```

The gate's phases, unchanged (`gate.mjs` → `runGate`, sound included), with the browser driven
over **classic W3C WebDriver** — HTTP and JSON, the only protocol `safaridriver` speaks — by
`tools/web/webdriver.mjs` (Node's own `fetch`, no npm): `POST /session`, `POST /url` (the load
event is the session's page-load strategy), `POST /execute/async` for the page's own drive and
digest API (each expression awaited and answered as JSON made in the page, so a BigInt comes
back as a number), `POST /actions` for real key events (each key on its own key input source,
after a pause tick, its key staying down between calls — Safari's reasons below; `bidi.mjs`'s
`webDriverKey` makes the key value, Space is U+E00D), `POST /window/rect` for the resize and
`GET /screenshot` for the canvas's pixel statistics. The driver is `--driver`, else
`/usr/bin/safaridriver` on macOS — started inside the person's graphical session through
`tools/mac/in_session.sh` (a driver started from SSH cannot open Safari) and stopped afterwards —
else `$CHROMEDRIVER` or a chromedriver on `$PATH`; `--webdriver` uses one already listening.
Captures in `.zig-cache/web-safari/` (`.zig-cache/web-webdriver/` with chromedriver).

What classic WebDriver cannot do, and what stands in:

- **No console stream.** After each load the driver puts a hook in the page that records
  `console.*`, uncaught errors and unhandled rejections, and takes the module's own lines the
  page kept from its start (`zigame.log`); each answer from the page brings what it recorded
  since the last. A line the page's own scripts log before the load event is not seen; no check
  reads one (the stand-in's visit lines, the one check that reads the console, are the module's).
- **WebGPU and WGSL errors** are the page's own capture (`uncapturederror`,
  `getCompilationInfo`, into `zigame.bridge.errors`), which the gate's checks read anyway.
- **The device pixel ratio cannot be set**: Safari's is the display's (2 on a Retina screen, the
  ratio the gate asks for); chromedriver's Chrome gets it by `--force-device-scale-factor`.
- **The viewport** is set through the window's outer size, corrected by the inner size the page
  measures; a ratio or a size that could not be had is printed as a `note:` before the summary.
- **No headless Safari**: it opens a real window — on the person's screen — for the run; it needs
  Safari → Settings → Advanced → "Show features for web developers", then Develop → "Allow Remote
  Automation".

**Developed and measured without a Mac** (the Linux workstation, offline in
`unshare -rn`): against **chromedriver 154.0.8037.97** driving headless Chromium 154 —
`CHROMEDRIVER=<chromedriver> node tools/web/safari_check.mjs --chrome <chromium>` — **34/34** with
the engine's module (59.9 steps and 58.4 frames a second at 1280×800; the keyed 120-step digest
`a6726d311582ae90`; all 601 recorded frames equal to native, 591 distinct states, final
`4ca502f816839ac2`, 2.1 s; the tone at RMS 0.3453 with 0 underruns) and **20/20** with the
stand-in (its visit lines read through the page-side console). As root — that offline run's user
namespace — Chrome will not start without `--no-sandbox` ("Running as root without --no-sandbox
is not supported"), which `chromeCapabilities` passes then and only then. The same 34/34 after
the key change below.

**Measured in Safari 26.6** (macOS 26.6, Apple M5, the built-in Retina display, device pixel
ratio 2; 2026-12-06, the engine's module of the 1.0 candidate, `zigame` from the Mac's master
build). WebGPU is on by default: the adapter answers (`adapter.info` vendor "apple"), the canvas
prefers `bgra8unorm`. Safari opens its automation window over the person's other windows for the
run and closes it after.

- **With the screen awake** (the first run, before the key change): **32/34**. Live: 59.8 steps
  and 59.8 frames a second at 1280×800, no WebGPU or WGSL error, every import implemented, the
  canvas its box × 2 and drawn (471 colours), ArrowRight held and released on a `blur`, the
  500×300 resize giving 1000×600 still running. Digest: the keyed 120 steps give
  `a6726d311582ae90`, the same as Chromium's and Firefox's, again after a reload. The title's
  Play 100 % painted; Save, then Continue after a reload. Sound: the context waits `suspended`
  until a key, then the AudioWorklet plays 3.03 s of the tone at RMS 0.3453, peak 0.488, 0
  underruns in 1136 quanta, the lead at 67 ms (48 kHz); a streamed `Music` track still at RMS
  0.3433 after 4 s; the top-down page plays zeros. The two failures were the driver's keys: the
  recording's replay left the page at frame 82 (page `30d9bb7158402916`, native
  `a061d3f270964460` — the D held from frame 20 never came up), and the with-and-without-sound
  digest check timed out waiting for its key to start the sound.
- **With the key change** (the second run; the display had gone to sleep during it and locked
  the screen, so the page was hidden — no animation frames, black screenshots, the sound refused
  to start, as macOS does to any page then): every phase that drives frames itself passes — **all
  601 recorded frames equal to native** (591 distinct states, final `4ca502f816839ac2`, 9.0 s),
  "Pickups: 1 / 3" after the recording, the keyed digest `a6726d311582ae90` twice, Save and
  Continue.
- **The release run** (the third, with the key change, the screen unlocked, under
  `caffeinate -d`, which holds the display only while it runs): **34/34**. Live: 59.8 steps and
  59.8 frames a second at 1280×800, ArrowRight held and released on a `blur`, the 1000×600
  resize still running. The keyed digest `a6726d311582ae90` again after a reload; **all 601
  recorded frames equal to native** (591 distinct states, final `4ca502f816839ac2`, 2.6 s);
  "Pickups: 1 / 3"; Save, then Continue. Sound: `suspended` until a key, then 3.03 s of the tone
  at RMS 0.3453, peak 0.488, 0 underruns in 1144 quanta, the lead at 75 ms; the same digest with
  and without sound (`189de12de9e0b866`); the `Music` track at RMS 0.3469 after 4 s; the
  top-down page plays zeros.

**What Safari's WebDriver does to keys** (Safari 26.6, measured with the page's own key listeners;
real keyboards are not affected — these are the automation's): a printable key's `keyUp` sent as
the first tick of a `POST /actions` fires no `keyup` (after a pause tick it does); one key input
source holds one printable key — a second one pressed on it replaces the first with no `keyup`, and
a later `keyUp` of ArrowRight on that source fired `keyup KeyD` instead; Space typed as `" "` arrives
with `code` "Unidentified" (U+E00D gives "Space"). `webdriver.mjs` → `keyActions` therefore sends
each key on its own source after a pause tick. Still out of reach: a printable key pressed while a
non-printable one is down on another source fires no `keydown` (its `keyUp` later fires a
`keyup`); no gate phase types one, and the driver prints a `note:` if one is typed.

### WebKit (not Safari)

```
PLAYWRIGHT_BROWSERS_PATH=<dir> npx --yes playwright install webkit      # a download, nothing installed
node tools/web/webkit_probe.mjs [--webkit <Playwright.exe>] [--site <built web folder>] [--timeout 60]
```

Playwright's WebKit for Windows is WebKit's own Windows port (its MiniBrowser, with Playwright's
patches) — another port and another graphics stack than Safari's, so it says nothing about
Safari. The probe needs no protocol client: it opens WebKit headless on a page it serves, and
the page POSTs back what it found (user agent, `navigator.gpu`, an adapter and its info, the
preferred canvas format, a device, a cleared canvas). **Measured** (Playwright 1.63.0, WebKit
revision 2359; the user agent is frozen at `AppleWebKit/605.1.15`): **`navigator.gpu` is
missing** — in a secure context, with WebGL2 present. The WebGPU bindings are compiled in
(`GPUAdapter`, `requestAdapter` in `WebCore.dll`) behind the experimental preference "Enable
WebGPU" (`WebGPUEnabled`), and the MiniBrowser has no switch for it (its switches:
`--headless`, `--inspector-pipe`, `--user-data-dir`, `--no-startup-window`,
`--disable-accelerated-compositing`, `--desktop`, `--curl-proxy`, `--curl-noproxy`). With
`--site` the probe opens the packaged page in a frame too: it ends `failed`, showing *"This
browser cannot run the game: it has no WebGPU. …"* — the page's own answer, not a hang.
Safari itself is measured on a Mac: [Safari](#safari).
