# Rendering

How a frame gets drawn: the forward pipeline in `src/gpu/`, what each pass costs, and the
traps that already cost someone a day. Design intent is; this file is
the reference for the code that is there.

## The frame

`gpu/world_renderer.zig` turns a `World` into GPU work and is the **only** entry point —
the editor preview, `zigame screenshot`, `zigame run` and the MCP `screenshot` tool all go
through it, so what the agent renders is what the human sees.

0. **Compose world matrices.** `scene/world_matrices.zig` turns the *local* `Transform` of
   every entity that moved into its world matrix, parent-first, once — before any step below
   reads a position ("Hierarchy", next section). An unchanged scene costs one comparison.
1. **Collect lights.** Every entity with a `Light` becomes a `DirectionalLight` /
   `PointLight` / `SpotLight` (`scene/light/`), which flatten to `GpuLight` (64 bytes). A
   scene with no light gets a default sun so it is not black. A light that is switched off
   (`world_lighting.isDark`: intensity 0, black, or a lamp or spot with no range) is left
   out, shadow pass and all, so a game may keep a hundred dark lanterns for nothing; a scene
   whose lights are all off is dark, not given the default sun. Two things still go by
   the first sun when that one is off: its shadow map serves every later casting sun, so
   it stays in the list for them, and the god rays are its own, so there are none.
2. **Cluster.** `gpu/cluster.zig` assigns lights to a 16×9×24 frustum grid so the fragment
   shader only walks the lights that can reach it. The grid's near and far planes are read
   from the camera's own projection, which is what the shader finds a pixel's slice with.
3. **Build the shadow frame.** `gpu/shadow_system.zig` fits the sun's cascade to this
   camera and picks which point lights get a cubemap and which spots a map (below).
4. **Collect instances.** Every visible `MeshRenderer` becomes one `InstanceData`
   (176 bytes: model matrix, normal matrix + PBR params, albedo + alpha, render flags,
   emissive + normal-map scale, UV scale + offset) and one `DrawCommand` — folding in the
   entity's optional `Material` component first (see "Materials" below). One the camera cannot
   see is dropped first, or kept for the shadow passes alone ("Culling" below), before its
   pose is made ("Unseen characters"). What did not change since the last frame is not
   collected again ("Kept draws").
5. **Lay the draws out** (`gpu/world_hiding.zig`): the GPU puts the kept instances side by side
   where every pass reads them. Where it pays, the few meshes that cover the most of the
   picture are drawn first, depth only, and what is behind them is left out ("What hides
   what").
6. **Render** (`gpu/forward_pipeline.zig`): the sun's depth pass, then a depth pass per
   cubemap face of each budgeted point light and one per budgeted spot, then the main pass
   into an RGBA8 target — the opaque draws — then the decals onto that depth ("Decals"),
   then the sorted translucent ones in a pass of their own, with any particle emitter behind
   a pane drawn in its place ("Transparency"). The PBR shader tone-maps (ACES)
   and gamma-encodes (skipped for `unlit` surfaces), so the target holds display-referred
   values — what dvui wants and what a PNG expects.

**What the player chose for their own eyes** (docs/CONTROLS.md) is read from the world's
`viewer` (`ecs/viewer.zig`: `shake`, `flash`, `text`), which is no component: never saved,
sent or in a digest. `shake` is the share of a camera's shake that is shown, `flash` the share
of a hit's flash, an impact frame and an effect's, `text` how much larger every `Label` is. A change of
colours comes last, after the screens (`gpu/color_pass.zig`, from the end of
`gpu/screen_overlay.draw`): one pass over the finished picture, one matrix in linear light.
With every option at its default that pass does not exist and the bytes are the same. It is for
a window: a picture that is kept (`drawKept`: a screenshot, a capture, a video) never has it.

Bind group 0 is the scene (uniforms, lights, cluster buffers, shadow uniforms, the sun
and point shadow maps, the comparison sampler, the `Environment`'s uniforms, three maps and
sampler — "Environment" below — and the spot shadow maps at binding 13, and at 17 the weather's map from above — "Wet and
snowed-on ground"); group 1 is the per-draw material — four texture maps
plus the shared sampler, with 1×1 fallbacks bound for whichever maps a draw does not use.

## Pipelines made once a device

A driver compiles a pipeline's shaders when the pipeline is made, and a `WorldRenderer`
makes dozens, so each new renderer on a device paid the same compiles again: two thirds of
a second on a desktop GPU's Vulkan driver, for each of the twelve hundred renderers a full
test run builds. `gpu/pipeline_share.zig` keeps, per device that opts in, the first shader
module, bind group layout, pipeline layout and render or compute pipeline made from each
description, and hands the same object out for the same description. Every creation and
release of those kinds under `src/gpu/` goes through it (`pipeline_share.renderPipeline`,
`releaseRenderPipeline`, …); a caller owns one reference, as from wgpu.

- **`headless.sharedDevice` opts in**, so tests share, and so do the window of a game and the editor's
  preview: light that bounces comes in through what the share keeps ("Coming in behind the frames"), and
  the small renderer behind a 3D model on a screen (docs/UI.md → "A 3D model on a screen") needs the
  window's own pipelines, which would else be compiled while the screen comes up. A page and
  `zigame screenshot` make plain objects, and several threads can at once.
- **A game's own shader that is edited is let go of** (`forgetShaderOf`) with all that was made from it,
  or somebody who tries out a shader all day would fill the memory with old ones.
- **Same means every field**, labels included, with each module or layout in it one the
  share made. A chained extension or a handle made elsewhere is made as asked, not kept.
- **A pipeline is compiled outside the share's lock**, so whoever asks for another one meanwhile
  has it at once; who asks for the same one waits for that one alone.
- **Errors are not kept:** the caller hears of a description wgpu refuses each time.
- **A thread hears its own errors, and no other's.** wgpu has one pile of error scopes for all of a
  device's threads: an error goes to the one on top, so a scope left open over a build is told of a
  shader that another thread has refused, and the wrong file is magenta until it changes. So no
  scope is open while a shader is built: wgpu calls our handler on the thread that made the mistake,
  and `gpu_errors.Aside` keeps it there (`ShaderAnswer`). In a browser, which has one thread, the
  answer is a scope's (`pipeline_share.pushScope`).
- **A refused pipeline has a handle like any other**, so a handle says nothing. The share asks a new
  one for its bind group layout, which a refused one doesn't have, in a scope of its own in the lock.
  What that scope hears of another thread is told by the call that wgpu names, and it asks again.
- **`headless.census` leaves out** the pipelines and modules the share keeps that no caller
  holds, so a leak test counts what its code holds.

## Shaders from disk

The engine's shaders are compiled into zigame, so an edit under `src/shaders/` needs a new
build. For work on them, build once with the switch and name the folder:

```
tools/zig build zigame -Doptimize=ReleaseFast -Dshader-files --prefix zig-out-look
ZIGAME_SHADERS=<the engine>/src/shaders zig-out-look/bin/zigame run <game>
```

- **The next start shows an edit.** `gpu/shader_files.zig` reads the folder once, when the first
  shader is made, and logs each file whose text differs from the one built in.
- **A folder may hold some of the files:** the others are the ones built in. A folder with none is
  told as an error, and nothing is replaced. The two shaders under `compute/` are not read.
- **A mistake in a shader** is a GPU error in the log, with the line it is in and what is wrong. That
  frame's work is dropped ("GPU errors"), so the picture stays empty, on purpose: the look of before
  would hide the mistake. zigame goes on, and the next start reads the file again.
- **It ends with a plain build.** Without `-Dshader-files` there is nothing of this in zigame, so a
  release and the games packaged with it cannot read a shader from disk; `-Drelease` refuses it.
  A changed shader reaches players only through that build, and the picture tests judge it there.
- **How:** a pass joins its shader from whole files (`@embedFile(…) ++ …`), so an edited file's
  old text is found in it and replaced, in the one place every module goes through
  (`pipeline_share.shaderModule`). A pass that cut a file apart first would keep the old text.

## The swapchain

**Each frame's swapchain image is a reference, given back after the present.**
`wgpuSurfaceGetCurrentTexture` hands the caller a texture reference to release once the frame
is presented; `GpuDevice.currentTexture` holds it and `GpuDevice.present` releases it (and a
frame that took one and never presented is presented first by the next acquire, since wgpu
refuses a second acquire). Until 2026-10-15 every window loop released only the view, so wgpu's
registry grew by one texture a frame: an editor left open overnight held about two million, its
preview render had climbed to 1.4 s and it read 0.6 fps. The headless census tests have no
surface, so `gpu/swapchain_release_tests.zig` opens a real hidden window and holds 30 presented
frames to zero growth.

⚠ **So is every encoder you submit.** The submit consumes the recorded work, not the handles:
the encoder and its command buffer are still the caller's to release, and wgpu-native keeps
each one never released for the life of the process. Every pass ends in
`gpu/submit.submitEncoder` (finish, submit, release both); the preview and the display frame
leaked one of each every frame until 2026-09-26, and `headless.CensusGuard` now counts command
buffers (docs/TESTING.md).

**A graphics card that is busy is asked again, not given up** (`GpuDevice.waitsForCard`). With a render or another game
beside it a card can take seconds to give the window its next picture. On Vulkan wgpu waits a second for it and then
says `Timeout` (zwgpu's `native/README.md`: until our own build of wgpu-native it counted the card as lost, and zigame
ended); on Direct3D 12 it says nothing, and the window finds out for itself (below). That frame is skipped, the loop
goes round to its events, and the next one asks again. ⚠ `resize` at the same size does nothing meanwhile, though every
host calls it after a frame with no picture: it sets the surface up anew, which waits for the card with no limit, and
the window stood still and answered nobody. A new size still sets it up at once, so a window whose edge is dragged
meanwhile does stand still. So does the same size after 30 such frames (half a minute to a minute), if the card has
done all we gave it by then. A window that is closed meanwhile goes off the screen at once (`standalone.endsLater`),
and the program ends by itself when the card has answered. ⚠ One that never answers again leaves that program running,
unseen, until somebody ends it. On macOS none of this applies.

**No window runs ahead of its card** (`gpu/frames_ahead.zig`). On Direct3D 12 wgpu waits that second too and then gives
the picture all the same, done or not. So with frames that take longer than a second, as a 3D scene's do where Windows
draws in software, every turn sent one more frame than the card had drawn. Each holds its buffers until then: a game's
memory grew by 2 GB in five minutes, the editor's to 13 GB in fourteen, and the picture was minutes old. There the window
counts for itself: with two frames on their way after wgpu's second it gives the picture back undrawn and skips the frame,
as on Vulkan. A card that needs less than a second never comes to that. On Vulkan no more than three or four are on their
way, as many as the window has images. ⚠ **Once the card is late, ask for the image before you draw** (`GpuDevice.late`, a
wait of over a quarter of a second): the editor drew its preview first, which went on in every turn that got none. Until
then it does draw it first, so that the card has that to do while the image is waited for: with the image first it drew a
tenth fewer frames beside other programs that kept the card busy.

**Its size is the window's own pixels** (`Window.framebufferSize` → `framebufferFor`:
`SDL_GetWindowSizeInPixels`, on every desktop), which is what the dvui-ds backend draws into
(`pixelSize`); a display scale is dvui's to apply (`contentScale`), never the swapchain's. On
Linux it used to be the window's units times the scale detected when the window opened
whenever SDL reported no HiDPI framebuffer: a display going from 175 % to 100 % under an open
editor (`swaymsg output … scale 1`; a window moved from a Retina display to an external
monitor) left a swapchain 1.75 times too big with the whole editor drawn in its top-left
57 % (the first-hour walk, 2026-12-05, F4). `platform/window_sdl3_tests.zig` pins the size for
a stale scale at 100 % and on a HiDPI framebuffer.

Every host that draws to a window — the editor, `zigame run`, a packaged game — configures
its swapchain in a format the surface **offers**, never one it assumes, and never draws a
pipeline into a pass of another format. A packaged game broke that rule :
`zigame run` asked for `RGBA8Unorm`, and on Linux under Xvfb with Mesa's Vulkan (llvmpipe,
offering `[Bgra8UnormSrgb, Bgra8Unorm]`) it logged "this surface offers no RGBA8Unorm
format", drew its RGBA8 world pipeline into the BGRA8 swapchain anyway and aborted in wgpu
validation. A surface offers what its driver offers, and the list is not the same
everywhere:

| Surface | Offers | `zigame run`, a packaged game | the editor |
| --- | --- | --- | --- |
| Windows (D3D12; Vulkan on an RTX 4080) | RGBA8 and BGRA8, Unorm and Srgb, and more | `RGBA8Unorm`, direct | `BGRA8Unorm`, direct |
| Mesa's Vulkan (llvmpipe under Xvfb) | `Bgra8UnormSrgb`, `Bgra8Unorm` | `BGRA8Unorm`, present pass | `BGRA8Unorm`, direct |
| Metal | BGRA8 (no RGBA8), 10-bit, half-float | `BGRA8Unorm`, present pass | `BGRA8Unorm`, direct |
| RGBA8 only | `Rgba8Unorm`, `Rgba8UnormSrgb` | `RGBA8Unorm`, direct | `RGBA8Unorm`, direct |
| sRGB only | e.g. `Bgra8UnormSrgb` | present pass, decoded | present pass, decoded |

**The rule** is `gpu/surface_format.zig`'s `choose(offered, direct)` — pure, so it runs in
the fast `zig build test` — with the formats the host can draw **straight into**, in
preference order: the world renderer's `RGBA8Unorm` for a game window
(`surface_format.world_direct`); `BGRA8Unorm` then `RGBA8Unorm` for the editor
(`ui_direct`), whose dvui renderer is built for whatever it gets. In order:

1. one of the host's own formats → **direct**: the frame is drawn into the swapchain
   texture itself, exactly as before (Windows, for every host);
2. else a non-sRGB `BGRA8Unorm` / `RGBA8Unorm` → **present pass**: the whole frame is
   drawn into an offscreen `RGBA8Unorm` target and one full-screen triangle copies it into
   the swapchain (`gpu/surface_present.zig`, `shaders/present.wgsl` — a `textureLoad` per
   pixel, no sampler, so the copy is exact: a BGRA8 swapchain holds the frame's bytes with
   red and blue swapped and nothing else);
3. else an sRGB format → present pass that **decodes** first. The frame already holds
   display-referred values (the PBR shader and dvui both write them) and an sRGB attachment
   encodes on write, so without the decode every colour would be gamma'd twice and the
   picture would wash out;
4. else whatever the surface lists first, through the pass as it is. A surface that will
   not say (`wgpuSurfaceGetCapabilities` fails) is taken to offer `BGRA8Unorm`.

`GpuDevice.initWithOptions(window, .{ .direct_formats = … })` asks and configures;
`GpuDevice.plan` is the answer, and the start-up log line says it (`swapchain BGRA8Unorm
(present_pass; frame drawn in RGBA8Unorm)`). A host builds one
`surface_present.Presenter` from the plan, draws into `presenter.target(surface)` — the
swapchain on the direct route, the offscreen frame otherwise — and ends the frame with
`presenter.submit`/`encode`, which records nothing on the direct route. **Every pipeline
that draws the frame is built for `presenter.renderFormat()`, never for
`surface_config.format`**: the world renderer, the HUD and screens overlay
(`HudOverlay.create`), the editor's dvui renderer. The present pass is the one pipeline in
the frame built for the surface's format. On the present-pass route it costs one
frame-sized texture and one full-screen pass; on the direct route, nothing.

`zigame run` draws through `standalone.Graphics` (renderer, presenter, overlay, built
together) and `standalone.drawFrame`, which also **refuses** a frame whose format the world
renderer or the HUD is not built for (`wgpuTextureGetFormat` against
`world_renderer.target_format` and `HudOverlay.targetFormat()`): a logged, blank frame
instead of the abort below. The editor's loop (`game.zig`) takes the same two calls around
its dvui passes; nothing else draws into its swapchain (the preview, the gizmo overlay and
the preview's HUD all draw into the pane's own `RGBA8Unorm` texture).

Tests: `gpu/surface_format_tests.zig` (the rule over each list above),
`gpu/surface_present_tests.zig` (every byte value through the pass into `BGRA8Unorm`
exactly and into both sRGB formats within one step; the direct route builds nothing; a
mismatch is the validation error; forty resizes leak nothing) and
`runtime/standalone_surface_tests.zig` (the platformer's title screen and play through
`drawFrame` into a `Bgra8Unorm` texture standing in for the swapchain are the RGBA route's
bytes with red and blue swapped; an sRGB-only stand-in is within one step; the old route is
refused). The real surface is the Linux AppImage run under Xvfb with llvmpipe
(docs/PACKAGING.md → "Platform notes").

## The surface, per platform

Every window's wgpu surface is made by one function, `platform/window_sdl3.zig`'s
`createWgpuSurface`, reached from `GpuDevice.initWithOptions` by both hosts that present: the
editor (`game.zig`) and a game window (`zigame run` and a packaged game,
`standalone.runWindowed`). Nothing else in the tree makes one — the HUD's hidden SDL window
never presents, and the browser's canvas surface is `src/web/`'s. Which native object the
surface wraps is a comptime switch, `surfaceRoute(os)`:

| Route | Where | What wgpu wraps |
| --- | --- | --- |
| `window_handles` | Windows, Linux | the handles in the window's SDL properties: `WGPUSurfaceSourceWindowsHWND`, else `…WaylandSurface`, else `…XlibWindow` (`surfaceFromWindowHandles`, unchanged ) |
| `metal_layer` | macOS | a `CAMetalLayer`: SDL attaches a layer-backed view to the window (`SDL_Metal_CreateView`), `SDL_Metal_GetLayer` returns its layer, and `metalLayerSource` chains it as `WGPUSurfaceSourceMetalLayer` |

SDL's header takes and returns `void *` for all of it, so no Apple header is needed on our
side. On macOS both hosts create the window with `SDL_WINDOW_METAL`
(`window_sdl3.metal_window`, false everywhere else: SDL fails `SDL_CreateWindow` when the
flag names a system without Metal). **The view lives exactly as long as the surface:**
`createWgpuSurface` returns a `WindowSurface` (the surface and its `SurfaceView`),
`GpuDevice` keeps the view as `surface_view` and destroys it in `deinit` right after
`wgpuSurfaceRelease` — which both hosts run before they destroy the window, SDL's rule for
`SDL_Metal_DestroyView`. A view whose layer or surface then fails is destroyed before
`buildMetalSurface` returns. The swapchain rule above applies unchanged and the Metal branch
picks no format: Metal offers no `RGBA8Unorm`, so a game window presents through the BGRA
present pass and the editor draws `BGRA8Unorm` directly (the table's "Metal" row).

**What was checked without a Mac** (no Apple SDK, Xcode or framework-header
package was fetched):

- `platform/window_sdl3_tests.zig` (in `test:all`): the route switch; the chained struct
  (`sType` 4, an empty `next`, SDL's layer passed through, the descriptor pointing at it,
  label `metal`); who owns the view when SDL gives no view, the view no layer, or wgpu
  refuses the layer — through stand-ins for SDL and wgpu (`buildMetalSurface` is the seam);
  the Win32 surface still made from the HWND with no view; and the real SDL calls, linked and
  run on Windows, where SDL answers "That operation is not supported" and leaves the window's
  flags as they were.
- The core tier's test binary compiles and links for `aarch64-macos` (`zig build mac-check`,
  below). The SDL3 and `webgpu.h` headers translate for `aarch64-macos` against Zig's bundled
  darwin libc headers, and with those translations the **whole `zigame` executable's Zig
  code** — editor, `zigame run`, the Metal branch — compiles to an `aarch64-macos` object.
- **Where a real macOS build stops on a machine that is not a Mac:** `zig build
  -Dtarget=aarch64-macos` stops at configure, in castholm/SDL's build script (a cross-build to
  macOS needs `system_include_path`, `system_framework_path` and `library_path` — an SDK).
  Past that, SDL's library wants fifteen frameworks (Cocoa, Metal, QuartzCore, IOKit,
  CoreAudio, AudioToolbox, GameController, …), which Zig validates eagerly ("unable to find
  framework"); miniaudio's `ma_impl.c` wants `<CoreAudio/CoreAudio.h>`; and zwgpu links the
  wgpu-native archive against Metal, QuartzCore, CoreFoundation, Foundation, IOKit and
  IOSurface (its build script — the executable's link is never reached). A Mac is expected to
  build it natively, Zig finding the Command Line Tools' SDK itself, and so is the release
  workflow's `macos-latest` job (docs/PACKAGING.md) — neither has
  been tried: there is no Mac, and Actions is blocked.

`zig build mac-check` keeps the part that can be kept: the core tier's test binary for
`aarch64-macos`, compiled and linked but not run, with miniaudio's CoreAudio backend left out
of that one build (on both the translate-c side and the C side, so the layouts still agree).
The editor and game tiers cannot join it: their SDL dependency refuses to configure for macOS
without an SDK, and a failed configure fails every step.

**Checked on a Mac** (an Apple M5, macOS 26.6, Xcode's SDK). The whole tree
builds natively — Debug and ReleaseFast, 66/66 steps, Zig finding the SDK itself — and the
GPU tier runs on Metal, held to the same recorded pictures as every other GPU
(docs/TESTING.md → "Pictures"). `zigame run` opens a Metal window through SDL
("Creating Metal wgpu surface via SDL3", adapter "Apple M5", backend 5), presents through
the BGRA present pass, and plays with Core Audio. What was learned there:

- **An invisible window is `Occluded`, and wgpu-native leaks a texture per asking.** For a
  window that is minimized, behind the lock screen, on another Space or created hidden,
  wgpu-native's Metal backend answers `WGPUSurfaceGetCurrentTextureStatus_Occluded`
  (0x30001, its own status, not in `webgpu.h`) instead of blocking up to a second — and
  leaves one texture object alive for EVERY such answer, none handed out (a probe: five
  acquires, live textures 1 → 5). `GpuDevice.mayAcquire` therefore asks nothing while SDL
  says the window is hidden, minimized or occluded, and nothing for a second after an
  `Occluded` it did not see coming; `swapchain_release_tests` holds the census flat over
  30 frames of a hidden window. Wayland surfaces (`WindowSurface.is_wayland`) take the same
  `mayAcquire` guard so a hidden or minimized Linux Wayland window never blocks indefinitely
  in FIFO `vkAcquireNextImageKHR` waiting on compositor frame callbacks. A window that draws nothing says why, once
  (`acquireStatusName`: "occluded: the window is not visible …").
- **Wayland: present only to a window the compositor is drawing** (`gpu/frame_gate.zig`,
  `platform/wayland_frames.zig`). An editor on a hidden sway workspace stopped answering its
  agent: SDL called the window neither hidden, minimized nor occluded, and on a compositor
  without the fifo protocol (sway 1.12) Mesa's FIFO present waits, with no timeout, for the
  compositor to say it drew the frame before — which it never says for a window nobody sees
  (`get_state` timed out after 30 s). So `GpuDevice` asks the
  compositor itself: before each present a `wl_surface.frame` callback on a queue of its own
  (a wrapper of SDL's surface; libwayland-client is the one SDL loaded), and before the next
  acquire it waits for that callback **at most `FrameGate.wait_ms` (100 ms)**. On screen the
  callback comes at the next refresh and this is the wait the driver did anyway; unseen, the
  frame takes no image, `resize` at the same size is skipped (every host reconfigures after a
  frame with no image), and the loop goes round to its events and its mailbox about ten times
  a second ("unseen: the compositor has not drawn the last frame", once). Measured in a private
  headless sway (Debug build): hidden, `get_state` answered in 0.10-0.11 s where it timed out
  at 40 s before, and the window drew again the moment its workspace was shown.
  `frame_gate_tests.zig` gives the gate a compositor that never draws;
  `swapchain_release_tests` opens a real Wayland window whose frames are never drawn (a hidden
  SDL window with its flags set aside) and holds every frame after the first to the cap.
- A program started over SSH runs outside the person's graphical session (`open` on an
  `.app` failed with LaunchServices error -10669). One started inside it, as a LaunchAgent
  bootstrapped into `gui/<uid>`, gets its window and a Metal surface on the M5,
  but macOS lets no app started in the background come to the front: its window opened
  directly behind the frontmost app's, a Chrome window as big as the screen covered it
  (the on-screen window list, front to back), and it drew 0 frames, `Occluded`, as designed.
  A live frame check on a Mac is started by the person from the Mac (Terminal, or the `.app`
  from Finder), so the window opens in front.

**Measured in a visible window** (the M5, ReleaseFast, the screen clear of other
windows, load average about 3), on the Metal surface at content scale 2.00 (a 1280x720
window, 2560x1440 pixels):

| | Frames | Interval | Cost |
| --- | --- | --- | --- |
| The platformer, `zigame run`, 20 s | 1137 | mean 16.65 ms, p50 16.68, p95 18.03, p99 18.68, worst 39.50 (one 37.9 ms event poll) | HUD 0.485 ms a frame; 1.5 s to the first frame |
| The editor, `--demo` | 60.0 fps (300 frames in 5.0 s) | mean 16.67 ms, p99 18.98, worst 19.35 | ui 2.9 ms (chat 1.7, preview 0.4), render 0.8 |

The same build on the same Mac while other work's iOS simulators held its load average near
300 (30 runnable threads a core, the GPU shared with 22 `SimMetalHost`s) drew 89 frames in
8 s: HUD 40.6 ms a frame, 12.4 s to the first frame, the slowest frame 2.4 s in draw. That
is the machine, not the game; a frame-rate number from a Mac means nothing without its load
beside it. A program started as a LaunchAgent also runs below an app's priority unless its
plist says `ProcessType` `Interactive`.

**Still needs a Mac session:** notarisation. The editor's window on a Mac is no longer
borderless: it carries the Mac's own window buttons.

**Linux: SDL edits the environment when it shows a window** (found 2026-10-27, COSMIC).
The xdg-activation protocol has SDL `unsetenv("XDG_ACTIVATION_TOKEN")`, which a compositor
hands every app it launches, and glibc removes a variable by shifting the `envp` array down in
place — the array std captured at start-up as a slice of fixed length, and reads again on its
first log line and on every spawn. The editor panicked on `attempt to use null value` inside
std's environment scan (a segfault with no output in ReleaseFast). Every host therefore starts
SDL through `window_sdl3.startSdl`, which calls `util/libc_environ.detach()` first, pointing
libc's `environ` at a heap copy so libc edits that and never std's array; a bare `sdl3.init`
anywhere in `src/` fails `libc_environ_tests`' scan. The game window started SDL itself until
2026-11-12: a run in a Wayland session with a token set did not crash only because its first
log line comes before its window, and a process spawned after the window would have read the
shifted array.

`zigame run` and the editor were measured on a test machine (Radeon 8060S, RADV,
Wayland at scale 2): the editor draws `BGRA8Unorm` directly and a game window presents through
the BGRA present pass. SDL picks a game window's driver itself: on a compositor without
`wp_fifo_manager_v1` and `wp_commit_timing_manager_v1` (COSMIC, sway 1.12 and weston 16 offer
neither) it chooses X11 (Xwayland) when there is one, else Wayland; the editor asks for
`wayland,x11`.

**Measured on Wayland** (ReleaseFast, the real GPU; each window in a headless
sway 1.12 rendering on that GPU, output 2560x1600 at 60 Hz and **fractional scale 1.5**):

| | Frames | Interval | Cost |
| --- | --- | --- | --- |
| The top-down template, `zigame run`, 20 s | 1213 | mean 16.50 ms, p50 16.18, p95 18.18, p99 20.63, worst 67.08 (a 33 ms event poll) | HUD 0.401 ms a frame; 1.6 s to the first frame |
| The editor, `--demo` | 61.0 fps (305 frames in 5.0 s) | — | ui 2.2 ms (chat 1.5, preview 0.3), render 0.7 |

At scale 1.5 both draw at full pixel size (SDL reports `scale=1.50 fb=1921x1080` for a
1280x720 window) and the picture is sharp at 1:1. **Decorations:** sway and COSMIC draw a game
window's frame themselves (`zxdg_decoration_manager_v1`); weston offers no server-side
decorations, and there the game window loaded `libdecor-0.so` and its GTK plugin, as it will
on GNOME. A system without libdecor gets an undecorated game window on such a compositor. An
sRGB-only surface is covered by `surface_format`'s tests; no compositor here offers one.

### The window's corners

The editor's window is borderless on Windows and Linux and draws its own edge, `ds.windowFrame`:
two hairlines round the window with corners of `radius_window` (12 px). What the window shows
outside those arcs decides whether the corner is one smooth edge, so the editor picks the edge
per window (`title_bar.edgeOf`, drawn by `title_bar.windowRoot` for the shell, and on Linux for
the welcome sheet):

| Window | Edge | Outside the arcs |
| --- | --- | --- |
| Linux, Wayland, borderless | round | nothing: the surface is transparent |
| Linux, X11, or a swapchain without premultiplied alpha | square | (no arcs) |
| Windows | round | DWM rounds the window itself |
| macOS | none | the OS draws the window's edge and corners |
| maximized or full screen, anywhere | none | (the window meets the screen's edges) |

**A transparent surface** is asked for when the window is made: on Linux under SDL's Wayland
driver, a borderless window is created with `SDL_WINDOW_TRANSPARENT`
(`window_sdl3.transparentSurface`), so SDL does not declare the whole surface opaque.
`GpuDevice` keeps it only when the surface offers `WGPUCompositeAlphaMode_Premultiplied`
(`device.chooseAlphaMode`) and configures the swapchain with it; otherwise
`Window.transparent` goes back to false and the corners are square. A transparent window's
frame starts from a transparent clear (`title_bar.pageColor`) and the root covers everything
but the corners; dvui blends premultiplied, so the arcs' soft edges stay valid premultiplied
pixels. X11 shows a surface's alpha only under a compositing manager, so there the window stays
opaque. On COSMIC the compositor is told the radius once (`cosmic_corner_radius_manager_v1`,
`Window.setCompositorCornerRadius`): `radius_window` for a transparent window, 0 for an
opaque one, so the edge it draws round the window follows the app's.

**What the frame holds is square.** The title bar and the panes fill the frame's content rect,
whose corners reach past its arcs and over its two rings, and dvui clips to rectangles only. So
after the UI pass a transparent window runs one more, over its four corner squares and nothing
else (`gpu/window_corners.zig`): it multiplies what is there by the coverage of the content's
arc, then adds the frame's two rings back along the window's outline (`title_bar.cornerShape`).

Tests: `editor/window_corners_tests.zig` reads the corners of each edge back at 175 %
(transparent and premultiplied outside a round frame, the outer ring at a square corner, the
page at a maximized one, and content that fills the frame cut to the arcs inside both rings)
and the choice of edge per system; `gpu/device_tests.zig` covers the
alpha mode and when a transparent surface is asked for. On a desktop compositor,
`tools/linux/window_corners.sh` (docs/TESTING.md → "The window on Linux") captures the four
corners of the editor over a magenta desktop.

## Hierarchy: locals in the file, worlds in the frame

A scene file stores **local** transforms. `parent` is an entity id and the `Transform` next
to it is relative to that parent (docs/PROJECT_FORMAT.md), which is what makes a prefab, a
reparent and a diff all behave. Nothing on the GPU wants a local transform, so exactly one
place turns them into world matrices: **`scene/world_matrices.zig`**, run once at the top of
`WorldRenderer.render`.

```
render(world, camera, target, time)
  world_matrices.update(world)      ← one pass, parent-first, before anything reads a position
  collectLights   → transformOf(entity)
  collectInstances→ worldOf(entity)          (the model matrix, and the shadow caster)
  collectSprites  → transformOf(entity)      (sprites and every tilemap cell)
  collectParticles→ worldOf(entity)          (the emitter origin for local-space particles)
```

`gameCamera(world)` and the audio/physics/particle-spawn read sites take the **stateless**
door instead — `world_matrices.worldOf(world, entity)` / `transformOf` / `positionOf` —
because they ask about one or two entities, not all of them, and an entity with no parent
costs exactly one `toMat4` there, the same work the code did before any of this existed.

**The pass.** `WorldMatrices.update(world)` keeps a flat array indexed by entity id and
composes what moved, and what hangs from it, in parent-first order, with no recursion and no
depth limit: every entity is pushed onto one ancestor stack at most once across the sweep, so
a 5,000-long chain costs 5,000 matrix multiplies rather than 5,000 × depth. `worldOf(entity)` is then an array read. An entity
with no `Transform` still takes part — it inherits its parent's frame and passes it down.

**The generation rule, in two steps.**

1. **One integer.** `World.write_revision` is a `u64` bumped by every ECS call that writes —
   an entity created or destroyed, a component set, added or removed, a name, a parent, a
   sibling order — and by every call that hands out write access (`getComponentMut`,
   `getComponentByMetaMut`, `ensureStore`), and by no read. `update` remembers the revision
   it last looked at; while the world's is unchanged it returns at once. Revisions are
   **unique across worlds** (each `World.init` starts at a fresh `2^40` boundary), so a
   renderer handed another Session's world always looks. `ecs/world_revision_tests.zig`
   runs every `*World` method and asserts it bumps, every `*const World` method and asserts
   it does not, and fails to COMPILE when a method is added to neither table.
2. **The rows that were written, when something wrote.** The world names them
   (`World.changesSince`, docs/ARCHITECTURE.md → "The ECS and the Component Registry"). A
   write is not always a move (a name, a pointer asked for and not used), so `update` puts
   each one's local transform and parent id into a padding-free `extern struct` row and
   compares it with the row its matrix came from. All equal: no matrix is recomputed and
   `revision` does not change, so a consumer that caches derived work (a tilemap's built cell
   list) keeps it. One that differs is composed again **with everything that hangs from it,
   and nothing else is**: a matrix comes out of its row and its parent's matrix alone, so the
   ones that stand are to the bit what composing the whole world would give
   (`world_matrices_tests.zig` holds a long random run to that). A cleared or restored world,
   or another one, has every row compared. Byte equality is also the right comparison for a
   NaN transform — identical bits read as unchanged, where `std.meta.eql` would report
   "changed" every frame forever.

**Who moved** is an answer of its own: `WorldMatrices.movedSince(revision)` names the entities
whose matrix changed since the pass stood at `revision`, by themselves or by something they
hang from, and the ones that are gone.

Measured in ReleaseFast on a test machine, 500 scripted things moving among still ones, drawn
between two steps: 21 µs a frame with 10,000 still (640 µs when every row was compared and every
matrix composed), 22 µs with 100,000 (6.2 ms). Where all 100,000 move it is no gain: 4.5 ms (3.2),
since each is looked up by itself. The writer's side of it is about 2 ns for each pointer handed out.

> ⚠ A mutable pointer is write access **when it is handed out**: writing through one kept
> across a frame is invisible to the revision, and so is a write straight into the public
> `World.names`/`parents`/`children` sets. Ask again; use the methods.

**Batching.** Opaque, unskinned draws are not issued one per entity: `collectInstances`
queues them, sorts them by what the GPU has to switch between — the material's bind group,
the mesh's buffers, the alpha cutoff, the shadow and double-sided flags — and every run of
equals becomes ONE instanced `DrawCommand` whose instances sit contiguously in the instance
buffer (`world_renderer.PendingOpaque`, `flushOpaque`); what is kept from the frame before is put
in the same batches and the same order ("Kept draws"). A preset colour (`blue`, `#rrggbb`)
is per-INSTANCE data, not a bind group, so ten thousand cubes in six colours are one draw; a
texture or a material file's maps is a bind group of its own, and so a run of its own. The
batches are drawn **front to back**, each by its nearest member, and so are the instances in
one (`world_instances.farDepth`): the GPU drops a pixel behind one already drawn before it
shades it. A mesh counts by its far side, so a floor comes after all that stands on it, in
steps of an eighth of a doubling. At one step the order is the one their FIRST member appears
in the world in, and that is every batch under an orthographic camera, where a 2D game's
layers share a depth (a hash of what a batch shares gives each a rank; two counting passes
move 8-byte keys, never the 300-byte pending draws) — never by the GPU handles' addresses, which put two surfaces whose depths
tie (a cube's bottom on the ground) in whichever order wgpu happened to allocate them, and
moved a pixel of the editor's live-preview fixture when unrelated code allocated a few more
buffers (`batching_tests.zig`); translucent draws are sorted back to
front and merged where neighbours match ("Transparency"), and skinned draws keep their own
joint offsets. On the scale scene
(10,500 meshes, docs/TESTING.md → "Targets") 10,500 draw calls became 2.
`batching_tests.zig` holds 300 interleaved cubes
to one draw with every triangle and every instance's colour, and a cube that casts no
shadow to a draw of its own; `draw_order_tests.zig` holds six walls in front of each other to
one shaded pixel for each of the screen's, and two overlapping 2D tiles to the world's order.
In shipped games the main pass shades 1.00 to 1.18 pixels for each of the screen's.

**What composes, and what does not.**

| Reads world | Notes |
| --- | --- |
| meshes, skinned meshes, shadow casters | `worldOf`; the skin's per-primitive matrix is composed on top |
| sprites, tilemaps | `transformOf`; the tilemap's build cache keys on the **world** transform, so an ancestor moving rebuilds it |
| lights, the camera, post-processing's camera lookup | `transformOf` — a camera parented to the player follows it |
| particles | the emitter's world matrix; a world-space emitter also **spawns** in world space |
| audio listener and sources | `transformOf` — a sound bolted to a vehicle is heard where the vehicle is |
| physics | world in, local back out — see docs/PHYSICS.md → "Parented bodies" |
| `ops.transform` in world space | already composed before this landed; it calls the same `hierarchy` maths |

Two limits, both inherited from `Transform` itself and documented where they bite:

- **Shear.** A non-uniform parent scale under a rotated child implies shear, and no TRS can
  hold it. `hierarchy.decompose` keeps the position and the axis directions and drops the
  shear. Matrices (`worldOf`) are exact; only the decomposed `transformOf` is approximate,
  so mesh instances are never affected — sprites, lights and audio are, and only under a
  squashed rotated parent.
- **Depth.** The stateless `worldOf(world, entity)` walks at most `hierarchy.max_depth` (64)
  ancestors; the cached pass has no limit. Below 64 the two agree to floating-point
  association error (~1e-7): the pass composes `local * world(parent)`, the walk composes
  `((local * p1) * p2) * p3 …`, and `f32` matrix multiplication is not associative.

**Editor call sites still to switch** (they belong to another stream): the picker's
`entitySphere` in `editor/drawer_picking.zig`, the gizmo frame and drag snapshots in
`editor/preview_pane.zig`, and `preview_pane`'s End/drop-to-surface ray. Each reads
`world.getComponent(entity, Transform)` and must call `world_matrices.worldOf(world, entity)`
(or `transformOf`) instead; a gizmo drag then writes back through
`world_matrices.localOf(world, entity, wanted)`.

### Aiming: forward is −Z

A camera, a directional or spot light and a character all face their local **−Z**
(`Transform.forward`; `PlayerController` turns by `atan2(-x, -z)`), so one door aims them all:
**`aim`** (`ops/aim_ops.zig`; MCP `aim`, `/aim <entity> x y z`, `/look_at <entity> <target>`,
`zigame scene <dir> aim`). It turns the entity's forward toward a world point or another
entity's world position with up toward +Y; `flat` turns it about Y alone, so a sign or a
character stays level. The rotation written is the `Transform`'s own, in its parent's frame,
so a camera on a turned rig still looks where it was asked. It changes only the rotation,
makes no checkpoint (like `transform`), and answers the world yaw and pitch in degrees. It is tested
(`ops/aim_ops_tests.zig`). `place` aims its rows with the same function (a row's `look_at`).

## Smooth motion

**A frame draws the world between its last two fixed steps.** The game simulates in fixed
1/60 s steps (`Session.advance`, docs/TESTING.md → "Determinism"), and a display shows frames
at its own rate. Drawn as the last step left it, the world moves unevenly while the counter
reads 60 fps: a 59.94 Hz panel drops a step every 16 s, a 144 Hz one shows a new step every
2.4 frames, and a slow frame makes the next one run two.

**Measured on a test machine** (ReleaseFast, `zigame run <copy> --replay
replays/full_run.replay --watch`, a bot's whole level, 54 s): the 4K panel the editor
sits on runs at 60 Hz, a second panel at 144 Hz, so Windows composes at 144 Hz
(`DwmGetCompositionTimingInfo`: 144.0009) and wakes a window's loop two or three compositor ticks apart — 13.9 or
20.8 ms — while each frame still lands on one 60 Hz refresh. Fed raw, those intervals decide
between 0, 1 and 2 steps whenever the accumulator's phase sits near a step boundary, which it
drifts into every few seconds:

| | before | after |
| --- | --- | --- |
| frame interval (p50 · p95 · mean) | 14.03 · 21.38 · 16.69 ms | 13.98 · 21.48 · 16.69 ms |
| frames that ran 0 / 1 / 2 / 3+ steps | 807 / 1637 / 805 / 1 | 8 / 3236 / 4 / 2 |
| shown time advanced a frame | 0, 16.7 or 33.3 ms (half the frames 0 or 33) | p5 16.28 · p50 16.63 · p95 17.13 ms |
| frames uneven by more than 4.2 ms | 1613 of 3250 (every frame that ran 0 or 2 steps) | 14 of 3249, all in the first 5 s |
| final state digest | `f9cca0c51d07264c` | `f9cca0c51d07264c` |

The editor, the same game idle for 40 s: before, 4–18 % of the frames in each five-second
window ran 0 or 2 steps; after, none but one window that crossed a step boundary (21 + 21,
and its picture still even: 3 uneven frames of 300). The frame interval itself does not
change — that is the compositor — the motion does.

### What a frame draws

`scene/smooth_motion.zig` keeps, while a window host asks for it (`Session.present_smoothly`),
each entity's local `Transform` and parent from the START of every step and from its END
(`Motion.beginStep`/`endStep`, around `tickSystems`; never read by the simulation). A frame
then draws every entity that moved at `before + alpha × (after − before)`, where `alpha` is
how much of the NEXT step real time has already paid for (`Session.steps_owed`, or the game
window's own accumulator over the step): the picture is one step (16.7 ms) behind the
simulation, always by the same amount, so motion is as even as the clock. The record costs a
step what the step wrote, not what the scene holds ("The generation rule" above): 12 µs with 500
things moving among 100,000 still ones, 3 ms when both ends were whole snapshots.

| Drawn between the steps | How |
| --- | --- |
| everything a `Transform` moves — bodies, behaviours, scripts, a `FollowCamera` | the LOCAL transform blended (position and scale lerp, rotation a normalised lerp on the shorter arc), then composed: a child turning with its parent sweeps an arc. `WorldMatrices.updateWith(world, presentation)` is the renderer's one pass ("Hierarchy" above) |
| the game camera | `gameCameraAt(world, presentation)`: the same blend up the camera's parent chain |
| the scene clock (shader animation, water, the occluder fade's easing) | `Session.shownElapsed(presentation)`, `render`'s `time` |
| skinned poses | each `Animator`'s clocks (time, a cross-fade's time and progress) recorded at both ends of the step; the pose is sampled between them (`Presentation.animator`), so legs move as evenly as the body at 144 Hz; an `AnimationLayers` row's the same, each row by itself (`Presentation.layers`) |
| a character that fell (`Ragdoll`) | its body's two poses, each carried to where the entity is drawn, then blended (`Presentation.body`), so it doesn't jump when its capsule comes back to it; a body the game moved a metre or more in one step is drawn where it is |
| billboard particles | moved back along their velocity by the part of the step not yet shown, a particle born after that moment not yet drawn (`smooth_motion.particleAt`) |
| an effect | its place, its clock and what it is aimed at, as they were at the moment shown; its particles moved back along their velocity (`effects/parts.zig`'s `Moment`) |
| **not** | a `BlendTree`'s own phase, ribbons and trails, mesh particles, GPU particles, crowds, a `Label` with `world` on (a name tag: `ui/world_label.zig` places it from the last step through the stateless door), the debug draw (it shows the simulation's own colliders), the editor's gizmo and selection outline — each still moves once a step |

**Only a host's live frame.** The editor's preview (`PreviewScene.render`), `zigame run` and a
packaged game (`standalone.drawFrameAt`) and the browser game (`canvas_view`) hand the
presentation to the renderer (`WorldRenderer.presentation`, for that one render) and to the
camera. Null — the world exactly as the last step left it — is everything else: every
screenshot, `probe_pixels`, golden, `capture` (a still or `--replay`), `bench` and play test,
because their sessions never turn `present_smoothly` on and a screenshot through the editor's
own renderer runs after the field is cleared. A paused or stopped game, and a live network
match (its ticks run at the peers' pace), draw the world as it is. The simulation never sees
any of it: the digest of a replay is the same with it on and off
(`ops/smooth_present_tests.zig`), and the watched run above ends on the headless re-run's
digest.

**One presentation, three readers.** The host takes `Session.presentation()` (the editor:
`presentationAt(steps_owed)`; the game window: `presentationAt(accumulator / fixed_dt)`) and
hands the same value to `WorldRenderer.presentation`, `world_camera.gameCameraAt` and
`Session.shownElapsed` — all three, or the camera and the bodies disagree. ⚠ Never keep a
presentation past the one render (clear `WorldRenderer.presentation` after it, as
`PreviewScene.render` and `standalone` do with a `defer`: a screenshot through the same
renderer must draw the last step exactly), never turn `present_smoothly` on in a headless
host, and never let anything the simulation reads see it.

### What snaps instead of sliding

Drawn exactly as the world is now, never between:

1. **everything**, after a scene load, a Stop, a fresh Play, a resume from a pause or a world
   swapped for another (`Motion.reset` from `resetHarness` and the play op; a world of another
   epoch). The first frames of a Play draw the scene as it is until a whole step has been
   recorded, and a resumed game moves on from the paused picture — never a frame back through
   the steps before the pause;
2. an entity that **appeared** during the step, or whose **parent changed** (a recycled id is a
   new entity, a reparent a new frame of reference);
3. an entity whose `Transform` was **written outside the step** — the gizmo, an op,
   `set_component`, the console, a network correction — found by comparing it with the step's
   end: the write is the truth, at once. Nothing for the writer to call;
4. an entity that **jumped**: moved further in one step than `teleport_floor` (0.5 m) plus
   `teleport_ratio` (4) times what it moved the step before — a respawn, a checkpoint, a
   script setting a position. Relative to the entity's own speed, so a bullet at 100 m/s is
   still smooth and a fox at rest that reappears 3 m away is not dragged across the gap. A
   hop shorter than the floor is drawn between its two ends for one frame.

⚠ So a write from outside the tick needs nothing (item 3), but a **system that teleports
something inside the tick** moves it more than the snap rule's 0.5 m + 4× its last step, or
resets the record (`Motion.reset`, as every scene load and Stop do) — otherwise the jump is
drawn as one frame of slide.

An animator snaps on a new clip, a cross-fade begun, a clock that jumped (a restart, a script
setting the time) or a clock written since the step; not on a change of speed (a run cycle a
script speeds up with the runner every step is one motion).

### The host's clock

What a window host feeds `advance` goes through `runtime/frame_clock.zig` first. On a
fixed-refresh display each frame is one refresh, so the time between two SHOWN frames is the
refresh period even when the loop's own timer jitters (the compositor above); fed raw, a 14 /
21 ms alternation makes the drawn motion speed up and slow down by a quarter five times a
second. The clock:

- **filters jitter**: the period is a running mean of the intervals, and a frame takes one
  period plus a tenth of how far the filtered time has drifted from real time — never fast or
  slow for more than a few frames, real time kept over a run (ten minutes of 59.94 Hz to
  within a frame);
- **passes a hitch through**: an interval over 1.5 periods (a missed refresh, a load, a window
  drag) is time the display lost, and the frame takes all of it;
- **follows a new display**: real time while the period settles after a move to a faster
  panel, and four "hitches" in a row are a new period (a slower panel, or a game settled at
  30 fps on a 60 Hz one).

It changes how many steps a frame runs, never a step. The editor and the game window use it;
the browser's animation-frame timestamps are already the display's, and the web host feeds
them raw. `frame_clock_tests.zig` holds that 2 / 3-tick pattern to within 0.5 ms of a
refresh and `smooth_present_tests.zig` drives a whole Session through it.

### A game slower than real time

**The game window's frame stops stepping once its steps have cost one step's worth of real
time** (`runtime/frame_steps.zig`). Owed time is kept up to 0.25 s after a stall, fourteen
steps. A game whose step costs more than the 16.7 ms it simulates could never pay that back:
every frame's steps made the next frame owe as much again, so 100,000 sprites moved by a
native system ran thirteen steps a frame and showed a picture about every 0.26 s, the worst
0.68 s apart (a loaded Linux machine). Now a frame runs steps
until they have taken 16.7 ms (always at least one), then drops the whole steps it still owes
and keeps the fraction it draws between. A game that keeps up is unchanged: fourteen cheap
steps still catch up on a stall in one frame. A game that cannot keep up runs slower than
real time and keeps drawing, and the pacing line counts the dropped steps. The step itself
never changes, so a replay and a digest are the same game either way. `frame_steps_tests.zig`
runs it on a session timed by a virtual clock: a 25 ms step runs once where it ran fourteen
times, and fourteen cheap steps still run.

### The pacing line

Both window hosts log, every five seconds (and `zigame run` for the whole run at the end), how
evenly their frames reached the screen (`harness/pacing.zig`):

```
pacing 300 frames: interval mean 16.67 · p50 13.98 · p95 21.43 · p99 21.63 · max 23.94 ms;
  steps 0×0 1×300 2×0 3+×0; shown advance p5 16.28 · p50 16.63 · p95 17.08 ms, uneven on 0 of 300 frames;
  worst 23.94 ms: input 0.01 · tick 0.24 · wait 22.37 · draw 1.26 · present 0.05
```

The interval is one turn of the loop (from its top to after its present); the steps are how
many fixed steps each frame ran; the **shown advance** is how much simulated time each
playing frame moved the picture on, and a frame is **uneven** when that is more than a quarter
step (4.2 ms) away from the mean interval — a frame that showed no new step at 60 Hz is
16.7 ms off. The worst frame names its parts: the editor's phases (`events`, `ui`, `tick`,
`render`, `waiting`, `present`, beside its frame line) or the game window's (`input`, `tick`,
`wait` for the swapchain, `draw`, `present`), so a spike says where it was. `zigame run <dir>
--replay <file> --watch` plays a recording in the real window in real time (docs/TESTING.md →
"Replays"): the same playthrough before and after a change, with nobody at the keyboard.

### Spikes

On the same run no frame took longer than 24.2 ms after the first five seconds — the 21 to 24
ms "worst" frames are the loop waiting on the compositor (`wait`), not work — and the same
with the sound mixer running (`ZIGAME_AUDIO=null`, the null device). The two hitches left are
one-offs: the game window's first frame (168 ms: 119 ms of the window's first events, 36 ms
the first draw, 11 ms the first steps; 155 ms with the warm-up below, its draw 19 ms and the
renderer's start-up phase 74 ms instead of 39) and the editor's Play press (75–77 ms in the
`play` op — the world snapshot and the scripts' start — and 26 ms of UI, one frame of about
105 ms). A pipeline the renderer builds
on first use costs that frame its compile (measured on the headless device: the skinned
variant 4.5 ms, the HDR set 20.4 ms) — a skinned enemy's first spawn, or post-processing
switched on, mid-game. So **the native window hosts build them before their first frame**:
`WorldRenderer.warmUpFor` (every variant of the lit pipeline a draw can ask for, 48 of them,
compiled on up to eight threads, and FXAA's; for a first scene with a `Weather` its own solid variants in the
place of the others, and the drops' pipelines, which then stay over a dry hour; for one whose sun has a size
those of a soft sun, → "Soft shadows") from
`standalone.Graphics.init` (`zigame run`, a packaged game) and `ProjectRuntime.start` (the
editor). The browser game never calls it — its start-up waits on every compile ("Screen-space
effects") — and neither does `WorldRenderer.init`, so a headless renderer still builds only
what it draws (`standalone_surface_tests.zig` holds both). A later scene that brings the first `Weather` has all of
them compiled in its first frame, together: a stutter that a game with weather in a later scene avoids with a `Weather`
of kind clear in its first one.

**Surfaces with depth, detail or wear, lit decals, and what a decal or a reflection asks of a
surface** have pipelines of their own, too many to make them all: one for each mix of parts and each
kind of mesh. Where the driver has none of them kept, one takes up to half a second. The first frame
that showed a wear took 624 ms on an Apple M5, the first with depth 555 ms, the first lit decal
479 ms (1.2, 1.1 and 0.5 s of processor time on a Radeon 8060S). In a live window no frame waits for
one:

- **What a scene is drawn through is made before its first frame** (`WorldRenderer.warmScene`,
  `gpu/world_warmup.zig`): for all it holds, shown or not, for the prefabs its spawners and the
  fields of its scripts name, and for every camera and probe in it, a film's blurred shots among
  them. The game window waits for that with every scene it loads, the editor with the first of a
  project. Nothing is loaded for it but material files, a few lines each: on the spot where the
  scene is waited for, beside the frames where it is not. A model that is not there yet is left out,
  since its file says how it is drawn, and the scene is gone over once more when all it shows is
  loaded. Where it has as many draws as the GPU lays out, or as many triangles as hiding is tried
  with ("Kept draws"), what does that is made too: a game that begins facing a wall turns to all of
  it without a stop. What draws the kept shadow maps is made for every scene.
  So is, in a scene with bounced light, all that makes that light, for as long as a second at most; what
  takes longer comes in behind the frames ("Bounced light" → "Coming in behind the frames").
- A mesh with `Fur` in the scene or a named prefab also prepares its shells
  for each colour target the cameras and probes use. The shells write depth
  in the same pass. The mesh's shadow switch and the coat's quality select
  the shadow shader. With `rendering.resolution`, temporal upscaling, TAA or
  motion blur also prepare motion for the hair. An animated model can have
  rigid and skinned parts, so both are prepared even while the file loads.
  A scene with no coats makes none of these pipelines.
- **Water one sees into** is made beside all that, both of its sides, from over it and from in it
  (`gpu/water_ahead.zig`). The first frame waits for it for a second at most, in which a driver has what it
  kept, and is drawn with flat water when that is over ("Water one sees into").
- **What comes later is made beside the frames** (`gpu/pipeline_builder.zig`), on worker threads: a
  bullet hole's first decal from a script, snow switched on. Until it is there a surface is drawn as
  if it had no depth, detail or wear, an unlit decal as before, and a lit one not at all. Water one sees
  into is the flat water until then ("Water one sees into").
- **A picture that is read back waits** for everything it needs: a screenshot, a thumbnail, a
  capture, a replay's, a test's. None of them depends on how fast a driver is. A reflection probe
  takes its picture again when something was missing from it ("Reflection probes").

**On Direct3D 12 the start is another one** (`gpu/lit_ahead.zig`). There wgpu has every pipeline
compiled by FXC (see "Traps"), and one variant of the lit shader takes one to six seconds of a
processor, so a game that makes all 48 first keeps its window empty for half a minute. On Windows
the game asks for Vulkan first, so this is a PC without a Vulkan driver. On that API alone
(`Adapter.compilesSlowly`, `ForwardPipeline.sparing`):

- **Before the first frame only what the scene shows is made**, all of it together on up to eight
  threads: the variants its visible meshes are drawn through, for the active camera's kind of picture
  and the probes', and the pipelines of its surfaces with parts of their own. Of a model that is still
  loading, what the scene itself says. The same goes for the next scene. The one exception is what the
  effects that a level may play are drawn with, which its first frame makes as on every card
  (docs/EFFECTS.md → "Ready before the first one"): 1 to 2.5 s there for one ready effect.
- **The rest is made behind the frames** of a live window by the same workers as above, two at the
  least, one of which stays free for what a frame asks for. What a frame needs goes before all that
  waits, and nothing else is begun while a frame makes it; a compile that has begun ends first. Of the
  rest comes first what the scene may show next: what it hides, its
  prefabs, its other cameras, the variant that each thing fades through. Then what the project's
  files name (`project/named_looks.zig` reads its scenes, prefabs, materials and scripts and the
  heads of its models for toon, see-through, both sides, bones and post-processing). Then the rest.
- **What nobody foresaw, the frame waits for**: nothing is drawn late or plain, but for a lit decal
  and water one sees into that nobody foresaw, which come when their pipelines are ready, as on every card. The frame makes it
  itself, all of it together, or waits for the worker that has it in hand: the picture stands still
  for one compile and then has the thing in it. That goes for a surface with parts of its own too,
  one that a script gives snow for example, though a plain one could stand in.
- A game's own shaders that the scene shows are made with them (`gpu/custom_ahead.zig`), for the kind
  of picture that is drawn, with post-processing or without, and for the other when one is drawn.
  When the compiler refuses one of them, each is made alone as it is first drawn, and the log names
  the one that is wrong.
- **Water one sees into keeps no first frame waiting there**, the engine's or a project's own: it is the first
  thing made behind the frames. The flat water that stands in lets nothing through, for it is drawn with the
  pipeline that most of a scene's ground is drawn with too; one that blends would be another long compile. The
  real water comes over it when that one is there as well.
- **Under a hard sun a shader has nothing of a soft one in it** (`sun_asks.hardOnly`, `shaders/sun_hard.wgsl`): the
  rays and the wide filter are a third of what FXC has to do, whether a pixel comes by them or not. It draws the same
  picture to the byte. Elsewhere plain surfaces have it so a little later (→ "What a lit pixel costs"). That goes for all that asks for the sun: lit surfaces, layers, ground, crowds, lit decals,
  contact shadows, water one sees into and a game's own shaders, but for one that names a function of
  `sun_soft.wgsl` itself. **When the sun turns soft in play**, those stand in, so every shadow is there with a hard edge, until the ones with the rays
  are made behind the frames, and no frame waits. Those draw a hard sun too, so turning back needs nothing. A new
  scene under a soft sun has its own before its first frame, but for a game's own shader that it knows from a scene
  under a hard one. A `ReflectionProbe` that is captured meanwhile is captured again once they are there. Should
  the compiler refuse a game's own shader with the rays in it, that one keeps its hard edge, and the log says so.
- A screenshot, a test and `bench` choose their variants as on every other card, so their pictures
  are the same; they make what they draw and no more. `bench` has what its frames expect made
  between two of them, on nobody's clock.

Measured on Windows' software card with four processors in a debug build, from the start of the
program until the card has drawn the first frame, for three small games (`tests/museum/1.0.0`), the
mean of two runs:

| | all pipelines first | now |
| --- | --- | --- |
| `sandbox3d` | 36.2 s | 7.5 s |
| `own_shaders` | 52.3 s | 18.0 s |
| `swarmfall` | 36.6 s | 7.1 s |

**A soft sun's shadow as wide as the sun makes it costs a longer start there** ("The sun meets what throws
the shadow", below): the lit shader holds more. Under a hard sun, made without it, it holds less than before. How long a
window takes to its first picture, with one box on a ground and with five things more, each with a shader of its own
(toon, glass, a leaf, varnish, dirt), on two of GitHub's Windows machines with Windows' software card, a debug
build, before that shadow and with it in turn, the mean of two runs:

| | first machine, before | now | second machine, before | now |
| --- | --- | --- | --- | --- |
| a hard sun, one shader | 6.2 s | 5.0 s | 8.6 s | 7.3 s |
| a hard sun, six | 18.0 s | 11.3 s | 21.4 s | 15.9 s |
| a soft sun, one shader | 7.8 s | 8.4 s | 10.8 s | 13.5 s |
| a soft sun, six | 23.5 s | 25.6 s | 27.2 s | 41.2 s |

A sun that turns soft in play keeps its hard edges there for 13 to 21 s with one shader and for 45 to 66 s with six:
one worker makes them one after the other, beside a card that draws with the same four processors. The longest frame
meanwhile, 0.14 to 0.29 s, is as long as it was before.

The price is a halt when something with a new look comes in the first seconds: the frame waits for
its pipelines, which were all there before. On that card it is 5 to 10 s for a scene with four new
looks three seconds into the game, and 2 to 7 s for the first 3D model on a screen; both come up
sooner after the start all the same. The window goes on answering its system meanwhile
(`gpu/meanwhile.zig`): it keeps its last picture, and what is pressed or clicked counts after the
halt. The editor's window does too. A match hears that this side is still there (docs/NETWORKING.md),
but not from a game that runs in the editor. And while the workers compile,
a frame there takes up to a seventh longer, since the card draws on the same processors.

That card also takes a second or more the first time it draws with a pipeline of the lit shader. The
third frame then waits for the first, and wgpu gives up on the window's next image after a second and
goes on: a halt of 1,000 ms there is that, and no picture is lost.

`lit_ahead_tests.zig` holds the order and that nothing is late or missing, on whatever card it runs.

`first_use_render_tests.zig` counts the render pipelines the frame's own thread asks for once a scene
is warm, and in a scene of many things the compute pipelines too: none. Still made by the frame that
first draws them: the layers of a material ("Surface layers"), a terrain's shape and its ground
materials, a shader of a game's own, a model's second UV layout or occlusion picture, a material's
own occlusion picture in a scene the editor opens later, and the passes of the screen's effects, for
the first camera that has one. The browser game has no threads and makes everything as it first draws
it; its `createRenderPipelineAsync` is not used.

## Kept draws

**A frame pays for what changed, not for what is there.** A mesh that stands still is drawn with
the same instance, in the same batch, from the same box as in the frame before. So each draw of a
`MeshRenderer` is worked out once, by the code that collects it for one frame, and kept as a row of
flat arrays (`gpu/kept_draws.zig`); a frame makes again the rows whose entity changed, and picks
the rows that are seen. The picture is the one collected anew, byte for byte:
`WorldRenderer.keep_draws = false` draws that one, and the tests hold every frame to it. What it
costs is memory: 1.0 to 1.4 KB for each object that is drawn (a street of 100,000: 186 → about 300
MB for the whole program), and it doesn't grow while the scene stays the same.

**What makes a row again** (`gpu/world_kept.zig`), each told by a record that is kept anyway:

| what | known by |
| --- | --- |
| `MeshRenderer`, `Material`, `Lod`, `Outline`, `FaceShading` or `Morph` written, added or removed | `World.changesSince` (docs/ARCHITECTURE.md → "The ECS and the Component Registry") |
| `SurfaceWear`, its own or that of one it hangs from | `World.changesSince`, and `entityChangesSince` for who hangs from whom |
| the entity moved, or one it hangs from | `WorldMatrices.movedSince`; only the row's instance and box are made again, and all of it where its maps or its wear go with it |
| the world's origin moved, with maps or wear laid out in the world | the `FloatingOrigin`; every row is made again |
| it began or stopped being animated, or flashing | `changesSince`, and only when the answer is another: those components are written every tick |
| the camera's distance, for a `Lod` and for detail levels | looked at every frame |
| the reflection probe it stands in | the probes' boxes |
| a model, picture or material file that loaded or was edited, another project | the asset cache's `generation`; every row is made again |
| a texture got or gave back mip levels (docs/ASSETS.md → "Streamed textures") | its own count; no row is made again, the batches that show it get their bind group of now |

**What is collected for every frame, as ever:** a mesh that changes by itself (posed or morphed,
flashing, fading for the camera or from one detail level to the next, one with an active `FaceShading`
or an `Outline` that has a width, a model still loading), and what the renderer builds itself:
terrain, water, cloth, streamed chunks, mesh particles, the pieces an effect throws and crowds. They
are sorted in among the kept ones, so a crate that flashes stays in its batch. What grows on the
ground is kept in a table of its own ("What grows on the ground").

**The frame.** The boxes are looked at eight at a time, on the job pool from 16,384 on: in view, wanted
for a shadow alone, or neither, and how far away. What is picked is put in the order `flushOpaque`
gives. From 1,024 picks on the GPU puts the instances side by side (`gpu/kept_gather.zig`): it holds
every row, only the changed ones are written there, a pick is four bytes, and a compute pass copies
each picked instance into the vertex buffer that every pass draws from. So no pass and no pipeline
knows of any of this, and nothing in it needs more than WebGPU promises everywhere. For fewer picks,
or past the 762,600 instances one storage buffer holds, the CPU copies them.

**When nothing is kept.** The table is made in a frame that follows another of the same world with
the same assets. A picture taken of another project, a game that restores its world every frame and
a level still loading are drawn as ever (`Keeping.patient`).

**What it can tell.** A row says whether it was written since the last frame, so the motion vectors
("Post-processing" → "Motion vectors") ask no other where it was; for draws the GPU lays out the CPU
lists what moved as it picks (`noteMovers`). `casterMark` names a moment, and
`castersChangedSince` says which kept casters changed since, and where: none, these boxes, or all.
One that fades is among them when it begins and when it ends, for the frame draws it meanwhile.

**Measured** (the scenes of docs/TESTING.md → "Targets"; best frames): drawing 10,500 objects of which
500 move takes the processor 0.7 ms, and 5.0 when everything is collected anew; a street of 100,000
still ones 2.5 ms, and 44, most of it looking at boxes and picking. The gather pass is 0.04 ms for the
one and 0.13 for the other on a Radeon 8060S.
`kept_draws_render_tests.zig` changes every input in turn, flies through a field that changes, with motion
vectors, TAA and reflections, and at a render scale, and holds the pictures, the lists of draws and
of what moved, and `frameStats` to a renderer that keeps nothing; a frame before which nothing changed
makes no row again. `kept_draws_random_tests.zig` holds them to it after whatever a fixed seed picks, in
any order, and `net_kept_render_tests.zig` on a client's screen in a match, where the host refuses what
the player's own action did. `kept_motion_render_tests.zig` slides one board through a street that stands
still and holds its motion vectors to how far it went.

What throws a shadow is kept too, and drawn only where something changed: "Kept shadow maps" below.

## Culling

**What the camera cannot see is not drawn.** Every mesh instance, sprite and particle is
tested against the camera's frustum — the six planes `tilemap_chunks.Frustum` takes from
the very view-projection the frame draws with, the same planes the tile map streamer walks
— before it reaches a GPU buffer (`gpu/culling.zig`, core tier; `WorldRenderer.pushDraw`,
`collectSprites`, `collectParticles`):

| What | Its box | Out of view |
| --- | --- | --- |
| a mesh instance | the mesh's own box (a primitive's measured when it is built, a glTF primitive's on first use, kept until the asset cache changes) through its world matrix, by Arvo's method | culled — or **shadow-only**, below |
| a sprite | the quad's corners (`center ± right ± up`); a billboard, the ball of its half diagonal | culled |
| a particle | the ball of its quad's half diagonal | culled |
| a tile map | whole maps up to 256² are built once and drawn whole; bigger maps stream by chunk ("Streaming big tile maps") | — |

**Conservative, so it is exact.** A draw goes only when its whole box is outside one plane,
so everything that could put a pixel on screen is drawn, with the same bytes and, among what
is left, in the same order (the sorts are stable). A culled frame is therefore **pixel-equal**
to the frame drawn whole: `gpu/culling_render_tests.zig` renders every primitive in view,
beside it and behind it with `WorldRenderer.culling_enabled` on and off and compares every
byte, and the five hash-pinned scenes of `environment_render_tests.zig` did not move. ⚠ A
change to culling keeps that equality: `culling_enabled = false` is the reference every
culling test compares against.

**Shadows are not the camera's.** A wall behind the camera still throws its shadow in front
of it. An opaque caster out of view is kept as a **shadow-only** draw
(`DrawCommand.shadow_only`: the shadow passes draw it, the main pass skips it) when two things hold
of its box (`culling.ShadowReach`, one entry a light): a map of that light has it — any cascade of the
sun, a spot's map, the sphere of a point light that owns a cube map — and what it throws can land
in the picture. That is the view drawn out towards the light (`culling.castersInto`), wider by what
a lookup reads around its point: 6 texels of the map, 68 where the shadow is soft. A project's own
shader may ask for a shadow anywhere, so every caster in a map is kept while something visible wears
one, from its first frame on. In 36 random scenes 695 of the 4,416 casters out of view are drawn into
a map. A wall behind the camera is 1 shadow-only instance, and the ground in front of the camera
reads 20+ luma darker than with the wall not casting — and pixel-equal to the unculled frame.

**Never culled:** a posed or morphed mesh with no sure box ("Unseen characters"), a mesh with no
vertices, and anything whose box is NaN (a broken transform draws as it always did). A mesh with an
`Outline` is in view for as long as its line is.

**Counted.** `WorldRenderer.frameStats()` carries `instances` (mesh instances in the
picture) and `culled` (`meshes`, `shadow_only`, `sprites`, `particles`, `decals`, plus
`distance` for a `Lod`'s cull distance and `occluded` for what an `Occluder` hid); `draw_calls` and
`triangles` count only what the main pass issued. Ten cubes in front of the camera and ten
behind: 120 triangles and 10 culled, where it was 240 before culling. What the GPU leaves out of
them ("What hides what") is not taken off, so they are the same on every run: `hidden` has its
instances and triangles, as last read back, a few frames late.

**Cost:** one box transform (twelve multiply-adds) and at most six plane tests per instance
on the CPU: 10,500 boxes in **0.03 ms** in ReleaseFast (**2.5 ms** in a Debug build). A kept draw's
box stands in the world already, and eight are tested at once ("Kept draws").

**Left:** culling small tile maps cell by cell (they are cached whole), and a `bench` line for
the culled counts (the numbers are in `frameStats`). What a wall hides is next.

## Occlusion culling

An `Occluder` component (`components/occluder.zig`, one field: `enabled`) marks a wall or a
floor as hiding what is behind it, and what it hides is taken out of the draw lists — meshes
(or kept for the shadow passes alone, like a caster out of view), sprites, particles and
decals. The picture never changes: the depth test would have hidden all of it anyway.

**Most scenes need none.** Meshes, what grows on the ground and crowds are hidden by whatever stands
before them with nothing marked ("What hides what", below). A marker is worth it for what the CPU
does: the sprites, particles and decals behind a wall are not laid out, and a character behind it is
not posed ("Unseen characters").

**Why a marker, and why only cubes and planes.** The test must be exact, and a box is exact
only for a mesh that fills it: the `cube` primitive is its box, a `plane` its flat top. A
sphere, a torus, a glTF model or a see-through or cut-out material would hide less than its
box claims, so an `Occluder` there is ignored (`zigame check` says so). And occluders cost a
little CPU every frame, so a scene says which walls are worth it — a scene without one pays
nothing and draws exactly as before.

**How** (`gpu/occlusion.zig`, core tier). Every frame, a 128 × 72 CPU depth buffer over the
view is filled with the faces of each visible, enabled, opaque occluder that the GPU would
DRAW — those turned toward the camera (back faces are culled, so a camera inside a box sees
none of it; a mirroring transform draws the far faces instead, still a closed silhouette); a
plane only from above. A face marks a texel only when the texel lies wholly inside it (a
face, not a triangle, or the texels along each face's diagonal would never be marked), at the
farthest depth the face's plane reaches over the texel; a face with a corner behind the camera
or in front of the near plane marks nothing. Then a draw's world box is hidden only when every
texel its screen rectangle touches is nearer than the box's nearest corner (view depth is
linear, so a box's nearest point is a corner), by a small margin; a box with a corner behind
the camera is never hidden. `frameStats().culled.occluded` counts what was hidden.

Measured (`gpu/occlusion_render_tests.zig`): a 12 × 8 m wall marked `Occluder` 4 m ahead hides
20 spheres, 5 sprites and 30 particles behind it — **55** skipped (it was **0** before) — while
a sphere past the wall's end still draws, and the frame is byte-identical to the same frame
with culling off. Without the marker, or with it on a sphere, nothing is hidden.
`occlusion_tests.zig` covers a crate poking past an edge, one straddling the wall, a camera
inside a box, a wall through the near plane, a plane seen from below and a mirrored wall.

**Cost:** per occluder face turned to the camera, a pass over its screen rectangle in the
128 × 72 buffer (four corner tests per texel); per tested draw, its rectangle's texels until the
first uncovered one. **Left:** occluders are cubes and planes only (no glTF occluder meshes);
where two walls meet, the texels along the seam are
covered by neither face wholly and stay unmarked, so a box seen exactly through a seam stays
drawn (walls do hide together wherever each texel lies inside one face); faces crossing the near plane are skipped
rather than clipped (a wall you stand against hides nothing); and the buffer is 128 × 72 whatever
the resolution.

## What hides what

**What is behind something else is not drawn, with nothing to mark** (`gpu/world_hiding.zig`). Every
frame finds out for itself, before its first pass, so nothing pops in late, and the picture is the one
with everything drawn, byte for byte (`WorldRenderer.hiding.mode = .never` draws that one):

1. **Choose** what to hide behind (`gpu/occluder_choice.zig`): of the opaque, solid meshes in the
   picture, those that cover the most of it for each of their triangles, 2 pixels at least. At most
   1,024 of them, eight pictures' worth of pixels together, and an eighth of the triangles there are
   to hide (65,536 at least, 1,048,576 at most). One that the last frames found hidden is passed over.
2. **Draw their depth** alone, through the main pass's own matrix, a hair behind where they are: a few
   of the depth's smallest steps, and what it changes by across one pixel.
3. **Make the pyramid** (`gpu/depth_pyramid.zig`): the farthest depth of every 2 × 2 block, level after
   level down to one texel.
4. **Test** each kept instance's box against it (`shaders/depth_hidden.wgsl`): in the finest level where
   the box spans at most 8 × 8 texels, it is hidden when its nearest corner is behind the farthest
   depth there by more than the arithmetic can be out. A box with a corner in front of the near plane
   is never hidden.
5. **Gather** ("Kept draws") the seen of each draw first and in their order, and after them the hidden
   ones that throw a shadow. The main pass asks the GPU how many are seen; the shadow passes draw all.

**The main pass starts from that depth**, so a pixel behind one of those few is not shaded either.
It is drawn for one thing more, without the pyramid: fog at `high` spares its cells behind it ("Air that light shines
through"). It is never drawn for the picture's own pixels alone: the draws go near to far already ("Batching"), and in ten example
games and scenes starting from a depth saved 0 to 3 % of the shaded pixels and cost 0.025 to 0.076 ms,
more than they are worth. Drawn a hair behind, it lets the main pass's own draw of the same mesh through,
and two surfaces at one depth settle as they always did.

**Only where it pays.** Hiding costs by the picture, 0.10 ms and 0.03 ms more for each million pixels,
and saves by the triangle, half a millisecond for each million that is not drawn (a Radeon 8060S, from
960 × 540 to 3840 × 2160; the size the scene is drawn at, "Render scale"). So it is tried in a view with
200,000 triangles and one more for every sixteen
pixels (329,600 at 1080p), kept up while it hides as many, and after it hid fewer, tried again every 30
frames. That, the choice and what the last frames hid only ever change the time a frame takes, never
the picture. In a browser the answer is not read back: it is tried whenever there are triangles enough.

| at 1080p | in view | hidden | the main pass | all passes |
| --- | --- | --- | --- | --- |
| a street of 100,000 objects behind its houses | 43,000 to 86,000 instances, 21 to 42 M triangles | 94 to 99.9 % of them | 6.2 → 0.2 ms | 11.0 → 5.0 ms |
| a town in a forest | 3,567 instances, 7.8 M triangles | 3,220 of them, 7.0 M triangles | 1.9 → 0.5 ms | 3.8 → 2.4 ms |
| what grows on hills, from a low flight between them | 41,000 instances, 6.7 M triangles | 3,900 to 5,100 of them, 1.1 to 2.0 M triangles | 3.1 → 2.5 ms | 9.7 → 9.3 ms |

(The scenes of docs/TESTING.md → "Targets", with nothing hidden → with it, on a Radeon 8060S: each
pass's best frame, and those together. Over the hills the camera flies, so those bests come from
different places: the best whole frame there is the same with it and without, 10.4 ms, and it is the
average that falls, by a sixth to a fifth.)

**What is drawn all the same.** A hidden mesh still goes into the shadow maps, for its shadow may fall
where the camera looks, and that is most of what is left of the street's frame. Blended and skinned
meshes, sprites, particles and effects are not tested, and a reflection probe's capture hides nothing.
A morphed mesh is hidden only when the box around the shape it has now is.

**Crowds** are tested against the same pyramid (docs/SCALE.md → "Occlusion"). Motion vectors are held to the
main pass's own depth, so what is hidden there has none to draw. The older motion vectors
(see “Motion vectors”) have a depth of their own, drawn through a matrix that does not shake with TAA,
and for them the occluders are drawn once more through that one, and hidden is what both depths hide.
`world_occlusion_render_tests.zig` looks down the street, through rooms
of random boxes near the origin and a hundred kilometres out, past edges and cracks a fraction of a pixel
wide and with the lens inside a wall, and holds each picture to the one with nothing hidden;
`node tools/web/check.mjs` does so in a browser (docs/WEB.md → "The WebGPU bridge").

## Unseen characters

**A character nobody sees is not posed.** When no part of it can be in the picture, nor its shadow
("Culling"), or an `Occluder` hides it, its clips are not sampled for drawing, and neither its joints
nor its morphs nor a cloth's vertices are uploaded (`WorldRenderer.isUnseen`). The simulation never
knows: what the game reads from a pose (attachments, hit boxes, planted feet) the Session works out as
ever.

**That takes a box that holds in every pose.** When a model loads, `assets/pose_bounds.zig` finds how far
from its skeleton each vertex can come, whatever the file's clips do, at any time and in any blend, and
however a joint is turned on top. Turning a joint never carries what hangs from it farther away than it
is long: a joint is within the lengths of the bones above it, counted from the first one that turns, and
that one is where the clips' own keys put it; a vertex is no farther from its joints than when it was
bound. An additive layer and a morph's weights make the box larger by what they can add
(`animation/pose_reach.zig`), a planted foot and a hand that reaches are inside it, and a joint moved by
hand that no clip moves takes the wider of two boxes. A figure with 19 clips gets 2.1 × 2.9 × 3.5 m.
A model it cannot vouch for (numbers that are not finite, a key that is no rotation, weights that do not
add up to one) has no box, and is drawn wherever it is.

**Measured:** 200 characters in a ring around a turning camera, under a sun with three cascades (1080p,
ReleaseFast): 2,801 draw calls → 845, 98 million instructions a frame → 46 million, and the GPU's best frame
3.6 → 2.2 ms. `unseen_render_tests.zig` turns a camera inside such a ring, with layers, planted feet, morphs,
outlines and cloth, and holds every picture to the one with all of them posed.

**Left:** a character behind a wall with no `Occluder` on it is posed and drawn.

## Fading what is in the way

**Nothing stands between the player and the camera.** A `FollowCamera` with
`fade_occluders` on — the default — makes the game camera draw any mesh that comes between
it and the target, or sits right in front of the lens, through a screen door: three pixels
in four dropped, eased in and out over a quarter of a second, so the player is never lost
behind a tree and nothing pops. It works on every prop, collider or not (most of a dressed
level has none), and it is draw-only: the four fields are `presentation`, so they change no
digest and no replay.

| Field | Default | What |
| --- | --- | --- |
| `fade_occluders` | on | fade what stands between this camera and its target, or within `fade_near` of the lens |
| `fade_radius` | 0.75 | metres from the line camera → target that still count, at the camera's end; it narrows to nothing at the target |
| `fade_near` | 1.0 | anything closer to the camera than this fades too |
| `fade_opacity` | 0.25 | how much of a faded mesh is still drawn: 0 gone, 1 never faded |

**Which meshes** (`gpu/occluder_fade.zig`, core tier, and `WorldRenderer.prepareFades`).
Only when the frame is drawn from the scene's active camera — the renderer's eye at that
entity's world position — and that camera has an enabled `FollowCamera` with a live target;
the editor's fly camera, a saved view and a reflection probe's capture fade nothing. The line
runs from the eye to the **focus**: the middle of the boxes of every visible `MeshRenderer`
at or under the target (its own position when it draws nothing), so a model whose origin is
at its feet is aimed at its middle. Each `MeshRenderer`'s world box — every primitive of a
model, through its `Lod`'s choice — is judged (`Sight.judge`):

- **in the way** when it comes within a cone around that line, `fade_radius` wide at the
  camera and nothing at the focus, or within `fade_near` of the eye. The cone, not a
  capsule: wide by the lens, where a trunk beside the line of sight fills half the frame,
  and narrowing to the target, so the ground it stands on — centimetres under its middle —
  never reaches it, however small the target or wide the dial;
- **never** when it lies wholly below the lower end of the line or wholly above the higher
  one: the floor under a low camera, a flower bed at the lens, a corridor's ceiling;
- **looked at closer** when it holds the focus — the box of a tree whose canopy is over the
  player, of an island with a hill on it. Only the mesh can say whether it is in the way, so
  `WorldRenderer.meshCrosses` casts a `Fan` of nine rays from the focus toward the lens (one
  along the line, eight around a circle `fade_radius` wide) through the model's own
  triangles, the fan carried into each primitive's space rather than every vertex into the
  world's; one crossing fades it. A box more than 20 m across that holds the target is the
  level it stands in, and never fades (walls are `FollowCamera.pull_in`'s, docs/PHYSICS.md);
  a primitive mesh is its box and is never looked into.

The target and everything under it never fade, nor anything under the camera.

**How it is drawn.** The share of an entity's pixels to drop rides in `InstanceData.flags.x`
beside the receive-shadows bit (`occluder_fade.packFlag`: bit 0 the shadows, bits 1–8 the
fade in 255ths; bits 9–12 are the maps of the second UV layout; bit 13 is the other side of
the screen door: the pixels a fade of that much drops are the ones drawn, which is how a detail
level comes in) — no new instance data, and an unfaded instance's lane is exactly the 0 or 1 it
always was. `standard_vs`, `standard_skin_vs` and `custom_vs` unpack it
(`scene_uniforms.wgsl`'s `flags_receive_shadows` / `flags_fade`) into a flat `fade` that
`pbr.wgsl`'s `shade` — PBR, toon, skinned, opaque or translucent — and a custom material's
entry points test against a 4×4 ordered (Bayer) threshold per pixel, discarding where the
fade is above it: no blending, no sorting, the depth and the shadow of what is left exactly
as before, and the **shadow passes never fade** (the tree still shades the fox). An
`Outline`'s hull gets its mesh's share in `flags.w` and drops the same pixels. What could
see through holes it does not know about is told too: a faded `Occluder` hides nothing
(occlusion culling skips it), nothing is hidden behind it ("What hides what"),
and the velocity pass drops the same pixels, so TAA and motion blur
take what shows through for what moves. ⚠ Because the lane is packed, a shader reads it only
through `flags_receive_shadows` / `flags_fade` (and drops pixels through `faded_out`), never as `flags.x > 0.5` (a faded mesh that
receives no shadow is above 0.5 too), and a new pass that draws or culls by the opaque meshes
must drop the same pixels.

**Easing, and what a picture shows.** `WorldRenderer.fades` keeps each entity's fade by id
and moves it by the **scene clock** each frame renders at (`ease_seconds`, a quarter second
for the whole way, through a smoothstep): a paused game holds still, and the same time of the
same run is the same picture. A fresh renderer, a clock that jumps more than half a second or
runs back (a load, Stop then Play), another world and a frame from another camera all settle
it: the first frame shows every fade already where it is going. **A readback — a screenshot,
`probe_pixels`, a golden, the agent's capture — shows every fade settled and never touches the
easing** (`WorldRenderer.readback`, set by `headless.renderWithScreens`), so a picture never
depends on how long ago the camera moved, and the live preview's ease carries on unbroken.

**Byte for byte.** A scene with nothing faded draws exactly as before: no `FollowCamera`, the
fade off, a fly camera, nothing in the way — `occluder_fade_render_tests.zig` holds each to the
frame with no `FollowCamera` at all, and the five hash-pinned scenes of
`environment_render_tests.zig` did not move. The same file measures the fade: a wall that
hides a red cube completely lets more than half of it through faded, and all of it at opacity
0; the target and its child never fade inside a 20 m near distance; a faded `Occluder` culls
nothing; an outline drops its pixels; a canopy over the cube fades only when its triangles
cross the line; a live frame eases while a readback in the middle shows it settled and leaves
the next frame to carry on.

**Cost:** nothing without a `FollowCamera` asking. With one, per frame: one world box per
`MeshRenderer` (the culling box, computed again), a box-against-cone test — a quick reject,
then a 48-step golden-section search only for boxes near the line — and, only for a box that
holds the target, nine rays against its triangles behind a per-triangle box reject.

**Left:** sprites, tile maps, particles, terrain, water and planet chunks never fade (meshes
only); the decision is per entity on boxes (a tree's box is wider than its trunk, so a trunk
beside the line can fade early); the screen door is fixed in screen space (no temporal
dither for TAA to resolve into a smooth blend); a faded translucent mesh dithers on top of
its blend.

## Level of detail

A loaded model needs nothing here: it draws fewer triangles with distance by itself
(docs/ASSETS.md → "Detail levels"). A `Lod` is for levels made by hand, or to hide something far
away.

A `Lod` component (`components/lod.zig`) beside a `MeshRenderer` swaps the mesh as the
camera moves away and hides the entity past a distance:

| Field | Default | What |
| --- | --- | --- |
| `mesh1` | empty | drawn instead of `MeshRenderer.mesh` from `distance1` on — a primitive or `assets/x.glb` (`#Node`), the names `MeshRenderer.mesh` takes; empty keeps the nearer mesh |
| `distance1` | 20 | metres from the camera where `mesh1` takes over |
| `mesh2` / `distance2` | empty / 50 | the same, farther |
| `cull_distance` | 0 | past this many metres nothing is drawn, shadow included; 0 never hides |

The distance is from the camera the frame is drawn with (the editor's fly camera in the
preview, the game camera in a screenshot or `zigame run`) to the entity's world position,
measured in `collectInstances` every frame; the chosen mesh wears the `MeshRenderer`'s own
material, `Material` component and shadow switches, and the shadow passes draw the same level
the picture does. A `.glb` with its levels as nodes is one file: `assets/tree.glb#LOD0` in
`MeshRenderer.mesh`, `#LOD1` and `#LOD2` in the `Lod`. An entity hidden by `cull_distance` is
counted in `frameStats().culled.distance`.

Measured (`gpu/lod_render_tests.zig`): a sphere with `mesh1: "cube"` at 10 m and
`cull_distance: 30` draws its 1,280 triangles at 5 m, 12 at 15 and 25 m, and none at 40 m
(it drew 1,280 at every distance before). `zigame check` names a `Lod` with nothing to
switch, levels out of order, a cull distance that hides the last level, a `Lod` without a
`MeshRenderer` and a level naming a missing file (`project/render_check.zig`).

**Made levels:** the Blender stage `lods` (docs/ASSETS.md → "Levels of detail") reduces a
model as far as its surface stays within a few pixels at the closest view, writes
`assets/models/<name>_lods.glb` with nodes `LOD0`, `LOD1`, `LOD2`, and answers the distances
at which each level's largest deviation stays under a pixel tolerance on the game's camera
(plus the model's reach from its origin, since this distance is to the origin) as the
`MeshRenderer` and `Lod` fields to set.

**Cost:** one distance per `Lod` entity per frame. **Left:** no hysteresis (nothing is kept
between frames, so an entity exactly on a boundary flips with the camera's smallest step; it
needs each renderer to remember an entity's level, read by `collectInstances`, the occluders
and the shadow passes alike), no screen-size metric at run time (a distance in metres, whatever
the lens or the entity's scale: the `lods` stage works its distances out for one camera), and
no cross-fade between levels.

## Decals

A `Decal` (`components/decal.zig`) projects a picture onto whatever opaque surface lies
inside its box — a scorch mark on the floor, a poster on a wall, a puddle across two crates:

| Field | Default | What |
| --- | --- | --- |
| `texture` | empty | a PNG or JPEG under `assets/`; empty projects a plain rectangle of `color` |
| `color` | white | multiplies the texture; its alpha scales the opacity |
| `size` | 1, 1, 1 | the box in metres before `Transform.scale`: X the picture's width, Z its height (the texture's top row at −Z), Y how deep it reaches |
| `blend` | `alpha` | `alpha` paints over the surface (signs, paint); `multiply` darkens the lit surface by the picture, keeping its light and shadow (dirt, scorch marks) |
| `normal_fade` | 0.5 | 0 projects onto every surface in the box; 1 fades surfaces turned away from the projection axis (the sides of a crate under a floor decal) |
| `order` | 0 | higher lands on top where two overlap. At the same number those with `lit` off land before those with it on, and these by the path of their picture: which is on top stays as it is whoever else is there |
| `lit` | `false` | the light falls on it as on what it lies on, and a `Material` beside it gives it its maps. Off, it is as bright by night as by day |
| `only_parent` | `false` | it lies on its parent and on what hangs under that, never on what comes into its box: a number on a moving car. Under a parent with no mesh, on the nearest over that which has one, or has one under it: a badge on a hand's empty socket lies on the character. Without a parent, on its own entity. `zigame check` says where there is no mesh at all |
| `fade_distance` | 0 | metres from the camera at which it is gone, faded over the last fifth of them; 0 never fades |

The picture is projected **down the box's local −Y**, like a sticker dropped onto what is
below it; turn the entity to put one on a wall. `MeshRenderer.receive_decals` off keeps every decal
off a mesh, whatever draws it: a footprint stays on the ground and off the boot that walks through it.

### A decal with a surface of its own

With `lit`, the `Material` beside a `Decal` says what it is made of, as it does for a mesh: base
colour (times `texture` and `color`), normal map, roughness and metal, occlusion, glow, and
`uv_scale` and `uv_offset`, by which one sheet holds many pictures (0.25 of a scale shows one of
sixteen).

- **`alpha` covers.** Where the picture is opaque the surface has the decal's colour, roughness and
  metal: road paint, a poster, a plate. Its bumps lie on top of the surface's own, so a line painted
  over cobbles has the cobbles in it.
- **`multiply` tints.** The surface keeps its colour, times the picture's, and a normal map bends the
  light on it: cracks, dents, bullet holes, tracks. A roughness map makes it duller or smoother, so a
  black patch with 0.05 is oil. Without one it is as rough as the surface.
- **With `unlit` on its `Material`** no light falls on it: its colour and its glow are by night what
  they are by day, one sign of a sheet as well as a whole picture.
- **On a surface with depth** ("Depth in a surface") every decal, lit or not, lies on the stones and
  in the joints, where the eye sees them, and not on the mesh over them.
- **It is what a sheet of its material would be.** Lying flat on a floor, one is 0.01 to 0.48 of 255
  from the same material on a mesh there, on average, and 4 at most, under a sun, a lamp, a sky, a
  reflection probe and in shadow (`gpu/decal_lit_render_tests.zig`).
- **What it has not**: a mirror image of the screen ("Screen-space reflections"), "Contact shadows", the
  shadows a surface's heights throw on themselves, a depth of its own, the fields of "Close and far",
  layers, wear, a `Material`'s alpha cutoff. A `multiply` one does not glow. On a toon surface it is lit as
  everywhere else.

### How it is drawn

`gpu/world_decals.zig`, `gpu/decal_pipeline.zig`, `shaders/decals.wgsl` and `decals_lit.wgsl`: a pass
after the opaque one and before any translucent draw. Each decal's box — a procedural unit cube
through its world matrix times `size` — is drawn with its **back faces only**, so every pixel of its
footprint runs once whether the camera is outside the box or inside it. There is no depth
attachment: each pixel reads the opaque pass's depth (the depth texture bound in group 2,
rebound by `depth_generation` when it is replaced), rebuilds the world position through the
inverse view-projection, takes it into the box's frame and, inside, samples the picture at
`(x, z)`. The mesh's normal comes from that position and its neighbours', read before any branch
(the uniformity rule that `pbr.wgsl` also keeps for Tint). Decals are sorted by `order`, then the
unlit ones as the world has them and the lit ones by what they are made of (`rankLooks`), and every
run sharing its pictures and its blend mode is one instanced
draw; one out of view is culled (`frameStats().culled.decals`), and one past its `fade_distance`
counts there under `distance`. The HDR path has pipelines of its own, and fog fades a decal the way
it fades a sprite. Snow that lies hides a decal as it hides the ground, by the map from above ("Wet and
snowed-on ground"), also one on a surface that takes no snow itself. Rain makes a lit one darker and
smoother too, but never stands on it; its material's `weather` says how much of both it takes.

**What the depth does not say.** A lit decal has to know the bumps and the roughness of what is under
it, one for its parent whose the surface is, and any on a surface with depth how far under the mesh
that lies. So the meshes under those decals, and no others, are drawn a second time after the main
pass (`gpu/decal_surface.zig`), against its depth and through the same shaders, into 8 bytes a pixel:
normal, roughness, whose, how far. Which meshes that is `gpu/decal_cover.zig` answers from where
their boxes are on the screen, for the kept ones eight at a time. They are drawn from instances of
their own, so a decal that comes, moves or goes changes nothing about a mesh of the picture and makes
none again ("Kept draws"). A frame whose decals need none of it has neither the pass nor its
texture, and draws as before.

A lit decal's maps are held as far as it shows them (docs/ASSETS.md → "Streamed textures") and
compressed like a mesh's; an unlit one's picture is loaded whole.

Measured (`gpu/decal_render_tests.zig`, an overhead view of a lit white floor reading 219):
a red `alpha` decal reads **255, 0, 0** inside its box and leaves the floor outside byte for
byte; a `multiply` decal of 0.25 grey takes the floor from **219 to 117** (0.534 — 0.25 in
linear light is 0.533 of the encoded value); a box hovering over the floor changes **0
bytes**; a floor decal over a crate paints the crate's side blue (**0, 0, 255**) with
`normal_fade` 0 and leaves it white (**201**) with `normal_fade` 1 while the top stays blue.
A scene without a `Decal` records no pass. `zigame check` names a missing texture, one that is not a
`.png` or `.jpg`, and a decal without a `Transform`.

**Cost:** 5,000 decals of 0.4 to 0.9 m strewn over a floor, 1.7 million pixels of them at 1920x1080,
take a Radeon 8060S 0.2 ms where they are unlit and 0.7 ms where they are lit, the meshes drawn again
under them included; at 3840x2160 0.5 and 2.4 ms. The processor spends about 0.4 microseconds a frame
on an unlit one and 1.2 on a lit one, in view or not (2 and 6 ms for those 5,000), and next to nothing
on one past its `fade_distance`.

**Left:** a crowd's units and a mesh with a shader of the game's own say no more than their depth, so
a lit decal takes them for smooth and dull, and one for its parent never lies on them; at most 1,022
entities in view have decals of their own with `only_parent`; a reflection probe's pictures have no
`only_parent` decals, and in them no mesh refuses one; decals never land on translucent surfaces,
sprites or particles (none of those write depth); and `multiply` multiplies the tone-mapped colour on
the LDR path, which is close to, not equal to, darkening the albedo.

## Terrain and water

The parked procgen tree (`src/procgen/`) finally draws: its CPU height-field generator backs a
`Terrain` component, and a `Water` component is a grid the renderer displaces every frame.
Both are meshes the renderer builds itself and then draws through the ordinary forward
pipeline — materials, shadows, culling, batching and the translucent sort all apply.

**`Terrain`** (`components/terrain.zig`): `size` metres a side (centred on the entity),
`resolution` vertices a side (2..256), `height` (lowest valley to highest peak, at most),
`frequency` (features per metre), `octaves` (1..8, each twice as fine and half as tall),
`seed`, `material` (any name `MeshRenderer.material` takes, `ground` by default; a `Material`
component beside it applies, `uv_scale` to tile a texture across it), `cast_shadows`,
`receive_shadows`. The heights are `procgen/terrain.zig`'s fractal Perlin noise — the same
numbers give the same hills on every machine, so nothing is baked into the project. The mesh
is built when the entity is first drawn and rebuilt only when one of the six numbers that
shape it changes (`WorldRenderer.terrain_builds_total` counts), and dropped with the
component. Every triangle is wound counter-clockwise from above (a winding census in
`procgen/terrain_tests.zig`).

**`Water`** (`components/water.zig`): `size` (X × Z metres, centred), `resolution`, `color`
(linear RGB + opacity: below 1 it is see-through and sorts with the translucent draws),
`wave_height` (lowest trough to highest crest, all waves together), `wave_length`,
`wave_speed`, `direction` (degrees about Y), `roughness`. Three sine waves — the largest along
`direction`, two smaller ones (0.61 and 0.37 of its length, half and a quarter of its height)
crossing it at +35° and −55°, each at deep water's speed for its length — are summed per
vertex with their analytic normal (`water_mod.waves`, `surfaceAt`, core tier and unit-tested:
within `wave_height`, unit normals, the normal matching a finite difference). The grid is a
pure function of the scene clock (the `time` every host passes to `render`): a screenshot at a
given time is always the same water, a stopped scene's water stands still, and the vertex
buffer is rewritten only when the clock or the water changed. With an `Environment` the
surface reflects the sky through the image-based lighting, so a low `roughness` reads glassy.

Measured (`gpu/terrain_water_render_tests.zig`): a 33² terrain draws its **2,048** triangles
(it drew **0** before this landed) with a luma spread of **26** across its lit and shaded slopes;
an unchanged second frame rebuilds nothing and is byte-identical; another seed rebuilds once and
changes the picture; `height` 0 is within 2 of the `plane` primitive of the same size and
material. A 65² water draws its **8,192** triangles (**0** before); one second of its clock moves
**23,896** bytes of a 128 × 96 frame; half-opaque blue over a red floor reads **127, 110, 133**;
still water (`wave_height` 0) at two times is byte-identical. `zigame check` names a terrain
material that names a missing file.

**Cost:** a terrain's build once (a 64² one is a few thousand noise samples per octave); a
moving water's grid on the CPU every frame (65² vertices: three `sin`/`cos` each) and one
vertex-buffer write.

**A `Terrain` is solid.** In a 3D project the Session mirrors every one into the physics world
as a static triangle mesh of the same heights — no `Collider` to add, rebuilt only when a
number that shapes it or its transform changes (`ops/procgen_ops.zig`, `syncTerrainPhysics`) —
so bodies, characters and raycasts land on it, and a script asks
`zigame.terrain.height(x, z)` and `zigame.terrain.normal(x, z)` (docs/SCRIPTING.md).
`ops/stream5_upgrades_tests.zig` drops a ball on one. A 2D project's physics has no terrain.
A height map is solid in its own way (docs/PHYSICS.md → "Height maps").

### Water one sees into

`Water.clarity` is the metres down one sees, and above 0 the water is drawn as water: 0.5 is a
muddy pond, 4 a lake, 20 a tropical sea. At 0, the default, it is the flat water above, the same
pipeline and the same bytes, and the fields below are not read.

| Field | Default | What |
| --- | --- | --- |
| `clarity` | 0 (off) | metres down one sees; `color` is what the water becomes where one sees no floor (its opacity is not read) |
| `foam` | 0.6 | foam along a shore and round what stands in the water; still water has none, and it is all there from a `wave_height` of 5 cm on |
| `foam_width` | 0.35 | metres of depth the foam at a shore goes out to |
| `chop` | 0.35 | the small waves the wind draws, along `direction`: 0 glassy, 1 a fresh wind |
| `caustics` | 0.6 | the sun's light on the floor, gathered by those small waves; needs `chop` and a sun |
| `ripples` | 1 | how strongly whoever wades stirs it (below); 0 leaves it alone |
| `ripple_area` | 16 | metres along the square round the camera in which it is stirred |
| `wetness` | 0.6 | how dark what is in it is, down to its `depth`, and a strip over its edge as high as its waves run up |
| `depth` | 50 | metres of water under the surface, for whoever is in it (below); a room under that is dry |
| `tide`, `tide_time` | 0, 600 | metres from low to high water, and seconds from one high water to the next ("How high it is") |
| `current` | 0, 0 | metres a second along the entity's X and Z that its foam and small waves drift |
| `shader` and what follows it | none | a WGSL file of the project's that draws it ("Water of your own") |

**It is a choice that costs.** Every pixel of such water finds its place on the waves, the floor under it and what
is mirrored, less of that at a lower picture quality (below). What it adds to a frame on an Apple M5, whose
graphics are built into the processor:

| | 1920 × 1080 | 2560 × 1440 |
| --- | --- | --- |
| no water | 0 | 0 |
| `clarity` 0, the flat water, from over it | 1.3 to 4.6 ms | 1.6 to 4.7 ms |
| `clarity` above 0, over a bay | 7 ms | about 11 ms |
| `clarity` above 0, close over it or under it | 13 to 14 ms | about 22 ms |

A frame at 60 a second has 16.7 ms for everything. So keep it for water the player looks into, and leave a pond
in the distance at 0. The passes `water` and `water_below` in `zigame bench` say what it takes in your game.

**How it is drawn** (`gpu/water_pipeline.zig`, `gpu/world_water.zig`, `shaders/water.wgsl` after
`pbr.wgsl` in a module of its own). It has its place among the blended meshes, by how far off it is, so a
pane is before or behind it as ever, and it writes its depth, so an effect, a particle or fog drawn after it
knows how far off it is. Right before it, what is drawn so far and its depth are copied (`water_behind`, 12
bytes a pixel; once for all waters that do not lie before one another, and given back 300 pictures after the
last of them), and a pixel of the surface

- looks for the floor where the light that comes up through it left it: the ray bent by the surface at an
  index of 1.33. It is followed through the picture until it meets a floor, the side of a rock, or something
  that stands before it: that hides the ray, and the last place beside it is taken. So a rock is seen once,
  and as high as water shows it. Where no picture shows the place, below the last rows or right behind a rock,
  the floor to both sides stands for it, where it is as deep and as much in the sun;
- takes away, for every metre of that way, most of the colours `color` has least of;
- lays its own light over it: `color` for what was taken away, foam where the water is shallow, lit by
  the same lights, shadows and sky as any surface;
- mirrors the land: twenty steps of the reflected ray through the copied depth, and where they find
  nothing the sky or the probe. No `ssr` is needed, and with it on such water is left to itself;
- finds how bright the sun is on that floor. Nine small waves, each with the speed deep water gives its
  length, bend the light; the brightness is one over how much a patch of the surface shrinks on its way
  down, so the pattern belongs to the waves one sees. In a shadow there is none.

Before it, one pass darkens what the water wets (`shaders/water_wet.wgsl`), by the depth alone:
what is in it and the strip over its edge, rocks and legs too, and nothing under its floor.

Waves too fine for a pixel make the surface rougher instead of flickering. Rain and snow end at it, and the
rain's rings are on it while it rains, but under a roof or a pier: its grid is in the map from above ("Rain, snow and sand"), which a tide
has drawn again every 12 cm. From below, the world above is seen in a round window and the water mirrors itself past its edge.

Everything comes from the place and the scene clock, so at a given time it is always the same. A
reflection probe's capture has the flat water in it.

**Its shaders keep no window waiting.** They may take a driver that never saw them some seconds, and one that
compiles slowly a quarter of a minute at every start. A window shows the flat water, as with a `clarity` of 0,
while they are made beside its frames, and then the real one comes over twenty pictures, a third of a second at
60 (`gpu/water_coming.zig`). A scene's first frame gives a quick driver a second, so where it has kept them a
scene begins with the real water. One that is out of the picture when it is ready is there at once. The first
dive is the same, for what one sees from down there, which is made as soon as the camera looks into some water.
So is a project's own `Water.shader`. Auto chooses no picture quality by such frames. What somebody keeps has the
real water at once: a screenshot, a photo, a film, a replay's picture and a test's wait for it, and so does
`bench`.

**At a lower picture quality it leaves something out** ("Choosing picture quality"); where its waves are, and
what a boat rides, never changes:

| Picture quality | What such water does without |
| --- | --- |
| Standard | nothing |
| Balanced | The small waves and what they do to the light on the floor come from a picture of them (`gpu/water_chops.zig`: three squares of 128 × 128, 2 to 18 m wide, drawn once a frame and repeated). What is mirrored is looked for in ten longer steps. Under water a pixel takes seven steps and not twelve, and asks in two places of each whether the sun comes there. |
| Low, Minimum | That too, and nothing of the picture is mirrored, only the sky or the probe. The floor is seen where it is, not bent aside. Foam has torn edges in place of bubbles. Under water a pixel takes four steps, and asks in two places of each. |

A file of the project's gets the same from `water_shaded` ("Water of your own"); where it calls `water_mirrored`
itself it finds the land at Low too, in the ten longer steps. While the pipeline of another quality is being made,
the one from before draws, so no frame waits. Where `quality` is `auto` the picture of the small waves is there
from the start, for the same reason: 0.8 MB.

Where Windows draws in software, on a computer without a graphics driver, such water is always as at Low, and its
shadows have a hard edge: that driver gets larger shaders of it wrong ("Traps").

#### How the surface is found

Such water has no mesh. One triangle covers the part of the picture its box may be in, and every pixel goes
along its own ray to where that comes through the waves (`shaders/water_surface.wgsl`). So a sea reaches the
horizon at any `size`, its waves are as fine as the picture wherever one looks, its edge against a rock or
across the lens is as sharp as anything else, and `resolution` only counts for a probe's picture.

- **The ray starts at the eye, not at the world's middle** (`gpu/water_rays.zig` works the four corners out
  in 64 bits), so a water ten kilometres out is as steady as one at home.
- **It is cut to the box the waves never leave**, `wave_height` high.
- **A ray that goes down more steeply than the waves can rise meets them once**, so nothing is searched: from
  where the water would be at rest it closes in by how far off it is and how fast that shrinks
  (`water_straight_to`). That is two or three looks at the surface, and one where the water is at rest. Close
  over a quiet sea it is three of four pixels.
- **Any other ray** goes through the box in steps as long as the water is sure to be free: how far it is over
  the surface, over how fast that can come nearer. Along the crests of a storm it is held to 48, growing with
  the distance. Then the place between the last two steps is closed in on, until it is sure to a quarter of
  what a pixel covers there; seven times at most.
- **A file's own surface** may have a wall in it, and is always searched for, all seven times.
- Waves a pixel hides are none: from there on it is a plane, and its roughness says that there were some.
- **Depth is read and left from the eye** (`water_floor`, `water_depth_at`): what lies behind it, and its own
  for whatever is drawn or painted after it. The scene's own matrix would leave the water a hundredth of
  every distance off a few kilometres from the world's middle: a camera's `near` of 10 cm makes that of a
  millimetre's rounding.
- **What lies in it asks for the sun by one comparison** of the shadow map (`water_sun_at`), under a soft sun
  too: a shadow on the bed is seen through waves in moving light, and one soft edge more would show nowhere.
  Only a shadow on the surface, seen from below, has the soft edge it has on land (`sun_tent`).

#### How high it is

The large waves (`wave_height`, `wave_length`, `wave_speed`, `direction`) and the tide are the game's as much
as the picture's: `water/surface.zig` has the same surface the shader draws, at any place and moment.

- **A script asks** (docs/SCRIPTING.md): `zigame.water.height(x, z)`, `zigame.water.depth(place)` and
  `zigame.water.at(place)`, which also says how the surface leans and where the current goes. So may a watch
  and the agent's `eval`. The flat water of `clarity` 0 answers too.
- **Boats and crates ride it**: a `Buoyancy` with `follow_water` on the same entity is that water, with its
  waves, its tide and its current (docs/PHYSICS.md → "`Buoyancy`").
- **The tide** (`tide`, `tide_time`) moves the surface up and down by a sine that begins half way up. For a
  sea that comes when the story says so, move the entity: with a script, or with a `Mover`.
- The small waves of `chop`, the rings of who wades and a project's own `fn water_height` are the picture's
  alone. None of the above knows of them.

#### Water of your own

`Water.shader` names a WGSL file under `assets/shaders/`, for a sea the fields do not make: another look, a
flood that comes down a valley, breakers, lava. The engine still finds where the eye meets it, sorts it, takes
what is behind it and makes the rings of who wades. The file has one function or both:

```wgsl
// Metres over the water's rest at a place of the world (x, z).
fn water_height(at: vec2<f32>) -> f32 {
    return 0.8 * sin(at.x * 0.2 - water_value(0u));
}

// What is seen of it: the light, and how much of the picture it covers, 0 to 1.
fn water(in: Water) -> vec4<f32> {
    let engines = water_shaded(in);
    return vec4<f32>(mix(engines.rgb, vec3<f32>(2.0, 0.4, 0.1), 0.3), engines.a);
}
```

What it leaves out is the engine's: a file with `fn water_height` alone has the engine's look on its own
waves, one with `fn water` alone its own look on the component's. With `fn water_height`, `shader_reach` says
how far under and over its rest the surface may be, metres; the tighter, the faster it is found. **A place
where the function answers lower than that has no water**, so a sea can have a coast, a hole or a front that
runs. Its slope is taken from the function; steeper than 1.4 to 1 it is found with small gaps.

`fn water` is called for every pixel the water's box is in, also where the eye meets no water (`in.met` is
false), so it can paint what is wet, or the lens. Answer 0 for the last number to leave the picture alone.
It works with light, before exposure and tone mapping. Water keeps a reflection of its own: `water_mirrored` below
is what the `fn mirror` of a material's shader ("To mirror the screen") is to a floor, and that one is not asked for here.

| of `in` | |
| --- | --- |
| `met`, `below` | whether the eye meets the surface here before anything else, and whether from under it |
| `world_position`, `distance` | where, and metres from the eye; without water, of what stands there |
| `normal`, `uneven` | the way the surface faces, and how rough it stays by the waves too fine to be drawn |
| `ray`, `footprint` | the eye's way, of length one, and how many metres of the surface a pixel covers |
| `color`, `behind_position`, `behind_distance`, `sky` | the picture without the water, what stands there and how far off, and whether that is only the sky |
| `uv`, `pixel_size`, `pixel` | the place in the picture, 0 to 1, a pixel of it, and the place and depth the lights go by |
| `eye_depth`, `camera_position`, `time` | metres of water over the eye (less than 0 in the dry), where that is, and the scene's clock |

| it may call | |
| --- | --- |
| `water_value(i)` | `shader_values[i]`, 0 to 31: what a script tells it |
| `shader_texture1`, `shader_texture2`, `shader_sampler` | its two pictures; the sampler repeats them |
| `water_picture(uv)`, `water_floor(uv)` | the picture behind the water at another place, and what stands there: `.xyz` where, `.w` its depth, 1 the sky |
| `water_mirrored(from, way)` | what of the picture is seen in the surface along `way`: `.rgb`, and `.w` how sure that is |
| `water_rippled(point, footprint)` | what who wades did there: `.xyz` how the surface leans, to be taken from the normal, `.w` foam |
| `water_shaded(in)` | the whole look of the engine's water |
| `water_lit(in, color, normal, roughness)` | the light on a surface there, by every lamp, shadow and the sky; `.color` and `.fog` |
| `scene`, `env`, `lights`, and the functions of a material's shader | as in "Custom materials" |

A file that does not compile is named once in the log with its line, and the engine's water stands in for it;
`zigame check` says the same without a graphics card (`project/shader_check.zig`). An edit shows while the
game runs. It is compiled and its loops are counted as a camera's ("Screen shaders"): as the scene begins, on
a thread of its own, also while `clarity` is still 0, so that a sea which comes at dusk is there when it does.
No window waits for it but for the second that the engine's own has: flat water stands in, and it comes as that
does. The 16,384 steps of a pixel's loops
are for both functions together, and `fn water_height` is asked some dozens of times a pixel: give its loops
a fixed number of steps.

The engine's pass for a camera under water ("Under water") is for its own water: what one sees from inside a
file's is the file's to draw, and `in.eye_depth` says when.

#### Wading

Whoever walks, swims, sails or falls into water one sees into stirs it, with nothing to set up: rings run
out from every leg, foam lies where it was pushed hard, a run and a foot that comes down throw drops, a
drop leaves a ring where it lands, and a leg that comes out of the water drips. `Water.ripples` (1) is how
strongly, 0 leaves the water alone; `ripple_area` (16) is the length of the square in which it
happens, metres. The square follows the camera's look at the water. Its 256 × 256 cells grow with it: 16 m gives
cells of 6 cm, right for legs; a ship wants 60.

- **Who stirs it.** A character with a skeleton by its limbs (docs/PHYSICS.md → "A body from a
  skeleton", fitted when there is no file), in the pose it is drawn in: the shins, the feet and the belly,
  two legs or four, limb IK and a fall included. A `CharacterBody` with no such model by its capsule, a
  `RigidBody` that moves by its `Collider` (a mesh or a convex one by its box). The sixteen nearest to the
  middle of the square; a static body, a trigger and what only a script moves stir nothing.
- **How** (`src/water/`). `wading.zig` sees how much water a body takes the place of in every cell, now and
  a step ago. More, and the water rises there; less, and it falls in. So a shin has a wave before it and a
  hollow behind it, and one that stands has nothing. What is deeper than about a metre hardly counts.
  `ripples.zig` lets the water run on, one wave equation at 1.4 m/s, `drops.zig` has what is in the air,
  and `system.zig` holds them all by entity, beside the `World`.
- **How it is drawn.** The heights, their slopes and the foam go to the card as one texture (512 KB) when
  they changed; the shader leans the surface by them, lays the foam on it and bends the sun's light to the
  floor through them. The drops are billboards, lit by the sun and the sky together.
- **It is for the eye only.** No digest, no save and no rule has it; a step that is run again (a rollback, a
  replay's seek) leaves it as it is, and on another machine it may differ. It is not made for a water the
  camera is more than two squares away from, and a square on which nothing moves is not worked on.

Everything blended that is on the other side of such water than the camera is drawn before it, everything
on the camera's side after it, wherever the middle of either is.

#### Under water

A camera under the surface, and no more than `Water.depth` (50) metres under it, sees as one does down there:
what is far off fades into the water's own colour, `color`, the reds first; the sun comes down in shafts that
drift with the wind and stop at what is in their way, clear towards the sun and from beside, faint with the sun
behind one; its light plays on what stands in the water. Right
under the surface the water is as bright as from right over it, its floor too: `clarity` has the darkness of
a depth in it already, and nothing takes it a second time. From there it dims as one goes down: with a
`clarity` of 5 a noon is bright for some metres and dusk at fifteen or twenty, and a smaller `clarity` or a
darker `color` makes a dark water. Half in and half out, the line runs across the lens where the waves are.
It is one full-screen pass (`gpu/water_below.zig`, `shaders/water_below.wgsl`, twelve steps a pixel, seven or
four at a lower picture quality, each with as much of what one sees in it), drawn right after the surface, so an effect or a particle near the
camera is not dimmed by the water behind it, nor by the water before it. No camera under water, no pass. Whether the sun comes to a step it asks
in 32 places or more for four pixels together, and a fixed pattern shares what is between them with the pixels
around: with fewer, a shadow lies in the water in bands. The way one looks along is straight in the sun's map
too, so the cascade, its matrix and its bias are worked out once for each cascade and not for each place. A
room under a lake is in the dry when the water's `depth` ends over it.

### Height maps

`Terrain.heightmap` names a file under `assets/` that shapes the ground instead of the noise,
up to 8193 × 8193 samples: 8 × 8 km at a metre. `size` is its side in metres and `height` the
metres from black to white; black stands at the entity, so a map reaches from its `position` up.
`resolution`, `frequency`, `octaves` and `seed` are the noise's and are not read. Everything else
(`material`, a `Material` beside it, the shadow flags, the transform) is as for any terrain.

| the file | what it is |
| --- | --- |
| `land.png` | a grey PNG of 16 bits a sample. 8 bits load with a warning: 256 steps show as terraces. Colour is refused. Alpha is not read |
| `land.r16`, `land.raw` | the samples alone, 16-bit little-endian, rows from −Z to +Z, each from −X to +X; a square number of them |
| `land/tile_{x}_{y}.r16` | a square of equal tiles, either kind, counted from 0 or from 1: `{x}` along +X, `{y}` along +Z |

Tiles whose edges repeat their neighbour's (2ⁿ + 1 samples a side, or every shared edge equal)
are joined on that edge; tiles that disagree there by a little meet in the middle, with a warning;
any others lie side by side. `zigame check` names a file that is not there, is not grey, is not
square, is too large, or is a tile of another size. The readers are `image/png_gray.zig` and
`terrain/height_files.zig`; the fuzz target is `height_map`.

**The map is kept whole**, two bytes a sample (134 MB for the largest), once however many
terrains name it: a body, a script and a crowd are answered from it, never from what is drawn.
`ops/height_terrain_ops.zig` reads it on a worker's thread; until it comes the terrain draws
nothing, and a tick, a picture or a script's question waits for it. A file that changed is read
again the same way, the old ground standing meanwhile.

**Drawn in tiles of 64 × 64 quads**, whose quads are one sample wide near the eye and twice as
wide for each level out (`terrain/height_tiles.zig`). A level reaches 192 of its own quads (more
on a screen taller than 1080 pixels). Over the last quarter of its reach every second vertex of a
tile slides along the mesh onto its neighbour, so the tile has become the next level's, vertex for
vertex, where that one takes over. Nothing pops, and both sides of every edge are the same points
to the bit: there are no skirts and no seams to hide. `height_tiles_tests.zig` matches every edge
of every tile from many eyes, with tiles missing too.

The GPU writes the vertices (`gpu/height_terrain.zig`, `shaders/height_terrain.wgsl`) into ordinary
vertex buffers, again only while a tile is between two levels and the eye moves; from there a tile
is a mesh like any other to the materials, the shadows and the culling. **A moving camera copies at
most 16 tiles a frame.** A tile that is not there yet shortens its level's reach to short of it, so
the coarser level stands in, and the reach grows back over 24 frames. A still picture, and the
first frame after a cut, copy all they need at once. A tile is 145 KB on the GPU; a renderer keeps
those the view needs and 64 to spare, never more than 1,024 (148 MB), and writes over the one
unseen for longest. Flown across at 1080p, an 8 × 8 km map keeps about 350 tiles (48 MB) and draws
at most 600,000 triangles, copying at most 5 tiles a frame.

A terrain's scale may stretch it; a negative one (a mirror) is not supported on a height map.

**Where a volume is set into it** (docs/PROCGEN.md → "A volume set into a height map") the map is left
open: a tile that meets the opening has indices of its own, without the quads that lie in it
(`terrain/opening.zig`), and every other tile shares one index buffer as before.

**A cliff close up.** The ground is shaded by the normals at its samples, blended across each
quad. Where it turns from flat to steep within one sample, at the foot or the crest of a cliff, the
line where the sun leaves the wall falls inside one quad, and the quads along the cliff draw it as a
sawtooth one quad tall. Width by height is not the measure: the cliff of the landscape the tests make
(`terrain/landscape.zig`) was at least three samples from foot to top on the largest map, but it
rose 54 m and turned by up to 83° from one sample to the next, and from 120 m its close picture
stood in teeth about 5 px tall at 720p. It now rises over 32 samples by a smootherstep and turns
30° at most (`landscape_tests.zig`), and the teeth are gone. A straight edge at a slant still
zig-zags a little whatever its width, about half a pixel from a hundred metres
(`gpu/height_cliff_tests.zig`: 0.76 px one sample wide, 0.51 px three wide), and heights that change
from one sample to the next double that (1.08 px), so the landscape keeps only the octaves four
samples or more across (`octavesFor`). A map of your own: round the foot and the crest of a cliff
over three samples or more, or build the cliff from meshes. Far off, a quad of a coarser level spans
2, 4 or more samples and reads the map at its corners alone, so a crest narrower than that shows
teeth at that distance.

**Ground and growth.** Up to eight materials by slope, height and mask are a `TerrainMaterials`
beside the terrain ("Ground materials"), and grass, rocks and trees by rule a `TerrainScatter`
("What grows on the ground"). Caves, and ground that can be dug, are a `TerrainVolume` set into the
map with `cuts_terrain`.

**Left:** the noise terrain wears one material (ground materials are a height map's) and stays one
mesh of at most 256²; growth is primitives, not models; a ground
material's maps other than its colour and its normal map are not read; water
floats nothing by itself (a `Buoyancy` on it does: docs/PHYSICS.md); a river that follows its bed and waves
that break on a shore by themselves are a project's own shader's. Without `clarity`
it mirrors the sky or a probe, and what is on screen where the camera asks for it ("Screen-space
reflections").

A ground that streams, has caves, collides and can be dug is the `Planet` / `TerrainVolume`
pair (docs/PROCGEN.md): the same renderer draws their chunks through `collectChunks`, one draw
per biome part, from `WorldRenderer.chunk_source` — the Session's procgen registry, which each
host sets (null draws none, so a host that never heard of planets renders as before); a
headless renderer also sets `chunk_stream_on_render`, so a screenshot builds every chunk its
camera wants before drawing, while the editor streams per frame. The parked tree's GPU compute
backends (`procgen/gpu/`) stay unwired — generation is on the CPU.

### Ground materials

`TerrainMaterials` beside a height-mapped `Terrain` paints up to eight materials over it. Each row
lies where its slope (degrees from flat), its height (metres over black) and its mask say, and
covers the rows before it, and the terrain's own `material` under them all, by that much.

| field | what it does |
| --- | --- |
| `material` | a colour, a preset or a picture under `assets/`; its colour, roughness, metal and normal map are read, its other maps are not |
| `tile` | metres one repeat of its pictures covers (4) |
| `slope_min`, `slope_max`, `slope_blend` | where it lies by slope, faded across `slope_blend` degrees centred on each end; from 0 or to 90 is no limit |
| `height_min`, `height_max`, `height_blend` | where it lies by height, faded the same way; ±10000 is no limit. The edge wavers by up to half the blend over 16 m, so a snow line is no contour line |
| `mask`, `mask_channel` | a picture under `assets/` laid over the whole map, its left edge at −X and its top row at −Z; the row lies as much as the channel (red by default) says |

**Still one draw a tile.** Every pixel weighs the rows itself (`shaders/height_ground.wgsl`, after
`pbr.wgsl`, lit by the same `shade_maps` as any surface: shadows, fog and the sky as before) and
reads a row's pictures only where its share is 0.4 % or more. The pictures are copied once into
two arrays, the colours and the normal maps, at most 1024 a side with every level, and the masks
into a third (`gpu/height_ground.zig`); again when a picture or a mask changes. A changed number
(a slope, a colour) is written over and nothing is copied.

**No repeat across kilometres.** A picture is read twice, each read turned and shifted by a variant
that wanders slowly over the ground (a value noise two and a half repeats across), and the two are
blended as it runs from one variant to the next. The lean of its normal map is turned with it, so a
bump is lit from the side the light is on whichever way its picture lies. A second, larger scale
only moves the repeat further out; a turn per grid cell needs four reads to hide the cells' edges. In
`height_ground_tests.zig` a picture repeated every 4 m is 0.99 alike to itself one to three repeats
along when a terrain wears it plainly, and 0.04 as a ground material.

**Masks** are read by the Session when a row first names one (`ops/terrain_ground_ops.zig`),
whole, at most 8192 a side, and again when the file changes. A row whose mask is not there lies
nowhere. The Session hands them to the renderer and to growth through the hidden
`ground_rules.Masks` on the entity; `terrain/ground_rules.zig` says on the CPU what the shader says
on the GPU, for growth that keeps to one material. A terrain without the component, or with no
rows, draws as before, byte for byte.

**The rock of a volume set into the map** (docs/PROCGEN.md → "A volume set into a height map") is
one more material of the same ground, read along the three axes so that a wall and a roof are not
smeared (`ground_rock`). It takes a slot the rows leave free, or the row's with the same `material`;
with all eight rows in use it is the last row that lies on the steepest ground (`slope_max` 90). A
terrain with no rows keeps its own material, and a ground is made for its volumes' rock alone.

`zigame check` names a mask or a row's picture that is not there, either component on an entity
with no `Terrain` or on a terrain with no height map, growth kept to a material slot the terrain
has not, and a `mesh` that is neither a primitive nor a model that is there (`project/render_check.zig`).

### Many copies of a model

A `ModelScatter` needs no terrain. Put one on an entity with a `Transform` for
each model. This field of stones can be moved, turned or scaled as a whole.

```json
{
  "Transform": {},
  "ModelScatter": {
    "mesh": "assets/stone.glb",
    "places": "assets/stones.places",
    "draw_distance": 500,
    "cast_shadows": true,
    "solid": false
  }
}
```

The model keeps its own materials. A `Material` on the entity can override them,
including a custom `shader` that reads `Surface.color` from `COLOR_0`. A `#Node`
on `mesh` selects one part. Copies use the model's rest pose.

The loader groups the places into 64 m cells in the entity's own space. Each
copy uses the detail levels of its model and the same 16-frame transition as
a `MeshRenderer` in a live view. The permitted error grows smoothly from one
pixel for a bounding sphere 320 pixels across to three pixels at 64 pixels
and below. Scattered models can use up to five further levels for distant
silhouettes (docs/ASSETS.md, “Detail levels”). A still draws full detail.

For each opaque part of a stationary `ModelScatter` the renderer keeps one
instance per place in the same GPU buffer as ground growth. It builds the
transforms and bounds in cell order once, including places out of sight.
Moving the camera tests groups of up to 64 copies against the view and
shadow reach on the CPU, then selects rows by bounds, distance and detail
level. A changed selection sends four bytes per pick. An unchanged view
reuses its selection once fades finish, unless there are active software
occluders. A changed model or places file replaces its rows. Removing the
entity releases them. `zigame perf` tells what they cost under the scatter's name.

A streamed picture gets the levels the copies show together: the finest one
any of them needs, asked for in every frame (docs/ASSETS.md → "Streamed
textures"). A lit decal knows the copies it lies on like any other mesh.

**Copies drawn one by one.** Some scatters cannot be drawn like that. Each
copy is then a draw of its own in every frame, which looks the same and takes
the processor many times as long: a material that is see-through, has a coat,
a sheen or glass, or has depth, detail or wear; a material that changes in
every frame; a scatter whose entity moves, while it does; copies that do not
fit the shared buffer; and the models a `TerrainScatter` rule grows. When this
goes on for 20 frames with 1,000 copies or more the log says so once, with the
reason and what to do, and `zigame perf` names the scatter
(`gpu/copies_apart.zig`). A still and a copy that fades between two levels are
drawn that way too, and nobody is told. When a whole part falls back, its
cells are culled before testing copies.

Opaque copies use the same depth tests as ordinary models. A custom shader
may discard pixels, so a mesh wearing one cannot itself hide other meshes
in the depth pyramid. A stable random rank thins copies between two pixels
and half a pixel across and over the last 18% of `draw_distance`.

Only copies within 80 m of the eye can cast shadows. In a live view the
shadow can use a coarser ordinary level with an error of up to 4% of the
model’s longest side. It never uses more triangles than the visible level.
Opaque scatter casters share the kept shadow maps. A change of rows or
level invalidates the old and new bounds. While the eye moves, the casters are
the copies whose shadow can fall into the picture. While it stands still, they
are all copies within the 80 m, so looking round draws no shadow again: only
the first turned frame does, once. Where a map is drawn in every frame anyway,
for cutouts and while a lamp with a shadow map moves, they stay those of the
picture. Cutouts and fading copies go through the moving layer. See docs/PHYSICS.md for `solid`.

Copies are lit by bounced light like everything else. They throw none themselves
and hide none from others, for no ray meets them ("The scene rays are traced through").

A `.places` file starts with the four bytes `ZPLC`, a little-endian u32 version
(1), and a little-endian u32 count (at most 1,048,576). Each record is ten
little-endian f32 values in order. First come x, y, z in metres, then quaternion
x, y, z, w, then scale x, y, z. Y is up. There is no padding or trailer.
A missing or invalid file leaves the entity in place with no copies. `zigame check`
names the file and the reason.

**One copy at a time.** Without a `places` file there are no copies yet: the first one placed makes
`assets/<entity>.places`, names it on the component and saves the scene. Four ways do the same:

- in the editor, **Place by hand** on the component's card (docs/EDITOR.md → "Copies of a model");
- `zigame copies <dir> place <id> --at x,y,z`, `remove`, `ls` (docs/COMMANDS.md);
- the tools `edit_copies` (one, or up to 4,096 in a call) and `list_copies`;
- `/edit_copies` and `/list_copies` in the chat.

They speak of metres and degrees in the level, wherever the entity stands and however it is turned or
scaled. With `standing` a position is a point on the ground and the model stands on it. `remove` takes
the copy the point is on, or the nearest within 2 m; with a radius it takes every copy that stands
within it. A copy's `index` is its row, so it changes when one before it is taken out. All refuse while
the game plays, refuse a copy more than 1,000 km from its entity, and leave a file that is no places file
as it is. For a wood or a field use
`TerrainScatter`, or write the file with a script.

### What grows on the ground

`TerrainScatter` grows things on a height-mapped `Terrain` by rule, up to eight rules:

| field | what it does |
| --- | --- |
| `mesh`, `material` | a primitive (cube, sphere, plane, cylinder, cone or torus) or a glTF model under `assets/` and what it wears |
| `density`, `spacing` | things a square metre where every rule allows, and metres always kept between two of one rule |
| `slope_*`, `height_*`, `mask`, `mask_channel` | where it may grow, as a ground material's (hard edges: the density fades) |
| `on_material` | only where that material lies: 0 the terrain's own, 1 the first row; −1 anywhere |
| `scale`, `scale_jitter`, `sink`, `tilt` | its size, how much that varies, how far into the ground it stands, and how far it leans with the ground (0 upright, 1 square to it) |
| `seed` | another seed, other places |
| `draw_distance`, `cast_shadows` | metres from the eye it is drawn to, and its shadow |
| `weather_wind` | how much of the `Weather`'s wind it leans with, 1 all of it and 0 none |
| `solid`, `trunk_width` | what of it stops a body: `none`, `whole` or `trunk`, a post so many metres across (docs/PHYSICS.md → "What grows, solid") |

A model stands with its origin on the ground. The default rule material or an
empty `material` keeps the file's own materials. A material file named by a rule
can supply its own shader. Model copies follow the same drawing rules as
`ModelScatter`: they thin over the last 18% of the distance, where primitives
begin at two thirds of it. Wind bending applies to primitives.

**The same places on every machine.** A rule's candidates are a grid over the whole map at its
pitch (one over the root of the density, or the spacing if wider), each moved within its square so
two are always `spacing` apart and kept by chance as the density, slope, height, mask and material
allow. Each draws its numbers from SplitMix64 keyed by the seed, the rule and its place on the grid,
and stands at `HeightMap.heightAt`, leaning by `normalAt` (`terrain/scatter.zig`): a 32 m cell grown
alone gives the same places as the whole map, and `scatter_tests.zig` pins their digest.

**Drawn near, thinned far.** The renderer grows the cells within a rule's `draw_distance` of the
eye and keeps them, at most 2,097,152 places (109 MB) in 65,536 cells, letting go first of the cells
seen longest ago, and of any not seen for 600 frames (`gpu/height_scatter.zig`). Each rule is one
instanced draw: whole out to two thirds of its distance, then fewer and fewer by a rank each place
drew, none past it, so the edge of the growth is a thinning and never a line. A frame draws at most
1,048,576 things and grows at most 48 cells while the eye moves; a still picture grows all it sees.
In a volume set into the map nothing stands where the ground was dug, buried or carved, and a dig has
only the cells it reached grown again (`procgen/window_ground.zig`).
Nothing grown is simulated: a tree that falls, or a rock that is pushed, is an entity of its own.

**Kept on the GPU** (`gpu/kept_growth.zig`). What the things of a cell are drawn with is worked out once,
when the cell first comes into view, and written there: 176 bytes each, 762,600 of them at most (134 MB;
the buffer grows as it is needed). From then on a frame only names the ones it draws, four bytes each,
and the gather pass puts them side by side ("Kept draws"), without those a hill or a wall hides ("What
hides what"). They are written again when the terrain moves or the rule looks another way. A rule that
does so every frame, a frame with fewer than 1,024 things in all, and whatever finds no room are worked
out for each frame. The picture is the same bytes either way, in a scene without weather: `kept_growth_render_tests.zig` changes all
of it in turn, flies over it, and holds each frame to a renderer that keeps nothing.
With 41,000 things in view drawing takes the processor 2.6 ms, and 4.5 when each is worked out for the
frame (the land of docs/TESTING.md → "Targets", best frames).

**It leans with the wind** of the scene's `Weather` (`environment/plant_wind.zig`). The top of each thing
goes with the wind at its foot, a ninth of its height at 12 m/s and a quarter at 25, so a gust is seen
crossing a meadow; it sways about there, a blade of grass faster than a tree, and its foot stays where it
is. When the floating origin moves, every plant stands as it stood. It leans whole, as a stiff stem does, and does not curve. What is three times as tall as it is wide
gives way fully, what is no taller than wide (a rock, a round bush) not at all, and a `plane` never does;
`weather_wind` on the rule takes less of it. The gather leans what the GPU keeps, so nothing is written
again for the wind, and the shadows, the motion vectors and what a hill hides follow. It is only shown: no
digest reads it, and a scene without a `Weather` draws the bytes it always did.

## The winding contract

**Every triangle this engine draws is wound counter-clockwise as seen from OUTSIDE the
surface, and the back face is culled.** The pipeline states say so —
`gpu/forward_pipeline.zig` builds every `LitPipelines` variant
(`[toon][skinned][hdr][translucent][double_sided]`) with `frontFace = CCW` and `cullMode = Back` (the
`double_sided` variant is the one deliberate exception, for leaf cards and single-sided
walls; the shadow passes cull nothing, because a depth-only pass has no front to speak
of). So the rule is a property of the *geometry*, and every generator in
`src/scene/mesh/` owes it: `tl, tr, bl` + `tr, br, bl` for the grid meshes (`sphere`,
`torus`), `centre, a1, a0` for a +Y cap and `centre, a0, a1` for a −Y one (`cylinder`,
`cone`).

**An inside-out closed surface does not look broken, and that is the whole problem.**
Cull the front faces of a sphere and the camera is shown the *inside of the far
hemisphere*: the silhouette is still exactly right, the shadow is right (the shadow pass
culls nothing), picking is right (it uses analytic bounds, not triangles), and the depth
buffer is nearly right. What you get is a **flat disc of one colour with no specular
highlight anywhere on it** — because the normals being shaded all lean away from the eye
— and, where the shape meets a plane, **a ring with the ground visible through the
middle**. `sphere`, `torus` and both `cylinder` caps shipped that way until 2026-09-06
and four separate probes reached the index buffer before anyone suspected the winding.

The guard is `scene/mesh/mesh_winding_tests.zig`: for every generator, at the
tessellation the renderer asks for *and* at the minimum, every triangle with area
satisfies `dot(cross(b − a, c − a), na + nb + nc) > 0` (`mesh.windingCensus`). It knows
nothing about spheres, so a seventh primitive is covered the day it is added — and a
cross-check against `components/mesh_renderer.primitive_meshes` fails if one arrives with
no case. `gpu/winding_render_tests.zig` is the same claim in pixels, from the
`top_down_2d` template's own overhead camera. Census before the fix, counting triangles
wound INWARD: sphere 1216 of 1280 (64 pole triangles have no area), torus 1024 of 1024,
cylinder 64 of 128 (both caps) — and cube 0 of 12, plane 0 of 2, cone 0 of 64, which is
what makes those three the control.

⚠ **`@sin(pi)` is −8.74e-8 in f32, not 0.** The UV sphere's bottom ring is therefore at
radius −4.4e-8 rather than on the axis: mirrored, so its pole fan is neither arealess nor
wound like the rest of the surface. Nothing renders differently at that size, but "the
pole fan is degenerate" stops being true and a winding census has to guess — with the
answer depending on the segment count. `sphere.zig` snaps both poles (`sp = 0`,
`cp = ±1`) so the 64 pole triangles are exactly degenerate at every `rings` value.

## Materials

Two things name a surface, and `gpu/world_materials.resolveMaterial` is the one place they
meet:

- **`MeshRenderer.material`** (a string) picks a colour in one word: a named preset
  (`ground`, `blue`, `red`, `metal`, `gold`, …), `#rrggbb`, a PNG or JPEG under `assets/` (its base
  colour), or empty (a glTF mesh keeps its own file material; a primitive keeps the
  default grey). A file material is its five maps (base colour, metallic-roughness,
  normal, occlusion, emissive: docs/ASSETS.md → "glTF materials"), its base colour, metal
  and roughness factors and its **glow**: `emissiveFactor` times `KHR_materials_emissive_strength` (what Blender's
  exporter writes for an Emission Strength past 1), radiance that goes through the tone
  mapper and the bloom like any other — the swarmling's visor and seam
  (`materialFromGltf`, `gltf_emissive_tests.zig`; each lane held to [0, 1], the strength
  to 1000). Its **alpha test** and **sidedness** come too: `alphaMode: "MASK"` is a cut-out
  at `alphaCutoff` (0.5 by default), and `doubleSided` draws both faces
  (`gltf_alpha_tests.zig`). A character's drawn eyes and mouth are cut-out decals; read as
  opaque, they drew as black rectangles. An art style's `Material` (`keep_base`) keeps the
  file's cut-out (`world_materials.keptCutoff`). `KHR_materials_unlit` makes it
  **unlit**, the flat colour `Material.unlit` draws (`assets/cache_tests.zig`), and
  `keep_base` keeps that too.
- **`Material`** (`components/material.zig`, optional, sits next to the `MeshRenderer`) is
  the dial box: `metallic`, `roughness`, `emissive` + `emissive_strength`, `normal_scale`,
  `occlusion_strength`, `alpha` + `alpha_mode` + `alpha_cutoff`, `uv_scale` + `uv_offset`,
  `double_sided`, `unlit`, `weather` ("Wet and snowed-on ground"), and five texture paths (base colour,
  metallic-roughness, normal, occlusion, emissive), then what is beyond the maps: layers ("Surface
  layers"), depth ("Depth in a surface") and what keeps it right from any distance ("Close and far"). A
  scene with no `Material` renders exactly as before this feature landed — and so does one
  that adds a bare `Material{}` (see below).
- **A material FILE** — `assets/materials/<name>.json`, named from
  `MeshRenderer.material` — is that same component in a file, so one surface can be worn by
  any number of entities and edited in one place (docs/ASSETS.md → "Materials as files").
  An inline `Material` component on the same entity wins.

**Precedence, per field:** with no `Material` the base (preset/hex/texture/glTF factor) is
used as-is. With a `Material`, every scalar field it carries wins outright — **except
`base_color`, which multiplies the base** rather than replacing it (`material: "gold"` +
`base_color: [1, 0.5, 0.5, 1]` is a redder gold). **`keep_base`** turns the rule round for three
fields: with it on, the base's `metallic`, `roughness` and emission stay (each glTF primitive keeps
the glow it was exported with, a gold preset stays metal) and the component brings only its
lighting model and toon dials, its maps and `base_color`'s multiply — what an art style adds to a
mesh that had no `Material` ("Art styles"; `material_render_tests`: a toon `keep_base` surface over
a glowing gold keeps metallic 1 and the glow, the same surface without it drops both). Draw-only:
the state digest never reads it.

**A model's own maps under a `Material`** (`resolveMaterialMaps`,
`gltf_material_render_tests.zig`). Its metallic-roughness and emissive maps go with the numbers
they scale: a component's `roughness: 0.2` is 0.2 and not 0.2 of a picture, so they stay only with
`keep_base`. Its base colour, normal and occlusion maps are about the mesh and stay either way,
the last two scaled by the component's `normal_scale` and `occlusion_strength`. A map the
component names replaces the model's. `MeshRenderer.material` on a model (`"gold"`, a colour)
does the same as a component without `keep_base`.

**Occlusion** is shading baked into a picture: its red channel darkens the light from around (the
Environment's, or the flat ambient), never the sun's or a lamp's, as glTF asks. When it is the
red channel of the metallic-roughness picture (an "ORM" texture) the pixel has read it already and
it costs one multiply-add; as a picture of its own it is one more read, in a pipeline variant of
its own (`LitVariant.occlusion_map`).

**`Material{}` is a no-op.** When nothing else named a colour (no `MeshRenderer.material`,
no glTF factor) the base is `default_material` — exactly the grey the mesh would have drawn
without the component — so adding a `Material` to tweak the roughness no longer bleaches
the mesh white. That was the v1 wart, and `material_render_tests` now pins its absence
pixel for pixel. An **authored** `base_color` (anything but the default white) still
multiplies white in that case, so `[1, 0, 0, 1]` is `#ff0000` and not a dimmed version of
the grey: the default white means "no opinion", any other value means "this is the colour".
One roughness number (`default_roughness`, 0.5) is shared by the default material, the
textured material, a `#rrggbb` and the component's own default, which is what makes the
no-op exact rather than approximate. The five texture paths are additive: each
is loaded through the asset cache and multiplied into the matching factor; `normal_scale`
only reaches the shader when a normal map actually loaded — 0 is the shader's "skip the
tangent-frame reconstruction" signal, so a `Material` with a scale but no bound map still
costs nothing.

**How the data reaches the shader.** Every PBR parameter — albedo, alpha, metallic,
roughness, occlusion strength, emissive, normal scale, the unlit flag, receive-shadows — rides in
`InstanceData` (`gpu/gpu_types.zig`), the same per-instance buffer that already carries the
model and normal matrices. One contiguous buffer write per frame, zero extra per-draw
binding work; the cost that *is* per-draw is the **texture maps**, which are bind-group
state (group 1) because wgpu has no per-instance way to select a texture. `assets/cache.zig`
memoizes one bind group per distinct set of texture views (`AssetCache.materialGroup`),
keyed by the views' pointers, so a hundred entities sharing one `Material` share one bind
group and the group is only rebuilt when the actual maps change.

**Colour space is a property of the slot, not the file.** Base colour and emissive are
authored in sRGB and uploaded `RGBA8UnormSrgb` (the hardware decodes to linear on sample);
metallic-roughness, normal and occlusion maps hold *numbers* and upload `RGBA8Unorm`, sampled
exactly as stored. (A live host has them in blocks: `BC7RgbaUnormSrgb`, `BC7RgbaUnorm` and, for
normals, `BC5RgUnorm`; docs/ASSETS.md → "Compressed textures".) The same PNG bound in two slots is
therefore two GPU textures — `assets/cache.zig`
keeps one map per colour space (`texture()` for sRGB, `linearTexture()` for linear) so this
never silently double-decodes a normal map. Metallic-roughness follows glTF packing: green =
roughness, blue = metallic.

**Normal mapping** reconstructs a tangent frame per pixel from screen-space derivatives of
world position and UV (Schüler's cotangent frame) rather than carrying a tangent vertex
attribute — the engine's vertices are position + normal + uv only. `pbr.wgsl`'s
`bend_normal` takes those derivatives from the *caller*: WGSL's `derivative_uniformity` rule
makes `dpdx`/`dpdy` inside a branch an error, and whether a normal map is bound is
per-instance data the compiler cannot prove uniform, so the derivatives are always computed
and the branch only decides whether to use them. The maps are glTF's (and OpenGL's, and Blender's):
red leans the way `u` grows, green up the picture. A DirectX map has its green the other way
round; a negative `normal_scale` turns both, so flip the green channel when you export one.

**Alpha modes.** `alpha_mode` decides what `alpha` means:

| Mode | What | Pass | Shadow |
| --- | --- | --- | --- |
| `blend` (default) | `alpha < 1` blends | sorted translucent | none |
| `cutout` | a pixel whose final alpha (the component's × the base-colour map's) is below `alpha_cutoff` is **discarded** | opaque | a real, cut-out one |
| `opaque` | `alpha` is ignored | opaque | yes |

`cutout` is what leaves, fences, grass cards and hair need. It is binary, so it stays in the
opaque pass however low its `alpha` is, and the shadow pass has an **alpha-tested pipeline
variant** for it — a fragment stage that samples the base colour and discards. That variant
is used only by cutout draws, so an ordinary shadow still runs no fragment shader at all.
Measured on the shadow rig: ground luma under an opaque caster **84.9**, under a blended one
**188.7** (no shadow), under a cutout one **84.9**. The cutoff rides in `InstanceData`'s
`flags.z` and is **0 for every non-cutout material** — the shader's "no alpha test" signal,
the same trick `normal_scale` uses for "no normal map".

**UV transform.** `uv_scale` and `uv_offset` multiply and shift a mesh's first UV layout before **every**
map of the material is sampled; the transform is applied once per vertex, not per sample.
`uv_scale: [4, 4]` repeats a tile four times across the same geometry (the sampler already
repeats, so nothing else changes). Measured: scale 1 → 1 edge across the probe scanline,
scale 4 → 3; `uv_offset` 0.5 on a two-cell checker flips the probe from 0 to 255.

**Translucency.** With `alpha_mode = blend`, `alpha < 1` moves a draw into a second, back-to-front-sorted pass
(`WorldRenderer.pushDraw` buckets it; the sort happens once per frame in
`collectInstances`) rendered after every opaque draw, through a pipeline variant with
depth-write off (it still depth-*tests* against the opaque scene) and source-alpha blending.
A translucent surface has no single depth to write into a shadow map, so it never casts one.
How that pass is laid out, and where particles go in it, is "Transparency" below.
`double_sided` is the other axis of the same variant table
(`LitPipelines`, four pipeline objects built at init, the rest on first use):
back-face culling off, for leaf cards and single-sided walls seen from behind.

**`unlit`** skips the entire lighting loop: the fragment shader returns the base colour plus
emission, gamma-encoded, with no tone mapping (so `#ff0000` lands as `#ff0000`, not the
ACES-curved version) and no shadow lookups — it never samples the shadow maps and never
casts into them either.

**Cost.** Every draw always binds the same five-entry group-1 layout now (base colour,
sampler, metallic-roughness, normal, emissive), whether or not its entity has a `Material` —
an object with none just binds the pipeline's `default_material_bind_group` (three 1×1
whites + one 1×1 flat normal) and the shader samples those instead. So the fair cost
question is not "with vs without the feature" (there is no cheaper path left to compare
against) but "what a scene actually pays for *using* per-object materials": headless-measured
on an RTX 4080 SUPER, 200 instances at 1280×720, 120 timed frames (`renderToPixels`,
readback included) — a scene with no `Material` at all (every draw sharing the one fallback
bind group) averages **2.375 ms/frame**; the same scene with every instance carrying a
distinct `Material` bound to one of five textured combinations (five real bind groups, four
loaded PNGs each) averages **2.967 ms/frame** — a **0.59 ms delta across 200 draws**, i.e.
on the order of 3 µs/instance for a `setBindGroup` plus the fragment's extra texture
fetches. A scene where many entities *share* one `Material` (the common case — a shared
material asset, not one-off per instance) pays only the fetch cost: `AssetCache.materialGroup`
memoizes the bind group by the four texture views, so identical materials across any number
of entities cost one bind-group creation, not one per entity.

**Mipmaps.** Every material texture is mipped to 1x1 when it loads, on the CPU, and the
smooth sampler filters trilinearly across the chain (`assets/texture.zig`). The marks that
effects leave are read by one that follows the slant of a floor besides (`Filter.lying`). CPU rather than
a GPU blit chain because a texture is loaded outside any command encoder — a GPU chain needs
a pipeline, a shader and one render pass per level plus a submit in the middle of an asset
load — the pixels are already decoded on the CPU, and the thing that actually matters,
**averaging in linear light**, is three lines here and another shader there: black and white
average to **188**, the sRGB encoding of 0.5 linear, not to the 128 a naive byte average
gives and that darkens every level below it. `mipmaps: false` in the file's import sidecar
turns it off for pixel art and sprite sheets, where a mip is bleed rather than detail
(docs/ASSETS.md → "Import settings").

**What is left.** Without an `Environment` the ambient term is still the flat
`scene.ambient` constant times albedo times AO, so metals with no direct light on them read
flat grey; with one, they reflect the sky (see "Environment"). The base-colour map's alpha
reaches the **alpha test** but not the blend: a translucent draw's opacity is the component's
`alpha` alone, so a PNG with a soft alpha channel bound as a base colour still blends
uniformly, and a file's `alphaMode: BLEND` is drawn opaque. No anisotropic
filtering (the mip chain fixes minification, not grazing angles).

## Surface layers

What a surface can wear over metal and roughness: the glTF extensions' models, each a few
`Material` fields, read from a model's file (docs/ASSETS.md → "glTF materials") or written on
the component. The one description of them is `assets/surface_layers.zig` (`Layers`, `Layer`);
the shader is `shaders/pbr_layers.wgsl`.

| Layer | `Material` fields | glTF extension | What it draws |
| --- | --- | --- | --- |
| Highlight | `ior`, `specular`, `specular_color` | `KHR_materials_ior`, `KHR_materials_specular` | how strongly what is not metal mirrors, and in what colour: water 1.33, diamond 2.4 |
| Clear coat | `clearcoat`, `clearcoat_roughness` | `KHR_materials_clearcoat` | a varnish with its own highlight over everything, the glow too: car paint, lacquer. A file's may have its own normal map |
| Sheen | `sheen_color`, `sheen_roughness` | `KHR_materials_sheen` | fibres that catch the light at the edge: velvet, satin. What is under it gets that much less |
| Anisotropy | `anisotropy`, `anisotropy_rotation` (degrees) | `KHR_materials_anisotropy` | a highlight stretched along the grain, the mesh's u turned counter-clockwise: brushed metal, hair |
| Iridescence | `iridescence`, `iridescence_ior`, `iridescence_thickness` (nanometres) | `KHR_materials_iridescence` | a thin film whose colour turns with the view: soap, oil, a beetle |
| Glass | `transmission`, `thickness`, `attenuation_distance`, `attenuation_color` | `KHR_materials_transmission`, `KHR_materials_volume` | what is behind it, bent by `ior`, blurred by `roughness`, tinted by its depth |
| Thin leaves | `diffuse_transmission`, `diffuse_transmission_color` | `KHR_materials_diffuse_transmission` | light through and scattered: leaves, paper, a lampshade lit from behind |

A `Material` beside a model replaces its file's layers along with its metal and roughness; one
with `keep_base` keeps them, and a layer it names itself replaces that one, its maps included.
Layers are `pbr`'s: a toon, unlit or custom surface draws none, and nor does a crowd unit. The
maps of a layer come from a model's file alone; the component has numbers. Every field is
presentation only.

**A surface without one pays nothing.** The layers are in a shader module of their own
(`gpu/layered_pipeline.zig`), so `pbr.wgsl` does not hold a line of them
(`gpu/shadow_system_tests.zig`, "what a lit pixel costs"). The module, its buffer and its
pipelines are made when the first draw with a layer arrives, one pipeline for each set of layers a
scene wears, each layer an `override` constant, so a varnished car does not pay for glass.
The numbers are in a buffer of their own, an entry for each different material, and a layer's maps
in two texture arrays (colours and numbers), because the plain surface already fills the texture
slots a browser gives a shader: pictures of different sizes in one array are scaled to the largest.

What a wall of one filling the picture costs on a Radeon 8060S, the main pass of a scene with a sky,
a sun and two lamps: the best of four rounds at 1920x1080, which agree to 0.01 ms, and of sixteen at
3840x2160, where other work on the GPU leaves about 0.4 ms of doubt:

| Wall | Instructions | Reads | Registers | 1920x1080 | 3840x2160 |
| --- | --- | --- | --- | --- | --- |
| plain, with layers elsewhere or not | 1,876 | 38 | 72 | 0.93 ms | 2.7 ms |
| highlight | 1,982 | 42 | 84 | +0.08 | +0.2 |
| leaf | 2,060 | 42 | 84 | +0.16 | +0.1 |
| anisotropy | 2,119 | 40 | 84 | +0.26 | +0.8 |
| iridescence | 2,211 | 43 | 84 | +0.29 | +0.1 |
| clear coat | 2,221 | 43 | 96 | +0.31 | +0.2 |
| clear coat with its three maps | 2,221 | 43 | 96 | +0.41 | +0.8 |
| sheen | 2,176 | 42 | 96 | +0.37 | +0.7 |
| glass | 2,091 | 43 | 84 | 1.07 ms, and 0.47 for the copy | 2.9 ms, and 1.2 |

The copy is the same for any amount of glass on screen, and a frame with none does not make it. A
small surface costs its share of these.

**Glass** is drawn after the opaque meshes, their reflections and the decals, over a copy of the
picture so far (`LayeredPipelines.takeBehind`), each level of it half the one before for rough
glass. So:

- It shows what is opaque behind it, sprites, particles, effects and other glass left out.
- It writes depth and throws no shadow, so the sun shines through a window (→ "Glass lets light in"). It is not lit from
  behind by what comes through: that is `diffuse_transmission`.
- Keep `alpha` at 1. Below it, the pane is also blended over the picture it already shows.
- `thickness` 0 is a thin pane, which bends and tints nothing. A solid ball's is its diameter. The
  light is bent once, going in, so a ball magnifies what is behind it and does not turn it over.
- A frame that shows glass and has no post-processing is drawn on a texture in the window's own
  format and then onto the window, for the window cannot be read; everything in it but the glass is
  the same to the byte.
- A reflection probe's picture leaves glass out, and so do screen-space reflections.

The grain of a brushed surface is found from each triangle's UVs, not read from the file's
`TANGENT`: on a coarse ball the stretched highlight shows its triangles at the rim.

## Depth in a surface

Stones that stand up and joints that sink, on a mesh as flat as before: the eye's ray goes on past
the mesh into a height map, and every other map is read where it lands (parallax occlusion mapping).
`gpu/world_surface.zig` says what a `Material` asks for, `gpu/surface_pipeline.zig` draws it,
`shaders/surface_layout.wgsl` and `shaders/pbr_surface.wgsl` are the shader: where the maps lie, and
what they show.

| `Material` field | What it does |
| --- | --- |
| `depth` | metres the height map's black lies under the mesh; its white is the mesh itself. 0, the default, is flat. A cobbled street 0.03 to 0.06, bricks 0.01 to 0.02, a hole in a wall 0.3 |
| `height_texture` | the heights, in the picture's red channel. Empty: made from the `normal_texture` |
| `depth_shadow` | how dark the shadows are that the heights throw on each other: 1 whole, 0 none, and then no light looks for them |
| `depth_cut` | draws nothing where the ray leaves the mesh's own UV layout before it lands, so an edge has the outline of its stones. For a mesh whose texture ends where it does (a slab, a wall, a sign), not for a ball or a box seen from every side |

- **Heights from a normal map.** A texture set often has a normal map and no heights. Its slopes are
  added up to the surface that fits them best (Frankot and Chellappa 1988; `image/relief.zig`), once,
  when the picture is loaded, and kept with the other cooked pictures. The picture has to repeat, as
  a tiling one does; a step with no slope in the normal map (one texel wide, or painted flat) has
  none in the heights either. A model whose maps are inside its file has no picture to name, so it
  needs a `height_texture`.
- **Everything else follows**: the light leans by the normal map or, with none, by the heights; the
  shadow of a thing beside it bends over the stones, for the shadow maps are asked where the light's
  ray passes the mesh; a mirror-smooth floor mirrors by what lies under the pixel ("Screen-space
  reflections"). Lights that cast shadows are followed up through the heights, softer the farther off
  the height in the way is.
- **It is a picture, not a shape.** The depth buffer, collision, the outline of the mesh, its
  motion ("Motion vectors") and the fine shadow of what touches it ("Contact shadows") stay the mesh's:
  a thing on the floor stands on the white of the height map. A decal lies on the stones and in the
  joints ("Decals").
  Past an angle of about 5 degrees a ray goes no farther to the side, so a wall seen edge on does not
  smear.
- **Far off it is the plain picture**, faded in from where the whole depth is three quarters of a
  pixel to where it is nearly two.
- **Not on every surface**: a toon surface, one with a layer ("Surface layers") or a shader of the
  game's own, a terrain with ground materials, a crowd unit and a sprite stay flat.
- **Not all of it at once in Windows' software renderer**, which draws where a computer has no graphics
  driver: it was seen never to end a frame of a surface with depth, `scattered` patches, `far_scale` and a
  `SurfaceWear` together, so there such a surface is drawn as with a `depth` of 0
  (`surface_pipeline.isDrawnFlat`). Every other card draws all of it.

A surface without depth pays nothing: the shader is a module of its own behind `pbr.wgsl`, made with
its pipelines and its buffer by the first frame that draws one, and each part of it is an `override`.
A renderer keeps 48 kinds of such surface, each set of parts on each kind of mesh; one past them is
drawn without, and the log says so once. The heights are bound where a toon surface has its ramp, so the shader stays at the 16 textures a
browser gives it; the numbers are in a storage buffer in group 3, and the instance says which entry
is its own where a toon one says its style. The height map takes half a byte a pixel (BC4).

What it costs is what it covers. A cobbled floor that fills a picture of 3840x2160 takes the main pass
of a Radeon 8060S about a millisecond. With 5 cm of depth it takes 2.2 times as long, seen from 3 m
over it, and 2.5 times seen along it from 45 cm. A card's clock changes with its load, so the two were
drawn in turns, frame by frame.

## Close and far

One set of maps looks right from one distance: up close it is a blur, and from a hill its tile shows
as a grid. A `Material` can ask for four things against that, each by itself or together, on the same
shader as depth (`gpu/world_surface.zig`, `shaders/surface_layout.wgsl`):

| `Material` field | What it does |
| --- | --- |
| `detail_normal_texture`, `detail_scale`, `detail_strength` | grain for up close: a second normal map, `detail_scale` (8) times in one repeat of the others |
| `far_scale` | no tile shows from afar: where a repeat is less than a fifth of the picture high, the maps are laid this many times larger, and again each time it is. 4 is a good start; 0, the default, never |
| `tiling` | `scattered` lays the maps in patches, each shifted its own way, so that the eye finds no tile. For stone, soil, grass, cobbles, plaster; bricks and planks would not meet across two patches |
| `mapping` | `world`: laid out in metres from three sides (triplanar), so a mesh needs no UVs, a box may have any shape and two walls side by side match. `object`: the same, but it goes where the thing goes; what bends slides under it, so a character's maps lie on its own layout. `uv_scale` is then how many repeats a metre holds |

- **`far_scale` is for what has no size of its own**: rock, sand, soil, grass, snow. Cobbles and
  bricks grow with it, and a stone of a metre is no cobble: give those `scattered`.
- **It goes by distance and lens**, not by pixels: nothing changes as the eye turns or stands still,
  or when the frame is drawn smaller and scaled up. Between two sizes the maps fade over, so
  walking towards a hill shows no step.
- **Grain does not vanish, it dulls.** From afar the bumps of a detail map are smaller than a pixel;
  a smaller level of a normal map only keeps how they lean on average, which is hardly at all, and a
  gritty stone would shine like glass. So each level of a detail map keeps in its blue how far the
  slopes under a texel are from their mean, and the shader adds that to the roughness (Toksvig 2005,
  Olano and Baker 2010; `assets/detail_map.zig`). A gritty floor whose glints add up to 0.032 of the
  sun up close mirrors 0.031 of it from where a pixel holds a whole bump; the same floor without its
  grit 0.003.
- **Patches** are a grid of triangles, half a repeat each; a pixel lies between three corners, and
  each brings its own piece of the maps, the nearest one nearly alone (Heitz and Neyret 2018,
  Mikkelsen 2022). They are shifted and not turned: a normal map stays right, and so does wood grain.
- **In metres** the side a wall shows is laid out as someone before it sees it, u to the right and v
  down; on a floor and a ceiling v goes to +z. Where a surface faces between two axes both are read.
  Maps on a mesh's second UV layout (a baked occlusion) stay where the mesh has them. With `world` they
  also stay where they are when a `FloatingOrigin` moves the world's origin (docs/PROCGEN.md), and so do
  the patches of a wear.
- **With depth** every part follows: the heights lie in the same patches, at the same size.
- **On the same surfaces as depth**: see there.

What it costs, in times what the plain floor takes, measured as depth was ("Depth in a surface") and
the same from both places:

| detail | `far_scale` | `scattered` | in metres | all four |
| --- | --- | --- | --- | --- |
| 1.1 | 1.1 | 1.5 | 1.2 | 2.2 |

## Wear

What time and weather leave on a thing, whatever it is made of. A `SurfaceWear` beside a `MeshRenderer`
(or a `Terrain`) says how much there is of each, 0 to 1; where it lies follows from which way the
surface faces, how high its stones stand, how it is bent, and noise. Nobody paints a mask, and a script
that raises `wetness` over a minute lets it rain (`components/surface_wear.zig`,
`gpu/world_surface.zig`, `shaders/surface_wear.wgsl`).

| `SurfaceWear` field | What it leaves, and where |
| --- | --- |
| `edge_wear` | bare material, in `edge_color` and with `edge_metallic` 1 bare metal, where the surface sticks out: up to 0.6 on edges alone, at 1 everywhere |
| `dirt` | grime in hollows and joints first, and in runs down a wall. Rust is dirt with a `dirt_color` of about 0.16, 0.05, 0.02 |
| `moss` | patches where water stays, never on what faces down |
| `dust` | a veil on what faces up, thicker the more there is |
| `wetness` | darkens what soaks it up and smooths all of it; from 0.4 on, water stands in puddles on what is level, in the lowest places first |
| `snow` | on what faces up, the low places first, until it covers all of it |

- **Each lies over the ones above it in the table**, so snow covers a puddle and a puddle covers dirt.
  Moss grows where snow comes last, so a surface with some of both shows both. Snow and moss hide what
  is behind glass; the others are as see-through as it is.
- **The number is the share.** A tenth of dirt, moss or snow covers a tenth of a level floor, nine tenths of
  it cover nine tenths. Where heights or hollows say where it goes first those fill up before the rest
  gets any, and a wall gets less moss. From afar, where a pixel is wider than the patches, it has what
  is on them on average, so nothing changes as one walks away.
- **How high a stone stands** comes from the `height_texture`, or from heights made of the
  `normal_texture` ("Depth in a surface"), whether or not the surface has a `depth`. A model whose maps
  are inside its file is read by how its normal map bends, which is coarser; with no such map, what is
  bent is the mesh itself: a barrel's rim is rubbed bare, but not the edge of a box with hard edges,
  which is bent nowhere.
- **`patch_size`** is how wide the patches are, in metres of the world: they lie across two walls that
  meet. `moves` keeps them on a thing that moves, and on its skin where bones or a morph bend it: they
  lie where they would if it stood as it was made.
- **For a whole place.** On an entity without a mesh it is for every mesh under it that has none of its
  own, so a street gets its snow from one. A mesh keeps clean with one that is 0 throughout.
- **Where somebody painted it.** A `mask_texture`, laid once over the mesh however its maps repeat, or
  the mesh's own vertex colours with `vertex_mask`: red is dirt and dust, green moss and snow, blue
  water, alpha bare edges. White changes nothing, black takes it away. Until the mask is loaded there
  is no wear.
- **Everything follows it**: with `depth` the wear lies on the stones and in the joints, and a puddle
  mirrors the screen on a floor that is dull when it is dry ("Screen-space reflections").
- **Only on what `pbr.wgsl` lights**: not on a toon or an unlit surface, one with a layer ("Surface
  layers") or a shader of the game's own, a terrain with ground materials, cloth, water, a crowd unit,
  a sprite, a `Planet` or a `TerrainVolume`. One that is set into a terrain has the terrain's wear on its
  ground, and none where it was dug. A `Breakable`'s pieces come clean: they take the intact thing's
  material by its name, and neither its wear nor a `Material` beside its mesh.

The mask is bound in a group of its own (3), so a worn surface reads 14 of the 16 textures a browser
gives it. A surface without wear pays nothing, and what a worn one costs is what it covers. Measured as
depth was ("Depth in a surface"), a floor with one of them takes 2.9 times as long as the plain one, with
all six 3.3 times, and with all six over 5 cm of depth 4 times.

## Transparency

The translucent part of a frame is drawn after the opaque pass, from three queues with three
pipelines: **translucent meshes** (sorted back to front by the distance to each instance's
origin), **sprites** (sorted by `layer` then `y` — a 2D game's order, not a distance) and
**particle emitters** (each sorting its own particles).

```
opaque pass (+ sky)                    ForwardPipeline.renderWithSky(draws[0..opaque_count]) —
                                       every draw, translucent included, when nothing below splits them
decals, onto the opaque depth          DecalPipeline.render ("Decals")
glass, over a copy of the picture      ForwardPipeline.renderSeeThrough ("Surface layers")
translucent meshes, back to front,     ForwardPipeline.renderTranslucent(...) per run of meshes,
  each emitter BEHIND a pane           ParticlePipeline.render(...) per run of emitters
  drawn in its place among them,       (gpu/transparency.zig's plan)
  and each effect behind one           WorldEffects.draw(..., layer) (gpu/effects_behind.zig)
sprites                                SpritePipeline.render
every other emitter                    ParticlePipeline.render
every other effect                     WorldEffects.draw, the last layer
```

**Translucent meshes ride the main pass** — after every opaque draw, as they always did —
unless something must be drawn between the two: a decal (it reads the opaque depth, and must
land under the glass), or an emitter or an effect behind a pane. Then they get passes of their own
(`renderTranslucent`: colour and depth loaded, never cleared), with the same pipelines and bind
groups, so a translucent draw is the same pixels either way (`WorldRenderer.translucent_passes`
counts the extra passes: 0 for glass alone, 1 with a decal). **Equal neighbours merge**:
after the sort, a run of consecutive draws with the same mesh, material bind group and
pipeline variant becomes ONE instanced draw, its instances laid out in the sorted order
(`flushTranslucent`). A GPU blends the instances of one draw in instance order, so the run
is the same bytes as one draw each: forty glass cubes of one material are 2 draw calls with
the ground where they were 41, and a row whose neighbours alternate
between two meshes (41 draws, nothing to merge) draw the same bytes whatever order their
entities were made in (`transparency_render_tests.zig`, which makes the first frame's cubes
unable to share a draw and compares the two). A skinned draw never merges (its joints are its own).
The sort moves 8-byte `DepthKey`s (depth, index), never the pending draws of some 300 bytes: sorting
the draws themselves made a 400-pane frame 0.25 ms SLOWER in Debug than the 400 separate
draws it replaced; with keys it is back under them. `zigame bench --render 1280x720` on 400
panes of one material: **401 draw calls → 2**.

**Sorting across queues.** Drawn queue after queue, an emitter always landed on top of every
pane, however far behind it stood: a white cloud behind a half-opaque red pane read
**255, 255, 255** at its centre. `gpu/transparency.zig`'s `plan` (core tier) now gives each
emitter a **slot** — how many translucent meshes are at least as far from the camera as its
particles' centre — and draws it after those and before the rest, so the pane blends over
the cloud: **255, 128, 128**. What is placed is each PARTICLE DRAW (`particle_depths`,
parallel to `particle_draws`): an emitter's run or a cross-sorted stretch of billboards (the
centre of its particles), a GPU-simulated emitter (its entity's position) and a ribbon or trail
(the mean of its corners). The rules keep every other scene's order exactly:

- draws that share a slot keep the order the particle system gave them, and so do all draws
  when no mesh stands between them — sorting particles among themselves is the particle
  system's own cross-emitter sorting ("Particles"), not this;
- an emitter nearer than every translucent mesh (every emitter, in a scene with none) is drawn
  after the sprites, as it always was; a depth that is not a number counts as nearest;
- a merged run of meshes is split where an emitter or a layer of effects goes inside it (`Plan.breaks`).

A scene with no translucent mesh behind an emitter therefore draws exactly the passes it
drew before (the five hash-pinned scenes did not move). **Cost:** one extra render pass per
point where an emitter is interleaved — none in the common case.

**Effects** (docs/EFFECTS.md → "How it runs") are placed by what is met first, not by distance:
the middle of a lake says nothing of a fire on its shore. `gpu/effects_behind.zig` (core tier)
looks from the camera at where most of an effect is, along a few lines, and asks of each
translucent mesh's box whether the line goes through it on the way there. Everything that plays is
simulated and sorted once; what has the same first pane before it is one layer, drawn just ahead of
that pane, at most six of them. With no pane before an effect there is one, and the picture is drawn
exactly as it was. The clear pieces an effect throws are among the meshes and cut nothing.

**Left:** sprites stay a queue of their own between the meshes and the remaining emitters
(a billboard sprite in a 3D scene is not sorted among translucent meshes by distance); an
emitter is placed by its centre, so a single emitter that straddles a pane is drawn wholly
before or after it; and translucent meshes still sort by their origin, not per triangle.

## Animation

glTF skinned animation: a named clip drives a joint hierarchy, the GPU blends up to four
joints per vertex, and the result is placed exactly where an unskinned mesh would be.

**The parser (`assets/gltf.zig`).** Extends the existing loader, additively — every prior
public type/field still means what it meant:

- **`Model.nodes`** — the file's node hierarchy in file order, parent resolved, each node
  keeping both its composed local `matrix` (what `flattenNodes` already used) and its
  decomposed TRS (`translation`/`rotation`/`scale`, needed to override just one component
  when an animation channel drives it).
- **`Model.skins`** — `Skin.joints` (node indices, in the order `SkinVertex.joints` indexes
  them) and `Skin.inverse_bind` (one `Mat` per joint; identity-filled when the file omits
  `inverseBindMatrices` — the loader gained `MAT4` accessor support for this).
- **`Model.animations`** — `Animation.channels` + `Animation.samplers`, LINEAR/STEP/
  CUBICSPLINE, keyframe times/values flattened to plain `f32` slices; `Animation.duration`
  is the largest keyframe time over every sampler.
- **`Primitive.morph`** — every morph target of the file (`assets/morph_targets.zig`,
  `MorphTarget`: which vertices it moves, how far, and how their normals turn when the file
  says so; a target that moves every vertex names none), in the file's order, one without
  positions too (1.0 left it out, and drove each one after it by its neighbour's name and
  weight), by the numbering of `mesh.vertices` including the flat-normal unweld
  (whose normals are recomputed per face and follow no delta), plus `mesh.weights` as
  `default_weights`. The names of all parts together are `Model.shapes`, each once. The bounds
  are for hostile files: 4,096 targets a part, 2^29 points read and 2^26 kept for a file; past
  one of them the file does not load, and the error says which. A morphed primitive is never
  merged by the import sidecar's `merge`. A
  `weights` channel's sampler is SCALAR with one float per target per key, as glTF writes it
  — `Sampler.components` is then the target count. ⚠ Before morph targets landed, that
  sampler failed the keyframe-count rule ("4 output elements for 2 LINEAR keyframes (2
  expected)"), so **no file with animated morph weights loaded at all**
  (`animation/morph_tests.zig` → "morph.glb parses").
- **`Primitive.skin`/`skin_vertices`** — `SkinVertex` (`joints: [4]u16` skin-local indices,
  `weights: [4]f32` renormalised to sum 1) parsed from `JOINTS_0`/`WEIGHTS_0`, one per mesh
  vertex including the flat-normal unweld. **A skinned primitive's `transform` is identity**
  — glTF requires a skinned mesh node's own transform (and every ancestor's) to be ignored,
  because the joint matrices already carry each joint's full global transform, computed by
  walking its *real* ancestor chain to the true scene root (not the skin's `skeleton` hint).

**Hostile files are rejected at parse time, never at evaluation.** Every index, count and
offset in a glTF document is a number the file chooses, and the animator indexes with them
directly (`world[skin.joints[j]]`, `values[key * components]`, CUBICSPLINE's
`key * components * 3`). So `gltf.zig` validates *all* of them while parsing and returns
`error.InvalidDocument` with a `Diag` message naming the offender: a joint or channel target
past `Model.nodes`, an index that is negative or over `u32` (`@intCast(@max(0, x))` on
`4294967296` is a safety-checked panic, not a clamp), a sampler whose output count is not
`times.len` (or exactly `3 × times.len` for CUBICSPLINE), a `rotation` channel on a
non-VEC4 sampler, and an accessor whose `byteOffset + (count - 1) * byteStride +
element_size` overflows a `usize` or runs past its `bufferView` (checked arithmetic —
`count` can be 2^60). `arrayIndex`/`sizeValue`/`accessorSpan` are the three helpers every
such number goes through; `gltf_skin_tests.zig`'s "hostile: …" tests are one per rule.

**The animator (`animation/animator.zig`, pure Zig, no GPU).** Three composable steps:
`evaluateLocals` (sample a clip at time `t` into one local matrix per node — LINEAR
lerp/slerp, STEP, CUBICSPLINE Hermite) → `worldMatrices` (walk the hierarchy, recursively —
node order is not guaranteed parent-before-child) → `jointMatrices`
(`joint[j] = mul(inverse_bind[j], world[skin.joints[j]])`, no skeleton-root correction
needed — see the doc comment for the spec derivation). `evaluateSkin` runs all three;
`skinPosition` is the CPU-side proof the GPU shader's formula mirrors (used only by tests).

**The component (`components/animator.zig`).** `Animator { clip, speed, playing, loop,
time, fade, root_motion }` — data only, sits next to a `MeshRenderer` pointing at a skinned
glTF asset. `time` is serialized (a saved game resumes mid-clip). **`animation/system.zig`'s
`tick`** (`tickWith(world, hooks, dt)` from the session) advances every *playing* `Animator`
next to a `MeshRenderer` that names an asset file (never a primitive — `cube`/`sphere`/… are
never skinned, so those entities are skipped without any glTF work): `time += speed * dt`,
exactly as before, plus the cross-fade's bookkeeping; with the session's model library
(`hooks.library`, "The simulation's models" below) it also advances a `BlendTree`'s cycle,
moves the entity by root motion and casts foot IK's rays. `time` itself is never wrapped in
the tick (a digest of an old replay stays what it was): **the duration-aware loop/clamp is
`motion.clipTime`**, applied when a recipe is built — by the renderer every frame, and by
the tick where it needs a pose: `loop` wraps `time` into `[0, duration)` with `@mod`;
otherwise it clamps to `[0, duration]`. With no `Animator`, or a `clip` naming no animation
in the file, a skinned primitive still draws — through the *unskinned* pipeline, at rest pose
(the loader has carried the vertices to where the skin rests, docs/ASSETS.md → "A skinned
model at rest"), so dropping a skinned model with no `Animator` shows it as it stands.

**Session tick placement (`ops/tick_ops.zig`):** `animation.tickWith` runs in `tickSystems` right
after scripts (step 5, `on_update`) and before `Spinner`, after physics — so root motion's
character move lands on the next physics step and foot IK casts against this step's bodies —
and "before the renderer reads" is automatic: the renderer runs outside `tick` entirely,
once per frame, always after this step has finished.

**The GPU path (`gpu/forward_pipeline.zig`, `gpu/world_skinning.zig`).** A skinned draw gets
a *second* vertex buffer (slot 2: `SkinVertex`'s `joints`/`weights`, `Uint16x4` + `Float32x4`
at locations 13/14 — WebGPU decodes `uint16x4` to `vec4<u32>` regardless of the 16-bit
storage width) and reads its joint matrices from **one buffer shared by every skinned draw
this frame**, bound with a **per-draw dynamic offset** — `constants.JOINT_DRAW_STRIDE_BYTES`
(16 KiB = 256 joints, enough for a character whose hair has bones: CharLab's carry 156) is a
multiple of the 256-byte `minStorageBufferOffsetAlignment` every
real wgpu backend reports, so the offset scheme needs no device-limit query at runtime.
`WorldRenderer.collectInstances` evaluates the pose (`animation.evaluateSkin`, into the
frame arena) and only **stages** it (`WorldRenderer.joint_uploads`, pointing into the arena);
`render` then sizes the shared buffer **once**, with the frame's final count
(`ForwardPipeline.ensureJointCapacity`, 2× growth like the light buffer — at most one call
per frame, pinned by the `joint_capacity_requests` counter), and flushes every pose
(`uploadJoints`) before `pipeline.render()` ever builds the pass — by the time the encoder
sets bind group 2, the buffer and bind group it references are already current. It used to
grow *inside* the collect loop, per draw: growing releases the old buffer, so every pose
written before the grow was thrown away and those draws read a fresh, zero-filled buffer —
with an initial capacity of 8, the 9th animated character collapsed the first 8 to a point,
silently (`gpu/skinned_render_tests.zig` draws 12 foxes in a row and requires every one to
render).

**The joint cap.** A draw's slice holds `constants.MAX_JOINTS_PER_DRAW` (256) joints. A skin
with more is drawn through the unskinned pipeline at its rest pose rather than read past its
slice, and says so twice: `zigame check` names the asset, the skin and its joint count as an
error for every skin a drawn primitive uses (`project/skin_check.zig`: `mesh
"assets/dealer.glb": skin 0 ("Armature") has 315 joints, more than the 256 one draw can pose;
it draws unskinned, at its rest pose`), and the renderer logs the same once per model and skin
the first time it falls back (`WorldRenderer.skins_over_cap`), not every frame. CharLab found
its 156-joint rig at rest only because the arms never moved; its Tripo dealer carries 315.
Raising the cap is its own decision: every skinned draw this frame reserves a full slice.
The skinned vertex shader (`shaders/standard_skin_vs.wgsl` + `vertex_io_skin.wgsl`) blends
the joints at the vertex's rest pose (`Σ weight[i] * joint[joints[i]]`), applies that to
position and — using the blend's rotational 3×3, the standard "same matrix as the position,
accept non-uniform-scale artefacts" shortcut every real-time skinning implementation takes —
to normal, *then* the instance's own model/normal matrix, exactly mirroring the unskinned
shader's `model * vec4(position, 1.0)` with one extra step inserted before it. `pbr.wgsl` is
reused completely unchanged: `vertex_io_skin.wgsl`'s `VertexOut` is byte-for-byte identical
to `vertex_io.wgsl`'s, so the fragment shader cannot tell the difference. The shadow depth
pass has its own skinned variant (`shaders/shadow_pass_skin.wgsl`) for the same reason, so a
shadow follows the animated pose, not the file's rest pose.

**Recipes and the pose cache** (`animation/motion.zig`, `animation/pose.zig`). What a
skeleton is doing this frame is a **recipe**: up to 16 weighted clip samples (`Layer`: clip
index, time already wrapped or clamped by `motion.clipTime`, weight), an `extern struct`
whose unused layers are zeroed, so two entities in the same state make byte-equal recipes.
`motion.recipeFor(model, animator)` builds it from the components; `motion.evaluateSkin`
samples each layer into a **pose** (every node's translation, rotation and scale, before
any of it becomes a matrix), blends the poses in TRS — translations and scales lerp,
rotations slerp along the short arc — and composes the joint matrices. One layer is
exactly the `evaluateLocals` of before: `animation/pose_tests.zig` keeps the old function
as a reference and compares every Fox clip at nine times byte for byte.

The renderer evaluates a recipe **once per entity** (not once per primitive) and keeps
every pose it evaluated this frame in `WorldRenderer.pose_cache`, keyed by model, skin
and recipe (a 64-bit digest, confirmed by byte comparison, so a digest collision
evaluates rather than borrowing a wrong pose). A second primitive of the same skin, or
another entity in the same state — a crowd playing Idle in step — gets the slot the first
one uploaded: nothing is evaluated or uploaded twice. `pose_evaluations` counts the misses:
`gpu/pose_cache_render_tests.zig` measures one for a walker whose two primitives share a
skin (two before), one for eight walkers at the same time (sixteen before) and eight for
eight walkers at eight times — with every torso on screen either way.

**Cross-fades** (`Animator.fade`). Changing `clip` while playing, with `fade > 0`, no
longer cuts: the clip that was playing keeps its own time and fades out while the new one
fades in, linearly over `fade` seconds. `animation.tick` notices the change by comparing
`clip` with the clip it saw at the end of the last tick (`seen_clip`, `seen_time` —
runtime fields of the component, never serialised, so Stop and a scene load reset them) and
keeps the fade in `from_clip`, `from_time` and `fade_elapsed`; `recipeFor` turns that into
two layers, the old clip weighted `1 - fadeWeight()` and the new `fadeWeight()`. A change
in the middle of a fade fades out of the clip that was fading in (the one most on screen)
and drops the older one; a fade from a clip the file does not have is the new clip alone.
`fade` is 0 by default: a cut, exactly as before. Measured on the walker
(`animation/crossfade_tests.zig`): 0.25 s into a 0.5 s Idle→Walk fade the hips are at z 0.25
(Walk alone: 0.5) and the leg at 11.25° (Walk: 22.5°), and 0.3 s later the recipe is Walk
alone. From Lua: `self:set("Animator", { clip = "Run", time = 0, fade = 0.25 })`.

**Blend trees** (`BlendTree`, `animation/blend.zig`). A `BlendTree` next to the `Animator`
is a list of up to eight **motions** — a clip and where it sits on a line (`mode: one_d`,
each motion's `x`) or a plane (`two_d`, `x` and `y`) — and one or two parameters, `x` and
`y`, that Lua or the drawer set (`self:set("BlendTree", { x = speed })`). The tree plays
when `Animator.clip` names it (`name`, `"Blend"` by default), so the `Animator` switches
between the tree and a plain clip — a jump — with its usual `fade`, and keeps `speed`,
`playing` and `loop`. Weights (`blend.weights`): on a line, the two motions either side of
`x` share it by distance and past either end the end motion has it all; on a plane,
**gradient-band interpolation** — a motion's weight is the smallest `1 - t` over every
other motion, `t` being how far toward that motion the point has come, clamped at 0 and
normalised — so a motion is exactly one-hot on its own point and the centre of a square of
four is a quarter each. Every weighted motion is a layer of the recipe, and the pose blends
them in TRS like a cross-fade does. With `sync` on (the default) the motions run on **one
shared cycle**, `phase` (0..1): each clip is sampled at `phase` × its own length, so a walk
and a run of different lengths stay foot for foot, and the tick advances `phase` by `dt` of
a cycle as long as the blend of the motions' lengths (each over its own `speed`,
`blend.cycleSeconds`) — `phase` is serialised like `Animator.time`, so a saved game resumes
mid-stride. With `sync` off each clip plays on its own time (`Animator.time` × the motion's
`speed`, looping). Measured on the walker (`animation/blend_tree_tests.zig`,
`animation/blend_tests.zig`): Idle 0 / Walk 1 / Run 2 at `x` 1.25 and `phase` 0.25 is Walk
0.75 (at 0.25 s) and Run 0.25 (at 0.125 s), the hips at z 0.5 and the leg at 28.125° (a
quarter of the way from Walk's 22.5° to Run's 45°); Walk 1 s and Run 0.5 s half each make a
0.75 s cycle, so 0.375 s of play is `phase` 0.5 — through a real session too, where a
script writing `x = 0` every frame leaves Idle alone and a 1 s cycle
(`ops/anim_particle_ops_tests.zig`).

**Layers** (`AnimationLayers`, `animation/layers.zig`). More clips or trees over the one the
`Animator` plays, on the same entity: legs climb while the arms swing a sword, a breath on top
of any of it. The `Animator` is the base; each row of `layers` (up to 8) is laid over what is
under it, the first row first.

| field | |
| --- | --- |
| `clip` | a clip of the model or a `BlendTree`'s `name`; empty plays nothing |
| `weight` | 0 is no layer at all (the same bytes as without one), 1 all of it |
| `bones` | `Spine, -Head`: each name with everything under it, `-` leaves one out with everything under it; the nearest name above a bone decides; empty is every bone, only `-` names is every bone but those |
| `mode` | `override` takes the place of the pose below on those bones; `additive` adds how far the clip has moved from its first frame, or from the first frame of `reference` |
| `speed`, `loop`, `time`, `playing` | its own clock (`Animator.playing` stops the base alone) |
| `fade` | seconds to cross-fade when `clip` changes, from and to nothing too: an emptied `clip` hands its bones back gradually |
| `once` | `clip` plays through a single time, whatever `loop` says, and the layer fades back to what it played before: a hit over a run. While it runs, `back_to` and `back_time` hold that clip and where it was |
| `root_motion` | this clip's travel moves the entity too, by the layer's weight; off, only the base's does |

*What a clip does not drive stays.* A layer's clip is sampled over the pose below it, not over
the rest pose, so a bone (or only its place, or its turn) with no channel in the clip keeps what
is under it. *Additive* turns in the bone's own space: the turn from the reference frame to now
is composed before the pose's own turn, so the same recoil fits a standing and a bent spine;
translations add, scales multiply. A name the model lacks stands for no bone, never for all of
them, and `zigame check` names it with the nearest real one (`project/layer_check.zig`), as it
does an unknown clip or reference; a script's `set_layer` raises the same.

*Two trees at once.* An entity holds one `BlendTree`. A layer looks for the tree it names on its
entity and then on the children **that have no `Animator`** (a rider's tree is the rider's): put
the second tree on an empty child. Each tree's cycle advances once a tick, however many layers
play it.

*State.* A layer's clock, its running fade (`from_clip`, `from_time`, `from_speed`, `from_loop`,
`fade_left`) and the way back from a clip played `once` are fields, advanced in
`animation.tickWith`: a saved game, a rollback and a network snapshot resume in the middle of
either. Another `clip` written over one played once is a change for good; the same one asked for
again (`set_layer(self, "Arms", { clip = "Slash", once = true })`, a cue's `animation`) starts
over and still goes back to what came before. They are left out of a scene file while
they are at their defaults. What the tick remembers to notice a new clip (`seen_clip`…) is
runtime state, as `Animator`'s is. A new clip starts from 0 unless the same write sets `time`.
A layer's one-shot fires `animation_finished` with `layer`, its name. `Animator.step_fps` steps
the layers too.

*Everything that reads a pose reads this one*, through `layers.planOf`: the drawn skin, morph
weights, `BoneAttachment`, foot IK's clip pose, `boneWorldTransform`, a garment's skeleton and a
body's cloth collider. The plan (the base recipe and each showing layer's recipe, weight, bones
and mode) is plain bytes and part of the pose cache's key: a crowd whose layers agree shares one
pose. An entity with no `AnimationLayers` builds the recipe it always did and pays one failed
component lookup.

**State machines** (`AnimationStates`, `animation/states.zig`). Which clip follows which, and on
what: idle to walk when the speed passes 0.1, any state to a jump on a trigger, a one-shot back
to rest when it ends. The machine is a file, `assets/animations/<name>.states.json`, that every
character of the kind names in `AnimationStates.machine`; the character keeps only its
parameters and where each layer is. A file rather than a component for the same reason a
material is one: a crowd of one hundred shares one copy, and the definition (up to 32 states and
64 transitions) is kept out of every character's snapshot and digest. `animation.Library` reads
it on first use and reads it again when it changes on disk (`states_file.zig`).

```json
{
  "parameters": [
    { "name": "speed" },
    { "name": "grounded", "kind": "bool", "value": 1 },
    { "name": "jump", "kind": "trigger" },
    { "name": "attack", "kind": "trigger" }
  ],
  "states": [
    { "name": "Idle", "clip": "Idle" },
    { "name": "Walk", "clip": "Walk" },
    { "name": "Run", "clip": "Walk", "speed": 2 },
    { "name": "Jump", "clip": "Jump", "loop": false },
    { "name": "Rest", "layer": "Arms", "clip": "" },
    { "name": "Attack", "layer": "Arms", "clip": "Slash", "loop": false }
  ],
  "transitions": [
    { "from": "Idle", "to": "Walk", "when": "speed > 0.1", "fade": 0.2 },
    { "from": "Walk", "to": "Idle", "when": "speed <= 0.1", "fade": 0.2 },
    { "from": "Walk", "to": "Run", "when": "speed > 3" },
    { "from": "Run", "to": "Walk", "when": "speed <= 3" },
    { "from": "*", "to": "Jump", "when": "jump, grounded", "fade": 0.1 },
    { "from": "Jump", "to": "Idle", "when": "finished" },
    { "from": "Rest", "to": "Attack", "when": "attack", "fade": 0.05 },
    { "from": "Attack", "to": "Rest", "when": "finished" }
  ],
  "events": [{ "state": "Attack", "time": 0.25, "name": "hit" }]
}
```

| key | |
| --- | --- |
| `parameters` | `name`, `kind` (`float`, the default, `int`, `bool`, `trigger`) and a default `value` |
| `states` | `name`; `layer` ("" is the `Animator`, else an `AnimationLayers` row's `name`); `clip`, a clip or a `BlendTree`'s name, empty plays nothing; `speed` (1); `loop` (true) |
| `transitions` | `from` a state of the layer, or `*` for any of them; `to`; `when`; `fade` in seconds (0.15) |
| `events` | `name`, told at `time` seconds into `state`, every time round for a state that loops |

A layer's machine is the states that name it, and it starts in the first of them. *`when`* is
conditions joined by `,` or `&&` (at most 8), and a transition is taken when all of them hold:
a parameter alone (`grounded`, a trigger that was fired), `!grounded` or `not grounded`, or a
parameter compared with a number, `true` or `false` (`<`, `<=`, `>`, `>=`, `==`, `!=`). Three
names are the state's own and no parameter may take them: `time` (seconds in the state),
`progress` (how much of its clip has played, 1 once through; a one-shot stops at 1) and
`finished` (a one-shot's clip has played to its end). An empty `when` always holds.

*A step*, once a tick, first thing in `animation.tickWith` (so the clip it chooses plays from
that tick): for each layer, the transitions from `*` are tried first, then the current state's,
each in the file's order, and the first that holds is taken (one a step; `*` never re-enters
the state it is in). Taking one writes the state's `clip`, `speed`, `loop` and the transition's
`fade` to the `Animator` or the layer, whose own cross-fade does the blending; a state whose
clip is the one already playing keeps the clip's clock. The machine never writes a layer's
`weight`. A trigger stays set until a transition reads it, then it is spent; a state's events
whose time falls in the step reach scripts as `animation_event` (`ev.entity`, `ev.name`,
`ev.state`, `ev.layer` for a layer's) and the event bus by that name (a `script_event` row of
the trace). A name has room for 95 plain letters, for an effect and the bone it moves with
(`effect:slash@mixamorig:RightHand`; docs/EFFECTS.md → "Playing one"), and a reaction row goes by its
first 31. An event with a longer name is left out, which the log and `zigame check` say; the rest of the
machine plays. A transition taken during a fade fades from the state it was
entering.

*State.* Each layer's row (`layer`, `state`, `time`, and a running transition's `from`,
`from_time`, `fade`, `fade_time`) and the parameters are fields, left out of a scene file at
their defaults, so a save, a rollback, a replay and a network snapshot resume in the middle of a
transition; the `Animator`'s own fade, which 1.0.0's format keeps out of a file, is given back
from the row on the first step after a load. Two characters with the same parameters have the
same digest. The last 8 transitions and the step count are runtime state, for the report.

*Doors.* A script sets and reads it: `zigame.animation.set_param(self, "speed", 2)`, `fire(self,
"jump")`, `param(self, "grounded")`, `state(self [, "Arms"])` (the state and seconds in it); a
name the machine does not have is an error that names the nearest one. `zigame check` names an
unknown clip, state, parameter or layer, a transition across layers, a `when` that does not
read, and a machine file that is missing or broken (`project/states_check.zig`). The
`animation_states` tool, `zigame animation <dir> states <entity> [--frames N]` and
`/animation_states` report a character's machine: each layer's state, clip, time and fade, the
parameters and the transitions of the last frames with the `when` that took each. The
inspector's AnimationStates card shows the same in one read-only line, "Walk 1.2 s · Arms:
Attack → Rest 40%", and its **Graph** button (or `/graph`) draws the machine as boxes and
arrows, lit as it plays ([the state graph](EDITOR.md#the-state-graph)). The `animation_graph`
tool and `zigame animation <dir> graph <entity|file>` render that picture to a PNG.

**The simulation's models** (`animation/library.zig`). A blend tree's cycle (and root
motion's travel, below) needs a clip's numbers during the TICK, and the renderer's
`AssetCache` is GPU-side, so the session keeps its own `animation.Library`: models by path,
loaded on first use through the same `gltf.loadFile` and the same import sidecar the
renderer applies (the precedent is physics' collision meshes, `physics/mesh_shapes.zig`),
kept across Stop, forgotten on a changed asset (`Session.onAssetChanged`), and a bad file
warned about once. `animation.tickWith(world, .{ .library = … }, dt)` is the session's
call; `animation.tick` (no library) still advances time and fades but leaves a tree's
`phase` where it is. The tick evaluates in the library's scratch arena, reset keeping its
memory, so a steady frame allocates nothing.

**Root motion** (`Animator.root_motion`, `animation/root_motion.zig`). With it on, the
clip's own travel moves the **entity** and the mesh stays on it. The root is the skin's
topmost joint (`rootJoint`: the first joint whose parent is not a joint — a character's
hips), and only its **horizontal** travel counts, measured in the model's space (through
the root's parent nodes, Y up): a walk's bob and a jump's arc stay in the pose, the
entity's height is the character controller's. Two halves that use the same numbers:

- **the tick** (`root_motion.tickTravel`) sums how far every layer of the recipe carried the
  root between its time before the tick and after — a looping clip's wraps counted as whole
  cycles, a one-shot clamped, a cross-fade's two clips by their weights, a synced tree's
  motions along the shared cycle by their blend weights — turns it into the world through
  the import sidecar's matrix and the entity's world matrix (so it turns and scales with
  the entity), and moves the entity: a `CharacterBody` is **walked** through the controller
  at that velocity every tick (zero included — the controller's velocity is sticky), moving
  on the next physics step; anything else has its `Transform` moved, through its parent's
  frame when it has one;
- **the pose** (`root_motion.strip`, per layer before the blend) takes the same travel back
  out of the root's translation — its horizontal position stays where the clip starts —
  so the mesh neither walks off its entity nor snaps back at the end of each cycle.

The recipe carries the root (`Recipe.root`), so a stripped and an unstripped pose never
share a pose-cache slot. Measured on the walker (`animation/root_motion_tests.zig`): Walk
moves the entity 1 m in 0.5 s and 2.5 m in 1.25 s (across the loop, no snap); turned 90°
about +Y and scaled 2 it goes 2 m along +X instead; a walker parented to a turned carrier
travels along its own world facing and is written back in the carrier's frame; a synced
Walk/Run tree at `x` 1.5 covers 1 m in half its 0.75 s cycle; the stripped pose has the
hips at (0, 1, 0) mid-Walk while the leg still swings. Through a real session
(`ops/anim_particle_ops_tests.zig`): 2 m in a second of play and back to 0 on Stop; with a
`CharacterBody` on a Jolt floor, 1.8–2.05 m in a second (a frame of latency), and a wall
across the path stops it with the capsule against the wall (the controller hook itself is
pinned by a stand-in controller in the unit test — a teleport also stops at the wall here,
because Jolt pushes a placed character back out of it).

**Foot IK** (`FootIk`, `animation/foot_ik.zig`). Name up to two foot joints; each tick
while playing, the clip's pose is evaluated (in the model library's scratch), a ray is cast
straight down through each animated foot — from `ray_up` above it to `ray_down` below —
against the physics world **but never a character** (`PhysicsWorld.raycastWorld`, the
ground probe's filter: the ray starts inside the character's own capsule), and where it
hits, the foot's target is the height the clip gives the foot above the entity's floor,
above the ground found instead: a foot on a step stands on the step. The targets are kept
in the model's space in a hidden side table beside the entity (`foot_ik.Targets`, never
serialised; Stop and a scene load drop it), so they follow the entity. The **renderer**
bends each leg toward its target by two-bone IK after the clip's pose is sampled
(`motion.evaluateSkinWithIk`): the foot's parent is the knee, the knee's the hip; the law of
cosines gives the hip and knee angles for the target's distance, then one swing aims the
leg at it; the knee keeps the plane the clip already bends it in, or — for a leg the clip
holds straight — bends toward the model's front (+Z); an unreachable target stretches the
leg straight at it; `weight` slerps between the clip and the IK. The targets are part of
the pose-cache key, so the primitives of one planted character share a pose and two
characters on different ground never do. No hook (no physics), no clip or no hit: the foot
is the clip's. Measured (`animation/foot_ik_tests.zig`, `foot_ik_tick_tests.zig`,
`gpu/foot_ik_render_tests.zig`, `ops/anim_particle_ops_tests.zig`): a straight 0.5 + 0.5 m
leg puts its foot on a target 0.3 m up and 0.1 m forward to 1e-4 with both bones their
length and the knee forward; an out-of-reach target leaves the foot at full reach toward it
(within a centimetre — the solver keeps a hair of bend); the walker's left foot lands on a
target 0.3 m up to 1e-3; a step under the foot makes the tick cast from 0.5 m above it, a
metre long, and keep the target at the step's height; through Jolt, a 0.25 m step under the
left foot puts its target at 0.25, and a ray from inside a character's capsule finds the
floor where a plain ray finds the capsule; on a device, the boot is drawn 0.35 m up and
gone from the floor.

**Limb IK** (`LimbIk`, `animation/limb_ik.zig`, `limb_ik_tick.zig`, `look_at.zig`). Up
to eight limbs, each a row: an end bone (a hand, a foot, the head) and the `bends` bones
above it (2 for an arm or a leg). A limb is `free` (the clip's), `reach` (a point in the
world, with the surface's normal when one is given) or `find` (a ray along `cast` through
`target`, or from the limb's first joint through it, against the physics world but never
a character: the surface it hits, whatever its angle). Each tick while playing, after
the state machines have chosen the clips and the layers have advanced, and before the skin
is drawn: the clip's pose with its layers is evaluated;
each limb's chain bends toward its goal — two bends exactly (the law of cosines in the
clip's own bend plane, swivelled toward `pole` when one is given), any other count by
cyclic coordinate descent within `bend` of the clip — and a goal out of reach leaves the
chain straight toward it: **no bone is ever stretched**. The end bone turns, by at most
`turn` (180°: always flat, unless set lower), so the way its palm or sole faced at rest
(`sole`) faces into the surface, and the contact point (`pad`, from the end bone) is
what lands on the goal. **Fingers** (`fingers`, up to five roots) close joint by joint,
each by at most `curl` degrees: a ray along each bone, a finger's thickness past its end,
and a search over seven halvings for the angle where it touches; with nothing to touch
each joint closes by `grip` degrees. **Planted** (`plant`, on by default): a limb that
arrives within a centimetre holds that world point whatever the body does, until the
point it wants is `step` away or out of reach; then it **steps** there over `step_time`,
lifted `step_height` off the surface in an arc, and plants again; a free limb farther
than 2 cm from its next point steps there too rather than jump. A `find` limb whose ray
meets nothing any more, with nothing left under its hold either (the rock was dug away, or
moved off), lets go, and the clip takes it back over `fade`; one told a point (`reach`,
Lua's `plant`) holds it whatever is there. **The body follows** what the limbs cannot
reach: `body` (the hips when empty) moves toward the average of how far each goal lies past
its chain's length, within `body_reach`, at `body_speed`. **Clearance**
(`animation/limb_ik_clear.zig`, whenever the hooks give a ray): a limb never passes through
what it reaches. Before a limb takes a point, its chain is bent there (the limb alone, the
body where it is) and each bone is cast against the world, joint to joint: its centre line
and, with a `radius` (the limb's thickness, 0 by default), eight lines that far around it,
each reached from the centre first. The end bone runs from its joint to its contact and to
its top over the contact (a foot's instep), as wide as `radius`, and rests on its contact's
surface; the bones above it rest on nothing (a forearm lying on the ledge its hand holds is
in it). A line that ends no more than 5 mm past a surface only touches it. When a bone is in
the way the limb turns its middle joint about the line from its first joint to its contact,
the least that clears (an elbow up beside a wall); turns its end bone about the surface's
normal to point away from its first joint (`twist`: fingers over a lip, toes onto a hold);
perches it, less than flat to the surface, as little as clears (`perch`: a foot up on its
toes on a hold under the wall); and when nothing clears at the point it wants, takes its
**stand-in** (`stand_in`): the nearest point of the same surface toward its first joint
where its bones clear (the lip of a ledge whose top it cannot reach without its forearm
through the edge), stepping onto the point it wants once that clears by a centimetre more.
Where nothing clears at all, it takes the twist and perch that go least deep. A step's
point is pushed out of what its bones would pass through on the way; a first reach whose
fade from the clip's pose would sweep through the rock steps there from 90% of the way
instead. A planted contact never slides for any of it: a limb whose held point no longer
clears steps to its stand-in. **Look-at**
(`look_bones`, `Neck 30, Head 50, LeftEye 25, RightEye 25`): each bone, from the top down,
turns its face (the model's front carried through its turn since rest) toward `look_target`
or `look_entity` by its share of what is left — its limit over the largest chain of
limits from it down — never past its limit, so a glance is mostly eyes and a large turn
mostly neck; `look_weight` fades it. **State is data**: the plant, the step, the goal,
the body's offset and the fade are fields of `LimbIk` (written only when not at their
default), so saves, rollback, replays and the network agree and the same input gives the
same digest; this frame's goals, in the model's space, are a hidden side table beside
the entity (`limb_ik.Solve`, never serialised, dropped on Stop) that every reader of the
pose applies after the layers — the drawn skin, `BoneAttachment`, `boneWorldTransform`,
cloth — so a sword in a hand on a hold is where the hand is, and the solve is part of
the pose cache's key. What the tick measured stays on each limb for the doors: `reach`
(the goal's distance over the chain's length), `gap`, `drift` (how far a planted contact
slid that tick), `palm` (degrees between the palm or sole and the surface), `surface` (the
contact's distance from the surface under it), `touching` (fingers that touch). **Doors**:
Lua `zigame.animation.reach`, `find`, `plant`, `release`, `set_limb`, `look_at` and `limb`
(docs/SCRIPTING.md); `zigame check` names a limb's missing bone, finger or look bone,
with the nearest name (`project/limb_check.zig`); the `limb_stats` tool and `zigame limbs
<dir> [--seconds N]` report each limb's target, reach, drift and palm angle. **The gate**
(`animation/climb_tests.zig` against the cliff's own triangles, `ops/climb_gate_tests.zig`
through a Session and a Jolt mesh collider, `gpu/climb_render_tests.zig` on a device): a
climber of our own (49 joints, five fingers a hand) climbs a mesh cliff of nine uneven holds,
each pitched and rolled its own way, under a 12 cm overhang, gets its hands onto the ledge's
lip, over its top once its shoulders are over the edge, its feet after them, and stands on
top: 33 moves in 847 frames (14 s), each limb planted within the 2 s the route gives it. Over
2,334 planted samples none had no surface under it, the farthest contact was 0.14 mm off its
surface, the largest drift 0.145 mm a frame, the palms and soles that lie flat within 0.02°
of holds pitched and rolled up to 30° (350 samples perched, up to 28° off flat), and all five
fingers of a hand touched; the body moved at most 6 cm to follow. No arm or leg goes through
the rock (`climb_route.Clearance`): each bone's box, as the skin draws it, is sampled every
centimetre against the cliff's triangles and holds every frame, and the deepest went 16 mm in
(the limit is 17.5 mm, a quarter of the forearm's 7 cm: the skin's slack); a hand held the
ledge's top with its shoulder below the edge for 93 frames, never more than 8.1 cm from the
lip, and went farther onto it only with its shoulder 47 cm or more over the edge. Through
Jolt the numbers are the same, and a second run gives the same solve and the same state
digest; on a device, each planted hand, seen from its own side, is drawn on its hold or the
ledge at five moments of the climb, and the mantle from the side, along the wall, at eight.
**On voxel rock** (`ops/climb_voxel_gate_tests.zig`, `gpu/climb_voxel_render_tests.zig`): the
same route on a `TerrainVolume` of 6.6 cm cells whose edit log piles up a wall of boulders, a
knob for each hold and a ledge that is nowhere level, while a camera swings around the climber
at 2.5 to 6 m and the rock around it changes its level of detail 309 times. In 854 frames no
limb came late; over 2,322 planted samples none had no surface under it, the farthest contact
was 0.14 mm off, the largest drift 0.145 mm a frame, palms and soles lay flat within 0.02°, and
no arm or leg was more than 16.1 mm in the triangles that were solid on that tick (the same
17.5 mm limit); the second run gave the same solve and digest, and on a device every contact is
within 4 mm of the rock that is drawn. Three things make a voxel wall climbable: `seamless` on
the volume, holds larger than a cell (the mesher rounds what is smaller, and the corner between
a knob and the face behind it by half a cell), and a `step_height` above the rock's unevenness
(16 cm here: a foot goes over the ledge's edge heel last).
Measured too (`limb_ik_tests.zig`, `look_at_tests.zig`, `limb_ik_tick_tests.zig`,
`limb_ik_clear_tests.zig`, `ops/limb_ik_ops_tests.zig`): an arm puts its palm's centre on
a wall point to a millimetre, flat to within half a degree, both bones their length to
0.1 mm; a three-bone spine brings the head to a point; a point behind turns the head 45°
and no more, and neck, head and eyes share a glance with the eyes ending on it; a planted hand
holds its point to 0.1 mm while the body slides a centimetre a tick, and steps once pulled
30 cm; a hand finds a 40° overhang and lies flat on it; a hand whose rock moved a metre off
lets go on that tick; a hand told onto a ledge's top from below holds its lip, its arm in
front of the wall, and steps onto the top once the body is over the edge, and back to the
lip when the body drops again, never sliding; a step from the wall onto the top is pushed
out of the rock on its way; through a Session, a script's hand lies on a Jolt box within
2 mm and holds while the body drops 5 mm a tick.

**Long chains** (`animation/limb_chain.zig`). A tail, a tentacle, a rope of bones, a long spine:
`bends` goes to 24, and past six bones, or with `limits` on, a chain of more than two bends another
way. Every joint takes a share of the way (damped least squares over ball joints), so the bend is
spread along it instead of folding at its tip, and it moves on from where the clip has it: a
straight one folds to the side it curves to already, whatever side its goal goes past. Its end
goes with the bone above it, unless it turns to a surface. With **`limits`** each bone also keeps
within its joint in the model's body (docs/PHYSICS.md → "A body from a skeleton": the fitted one,
or the file that corrects it), its range widened to hold what the clip itself does. A body has
fewer joints than a tail has bones: the bones between two of them share that joint's range evenly,
so none of them kinks. A joint that may not turn that far turns as far as it may and the others
make up for it; what would need a sharper bend is not quite reached. A limb of two bends has
nothing to choose and leaves `limits` alone. What a tail points at may go faster than 2 cm a tick:
a limb steps after that as a foot does, so give one that follows it `step_time` 0. Measured
(`limb_chain_tests.zig`, `limb_chain_model_tests.zig`): chains of 7, 12 and 24 bones come within
0.3 mm of six goals, no joint turning more than 1.6 times the mean one but at the tightest; with
joints of ±20, ±10 and ±5 degrees within 1 mm, and no joint past its range; as a goal goes round in
steps of up to 21 mm no joint goes more than 21 mm. A creature's tail of twelve bones, 1.5 m long,
its body's joints ±40 degrees: within 0.1 mm of what goes past it 50 degrees aside, no bone bent
more than 20 degrees against the next; within 16 mm at 70 degrees aside and a metre away. Without
limits it gets there too, 27 degrees past a joint.

**Poses kept as a file** (`animation/pose_file.zig`). `assets/<model>.glb.poses.json` beside a
model holds up to 128 named poses: a bone, and `[x, y, z]` degrees, or `{"turn", "move"}`:

```json
{ "poses": {
  "Look back": { "Neck": [0, 35, 0], "Head": [0, 40, 0] },
  "Crouch": { "Hips": { "move": [0, -0.35, 0] }, "LeftThigh": [-80, 0, 0], "LeftShin": [95, 0, 0] }
} }
```

The degrees are about the model's own axes as it stands at rest (X its left, Y up, Z the way it
faces: turned about Y first, then X, then Z), so the same numbers mean the same on any skeleton,
whatever way its bones' own axes lie; a child's axes go with the bone above it. `move` is metres
along them. What a pose doesn't name is at rest. **A pose is a clip that stands still**: it plays by
its name wherever a clip does, so an `Animator` fades to it, a layer lays it over some of the bones
(or adds it), a blend tree mixes ten of them by a stick and a state machine has it as a state. It
is read with the model by every reader (the picture, the simulation, `render_asset`, a baked crowd)
and again when the file changes. `pose_bones` with `save_as` writes one from how a character stands,
and `render_asset` with `clip` draws it.
`zigame check` says what is wrong with the line it is on (`project/pose_check.zig`): a bone the
model has not, with the nearest one, a name one of its own clips has. A pose's name has up to 63
letters, as every clip's. A key this zigame doesn't know, which a newer one may have written, is
left out and the rest plays: `check` warns of it, and `pose_bones` doesn't write the file while it
is there, as writing would lose it. A clips file (below) is read the same way.

**Bones turned by hand** (`PosedBones`, `animation/bone_turns.zig`). Up to 32 rows on the character,
each a bone with a `turn` in the same degrees, a `move`, a `weight` and a `mode`: **`over`** has it
stand so in the clip's place, **`add`** comes on top of what the clip does, so a character that
runs keeps running with its head turned or its back bent. They come after the clips and layers and
before the limbs: a hand that reaches bends the arm as it was posed. A row shows as it is written,
in a stopped scene too. Set from a script or by the agent with an `ease` it gets there over those
seconds from wherever it was, slowing down as it arrives; told the same again it goes on. **Doors**:
Lua `zigame.animation.turn_bone`, `release_bone` and `match_limb` (docs/SCRIPTING.md), which say so
of a bone whose name is longer than the 63 letters a row holds; the
`pose_bones` tool, `/pose_bones` and `zigame scene <dir> bones <id>`, which also answer how every
bone stands and how far it is past what its joint allows; the rows in the inspector and the scene.
What the agent turns while the game plays is turned in the scene too, as its other edits are: the
bones stand there as they came to stand in the game, and a limb given back to its IK holds on where
the scene has it. What a script or a person turns stays the running game's.

*From IK to FK and back* (`animation/limb_match.zig`: `match_limb`, or `pose_bones` with `limb`). A
limb of a `LimbIk` goes on as bones turned by hand (`fk`) or as an end held where it is (`ik`), from
how it is drawn. To `fk` the bones are taken over as they stand, and its fingers open to the clip
over the limb's `fade`. To `ik` the hand stays where it is while the arm goes to how the limb has it:
by the swing of the elbow about the line from the shoulder to the hand, each bone's turn along
itself and the hand's own turn, each a little less every tick; a longer chain is mixed bone by bone
with its end brought back. A hand the arm can't hold there, turned as the clip has it, goes to where
it can as the bones do, and the body stays. What happens on the way (the goal moves, the limb is let
go, goes back to `fk`, or its `LimbIk` is taken off) goes on from there. Measured on the climber
(`limb_match_tests.zig`): nothing moves more than 0.2 mm at either change; back to `ik` over 0.3 s
the palm stays within 0.25 mm while the elbow goes round to its `pole`, its longest step 1.9 times
the mean one, 1.7 times from an arm straight up. (Eased to the clip under the limb instead, an arm
the clip holds straight has no side for its elbow, and it snapped 73 mm round on the last tick.)

**Clips from another model** (`animation/clip_file.zig`, `bone_pairs.zig`, `retarget.zig`). A walk made
for one character plays on another, whatever its size and whatever its bones are called.
`assets/<model>.glb.clips.json` beside a model says which clips of which model it plays too:

```json
{ "assets/models/fighter.glb": {
    "clips": { "Walk": "walk_forward", "Idle": "idle" },
    "bones": { "Spine2": "chest", "Cape1": "" },
    "turns": { "LeftArm": [0, 0, 6] },
    "stride": 0.9
} }
```

`clips` has each clip by its name here, then by its name there; without it every clip comes by its
own name. They are made over for this skeleton when the model loads and play by their names like its
own: in an `Animator`, a layer, a blend tree, a state machine, a get-up (docs/PHYSICS.md → "A character
that falls"). The rest corrects what comes out wrong, and `{}` is enough when nothing does:

- **`bones`**: which bone of the other one follows, `""` for none. Found by itself: by name when the two
  skeletons share most of their names, else by the place in the body (hips, back, neck, head; each arm,
  leg, tail and wing with the one on that side at that place), so two back bones follow three; a finger
  or a toe by what its name says.
- **`turns`**: degrees, in a pose's axes, for a bone that comes out turned.
- **`stride`**: how long its steps are beside the other's. Found from how long the legs are.
- **`feet`** and **`hands`**: `false` leaves them where the turns put them.

Each bone turns from its own rest as far as the other's did from its rest, arms and legs pointing where
the other's point, so arms held out on one and hanging on the other come to the same. The hips go as
far as its own legs are long. Then the feet go where the other's went by that measure, on the point of
the sole that is lowest, so one that stands stands still; a hand on the ground is held to the ground, and
hands that meet still meet. A body that lies, lies on its own back.

A clip or a pose of the model's own keeps its name before a borrowed one, only the other's own clips
are borrowed (never what it borrows itself), and none of them widens a joint of the fitted body. Hands
on one's own hips or face are where the turns put them. A model borrows from up to 16 others, up to 256
clips from each, and 8 million bone poses in all (38 minutes between two skeletons of sixty bones). When
the other model or its import settings change, so do the clips. **Doors**: the `borrow_clips` tool,
`/borrow_clips` and `zigame asset <dir> borrow`, which take `clips` as such a map or as a list of the
names that stay the same, write the file and answer how each clip came over
(how far a foot or a hand is from where it belongs) and, with `detail`, which bone follows which.
**Look at each one**: `render_asset` with `clip` (`zigame asset <dir> render <file> --clip Walk`)
draws it picture by picture on a floor (docs/ASSETS.md → "The engine's own views").
`zigame check` names a clip or a bone that isn't there, a limb that follows nothing, and what is left
out (`project/clip_check.zig`).

Measured (`retarget_tests.zig`), a person's clips on one 0.6 as tall with other names: a standing foot
slides 0.5 mm (11.6 with the feet left alone), its sole within 1.1 mm of the ground; crawling, the hands
are within 4.7 mm of the ground (232) and slide 1.0 mm a picture (9.5); clapping palms come as near each
other as the other's; the arms point where the other's do. A character's own clip carried over to itself
is off by 0.4 % of its height at most.

**Morph targets** (blend shapes, shape keys: the smile and the blink of a face;
`BlendShapes`, `Morph`, `animation/morph.zig`). A model has as many as its file has, and
each can be worn by its name. The weights a morphed primitive wears
this frame (`morph.weightsUnder`) start from the file's `mesh.weights`; each layer of the
entity's recipe with a `weights` channel for the primitive's node replaces them with its
sample (`animator.sampleWeights`: LINEAR, STEP, CUBICSPLINE, component by component),
blended by the layer weights exactly as the pose's TRS are — so a cross-fade fades a face
too; then the entity's `Morph` component is **added** (`weights` for targets 0–3,
`more_weights` for 4–7, and `named` for a few by name), or with `replace` is all there
is; then its `BlendShapes`, which holds up to 255 shapes by name (rows of `name` and `weight`,
in the order of their names, so the same face is the same state however it was put together),
added too, or with `replace` in place of everything before; and last what a script shows for
this machine's picture alone (`animation/shown_shapes.zig`, docs/SCRIPTING.md → "Shapes for
the picture only"). **By name**: the loader keeps the mesh's `extras.targetNames`
(`gltf.Morph.target_names`, what Blender and three.js write; glTF names nothing itself), and
each primitive looks a name up in its OWN list. So one component drives a character whose face
parts carry different lists (an eye's `blink` is its target 6, the mouth's target 6 is `ih`),
and leaves a part without the name alone. In a file without names a shape is its number,
counted from 0. `Morph.named` holds `name=weight` pairs (`"blink=1 happy=0.5"`, a bare name
is 1, a weight that is not a number is skipped).

*What is moved, and by whom.* A primitive whose worn shapes move something in it gets a vertex
buffer of the entity's own (`WorldRenderer.morph_buffers`, by entity and primitive, made when
missing or too small, written on the frames its weights change, released the first frame nobody
draws it; an entity that draws one part, `mesh: "x.glb#Name"`, morphs that part only); the draw
shares the rest of the mesh with the model (its index buffer, its vertex colours, its outline's
normals, its skin influences), so a skinned, morphed primitive is
morphed first and skinned on the GPU as usual. A part that has the shapes but no vertex they move
draws from the model's buffer, as does one with every weight zero.
Two ways lead to that buffer, and the picture does not tell them apart (`gpu/morph_pass_tests.zig`
holds the two to the same picture, shadow, outline and motion):

- **the processor** (`morph.apply`), shape by shape over the vertices each one moves: for a part
  whose shapes hold fewer than 8,192 moves of single vertices together;
- **the graphics card**, for a part with more (`gpu/morph_pass.zig`, `shaders/morph.wgsl`): the moves
  lie there vertex by vertex (`assets/morph_lists.zig`, made with the rest of the model beside the
  frame, 14 or 26 bytes each), the frame sends the weights, and one compute pass before the frame's
  own passes writes every such buffer. It is the pass `morph` in a bench and a frame report. Its
  pipeline is made when the first such model has loaded, by the workers that make the others
  (`gpu/pipeline_builder.zig`), and the processor stands in until it is there. A part too large for
  one buffer binding (128 MB) stays with the processor, and the log says so once.

Which way a part goes is settled when the model loads, by its size alone. Bounds count the shapes
that are worn, each with its own reach (`animation/pose_reach.zig`), so a face with 200 has no box
200 shapes wide. A level of detail draws fewer triangles of the same moved vertices, and where the
shapes carry two neighbours apart is one of the things it keeps (docs/ASSETS.md → "Detail levels").

*What it costs*, in milliseconds a frame on an Apple M5, the middle of three runs: heads of 20,301
vertices, every shape of which moves half of them, all weights changing every frame. What drawing
them takes is told over the same frame with the faces held still (`gpu/morph_bench_tests.zig`;
`tools/zig build test:engine -Doptimize=ReleaseFast -Dtest-jobs=1 -Dtest-filter=morph_bench`):

| heads | shapes | a script sets them | the loop of 1.0 | the processor's way | the card's way: processor + card |
| --- | --- | --- | --- | --- | --- |
| 1 | 1 | 0.00 | 0.6 | 0.8 | 0.7 + 0.2 |
| 1 | 4 | 0.00 | 0.9 | 0.7 | 0.2 + 0.2 |
| 1 | 40 | 0.02 | 3.8 | 2.3 | 0.2 + 0.5 |
| 1 | 130 | 0.08 | 4.0 | 4.1 | 0.4 + 0.8 |
| 10 | 1 | 0.03 | 3.5 | 3.6 | 0.8 + 0.8 |
| 10 | 4 | 0.05 | 3.9 | 3.9 | 0.2 + 1.1 |
| 10 | 40 | 0.18 | 10.2 | 4.8 | 0.3 + 2.1 |
| 10 | 130 | 0.42 | 33.2 | 12.2 | 0.6 + 4.6 |

The card's time is a real cost: about 0.2 ms for each of ten heads with forty shapes, 0.5 with 130.
A head alone costs more than one of ten, on both and in 1.0's plain loop too. One shape took the
processor longer than four on the card's way in every run, though it is less work (counted in
instructions, on Linux): why the Mac does that is not known.

*A game made with zigame 1.0* wears the first 64 shapes of a part by clips, by the file's own weights and
by `Morph`, as it did, until its `wear_every_shape` behaviour is on (docs/PROJECT_FORMAT.md →
"Behaviour"); `BlendShapes` always reaches all. (A file whose
`mesh.weights` are not zero now draws morphed by them, as glTF means; before, morph targets
were ignored.) Measured (`animation/morph_tests.zig`, `gpu/morph_render_tests.zig`): the
fixture quad's `Grow` target lifts its top vertices 0.5 m at weight 1 and `Lean` 0.3 m
sideways at 1 (0.15 at 0.5); the `Grow` clip samples (0.5, 0) halfway and a half-and-half
blend of its two ends is 0.5; a `Morph` adding `Lean` on top of the clip gives (0.25, 1),
and replacing gives (0, 1); on a device, `Grow` at 1 fills a point 1.3 m up (red > 150)
that the flat quad leaves dark (< 60) with one morphed copy and none for the flat one, the
clip at its end does the same, and `Lean` covers a point past the right edge near the top
but not near the bottom; named `Grow=1` raises the edge as index 0 does; `Lift12=1` moves the
twelfth of twelve targets alone; a `#Left` entity of a file with two morphed nodes keeps one
morphed copy, not two.

**Scope cut.** The skinned main pipeline is **one variant** — opaque, single-sided —
not the unskinned pipeline's `[translucent][double_sided]` four; a skinned entity's material
`alpha`/`double_sided` are accepted but ignored. Animated characters are overwhelmingly
opaque and single-sided in practice; lifting the cut is the same `for (0..2) |t| for (0..2)
|d|` loop `createMainPipeline` already runs, applied to `createSkinMainPipeline`.

**Cost.** One animated Fox (576 triangles, 24 joints), 1280×720, 200 timed frames on an RTX
4080 SUPER: **0.16 ms/frame** for `WorldRenderer.render`'s CPU-side cost (pose evaluation +
joint upload + command recording + submit — not a GPU-completion wait, so this is "how much
CPU time one animated character costs a frame", not a full GPU-timeline number).

**What the physics makes of a pose** (`Ragdoll`, `animation/body_pose.zig`; docs/PHYSICS.md →
"A character that falls"). After the clips, the bones turned by hand and the limbs come the parts of a body
that is limp, or rises: each part turns its bone and carries the bones under it that have no
part, so fingers, hair and a sword go along. It is another hidden side table beside the
entity (`BodyPose`, never serialised, dropped on Stop), applied by every reader of the pose
in `layers.evaluate`, and part of the pose cache's key: two characters of one model share a
pose until one falls. A push that rocks it and a limb that hangs loose reach the picture the
same way: a turn on top of what the clip has (`rocks`), or in its place for some of the parts
(`shares`). Foot IK fades with it: a foot that hangs is not put on the ground.
`gpu/ragdoll_render_tests.zig` draws a person, a fox, a fighter and a six-legged creature
falling, lying and rising, and finds the mesh on the parts in every picture.

**Mirrored bones** (`animation/mirrored.zig`). Some tools leave a negative scale on the bones they
made from the other side's, or on the root of a file with a left-handed origin. The skin and the
clips need nothing for that, but the own rotation of such a bone, and of all that hang from it,
reads as in a mirror. What turns a bone by how it stands in the world (a fall and a push, `LimbIk`
and its look, `FootIk`, `PosedBones`, a file's poses, a clip from another model) reads and writes it
through `mirrored.Side`, so such a model moves as one without mirrored bones does
(`animation/mirrored_tests.zig`, `physics/mirrored_bones_tests.zig`: no joint is 1 mm off), and a
model without a negative scale keeps every bit. New code that turns a bone in the model's space
does it with `limb_ik.turnBy` or `limb_ik.turnTo`, never by writing `Pose.rotations` itself. A game
begun with zigame 1.0 keeps what `FootIk` did there, a mirrored leg bent the wrong way, until its
`plant_every_leg` is on (docs/PROJECT_FORMAT.md → "Behaviour").

**Bones given as matrices.** A file may write a node's place as one `matrix` in place of a
translation, a rotation and a scale, and some tools write every node so. glTF lets no clip of that
file move such a node, and it is drawn by the file's matrix to the bit. What turns bones here does
turn it: a fall and a push, `LimbIk` and its look, `PosedBones`, a file's poses, a clip from another
model. A `Pose` holds the matrix taken apart from the start (`gltf.Node.rest`,
`math/matrix_parts.zig`) and draws by those numbers from the moment something turns the bone
(`Pose.takeApart`, which new code that writes a pose calls first)
(`matrix_bones_tests.zig` in `animation/` and `physics/`: no joint is 0.1 mm off the same model
with its nodes in parts). A matrix that shears is no such three: that bone stays as the file has it,
a body with it never falls, and `zigame check` names both. `FootIk` leaves all of these as they are.

**Fixtures.** `assets/fixtures/RiggedSimple.glb` and `Fox.glb` are Khronos glTF-Sample-Assets
models (`https://github.com/KhronosGroup/glTF-Sample-Assets`) used unmodified as parser/
animator test fixtures. `Fox.glb`: model © 2014 PixelMannen (CC0); rigging and animation ©
2014 tomkranis (CC BY 4.0); glTF conversion © 2017 @AsoboStudio and @scurest (CC BY 4.0).
`RiggedSimple.glb`: © 2017 Cesium (CC BY 4.0). Both are in the source only, no package or
downloaded binary carries them, and THIRD_PARTY_NOTICES.md credits them; under 200 KB combined.

**Left:** a state machine's blend-tree axes from its parameters (a state plays a tree as its `BlendTree` sets it), sub-machines and a transition that waits for a fade to end; a pelvis offset for foot IK (a foot climbs a step but reaches below the entity's
floor only as far as the leg's slack); for limb IK, a climbing controller (which hold
next: the route is a script's), the fingers, head, spine and heels kept clear of the rock (the arms and legs are), and a
smooth motion presentation of the planted contacts; root motion's rotation (a
turning clip's yaw stays in the pose — only horizontal travel moves the entity) and a root
bone other than the skin's topmost joint; morphs of a crowd's units (each entity has a copy of
its own); `node.weights` (`mesh.weights` are read); translucent/double-sided skinned materials
(see the scope cut above).

## Particles

A `ParticleEmitter` (`components/particle_emitter.zig`) is a small CPU fountain or burst
sitting on any entity: rate/burst emission, lifetime + jitter, a cone of initial velocity,
gravity + drag, a size and colour curve over the particle's life, three spawn shapes
(point/sphere/box), local- or world-space simulation, `alpha`/`additive` blending, and an
optional PNG or JPEG texture (empty draws a procedurally generated soft round dot — never a file).
The component is authored settings only; it is deliberately small and has nothing
particle-shaped in it. For another shape — a spark's star, a shockwave's ring, a smoke puff —
`make_texture` draws the PNG in the project, free and credited (docs/ASSETS.md → "Made assets").
An effect of several parts on one time line (emitters with forces, lights, beams, marks, sounds,
smoke that flows) is one file, played by name: docs/EFFECTS.md. This section is the component's.

### The simulation (`src/particles/`)

**Runtime particles never live in the component.** Each entity's live particles
(`particles.Pool` — a fixed `[4096]Particle` ring buffer plus the emitter's own RNG state,
`src/particles/pool.zig`) ride the *same* `World` the entity's other components do, through
the ECS's comptime `setComponent`/`getComponentMut` API (`ecs/world.zig`) — the exact
mechanism `World.Name`/`Parent`/`Children` already use for data that is real per-entity
state but never goes through the `ComponentRegistry`, so it is invisible to the schema, the
inspector, serialization and Lua. That placement is also how "reset on Stop and on scene
load" comes for free: `Session.adoptWorld` (scene load) and Stop's snapshot restore both
replace `self.world` wholesale, and `World.deinit()` tears down every store it holds —
`Pool`'s included — with zero extra code in `ops.zig`. `Particle` itself (`pool.zig`) is
just `position`, `velocity`, `age`, `lifetime`: size and colour are never stored per
particle, only derived at collect time from `age / lifetime` against the *emitter's*
`size_start/size_end`/`color_start/color_end` curves, since those are shared by the whole
emitter.

**`particles.tick(world, dt)`** (`system.zig`) is the exact shape of `animation.tick`: for
every entity with a `ParticleEmitter`, get-or-create its `Pool` (seeding a fresh `Rng` from
`ParticleEmitter.seed` only at creation), then

1. fire the one-time **start burst** (`ParticleEmitter.burst` particles) the first tick the
   emitter is processed while `playing`, whatever `dt` is (so even a `step(0)`-style call
   does not silently skip it);
2. `dt <= 0` stops here — nothing ages, nothing new emits;
3. **integrate** every live particle (`gravity * dt` added to velocity, `drag` damps it,
   position advances), and kill any particle whose `age` reached its `lifetime`;
4. run the **rate accumulator** — `emit_accumulator += rate * dt`, and once it holds a whole
   particle's worth, emit that many and keep the fractional remainder — but only while
   `playing` *and* `looping` (`looping = false` disables continuous emission, leaving only
   the start burst and manual bursts — a torch's endless sparks vs a coin's one-shot pop).

New particles write into `Pool.slots` as a **ring buffer**, `next_slot % cap` where
`cap = min(ParticleEmitter.max_particles, 4096)`: once a full emitter emits one more, the
oldest slot is silently recycled rather than growing past the cap. Spawn position/direction
come from `ParticleEmitter.shape`/`shape_size` (uniform-in-volume for sphere/box) and a cone
around `direction` of half-angle `spread_deg`, both sampled from `Pool.rng` — a small
self-contained SplitMix64-style generator (not `std.Random`, so the sequence is stable
across Zig versions), advanced once per random draw and **never reseeded** after creation:
the same seed and the same sequence of `tick`/`burst` calls always reproduce the same
particles bit-for-bit (`particles/system_tests.zig` asserts this two ways: one world ticked
twice with the same seed lands on identical `age`/`lifetime`/`position`/`velocity` for every
slot; two different seeds diverge).

**Local vs world space** (`ParticleEmitter.local_space`) decides which frame a particle's
`position`/`velocity` are stored and simulated in: off (the default), the entity's *current*
`Transform` is baked into the spawn position/direction once, and the particle then lives
purely in world space, unaffected by the entity moving later (footstep dust that stays put).
On, the particle is spawned and integrated directly in the entity's local frame (position
`{0,0,0}` for a `shape: point` emitter, say), and `system.worldPosition` — called both by the
GPU collector and directly by the two `local_space` tests — re-applies the entity's *current*
`Transform` every time it is drawn, so the particle visibly follows the entity (sparks stuck
to a moving torch). This is the cheap "simulate in local space" approximation most engines
take: it does not account for the entity rotating out from under an already-live particle.

**Spin** (`rotation_deg`, `rotation_jitter_deg`, `spin_deg`, `spin_jitter_deg`). Each
particle is born turned `rotation_deg` (± the jitter) about the view axis and turns
`spin_deg` (± the jitter) degrees per second after that — `Particle.rotation` and
`Particle.spin`, which fit in the padding `Particle` already had (48 bytes before and
after), so a pool costs no more. The billboard shader has always rotated the quad by the
instance's `rotation`; the collector now passes the particle's own. **A jitter of 0 draws
no random number**, and the two draws come after every older draw, so an emitter that
leaves both at 0 consumes exactly the random stream it did before — its particles land
where they always landed (`particles/system_tests.zig` → "spin without jitter draws no
random number"). Measured: 30° + 90°/s × 1 s is 120° to 1e-4 rad; on a device, a texture
opaque in its left half lights the left of the billboard at rest and the right after half a
turn (luma > 150 on the lit side, < 40 on the other, `gpu/particle_render_tests.zig` →
"spin").

**Sub-emitters** (`sub_emitter`, `sub_emit_on`, `sub_emit_count`). `sub_emitter` names
another entity whose `ParticleEmitter` fires `sub_emit_count` particles where a particle of
this one **dies** (`death`: its life ran out, or a collision killed it) or **hits something**
(`collision`) — an impact's sparks, a firework's second burst. The target fires with its
own settings (lifetime, speed, colour, shape, local or world space) and whatever its own
`playing` says, so the usual target is an emitter with `rate = 0` and no `burst` that only
ever fires when asked. **Sub-emissions wait for the end of the tick**
(`system.tickWith`): each death or hit queues an event, every emitter integrates, then
the queue fires in order into the targets' pools — so a sub-emitted particle is born at age
0 at the end of the tick whichever emitter the ECS walked first, and the result is as
deterministic as the rest (`particles/sub_emitter_tests.zig` ticks two worlds alike and
compares every slot). The queue is a fixed 1,024 events (`max_sub_emissions_per_tick`): a
tick allocates nothing, and anything past it is dropped with one warning. A target naming
no entity, or an entity with no emitter, fires nothing. A local-space target stores the
particle in its own frame (the event's world point through the inverse of the target's
world matrix), so it draws exactly where the parent particle was.

**Collision** (`collision`, `ground_height`, `bounce`, `friction`, `die_on_collision`).
`ground` is a flat, endless plane at world height `ground_height` — no physics at all, the
cheap one; `physics` asks the physics world along each moving particle's step, one ray per
particle per tick, through the raycast **hook** the session passes (`particles.Hooks`,
`Session.particleHooks`; a hook rather than an import because the physics layer is not the
particle tier's to depend on). A session with no physics — a stopped editor, a unit test
with no hook — makes `physics` collision inert rather than an error. On a hit the particle
is put back on the surface (a millimetre off it for `physics`, so the next ray does not
start inside the collider), its speed **into** the surface is reflected and scaled by
`bounce` and its speed **along** it scaled by `1 - friction`. Collision is computed in
world space for local-space emitters too (the entity's world matrix and its inverse, once
per emitter per tick, only when collision or a sub-emitter needs them). A hit slower than
`min_impact_speed` (0.5 m/s into the surface) still bounces and slides but fires no
`collision` sub-emitter: a particle lying on the ground is pushed into it by gravity every
tick, and that is resting, not an impact. Neither mode draws a random number, so turning
collision on never changes which particles an emitter spawns. Measured: a particle dropped
from 1 m under 10 m/s² with `bounce` 0.5 never goes below the ground and rises to 0.25 m
(± 0.03 at 120 Hz) after the first bounce; `friction` 0.5 halves its sideways speed per
hit; through a real session, a particle dropped onto a static Jolt slab bounces, never
passes its top and lies on it after three seconds, and with no slab falls through
(`ops/anim_particle_ops_tests.zig`). **Cost:** `ground` is a compare per particle;
`physics` is one Jolt ray per moving particle per tick — fine for sparks and debris, a
ceiling for a 4,096-particle fountain.

**Mesh particles** (`render: mesh`, `mesh`, `spin_axis`). Each live particle is drawn as a
copy of `mesh` — a primitive (empty is a cube) or every primitive of a glTF file
(`assets/rock.glb`, `#Node` picks one) — `size` metres across, turned `rotation` about
`spin_axis` (world space; zero gives each particle a tumbling axis of its own, a hash of the
seed and the slot rather than a random draw, so it changes nothing about what is spawned),
with the colour curve as its albedo and alpha and `texture` as its base-colour map. They go
through the **forward pipeline**, not the billboard pass (`WorldRenderer.collectMeshParticles`,
called from `collectInstances`): lit, fogged and shadowed like any `MeshRenderer`. Opaque,
all of one emitter's particles are **one instanced draw** per primitive of the mesh, and they
cast shadows; translucent (either end of the colour curve below alpha 1), each particle is a
draw of its own in the sorted translucent queue — so, unlike billboards, a mesh particle
sorts against translucent meshes. Measured (`gpu/particle_render_tests.zig`): a 1 m cube
particle lights the corner of its front face (luma > 50) where a billboard of the same size
is clear (< 35), 12 triangles in one draw; turned 45° about the view axis the corner goes
dark and a point 0.6 m up lights (a diamond); forty cubes are one draw of 480 triangles;
three half-transparent ones are three draws.

**Ribbons and trails** (`render: ribbon` / `trail`, `trail_seconds`, `particles/ribbon.zig`).
`ribbon` draws **one strip through every live particle** of the emitter, youngest first — a
moving world-space emitter with no speed leaves a continuous band behind it (a sword's
swoosh, a missile's smoke) however far apart its particles are. `trail` gives **every
particle a streak** back along the path it came by, `trail_seconds` long (never further back
than its birth), eight points tapering to no width and no alpha at the tail. The path is
reconstructed, not stored — `p − v·s + ½·g·s²`, the ballistic path run backwards, exact with
no drag — so a trail costs no memory per particle; a particle that just bounced shows a tail
through the surface for `trail_seconds`. Both are built on the CPU as camera-facing triangle
lists (`ribbon.appendStrip`: two triangles, six vertices, per segment, so one emitter's
strips are one draw), uploaded into their own vertex buffer (`WorldRenderer.strip_buffer`,
grown 2×) and drawn in the particle pass after the billboards, emitter by emitter farthest
first by mean depth, through four more pipelines of `gpu/particle_pipeline.zig`
(`vs_ribbon`, the billboards' fragment stages, the same blends and HDR twins), **built the
first frame a strip is drawn** (`ParticlePipeline.ensureStrips`) — see "GPU simulation" for
why nothing is built up front. A custom
`texture` runs along the strip (u 0 at the head, 1 at the tail); the default soft dot is
sampled down its middle column, its soft-edged profile. Measured: a strip of three points
is twelve vertices ±width/2 across the view (`particles/ribbon_tests.zig`); an emitter
carried 2 m dropping a 5 cm particle every 0.2 m draws a band lit at all eight midpoints
between particles, where billboards leave all eight dark, in one draw; a particle shot at
4 m/s with 0.4 s of trail is lit half a metre behind its head where a lone billboard is
not, dimmer toward the tail and dark past it (`gpu/particle_render_tests.zig`).

**`zigame.particles.burst(entity)`** (`scripting/bindings.zig`, the one new Lua binding —
everything else about an emitter is already reachable through `self:set("ParticleEmitter",
…)`, generic like any component) fires `ParticleEmitter.burst` particles immediately,
regardless of `playing` or whether the start burst already ran — a coin pickup, an impact.

### The GPU path (`gpu/particle_pipeline.zig`, `gpu/world_particles.zig`, `shaders/particles.wgsl`)

Camera-facing billboards, one instance per live particle, drawn in a **separate pass** after
the forward pipeline's opaque and translucent geometry (`WorldRenderer.render`, right after
`self.pipeline.render(...)`), loading — never clearing — the same colour and depth targets
the main pass just filled. The pass is depth-*tested* against that scene (`depthCompare:
Less`) but never depth-*writes* (`depthWriteEnabled: false`, and the attachment is marked
`depthReadOnly: true`, which WebGPU requires to pair with `LoadOp: None`/`Undefined` rather
than `Load` — see Traps), so particles occlude correctly behind geometry without fighting
each other on depth; they never appear in either shadow pass (no shadow-casting geometry
reads this pass at all).

**No mesh vertex buffer.** A particle draw has only one buffer — the per-instance
`gpu_types.ParticleInstance` (48 bytes: world position, size, straight RGBA colour, an
in-plane rotation nothing populates yet but the layout carries for future spin/sub-emitter
work). The quad's four corners come from `@builtin(vertex_index)` against a `TriangleStrip`
in `shaders/particles.wgsl`'s `vs_main`, camera-billboarded from `scene.camera_pos` and a
world-up reference (falls back to world-right when the view is nearly parallel to up).

**Reuses two things `ForwardPipeline` already owns**, deliberately, rather than inventing
parallel ones: **group 0** is `ForwardPipeline.scene_bind_group` (this pass only reads
`view_proj`/`camera_pos` out of the same `SceneUniforms` the main pass already uploaded this
frame — no new per-frame upload); **group 1** is `ForwardPipeline.material_bind_group_layout`,
the *exact* 5-binding layout `MeshRenderer` materials use, even though the particle shader
only ever reads binding 0 (the texture) and binding 1 (the shared sampler) — WebGPU only
requires a shader's bindings to be a *subset* of the layout's, so this is valid, and it means
`AssetCache.materialGroup` (its existing memoization, keyed by texture view pointer) is
reused as-is for a particle's custom texture, with zero new caching code.

**The "no texture" default is a real texture, not a branch.** `ParticlePipeline.init` bakes a
32×32 RGBA8 soft round dot (white, full alpha at the centre, smoothstepped to transparent at
the edge) once, in Zig, and binds it through `MaterialMaps.base_color` exactly like a named
PNG would — so `world_particles.particleTexture` is a two-way choice (`self.assets.texture(...)`
or the pipeline's dot) and the fragment shader never branches on whether a texture is bound.
Both the dot and a custom PNG upload **sRGB** (the same colour-space convention as a
`MeshRenderer`'s base-colour texture): the sample comes back linear, `ParticleEmitter`'s
colour factor multiplies it in linear space, and the shader gamma-encodes once at the very
end — the same "unlit" convention `pbr.wgsl` already uses — so a particle pass composites
correctly against the main pass's already gamma-encoded pixels.

**Blend and sort.** `ParticleBlend.alpha` is standard translucency
(`SrcAlpha`/`OneMinusSrcAlpha`); `additive` is `SrcAlpha`/`One` — light adds on top rather
than occluding. The sort is *indirect* everywhere: a small `{depth, index}` key array is
sorted and the instances gathered once, rather than moving the 48-byte instances through the
sort directly (see Cost — this was a real, measured difference, not a style preference).

**Sorting across emitters** (`WorldRenderer.collectParticles`). Every emitter's live
particles are first collected as one run each. Then:

- **One emitter, or only `additive` ones** — each run is drawn as it is, an `alpha` run
  sorted back-to-front on its own: exactly the frame from before cross-emitter sorting, so
  a scene with one emitter renders byte for byte as it did.
- **Two or more emitters and at least one `alpha`** — every particle of every emitter is
  sorted back-to-front **together**, additive ones included: the far smoke of one chimney is
  drawn before the near smoke of the other, and an additive spark behind the smoke is
  covered by it instead of glowing through. Consecutive particles that share a texture and a
  blend are then **one instanced draw** — two default-dot `alpha` emitters interleaved
  particle by particle are still a single draw, because the colour is per instance.
- **Past `max_cross_sorted_particle_draws` (256)** — two emitters with different textures
  (or blends) that interleave closely would need a draw per particle, so the frame falls back
  to ordering **whole emitters** by the mean depth of their live particles, each `alpha`
  emitter sorted on its own: still back-to-front across emitters, at emitter granularity.

Measured (`gpu/particle_render_tests.zig`): red `alpha` particles at z −1 and +1 with a blue
one between them (red first in entity order) — the centre reads red > 150 / blue < 40, where
drawing emitter by emitter left blue on top; one draw. An `additive` blue spark behind a red
`alpha` particle of another emitter — red > 150 / blue < 40, two draws. Six hundred
particles of two blends interleaved — two draws, the farther emitter (on average) first.

### GPU simulation (`simulation: gpu`, `gpu/gpu_particles.zig`, `shaders/particles_gpu.wgsl`)

An emitter with `simulation: gpu` lives on the GPU: its particles are a storage buffer of
its own (48 bytes a slot, `GpuParticle`), stepped every frame by a compute pass — one
invocation per slot: a live particle ages, falls, drags and spins exactly as the CPU
integrates one, and the slots picked for this frame's emission are spawned there from the
emitter's shape, cone, speed, lifetime and spin — and drawn straight from that buffer by
a vertex stage that reads the slot by instance index (`vs_gpu`, one instance per slot; an
empty slot collapses to nothing), through four more pipelines of the particle pass (both
blends, HDR twins) whose group 2 is the buffer and the emitter's parameters. Those four,
their group layout and the compute pipeline are **built the first frame a GPU emitter
appears** (`ParticlePipeline.ensureGpu`, `GpuParticles.ensure`), and so are the strips'. A
browser compiles every pipeline it is handed at creation: built up front, the eight a scene
never draws cost the web gate its real-time check (42–46 steps a second against 48–53 for
the same module without them, interleaved runs on one machine); built on first use, a
renderer that has drawn only billboards holds exactly the pipelines it held before
(`gpu/particle_pipeline_tests.zig` counts them: +4 at the first ribbon, +4 at the first GPU
emitter, nothing more on the next frame), and the gate is back to 48–51 against 50–51. The CPU still
decides what is cheap to decide: how many are born (the start burst and the rate
accumulator, the same rules as `particles/system.zig`), into which slots of the ring, and
their spawn numbers — the GPU's random stream is a PCG hash of the seed and that number.

**It is outside the world, on purpose.** `particles.tick` skips a GPU emitter (it never gets
a `Pool`, and `zigame.particles.burst` leaves it alone), the renderer keeps the buffers by
entity (`WorldRenderer.gpu_particles`, released when the emitter goes back to the CPU or its
entity goes), and the clock is the `time` the host renders with (`Session.elapsed`): it
stands still while paused, a frame that renders the same instant twice steps by nothing,
a stalled host steps at most a quarter of a second, and a clock that runs backwards (Stop,
a scene load) empties the buffer and starts again. So a replay, a state digest and a
`tests/*.lua` play test never depend on the GPU path, and the CPU stays the deterministic
default. What a GPU emitter does not do: collision, sub-emitters, mesh particles, ribbons
and trails, local space (it spawns at the emitter's world position and simulates in world
space), and sorting (an `additive` blend is what it is for). Two renderers (the preview and
a screenshot) each keep their own buffers.

Measured on a device (`gpu/gpu_particles_render_tests.zig`, the buffer copied back and
counted): 60 a second living half a second is 30 alive (29–31) after a second of frames,
while the world beside it ticked the same second and has no `Pool`; the clock back at 0
leaves 0; a one-particle burst is born and drawn in its first frame (centre luma > 150), and
the same instant rendered again is byte-identical with still one alive; `playing = false`
births nothing. `particles/system_tests.zig` → "a GPU emitter is never simulated in the
world" failed with the CPU tick not skipping it.

### Cost

Measured on an RTX 4080 SUPER at 1280×720, headless render + readback (so the absolute
numbers include the readback, same caveat as the shadow/material measurements), 60 timed
frames, baseline (no particles) **~2.0 ms/frame**:

| Scene | ms/frame | Δ over baseline |
| --- | --- | --- |
| 100 particles, one `alpha` emitter, one draw | ~2.1–2.4 | ~0 (noise) |
| 10,200 particles, 3 emitters, `additive` (unsorted) | ~3.3 | **~1.3 ms** |
| 10,200 particles, 3 emitters, `alpha`, **sorting instances directly** | ~12.1 | ~10.0 ms |
| 10,200 particles, 3 emitters, `alpha`, **sorting a `{depth, index}` key instead** | ~7.2 | ~5.0 ms |

The scene above is a deliberate worst case for the sort: three emitters each at their
4096-adjacent cap, clustered densely enough to overlap heavily on screen (pulling the camera
back 8×, from 8 m to 60 m — the same particles, far less screen coverage — moved the cost by
under 3%, which is what disproves "it's overdraw" and points at the sort itself: an
`additive` emitter with the identical particle count skips the sort and pays only ~1.3 ms).
Sorting the 48-byte `ParticleInstance` directly through `std.mem.sort` cost ~8.7 ms of that
delta; sorting an 8-byte `{depth, index}` key and gathering once afterward cut it to ~3.7 ms
— a real, worthwhile fix (`gpu/world_particles.zig`'s `SortKey`), landed as part of this
feature rather than deferred, but **not fully "trivial"** at this density: a scene where
10k particles are spread across a level (several small emitters, not three overlapping
4096-caps) pays close to the `additive` number, since the sort's cost is per-emitter
`O(n log n)`, not per-scene.

**Cross-emitter sorting**, same device and size, 60 frames, three overlapping `alpha`
emitters of 3,400 particles (10,200): sorted together **6.56 ms/frame in one draw** against
6.59 ms/frame emitter by emitter in three — the single sort costs nothing measurable over
three smaller ones. The worst case is two textures interleaved particle by particle: 4,587
draws and 9.99 ms against 5.20 ms, about a microsecond a draw — which is why the frame
falls back to whole emitters past 256 draws.

### What is left

the GPU path's missing half (collision against the depth buffer, sub-emitters, ribbons
and sorting for `simulation: gpu` — see "GPU simulation"), ribbons and trails
sorted into the billboards (they draw after them, emitter by emitter), stored trail history
(a trail's tail is the ballistic path, so it cuts through a bounce), skinned or animated mesh
particles (a glTF mesh particle draws at rest), collision against
the depth buffer (the CPU path collides with a ground plane or the physics world;
a screen-space collision belongs to a GPU simulation), one sub-emitter per emitter (an
impact that should throw sparks *and* smoke chains a second emitter off the first's
target),
and sorting against **the translucent mesh queue** particle by particle: each particle
draw — an emitter's run, a cross-sorted stretch, a GPU emitter, a ribbon — is placed among
the translucent meshes by its centre ("Transparency"), so a draw that straddles a pane is
drawn wholly before or after it.

## Crowds

A `Crowd`'s units (docs/SCALE.md) are rows outside the ECS, and they are
**drawn from the GPU** (`gpu/crowd_draw.zig`; the whole story is SCALE.md → "Drawing"): the
row arrays are copied up once a frame (a queue write per array, no loop over the units), a
compute pass (`shaders/crowd_cull.wgsl`) places every drawn instance — a unit or one of its
visual-only followers — once, into 32-byte records, and appends it to the lists it belongs in
(the camera's meshes, its impostor cards, each sun cascade's casters, the point/spot casters),
counting each list into an indirect-args slot with an atomic. `WorldRenderer.collectCrowds`
adds ordinary `forward.DrawCommand`s that carry an `IndirectDraw`: the main pass draws them
with `drawIndexedIndirect` / `drawIndirect` through a PBR pipeline spliced like a custom
material's (`shaders/crowd_vs.wgsl` + `pbr.wgsl`, so a unit is lit by the very `shade` a
`MeshRenderer` is), and every shadow pass draws the list the cull pass filled for it
(`renderShadowPass(..., indirect_list)`: the cascade's index, or the point/spot list).

- **The picture is part 1's.** The GPU builds the matrix the CPU walk built, so the GPU-driven
  frame equals part 1's byte for byte, shadows included (under a three-cascade sun a couple of
  bytes move where a texel sits on a unit's silhouette — docs/SCALE.md → "Drawing"), and a
  culled frame equals an unculled one (`crowd/render_tests.zig`; part 1's walk stays behind
  `crowd_gpu_driven = false` as the reference). A closed primitive's shadow culls back faces (same map, half the triangles).
- **Impostors**: past `impostor_distance` a unit is a camera-facing card blending the four
  cells of an 8 × 4 atlas (yaw × pitch, 64 texels a cell) baked once from its mesh — normals and
  coverage, lit at draw time — and it casts its outline from the same atlas into the sun's
  cascades and every point or spot map alike, on a quad turned to the light and stepped back
  just past its own card so it never shadows itself; past 50,000 units the quad is whole
  (`shaders/crowd_shadow.wgsl`, docs/SCALE.md → "Impostors").
- **The mid-distance mesh**: between the two, past `lod_distance`, a unit is `lod_model` — a
  lower-poly glTF with the model's rig and clips, drawn from the model's frame numbers at the
  model's scale; it casts its own mesh's shadow to twice that distance and its card's past
  it (docs/SCALE.md → "A mid-distance mesh").
- **Attack and climb**: the cull pass picks, per mesh instance, the attack clip in reach of
  what the crowd attacks, the climb clip high on the pile, or the walk and idle, and every pass
  reads it from the placed record (docs/SCALE.md → "Attack and climb").
- **Cascades**: a sun cascade lists only the casters whose shadow can land on a receiver that
  samples it — its view-depth slice and the blend band before it, swept along the light down
  to the frame's lowest receiver (`crowd_draw.cascadeSlabs`; docs/SCALE.md → "Drawing").
- **Occlusion**: the cull pass leaves out every instance the frame's opaque non-crowd draws
  hide, against a pyramid of their depth (`gpu/depth_pyramid.zig`, `crowd_hiz = true`;
  docs/SCALE.md → "Occlusion"); conservative, so the frame is unchanged.
- **Vertex animation**: a crowd with a `model` draws its two clips baked by `assets/vat.zig`,
  each unit two blended frames at its own phase (offset by its stable id, so a wave walks out
  of step). With `look: model` every vertex wears its primitive's file material — colour,
  metal, roughness, glow — read after the frames from the same buffer, and the cards are
  baked from the same look (docs/SCALE.md → "Vertex animation").
- **Motion vectors**: a frame that needs them keeps every instance's place on the GPU and draws
  the units from both frames' places ("Motion vectors" below; docs/SCALE.md → "Drawing").
- **Counts** come back one frame late (`FrameStats.crowd`, `get_perf`'s `crowd_meshes`,
  `crowd_cards`, `crowd_culled`, `crowd_occluded`); `CrowdDraw.readCountsNow` waits for them in
  a test.

## Sprites and tilemaps

`Sprite` (`components/sprite.zig`) is a flat, textured quad on any entity's `Transform`;
`Tilemap` (`components/tilemap.zig`) is a grid of such quads cut from one sheet, laid out
like a `Sprite` with `billboard = false`. Both are authored settings only — same shape as
`MeshRenderer`/`ParticleEmitter`, nothing runtime-shaped hides anywhere — and both draw
through one pass, `gpu/sprite_pipeline.zig`: alpha-blended instanced quads, depth-tested
against the opaque scene but never writing depth, drawn **after** opaque/translucent meshes
and **before** particles (`gpu/world_renderer.zig`'s `render`, between
`self.pipeline.render(...)` and the particle pass).

**Placement.** A `Sprite` lies flat in the entity's own local XY plane by default
(`billboard = false` — "the 2D default"): its world-space quad basis comes straight from
`Transform.right()`/`Transform.up()` (so it follows the entity's full rotation, a superset
of "rotation about Z" — a 2D game only ever rotates about Z, but nothing stops tilting one in
3D) scaled by `Transform.scale` and the component's own `size`, exactly like a mesh's model
matrix scales its geometry. `pivot` (0..1, default the centre) moves where `Transform.position`
sits within the quad. `billboard = true` swaps this for a camera-facing basis, computed in
the shader every frame from the way to the eye (`scene_to_eye`, the same construction `particles.wgsl` already
uses) — for a sprite dropped into an otherwise-3D scene. Without perspective that way is the same everywhere, and
the passes that work something out about such a quad (its motion, a crowd card's shadow) turn it the same way;
`gpu/eye_scan_tests.zig` finds a shader that turns to where the camera is. A `Tilemap`'s cells use the *same*
basis construction (`world_sprites.spriteWorldBasis`, shared by the `Sprite` and `Tilemap`
loops inside `collectSprites`): cell
`(col, row)` of the parsed file sits at local offset `(col * cell_size.x, (height - 1 - row) *
cell_size.y)` — **row 0 of the file is the map's topmost (highest local Y) row**, so reading
the text file top-to-bottom reads the map top-to-bottom.

**Sheets and flipping.** `frame`/`frames` (columns × rows) pick a cell of `Sprite.texture`:
`col = frame % frames.x`, `row = frame / frames.x`, both from the top-left — animate a sheet
by writing `frame` from Lua on a timer (`docs/SCRIPTING.md` has the snippet). `flip_x`/
`flip_y` are baked into the UV rect on the CPU (a negated scale plus a matching offset), never
a shader branch. The one thing the shader *does* fix unconditionally: local "up" (`Transform`'s
+Y, or a tile's higher row) always samples the texture's own top row, independent of any
per-sprite flip — `shaders/sprites.wgsl`'s `vs_main` computes `uv01 = (corner.x*0.5+0.5, 0.5 -
corner.y*0.5)` for exactly this reason.

**Draw order.** Neither a `Sprite` nor a tile writes depth, so two overlapping ones resolve
purely by **draw order** — `layer` (higher wins), then `Transform.position.y` (ascending) as
a tie-break, computed once per frame in `WorldRenderer.collectSprites`: every live `Sprite`
and every non-empty `Tilemap` cell becomes one scratch entry (`instance` + `layer` + `y` +
its resolved material bind group), the whole set is sorted, then walked into contiguous
same-bind-group runs — the same "sort a small key, gather once" shape `collectParticles`
already uses for its own back-to-front sort, so a whole tilemap sharing one tileset is
typically **one draw call**, not one per tile.

**The sort is a radix sort of 12-byte keys** (`gpu/sprite_order.zig`, 2026-12-08): each entry
becomes a `u64` (the layer, biased, above the bits of `y` made orderable) and its index, and a
stable least-significant-byte radix sort orders those, skipping any byte every key shares. It
gives exactly the order a stable sort on `layer` then `y` gives (`sprite_order_tests.zig`
checks that against `std.mem.sort` on random sets, with `-0`, ties and every layer), so no
picture moves. A set already in order (a cached tilemap build) is still only checked. With
100,000 moving sprites the old comparison sort of the 96-byte entries took 17 % of a profile's
samples. The same pass walks the `Sprite` store's dense arrays (`World.componentsWith`) rather
than looking each sprite up, and asks the asset cache once for a run of sprites that share a
picture, a filter and a normal map, not three string-keyed lookups for each sprite. A
sprite's quad comes straight off its world matrix (`gpu/sprite_basis.zig`: rows 0 and 1 are
its scaled axes, row 3 its position), where it was decomposed into a rotation and rebuilt,
a quarter of the pass; `sprite_basis_tests.zig` holds the two to one answer, mirrored sprites
included. What is left of the pass at 100,000 is reading the entries in sorted order (they
sit in no order the cache can guess; it asks for each one sixteen ahead) and the sort itself.

**Textures.** `Sprite.texture` empty draws a plain white quad (tinted by `color`) — not a
special case, just `MaterialMaps.base_color` staying `null`, which already falls back to the
pipeline's existing 1×1 white (the same fallback an untextured `MeshRenderer` uses). A
`Tilemap` always needs a `tileset`; missing or unloadable, the whole tilemap is skipped
(logged once). Both go through `AssetCache` exactly like a `MeshRenderer`'s PNG material —
loaded on first use, remembered on failure, hot-reloaded when the file changes on disk.

**Filtering.** `filter` (`linear`/`nearest` on both components) picks which of two samplers
`assets/texture.zig`'s `MaterialContext` now carries (`sampler` for `linear`, `sampler_nearest`
for crisp pixel art); `AssetCache.materialGroup` gained a `Filter` parameter and its
memoization key grew from "the four texture views" to "the four views **and** the filter", so
the same texture bound `linear` (a `MeshRenderer`'s default) and `nearest` (a pixel-art
sprite) correctly costs two bind groups, not a shared, wrongly-filtered one. Every existing
`MeshRenderer`/particle call site passes `.linear` explicitly — behaviour for them is
unchanged.

**The tilemap text format.** `Tilemap.map` names a project-relative text file under `assets/`
(`assets/tilemap.zig`, core layer, no C deps — parsed by `AssetCache.tilemap`, cached and
hot-reloaded like a texture): one row per line, **top row first**, comma-separated tile
indices into the sheet (0-based, row-major over `columns`: `tile_col = index % columns`,
`tile_row = index / columns`), `-1` marks an empty cell. Every non-blank line must hold the
same number of values — a ragged file is `error.RaggedRow`, not a best-effort guess; blank
lines (including in the middle of the file) are skipped entirely, never counted as a row. See
`docs/PROJECT_FORMAT.md` → "Assets" for the authoritative copy and a worked example.
`Tilemap.width`/`height` are the map's *declared* size — informational (a script can read a
map's bounds with no file I/O); the renderer always draws exactly what `map` parses to.

**Limits and memoisation.** A map file is untrusted input that becomes geometry:
`assets/tilemap.zig` caps a map at `max_dimension` (4096) cells per axis
(`error.MapTooLarge`; a map past 256 × 256 cells streams — below) and a tile index at `-1..max_tile_index` (`error.TileIndexOutOfRange`
— `-2` and `999999` are rejected, never wrapped), carrying a `Diag` that names the row, the
column and the offending text. An index inside that range but outside the *sheet's* real
grid (which only the renderer knows, from the tileset's pixel size) draws an empty cell and
logs one warning — it used to wrap through `index % columns` and draw the wrong tile. Nor is
a tilemap rebuilt every frame: `collectSprites` memoises each `Tilemap` entity's built,
already-sorted entry list against a `TilemapSignature` (transform, grid and sheet
dimensions, columns, tile/cell size, layer, filter, bind group and `AssetCache.generation`
— a counter every invalidate/clear/setRoot bumps, so a hot reload rebuilds it and nothing
else does), prunes builds whose entity lost its `Tilemap`, and skips the frame's sort when
the concatenation is already ordered: 1 build for the first frame, still 1 after any number
of still frames (`gpu/sprite_render_tests.zig` counts them across a move, a reload and a
removal).

**Cost.** One headless-measured data point (RTX 4080 SUPER, 128×128, 120 timed frames,
readback included — the same caveat as every other cost number in this file): an empty scene
averages **0.90 ms/frame**; the same scene with 200 untextured sprites (one draw call, since
they all share the pipeline's white fallback) averages **1.24 ms/frame** — a **0.34 ms**
delta. Not a rigorous multi-configuration table like the particle one above (that would want
its own pass at textured/multi-draw-call scenes); a useful order-of-magnitude check that the
pass is cheap, not a budget.

### Streaming big tile maps

A 4096 × 4096 map is 16.7 million cells: built whole it would be 1.6 GB of entries and a
1.3 GB instance buffer uploaded every frame. So a map with more than
`tilemap_chunks.Options.stream_above_cells` cells (256 × 256) **streams**
(`assets/tilemap_chunks.zig`, core tier; `WorldRenderer.appendStreamedTilemap`):

- The map is cut into chunks of `chunk_cells` (32) a side, id'd row-major from its top-left.
- Every frame the camera's frustum (`Frustum.fromViewProj` of the very view-projection the
  frame draws with) is tested against the chunks by a quadtree walk over chunk rectangles —
  a rectangle wholly outside one plane is skipped at once, so the cost follows what is
  visible, not the map's size. A chunk's box is the world box of its cells through the
  entity's own placement (position, rotation, scale, `cell_size` — the construction
  `spriteWorldBasis` places each tile with), grown by half a cell.
- Visible chunks not yet built are built (the same `buildTilemapEntries` a whole map uses,
  over the chunk's cell range) and kept in a per-entity `Resident` set; the frame appends
  every visible chunk's entries **in ascending chunk id** and the pass's stable sort by
  `layer` then `y` does the rest. Chunks are dropped least-recently-drawn first beyond
  `max_resident_chunks` (256 × 1,024 tiles); a chunk drawn this frame is never dropped. A
  view that shows more than the budget draws the nearest chunks and warns once.
- Any change to the map's signature (a hot reload, the transform, the sheet) drops every kept
  chunk, exactly like the whole build's memo; a map that loses its `Tilemap` is pruned.

**It is exact.** A tile's instance is the same bytes whichever range built it, and the
order among tiles that can overlap is the same as a whole build's: two neighbours on one row
tie on `y` and keep column order (ascending chunk ids walk a row left to right), any other
neighbours differ in `y`. Culling is conservative. So a streamed frame is **pixel-equal** to
the same map built whole — `assets/tilemap_stream_render_tests.zig` compares them under an
orthographic view, a zoomed-out view of the whole map, a corner half off the map, a
perspective view tilted to the horizon and a rotated, scaled map; and compares three views of
a generated 4096 × 4096 map against a crop of it built whole, placed where those cells are.
(Shrinking the chunk boxes by two cells makes the tilted view differ by a pixel — the test
catches it.)

**Measured** (the same test, RTX 4080 SUPER, Debug, 192×108): a 35 MB map file is read and
parsed in ~1.9 s on the first frame (~3.5 s before the parser read a plain index without
`parseInt`, 2026-09-26; in the background in the editor and `zigame run`,
docs/ASSETS.md → "Loading in the background"); then 45 frames touring the corners, the middle
and a 40-frame pan take at most **12 ms** and **~5 ms** on average, keeping at most 53 chunks
(43,412 entries, ~4 MB) and drawing at most 4,916 instances — against 16.7 million entries
(~1.5 GB) for a whole build. The parsed grid itself is 64 MB of `i32` indices, held once per
map file.

### What is left

Auto-tiling looks at a cell's four side neighbours only (`Tilemap.auto_tile`, sixteen tiles
from `auto_base`): no corner variants (a 47-tile blob set). Clips and collision are not on
this list: `SpriteAnimator` plays named clips of a sheet (first frame, count, fps, loop) and
emits `clip_end` when one ends, and `Tilemap.solid` makes cells colliders, merged into as few
boxes as cover them (docs/PHYSICS.md → "Tile colliders").

### 2D lighting

A `Light2D` (`components/light2d.zig`) lights sprites and tile maps; 3D meshes, particles and
decals never see it. **A scene with no `Light2D` draws its sprites exactly as before** —
flat, the texture times the tint (the sprite shader's `Lights2D` uniform is all zero, and the
shader returns the colour it had before the branch). The first one switches 2D lighting on
for the whole scene: every sprite is then lit by the sum of the `ambient` lights plus the pool
of every `point` light near it, so a scene with only point lights is dark between them — a
night with torches.

| `Light2D` field | Default | What |
| --- | --- | --- |
| `kind` | `point` | `point` at the entity, or `ambient` — the same light on every sprite |
| `color` / `intensity` | white / 1 | linear light |
| `radius` | 5 | metres a point light reaches: `pool = saturate(1 − d / radius) ^ falloff` |
| `falloff` | 2 | 1 linear, 2 softer at the rim, higher a tighter pool |
| `height` | 1 | metres off the sprite's plane toward the viewer: how steeply the light rakes a normal map |

A `SpriteLighting` (`components/sprite_lighting.zig`) beside a `Sprite` or a `Tilemap` says how
it takes those lights: `normal_map` (a tangent-space PNG laid out like the sprite's texture —
same sheet, same frames; for a tile map a second tileset in the tileset's layout — red right,
green UP the picture, blue out), `normal_strength` (0 flat … 1 as painted … 2), and `lit`
(off: the sprite ignores every light, a glowing sign or a sprite used as UI in the world).
Without one a sprite is lit flat.

**How it is drawn.** `WorldRenderer.collectLights2D` sums the ambient lights and keeps the
`sprite_pipeline.max_lights_2d` (16) point lights nearest the camera in the sprite pipeline's
group-2 uniform (`Lights2D`, 800 bytes, asserted). Each `SpriteInstance` carries its switches in
the two spare lanes of its basis (`right.w` = ignores the lights, `up.w` = normal strength —
`withLighting`), and the normal map is bound in the material layout's normal slot (the flat 1×1
fallback otherwise), uploaded linear because it holds numbers. The vertex stage passes the
picture's frame — its `right` and `up`, mirrored by a flipped sheet's negative UV scale, and
their cross product — and the fragment bends the normal by the map. A flat sprite takes each
pool alone; a normal-mapped one also by `max(0, N · L)` toward the light lifted `height` metres
off the plane. A tile map bakes its `SpriteLighting` into every cell and into its build
signature, so changing it rebuilds the map once.

Measured (`gpu/sprite_light_render_tests.zig`, a white 8 × 2 m sprite under an orthographic
camera): a point light at the left edge reaching 3 m with falloff 1 reads **231** beside it,
**110** 2 m away and **0** past its radius (all **255** before 2D lighting existed); an ambient
light of 0.25 reads **136** (0.25^(1/2.2) of white); `lit = false` changes **0 bytes**; a normal
map whose left half faces left and right half faces right, under a light raking in from the
right, reads **0** on the left half and **247** on the right, where the flat sprite reads 255 on
both. The `top_down_2d` template's hash-pinned frame (no `Light2D`) did not move. `zigame check`
names a missing normal map, a `SpriteLighting` with no `Sprite`/`Tilemap`, and a normal map in a
scene that has no `Light2D` to show it.

**Cost:** one uniform write per frame with sprites; per sprite pixel, one more texture sample
and, when lit, a loop over the point lights. **Left:** no 2D shadows (a wall sprite does not
block a torch — occluders need a shadow pass of their own), 16 point lights per frame (the
nearest), no light cookies or spot/cone shapes, and particles are not lit by 2D lights.

## Environment

An `Environment` component (`components/environment.zig`, one per scene)
is the world around the scene: a **sky** (a colour, a zenith/horizon/ground gradient, or a
Radiance `.hdr` panorama), the **light that sky throws** on every surface (image-based
lighting, so a metal crate reflects the sky instead of reading flat grey), **fog**, and the
sun's **shadow quality**. The file format and `check` rules are docs/PROJECT_FORMAT.md →
"Environment"; this is how it is drawn. With several scenes loaded the one drawn is the
base scene's — the lowest id, `environment.owner` — and a level's only when the base has
none (`gpu/scene_environment_render_tests.zig` measures the sky strip both ways).

**A scene with no `Environment` looks as it did before the component existed.** The shaders receive an all-zero `EnvUniforms` block and keep every
pre-Environment path: the flat `scene.ambient` term, the clear colour behind the scene, no
fog, the 4096² tent-filtered sun shadow. `gpu/environment_render_tests.zig` holds five such
scenes (every material path, post-processing, particles, two templates) to their recorded
pictures on every GPU, and checks that an `Environment` added and taken away again leaves the
frame byte for byte as it was.

⚠ **The renderer reads the `Environment` from the world every frame** — never keep it as
renderer state. Presets are writes through
`set_environment`, never a stored mode ("Sun presets" below).

### The frame, with an Environment

```
render(world, camera, target)
  environment = the lowest-id Environment, or null
  ensureSunShadowSize(shadow_quality)        1024 / 2048 / 4096, rebuilt only on a change
  EnvironmentMaps.pump()                     upload an HDRI build that landed (editor, `zigame run`)
  EnvironmentMaps.prepare(environment)       CPU IBL build, cached by the sky's description;
                                             a new HDRI queued on the sky's worker there
  uploadEnvironment(pack(environment))       976 bytes, group 0 binding 8, every frame
  main pass: the opaque meshes, the sky triangle where none was drawn, then what is
                                             translucent
  sprites, particles: fog in the fragment shader
  post-processing, overlay: unchanged
```

**The sky pass** (`shaders/sky.wgsl`) is one full-screen triangle at the far plane's depth,
drawn in the main pass after the last opaque mesh and before the first translucent one, with
depth compare LessEqual and the depth write off — so it lands only where no mesh is, and glass
still has it behind. Drawn first, as it was, every sky pixel under a mesh was shaded and
painted over: at 3840x2160 on a Radeon 8060S the main pass went from 0.90 to 0.69 ms in
Seedworld, 2.64 to 2.21 in Swarmfall, 2.42 to 2.16 in Knockabout and 1.76 to 1.58 in
`sandbox3d`; Mushroom Forest and Sky Climb did not change, and no picture did
(`gpu/passes_tests.zig` counts the pixels). A pixel's
direction is the camera ray between the near and far planes through
`EnvUniforms.inv_view_proj` (right for an orthographic camera too). `fs_sky` tone-maps and
gamma-encodes exactly as `pbr.wgsl`'s `fs_main` does a lit pixel; `fs_sky_hdr` writes
linear radiance into the post-processing intermediate, so the HDR clear-colour inversion is
never involved when there is a sky. With `PostProcess{}` on, the sky and a reflection agree
with the plain path within 3/255 (measured: identical).

**Colours are linear radiance, tone-mapped with the scene.** The gradient is
`horizon + (zenith_or_ground − horizon) × sqrt(|y|)` — `environment/sky.zig`'s
`Gradient.at` and `shaders/environment.wgsl`'s `sky_gradient` line for line — so the sky a
metal sphere reflects is the sky behind it. The test checks eight pixels of a level view
against the CPU twin and the straight-up pixel against the zenith, each within 3/255
(measured: exact).

### Image-based lighting: the split sum, built on the CPU

`pbr.wgsl`'s ambient term becomes, when the scene has an `Environment`:

```
F        = fresnel_schlick_roughness(N·V, F0, roughness)
diffuse  = (1 − F)(1 − metallic) · albedo · sh_irradiance(N) · ambient_intensity
specular = prefiltered(reflect(−V, N), roughness) · (F · A + B) · reflection_intensity
ambient  = (diffuse + specular) · ao
```

Three inputs, all built by `environment/ibl.zig` on the CPU and uploaded by
`gpu/environment_maps.zig` as `RGBA16Float`:

| Map | What | Size |
| --- | --- | --- |
| prefiltered sky (`env_specular`, binding 9) | equirectangular, level *i* = the sky convolved with a GGX lobe of roughness *i*/5; filtered importance sampling (each sample reads the source mip whose texel matches its solid angle) | 256×128, 6 mips |
| irradiance (`EnvUniforms.sh`) | nine SH coefficients, cosine-convolved and ÷ π | 9 × vec4 |
| BRDF table (`env_brdf_lut`, binding 11) | `F0 × A + B` per (N·V, roughness) | 32×32, once per renderer |
| HDRI background (`env_background`, binding 10) | the panorama, box-filtered while it decodes | ≤ 2048 wide |

**Why the CPU.** Every number is then a `zig build test` unit test with no device
(`ibl_tests.zig`: a uniform sky stays uniform at every roughness, each level blurs the last,
a half-lit sphere's irradiance is the cosine integral, the BRDF table's end points). And a
colour or gradient sky is the same in every compass direction, so the builder convolves
**one texel per row** and copies it across — a few hundred importance-sampled directions in
all. Only a new HDRI pays the full 2-D convolution, once per file.

**The cache** keys on what the maps were built from, never on the whole component: a
colour/gradient sky on its three colours before `sky_intensity`, an HDRI on its path plus a
counter `WorldRenderer.invalidateAsset` bumps when that file changes on disk (the project
watcher's hook — a hot-reloaded `.hdr` relights the scene). Dimming the sky, turning the
panorama (`hdri_rotation` rotates the lookup direction in the shader), fog and shadow
quality rebuild nothing. `EnvironmentMaps.builds` counts rebuilds and the cache test
asserts every case. **The pipeline rebinds by build generation, not by view pointer** — see
"Traps".

**An HDRI builds in the background where assets do** (docs/ASSETS.md → "Loading in the
background"). In the editor's preview and `zigame run`'s window a new or changed HDRI is
queued on **a worker of the sky's own** (`assets/sky_build.zig`'s `Background`): the file
read, the Radiance decode and the full convolution all run there — 0.24 s in Debug for a
512×256 file, seconds for a big one, and the asset loader's single worker would hold every
model and texture behind it — and `EnvironmentMaps.pump`, first thing every `WorldRenderer.render`,
takes the maps when they land; the frame's `prepare` uploads them right before the bind (see
"Traps": the old maps live until the next frame). **No frame waits on the file.** Meanwhile the frame draws
the sky's **own gradient** — its colours, lighting and all: byte for byte the frame of an
HDRI that cannot load — or, on a hot reload of the file already on screen, **the old sky**
until the new one lands, as a reloaded texture does (`sky_build.whileLoading`). A sky
changed while one builds throws that build away; it never lands over the new one.

**Synchronous everywhere else, and in every readback.** Tests, `zigame screenshot`, `bench`,
replays and the web build run the same `sky_build.build` inline, so a synchronous frame is
the frame from before this existed (the five pinned hashes and every HDRI test are
unchanged); the switch is the asset cache's own (`AssetCache.loading`), so the readback's
`resolveEverything` also finishes a build on its way before the picture — a screenshot never
shows the fallback. The sky is not world state: the digest never depends on when the maps
landed. `gpu/environment_async_render_tests.zig` holds all of it with a slow disk (the
cache's `reader`, which the sky reads through too): three frames render while no read has
completed, the frame then equals a synchronous render, a hot reload keeps the old
picture, a readback finishes the build, a changed sky discards it, and ten frames
digest the same whether the maps landed on frame 0 or frame 5.

**Cost.** Built in Debug on a test machine: a gradient sky's maps **13.8 ms**, a
512×256 HDRI **209 ms**, the BRDF table **11.6 ms** (once). Per frame at 1280×720, render +
readback, best of 20 (RTX 4080 SUPER, the `materialScene` of the render tests: nine
meshes, a point light, a sprite): **2.174 ms without an Environment, 2.323 ms with a
gradient sky + IBL + exponential height fog — 0.15 ms** for the sky pass, the IBL term and
the fog together.

### Fog

`fog_factor` (`shaders/environment.wgsl`, mirrored by `environment/uniforms.zig`'s
`fogFactor` for the tests) is `(d − start) / (end − start)` for linear fog and
`1 − exp(−density · d · h)` for exponential, where `h` is the analytic average of
`exp(−falloff · (y − fog_height))` along the ray (1 when `fog_height_falloff` is 0). The
exponents are clamped to ±30 so a camera far below the fog's base cannot reach `0 × inf`.
`d` is metres from the eye; before an orthographic camera it is how deep the point lies in the picture
(`env_from_eye`), and so it is in the sky's own haze: the fog lies in bands across an isometric picture.

It is applied in **every pass that draws into the scene**, each in the colour space that
pass lives in:

| Pass | How |
| --- | --- |
| lit meshes (opaque and translucent) | mixed into the radiance before ACES, so it matches a sky of the fog's colour |
| unlit meshes, sprites, alpha particles | never tone-mapped, so mixed toward `aces(fog_color)` — the colour a lit surface shows in full fog |
| additive particles | faded out (`alpha × (1 − fog)`) instead: adding the fog colour would brighten a foggy frame (`fs_additive`) |
| HDR (post-processing on) | mixed into the linear colour for everything; the composite tone-maps once |
| the sky | not fogged — a fog colour equal to the horizon melts the distance into it |

Measured through the renderer: white cubes at 5, 20 and 60 m in red exponential fog
(0.05/m) read 213,197,197 → 222,168,168 → 227,113,113 against a full-fog 228,99,99; a white
sprite and a white particle cloud 90 % into blue linear fog both read 124,124,230 — the
same number, which is the "consistently" in the roadmap.

### The full sky

`atmosphere_model: full` works the `atmosphere` sky out with light that scattered many times
(after S. Hillaire, *A Scalable and Production Ready Sky and Atmosphere Rendering Technique*,
2020). `simple` is the default and what a scene had before.

| Field | Default | What it does |
| --- | --- | --- |
| `atmosphere_model` | `simple` | `full` turns all of this on |
| `aerial_perspective` | 1 | how strong the haze in front of far things is; 0 none |
| `sun_size` | 0.53 | degrees across the sun and the moon |
| `moon_phase` | 0.5 | how much of a day the moon stands behind the sun: 0 new, 0.25 half, 0.5 full, 0.75 half |
| `moon_intensity` | 1 | the moonlight and the moon's face |
| `stars` | 1 | how bright the stars are |

The sun's height alone makes the day: dawn, noon, dusk and night follow from `time_of_day` and
`sun_tilt`. The sun's disc goes dim and red as it sets. The exposure does
not follow the eye, so a sun just under the horizon is made up to eight times as bright: a dusk
with colours in it and not a black one. The first directional light is the sun
while it is up and the moon after, through the same air, so shadows, `air` and the ground agree
with the sky. Far ground goes blue by the light between it and the camera. Over a `Planet` the
same sky goes from the ground to space, where the planet has its lit rim.

**How it is drawn.** `environment/sky_model.zig` builds two tables on the processor when the
air's shape changes: how much light a way through the air lets pass (128 × 32) and what light
that bounced again adds (32 × 32). Each frame two small compute passes (`shaders/sky_tables.wgsl`)
fill a picture of the sky around the camera, finer near the horizon (160 × 90), and the haze in
the view (32 × 32 × 32). They lie under the air's slices in the one atlas that every shader has
bound, so the sky, the haze and the fog cost one texture between them. The way a pixel looks comes
out of a matrix without the camera's place (`uniforms.skyProjection`), here and behind `air`, so
the sun and the stars are as sharp far from zero as at zero. The other skies keep the whole matrix,
which is wrong by 0.1° half a kilometre out and by up to a degree at five. What cannot have the
tables draws the simple sky. A dark sky has fewer than a level of the screen between one pixel
and the next, so with the full sky or `air` on, half a level of still noise at the last step to
8 bits keeps bands out of it.

**The light follows it.** The light from all around and the reflections are built from the same
model when the sun has moved a step, on the worker in a window and at once in a screenshot, and
each frame scales what is there by how bright the sky is now, so an evening dims without a
step. A sun that jumps more than two degrees between two frames is waited for, in a window too. A reflection probe that sees the sky is taken again for each degree of sun, one face a
frame in a window.

### Air that light shines through

`Environment.air` fills the scene with fog that is lit: the sun comes through a church window
in shafts, a street lamp stands in a cone, a torch lights the haze of a cave. Off is the
default, and then there is no pass, no pipeline and no texture (`gpu/air_render_tests.zig`).

| Field | What it does |
| --- | --- |
| `air_density` | fog per metre at and below `air_height`: 0.02 hides things about 150 m away |
| `air_height`, `air_height_falloff` | above this height the fog thins, by this much a metre (0: never) |
| `air_color` | what the fog scatters; white keeps the colour of the light |
| `air_anisotropy` | how much brighter the fog is when one looks toward the light, 0 even to 0.9 |
| `air_light`, `air_ambient` | how much of the lights, and of the light from all around, it catches |
| `air_noise`, `air_noise_size`, `air_wind` | how uneven it is, in lumps this wide, which this wind carries, and the `Weather`'s with it; a `FloatingOrigin` that moves leaves every lump where it is over the land |
| `air_distance` | how far lights and shadows are worked out in it; past it the same fog goes on, lit by the sky and the first directional light (a second one lights only the fog before it) |

**A `FogVolume`** is a box or a ball of fog of its own: haze under one lamp, mist over a pond.
Its `Transform` places, turns and scales it; `density` below 0 takes the scene's fog away (the
clear inside of a house). `softness` is how far in from the edge it fades. The 128 nearest are
drawn. It needs `air` on; with `air_density` 0 only the volumes hold fog.

**How it is drawn** (`gpu/air.zig`, `shaders/air.wgsl`, `shaders/air_sum.wgsl`). The view is cut
into cells, thin near the camera and thick far away. Between the shadow passes and the main pass,
`air_light` works out for every cell how much fog is in it and what light reaches it (the sun
through its cascades, every clustered light through its shadow map, and the light from all around:
the sky's, or with "Bounced light" on what its probes know there, `probe_mean`), and
`air_sum` adds the cells up from the camera outward into an atlas: for each slice, the light the
air sends and the share of what is behind that shows. Every shader that draws into the scene
looks its own point up there (`air_over` in `environment.wgsl`), so glass, particles, sprites,
decals, outlines and the sky stand in the same fog as the walls. The atlas takes the place of
the HDRI background in the scene's group (binding 10), because the lit shader is at WebGPU's 16
textures; the sky pass finds the panorama in a group of its own meanwhile. Where a cell stands comes
from the camera's own rays (`Rays` in `environment/air.zig`), never from a point of the far plane:
with planes at 0.1 and 60,000 m 32 bits place that a tenth off, another tenth at each turn of the
camera, and the fog would swim.

**Shafts thinner than a cell** (`gpu/air_blocks.zig`, `shaders/air_blocks.wgsl`, `air_sheet.wgsl`,
`air_sun.wgsl`), with `air_quality` at `high`. A cell is long, and mostly wider than the gap between two boards.
A few points of it that say lit or dark miss a thin shaft by chance, every cell in its own way, and the picture
shows pale smears. So a cell asks how much of it the sun reaches, and it asks blocks of the sun's map: a block
says which share of its texels lies in front, how deep that is, and how deep what is behind lies. Most cells are
lit or dark all through, and four blocks wide enough to hold all of one say so at once. The others are cut along
their length into three to ten steps, more the longer the cell is for its width, and each step mixes four blocks
about a third as wide as the cell, in both halves of it: a camera that stands in the plane of a gap sees the shaft
edge-on, and steps through the cells' middles alone would miss it wherever it lies between two of them. The wider the
blocks, the nearer to the middle they are asked, or light would go into the dark beside a shaft.

Where the blocks can't say enough, a step asks the map itself, four texels each at three or four places of the
cell. That is where the cell is much smaller than the finest block (the camera stands in a shaft, or one map
reaches hundreds of metres and its texels are wide), and where a
block has more behind each other than two depths can tell: leaves, the boards of a wall, the ground.
Such a block keeps the two depths that leave the light most as it is, and one bit of it says that they are too
few. Nothing in all this is random, so a window and a screenshot see the same shafts.

**Cells that nobody sees** ask one point of the map and no block (`gpu/air_seen.zig`, `shaders/air_seen.wgsl`): those
behind the large still things of the picture, in a hall half of all. Only what this very frame draws counts. Before
anything else of it is drawn, the few meshes that cover the most of its picture have their depth drawn ("What hides
what"), with the main pass's own matrix and a hair behind where they are. `air_seen` takes the farthest of that depth in
each column of cells, `air_around` that of the columns beside it as well, whose air a pixel mixes with its own, and a
cell is spared when it ends farther away than that: a wall is not shown the light of the cell it stands in. **No frame
before is asked**, so nothing that moves, comes or goes can show a cell that was spared, nor can the camera, however
fast it goes, and the first frame of a view and a picture by itself spare as many as any other. A few pixels of a
street in thick fog differ by 1 of 255 all the same (`world_occlusion_render_tests.zig` holds them to that). A new kind of draw needs
to tell nothing. Nor is what such a cell showed remembered: should a lamp reach it in the next frame, it counts there as
one nobody has seen (`UNKNOWN` in `air_sum.wgsl`).

What is not among those few hides nothing here: a figure with a skin, a crowd, cloth, what is cut out or clear, small
things. The cells behind it ask for all of themselves up to the next wall. Where nothing in the picture is worth hiding
behind, every cell does.

The `air_blocks` pass makes the blocks after the shadow passes, at five sizes, each twice as wide as the one before, and
only where something in the map changed: most often nowhere, also beside a live mirror, whose own view is drawn over the
map in every frame but not over the blocks (`Maps.told_blocks`). It makes them in tiles of 16 by 16, and of a crowd just
those in which one of them stands or stood a frame ago, each once, in one dispatch. While the sun turns the whole map is
another in every frame, and the pass makes a quarter of it in each (`gpu/air_block_turns.zig`), so no block is older
than three frames. Of all these it makes only the tiles that lie under the view (`gpu/air_asked.zig`), a quarter of them
or so: a map holds far more, all that may throw a shadow into it and what the camera sees when it turns. What is left
out is made in the frame in which the view first reaches it. What moves, a door or somebody who walks, has its blocks
made at once all the same, and while the sun turns so has what lies between people who walk close together. Every new
map begins somewhere else in the world, but the sheet of blocks keeps each place where it was, and a cell asks a quarter
that waits where that quarter's own map had it: a shaft stays at its gap, at most three frames late, and nothing shows
where two quarters meet. All of them are made at once in a view's first frame, in a picture by itself, and when a
waiting quarter would lie more than a cell from its place: a sun that is set anew, a camera that jumps.

There are 512 blocks along a layer, and twice as many in the first cascade, where the smallest cells are: 10.5 MB
with four cascades. They are there only while the scene has `air` at `high` and a sun with a shadow, in a window no
wider than about 17 to 9: cells of a wider one are wide and low, and a block as wide as it is high misses a shaft in
half of one. `low` and `medium` have none, because making them costs more than all of a coarser fog. There, and where
a map can't be cut (less than 256 texels, or more than 16 to a block), a cell asks the map at its two points a frame,
and light through a gap narrower than a cell stays a pale smear. `auto` shows that too without a graphics card of its
own. The light pass of such a fog has none of the blocks' part in it (`point_source` in `gpu/air.zig`), so it is
compiled as fast as if there were none.

**A window doesn't wait for the blocks' two passes** (`gpu/air_behind.zig`), for Direct3D 12's FXC (see "Traps") takes
two to four seconds of a processor for them. A worker makes them, one after the other, and until both are there the fog
is drawn as in a very wide window. So it is when fog begins in a running game, on any driver; the worker starts when the
first frame with fog is drawn, which has what it needs itself to make. A scene that begins with fog has them made
beside all else before its first picture; where the driver compiles slowly (`Adapter.compilesSlowly`) that picture
comes without them. A picture that is read back, a test and a measurement wait for them.

What thin shafts cost was measured at 1920 × 1080 on an Apple M5, whose graphics are built into the processor, and on no
card of its own: milliseconds a frame more than the same fog took before it had them (1.2 to 2.3). The machine was
not idle, so every round was brought to one clock by a pass that is the same in all, and still single rounds lay up to a
millisecond apart. These are the middle of ten. The second column is what it would be if every cell asked for all of
itself.

| | More a frame | With no cell spared |
|---|---:|---:|
| A hall with many thin shafts | 0.6 | 1.9 |
| The hall while the sun turns by 3 degrees a second | 0.8 | 2.0 |
| The hall with 200 people who walk, and a sun that turns so | 1.2 | 2.6 |
| A barn beside a live mirror, and a sun that turns so | 0.1 | 0.8 |
| A camera that runs past a row of pillars at 6 metres a second | 0.1 | 2.2 |
| Open land, its ground one mesh, and a sun that turns so | 1.8 | 2.8 |
| Open land of voxels, and a sun that turns so | 1.5 | 2.3 |
| A crowd that walks all round the camera, and a sun that turns so | 2.2 | 5.1 |

Land and crowds are the dearest, for little there is large and still enough to hide much behind. The depth that is drawn
first costs 0.07 to 0.14 of this, also where it hides little, and nothing more where the frame draws it for its meshes
anyway: here that was the crowd all round the camera alone. `low` and `medium` pay none of this, for they have neither
the blocks nor that depth.

Under a sun that takes ten times as long the blocks of the hall cost half as much, 0.13 ms in place of 0.28, and with
people in it a little less, for theirs are made anew in every frame.

**Nothing shines through a wall.** A surface somewhere in a slice sees the slices before it as
they are, and its own as if it went on like the one before: what lights that slice may stand
behind the surface. Of the first slice only the nearest part is looked at. A long wall seen at
a flat angle still shares cells with what is outside, a line of a few pixels at its far end.

**Steady without trails.** Each frame looks at two other points of every cell, each cell in an
order of its own, and keeps what the frames before found at the same place in the world: the
last ten or so while the camera moves, up to 48 the longer it rests. While `bounced_light` comes in, goes or
becomes another one it is ten as well, so nothing of the light before stays in the air. That is held to what the
cells around it, and those in front, say now: a lamp that goes out leaves nothing behind. At `high`, where only
the sun and the sky light plain fog (no lamp near, no `FogVolume`, no lumps of `air_noise`), nothing is left to
chance and nothing is kept: a cell knows how much fog is in all of it, also in a mist that ends within a metre,
and which share of it the sun reaches. Such a cell looks at none of the cells around it and not at the frame before, which
halves what `air_sum` costs. A shaft of sunlight that moves has no trail there, and a door that opens shows at once.

Everywhere else, behind a mesh that moves (a door, seen from the sun or a lamp) and for a third of a second or two after, it is the
last ten as well, so the shaft of an opened door is there at once (`gpu/air_moves.zig`). Only the cells between which
and a light its box stands change. Every cell asks about eight pairs of a mesh and a light at most, those that cover
the most light: a mesh that has just set out comes before others, and its second light after theirs, so a door keeps its
place among people who walk and beside a car between many lamps. What finds no room is remembered as if it stood still.

A few frames are grainier than many, so this is for light that comes and goes. A mill out of sight, the sun of a long
day and a torch that flickers leave the air as still as it was. What moves for two seconds without leaving the place it
began in (a fan, the arm of a crane), or sets out a fourth time without three seconds of rest in between (a machine that
stops and goes), counts as standing still until it has rested that long, whatever the camera does meanwhile and however
often an online game rolls back. So a door that is opened and closed again and again with short pauses is as slow in the
fog as it would be without all this, and quick again after three seconds of rest. In a game that rolls back every second
frame or more often nobody can tell what moved, and every door is that slow. Skins, cloth and crowds don't count,
nor does glass that lets light in.

The history belongs to a view the host names (`WorldRenderer.air_view`; three are kept), never to
the texture it is drawn into, which a window's swapchain changes every frame. A screenshot has a
place of its own, with no history (it never reads one), and so have the captures of reflection
probes, so neither changes anything in the window. A scene that turns `air` or its full sky off gives what it held for them back in the next
frame, of every view. After a cut (another world, a camera that jumps, a clock that runs back) and in a
picture taken by itself, a cell takes several samples at once instead.

**`rendering.air_quality`** in `project.json` (Settings → Rendering → Air quality, or `zigame rendering
<dir> set '{"air_quality":"high"}'`): `low` 80 × 45 cells in 32 slices, `medium` 128 × 72 in 48, `high`
160 × 90 in 64, `auto` (the default) high on a graphics card of its own and low on one inside
the processor and in the browser. When the card refuses a texture the air turns itself off with
one line in the log, and the scene draws without it.

### Weather

A `Weather` component is state of the game, not a picture: `environment/weather.zig` moves it in the
tick, while the game plays, from its `seed` and nothing of the computer. It is in the digest and in the
scene a save writes, and every field the next step needs is one of the component's. A saved game has it when
its entity has a `Persist`, and then goes on from the middle of a change; without one the weather is what it
was when the game was loaded. In a match with state sync, its entity needs a `Replicated`
whose `fields` name `Weather`. One a scene; the lowest entity id counts.

- **To change it, write `kind`.** All of it, cover, rain, fog, wind, goes there in a straight line over
  `blend_seconds`, from wherever it is: a storm called off half way never jumps. `intensity` and `wind`
  can be changed the same way. A scene begins with its weather all there.
- **Its haze** (`environment/haze.zig`) is grey in rain and snow, thick in `fog`, yellow in a `sandstorm`. In a
  scene with `air` it is more of that air, and lamps stand in it with their shafts; else it is fog over the
  scene's own, in the colour of the light around, and the sky and the clouds fade behind it as the land does.
- **What it leaves:** `wetness` (0 dry, 1 soaked) rises in under a minute of rain and falls in about
  four; `snow_depth` is metres, and 0.15 covers the ground ("Wet and snowed-on ground" says how they look). Where the `climate` is `cold` the snow stays,
  else it melts into wet ground when it stops.
- **By itself:** with `changes_minutes` it turns into a kind that follows, clouds before rain and rain
  before a storm: the same ones at the same moments for one `seed`. `cold` snows in place of rain, `dry`
  has sandstorms. Told to change, it stays with that for a while first.

```lua
local weather = zigame.world.find("Weather")
weather:set("Weather", { kind = "storm" })
if weather:get("Weather").wetness > 0.5 then grip = 0.6 end
```

**The wind** (`environment/wind.zig`) is one function of a place, `weather.windOf(world).?.at(place)`:
the steady wind, and gusts some 40 m wide that travel over the land with it. Its state is how far the
gusts have come; when the floating origin moves the world it moves with it, so no gust jumps. It is made of additions, multiplications and integer hashes, never a sine, whose last
digit is not the same on every machine.

It blows on every `Cloth`, on top of the cloth's own `wind`, and carries particles that have `drag`, smoke and
leaves, on both simulations. An effect's smoke and sparks go with it as far as their file says, and its
flames lean (`drift`, docs/EFFECTS.md → "Forces"). What a `TerrainScatter` grows leans and sways with it ("What grows
on the ground"). On the component, or the rule, `weather_wind` is the share it takes: 0 is indoors.

**Setting it:** `set_environment` with `{"weather": {"kind": "rain", "blend_seconds": 10}}`, `zigame weather
<dir> set rain --in 10`, or `/weather rain --in 10` in the chat.

### Clouds

A `Clouds` component is the clouds of the scene's sky, in an artist's words; nothing of the game reads it
and nothing of it is in the digest. Which clouds stand there in a frame is one function,
`environment/clouds.zig` `of(world, seconds)`:

- **With a `Weather`,** `Clouds` is what a clear sky looks like. The weather's cover closes the sky over it
  in a straight line with the change, hangs lower where it rains and stands higher in a storm, and leaves
  what the component says as it was. A scene with a `Weather` and no `Clouds` begins with an empty sky.
- **They drift** with the `Weather`'s wind, which is state of the game: whoever joins late sees the same
  sky. Without one they go by their own `wind` and the clock. The pattern comes again after 32.8 km, and
  stays over the same land when the floating origin moves.
- No cover and no `high_clouds` is no clouds, and neither is a scene without an `Environment` or one
  under an `hdri` sky: then there is no pass, no pipeline, no texture and no memory
  (`gpu/clouds_render_tests.zig`), and what they held is given back in the frame that has none.

**Where they stand** is one function too, in the shaders (`env_cloud_cover` in `environment.wgsl`) and on
the processor (`environment/cloud_cover.zig`): noise of four sizes, from 8 km to 512 m, over a threshold
that `coverage` sets. Around a `Planet` the pattern goes round it, smaller on one of less than 20 km.

**How they are drawn** (`gpu/clouds.zig`, `gpu/world_clouds.zig`). `cloud_noise` makes a cube of small
shapes once. `cloud_march` walks a ray through the layer for each texel of a picture smaller than the
scene's: at each step inside a cloud it looks four times toward the sun, adds the light that was scattered
one to four times, and the sky's, by how much cloud is over that place. The picture is laid over the sky
and the solid things in the main pass, behind the air, at the depth of the clouds: a tower before them
keeps its edge, a mountain behind them is hidden, and a camera flies into them and out over them.

- **A frame walks a quarter of the rays.** The others show what the frame before had, found again by how
  far those clouds are. After a cut, and in a screenshot, all are walked: that is the very picture a still
  window comes to rest at.
- **Their shadow** is no map: the light of a directional `Light` is dimmed, on every lit surface that
  receives shadows and in every cell of the air, by the cloud its ray meets (`env_cloud_shade`), whether
  or not the light casts. `shadow` says how much. Particles and sprites that are not lit do not have it.
- **A closed sky** lights the land itself: the light from all around and what water and metal mirror are the
  clouds' own (`cloud_cover.under`, as the walk through them draws them), a little brighter straight up and a
  quarter as bright under the horizon. So a puddle shows no blue under grey, and fresh snow is 0.8 of the sky
  overhead or more. It comes in with the cover squared, so a few clouds leave the light nearly as it is, and
  it is gone for a camera above them. The pictures of a `ReflectionProbe` show the clouds of the moment they
  were taken.
- **Far away** a step of the walk is longer than a small cloud, so each step reads the mean of what is
  around it. A layer that covers over 0.8 of the sky goes on down to the land in its own colour, wholly
  from 0.95 on; one with more gaps leaves the clear strip of the sky at the horizon.
- A thing that stands partly in a cloud is cut at the cloud's middle, not veiled by degrees.

**`rendering.cloud_quality`** in `project.json` (Settings → Rendering → Cloud quality, or `zigame rendering
<dir> set '{"cloud_quality":"medium"}'`):
`high` is a picture half as wide and high as the scene's and 96 samples a ray, `medium` a third and 64,
`low` a quarter and 32. `auto`, the default, is `high` on a graphics card of its own and `low` on one inside
the processor and in the browser. All three are walked: there is no painted dome. Milliseconds a frame at
1920x1080, the walk and then laying it over the picture, measured with the shaders by themselves:

| | `low` | `medium` | `high` |
|---|---|---|---|
| RTX 4080 SUPER, the walk | 0.06-0.09 | 0.10-0.19 | 0.20-0.54 |
| the graphics inside a desktop AMD processor, the walk | 1.7-2.8 | 4.2-9.1 | 9.9-28.5 |
| the same, laying it over | 1.3-1.8 | 1.5 | 1.7 |

On the card of its own laying it over takes 0.03. On graphics inside a processor `low` is 3.5 to 4.1 ms in
all: a quarter of a frame at 60 a second. A game for such machines that has no milliseconds to spare leaves
`Clouds` out, and then pays nothing.

### Rain, snow and sand

What the `Weather` lets fall is drawn around the camera, in a scene with an `Environment`. `environment/downfall.zig`
says how many drops, flakes and grains there are, how fast they fall and how they look; nothing of it is state.
While nothing falls there is no pass, no texture and no memory, and a scene without a `Weather` has no pipeline.

- **A drop is a function of the clock and the wind.** Each has its place in a box that goes on for ever, moved
  by how far its kind has fallen and by how far the `Weather`'s wind has come. So a screenshot shows what a
  window shows at that moment. It is as long as the way it goes past the camera, the camera's own way too, and
  one thinner than a pixel is a pixel thick and paler. A snowflake stays round however hard it blows, and a few
  large ones fall by the eye. Sand has light and dark grains, for its haze has the colour of sand already.
- **Nothing falls under a roof.** The map from above is a depth map of 96 by 96 metres around the camera (an orthographic one: "Wet and snowed-on ground"), seen
  straight down: a drop under what it holds is not drawn, nor one the wind would have had to bring through a
  wall; snow and sand whirl about behind one, and only a strip half as wide as the wall is high stays free. It is drawn again when the camera has left its middle (12 metres), or when a caster in it came, went or
  moved, or more of a `TerrainScatter` grew; while nothing moves it costs nothing. A mesh with an ink line, a
  shape that morphs, a `Planet` and a `TerrainVolume` count like any other; a cloth counts once its middle has
  gone a metre or two, so that a flag which waves has no map drawn for it. Nor has a face that talks: a shape
  counts from where it moves a point by a texel of the map (9 cm, 19 at the low setting). What casts a shadow is in
  it: meshes, terrain, trees that grow by rule, and the surface of a `Water`. It needs no light that casts. Where shadow maps are kept it is
  one more of their passes, drawn whole from the kept casters ("Kept shadow maps"), else a pass of its own.
- **Rain falls through characters and crowds.** A skinned body and the units of a `Crowd` are not in that map,
  because they would have it drawn anew every frame. An umbrella that is a mesh of its own does keep it
  off. Where a big body should shelter what is under it (a dragon, a whale), give it a box that casts a shadow;
  for people nothing is needed. To let the rain through a mesh, turn its
  `cast_shadows` off: then it throws no shadow either.
- **It is lit** by the sky, the sun where it reaches, and the lamps of its place through their shadow maps, the
  brighter the more a light stands behind it: rain at night is seen under its street lamp.
- **Splashes** stand where rain comes down, within 8 metres: a thin crown and a drop or two over it, no two
  alike and each over in a tenth of a second.
- **A picture smoothed or rebuilt over time, or drawn at another size than it is shown at** (`taa`, "Render scale"),
  gets them afterwards, whole and at the size it is shown at: a streak a pixel wide that is somewhere else in each
  frame is nothing a history can hold, and averaged out of a larger picture it would be thinner.
  The scene's depth hides them, by the drawn pixel, as it hides small particles. Depth of field and the
  painterly pass are done to the scene as a whole, so there the drops come before them: with the scene, where they
  count as a layer ("Motion vectors"), or with plain `taa` over the smoothed picture, before the blur.
- **Behind a pane** ("Glass") they are in the picture the pane bends, too.
- Over the top of the clouds nothing falls. Around a `Planet` it falls toward the ground there. A
  `ReflectionProbe` keeps no drop in its picture.
- **Limits.** On a small `Planet` what falls jumps every twelve metres the camera walks, for the way it
  falls turns with the ground under the map from above. A roof of glass that blends casts no shadow, so it rains through it: give a
  greenhouse a box that casts one. What falls between the eye and a pane is seen a second time, faint, in the
  picture behind the pane. That picture has the scene's own size and its history, so in one drawn smaller the
  drops behind a pane are softer than those beside it. A model whose own animation morphs it is in the map as
  it was when that was last drawn.

### Wet and snowed-on ground

What the `Weather` leaves (`wetness`, `snow_depth`) is on every lit surface, long after the last drop. A maker
does nothing for it. `env_weathered` in `pbr.wgsl` changes a surface's numbers before the light meets them:

- **Wet**, what soaks water up (rough, not metal) goes darker and deeper in colour, the most with the first water, and all
  of it smoother, as wet as it is.
  Walls get less of it than the ground.
- **Puddles** stand on flat ground (up to about 10 degrees) from a wetness of 0.35: first in its dents, a rut, a
  gutter, which the map from above shows, and where the material's occlusion is dark; then in patches, on about
  a third of it when it is soaked. Ground as rough as can be (a `roughness` from 0.92 to 1: grass, loose earth) holds less than
  half as much; for less still, turn its `Material.weather` down, which also keeps it lighter. Where a pixel
  sees more ground than a patch is wide, far off and at a low angle, all of it is evenly wet. They mirror the sky, the lamps, and with `ssr` in the camera's
  `PostProcess` the street. While it rains, drops draw rings in them near the camera;
  before an orthographic camera, wherever it stands, in a picture up to about 16 metres high.
- **Snow** lies on what faces up, thinner to 70 degrees and none past it, first in patches, whole at 0.15 m. It
  hides the material's colour, metal and layers, and the decals on it. It is flat: no raised snow, no footprints.
- **Under a roof it is dry and bare**, with a soft edge of a hand's breadth: the same map from above. From 33 to 39
  metres from the camera that fades: farther away everything counts as out in the open. An orthographic camera has the
  map around the middle of its picture instead, at the mean height of the meshes in it (those just outside count a little),
  and may stand as far off as it likes; where its picture shows more ground than those 33 metres to each side, the rest is out in the open.
- **Whose:** plain, toon and layered materials, those with depth, a second scale or `SurfaceWear` (what the
  sky leaves lies over the wear), lit decals, terrain with its ground materials, and custom shaders, which get
  it after their own `surface` and need know nothing of it. Skinned bodies and crowds get wet and gather no
  water and no snow. Not what blends (glass, water), and not what is `unlit`. Ground materials are not among
  what mirrors the screen.
- **`Material.weather`** says how much of it one material takes: 1 all, 0 none, for what stands under glass.

**What it costs.** A scene without a `Weather` is drawn by the pipelines it always had (`override LIT_WEATHER`);
one with it that is dry pays one test. A picture full of soaked street at 3840x2160 took 0.1 to 0.2 ms more on an
RTX 4080 SUPER. A processor's own graphics gets the plain form (`override LIT_WEATHER_PLAIN`: one read of the map,
no pattern): on one of two units, where the same picture without weather took about 10 ms at 1920x1080, it took
0.8 to 0.9 more, and the full form 3 to 4, for the shader needs more registers than there are. The map is copied into a buffer for the
lit shader when it is drawn (`env_rain_map`, group 0 binding 17; 4 MB, `low` 1), because its sixteen textures are
in use; without weather a buffer the group has anyway stands there. `environment/wet_ground.zig` has the numbers.

### Lightning

In a `storm` it strikes, about every five seconds somewhere within a few kilometres, the more the stronger the
storm is. **When and where belongs to the game** (`environment/lightning.zig`): a function of the `Weather`'s
`seed`, its ticks and the place on the land, the same on every machine of a match, in a replay and after a load,
with nothing to keep. All that strikes in one turn of two and a half seconds strikes together, so there are
never more than three flashes in a second. In a game that runs faster than life (`time.set_scale` over 1) it is
the weak, slow light of a player who takes no flashes, and weaker still.

- **It lights up** the clouds from inside, brightest around it, and with them the land, the haze, the rain and
  what shines in wet ground (`gpu/world_lightning.zig`). Two strikes in five send a bolt down to the ground, with
  branches; it is drawn with the rain, behind whatever stands before it.
- **The thunder** comes later by the distance over 343 metres a second (docs/AUDIO.md → "The weather").
- **For who takes no flashes** (the player's `flash` option, docs/CONTROLS.md) it is a weak light that grows for
  half a second and fades over one and a half. Only what is shown changes, never a strike.
- A scene that does not play shows none, and neither does a `ReflectionProbe`.

### What draws the weather

`gpu/world_downfall.zig` asks the weather, `gpu/downfall.zig` holds what is on the card. The passes are
`rain_map`, `rain_drops` (compute) and `rain`, one draw over the finished scene and before its screen effects.

**`rendering.weather_quality`** in `project.json` (Settings → Rendering → Rain and snow quality): `high` has
27,000 drops in the hardest rain, `medium` half,
`low` a quarter and a coarser map. Only `high` has puddles, rings and patches of snow; the others make wet ground
darker and smoother and snowed-on ground white. `auto`, the default, is `high` on a graphics card of its own, else `medium`.

### Lamps at dusk

`environment/daylight.zig` is the one place that knows whether the sun is up. A `NightLight` on a lamp's
entity dims the `Light` and the glow of the mesh there: off by day, itself by night.

- **When.** Once the sun is under `sun_below` degrees over the horizon, over the `fade` degrees after
  that, up to `spread` degrees later for each lamp, always the same for the same one. At 25° of tilt the
  sun sinks some 14° an hour. With `in_storms` a storm's dark counts as night.
- **Where the sun is.** Under an `atmosphere` sky, what its clock says; beside a `Planet`, over the
  lamp's own horizon, so night goes round it. Under any other sky it is the scene's first directional
  `Light`, and one no brighter than 0.6 is a moon: the `night` preset puts the lamps on.
- **Nothing is written.** The renderer multiplies as it draws, in the editor too; `Light.intensity` and
  `Material.emissive_strength` stay as they were made. A lamp that is off is no light at all, and costs
  none. No field is in the digest.

**`dawn` and `dusk`** are events of the game, under an `atmosphere` sky while it plays: at 6 and 18 o'clock
whatever the tilt, in the step after the clock passed, whoever moved it, `day_length` or a script. The
first step after a start says nothing. `zigame.on("dusk", fn)` hears them, and so does a reaction
`{"on": "custom", "event": "dusk", …}` on the entity with the `Environment`. A script that has to know
between the two reads `time_of_day`.

### Shadow quality

`shadow_quality` is the sun's map and filter: `low` a 1024² map read with **one**
hardware-filtered comparison, `medium` 2048² with the 3×3 tent, `high` 4096² with the 3×3
tent — the setting every scene without an Environment has. `ForwardPipeline.ensureSunShadowSize`
recreates the cascade map (destroy **and** release) and the scene bind group only when the
size changes; `buildShadowFrame` gets the live size, so the normal offset stays one texel
of whichever map is bound. The shader's single-tap branch is `EnvUniforms.lighting.w`.

### Sun presets

`noon`, `sunset` and `night` (`environment/presets.zig`) are writes, not modes: plain
numbers into the `Environment` (a gradient sky, its three colours, the fog colour, the three
intensities) and into the scene's first directional `Light` (a `Transform` rotation from an
elevation and an azimuth, a colour, an intensity). Measured on a white crate seen from the
front-left: noon lid 229,232,237 over side 205,211,219; sunset side 227,202,171 over lid
189,157,171 (the low sun from the left, orange); night lid 56,65,95 (a dim blue moon).

### The atmosphere sky

`sky: atmosphere` is the light a planet's air
scatters — blue overhead, pale at the horizon, warm toward a low sun, black past the top of
the air from orbit with a glowing limb — from one **single-scattering** model (Rayleigh and
Mie after Nishita: 16 samples along the view ray, 4 toward the sun from each), and a sun
placed by the hour.

| Field | Default | What it is |
|---|---|---|
| `time_of_day` | 12 | The hour that places the sun: 6 rises in +X, 12 is overhead at the top of the world (+Y), 18 sets in −X, 0 is under the world. |
| `day_length` | 0 | Seconds a whole day takes while playing; 0 holds the clock. |
| `sun_tilt` | 25 | Degrees the sun's path leans from straight overhead, toward +Z. |
| `sun_intensity` | 20 | How bright the sunlight the air scatters is. |
| `atmosphere_height` | 0 | Metres of air over the planet's ground; 0 is a tenth of its radius (60 km with no planet). |
| `atmosphere_density` | 1 | Thickens (above 1) or thins the air. |

- **The air wraps the scene's first `Planet`** (the lowest id): its ground is the planet's
  nominal radius at the planet's world position. A scene with no planet stands on an
  earth-sized one, 6,360 km across with 60 km of air, whose ground is y = 0, or as far below it
  as a `FloatingOrigin` has gone up: the sky stays as it was when the origin moves. ⚠ In a game
  from 1.0.0 the ground is y = 0 wherever the origin is until you turn `sky_follows_origin` on
  (docs/PROJECT_FORMAT.md → "Behaviour"). The scattering
  coefficients and scale heights are earth's scaled by 60 km over the air's thickness, so a
  24 m sky over a 240 m planet reads like earth's from its ground. On a small world a low sun
  crosses a few thicknesses of air rather than earth's forty, so a sunset is warm rather than
  crimson; `atmosphere_density` above 1 reddens it.
- **The day passes in the tick** (`atmosphere.advanceDay`, after the floating origin): the
  clock moves 24 hours every `day_length` seconds, `f32` arithmetic, part of the simulation
  and of the digest — the same on every peer. It is a field: a script reads the hour as
  `zigame.world.find("Sky"):get("Environment").time_of_day`.
- **The sun**: the renderer re-aims the scene's first directional light at the sun
  `time_of_day` places and colours it by the air between the camera and the sun, relative to
  the sun straight over the camera (so a noon sun keeps the light's own colour, a low one
  reddens it, and one behind the planet gives no light). Nothing is written to the `Light`:
  the scene file keeps what the person set. The sky pass draws the sun's disc (half a degree,
  dimmed by the air, hidden behind the planet).
- **The lighting**: the image-based lighting is built from the gradient the air shows at the
  camera (`Frame.gradientAt`: the zenith, the mean of four level directions, a quarter of the
  horizon for the ground), each colour rounded to a 64th of its power of two, so the maps are
  rebuilt as the sun moves by a noticeable step, not every frame. The night keeps a starlight
  floor (0.0015, 0.002, 0.005) so nothing is pitch black.
- **Where it runs**: `Frame.of` on the CPU at the top of every render (the camera over the
  planet, the sun), `uniforms.packAtmosphere` into four more `vec4`s of `EnvUniforms` (sky
  kind 3), and `environment.wgsl`'s `atmosphere_radiance`, the CPU's
  `Frame.radiance` line for line. Every other sky packs the same bytes as before and never
  reaches the new branch.

Measured by `gpu/atmosphere_render_tests.zig` (160 × 90, a camera 3 m over a 240 m planet
looking just above the horizon): the noon sky strip averages 0.254, 0.433, 0.651; midnight
0.027, 0.031, 0.051. From 1,160 m over the pole, space is 0.027, 0.031, 0.051 at the corners
and the sunlit air over the pole 0.419, 0.632, 0.805. With the renderer's atmosphere frame
left out, noon and midnight were the same gradient (0.474, 0.619, 0.791) and both tests
failed.

### What is left

A glossy surface mirrors the sky, or the probe holding it ("Reflection probes", next), and
what is on screen where the camera asks for it ("Screen-space reflections"). With neither, a
metal crate indoors mirrors the sky, and every surface has the light of all of it: nothing that stands
between keeps it away until `bounced_light` is on ("Bounced light"; `ssao` only darkens corners). Only the
atmosphere sky has a sun disc; no sky has clouds or weather, only the full sky hazes the ground itself, and
the atmosphere is single scattering only in the `simple` model. HDRIs are Radiance `.hdr` only (no `.exr`); one is a
first-class asset — kind `hdri`, `assets/skies/` — and dropping it on the picture (or
`zigame asset <dir> add sky.hdr --at 0,0,0`, `import_asset` with `at`) makes it the
scene's sky in one checkpoint (docs/ASSETS.md). `tools/zig build fixtures -- <dir>`
writes a 512×256 `sky.hdr` — a warm horizon under a blue zenith with a sun at 12° — to
try it with. Only the sun's cascade has a quality setting; point-light cube maps stay
512². A colour or gradient sky's maps are still built on the render thread when they
change (a few hundred samples: 13.8 ms in Debug); only an HDRI goes to the worker.

## Reflection probes

A `ReflectionProbe` (`components/reflection_probe.zig`) is a local reflection: what a camera
at the entity sees in every direction, captured and reflected — instead of the sky — by every
surface whose entity stands inside the probe's box. A metal crate indoors mirrors the room.

| Field | Default | What |
| --- | --- | --- |
| `size` | 10, 10, 10 | the box of influence in metres, centred on the entity (turned and scaled with it) |
| `intensity` | 1 | multiplies the reflection |
| `resolution` | 128 | pixels a side of each captured cube face (16..512) |
| `realtime` | off | capture every frame (six extra renders), not only when the probe changes |

**A probe is the sky, locally, and the shader does not change.** `pbr.wgsl` reflects the sky
through group 0's `env_specular` (binding 9) and `EnvUniforms` (binding 8). A probe owns a
panorama in exactly that layout — equirectangular, mip *i* the GGX lobe of roughness *i*/5,
laid out in the sky's frame (the scene HDRI's yaw) — and an `EnvUniforms` of its own; a draw
whose entity stands in the probe's box binds the probe's **variant of group 0**
(`ForwardPipeline.sceneBindGroupWith`: every binding the scene's has, but 8, 9 and 11), set per
draw in the main and translucent passes (`DrawCommand.scene_bind_group`; batching and the
translucent merge keep draws of different probes apart). With an `Environment` the probe's
uniforms are the scene's (fog, shadow filter, the sky's diffuse light) with the reflection
scale made the probe's; without one, image-based lighting is switched on for those draws alone,
with a uniform diffuse term equal to the flat 0.18 ambient everything else gets and the BRDF
table built for them (`EnvironmentMaps.brdfLutView`).

**The capture** (`gpu/reflection_probes.zig`) is six renders of the scene by the world renderer
itself, from the probe's position, one per cube face — the point-light shadow's face
directions and up vectors, 90° each — straight into the six layers of an RGBA8 cube, with no
post-processing, no overlay, and every draw reflecting the sky (a probe never sees its own
reflection). ⚠ Each face is `renderWithSettings` called recursively from inside the frame,
with `WorldRenderer.capturing` set (no probe capture, no probe groups, no post, no TAA jitter,
the view-frame counter held) — so nothing on the render path may assume one render per frame.
`Prefilter.run` then draws each mip of the RGBA16Float panorama from the cube
(`shaders/probe_prefilter.wgsl`: mip 0 a mirror, the rest 96 GGX importance samples of the
cube per texel), undoing the gamma and the ACES curve the faces were written with. All on the
GPU, no readback — so it runs in the browser build as it does natively. A probe is captured
the first time it is drawn and again only when its world matrix, its resolution or the sky's
yaw change, when a model, a texture or the sky's photo that was still being loaded is there (and
once more when the textures' larger levels are, if there is room for all of them), when the
shaders are there for the soft sun it was captured under ("Spikes"), when a GPU
error dropped part of the last capture, or when bounced light went on or off or has settled after
a change ("What a surface asks", below; `probe_captures_total` counts); `realtime` recaptures every
frame. The box a draw must stand in is tested at the entity's position; the smallest box holding it
wins.

Measured (`gpu/probe_render_tests.zig`): a mirror ball (metal, roughness 0) at the centre of a
6 m room of unlit walls — red +X, green −X, white ceiling, blue behind the camera — reads
**140, 140, 140** at its centre, sides and top without a probe (the flat ambient) and, with a
probe holding it, **0, 0, 255** at the centre (the wall behind the camera), **255, 0, 0** turned
right, **0, 255, 0** turned left and **255, 255, 255** turned up — the same four with an
`Environment`, where the ball read the sky (**170, 185, 200**) before. A wall red over green
reads red (**255, 30, 23**) over green (**15, 255, 3**) in it: the faces are stored upside
down and read turned over (`captured` in `shaders/probe_prefilter.wgsl`). Three still frames capture
once; moving the probe captures again; `realtime` captures every frame; removing the component
drops the capture. A scene without a probe renders as before (the five recorded
scenes did not move).

**Cost:** a capture is six renders at `resolution`² plus six prefilter passes (≈ 0.2 M GGX
samples at 128) — only on a frame that captures; per frame a probe costs one 800-byte uniform
write, and a draw inside it one extra `setBindGroup`. **Left:** no blending — an object
switches probes (or back to the sky) as its position crosses a box, and a big surface (a floor)
takes the one probe its entity's position is in; no parallax (box-projected) correction, so a
reflection is exact only near the probe's centre; the diffuse (ambient) light is not captured —
only the reflection; the capture reads the tone-mapped picture, so light brighter than the
curve can say is clipped (at 64); and moving objects are captured only by a `realtime` probe.

## Bounced light

Light that reaches a surface by way of another one: a room lit through its window, a white wall
that turns red beside a red one, a cave that gets darker the deeper it goes. It is one field of the
`Environment`, `bounced_light`: `off` (the default), `low`, `medium` or `high`. Nothing has to be
placed or baked, and the light follows what moves, opens and goes on.

Without it every surface has the light of the whole sky, indoors as well ("Image-based lighting"
above). With it a surface has the sky's light only where it sees the sky, and beside it what the
sun, the lamps, the sky and glowing materials light up around it, over as many bounces as it
takes. That is why a room gets darker when it goes on: the light it had was never there. Light
it through windows and with lamps, as a real one.

| | `low` | `medium` | `high` |
| --- | --- | --- | --- |
| Metres between the probes around the camera | 1 | 0.75 | 0.5 |
| How far they reach from it, to the sides | 58 m | 110 m | 90 m |
| … and up and down | 26 m | 51 m | 42 m |
| Rays a frame while the light changes | 32,768 | 65,536 | 131,072 |
| … and for a moment where it changes all at once | 131,072 | 196,608 | 262,144 |
| GPU memory, without the scene for the rays | 38 MB | 87 MB | 147 MB |
| … and for the picture of the light, 1920 × 1080 | 70 MB | 128 MB | 141 MB |
| … at 3840 × 2160 | 192 MB | 187 MB | 576 MB |
| … and what is kept of the picture before it, at either size | 12 and 27 MB | 27 MB | 29 and 116 MB |
| … and while something toon is drawn, 1920 × 1080 | 7 MB | 17 MB | 17 MB |

`medium` is the one to begin with. `low` is for a slow graphics card and for open landscapes, `high`
for rooms with much in them. It stands on the `Environment` because it takes the place of the
light that component's sky throws: a scene has one of the two.

- **Metal and glossy things** reflect the sky only where the sky comes in. Indoors they show the
  room's light instead, without a sharp picture: a `ReflectionProbe` or "Screen-space reflections"
  adds that, and a surface inside a probe's box takes the probe's as before.
- **Everything lit has it**: PBR, toon and layered materials, surfaces with depth or wear, lit decals,
  terrain, voxel ground, crowds, skinned characters, water (also what a camera in it sees), custom shaders
  that use the engine's lighting.
  Sprites and the particles of a `ParticleEmitter` don't.
- **The smoke and the live fire of an effect** have it, by one value for all sides as fog does, and the
  lights an effect throws light the room as lamps do, also those of a fire behind the camera
  (`WorldEffects.lightsAround`). A flash of a few frames is over before it could.
- **Fog that is lit has it** (`air`): in a closed room it is as dark as the walls. Past `air_distance`
  it has the sky's light.
- **What throws light on** is listed under "The scene rays are traced through". A lamp's
  `cast_shadows` and a mesh's `cast_shadows` count here as they do in the shadow maps.
- **A lamp in its glass:** shadows begin 10 cm from a lamp, so a bulb around it is in nobody's way.
  Turn `cast_shadows` off on a larger glass, or the lamp lights only that. A thing of up to half a
  metre that glows, with a lamp in it or within 10 cm of it, throws no light of its own: that is
  the lamp's.
- **A strip, a bulb or a candle that glows is no lamp**: put a `Light` beside it ("What glows" below).
- **Thin walls hold.** The light on one side of a wall 10 cm thick doesn't show on the other, from
  near or from afar. Close a room and it is dark in there. At `low`, with its probes a metre apart,
  daylight may still show as a bright line where a wall that thin meets the roof: build them thicker, or
  take `medium`. Along the edges of walls 5 cm thick it does at every quality.
- **Under clouds** the sun's light that bounces is as much weaker as it is on average over the land;
  the shadow of one cloud isn't followed. Lightning lights whatever sees the sky. Wet ground and
  ground with snow on it throw light back as they do dry.
- **What is far away is traced** ("What is far away" below). A shed's inside, the wall between two houses or a tunnel
  looks from sixty metres as it does from six, by day and with a lamp in it. Past the last probe open ground has the
  sky's light. Three hundred metres away nothing else has any other either: an open garage is a few pixels wide there.
  Indoors, as long as there is a roof over the way to the camera, the last probes go on as they are: the far end of a
  hall longer than they reach is as light as the rest of it.
  A street looked at from deep inside a tunnel or a station hall has the light it has from outdoors.
  A camera far above everything gets its probes where it looks, and one near the ground gets more of them
  below it than above, unless it looks up.
- **The far end of a corridor has the light in there.** From afar the probes stand four metres apart and more, and
  none may be inside a corridor 2.4 metres wide. Where none of a grid's looks finds the place, surely or from
  indoors, that grid has no say. A finer one is asked on the way from there to the camera, where nothing is
  in between. So a strip of wall past a corner, a door's frame and the wall above the racks of a hall have the light
  in there too, and so has a crawl space of about a metre. Past a corner 23 metres off a trace of the light outside may
  show at `low`. On the roof of a hall a soft grey spot may lie forty metres off, above racks that the nearest probes
  stand behind.
- **It is drawn, not simulated**: a digest, a replay and the game's rules never see it.

### What glows

A thing that glows (`emissive`) lights what is around it when it is large: a panel, a screen, a shop
window, lava. **What is small or thin throws no light on others, at any quality**, and glows itself as it
does without bounced light: in the picture, in reflections, in a traced picture. **Give it a `Light`**:
one in a bulb or beside it, several in a row along a strip, about a metre apart. That light bounces.
⚠ A few of a probe's rays ask what glows for its light ("How the probes learn" below), and share themselves out over all
of it. Before they did, the walls beside something small had blotches, others at each quality, and a strip in a
trough lit its room under one ceiling and left it black under the next: that is why it throws nothing.

What counts is how much a thing shows of its glow from its broadest side: **what is smaller than about a
computer screen needs a `Light`**. A monitor of 24 inches throws all of its glow, one half as large
nothing, and in between a part, so that a thing that grows doesn't jump. In numbers 0.12 and 0.08 square
metres (`gpu/glow_share.zig`). Of a long one two metres count: more of it is near no place.

| Thing | Throws |
| --- | --- |
| a strip 2 cm wide, however long | nothing |
| a bulb, a candle's flame, a telephone | nothing |
| a bare fluorescent tube, 1.2 m by 2.6 cm | nothing |
| a tube in a ceiling, 1.2 m by 10 cm | all |
| a strip 6 cm high along a wall | all |
| the same, 5 cm high | half |
| a lamp shade 30 cm wide, a sign over a door | nothing |
| a ball 40 cm wide | all |
| a monitor of 24 inches or more, a television | all |
| a sign over a shop, 1.2 m by 30 cm | all |
| a window of frosted glass, a panel in a ceiling | all |
| a panel of 2 by 1 m with two painted lines of 1 cm | next to nothing |
| a house with lit windows in its picture | all |

- **A mesh counts by its triangles**, not by the room it takes: a string of 200 lights, a chandelier of
  flames or a console with a hundred buttons throws nothing, and neon letters do from four to ten metres of
  2 cm tube on. Each mesh of a model is a thing of its own, and a character is one as a whole.
- **A glow in a picture** (`emissive_texture`) counts by what of the picture glows, close together
  (`glow_share.painted`): lines of light painted on a panel count as strips do, the eyes of a statue throw
  nothing, and the lit windows of a house light the street. It goes by the mesh's own texture coordinates
  and `uv_scale`: of a picture that several meshes share each counts its own part, and one that is repeated
  counts as often as it is there. It is worked out from one of the picture's own small levels, 4 to 32 KB
  that stay on the CPU (`assets/small_picture.zig`), and kept for every size, picture and place in it that
  things of one mesh have (`gpu/painted_glows.zig`): for one that turns or moves it isn't worked out
  again. ⚠ A large picture without smaller levels (`mipmaps` off in its import
  settings) counts as glowing all over.
- **Small things side by side count together** (`gpu/glow_groups.zig`): the tiles of a glowing floor, the
  blocks of a pool of lava, a cluster of crystals. Each has its own area and that of the others whose middle
  is within half a metre of its own, and less of those up to one and a half. A dim one adds little to a
  bright one. So a strip in pieces is still a strip, and a string of bulbs still throws nothing. Only what
  came, went, moved or changed is worked out again. Where thousands of fireflies move at once each has its
  turn some frames later: a frame looks at so many pairs and no more. 6,000 that all move take the processor
  about 0.4 ms a frame, 20,000 about 0.9, and of 10,000 far apart each has its turn within a third of a
  second.
- **`zigame check`** names, once a scene, the brightest thing that glows too small, with what stands
  beside it, and has no `Light` within a metre (`project/glow_check.zig`). Of one that throws a part it
  says how much in percent, unless less than a twentieth is missing.

### How the probes learn

`gpu/light_probes.zig` and `shaders/light_probe_update.wgsl`; the renderer's side is
`gpu/bounced_light.zig`. A probe is a point that knows, for every direction, the light that arrives
there, how much of it is open sky, and how near things are. Probes stand in grids around the
camera, four or five of them, each with twice the step of the one inside it. A grid moves with the
camera by whole steps, so a probe that is still in it stays where it is and keeps what it knows.
After Majercik and others, "Dynamic Diffuse Global Illumination with Ray-Traced Irradiance Fields"
(2019) and "Scaling Probe-Based Real-Time Dynamic Global Illumination for Production" (2021).

```
bounced_light.learn, once a picture, before anything is drawn
  Collector.collect            what came, went, moved or changed since the last frame
  TraceScene.commit            the trees and records rays walk through
  LightProbes.place            the grids around the camera
  react                        which probes the changes concern
  LightProbes.update           a round for those that know least, by turns, within the frame's rays
    trace_probes               each ray's end is lit by the sun and the lamps with a ray that asks
                               whether they reach it, and by the probes as they were
    judge_probes               where a probe stands, and whether its light is another one now
    blend_light, blend_reach   the round goes into what it knew
    blend_guides               where its light came from, for half of the next round's rays
    ProbeLight.show            what surfaces see comes a part of the way nearer to it
```

- **Every round is one more bounce**, because a ray's end is lit by what the probes knew before.
- **Only probes near a surface learn** (`gpu/trace_visit.zig` finds them), and one that has learned
  for 112 rounds rests until something changes near it. A scene at rest traces no rays and can't
  flicker.
- **Who comes in from a grid's rim learns again** (`rim`). The rays of a probe in the outermost rows end
  past its grid, where the next one says what light there is, and that one's probes may stand farther apart
  than a shed is deep. Once the grid has moved on and the probe is two of its steps in, it learns 72 rounds
  more from what its own grid knows by then. Else it would rest with what it had, and who walks up to a shed
  at `low` would see the day on its back wall until a finer grid is there.
- **A ray looks whether what a wide grid says of its end is so** (`trace_probes`). A probe knows one distance for each way,
  the mean of what lies there. Four and eight metres apart that is too coarse for a wall 30 centimetres thick: in a closed
  corridor by day the probes outdoors were sure that they see its inside. So for the last probes in there the walls farther on
  were as light as the day, a bluish ring lay around the corridor 12 metres ahead at `low` and 18 at `high`, up to 197 of 255,
  which walked along with the viewer, and all of it was a little blue. No stricter limit helps, for they don't know better.
  So where a grid with steps of more than a metre has half as much light again as the probe the ray is from (`PROBE_DOUBTED`),
  one ray goes to one of the probes that light is from, the likelier the more it brings (`probe_teller`). Where something is in
  between, the place has the light of the ray's own probe, which surely sees it. In the open both have as much, and no such
  ray is needed.
- **A window comes to rest on the light of a still.** A still's probe has up to four groups of rays in
  each of its rounds, a window's mostly one. So once all probes of a window have had their 112 rounds,
  the frames that follow, which would trace nothing, give each one as many again (`late_groups`), and
  only then does it rest. In those every round counts as much as every other (`PROBE_ALIKE`), of the
  distances as well. Whatever changes meanwhile goes first, as fast as ever. A film begins with a still's
  light and has no such rounds.
- **A still is all but the same whichever rays its probes had first**, or two screenshots of one scene would show a
  change where there is none. Of the still before it, in the same world or another, it has nothing at all.
  From the 48th on all rounds of a still's probe count alike
  (`PROBE_ALIKE_STILL`). A new probe has 16 rounds to get clear of what it begins in (`opening_moves`). And
  what its rays met is seen from the wall behind it only as far as it is sure how far off that is (`blend_light`):
  beside a window's edge some of its rays go on past the wall, and halfway between the two, in the wall, all
  that one sees is the sunlit reveal.
  Where one place of the wall would get much more than a whole step of it does, 1.2 to 1.6 times as much, what is close beside the
  probe is seen as from half a step farther off, 37 centimetres at the most: the sun on a window's sill, a hand away from the wall,
  lit a whole step of it (`light_shelf_tests.zig`). `probe_crowds` works that out for each of the 49 directions, from the light
  and the distances the probe remembers. It changes what a round tells of the wall and not how much the round counts: with less weight it
  counted less, and the light of somebody with a lamp stayed behind on the wall they had run past (`light_night_tests.zig`).
- **What is kept is rounded up or down by chance** (`probe_rounded`). The light is in half floats, and
  graphics cards round down. A step of a hundredth is only a few of a half float's, so a light that took
  hundreds of them ended 2 of 255 darker than the same rays in fewer steps. What is written has to
  be a half float to its last bit, or it is rounded down once more, every round: `exp2` of a
  whole number may be a little less than the power of two, so how far apart two half floats are comes from
  the bits of the number.
- **A probe remembers where light came from for as long as it knows its light** (`PROBE_GUIDED`): half of
  its rays go there. Were a tube on a ceiling forgotten after a few rays that missed it, the next one to
  meet it by chance would count for all of those.
- **What glows is asked for its light, as a lamp is** (`probe_asks_glow`). An eighth of a probe's rays (`PROBE_ASKING`)
  go to a point of something that glows, chosen by how much it could bring there. By chance a ray meets the head of a
  street lamp, 40 cm wide, once in dozens of rounds, and then counts for all that missed it. At rest a hundred rounds
  even that out. But whatever changes, a sign that comes on or a shot, makes the probes around it begin anew, and
  beside a fire they never get far: patches of the lamps' light came and went, a metre or two wide and up to 171 of 255
  too light. A ray that meets such a thing by chance shares its light with those that ask, by how likely either was
  to find it, so none of it counts twice. Of more than 32 things each of these rays has a part of the list of its own:
  a round asks 256 of them, and of still more each has its turn some rounds later. They tell a probe nothing else, not
  how far a wall is nor where the other rays should go. Where nothing glows there are none.
- **What a probe has learned isn't yet what a surface shows.** The two have a texture each
  (`gpu/probe_light.zig`), and every frame the shown light of all that learned something lately comes
  15 % of the way nearer to the learned. So a round that got too few rays, or a probe that had its turn
  before the next one, doesn't stand out as a patch.
- **Where nothing has changed the light creeps there** (`PROBE_CREEPS`). After its first 16 rounds what a
  probe learns is chance for the most part, so one that has heard of no change goes over to it slowly:
  light that is a tenth off, by 1 or 2 of 255 in a second, in even steps to the last one. So a picture may
  take up to 25 seconds to come to rest, in a large hall. News is shown at the usual pace.
- **One that is new to its grid shows no more than the next grid does there** (`probe_usual`). A grid
  goes along with who runs, and what the probes that come in know after a few rays is chance for the most
  part: at night one ray that met a lit garage made a post beside the street, or a patch of the dark ground,
  glow for half a second. The next grid's probes around it have long been there, or are new themselves and
  held back by the grid after that. So for its first 96 rounds (`PROBE_GROWN`) a new one shows as much as
  those do and a growing part of what it knows beyond that. Where it is darker than they say it shows that
  at once, and all of what it knows as soon as it is sure of it (`probe_sure`): when all its rounds together
  can be off by a small part of what they say. Indoors, between lit walls, its rays soon agree, and the rooms
  ahead of a runner have their light. One that met a lit room once isn't sure of it. And while light that is
  new all of a sudden is held back and comes in, none is: it would show that light before the others do.
- **And it begins with the light that the next grid knows there** (`probe_lends`), from every direction. Who walks
  through the middle of a room is met by probes that had nothing to light before: at `high` a chest can hang on a row
  of them after two or three rounds. The rule above holds how bright they are, but not from where and in what colour
  their light comes, and the third round is two thirds of all that a probe knows. One that saw out into the garden
  made a chest teal from one picture to the next, by 36 of 255, and it faded over ten. So a new probe takes over
  the light of the next grid's eight probes around it, of those that surely see its place, and that counts as many
  rounds as they have had, 40 at most (`PROBE_BORROWS`), and fewer where only some of them see it. Its own rounds go
  on from there. Of light behind a wall it hears nothing, and where none of the eight sees it, it begins with
  nothing. While light that is new all of a sudden comes in, it counts for one round: the next grid may still have
  what was there before. One that has long been there and gets out of somebody's way keeps its own light.
- **Who is on their way is lit by the probes behind a surface as well** (`PROBE_LIFT_GOING`, `gpu/light_movers.zig`).
  A surface asks for its light a quarter of a step before itself (`PROBE_LIFT`), and the probes behind it count for
  nothing. So for three quarters of the way to the next row the nearest one lights it alone, and nearly all of the
  change to the next comes in the last tenth of a step. On what stands nobody sees that. Who walked past a pier
  between two windows went from the light of one row to that of the other in a picture: by 52 of 255, where a traced
  picture has 8. Lit by the rows on both sides of them, half a step to each, they have one give way to the other evenly,
  where a traced picture has it. That a probe has to see the place is as it was, so nothing comes from behind a wall. It
  sets in with their first 7.5 centimetres, and goes evenly over the three seconds after they stop: who stands has the
  light that a still picture has. A picture is told of the 16 nearest within 24 m that go faster than 0.2 m a second, and
  of their limbs, each a box that turns with it. What is in one of those or right on it is theirs (`probe_limb_has`). Who
  stands beside them, a wall they brush, or what a pole on their shoulder goes over keeps the light it has.
- **A new place has more rays for its first 60 updates** (`opening_updates`): as many as there is room for,
  2 to 4 times a frame's, and what they say is shown at once. After those less than a hundredth of the
  picture still changes by more than 8 of 255.
- **Light that is new all of a sudden** arrives everywhere at one pace: a door that flies open, a lamp
  that goes on, a hole, a sun that jumps. The probes of the two finest grids it concerns most begin
  anew, after a sun all of them, and nothing new is shown until those of the finest have had four
  rounds: for eight frames at most. Then each tells whether what it found is another light or chance
  (`probe_is_new`), and all go over together, slowly at first, in about a quarter of a second. Up to
  the twelfth frame of that they have up to four times a frame's rays (`Shape.rush`), so most of what
  is shown is known well by then. One that has just come free, as where somebody digs, shows no more
  than those around it do. A lamp's light waits all eight frames, so a flash of a few frames leaves
  none: it would come when the flash is over. Something wide that begins to move, like a door, makes
  the light wait until it stands: it is at least 1.5 m along one side and 0.8 m along another, for
  somebody who walks by lets no light in. Then the probes around it begin anew (`followSwing`): what
  they learn from a slit that opens is another light for each of them. So behind a door that opens in
  a quarter of a second a room stays as it is for six frames after the door stands, and then lights up
  in about ten, at half the pace of something sudden (`calmly`): faster, half the room would change by
  more from one frame to the next than an eye takes for even. At 60 frames a second that is a tenth of a
  second and three tenths in all, at 30 twice as long.
  After 18 frames of moving they begin anew all the same, and the light goes on behind a slow
  door. What goes on changing is no news (`isNews`): a torch that flickers, a fan, a sun that creeps, a
  lift that starts for the fourth time in a few seconds (`trace_scene.Change.usual`). After such a wait
  none follows for a while, so light never stands still beside what keeps changing.
- **What changed decides who learns, the rays decide how much.** The processor knows a lamp went on,
  never how much that matters somewhere. So `disturb` only wakes the probes around it, and
  `judge_probes` has one forget when a round disagrees with what it knew by far more than such rounds do
  as a rule, or when many of them are off to the same side: nearly all it knew when the light is another
  one, a part of it when it is a little off. That is what lets light settle within half a second after a
  door opens or closes and stay calm beside a torch or a fan. One round alone counts for that only in
  the 40 after a probe was woken: a single one that is far off where nothing has changed is chance. Nor
  can one alone pass for many: a round counts for up to four of the usual steps to its side, and for one
  where its own rays disagree by as much as it is off, as when one of them went through three doors and
  met a lamp 20 m away. A probe forgot 75 rounds for that, and a dark wall had a pale patch. Once
  those 40 are over a probe forgets only when most of about 16 rounds agree that its light is another
  one (`PROBE_KEEPS`, `PROBE_AGREE`), as in a white room that was closed, where the last daylight goes
  from wall to wall for a second or two, and only for a round that is off to the same side as they are:
  a bright ray in a room that is getting dark is none of them, and with that one the whole room flashed.
  Then half of what it knows goes, not all but 8 rounds, and it is shown at a slower pace
  (`PROBE_MAY_BE`), or as light that creeps once the probe has had all its 112 rounds: where few rays
  meet the bright thing, as on a door's leaf, 16 rounds in a row miss it now and then, and the leaf
  jumped by 20 of 255 for that. One round never does it: where few rays meet the one bright thing, a
  tube on a ceiling, one that does looks like another light, and a probe that forgot the rest for it just
  before it rested had that one ray for good.
- **A sun and the sky are everywhere**, so when one of them changes every probe learns: once the sun
  has turned by a quarter of a degree since they last heard of it, however slowly, its light or the
  sky's is off by a fiftieth, or it begins or stops to throw shadows. While they race on, as where a
  day takes a minute, what a probe learned counts only for as long as the light was much the same
  (`most_behind`), and the probes around what the camera sees have four turns for one of the others.
  A light that is no number, as a script can make one by mistake, is left out until it is one again.
- **Light that is gone leaves white rooms too.** There a round is darker than the one before by no
  more than the walls take, a tenth, which is less than chance. So a probe also keeps which way its
  rounds have been off lately (`lean`), and follows small steps once most of them go one way, or as
  soon as what changed has stood still for four rounds (`PROBE_QUIET`). From then on it lets go of
  all it learned before that (`ProbePair.rounds`), whether or not a ray found a difference. It
  compares red, green, blue and where its light comes from each on its own: a red lamp that turns
  green is as bright as it was (`gpu/light_follow_tests.zig`).
- **A cut doesn't show how light gets around.** Where the camera leaps out of the finest grid or all
  its probes are new (another place, a respawn, another level), whoever is new or has lately heard
  of a change learns eight rounds at once, as soon as the meshes and the ground around are there. In
  the finest grid it is sixteen: in a dark hut under a bright sky it shows when a probe has had too
  few rays to know the walls. So that a game doesn't stand still, no picture traces more than
  `Shape.cut` for that: the probes that light what the camera sees are first, and the next pictures
  go on with the rest. The first picture of a level waits up to a tenth of a second for its meshes.
  The same scene read again after an edit is no cut: what didn't change keeps
  its light. It is another level when more than half of what stood still is new, gone or somewhere
  else (`TraceScene.isAnother`): its things may have the numbers of the last one's. Nor is a
  `FloatingOrigin` that moved a cut: the grids, the trees and the lamps go along with the world
  (`shiftOrigin`), and nobody learns anew.
- **What moves throws light and shadow, but it is no wall.** A distance a ray measured to something
  that moved lately (`TRACE_MOVES`) is not kept, or the light around it would tremble.
- **A body never becomes one, however long it stands.** That is somebody, a beast, a crate or a barrel: what
  is less than 1.5 metres along its second longest side and no sheet, as a door or a cupboard's door is
  (`trace_scene.Instance.isBody`). It is counted by its own sides, not by how it is turned, so nobody
  goes from one to the other as they move. What stood there when the scene began is a wall, whatever
  its size, until it moves: probes learn the room with it.
- **What is larger, or a sheet, is a wall again** once it has stood for ten frames, and the probes near it
  look again. They forget distances only in the directions in which it stands (`probe_is_changed`), and by
  a tenth a round (`PROBE_EASILY`), so nothing in the room jumps when a car stops. In every other
  direction up to 511 rounds count (`PROBE_LASTING`): so few rays look along one texel that of 127 rounds a single one moved
  what a probe knew of a crate's rim by two centimetres, and the wall under it jumped by 8 of 255 with nobody near. Beside what stops or
  sets off again, as long as no other light was heard of (`PROBE_GENTLY`), it is a twentieth
  (`PROBE_CALMLY`) and no more than 4 centimetres in a grid of a metre (`PROBE_PACE`): a surface is lit or
  hidden within a tenth of a step. Light is taken up by a tenth a round at most there. Where it set off and
  where it stopped are two places
  (`Pair.changed_before`): what lies between them is as it was, and a slot between two crates would
  flicker if it were learned anew. A probe that something passes over keeps what it knew. Once it is out
  again, and wherever one is pushed to another place, it takes up the new light at the same pace, until
  one of its age learns no faster anyway: all at once it would flash behind who walks past. The place
  itself is one it slides to as well, for the surfaces (`ProbePlace.shown`). What it sees from there it learns
  at the slow pace: when somebody has passed a wardrobe, a probe is right beside it from one round to the
  next, and with a tenth of that nearness the wardrobe would be all there at once. Not so one that was new
  when it moved or has something of another shape beside it, as a door that swings: there it is a tenth a round,
  all the way, and no distance is more than three tenths of its nearness in doubt (`PROBE_DOUBTS`). Beside a
  leaf that would be many times the nearness of the wall far behind, and the probe would doubt all it sees,
  which leaves a dark spot at the leaf's foot.
  Where something large is another shape from one frame to the next, a wall that has a hole now, a shutter
  that is down at once or a door that sets off (`PROBE_OPENS`), distances and place are the new ones at
  once, and the light that comes in with them. Where it came bit by bit and stands now, as a door does that
  has swung open or shut (`trace_scene.Change.stops`, `PROBE_STOPS`), the light is taken up at once too, but
  place and distances slide there as beside a car, how much a probe says rises bit by bit, and the leaf is at
  most an eighth nearer after each round (`PROBE_NEARS`): the strip of wall right beside it would leap. It is a wall
  again for all probes around it in the same round, and the room's walls would jump a sixth of a second
  after the door has stopped. The side of the frame lies right behind a leaf that has shut, and loses the light
  from outside as soon as a probe has the leaf a little nearer than that side. So for the first ten rounds the
  leaf comes nearer by only a fiftieth of the way each (`PROBE_SHUTS`), unless it is far nearer than what was
  there, and no probe is less sure of it than six hundredths of its nearness (`PROBE_LEAF_SURE`).
- **What is on its way over a probe leaves it as it was,** however slowly a crate is pushed. Rays hear of
  each thing whether it is (`TRACE_GOES`): it has got 5 centimetres farther within the last half second of the
  scene, however many pictures that is. Who stands and sways, as a figure does that breathes, is not. Only
  in the first round that they are over a probe which was free they count as such, as somebody's shoulder does
  when they turn on the spot: it would be inside a wall all at once and fall silent, and the wall beside them
  would flicker. From the next round on it gets out of them.
- **A probe gets out of somebody who stays.** It moves out through the side it is nearest to where it knew of
  no wall (`probe_had_room`), and clear of them. Of two sides as near it takes the one with less room
  (`PROBE_NICHE`): deep in a niche there is no other probe. It goes on saying what it knew
  and takes up bit by bit the light it sees from there, so a lamp that goes out leaves nothing at their
  feet. If it fell silent, a phone box with only this one inside would have the light of the hall around
  it. It learns only that light (`probe_looks_past`): its own place
  and how far the walls are from it were right before they came and are again when they have gone. While it
  stands aside it looks every sixteenth round whether its own place is free again (`PROBE_LOOKS`). Where
  there is no way out it says a twelfth less each sixtieth of a second until it says nothing
  (`PROBE_FADES`), and nothing at once where the light changes suddenly while they are still over it: in a
  closed white room the lamp that is gone would go on lighting from there. When they have gone it learns
  everything anew and says more again bit by bit (`PROBE_RISES`).
- **A probe takes somebody close by for what they are over a few seconds.** Who touches one takes half of its
  light, and next to none of what the walls around get. So a ray that lands on them within three metres
  (`PROBE_THROUGH`) brings what came from there before as well: all of it when they have just come, and
  less and less over three seconds (`PROBE_RECALL`). Of what they hide of its view only what is new to it
  counts (`probe_newly`), and what they no longer hide it has soon seen again: who comes, stops, steps back
  and comes again makes no light jump. What it remembers of the light behind them fades by the clock as
  well, and is worth nothing for a while where a lamp went out or another came (`PROBE_FORGETS`): that is
  told from something that sets off or comes to stand (`PROBE_RELIT`), or a crate that is pushed would make
  the wall before it dark. What glows is seen at once. In a narrow gap beside them it says less bit by
  bit, as beside a wall (`PROBE_ROOM`): the wall over the head of who stands in a corner stays light.
- **A probe inside something is moved out of it** through the side it is nearest to, by less than a
  step, or it is off and nobody asks it. A new one has 16 rounds for that: out of a ceiling it may come
  into the lamp that hangs under it. Down counts for more than it is: a car or a chair has only the
  probes in the floor under it to say what light gets there. It goes straight out, along the normal of
  what its rays met and by how far off the plane of that is (`probe_off`). The shortest of its rays goes a
  little to one side, and which one that is, is chance: out of the arm of a sofa it led one time up onto
  the seat and one time under it, and the light there depended on where the camera had been before.
  Where the thing goes on behind that plane, as a stair of one piece does under its next step down, it
  takes the shortest ray after all (`probe_goes_on`).
  A ray that met something at a slant counts too, by its own length and along itself: in the corner of two
  walls that touch none goes straight at the side the room is on.
  Exactly on a face, as in a thin wall right at the height of the ceiling, rounding says which side of it a probe is
  on: such a face counts as a little way off (`PROBE_TOUCHED`), and one that came out of the wall along the ceiling
  goes off that into the room, not on up through the roof (`probe_off_face`).
  Where two things touch, as a crate and the floor under it, a side of each lies in the same plane. A probe's ray meets the one
  first that lies around it (`trace_closest_within`, `trace_waits`): the back of the closed thing it is in, and before that the front
  of its own room's plane, not the back of the plane next door or of the house around it. When rounding said which came first, a narrow slot beside such a crate was
  light or dark by where one had come from, and by the card. A mesh is closed when its sides look outward and shut something in
  (`TraceMesh.closed`); a plane is not, nor a room modelled from within.
  Halfway through a wall both sides are as near, and all of a row leave by the same one
  (`PROBE_EITHER`). One close to a surface moves off it, to
  the middle of a narrow place at most, after its first five rounds only when it is half as close
  (`PROBE_CLEARS`): each time it moves it learns anew. When the shape of something near it has changed, as where
  somebody digs, its next round looks from its own place again: what pushed it may be gone
  (`PROBE_ASKS`). If so, or if something has come to where it stands, it goes and learns anew. Else it
  stays: the whole way out counts, not the first step of it.

### What a surface asks

`shaders/light_probes.wgsl`'s `probe_light`, the one function that asks the probes: once for every
texel of "The picture of the light" (below), and for each cell of the light in the air, at its near end: where a wall goes through a cell, that is on
the camera's side of it. It takes the eight probes around the point, each by how near it is and by how likely it sees the point
(Donnelly and Lauritzen 2006), and blends two grids where one ends.

- **A wall is a plane, not a distance.** A probe keeps how near things are, one over the distance:
  over a flat wall that changes evenly with the direction. Beside it stands how far the rays were off
  the plane through the texel and its neighbours. So a wall seen at a slant is as sure as one seen
  straight on, and only an edge is not: walls are tight and edges soft.
- **Where two grids meet each has as large a part in the light as in the place.** In one sum the finer one,
  which alone knows of a recess in a wall, has all the say as soon as it begins there, and the recess is dark
  from one picture to the next as one walks up to it. A grid whose probes count for little has less, or one of
  them far off in the sun brings the day into a shed, but at least a fifth of what the surest has, and as much as that
  where the finest only ends (`PROBE_LEVEL_HEARD`, `gpu/light_follow_tests.zig`). One that sees next to nothing of the place has no such
  claim, or the day comes under a low stage. So it is in the picture; a ray takes all grids in one sum.
- **The finest grid takes over at the pace somebody walks.** On each side it has an end of its own (`probe_ends_low`, `probe_ends_high`), and
  its share grows from there inward, across a tenth of its width. Across one step, half of all that changes had changed within a hand's
  breadth, and the wall beside a sofa went dark in a third of a second. Across an eighth, whoever ran up to a lit door and
  stopped had its light on the floor only seconds later: at `low` 15 of 255 were missing after a fifth of a second. Up and
  down it is one step, for a grid is half as high as it is wide, and at `low` a ceiling would have next to nothing of the
  finest. How the ends move: `LightProbes.moveEnds`.
  - ⚠ The share grows evenly, and **what the finest leaves there the next grid says as loudly as it does** (`ends` in `probe_light`).
    One of the finest's probes counts up to nine times as much as one of the next grid's, and by that the first twentieth of an even
    share took over a quarter of the light. Measured across a twelfth of the width, the wall beside that sofa changed by 33 of 255
    within a tenth of a second, by 17 with a share that grew with the square and by 14 with this. Across a tenth it is 11.
  - ⚠ **It never lies behind who goes where they look** (`mayLag`), nor behind who glides to a stop there: in front of them
    they see its light come.
  - **They stay where they are in the world**, so a place that has the finer light keeps it. Who comes from nowhere, or to another shot, has
    all that is there, down to the last step: it knows what a door seven metres away does sooner than the next grid, and the gap over a
    cupboard five metres away was 42 of 255 too light with that one's light. When this went back to a narrower part for whoever sets off,
    and out again once they stood, the wall behind a plant six metres away got lighter by 36 for who walked away from it, and dark again
    while they stood there.
  - ⚠ For who walks an end moves along with them, and half as fast again at most while it catches up; the slower the steeper it
    is. So however they move and however often a picture comes, no place comes in or goes out much faster than who walks up to it would see.
    A camera that shakes by a hand's breadth or two doesn't walk (`nods`).
  - ⚠ Only on a side they leave does an end come in, so that the grid may follow them. On all sides alike, who set off lost up to half of the finer
    light over a metre of what they walked towards.
  - **While somebody stands the ends go out to all that the grid has**, so slowly that a place takes over three seconds for its light (`creep`), and after
    some ten seconds they lie as for who comes from nowhere. Without that, who had walked five metres and stood there had other light than
    who came straight there, for good: the shadow on the wall beside a bookshelf was gone, by 43 of 255.
    ⚠ Who is moved in some pictures only stands in none of the others: a network match goes on 60 times a second and is drawn 144 times. The end
    that was to come in went out in those, and who walked backwards came out of the grid (`pause`).
    ⚠ And the grid goes back to the middle then. For who walks aside it lies up to three steps behind, for on both sides one sees where it ends:
    it may follow only once the end they leave has come in, and on the side they go to the finer light is up to four metres short.
    ⚠ For who stands nothing gives way in the first three seconds (`patience`), and behind their back the ends go out at once: who looked round
    for a second found a bookshelf 41 of 255 lighter, and its shadow took six seconds to come back. Who has just come doesn't wait: after a run
    that shadow still wasn't there ten seconds later. And only the end comes in there, never all of the finer light with it. It gets as steep
    as four tenths of a step for that (`steep_end`): with twice as much, half a metre of all of it went and came again.
    ⚠ Where it lies too far off behind their back it doesn't wait (`finestSteps`): who ran, stopped and turned right round had the floor
    before them up to 32 of 255 too dark at `low`. It goes to where somebody who comes from nowhere has it, and its ends go out as the view
    turns (`sweeps`). Once, however often they look to and fro: from then on the middle has a tenth of a step of room, or a camera that
    breathes would send it to and fro (`settled`).
    ⚠ The view turns between two steps of a network match, too: only after three of them does who turns count as standing (`turning_pause`).
    ⚠ And who goes one way and looks another leaves it where it lies, up to a stride ahead: else every look over the shoulder at a run
    fetched it back.
    ⚠ At rest no end goes out farther than who walks away from there has it: who went backwards, stood and went on came out of the grid behind.
  - ⚠ The grid moves a whole step at once, and only once nobody asks for what it gives up there, unless that lies behind who looks. When it
    moved sooner its end jumped by up to four metres for who went backwards slowly, aside or down on their knees.
  - **It stays behind for who goes away from what they look at** (`stays`), up to three steps more than it has to, and half as much for who
    goes aside: a camera before a figure that runs towards it does nothing else. What it lacks on the other side meanwhile lies behind them.
    Whoever turns right round there has as much of it as always again after some eight steps of the grid.
  - ⚠ Who leaps has not gone there: the ends are there with them at once, as for who comes from nowhere. At the pace of somebody who walks, after
    a leap of four metres that nobody had called a cut, the finest grid ended half a metre too near for good, and under a sofa it was up to 7 of
    255 lighter than for who came straight there. A leap is more than three metres from one picture to the next and three times as far as in all
    but one of the four before: by the metres alone, a fast car leaps in every picture, and at one and a half metres a dash of fifty metres a
    second was a leap at thirty pictures a second and none at sixty.
    The world's origin moves without anybody going, and takes the ends along.
  - ⚠ **The way of one picture is gone in stretches of five centimetres** (`stretch`), the ends and the grid by turns. An end stops at what the
    grid has, and the grid comes after it: at one go, whoever stopped lost as much of the finer light for good as the last pictures were long.
    After a dash of five metres it ended up to four metres nearer than after a walk, and it hung on the pictures a second and on how somebody
    stops: in a hall of torches a pillar's shadow was 22 of 255 too light. Now only the way counts: at 8 to 75 metres a second, at 30 to 240
    pictures a second, with a hard stop, braking or gliding, the ends lie within 15 centimetres of where a walk the same way leaves them.
  - ⚠ In the picture of the light each texel in between asks both grids. Asking one of the two, by its place among the sixteen that share their
    light, is cheaper, but what they find only adds up where all sixteen lie on one surface and none has its light from the picture before: a
    strip of floor before a post was off by 11 of 255, and the wall beside a sofa changed by 9 within a tenth of a second for who sets off
    from it, and not by 2.
  - ⚠ The wider grids give way across one step, evenly. Past them rays light a place, and few of those find much of many lamps: a wall
    under ninety of them had dark patches.
  - The tests (`gpu/light_shelf_tests.zig`, `gpu/light_follow_tests.zig`) hold what changes within a tenth of a second, not from one
    picture to the next only: many small steps in a row are seen as one.
- **The surface's own normal** says where it asks and what it sees; the normal map's only picks the light.
- **The place a probe has to see lies a little off the surface, half towards who looks at it.** That way is
  free. The way the surface faces may not be: at the rim of a pipe a hand's breadth before a wall it leads
  into the wall, and there the probes outdoors see it.
- **What lights a surface is somewhere, too.** A probe ten centimetres before a wall in the sun has that
  wall's light, all of it; a door's leaf half a metre beside it sees the end of the wall and the way out. So
  where what the surface faces is nearer to the probe than the surface is, the light is that of the probe's
  narrow cone towards the place itself, and counts for less the nearer it is (`PROBE_TURNS`). Only the light
  from there is exchanged: the rest of what the probe has stays, tilted to the side the place lies on. Right under a
  shelf's board a probe has the light that comes in at the open front as well, and without it the board below had dark
  spots between the probes; but the floor under a sofa's edge sees little of a fire on the other side. The cone
  brings more light than the probe has only where the thing goes on to the place: past the end of a shelf, or of a bed's
  headboard, it sees a far wall in the light, and made round patches on the floor and the wall. Beside
  something slim, as a pillar or the leg of a table, that cone has only its dark side, or what lies past it: where
  what the probe is right before ends on both sides, or on one with a wall close beside the other, as a tree's trunk in
  the corner of a room, the probe's whole light holds (`PROBE_SLIM`, `PROBE_SLIM_WALL`). Between two walls it may be the
  end of a corridor, where the narrow cone is right. The floor counts as such a wall, too: before a
  low wall the narrow cone alone made dark and bright patches on what stands behind it. Only the picture of the light asks
  this closely.
- **What a mirror shows is somewhere.** A probe looks for a surface's narrow cone at the place the
  reflection ends at, as far away as the probe sees that way, not in the same direction from where it
  stands itself. Else a floor beside a wall mirrors the window over it, for that is what a probe half
  a metre above the floor has there.
- **It asks half a pixel nearer to the eye** (`probe_nearer`). With several samples to a pixel its
  middle may lie past the edge of what it shows: at the end of a ceiling in the wall, or outdoors.
- **Where none of the eight sees the point well it asks again** nearer to who looks, the eye or where
  a ray began: 0.6 of a step on the way there and 1.4, and 2.8 where those find nothing sure. That way
  is free, or the point wouldn't be seen, so no wall lies between the two. Under a car, a chair or in
  a slot between two crates that finds the light in front of it. What such a probe sees only from low
  down lies in a gap, and gets as little as two fifths of its light. No probe moves for it, so nothing
  jumps when somebody walks by. Of 1080p pictures of the five scenes below, 0.2 to 9 % of the
  pixels are seen by none of the eight.
- **In the picture the eight around the place are asked that first.** One of them that sees the point nearer to the eye
  stands in the same open space as the place, and its light is from right there. The probes around that point stand
  farther out, nearer to the lamp or the window: a compartment of a shelf with none of its own was 16 to 27 of 255
  lighter than those beside it (`gpu/light_shelf_tests.zig`). That one sees the point says more than how near it stands,
  and only as far as none of the eight answers do those farther out have a say.
  They are asked about a third point, 2.8 steps nearer to the eye, before that: from the lower edge of a compartment the
  first two still lie between the boards, and at `high` the probes out in the room drew a light band with tongues along it.
  As far as they surely find the place it counts as open too. How long each has been one of the eight says nothing about
  that: in a slot between two crates, with a row of probes inside them, a dark streak ran along that row.
- **In the picture the row right before the surface has its say even where it is hidden.** At `medium` the probes nine metres
  off stand a metre and a half apart. The boards of a shelf there hide a compartment from those right before the wall, and
  with only the light of those a step farther out, nearer to the lamp, it was 30 of 255 lighter than the wall beside the shelf.
  So where less than half of that row sees the place, one of the row counts by how near it stands, as far as the probe a step
  farther out surely sees both it and the place: all three are in one room, and a wall between them hides one from the other. That
  holds only where the whole row stands before the surface: beside a window half of it stands in the opening, and the other
  half, inside a shelf, would draw a shadow on the open wall. And it holds for the levels whose probes stand more than a metre
  apart: closer by enough of them see into a shelf.
- **In the picture a place is found by no more than what those that see it count among the eight.** Near by, the boards of a
  shelf hide a compartment from most of them, and what the others answer comes from nearer to the eye. In a room that stands
  askew to the probes one out in the room became one of the eight in the middle of a compartment, and because it sees the
  place all of the light was its own at once: an upright edge, 20 of 255 lighter on one side. Now the other light goes as far as that
  one comes, over the width of a step. And it only takes light away, for what few of them see lies hidden:
  beside a kitchen counter the wall would have a pale patch. One of the row right before the surface that sees the place keeps
  all of its say: it stands between the same boards and knows how dark it is there. What a normal map does goes by the way the
  light leans, so that is kept as far as the light is: else its bumps would be up to three times too strong there.
- **In the picture the one above says what light a table keeps from a probe.** Probes stand farther apart than a table is wide. One
  under or beside it is in its shade and has a say a step around it, where the lamp shines: the floor around was as dark as under the
  table, but for a fan of light where a leg hid the floor from that probe, and the wall behind had a dark spot. The probe a step above
  has the light the table keeps away, as far as it has more (`PROBE_SHADED`). Its map shows which way the lamp is, and its
  distances how far off, so it is known where that light comes through the height of the table's top on its way to the place. If the one
  above sees past that height there, and the one below sees no top there, the light comes in, by how far from the place the lamp is.
  Under the table it stays dark, and so does a room under a lit one: through a floor or a roof no probe above sees. Where a leg
  is right before the lower one it can't tell, and the others say. The side of a box has no such free floor under it, and the box keeps
  its shade: the lower one looks a third as steeply as well, and what is just as far off there is a side, not a top. It holds for a lamp
  that hangs over both of them, no more than six to nine steps off (`PROBE_LAMP_STEPS`): not for the sky, nor for a window, whose light
  comes from the side and has a shade on that wall indeed. And only where the probes stand less than 0.9 metres apart
  (`PROBE_SHADED_SPACING`): at `low` a desk's whole shade is known to one of them at most, and in an office with four lamps it would be
  gone. All of it is more than twenty lookups a probe, so the cheap questions come first, and one that has next to no say isn't asked
  (`gpu/light_table_tests.zig`).
- **Behind a desk that stands off the wall there is no dark patch.** The lamp shines down the gap on that wall, but where a window's
  sill or a board hangs over the gap the probe above doesn't see the wall there, and the one under the desk had all the say: at `high`
  the strip between sill and desk had down to half of the light of the wall beside it. Now the one above only has to see the lamp's way
  to the wall half a metre before that (`PROBE_SHADED_OUT`), wherever the one below sees the wall over the desk's top. It looks for that
  the higher up the farther below the top it stands. A board close under a ceiling, a tall bookcase or a hung panel leaves such a gap as
  well, and a lamp in the room above would light the dark one there. So two things more are asked. The one above looks straight down, and
  has no say here if a floor lies there, higher than the board: thick things on the desk count as one too, and there the patch stays. And
  the one below has to see light on the wall over the desk's top, a part of what the one above has (`PROBE_GAP_LIT`): how high a panel is
  that hangs a hand's breadth under a thin ceiling it can't tell, but the wall over it is dark. The first alone left a speck there, and the
  second alone lit rooms with a weak lamp of their own. Against the wall a desk leaves no gap, and nothing changes. The shade of the sill
  itself is finer than the probes know: the strip is as light as the wall beside it. That is for `high` alone (`PROBE_GAP_SPACING`): with
  the probes of `medium` the strip has no such patch, and this made it too light.
- **Where that finds none either it lies in a gap**, and gets the light of the probes it is least
  hidden from: half of it a tenth of a step behind what is in the way, a fifth however far in it is.
  The darkest of them are believed first, since the bright ones are the likeliest to stand behind
  a wall. Probes a little behind the surface have a say too where none in front does, as at the
  lower side of a ball.
- **At the edge of a thing** a texel of a probe's distances holds the thing and what lies beyond it.
  Where the nearer of the two would be in the way the probe is in doubt: it brings no more than three
  times the light (`PROBE_DOUBTFUL`) that one that surely sees the point has, or one of those asked
  nearer to the eye. So no daylight shows inside where a wall meets the roof, for there they have none,
  and the far edge of what lies under a stage has light from behind it. One that is no more than three
  quarters sure is none to hold others against, and where none is sure those nearer to who looks are
  asked all the same: else a corner of a door that stands ajar has the full light of the sun behind it,
  and every ray that ends two centimetres under the roof of a shut room brings the day in, one in two
  hundred of them, which is all the light such a room has. In the picture of the light each may bring
  the less the farther off it may be, but never less than those that are sure: high up in a hall, with
  probes eight metres apart, none is sure, but the one indoors may be off by a hand's breadth and the
  one outdoors by a metre, and that one drew a bright line along the roof. Were it allowed less than the
  sure ones say, black smears would lie there instead. A ray measures by those that are more than half
  sure where there is no better one (`PROBE_HALF_SURE`), as behind a pipe. In the corner of two walls no
  probe is sure, for one of them is always the nearer: there a ray believes the darkest first, as it
  does of those that don't see the place at all.
- **The wall under a window's sill has no dark drips.** Seen from the probes over the sill one texel can hold the near sill
  and the night far outside, and the mean of both is about as far off as the wall under the sill. So they counted as
  seeing that wall, but not where a texel held the sill alone; and the probes below, which had the say there, stand in the
  shade of a desk. Where they stand less than 0.9 metres apart, one that is in doubt counts in the picture as seeing a
  place on a wall after all where it sees the same wall to both sides of it, a texel away or two (`probe_sees_there`).
- **At `low` that wall gets the light of both probes, over the desk and under it.** A metre apart the one over the desk had all the say
  there, and the strip under the sill was a ragged pale patch with up to 1.4 times the light of the wall beside it. The one below sees
  the strip as well, but has the desk's edge in the same texel. So it counts as seeing it where the one above has two things in its
  texel and that wall alone neither a texel higher nor lower, and it has the wall itself a texel lower (`probe_has_there`). It takes none
  of its say from the other: with that the rooms beside this one got blotches. What is left is 1.2 times as light, without an edge. All
  of these questions go over wide ranges, and its say grows evenly with them (`after_all`): beside somebody who walks past the probes
  measure anew, and with narrow ranges the wall got 10 of 255 darker from one picture to the next. Only the nearest level asks this
  (`PROBE_APART_SPACING`): in the wider rows farther out the wall above the racks of a closed hall got more of the night outside. The
  two shaders that ask the probes are made once more for this (`PROBE_APART`, `Asks.apart`): in those of the other qualities it cost up
  to 0.1 ms and was never used.
- **Farther off a probe has to be sure.** Where they stand more than a metre apart a texel of their
  distances is as wide as that. One outdoors that looks past the edge of a shed with half of a texel
  takes the back wall in there for one it sees: white clouds along the roof and in the corners, from ten
  metres on, through walls 30 cm thick. So on a surface that goes on flat for a metre (`wide`) one with an
  edge in that texel (`PROBE_EDGES`) is held to what the sure ones say, those nearer to the eye among
  them, as soon as it brings well over their light (`PROBE_LEAKS`). So is one that says all it sees is
  much farther off than the wall (`PROBE_PAST`), however sure it seems. One that isn't sure
  has no say at all: it stands outside and leaves the sky's blue there, or the dark in the corners of a lit
  room. Only one with a roof over it and a floor below stands in the same hall, beside a window, where none
  is sure. That one rule holds where they stand a metre apart too (`PROBE_WARY`), but there one that surely
  sees the place is believed with an edge in its texel: the one on the sunny side of a door lights the floor
  by its lower edge. And where none of the eight is indoors they are asked once more without the rule: on a wall that
  stands in the open nobody has a roof, and over a lit sign at night the looks from nearer to the eye alone drew
  a stain with a hard edge. At `low` that grid begins at the eye. So there it is asked from near by as well how far a
  surface goes on, half a metre at least. What is seen of a strip narrower than a metre is held to it only
  where something stands before the place on the whole, not just at the edge of the texel, and there who isn't
  sure still counts a fiftieth (`strict`). ⚠ Hold the side of a window to more and it is black: it is often lit
  by one that isn't sure.
  A wall is no such strip because something hides it. In the corner of a room, beside somebody who stands before the
  rest of the wall, no metre of it is in sight. There it goes on all the same unless something farther back shows past an
  edge of it (`PROBE_WIDE_HIDES`, straight off the wall: the sides of a round tunnel hide nothing). ⚠ Taken for a strip the
  end of a shut passage was white for a moment beside who walked there, with the day from outside a wall 20 cm thick.
  The edge is looked for close by as well, 6 to 50 cm off: of the side of a window far down a hall only a strip is in sight,
  and half a metre on is what stands before it. Without that it was a third as light as it should be.
- **Who doesn't surely see a place has no say in it as long as anybody else does**, near or on another grid. How
  well a grid finds a place (`plain`) goes by the sure ones and those indoors alone, however narrow the surface is, and
  for a ray's end as for the picture. An edge in the texel counts against them there too (`widest`): at the foot of a
  door's frame the wall in between is as near to it as a window's edge is to the window's side. If that is too little
  the eight are asked once more, and those that aren't sure say the less the more there are indoors. What the grid still
  doesn't find it leaves to those nearer to the eye, held to the same, to the next grid and to the way there. Before, a
  grid held a place for found when one outside looked past the edge of the roof, and jagged black patches lay above the
  racks of a closed hall at night. ⚠ The darkest is still believed first where none is sure, also then: believe all
  alike and by day the floor under a low stage gets an edge of light.
  `light_picture.wgsl` tells by the pixels around it (`probe_goes_on`): what stands before a wall, a shelf
  or a ladder, says nothing of it there, and what lies behind it is an edge. A ladder's rail itself has the
  wall's light where all behind it lies as far off, 40 cm at most (`PROBE_WIDE_BEFORE`).
  What runs out of the picture goes on as far as it shows, if that is two fifths of the metre
  (`PROBE_WIDE_SEEN`): else through a scope no wall would be one, and the corners of a room were dark there.
- **On such a surface no look nearer to the eye goes farther than 4 metres** (`PROBE_AGAIN_METRES`): 17 metres
  on it is out of the shed, 6 metres on by the door of a dark room, and it brings the day to the back wall.
  Only those of the outermost grid are as long as anywhere. It has nobody in a shed at all, and shorter ones
  leave a smear on a wall that is as light as the day.
- **Where a shed has one probe or two in it** (`PROBE_WIDEST`, steps over 4 metres) the border for an edge in a
  texel shrinks as the steps grow, and a probe counts the less the farther off the wall's plane it stands. One by
  the way out sees only the middle of the back wall without floor or roof in the same texel, and drew a pale
  patch there. What the last grid says past its end counts as much and no more: under a high roof it would have
  all the say each time that grid draws in, and the roof would blink for who walks.
- **How much of the light is asked nearer follows from how well the best of the eight sees the
  point**: none where one sees it plainly, all where none does, and a little (`PROBE_SQUEEZED`) where
  the only one stands in the gap itself. So no edge shows between the two.
- **A probe in a narrow gap speaks for the gap**: what it says to a surface counts the less the
  narrower the gap is (`PROBE_ROOM`), so it is heard where no other sees and not on the open floor
  beside a ball, where it is not as dark. Its say rises and falls evenly around where it stands: a
  straight rise and fall is a dash across a floor that somebody sees from low down.
- **A probe inside something says nothing**, not that it is dark. Only where all eight are, as under
  what is larger than a step, it is (`gpu/bounced_light_tests.zig` holds a ball, a car and a chair
  against the path tracer).
- **Light from behind** (`diffuse_transmission`) is asked for on the other side, by a look of its own
  (`probe_behind`). A curtain hangs a hand's breadth before a wall and the probes behind it stand outdoors: asked as for a
  wall, their light ended in an edge like torn paper around the window, and at `low` it shone before the solid wall too.
  Each of the eight brings its light by how much nearer than the surface that is which it sees that way: through
  the window it is nothing, under the sill 6 to 7 %, and half of the light comes at `PROBE_BEHIND` (14 %, with a metre
  between probes 3.5 %). What a probe sees is the mean of four places on the surface, 4 cm to each side at
  `high` and 7 at `low`. ⚠ Not of four texels side by side: the fold of the probe's picture gives the edge
  a horn before every row of probes. ⚠ A wider `PROBE_BEHIND` is softer and brings a glow under the sill. Where nobody's
  light comes through, before the wall, in a lampshade or inside something solid, it is three quarters of what the front has:
  so much goes through cloth and is thrown back, half through a dark one and nine tenths through a white one. With less
  a shade's rim has bands (`gpu/bounced_light_surfaces_tests.zig`, "through a sheet before a window"). Past the
  last probes the back has the sky only as far as the front has it: a banner far off in a closed hall shone as in the open.
  ⚠ That place lies a tenth of a step behind the cloth, but ten centimetres at most (`PROBE_BEHIND_NEAR`), and from a metre
  and a half between probes on `PROBE_BEHIND` is less the farther apart they stand. With two metres the place was in the wall and
  with four past it: from 8 m off at `low` the whole curtain had the window's light, and so had a cloth on a bare wall. What is
  left: under the edge of a flat roof such a cloth has a lit rim there, and with three metres and more between probes, from
  about 14 m on at `low` and `medium`, the curtain is as dark before the window as beside it.
  The path tracer draws such a sheet opaque: compare with the light on its back.
- **One texture holds all it asks for**, and it stands where the ambient's table does (`env_brdf_lut`, binding
  11), with that table in its corner: a lit shader has no texture slot left. From the top: the table,
  where each probe stands and the mean of its light; the light, 7 × 7 texels a probe; the same of a
  narrow cone, for what shines; the distances, 15 × 15 texels for two probes.
- ⚠ **Off costs nothing.** `PROBE_LIT` is a pipeline constant: with the field off the pipelines are
  those of a scene that never had it, not one instruction longer, and the picture is the same byte
  for byte (`gpu/bounced_light_tests.zig`).
- ⚠ What `probe_light` costs is above all how many numbers it holds at once, because that decides how
  many places a graphics card works out side by side: hence what the grids before one brought waits as
  half floats. As whole numbers a pass of the picture took 252 registers; it takes 190 now, and from 192
  on a quarter fewer places run at once, which costs a third more. Measure a change to it ("Cost"
  below); a shorter one can be slower. On Linux with an AMD card `RADV_DEBUG=shaderstats` tells the
  registers of every pipeline, and with `RADV_FORCE_FAMILY=strix_halo` as well it does without a card.
  The limits are 144 for `light_asks` and 192 for `light_few`: one more, and a fifth or a quarter fewer
  places run at once, whether the new lines run or not. `ACO_DEBUG=liveinfo` with `RADV_DEBUG=shaders`
  lists what is held where. So the weight of a probe is worked out before its light is looked up, and
  what `probe_ask` wants again afterwards waits packed.
- **A reflection probe's own picture** is taken with bounced light on, and what is drawn with it keeps
  its reflection (`probe_flags.x`). It is taken again when the light has settled after a change, a
  lamp's or an opened door's, and when the camera comes near for the first time, one probe a frame.
  Beside what never stops, as a torch that flickers, light doesn't settle: only the second of these
  happens there, and `realtime` is for a mirror that must show more.

### The picture of the light

To ask the probes costs more than all else a lit pixel does, so the light that has bounced is a picture
of its own, smaller than the frame (`gpu/light_picture.zig`, `shaders/light_picture.wgsl`): at 1920 x 1080
one of its texels is 2 pixels wide and high, and 3 at `low`, which takes half the time. At `low` and
`medium` it is more in a larger picture and never over 4 (`Room.of`): 4 at `low` from 2560 x 1440 on, 3
there at `medium` and 4 at 3840 x 2160. At 1280 x 720 it is 2 everywhere. Of more than 4.19 million texels
(`most_listed`) a list would no longer fit into a binding, so at `high` it is 3 at 7680 x 4320. It is made right before
the scene is drawn, in the same submit, but for rays that are too many for one (`gpu/far_parts.zig`):

```
light_depth                  the depth of all that is solid and the way it faces, without its surfaces
light_air                    the light in the air before that, only where something blends
light_toon                   what toon surfaces ask, only where something is toon ("Toon shading")
light_coarse                 that depth four times over, each half as fine as the one before
light_keeps                  for each texel what the last picture had at the same place, or it is put
                             on the list of those that ask
light_asks                   for each of those one question to the probes: the light, the light in a
                             narrow cone, where the surface is and which way it faces; and from
                             that depth how closed in it is by what it touches
light_few                    the same for the texels that show something narrow, or two things, and for
                             those that the plain question of `light_asks` can't tell
light_far_test, _pick        which texels lie where the probes stand too far apart to know their light
light_far, _gather, _show    their light, from a few rays each and what the pictures before found there
light_gathers, light_shows   the same light evenly along each surface, less that shade
light_few_shows              the last of those once more for the few that have two surfaces or
                             bumps, or lie alone
```

- **A lit pixel takes the nearest four of its texels** (`probe_light_here`), as far as they show the same
  surface: they lie in its plane and face its way. So no light bleeds over the edge of a thing. Three
  gathers tell it for all four at once, and where all four do, as nearly everywhere, the graphics card's own
  filter mixes them.
- **A texel is of one of its pixels**, the upper left one if that shows something. Where another one shows
  something else, as the top of a skirting board, the rim of a rug or a wire, the texel has the light of
  that as well (`probe_picks`), in a place of its own. ⚠ It takes both, and gives up nothing for it: with
  one surface to a texel such a ledge is a line of dashes, or what is beside it has teeth. But where the
  two texels next to it on that side show that surface, it is wide enough to have texels of its own, and
  the pixel has its light from those (`probe_next_have`). That is so at the edge of nearly everything.
- **The way each pixel faces is written beside that depth** (`shaders/light_faces.wgsl`), in 4 bytes:
  smoothly, by its vertices, which is the way it is lit by, and as its triangle does, which is the plane
  it lies in. ⚠ A guess from the depth of the pixels beside it is wrong wherever a thing is a few pixels
  wide: a book's edge gets teeth and a joint between tiles becomes dots. And a round metal thing shows
  its triangles by it.
- **A surface asks towards where it is open** (`probe_open_at`). The shade where things touch knows which
  part of what a surface faces is hidden; the middle of the rest is the normal it asks the probes with. A
  curtain's fold faces the next fold on one side: by its own normal it had the light of the window that the
  other one hides, and dark dabs all along it where a few pixels tell its normal badly.
- **Which probes have a say goes by the surface's own normal where it is large** (`probe_large`), as smooth as it
  is lit, or a round column has a line down every edge between two of its triangles: where it
  goes on flat for a hand's breadth in at least one of the quarters around the pixel, for at its edge it is
  as large. A door that stands ajar has blocks of the sunlight behind it if that goes by the way it asks,
  for near its edges it asks past them. ⚠ What is smaller, a fold of a curtain or a thin shelf, keeps the
  way it asks: by its own normal a fold's flank misses the probes right before the curtain, and a dark dab
  shows. But a surface that has a texel to itself leans halfway to its own normal, however small it is
  (`PROBE_ALONE_LEANS`): by the way it asks alone one texel on the edge of a step found the light of the yard
  outside and those beside it did not, a pale square. Not where two surfaces share a texel: the folds of a
  curtain far away blink as the camera goes by if that counts there.
- **What is only a texel or two wide looks all around itself for its shade** (`PROBE_ALONE`): it has nobody
  on its own surface to share sixteen ways with, and with two of them a wire would have a pattern. A joint
  between two tiles, a page or a wire then has the mean of its light along itself, eight texels to either
  side (`probe_along`): from one row of pixels to the next it is lit, half lit and dark, as its edge
  crosses them, and that would be a line of dashes. The second surface of a texel has the mean of those around
  it as well, for the last pixel of a ball's rim may lie in one that shows the floor. ⚠ But not where its
  reach is less than 48 pixels wide (`PROBE_OPEN_ALL`), as at the end of a wood or a crowd: what is narrow
  there is a few pixels large altogether. And where next to nothing around such a texel shows its surfaces
  (`probe_clutter`), it asks for one of them only: nobody sees there that two have one light, and to ask for
  each cost more than all the rest.
- **At `low` and `medium` only every other texel asks**, like the black squares of a chessboard
  (`light_picture.Asks`). One between them has the light of the four beside it, as far as they lie on its
  surface, when all is made even along that. Where fewer than two of them do, it asks as well, on the list of
  the few, so nothing thin goes without. At `high` every texel asks. ⚠ Those that ask have sixteen different
  looks between them all the same, over four rows of eight (`probe_ask_place`), and a texel shares with all of
  that block. With the eight next to it the shade had teeth under a ball and hard edges under a table, and the
  floor by a door ajar had squares. For it `low` and `medium` show the shade where things touch softer.
- **Those few have a pass of their own** (`light_few`). `light_asks` puts them on a list (`ProbeFew`), and
  a second dispatch, as long as that list, asks for them. ⚠ They look four times as far around and some
  ask twice, and a graphics card goes through 32 texels in step: a few of them among the others keep all
  the others waiting. Most pictures have 0 to 4 % of their texels on it, a hundred thousand cubes to
  the horizon 7 %. It has room for both surfaces of every texel. The last pass has a list like it, for the few to which
  it has more to say than their light (`cs_probe_show_few`), 2.5 % of the texels of those cubes.
- **What asks on is asked again** (`PROBE_PLAIN`). 80 to 99 of 100 texels need no more than the eight probes around
  them, those eight once more without the rule for edges, and how far their surface goes on flat. `light_asks` is a
  pipeline that can do only that: it holds a quarter fewer numbers at once than one with all looks (144 vector
  registers on an AMD card, not 192), and so more texels are worked out side by side. Where a texel would ask nearer to
  who looks, past the last grid, or to the sides of what a normal map turns, it says so (`probe_asks_on`) and goes on the
  same list, from its end on. `light_few` then asks for all of its light from the beginning, so nobody sees which way a
  texel went: `gpu/light_picture_tests.zig` holds both ways side by side, and a list that is full. Of a hundred thousand
  cubes to the horizon 44 of 100 texels ask on at `low`. ⚠ A look added to `probe_light` belongs behind
  `!PROBE_PLAIN` if few texels need it, and has to set that mark in the plain pass.
- **One that lost its light is asked again as well.** While other programs use the card an Apple M5 loses a number of
  `light_asks` now and then, for the 32 texels it works out in step: how well a level finds the place (`clear`) was 0, and
  they were black for a picture, up to four dark dots in a room where nothing moved. Alone it lost none in 1000 pictures.
  ⚠ It goes by the shape of the compiled shader and not by what its lines mean: some changes that have nothing to do
  with it bring it or end it. By the code `clear` is never 0 where a probe has a weight, so that says who lost it, and
  such a texel goes on that list. Since the shader asks that, the M5 has lost none: the list is the net for the next
  change. In `gpu/light_night_tests.zig` a Mac draws a room at rest a thousand times beside other work and holds every
  picture to the last bit. It has to run alone there (`-Dtest-filter=at_rest`), or it can miss one. That sees any number
  lost in the passes of such a picture, also another one. It doesn't see the far rays, the probes' learning, toon, air, or
  other Apple chips.
- **What is far away has light of its own** (`light_far`, `shaders/light_far.wgsl`), below.
- **What stands close by is in the mirror first** (`probe_open_mirror`). Six looks along the reflection, up
  to 1.5 m, say how much of the narrow cone is free, and the texels of a surface share what they find. The
  probes that light a wall far from the camera stand a metre or more apart, and see past its foot. What is
  rough, from 0.8 on, and no metal doesn't look: hardly any of its light is what it mirrors, so that is as shut in as
  the rest of its light. The depth's pass marks it (`PROBE_FACES_DULL`), but nothing that a map, water, a
  coat or a game's own shader may make smoother than its number says.
- **Where hardly one of the four does, a pixel takes such a thin thing's light**, if it is on one, and else
  that of the closest of them: of the texel whose surface is nearest to this one and most faces its way. To
  look among sixteen for a better one cost more than all else a lit pixel does for this light.
  `gpu/light_picture_tests.zig` counts such pixels in a yard with a fence and wires, and follows the light
  along a skirting board, a shelf, a rail, a blind's folds, a mat's rim and the gap between two drawers.
- ⚠ **That depth is of the very pixels the scene shows** (`gpu/light_depth.zig`): without the backs of
  walls, what an alpha test cuts out, and what fades before the camera. Else what one sees through
  there would have the light of what one doesn't. `gpu/light_depth_tests.zig` holds the two depths
  against each other, for all that bends as well.
- ⚠ **No lit shader asks the probes itself.** That costs more than all else a pixel does, and a pane
  over the whole picture would ask two million times at 1080p: 32 ms on an Apple M5. Only light that
  shines through from behind (`diffuse_transmission`) is asked for in the shader of such a layer, and the
  colour of what bumped metal mirrors, which needs no look at what is in the way.
- **What isn't in that depth has the light in the air** (`probe_in_air`, `PROBE_IN_AIR`): what blends,
  glass, water, a crowd's cards, and a custom material that uses `discard`. 64 × 36 cells across the
  picture and 32 away from the camera, each farther than the last, ask the probes once each: how much
  light there is on average, and how much more towards x, y and z. A surface takes from them what it
  faces and, blurred, what it reflects. A cell behind the farthest thing its part of the picture
  shows has the light right before that, so nothing shows of a lit room behind the wall. It is only
  made for a picture that shows such a thing.
- **A reflection probe's faces** have a picture of the light as well, one of their own. A frame larger
  than a texture has room for gets larger texels.
- **Another normal than the surface's own gets another light.** A texel keeps how much more light a
  normal gets that leans one way or the other (`probe_way`), so a normal map and a ball of few
  triangles look as they do when every pixel asks. Metal and what is smooth keep the same of what they
  mirror (`probe_sides`), or the bumps of a metal plate would show in no room but a sunlit one. That is only how
  much lighter or darker, for the texture has no room for more: which colour, a pixel of bumped metal asks the
  eight probes around it (`probe_bump_tint`), once the way it leans and once straight on. A normal that
  leans away from what stands close by has more light as well, for that hides less from it: the joints of bricks stand out
  more towards a corner. ⚠ How the light leans is shared among the sixteen texels as the light is, and each of them finds
  it around another way (`PROBE_LEANS_WIDE`): by its own alone every texel was a dot on a wall of bricks, and a ball with a
  normal map had a hard line wherever the next four texels of what a probe knows begin. ⚠ What the light is smoothed with, its normal is
  smoothed with as well (`ProbeTexel.faces`): the light of eight places on a ball is that of a surface
  that faces as they do on average, and a pixel that turned it from its own texel's normal would turn it
  twice, which are steps on every ball.
- **The light is even along a surface.** From one step of the grid to the next it changes by more than it
  does in the world, for another eight probes are asked, and that would be dashes on a floor. So each
  texel takes the light of eight places around it on its surface, up to a quarter of a metre away,
  sixteen texels side by side take sixteen times eight others, and each then has what they found
  together. A place behind something that stands out of the surface counts for nothing, so no light
  gets around a wall in the picture either. The farthest places have next to no say, and one brings at most
  sixteen times the light the texel has itself (`PROBE_EVEN_BRINGS`). ⚠ The floor by a door ajar goes on
  outdoors in the sun: where every place counted alike, with all it had, that floor had squares.
- **A texel asks in every fourth picture** (`BouncedLight.kept_pictures`, `gpu/light_keep.zig`,
  `shaders/light_keep.wgsl`), and takes over what it had in those between. To ask costs more than all else that a texel
  does, and from one picture to the next hardly any has another answer. It looks up where its place was in the picture
  before, and takes what the nearest of the four texels there had, if that lay in its plane and faced its way: light,
  shade, mirror and way, whole, and what rays found for it where it is far away. Where none did, as for all that comes
  into view, it asks at once. A texel's second surface takes only from second ones: those have the light of what is far
  away by other rules, which go by what the first one hears, so the two of them ask in one picture. What is slim, a twig or
  whatever else is a second surface or has few of its own around it, takes only from the texel it was in itself
  (`PROBE_KEEP_SLIM`): the light of the twig beside it was a dark dot on it for a picture. Slim and new, it asks again in
  the next picture: its first answer can be too bright, and stood on a dark wall as a streak for three. ⚠ Nothing old is mixed with what is new for
  longer than the picture it asks in: that would drag a trail behind whatever moves. What is taken over is
  three pictures old at most, and then gone. Each texel keeps how old it is in the signs of its light, and new ones begin at different ages
  (`probe_first_age`), so that not all of them ask again in one picture.
- **In the picture it asks in it shows the middle of what it had and what it finds** (`probe_shows`), and in the next one all of it. That
  goes for how bright it is; the colour is the new one at once. What it had is held for that picture anyway (`probe_made_had`, below). ⚠ With
  all of it at once a wall changed by four pictures' worth in one: the one beside a sofa by 11 of 255 within a tenth of a second for who
  walks up to it, and not by 10, which is what asking in every picture gives. Bit by bit over all four pictures it fell behind by 10 where
  the camera turns. Around a lamp that goes out nothing is held back, nor where the first answer was a guess from few rays, nor on what is
  slim. ⚠ The texel itself holds that middle, and in the next picture whoever takes it over works out the whole (`probe_found`). Looked up
  where the light is smoothed, at nine texels for each, it cost 0.4 ms on an M5.
- **What has just come into view and has its light from rays asks again in the next picture** (`PROBE_UNSURE`): it has few
  rays until then, and what those happened to find stood on a post for three pictures while one turned past it.
- **Where the light goes on changing, it asks in every picture.** One that asks keeps what it had until then for one picture
  more (`probe_made_had`). If the two are more than a twentieth apart (`PROBE_KEEP_STIRS`), it asks again in the next
  picture, and so do the three beside it, until they no longer are. Without that a room whose door falls shut is 20 of 255
  brighter than it should be, for three pictures. On a strip a few pixels wide one also asks that lies between those four,
  and it goes by itself too: handed on unseen, what it had found for a picture stood on a dark wall as a bright streak.
  It goes by the light and not by what moves: somebody who walks through a street changes the light of a few texels, and
  those alone ask more often. Around a light that has just become another one or goes somewhere (`gpu/light_leaps.zig`)
  every texel asks for as long as the probes still learn it: a lamp that is out would light the wall for three pictures
  more. And so does every texel around probes that hear that something large beside them has opened or closed, or go to
  another place for it (`LightProbes.placedAnew`): their light leaps in a single picture, some pictures after a door has
  come to stand, and that is known before it shows. ⚠ With the old light in three of four texels the wall beside a
  closed door was 19 of 255 off in that picture. Around a door that has stopped they ask for 24 rounds of its probes,
  about a second, for those take the leaf in a little at a time: without that the light there was up to 5 of 255 behind,
  for longer than half a second.
- **A picture asks for all of it** where there is none before it to take from: the first one, a still, the faces of a
  reflection capture, one of another size, one after the light has moved elsewhere or leapt (`Field.anew`), and one
  where what is far away begins anew, as in a world that takes another's place. So does every picture of a film, which has
  to be the same each time, whatever else is drawn meanwhile. With `kept_pictures` at 1 all do, and
  `gpu/light_keep_render_tests.zig` holds the two side by side: at rest, and while somebody walks by, a door opens, the
  camera goes on or turns, and a lamp goes out.
- **What that saves**, on the GPU of an Apple M5 at 1920x1080. Its clock goes up and down with the work, so the last
  column is what the passes of the light save at one clock, told by three passes that do the same work with and without this:

  | | The picture without it, `low` / `medium` / `high` | Less, as measured | Less at one clock |
  | --- | --- | --- | --- |
  | Walking through a street | 13.7 / 21.9 / 26.1 ms | 0.1 / 2.3 / 3.1 ms | 0.7 / 1.7 / 2.6 ms |
  | Walking over a town | 12.4 / 14.5 / 23.3 ms | 0 / 0.8 / 4.0 ms | 0.9 / 1.7 / 2.8 ms |
  | Walking past a lit garage at night | 10.1 / 11.9 / 13.4 ms | 0.8 / -0.2 / 0.2 ms | 0.4 / 0.8 / 1.3 ms |
  | Standing in a furnished room | 12.0 / 18.0 / 23.5 ms | 0 / 1.6 / 2.1 ms | -0.2 / 0.5 / 1.3 ms |

  Indoors at `low` it saves nothing.
- **Level ground in the open past the last grid has the sky without a question** (`probe_keep_open`), where the looks of the
  pictures before are sure that nothing shelters it: what the probes there would say counts for nothing.
- It lies below what the probes know, in their texture, because a lit shader has no slot for another
  (`LightProbes.makeRoom`).

#### What is far away

From about twelve metres on (twenty at `high`) the probes stand three metres apart and more. None of them is in an open
shed, and those outdoors do see its back wall: no rule can tell from what they saw that they don't know its light. By
day it was white, at night a lit garage was black, a house had the colour of the lamps next door, and it changed on the
way there. So probes have no say for such a place. From eight metres on (twelve) they stand a metre and a half apart.
That is close enough for open ground and the fronts of houses, but not for the corners of a room or the two sides of
its wall: a lit garage had dark smears along its edges, and the lawn behind its wall was up to 116 of 255 too light.
There they have no say for what stands under something. The scene itself does.

**On Windows without a graphics card's driver this is missing**: its software driver gets none of these rays ("Traps",
`light_picture.findsFar`), so what is far away has the light the probes tell of, right in the open and wrong in a shed.
Past the last probes the light on the way to the camera has the last word there (`PROBE_FAR_RAYS`): the end of a dark closed hall is dark,
and a street seen from deep inside a tunnel is up to 22 of 255 darker than from outdoors. At `medium` the end wall of a lit closed hall just
past the last probes is about twice as light as it should be (89 of 255 from 105 metres, and 40 from near). ⚠ Left to rays that never went
out, all that light was the sky's, and nearly all of a closed tunnel shone. The log says so once. Everywhere else:

1. **`light_far_test`**: one of four texels sends a ray out from its place, 25 metres at most, and one up from the way
   to the camera. The first says whether something shelters the place, the second whether it is seen from outdoors. In a
   picture with none before it all of them do: a film had every other row of a lawn change in its first second.
   Nearer than the wide grids (`PROBE_FAR_WIDE_STEP`) one of four groups of texels looks in a picture, up from the way
   only where something is over it, and what they saw lasts five times as long (`PROBE_FAR_NEAR_LASTS`). What wasn't in
   the picture before looks at once. ⚠ Whole groups rest, not texels here and there: a graphics card is through with a
   group when its last ray is, and half as many rays in every group saved next to nothing. ⚠ What comes out from behind
   something while its group rests counts as standing in the open until then. Left out it had the probes' light, and a dark
   wall that came into view beside a lit garage had a bright fleck for a picture.
2. **`light_far_pick`** puts on a list what is sheltered and seen from outdoors, and every wall that is: a lit room next
   to it lights the probes there. Past the last probe that is all that looks at anything but the sky: the ground a wall
   faces may lie in its shade, and the sky's light doesn't know. Open ground stays as it is, and past the last probe it
   has the sky's light.
   Seen from indoors rays have all the light that nobody answers for past the last probe: the front of a house across the
   street, looked at out of a tunnel. ⚠ On the way from there to the camera only what the last grid should have found is
   asked for, and not what it leaves where it ends. That way lies in the dark of the tunnel, and at `low` a front 60 metres
   off was a fifth too dark but for its lowest two metres.
   The rays end between 250 and 300 metres. From there on the light on the way has the last word again, and always for a
   pixel's second surface, which has few rays. What is too small to ask for any borrows from its neighbours. ⚠ With nobody
   to answer for it, the end of a closed tunnel 400 metres long had the light of the sky.
   So it is where hardly anything around a place shows the same surface, or nobody has found anything yet: a gap between thin
   poles that has only now come into view has what its few rays found, or what the probes know. ⚠ Without that whoever turned
   round in a dark hall saw a few pixels of sky beside a rail for two pictures.
   ⚠ Where nobody answers for a part of the light, the probes have only the rest of it. Whether they are wrong is asked of
   that rest as if it were all: held as it was against all that the rays find, twice too much light in half of it seemed
   right, and at `medium` the end wall of a hall 105 metres long had 78 of 255, where a traced picture has 52.
   Nearer than the wide grids it is only what has something over most of it (`PROBE_FAR_COVERED`). With all that is
   sheltered there it cost up to five milliseconds more. ⚠ How much of a place's light is from rays has to change bit by
   bit from one place to the next. Asked by whether a probe sees the place, the probes' light lay beside the rays' in
   patches with hard edges.
   **At night what a lamp lights there** has rays as far as the eight probes around it have unlike light
   (`probe_far_unlike`): some stand before the door of a lit garage and others beside it, or behind its wall, and the lawn
   between them has the mean. What a probe sees of the place counts once there, not three times as for its
   light: right behind the wall only those inside the garage were left. ⚠ With rays for all that has more light than the
   sky could give, a wall under ninety street lamps had dark patches a metre wide for seconds after a sign on it came on:
   few rays find much of so many lamps, and the probes around it know them all alike.
   Along the upper edge of that wall they know them unlike, and it has rays. Each of those looks through up to 128 things that
   glow, as beside one of them (`PROBE_FAR_BESIDE_GLOWS`), and not 32 as elsewhere. ⚠ A lamp that no ray looks for is met by
   chance alone, and so bright a find hardly counts until hundreds of rays are known: the edge was too dark for four seconds.
   ⚠ What asks for no rays there leaves its probes' light among those of the places beside it (`PROBE_FAR_PROBES`): without
   it the edge of a patch knew the lighter side of it alone, and light ran along the ground with who ran down a street.
   **Seen from indoors** something is over everything, and most places keep what the probes have, to the end of a hall. But
   a corridor two metres wide between lit and dark rooms had black and white frames from twelve metres on: the probes around
   a place stood in those rooms, and none in the corridor. So the first ray goes to one of its eight probes there, picked by
   how much each counts (`probe_far_hidden`), and a place that something hides from them gets rays (`PROBE_FAR_HIDDEN`).
   One each and in every other picture is enough: the pass takes as long as its longest way, and eight one after the other
   cost more than a millisecond however few places asked. How much is hidden is told by the looks of eight seconds
   (`PROBE_FAR_WITHIN_LASTS`): walls stay where they are, and by those of half a second a pillar in a hall by torches
   flickered. What the rays find counts only as far as chance can't have made it (`PROBE_FAR_WITHIN_CHANCE`): in a hall by
   day the probes are right and smoother, and it got dark dabs. Where they are few, as at the edge of a door two texels
   wide, each counts for more (`PROBE_FAR_WITHIN_COUNTS`). The probes are believed longer for it, up to
   `PROBE_FAR_LIT_ENOUGH` rays. The faster one comes nearer the sooner their light is forgotten
   (`PROBE_FAR_WITHIN_NEARER`): from afar a row of the picture is metres of a floor, and the light before a door lay on the
   dark behind it for who ran there. The rays begin a hand's breadth off the surface (`PROBE_FAR_OFF`): the light in the
   gap over a flat lamp lay on half a metre of the ceiling. The rule holds for the wide grids alone.
3. **`light_far`** follows rays from those texels as a traced picture does, with the sun, the lamps, what glows and the
   sky. From the third thing on chance ends a ray, sooner the darker those things are: a white room without a window
   has much of its light from later ones. The sixteenth is the last, and the eighth in a film. In the open a film's rays
   end at the third thing, with the light that the probes know there. ⚠ Every thing on the way sends out its rays in the
   same few lines of the shader, the first one too: each such line has the whole walk through the scene in it, and
   Direct3D 12's FXC took more than twice as long for the pass while the first thing had lines of its own.
   ⚠ A character is a ball around each joint there, thicker than what it stands for, and a place on their skin lies inside of
   it. So the rays of a texel go out through such a ball (`TRACE_OUT`), and through nothing else that is closed: ending there
   they had no light, and everybody farther than eight metres away, or close to something that glows, had black arms or a
   black face. A place inside of somebody large, in the mouth of a creature, has no roof over it by that.
4. **`light_far_gather`** takes together what eight by eight texels found on one surface, and what the pictures before found
   at the same place (`probe_far_before`). `light_far_show` makes it even and gives it to the texels.

- **The rays go out in parts, each in a submission of its own** (`gpu/far_parts.zig`), and how they are cut changes no
  pixel. ⚠ A still picture sends them nine times over, up to 64 one after the other from every texel, and all in one go that
  took a fast graphics card more than a second at `low` in a closed hall ninety metres long. At `medium` its driver took it
  for hung, and every program lost the card. Few texels take as long as many: what counts is how many rays one of them
  sends in a part. So those are shared out first (`probe_far_cut`), and what they have found so far waits in a buffer
  (`probe_far_sums`), to the last bit. In the first pass that is one ray to a part, and up to four in a small picture. The
  first eight parts are waited for, and by the shortest of them the later passes have eight to a part, or as many as a
  slower card gets in about 50 ms. In a window a texel sends eight at most, but all that have just come into view ask at
  once: there the texels are shared out, up to 260 000 to a part. That is one part up to 1280 x 720, two at 1920 x 1080
  (one at `low`), and eight at `high` at 3840 x 2160, and of those only as many have work as the list is long.
- **What is close to something that glows asks it itself** (`probe_far_beside`, `PROBE_FAR_BESIDE`), near the camera too. A
  probe right beside a flame has its light as strong as it is there, and what stood a step away took that for its own: a
  pillar in a hall had an almost white band, as if it were a lamp, and where no probe stood close the wall behind a flame was
  dark. Which wall it was went by where the grid fell, so each quality showed another one. So within two steps of the probes
  `light_far_test` marks a place (`PROBE_FAR_LIT_CLOSE`), and it takes the way of the ones far away: a ray to a point of what
  glows and one by chance, in every other picture. Each square of eight by eight texels notes the things close to it first, a bit
  each, so hundreds of lamps cost no more than a few. ⚠ All 64 texels go through the list together: with one that went through
  it while the others waited, a street with ninety lamps took up to a millisecond longer.
  - The steps are those of the grids that hold the place, mixed by how much each of them does. ⚠ Not those of the one that
    holds half of it: as somebody walked up to a window the finest grid took over the wall under its sill, the steps halved,
    the lamp in the ceiling was too many of them away at once, and at `low` the wall was 40 of 255 lighter from one picture to
    the next.
    ⚠ Of two wider grids the finer one counts only where it holds more than half: the other one learns later of a light that comes on, and with
    fewer rays the upper part of a wall across a street was up to 13 of 255 too dark for two seconds after a sign had come on.
  - ⚠ Where two grids share a place each loses its own part of the light to the rays (`probe_far_beside_keeps`), the coarse one all of it where
    it is a step of its own from the flame: it has a flame's light much too strong there. While both lost as much, a pillar beside its
    torch was 29 of 255 too light for a moment for who ran through a hall, whenever the finest grid came to it.
    ⚠ And it loses it until it is out, not only as long as the rays have a share by the mixed steps: a pale band ran over that pillar for who
    walked up to it, 15 of 255 within a tenth of a second.
    ⚠ How much each grid counts in the picture is only estimated here, so the light never goes below what the rays found: a wall two to three
    metres from a torch had a dark strip 16 of 255 deep, also for who stood there.
    ⚠ And only as far as the finer one surely sees the place. Where next to none of its probes does, the picture looks farther for one, and
    here the place seems dark: the end wall of a corridor, with a lamp in the room beside it, stayed so for a second after somebody had turned
    round, and then it was a third lighter at a stroke.
  - Where only the wide grids know the place it takes what the two rules say, the larger of both: when one of them alone
    chose, a hall's ceiling had an edge.
  - All the rest of its light the probes do know, so that ray ends at the first thing it meets. ⚠ Only where they stand
    close together (`PROBE_FAR_TRUSTED`): those farther apart have daylight in a closed cave, and its end wall had a blue rim. And
    never what is closer than a step of theirs (`PROBE_FAR_GAP`), there the ray goes on: in the gap between two rocks and the roof
    none of them stands, the one over the roof was asked, and the ceiling had a pale blue patch.
  - What it knew lasts as long as elsewhere, or a wall would shimmer at rest, and goes sooner for who comes nearer, as indoors.
    It goes many times sooner where the rays of one turn say something else, as when a torch is carried past, and at once
    where they plainly do. ⚠ One that asks in every fourth picture has those of several turns together. Counted as one it was
    surer than it may be, and the glow before a garage up to 14 of 255 darker while one walked past. ⚠ Never for one find
    alone, or that would be all it shows, and only as far as the brightest one can't have made the difference
    (`PROBE_FAR_LIT_LONE`): a narrow strip of ceiling has few rays, and took chance for news.
    One find brings at most a tenth of what is known (`PROBE_FAR_LIT_FIND`), but where all of the light is such finds, as from
    lamps behind the doors of a corridor (`PROBE_FAR_LIT_OFTEN`).
  - ⚠ **What glows and is on its way counts as a light that leaps** (`Field.react`), as far as places ask it. A strip a few
    pixels wide has too few rays to say by themselves that its light went: a flame that was carried past a pillar left it on
    the pillar's side for seconds. There a few of them are enough that find light (`PROBE_FAR_LIT_FINDS`). They still have to
    say so: with a short memory alone the strip flickered after the flame had stopped.
  - ⚠ **A quarter of a second after a thing went dark nothing of its light is shown** (`shown_after`), also where it still
    glows by less than one can see (`least_glow`). A sign that a game switches off to a ten-thousandth had half of its light
    on the wall for a third of a second longer. But the places around it go on asking for ten seconds (`asked_after`,
    `PROBE_FAR_BESIDE_DARK`): around a sign that blinks or a broken tube they would begin anew each time it comes back, and
    the wall had red flecks.
  - ⚠ A still picture forgets nothing sooner and has the usual limit for one find. It sends its rays over and over and nothing
    in it changes, and the floor behind a lit door was too dark by a third.
- ⚠ **The probes tell only the light that bounced to a surface.** Where a ray ends at them, the sun and the lamps that shine
  straight on what it met come on top (`probe_straight`). Without them the wall around a sign had a darker disc by day.

A texel that is taken over from the picture before has all of that with it (`probe_taken_over`), so only those that ask
are on the list. ⚠ It isn't given to one a second time: that would have the same light again and again. **What rays find
is the same as if every texel asked**, and four things see to that:

- One that asks sends the rays that have become due since it last did (`probe_far_due`), with the same numbers and the same
  turns as if it had asked in every picture: as a rule those of four pictures from a quarter of the texels. Each has the number
  of the texel that showed the place at its turn (`probe_far_since_turn`). ⚠ With that of now two texels sent the same ray while
  somebody walked and nobody sent another, and the glow on the lawn before a lit garage was mottled. How many each gets
  goes by all of them, taken over or not. ⚠ None goes out twice, however often a texel asks. A ray goes by its number, so one
  that asked again sent the very same one and counted it as another. A post far away whose one ray had met something dark went
  black.
- One that is taken over passes on what its rays have found (`probe_made_far`), for those around it that ask, with how many
  they were and when. Each of those counts them once: only what is newer than its own last ones. ⚠ What a ray
  meets after its first bounce goes by its number, and the sixty-four texels that share theirs have a number each. With only
  those that ask together a texel would always have the same sixteen of them, and far walls stood 3 of 255 off for good.
- What is known of its place goes on in the pictures in which it doesn't ask, from where that place was
  (`probe_far_remembered`), as in the others. ⚠ From the nearest texel it stood still on the screen while one walked past a
  crown by less than half a texel in each picture: 40 of 255 too bright, and right again only seconds after one had stopped.
- Where somebody walks a place out to where only the wide grids are, it is new to the rays though it was in view before. One
  that is taken over there leaves it new and asks in the next picture (`PROBE_FAR_NOTHING`), a picture later than if every texel
  asked. ⚠ Known at once it had one ray at a time in place of the eight that a new one has, and a trunk with seven texels to share
  theirs kept the light of the fine grid for some pictures more: two or three of 255 too much.
- What stands in the open nearer than the wide grids takes a short way out of `light_far_pick`. ⚠ Not where rays know its light and it
  is taken over: its light is theirs then, so the dark lawn beside a lit garage seems to ask for nothing, and what they know of it
  would be gone when it asks.

- **What was found stays with its place**, not with its texel, so nothing swims while the camera moves or turns, and
  after a second there are some thousands of rays in each. The least that a picture brings is a share of its time
  (`far_light_seconds`). Where nothing changes eight seconds last: with two the shaded wall under an awning was stained,
  for one ray in many finds the sunny street. Where a thing moves, a lamp grows dim or the sun goes on fast it is two.
  Where a light leaps it is 0.4, as far as its light goes and as far again (`gpu/light_leaps.zig`), and so it is where
  something as large as a door begins to move or has done so. There no more of the rays from before count than the
  shorter time would have brought: eight seconds have four times as many as two, and a lawn before a door that opened
  stayed dark. So a lamp that goes out is gone in about a second, at every frame rate, and the wall of a garage stays
  still while somebody walks about with a lantern forty metres away. Outdoors who comes nearer forgets sooner. A place
  shares its rays with four texels to each side, and seen from afar the light before a garage lies on more of the lawn
  than it does: who ran there came near with eight seconds of that. By how many metres smaller that part of the lawn
  gets says how much is forgotten (`PROBE_FAR_SMALLER`), so a wall, and all there is in a large picture, keeps more of
  it. After a cut the first picture has blotches, the eighth none that show. ⚠ It holds the world's origin and which
  world it is (`Known`): both change under it. Each of the two pictures it holds has its own size, so a window that is
  dragged, or drawn smaller to hold its frame rate, keeps what it knows.
- **What isn't known for long has its turn up to four times as often** (`PROBE_FAR_YOUNG`), while that makes no more
  than twice the rays there are for all: 25 pictures after a fast turn the lawn before a lit garage was still mottled.
  A place is marked when it comes into view, and one in 60 of them loses the mark in each picture (`PROBE_FAR_YOUTH`).
  By day only what is nearer than the wide grids has it: in a street that one walks along it cost half a millisecond
  more. ⚠ It can't go by how many looks a place has: outdoors they are forgotten as fast as they come, and every place
  stayed marked for good.
- ⚠ **What was close to nothing that glows keeps few of its rays when a light beside it leaps** (`PROBE_FAR_KEPT`): they
  know the light of before, and under the roof over a sign that came on the wall was too dark for half a second. With none
  of them a sign that blinks came back in patches.
- ⚠ **What was there before is asked which way it faced.** In a row of the picture with the floor behind a door is the
  foot of the wall beside it, a few centimetres above its plane. While one walked past, that floor took on the wall's
  light, a little more with each picture.
- ⚠ **Close to something that glows a place gets what it knew by where it lies alone**, not by how many rays each of the texels
  around it had. A strip of wall beside a torch that a pillar has just uncovered knows few rays and its brighter neighbour
  many: counted by those it was given the neighbour's light anew in every picture, and was 80 of 255 too light. It counts as
  many rays as the one that has fewest lets it, and where half of it was out of sight for no more than six
  (`PROBE_FAR_HALF_SEEN`). ⚠ That only where its light is gathered, and as a limit: with so many fewer in each picture a strip
  two texels wide, of which half is always out of sight, soon knew nothing. ⚠ Nor where the surface ends on both sides, or is a
  texel high, as a step or the front of a shelf: such an edge never knew more than six rays, and fell into light and dark pieces.
  ⚠ One with less than a ray counts as much less: it knows its light from other surfaces.
- ⚠ **It is read from four rows, not from two** (`probe_far_remembered`). Down there one row of a floor is metres behind the
  next. While one walks up to it, turns or looks up, a place lies between two of them in every picture. Mixed of those two
  each time, the light ran from row to row: at 60 degrees a second the floor behind a door went from 32 to 47 of 255, and
  took three seconds to come back. Between two rows the light goes the way it comes and leaves there, and never past either:
  a sharper curve made that floor too dark. Where one of the four shows something else, two have to do.
- ⚠ **A wall beside something that glows is read from four of each row as well** (`probe_far_remembered_aside`, of the two rows it
  lies between). One sees it aslant, so from side to side a texel of it is decimetres from the next, and between two of them it is
  never as light as halfway from one to the other. Mixed straight in every picture, the glow of a torch grew while one ran up to
  it: a metre away the wall went from 173 to 220 of 255, and came back a second later. ⚠ Only a wall that one sees
  aslant (`PROBE_FAR_ASLANT`). From the front a texel of it is centimetres wide. There it is mixed of two, each by how many rays
  it has: by place alone the jamb of a door down a corridor had bands. Both go the same way through the shader: where
  neighbours went two ways a graphics card took both, for nearly twice as much.
- ⚠ **One that doesn't ask has what the nearest one beside it found** (`probe_far_beside_on`), of those that show its surface.
  The first that did was the next one of the row, and along a wall seen from the side that is metres farther on, too far to
  count: the wall beside a lit garage had the garage's light in a line a texel wide, also where every texel asks.
- **What glows is asked directly, as a lamp is** (`probe_far_ask`). Few rays meet a small panel by chance. The wall it lights
  had blotches that drifted, and was as bright as day where a ray had met it, just after it came into view. So each place
  sends a ray to a point of one thing that glows, chosen by how much it could bring there, on a side that is seen from
  there (`TraceScene.listGlows`). A ray that meets it by chance has its light as well, and the two share it by how likely
  either was to find it, so none of it counts twice. Of more than 32 things each picture asks every so manyth, and chance
  finds the others.
- **What one ray in thousands finds counts as if one in 165 did** (a third, `PROBE_FAR_FIND`, of `PROBE_FAR_SELDOM`),
  and for a third of all that is known where rays are fewer, down to 64 of them. From a dark lawn one now and then gets
  into the narrow gap between a garage's lamp and its ceiling, and brought as much light as all the others in two
  seconds: the lawn had a bright fleck, and a strip of ceiling three pixels high was lighter for as long. The others may
  have found nothing at all, so what the probes have counts as one of them. Two in one picture are held back together
  (`PROBE_FAR_PAIR`), or the second got past and the ground down a street had a fleck. ⚠ With no other ray beside it a find counts
  in full. A post one texel wide has none when it comes into view: held against nothing it had none of its light, and
  then stayed dark. And of a few rays a third is less than one texel brings: held to that, a post was half as light as a
  moment later.
- **What has just come into view shows the probes' light until it has rays enough** (`PROBE_FAR_ENOUGH`). Beside a texel of a
  wall there are others to share with, beside one of a twig there are none: while one ran down a street, posts and twigs were
  dark in one texel and light in the next. ⚠ Where the probes are wrong that has to end sooner. They have a lit garage's light
  on the other side of its wall, and the barn beside it had a bright stripe for some pictures. So the farther the two are
  from each other the fewer rays it takes: 64 where they agree, few where the rays find many times as much. ⚠ That they find
  less may be chance: of ten rays from a twig only one or two may get out between its neighbours, and it was black for a
  picture. So there it goes by how unlikely that is (`PROBE_FAR_CHANCE`): four rays that find nothing are sure of it, of a third
  of the light it takes 32. Those that the texel itself sends in one picture don't count for that, because they all leave from
  one place, and between two twigs that cross that is a gap where none of them finds anything. All others count that its mean
  is of, so a wall is sooner sure than a twig. And it goes over by how many times as light one is, not by how much: a tenth of
  what is a thousand times too light still shows. ⚠ Close to something that glows one ray of its own is enough: what the probes have
  is several times too much there, and a wall that a pillar uncovered beside a torch began with it. And what is lighter than
  they say is believed at once, also where the place knows it only from the texels beside it: in a lit garage they have far
  too little, and every second row of a strip that a post uncovered was dark, by up to 129 of 255. ⚠ Where that surface isn't
  there three cells to either side two things differ. Its light is smoothed with the cells right beside it: farther off nobody
  answers for its few rays, and single rows of such a strip were up to 60 of 255 too dark for a picture. And one ray that found
  less isn't enough: the edge of a far door is lost and found again in every picture of a turn, and up to four tenths of it were
  dark.
- **A lucky find lights nothing up that has just come into view.** At night the side of a post, seen from its front, is a texel
  wide now and then, and has nobody beside it. One or two of its eight rays found the lamp of a garage, and it was as bright
  as that for a picture. So the two that found most count there for no more than all the others and what the probes have. And
  its rays leave from where a pixel shows it (`probe_far_shown`): a texel says where its surface is at its first pixel, and
  half a metre beside the post they had the light of what is behind it. ⚠ Only for one that is alone (`PROBE_FAR_ALONE`): from
  a gallery in the shade one or two of eight rays find the sunny street, those are most of its light, and it was too dark for
  some pictures. A post's edge that comes into view lies on the same surface as the post, so what counts is how many texels
  of that surface have rays in this very picture. The gathering knows that, and the light's signs tell it how much would be
  left without the two (`probe_far_with_left`).
- ⚠ **A find counts once** (`probe_far_goes_on`). A lucky one is held down only as long as it is one: where few rays are known yet,
  a second one is believed (`PROBE_FAR_PAIR`). One ray in very many gets into the gap between a lamp and its ceiling across the street,
  and twice over that made the dark outer wall of a lit garage as light as its inside, for a tenth of a second while one ran. Who comes
  nearer has more texels on a surface than before, and two of them go back to one, in two ways:
  - A texel that doesn't ask keeps what its rays found for those around it, and takes that from the nearest texel of the picture before.
    Two beside each other took the same, up to one texel in eight. So it goes on in the one alone in whose part of the picture its place
    lies now.
  - A ray that comes late has the number of the texel that showed the place then, so two send the same one, in one picture or some
    pictures apart. So only its first way goes by that number, which spreads those of eight by eight texels evenly. All after that goes by
    the number of the texel it is now, and while somebody moves by the picture as well. Where nobody moves the two are the same.
- ⚠ **Each texel counts for the rays it had itself**, which `cs_probe_far` puts beside its light. What has just come into
  view sends eight and one that is known a single one. Where the gathering took its own number for all of them, one ray that
  had found nothing counted for eight, and a twig in the light went black for a picture or two.
- **It settles where a still picture has it.** Mixed with a little that is new in every picture and cut to a half float each
  time, a wall far away was two to three hundredths darker: `probe_far_rounded` rounds it either way. And each chance of a
  ray's way turns by itself from picture to picture (`probe_far_drawn`): turned together they met the same few ways in
  however many pictures. In a white room a still picture has a little more light all the same, for it follows a ray to
  the sixteenth thing.
- **What is known ages, and no single picture ends it.** A wall three texels wide has a picture now and then in which
  none of its texels looks. Cut down to a multiple of what that one found, the memory was gone, and the wall was white for
  one picture.
- **A still picture**, and the first of a film, knows of nothing before it and sends its rays nine times.
- **Texels count for each other by how far apart their places are** (`PROBE_FAR_REACH`), not by how near they are in the
  picture. Down a tunnel or on a floor seen from low down one texel is metres from the next, and with all of the block the
  tunnel had one light from its mouth to its end.
  ⚠ But seen from indoors a place that has just come into view asks farther around until it has rays enough of its own
  (`PROBE_FAR_LACKS`), six times as far, or three times close to something that glows, for about a second. Far down a corridor
  one row of the floor was farther from the next than that reach: each showed the few rays of its own or, where they said too
  little, the probes' light from the lit rooms beside it. Round a corner the corridor came into view with stripes and white
  spots, for a quarter of a second. Not in a still picture, which has rays enough at once, and not seen from outdoors: a lit
  garage was a little darker behind every post. Not for longer than that second either: beside a torch light is forgotten so
  fast while one moves that rays are few all the time, and the walls there were too dark for good. Nor where a light has just
  leapt: few rays are left there too, but of a place that is in view, and the light behind a door that opened was spread over
  the dark beside it and came up later.
- **Where one lit window or garage lights a place the probes are believed longer** (`PROBE_FAR_LIT_ENOUGH`). One ray in
  a hundred finds that light, and until one has, all are too dark alike: what a post had just uncovered of a wall at night
  was a dark patch. So rays that find less than the probes have need eight times as many to say so. The probes tell where
  that is, by having more than the open sky could give (`probe_far_lit_by_few`), and only the first of the wide grids is
  good enough for it. ⚠ Not by day: there light comes from everywhere and a few rays are right, and what came into view
  while one turned had too much of the light of the sunny street, which the probes gave it. Nor where rays find a
  tenth of it and less (`PROBE_FAR_LIT_LESS`): the side of a post that turns away from the garage is dark.
  ⚠ Nor beyond what the same surface has beside it (`probe_far_beside_it`), by the nearest place in its row that knows its light,
  also on the other side of what stands before it. The probes have the garage's light behind its back wall too, and the strip of
  that dark wall a post had just uncovered was as light as the garage for a picture, and had light dabs for eight more. It can only
  get darker by that, and only until rays of its own find more. So the one beside it has to know more than it does, four times as many
  rays: a strip of a house in the light of a garage was black as long as others that had just come into view hadn't found that
  garage yet. And it is a metre off at most, where the same probes are wrong in the same way: the fronts of all houses in a street
  are one plane.
- **While one runs, rays go on by themselves in such a place** (`probe_far_runs`, `PROBE_FAR_ITSELF`), and a find counts in
  full. The probes ahead are new then and take seconds to have all of that light, so what rays had from them at the third
  thing was too little, and a wall behind a tree was too dark. Not for who walks or stands: the wall across from a garage
  is even because its rays end at the probes.
- **What has more light than the open sky could give is asked at once** (`probe_far_brighter`). Else a place is asked only once
  test rays have met something near it, and after a cut few have looked yet. The probes had the light of a lit garage on the
  lawn beside it, and for twelve pictures that was a bright dash. At rest that is up to six in a hundred more places, by day
  less than one, and a picture's rays are as many as before. A black sky counts as a very dark one
  (`PROBE_FAR_SKY_LEAST`): held against nothing all light is too bright, and seven times as many places asked.
- **Rays have all the say soon after they begin** (`PROBE_FAR_SOON`). Where a finer grid gives way to a wide one the
  probes' light is part of either, and rays took the place of no more of it than the wide one had: up to a quarter of
  that was left. A probe four metres off saw into a lit garage past its corner, and the end of the next house had a
  patch of that light, at rest and more so while one ran up to it. They have it all after the first quarter of that way,
  before the wide one says much. ⚠ What has just come into view keeps the longer way (`probe_far_say`): its few rays are
  held down, and alone they left a post too dark.
- **In the open they may be farther apart** (`PROBE_FAR_WIDER`, `PROBE_FAR_APART`). One ray in a hundred goes over from
  the front of a house into a lit garage across the street, and that wall was cloudy, however long one stood there. Seen
  aslant a texel beside another is metres away, so next to none counted for it. How open a place is says how much of the
  sky it sees (`probe_far_open`). ⚠ Not under a roof: behind a hangar's door light changes from one step to the next,
  and with the same reach it was washed out there. Nor for a texel without rays enough of its own: with those of the
  next post along the street it seemed to have them, and was lit like that one for a picture. And most of what was left
  came from what rays find late on their way, which is why they end at the probes: not sooner than at the third thing,
  or a front in the shade lost the light of the sunny ground before it.
- ⚠ **What is that far off and much brighter doesn't count** (`PROBE_FAR_ALIKE`). Only two places on the way there are looked at
  for something in between. The side of a garage is a few pixels wide from its front, and the lawn beside it is on one
  plane with the lit floor: it was lighter than 100 of 255 where it is black, at rest. And the light of a sign on a wall
  was frayed and went on under its ledge. An even wall is never three times as bright a few texels on, but for chance.
- **Texels go together by the way they face too**, not by their plane alone (`probe_far_alike`): the jamb of a door is a
  few centimetres deep, and the wall beside it lies no farther from its plane. The floor on both sides of a wall is one
  plane as well: what has something else in between, as one sees it, doesn't count.
- **A shelf a pixel high has the light found right behind it.** It is the second surface of its texels, which have rays for
  the first alone. In the open, and more than two metres before that (`PROBE_FAR_TOGETHER`), it keeps the probes' light.
- ⚠ **The sun's own shadows end sooner.** Past `shadow_distance`, 40 m by default, it shines through the roof of a house
  onto its back wall and hides what is found here. A game that shows houses from afar gives its sun a longer one.
- **The price goes by what is on the list**, and it has a limit (`far_rays`). What has just come into view gets up to
  half of that first, eight rays each at most. A place that is known already gets one ray, or more of them where few
  ask: a garage far away is a few pixels, and few rays meet a small lamp in it. Where there are more texels than rays,
  blocks of sixteen by sixteen have their turn in one of 2, 4, 8 or 16 pictures (`probe_far_due`), and nothing is
  gathered for the others. In a room there is only the test. What rays have nearer than the wide grids costs an Apple
  M5 at 1920x1080 no more than 0.2 ms at `low` and `medium` before a lit garage, in a street and in the open field, and
  0.5 to 1 ms while one walks past that garage at night. At `high` it is 0.75 ms before the garage, about one in the
  field and two on that walk. A street costs a millisecond less there, for `high` has no more rays than `medium`.
- ⚠ **Where rays begin can be inside of something.** A hundred metres away they begin twelve centimetres off their surface,
  and a house may stand two over its lawn: a pixel that looks under its edge had all its rays in there, and a black line lay
  along the foot of the house. Such a texel finds nothing (`probe_far_inside`), and has the light of those beside it. ⚠ That
  is asked in every picture. Asked only of what is new or shows more than 25 cm of its surface, a fence of slats three
  centimetres apart had brown stripes for whoever stood 20 metres before it: the side of a slat sent its rays out of the next
  one. Beside something that narrow, a slat or a twig, up to 15 cm, they begin at a quarter of that way (`probe_far_begins`):
  all of the fence would have the light of others. Not beside what is only thin: under a deck that would be the gap over the
  lawn. Nor beside what glows, however slim: over a lamp that is the gap to its ceiling, which was white around it after a turn.

### The shade where things touch

The probes stand a step apart, so what is nearer to a surface than that keeps light from it which
they still have: a wheel or a foot would float. `shaders/light_contact.wgsl` finds by the frame's own depth
how closed in each surface is, in every picture with bounced light, and the picture of the light is
darkened by that. No field turns it on or off.

- **Only light that has bounced gets less.** What the sun or a lamp lights stays as it is, and so does
  what glows. "Ambient occlusion" (`ssao`) darkens all of a pixel instead, so it is for the look and
  not for this.
- **Each texel of the picture of the light looks around**, on two ways across the picture and back, as far as
  85 % of the finest grid's step, 0.75 m at most. It ticks off in 32 equal parts of its light which of them
  something stands in (Therrien and others 2023, "Screen Space Indirect Lighting with Visibility
  Bitmask"). A thing counts as 0.35 m thick, so light still comes in behind the edge of a chair, and as
  0.6 m where it hangs low over the surface, as the bottom of a boat; but right beside the surface as no
  more than 0.1 m (`PROBE_OPEN_EDGE`), for a round thing is thin at its rim. What the next place out sees
  past to something well behind is a leg or a post, and no deeper than three times as far as it is to the side
  (`PROBE_OPEN_SLIM`). ⚠ As a slab 0.35 m deep it left a dark smudge on the floor beside each leg of a table.
  The places on a way, six at most,
  are each at least twice as far off as the one before it, so the nearest are a pixel or two away at any
  size of the picture, and far from the camera, where that way is a few pixels long, there are two or three.
- **The farther off a place is, the coarser the depth it is looked up in** (`light_coarse`): of four levels,
  each with the farthest of two by two of the one before, the one that has a texel for about a third of the
  way there. ⚠ By the finest depth a thin thing far off, as a table's leg, stands there for one of sixteen
  texels and not for the next, which are blots all under the table. The farthest of a block has no leg,
  but the table's top. And each look lands somewhere else in as wide a block as that level's texels are,
  or the blocks' own steps show as streaks. Where is told by the texel alone, never by the frame, so what
  stands still doesn't flicker.
- **Sixteen of them look sixteen ways, each from another distance on**, four by four in a pattern that
  repeats (four rows of eight, where every other one asks), and each then has what
  all sixteen found (`cs_probe_show`), so no grain and no streak is left. ⚠ Those whose ways lie side by side
  begin far apart (`probe_ask_turn`): with one beginning for four of them, what stands just there hides
  all or none of a quarter, which is a dab. Only those on its own surface
  have a say, by the plane it lies in and by how far along it they are.
- **What is half closed in has more than half of the light**, since what stands in the way is lit too.
  Next to where things touch, what is in the way is dark as well, and it has less (`PROBE_OPEN_SHUT`).
- **A rough surface's shine gets less too**: it is the same light, and seen from low down a lot of it.
- What has the light in the air has no such shade, nor has what is so far away that the step is under two
  pixels wide, a reflection probe's picture or a path traced one.
- Only what the picture shows can keep light away: at the picture's edge the shade fades as what
  throws it leaves.

### Stills and live pictures

A picture that is read back (`zigame screenshot`, a test, a thumbnail) has probes
of its own. They forget everything, learn from nothing until they rest, and then the picture is
drawn: it is the same every time, whatever was on the screen before. That takes about a second. It
also takes its own captures for the `ReflectionProbe`s, because they show the light around its
camera, so it leaves a window as it was. A window's probes learn while it is drawn, a few rays a frame.

The pictures of a recording (`zigame capture --replay`, the editor's Record) have probes of their own
that go on from one picture to the next, as fast as a window's would. So their light doesn't flicker,
which stills one after another do: a camera a millimetre farther on settles on light a little
different. Only the first picture and one after a cut wait until all is learned. The run is the same
every time, and so is its light (`Session.film`). A window goes on afterwards with the light it had.

A photo that a game takes of itself (`zigame.photo.take`) has the light its window shows, as far as that has
come, and waits for none. It is drawn up to 32 times, but the probes learn nothing from any of them, and the
window goes on as if there had been none (`bounced_light.Photo`). Where a lower picture quality makes less
light than the scene asks for, the photo has the lesser light as well: the game stands still while a photo is
drawn. For all of the light take the picture with `zigame capture`, which waits for everything. Where the
window's light is of another place, in the step after a leap or a change of level, or where there is no
window, the photo has a still's light. Its first drawing makes that, and the others keep it.

So have the pictures that are drawn to be measured (`zigame perf`, `bench`; docs/TESTING.md → "Why is it
slow?"), which learn as a window's do. A lamp the report puts out to find out what it costs stays lit in
the window beside it.

### Coming in behind the frames

The light has 25 passes of its own, and every surface that reads it is drawn through another form of its
pipeline. A driver that has kept them hands them over in a moment. One that sees them for the first time can
take half a minute, and a window that is empty for that long looks broken. So a live window, a game's or the
editor's preview, never waits longer than about a second for this light (`gpu/light_behind.zig`):

- **The first picture waits a second at most**, a quarter of one for the pass that takes longest: when that
  one was kept, so were the others. If all is there by then, the light is in the first picture.
- **Else the frames are the ones with `bounced_light` off**, pixel for pixel, until nothing of it is missing.
  Workers make its passes, and then the other form of whatever the frames are drawn through
  (`pipeline_share.Twin`): surfaces, decals, crowds, effects, lit fog, a game's own shaders.
- **Then the probes learn for up to two seconds**, unseen, and the light comes in over two thirds of a second. It
  begins at nothing for all that has it, polished floors, metal, glass, fog and smoke as well: each has as much
  of what it would have without the light as the light still lacks (`probe_lacks`), by the rules it has then. A
  `ReflectionProbe`'s picture goes over as slowly. From one to the other it goes evenly by how bright that is
  on the screen, and a frame brings a tenth at most: no step, however dark a hall gets and however slow the
  machine is.
- **A game that goes from `low` to `medium`** keeps `low` until `medium` is ready, and then has it. One that
  switches the light on has it come in as at the start.
- **What comes into a scene that has the light has it from its first picture on.** A frame waits for a
  pipeline that nobody foresaw, as it does in a scene without this light ("Spikes").
- **A picture that is read back, a recording and a measurement wait for all of it**, `zigame run --watch`
  too, so they are the same on every machine.
- **But what somebody asks for beside the editor's window doesn't hold it.** A checkpoint's picture (docs/HISTORY.md → "Pictures"),
  the preview's own button, `/screenshot` and `@screenshot`, and the agent's `screenshot`, `capture`, `probe_pixels` and `play_look`
  wait until a second after the light was asked for, and then have the light that the window shows (`light_behind.reaches`,
  `Session.window_light`). They are of the moment they were asked for either way, and the agent's answer says when light is missing, so
  that it takes the picture again a little later. A golden picture and a timeline's strip wait for all of it. So do the others while the
  window draws no frames that could bring the light: when it is hidden, or another agent's view has the whole pane.

### Cost

`zigame perf <dir>` tells it as one cost, `bounced_light`, and
`zigame bench <dir> --render 1920x1080` lists the passes. `probe_rays`, `probe_blend` and `probe_shows`
are what the learning takes, nothing once every probe near something has had its rounds. For about 20
seconds after a change they go on by turns, while the picture hardly moves. What the surfaces ask
goes on for as long as the light is on, in `light_asks`, `light_few` and the passes beside them, and a little of it in `main`: every lit
pixel looks at eight probes, at sixteen where two grids meet. A pixel in a gap looks at up to 24 more,
0.2 to 9 % of a picture's do. `light_contact` is the shade where things touch: half as wide and high
as the picture, and as dear in every scene. In the first 300 pictures after loading all of it together
adds 3.0 ms a frame at `low`, 4.3 at `medium` and 6.8 at `high` in a furnished room, 2.5, 3.5 and 4.7 in a kitchen, and 4.5,
5.7 and 7.7 where four figures stand in the room (a Radeon RX 6800M at 1920x1080). About a quarter of that is the learning,
and goes once the light has settled. An Apple M5, whose graphics are built into the processor, pays clearly more: at `medium` and
1920x1080 the light's own passes take about two thirds of a picture's time in the furnished room (9 to 10 of 13 to 15 ms) and five
sixths in the kitchen (9 to 13 of 10 to 15 ms), walking and standing. While the camera stands in the kitchen, 5 to 6 % of a picture's
time go to the gradual change from the finest probes to the next. Once it has stopped, the probes there are through within a few
pictures; in the furnished room they go on by turns for about twelve seconds.
On the processor what moves counts, not what is there: ten thousand things that stand still
cost next to nothing, and most of what five hundred moving ones cost goes to finding out which
probes they light.

`gpu/light_gate_tests.zig` holds five scenes (`tests/light/`: a furnished room, a courtyard, a cave, a
street at noon and at dusk) against the path tracer's pictures of them. Open them in the editor to
see what it does. It moves the room about by eighths of the probes' spacing too: what stands at a
window has its light wherever the probes come to stand. `gpu/light_even_tests.zig` holds how evenly
light comes and goes: how far apart squares side by side are on their way, in every picture of the
first second.

### What is left

A crowd and mesh particles take bounced light but throw none. Nor does cloth, and it is in nobody's
way: a curtain that has to darken a room needs a board behind it. Glass is not in the way of light and
doesn't colour it, whether it blends or has more than half of `transmission`, and throws no shadow, in a
project from 1.0 either ("Glass lets light in"); where a map says which part of a material is glass, all
of it is in the way. Of the depth in a surface and what wears it rays
know nothing: snow throws no more light on than the ground under it. Fog throws no light on, doesn't
dim what the rays bring back, and farther away than `air_distance` has the sky's light even in a tunnel. A lamp much smaller than a
grid's step that lights a corner behind furniture lights it softer than it should. Under what stands
lower over the floor than a grid's step, as a sofa, the shade is a little lighter than it is where
the thing touches the floor. A room shut but for a gap of a few centimetres is darker
than it should be: no probe stands where that light comes in. A mirror indoors is as blurred as the
probes know the room. At `low` a groove one or two pixels wide breaks into dashes, for a texel of the
light covers more than it: who wants the finer light picks `medium`. At `low` one compartment of a shelf may be a little
darker than the next, where a probe stands in it and only those out in the room see into the others.

## The scene rays are traced through

Bounced light and the path tracer ask what a ray meets. Neither needs a graphics card that traces
rays: compute shaders walk trees of boxes, on every GPU the engine runs on and in the browser.
`gpu/d3d12_fxc_frame_tests.zig` builds them with Direct3D 12's old compiler, and says what takes
it over a second; `node tools/web/check.mjs` draws a scene with them in Chrome.

| File | What |
| --- | --- |
| `gpu/trace_bvh.zig` | the tree: four boxes to a node, 64 bytes, built on the CPU |
| `gpu/trace_mesh.zig` | a mesh in the order of its tree: 64 bytes a triangle, and the nodes |
| `gpu/trace_scene.zig` | meshes, the instances of them that stand in the world, the lights |
| `gpu/trace_pool.zig`, `gpu/trace_tiles.zig` | the one buffer all meshes share, and a small copy of every material's pictures |
| `gpu/trace_collect.zig` | what a `World` has in it, told to a `TraceScene` |
| `shaders/trace_scene.wgsl` | the walk, and what a surface is where a ray met it |

**Two levels.** Every mesh has a tree of its own, built once and off the frame where the build has
threads; until it is ready rays pass where it stands, or still meet what it takes the place of, as
ground does that gets finer around a camera. Two more trees lead to the instances: one of what
stands still, made again only when enough has come or gone, and a small one of what moved lately.
That one is stretched around its things every frame they move, and made again when they are others,
when it has got loose, or after sixteen frames. Moving a mesh writes its record and that small tree,
never a triangle.

**A ray always comes to an end.** A walk takes 16,384 steps at most (`TRACE_STEPS`), more than four times what a
wood of 2,000 crowns with 40,000 leaves each needs, and it stops where more nodes wait than there is room for
(`TRACE_STACK`). A sound tree never gets there. A damaged one may lead back to itself, and a card that goes
round in it for ever is taken from the program: so what was met until then is what there is.

**A pass that traces** gives its bind group 1 to the scene (`TraceScene.layout`, `bindGroup`),
includes `shaders/trace_scene.wgsl` and calls `trace_closest`, `trace_closest_within` (from a place that may lie
inside of a thing), `trace_seen` (what a camera sees),
`trace_blocked` (what a shadow asks) and `trace_surface`: position, normal, colour, metal, roughness
and glow, vertex colours and pictures included. Rays in hardware would replace `trace_walk` in that
file and the trees behind `trace_scene.zig`, and nothing that uses them.

**What is in it:** the built-in shapes, glTF models, `Terrain` from noise and from height maps, voxel
ground, planets and what is scattered on them, water nobody sees through, skinned characters, and cloth. A volume
set into a landscape is its ground for rays as well: the map is open there, and what nobody dug has
the landscape's materials.
Light that bounces needs less detail than a picture does, so it gets a model's coarser detail level
where that strays little, ground in wider steps farther off, a character as a rounded box around
each joint (`Surface.ball`, "What is far away"), a face at rest whatever shapes it wears ("Morph targets"), and no cloth. A traced picture has
every one of them as it is drawn, shapes for this picture alone too: it moves the triangles itself
(`wornOf`), for no ray reads the vertices a frame draws. **What isn't:** see-through surfaces, water one sees into, sprites, particles, decals, the depth in a
surface, its detail map and what wears it, crowds, what a `TerrainScatter` grows, the copies of a `ModelScatter`,
the waves of water, pictures on a second UV set, and what a custom shader does to its surface (the `Material`'s
own values stand in for it).

⚠ A world is listened to, never rebuilt: a frame looks at what was written or moved since the last one
(`World.changesSince`, `WorldMatrices.movedSince`) and at nothing else, however much there is. What
moved, came, went or got another mesh is there in the same frame; another material once the collector
gets to it, a thousand things a frame. `trace_collect.zig`'s `listen` is the one place that decides
whether something has to be looked at again, so a new way of drawing a mesh joins there.

Everything fits WebGPU's default limits: two storage buffers, one uniform buffer, one texture. A world has
room for 120 MB of triangles, about 1.6 million, and 800,000 things. What finds none is left out, the log says
so once, and it comes in when something else goes.
Pictures take 384 MB at most. For bounced light each is copied into 64 x 64 texels. For a path-traced
picture it is 1024 x 1024 while there are 96 at most, and 512, 256 or 128 with more: 6,144 fit in, and of
more than those the log says once how many are left out.

## Path tracing

`zigame screenshot <dir> --path-traced [<samples>]` (the `screenshot` tool's `path_traced`) makes the
picture as light itself would: from every pixel paths are followed back from surface to surface,
each lit by the sun, the lamps, the spots, the sky and what glows, with soft shadows, until they find
the sky or fade out. 256 samples a pixel take seconds; more take the grain out of dark corners. It is
for a still: a picture for a store page, or to see how far the live light is from the right one.

It is also what the engine's quick lighting is held against. Surfaces answer light as `pbr.wgsl`'s do,
so its picture and the drawn one differ only in how light gets around, but for what the list below
names. Two things keep it honest
(`gpu/path_tracer_tests.zig`): inside a closed box that glows the light has to be `glow / (1 -
colour)` everywhere, and a floor under a glowing panel has to be as bright as the integral worked
out by hand.

- It draws over the opaque part of the frame, at every pixel of the picture whatever the project's
  "Render scale" is. Glass, sprites, particles, decals, the HUD and post-processing come after it, as over
  any other picture.
- The sky behind it and the fog and haze before it are the drawn picture's own (`shaders/path_shown.wgsl`).
  On its way from one surface to another light goes through none.
- An unlit surface, a crowd, what a `TerrainScatter` grows and the copies of a `ModelScatter` keep their drawn
  look. No ray meets the last three, so the ground under those trees is in the sun. A toon material looks like the plain one it is
  made from, and so does one with a custom shader. Of a material's layers (clear coat, sheen, brushed
  metal, a thin film, a coloured highlight, light through leaves) nothing shows, nor of the depth in a
  surface, its detail map and what wears it: car paint, velvet, trees, deep stones and snow look better
  drawn.
- `ambient_intensity` scales the sky's light on matte surfaces, `reflection_intensity` on glossy
  ones, as in the drawn picture. With no `Environment` an even sky of the flat ambient's strength
  stands in.
- After a matte bounce a surface is at least 0.3 rough and the sky a little blurred: bright specks
  from light no picture could show with so few samples stay out of it.
- The graphics card gets it in pieces of about 50 ms (`gpu/path_pieces.zig`): it draws nothing else
  while it makes one, and after two seconds a driver takes it for hung. A piece counts by the card's own clock,
  so what other programs draw meanwhile doesn't make the pieces smaller. A card without one, or whose clock
  doesn't keep pace with the processor's, is timed by the processor's: there the picture takes much longer
  beside others. If the card stops answering all the same, the picture ends with an error that says so,
  unless wgpu-native ends the process first ("GPU errors").
- In the editor the agent's picture is made between the window's frames, for about a third of the time
  and for more of it while the window is hidden (`ops/path_trace_background.zig`, `gpu/path_job.zig`):
  the game goes on and other calls are answered. It shows the moment it was asked for, but for what is
  drawn over it as it is when it is done: the HUD, the screens, the debug layers, crowds, GPU particles, and
  cloth, which can be there twice if it moved meanwhile. A second one waits its turn. What
  would keep the agent waiting for minutes, more than 600 million paths (289 a pixel at 1920x1080) or a
  picture larger than 3840x2160, is left to the command line: the answer spells the command out.

## Shadows

### The sun

**One** orthographic cascade by default, 4096², one extra render pass. The depth map
occupies 64 MiB, up from 16 MiB at the previous 2048² resolution. A sun can ask for up to
four (next section); one cascade is exactly the path described here.

- **Fitted to a sphere, not a box.** `frustumSphere` takes the camera frustum slice from
  the near plane out to `SUN_SHADOW_DISTANCE` (40 m) and wraps it in a ball. A sphere's
  radius does not change when the camera turns, so the fitted projection keeps its size
  and the shadow edges do not swim.
- **Snapped to texels.** The projection window's centre is floored to a whole shadow texel
  in a world-anchored light-space XY basis. The light view still follows the camera in
  Z to preserve caster coverage. Snapping a centre in a view translated to that same
  centre was ineffective: a regression measured 0.37-texel drift for a 0.37-texel move.
  The corrected projection shifts world points only by whole shadow texels.
- **Depth range.** The light sits `radius + SUN_CASTER_EXTENT` (50 m) back along its own
  direction, so something standing up to 50 m above the shadowed volume still renders into
  the map. Near is 0.05 m, far is `2 · radius + 50 m`.
- **Bias.** Next to none since 1.1 ("The sun meets what throws the shadow" below). A project that keeps
  1.0's: `pbr.wgsl` offsets the receiver 1.5 shadow texels along its normal, then
  subtracts a slope-scaled depth bias of `0.02 m + 0.35 m · (1 − N·L)`, divided by the
  cascade's depth range to reach NDC units. The shadow pipeline's *hardware* bias is zero
  on purpose: on a float depth format the hardware bias unit is implementation-defined, so
  a value tuned on one backend does not survive a move to another.
- **Tent PCF 3×3**, with separable `[1, 2, 1]` weights over one-texel steps against
  a `LessEqual` comparison sampler. The nine comparisons are read as **four** bilinear taps
  that weigh every texel the same (`tent_axis`). A toon surface reads the tent at 5×5
  (`[1, 2, 3, 2, 1]`, `SHADOW_TENT_TOON`, the sun and the spots; nine taps for twenty-five),
  because it sharpens the result into an edge ("Toon shading").
- **No back-face culling in the depth pass.** Front-face culling hides most acne but would
  stop single-sided geometry (the `plane` primitive, a glTF wall) from casting at all; the
  normal offset plus the slope bias buys the same result without that hole.

Outside the cascade — past 40 m, or off the side — the shader returns "lit" rather than
guessing.

### Kept shadow maps

A shadow map is drawn only where something in it changed (`gpu/world_shadows.zig`). In a frame in
which no light, no caster and no cascade moved there is no shadow pass at all.
`WorldRenderer.keep_shadow_maps` off draws every map whole every frame: the picture the kept ones are
held to.

- **Only its own casters.** What a map draws again, it draws from the kept draws, tested on the GPU
  against that part of it alone (`gpu/shadow_cull.zig`, `shadow_cull.wgsl`): one dispatch a part, an
  indirect call a mesh. The rows are read where `kept_gather.zig` has them; no instance is copied.
  Before that the CPU tests one box around every 256 still casters, and the GPU looks only at those
  whose box is in the part. The lists it fills take up to 128 MB; a frame that needs more is drawn in
  rounds. After 240 frames that needed less than half of the lists' buffer it is made smaller.
- **Few of them: no pass.** A pass and a draw that the GPU counts cost the same for three casters as
  for three thousand. So where a frame has at most 1,024 looks to take (each part of a map, times the
  casters of its layer), the CPU takes them, against the casters' boxes in the world, and the draws
  name their counts themselves. Changed rows that lie within 256 of each other are written from the
  CPU too. The maps are the same to the last texel: `world_shadows_render_tests.zig` draws every
  scene both ways.
- **Two layers.** A kept draw that moved less than 24 frames ago is *restless*, any other *still*
  (`gpu/shadow_casters.zig`). The map holds the still ones. The restless ones, and whatever the frame
  draws itself (a skinned body, cloth, a crowd, terrain, a mesh that fades), are drawn over it every
  frame. Where they were, the map is put right first: its still casters are drawn there again, or, when
  that is more than 60,000 triangles' worth, copied from a second picture of the map that never holds
  anything else. That one is made for the map that needs it, and let go after 240 frames in which
  nothing moved there, or in which no light asked for the map.
- **What the second pictures cost**, on top of the maps themselves: 4 bytes a texel, so 64 MB for a
  cascade at `high` and 16 at `medium`, 4 MB for a spot and 1 MB for each of the six faces of a lamp.
  `Environment.shadow_memory` (1.1.0) is the most they take together, 128 MB unless the scene says
  otherwise. The sun's near cascades come first, then its far ones, the lamps and the spots; a map
  that gets none draws its still casters again wherever something moved. The picture is the same.
  `"shadow_memory": 0` turns them off, which suits a card with little memory. `zigame perf --memory` names
  what they hold.
- **What changed** comes from the table's own notes: the world box a caster left or came to, projected
  into the map. At most six rectangles a map; more are joined.
- **A light's own change** is another matrix, and that is another map. Lights are ranked by how much
  they matter to the camera, and keep the slot their map is in while the ranks change.
- **Cascades scroll.** A cascade's window moves by two whole texels at a time (`gridAt`: a map half as wide,
  such as that of the undercoats, keeps its texels too), and a texel of the light's plane keeps its place in the layer, at its number modulo the
  map's side: the shader looks it up through a sampler
  that repeats (`shadow_wrap_sampler`, binding 15, `ShadowData.cascade_offsets`), and only the strips
  that came in are drawn. A window that goes along the light more than its depth holds is drawn anew,
  32 m deeper at both ends, so that the next one is far off. A caster more than 50 m above the shadowed
  slice may therefore throw a shadow it would not have thrown.
- **A sun that turns** is another picture in every texel. One cascade: it is drawn anew every frame.
  Two or more: the one that is off by most, one a frame. How far off is measured at the end of a shadow
  10 m long. Up to half a texel a cascade waits, and from two texels on it is drawn whether or not it
  is its turn.

**The rain's map from above** ("Rain, snow and sand") is planned with them and drawn from the same kept casters,
still and restless, and without skinned bodies and crowds (`Pass.from_above`). When it is drawn is its own affair.

**When nothing is kept.** A frame drawn without the kept draws, a reflection probe's capture and the
frame after a GPU error draw every map as described above, from every caster that reaches it. So does the
picture after a capture: a `realtime` probe has the sun's maps drawn for each of its six sides and for the
picture, in every frame.

**Held to the old way** by `world_shadows_render_tests.zig` (casters that come, go, move, hide and
change, the camera turned away and back) and by the table of changes, the flights and the random edits
of `kept_draws_render_tests.zig`.

**A game's own shader** that names `sun_shadow_map` looks into it itself, as one written for 1.0.0 may, and
knows nothing of a map that goes round at its edges. Once such a shader is loaded, the sun's maps lie in one
piece and are drawn whole whenever their window moves, which is whenever the camera does. `light_shadow` in
`pbr.wgsl` finds the shadow either way and doesn't cost that.

**A picture somebody asks for** (a screenshot, `probe_pixels`) keeps none either: its maps are drawn anew,
and the window draws all of its own again after it, where they lay and as large as they were. A film goes on
from its own last picture, whatever was asked for in between, and another film begins anew. What is drawn
to be measured goes on from the measured one before it. In a picture asked for, and in the window's first
after one, a `realtime` mirror's lamps have maps for eight of each.

**Not to the last pixel.** Once the camera has moved, a kept map's texels may lie a fraction of a texel from
those of a map drawn anew, so single points on a shadow's edge can differ from a picture that kept nothing,
or from one 1.0.0 drew. The shadows are the same ones.

**Left:** terrain is drawn anew every frame, whether or not it stands still.

### More lights with shadows

Eight point lights and eight spots have a shadow at once, in maps of their own. `Environment.shadow_lights`
above 0 asks for that many of both together, up to 64, the ones that matter most in the picture first
(`shadow_system.shadowImportance`; a light whose reach is out of view comes after all in view). One that has
its maps counts a tenth more, so that a shadow doesn't jump between two lamps while the camera bobs. The
shader can look up a scene's first 1,024 lights, those without a shadow among them; a lamp after those has none.

**Where light bounces, up to sixteen by themselves** (`gpu/lamp_count.zig`). A ninth lamp shines through the
walls, and which of the nine that is changes while the camera moves: with `bounced_light` on, half of a room
jumped. So there a scene that holds more than eight point lights, or more than eight spots, gets up to sixteen
of both together with `shadow_lights` at 0. What counts is what the scene holds with `cast_shadows` on, in view
or not and lit or not, so nothing changes while one walks or switches a lamp; and an effect's light that casts
shadows, while it is seen. Once a world had more, that stays until the world is left, or a level that streams in
and a fire that burns down would change every shadow to and fro; a picture taken by itself goes by what is there
then. With eight or fewer of each, and without bounced light, everything is as it was, and a number that is set
always wins. `zigame check` warns where light bounces and that of more lamps meets in one place than have a
shadow, with the number to set.

On an M5 at 1920 × 1080, with every lamp reaching the whole picture, nine lamps with a shadow take 1.7 ms
more than with eight shadows, and sixteen 3.6 ms, in a picture of about 15 ms; a scene of eight costs what it
did. A lamp's shadow is one read in a map of its own and four in the atlas, and with the ninth lamp all of them
move there. So `shadow_lights` at 8 saves only the lamps after the eighth; `cast_shadows` off on lamps that need
no shadow, until eight are left, saves all of it from the next time the scene is loaded.

- **One atlas** (`gpu/shadow_atlas.zig`): the spots' array with sixteen layers of 1024², 64 MiB, made the
  first time a scene asks. A layer is cut into squares of 1024 down to 64 texels. A spot has one, a
  point light six, a face each, of 512 at most.
- **As large as it looks.** A map's side follows how wide the light's reach is on the screen. It changes
  only when it is off by more than half, for at most four lights a frame: the maps of the
  new size are drawn beside the old ones, and the shader goes from one to the other in 16 frames. While
  something moves in the lamp's reach, or the lamp itself moves, it changes at once, and the shadow's edge
  gets sharper or softer from one frame to the next: the old maps would show what moves where it was. Lights
  that together want more than three quarters of the atlas get smaller maps, the least important first.
- **A budget.** At most 3 million texels are drawn again in a frame. The lights that waited longest go
  first, a light goes whole, and one that waits is looked up from where it stood when it was drawn. A
  light that never was drawn doesn't wait.
- **In the shaders** (`shadow_atlas_…` in `scene_uniforms.wgsl`): `ShadowAtlas`, group 0 binding 16, says by
  a light's number where its maps lie. A point light's face is looked up as a spot of 90°. A surface takes the
  spots' filter and bias (`pbr.wgsl`), so its edge is softer than the one tap a cube map gets; the air takes
  one tap ("Air that light shines through").

It needs the kept draws. The frame after a GPU error, and a reflection probe's first capture, have eight of
each. A `realtime` probe that stands still looks into the atlas as the frame before left it: the lamps' maps
are not drawn for it, its picture has as many shadows as the scene, and what moves throws them there a frame
late. One that moves is captured with eight of each every frame, and the picture's own lamps are drawn whole
after it, whatever the budget.
Drawn both ways in `world_shadows_render_tests.zig`; what lies where in `shadow_atlas_tests.zig`.

### Contact shadows

A shadow map's texel is centimetres wide, and 1.0's bias lifts a shadow off its caster by a few of them. What
is finer, a cup's rim or a foot on the ground, comes from the picture's own depth.
`Environment.contact_shadows` is how far such a shadow reaches, in metres: 0.3 suits a room, 5 is the most,
and 0, the default, is off, with no pass and nothing made for one.

`gpu/shadow_contact.zig` draws one triangle over the opaque picture, before outlines, decals and anything
see-through. For a pixel, `shadow_contact.wgsl` follows the sun and the two brightest lamps for 24 steps
through the depth, closer together where they start. Between two steps on either side of something it looks four
times more, at most twice for a light: 24 reads of the depth in the open, 32 at most. Every pixel takes the same
steps, so there are no dots in a shadow or at its edge, with or without TAA; far from what throws it, the edge
of a thing thinner than a step can be a little stepped. Where a light is hidden, and only there, it works out what
each light brings through the shadow maps, and the light from around as the surface has it (the sky's, or what
bounces), and multiplies the picture with one less the hidden lights' part of the whole; a surface's own colour is
in both, so it need not be known. A light with `cast_shadows` off throws none, and where a pixel is half as wide
as the reach nothing is drawn. Fog and the air lie over it as over the surface. Places are counted from the camera
and not from zero (`Rays` in `environment/air.zig`), so the shadows are the same kilometres out.

The shader issues four independent depth reads together. It computes the distances one at a time
to preserve rounding at pixel edges, skips groups that stay on the same side and checks crossings
in order. A hit in the first half of the ray is already fully dark, so it needs no closer search.

Such a shadow is as dark as the one of a shadow map it goes over into. Without a `PostProcess` the picture is
tone mapped as it is drawn, so there the light is worked out of the colour, lessened and tone mapped again.
That reads the picture: its opaque part is drawn into a texture of its own first, 4 bytes a pixel, which is
let go when a frame has no use for it.

**Its limits.** It knows what is in the picture: nothing hides from outside it or from behind something else,
and how thick a thing is it cannot see. Everything counts as a tenth of the reach thick. So the light passes
behind a pole, a fence or a cable that stands farther than that before a wall, and with a long reach the gap
between them can still be filled; something thicker throws a contact shadow that is too short.
It does not know a material, so a highlight, a glow or an unlit surface is darkened with the rest, and so is
one with `receive_shadows` off. Reflection probes have none.

**On a surface with depth** ("Depth in a surface") it sees the flat mesh: a cup on cobbles has its fine shadow
as on a plain floor, and what the stones throw on each other is the heights' own (`depth_shadow`). A light that
both of them take from a point is taken twice there. **A decal lies over them** ("Decals"): on a poster that covers
the floor a cup has the shadow of the shadow maps and no finer one, under a `multiply` one it keeps both.

### Cascades

A directional `Light` carries three fields for its shadow (docs/PROJECT_FORMAT.md →
"Components"): `shadow_cascades` (1–4, default 1), `shadow_distance` (metres, default 40)
and `cascade_blend` (0–0.5, default 0.1). The first casting sun's values drive the frame
(`WorldRenderer.frame_sun`, `shadow.SunSettings`, sanitised: a NaN distance is 40, 99
cascades are 4).

- **Splits.** `cascadeSplits` puts cascade *i*'s far end halfway between an even split and
  a logarithmic one from the camera's near plane to `shadow_distance` — for 4 over 120 m:
  15.3, 31.8, 55.2 and 120 m. The near cascade is small, so it is sharp.
- **One sphere per slice.** Each cascade is `buildSunShadow` over `frustumSliceSphere` of
  its slice (texel snapping, the 50 m caster extent and the near/far rules above, per
  cascade). Cascade *i* starts where cascade *i − 1*'s blend band starts, so both maps hold
  every point of the band (`shadow_system_tests.zig` checks the frustum corners of every
  slice end and band start land inside the right boxes).
- **One layer each.** The sun's depth array has one layer per cascade
  (`ForwardPipeline.ensureSunShadowMap(size, layers)`, rebuilt only when either changes), at
  the `Environment.shadow_quality` size: four cascades at `high` are 4 × 64 MiB = 256 MiB,
  at `medium` 64 MiB. Each cascade is one more depth pass over every caster.
- **Choosing and blending.** `pbr.wgsl`'s `sample_sun_shadow_tent` takes the fragment's view depth
  (`dot(p − camera, forward)`), reads the cascade it falls in, and across the last
  `cascade_blend` of that cascade's range mixes toward the next one with a smoothstep; the
  last cascade fades to lit, so the shadow's reach ends softly instead of on a line. The
  bias is in texels of the cascade read (1.2 texels + 20 at grazing incidence) because the
  cascades' texels differ by an order of magnitude.
- **One cascade keeps its path.** `cascade_count ≤ 1` reads the map at every depth with its
  old bias in metres (`sample_cascade`'s `single`), and `shadow_system_tests.zig` checks one
  cascade builds the same matrices and upload. Its filter is the four-tap tent since
  2026-12-13: the same weights, but a GPU rounds four blends differently from nine, so a
  shadow's edge can move by 1/255. Of the five identity scenes in
  `environment_render_tests.zig`, `materials` and `template top_down_2d` moved on a Radeon
  8060S and the other three did not.

Measured (`gpu/cascade_render_tests.zig`, 640×360, a white floor, a sun 45° up, walls running
away from the camera): a shadow edge 10.6 m away is **3.84 px** wide with one map over 120 m
and **1.00 px** with four; a wall 100 m away shadows the floor to **160.3** (open floor 224)
with four cascades over 150 m and not at all (224.0) with the default 40 m. The blend band:
a slab that only cascade 1's box holds (it is more than 50 m above cascade 0's slice) makes
the floor lit in cascade 0 and dark in cascade 1; walking across the split, the hard switch
(`cascade_blend = 0`) jumps **58.7** luma in one step with one sample mid-way, the 0.3 band
ramps over 6 samples with its largest step **18.0**.

### The sun meets what throws the shadow

A surface the light falls on aslant is before itself a texel further on, so a map needs a bias. 1.0's hides that
on every surface at once: it is up to 0.35 m thick, and behind a wall or a door thinner than that, the sun
shone in. `sun_meets.wgsl` reads the same map, more often than before only at the edge of a shadow and once more in
deep shade, and asks it from another place:

- **Off the surface, not towards the light.** The point goes along the surface's normal by two texels times the sine of
  the light's slant. So far the filter's outermost read can be before itself, however aslant the light falls, and that
  way leads into the open, not through a wall.
- **Towards the light by 4.5 cm at most**, that step counted in. The ground before the foot of a lit wall is nearer to a low
  sun than the wall is, and would draw dark teeth along its foot: a bias of four texels' slope hides them, and a third of a
  texel where the light falls straight down, since the ground may rise beside the point. Where the step alone leads as
  far, 0.7 of a texel is left of the bias: the coarser maps of `medium` and `low` see more of that ground. On top come
  2 mm and what a place is rounded by so far from the middle of the world: 5 cm for every 100 km along each axis, so 10 cm at
  100 km both ways, where the shadow beside a thing that lies flat on the ground is lost; a twentieth of a millimetre at 100 m.
- **But by two texels in any case**, that step not counted, up to 4.5 cm and to 1.0's own bias. A thing thinner than a texel that
  shows only between two others, such as the second row of a fence of 2 cm bars 5 cm apart, has no texel of its own, and lay in
  rows of dots. To the map it is the same as what lies behind a thin wall, so this is what a wall of 5 cm pays (below).
- **Where the map sees the surface itself, 1.0's bias holds.** The shadow of a blind's slat passes half a centimetre behind the next
  one, and a texel is 2.4 cm wide: its rim lay on that one as a row of dots, and a pipe's beside the pipe on its wall. So a pixel
  the first reads don't call lit takes a second look, at the four by four texels round the point itself, for whether they hold the
  point's own surface; in deep shade one read tells first whether that could change anything. Where half of them do, by weight,
  nothing stands on it there, and what is nearer than 1.0's bias throws no shadow. The shadow's own side
  keeps it: a stair's treads and a grating keep the shadows on each other that 1.0 had lost. Under a sun so low that a texel covers
  more of the floor than a door is thick, the lit ground outside begins half a texel from the floor inside, and it takes seven
  tenths; where it covers more than 10 cm, the look isn't believed. Where something thin stands close to a wall and the sun comes
  from the side, such as a pipe 3 cm off, the look cuts its shadow in steps of a texel, 10 cm along the wall, and under a turning
  sun they jump. A finer map has smaller ones; 1.0 had lost most of that shadow.
- **The normal is the mesh's** (`sun_normal_see`), before any normal map: the sun's map holds the surface, not its bumps.
  A lit decal reads the flat face back from the picture's depth. In a corner that can be of neither wall: where it turns
  away from the sun, and in the two pixels at the picture's border, the decal takes the normal the surface itself wrote.
- **A side turned away from the light** steps off by a little more the further it is turned. No direct light falls there, only
  a toon surface's last tone, and on a coarse mesh that would break off from face to face. The step begins with nothing
  where the light ends: a bias that changes there loses what stands close by, a hat's brim, in a bright line across its
  shadow. A leaf that lets light through is asked for from the side the light falls on.
- **Three maps draw what is small**: the bias is four of their texels at the most, 2 cm near the camera, and a nose throws
  its whole shadow over the cheek. With one map over 40 m the 4.5 cm hold, and what is nearer than that to a surface the
  light grazes can lose its shadow in streaks.
- **The edge is 1.3 times as steep** as the filter leaves it. The last tenth of light or shadow is what the outermost
  texels alone say: a line in the joint of two walls, a line at the foot of one.
- **A face with `FaceShading`** says itself where it is in shadow, so the sun's map keeps 1.0's margin on it: what is
  closer before it than that, such as the head's own front, throws none.
- **A soft sun's edge is as wide as the sun makes it, for each thing by itself** (`sun_meets_soft`). 32 rays go from the point to the
  sun's disc (`sun_meets_rays`), and each is followed from far off to near: what throws an edge so wide is passed so far to the side,
  so there the map is read, at half the height each time. Nothing chooses a width for the point, as PCSS does ("Soft shadows"): a
  search at a few places finds one thing more at one point than at the next, so that width jumps, and where the shadow of a beam high
  up crossed a low one's it drew boxes and shards. A read towards the light's foot is asked for no nearer to the light than the surface
  lies there. What throws an edge no wider than two texels to either side is read as under a hard sun, with the whole tent and the
  second look: that has no noise, and a wire keeps its shadow. The blocks of the map answer as before, only where every read would say
  the same, and end a ray where they know the rest. What stands no farther than 5 cm before the surface, or throws no wide
  edge, they leave to the reads. Against the mean of 64 hard suns over the same disc, a yard with a
  fence, a tree and a wire, three maps and `high` is off by 2.5 levels at half a degree and at one, and by 2.7 at three; with one width
  for all it was off by 3.2, 3.8 and 5.1.
- **Four pixels follow the 32 rays together** (`sun_see`). The price of such a shadow is the number of its rays, so each pixel of a quad
  follows every fourth one and hears from the other three (`dpdxFine`, `dpdyFine`) how many of theirs come past and what they saw. That
  costs less than the filter it replaced. Each pixel's eight fill the disc by themselves, and all four together do. The grain of a wide
  edge is two pixels wide, and one for the pixel's own rays, which count 2.25 times: if all four had the same light, TAA and the render
  scale's `temporal` upscaler would flicker. It happens at the top of the fragment stage, where every pixel comes by, before anything
  else is asked of the surface; the lights only read what it found. **Only pixels that ask the same map share** (`asked`): across a split
  between two of the sun's maps, and past the end of the last one, the neighbour's answer is another map's or none, and full light mixed
  in draws a line one pixel high through every wide edge there. Even maps have the loop's one turn and odd ones the other, so a map in
  both pixels meets itself. A pixel past the edge of its triangle takes part as well, in a wall
  or outside a room. So full light and none are never shared, and whether a point is shut in, what stands close before it and what the
  hard sun's reads say each pixel finds out for itself. A decal, a contact shadow and a game's own shader that asks for another place
  have no quad, and follow every second ray by themselves. On Mesa's software renderer, which reads no texture for a pixel past the edge
  (`Adapter.readsForDrawnPixelsOnly`), each pixel follows all 32. **A new fragment stage that shades with the lights calls `sun_see`, or
  no sun throws a shadow in it.** Under a hard sun each pixel finds its own answer there, before a hole in its picture is cut out.
- **What stands close keeps its shadow in the shadow of what is far.** The map holds only what is nearest to the light, so under the edge
  of a roof it doesn't show the pipe on the wall. That goes on there as it does beside the roof's edge. Every ray that comes past the far
  thing says what it last saw of the surface, and the point looks for itself up and down along the world's upright as the map has it
  (`sun_meets_out`), for a post, a pipe and a wall stand that way: straight out it would meet the post beside it, and take on a shadow
  that isn't its own. Each of these places counts the more the nearer it is. An upright way that ends in the dark counts a lot, one that
  ends in the light less, and nothing if the other way finds no end. Where one ends in the dark and the other in the light the light
  counts more than the dark. But it counts for nothing if what stands in the dark comes down to the ground before it: that is the ground
  beyond a wall's foot. So under a bar high above, a wall's shadow stays whole down to its foot, and a post's goes on. And a pipe's shadow
  runs on into the roof's. What comes down to the surface goes on no farther than that, or a post would draw a line on the ground before
  its foot. Where one of those two ways ends in the dark, or one of two across them, and none in the light, the point is dark whatever the
  rays saw: a room built onto a tower stays dark under a steep sun that comes past both, and so does the corner of one behind a post. A
  way that ends at another surface, a board's ground beside the board or the roof's own edge across a wall, says nothing. The side of a
  box, seen below the rim of the top the point lies on, looks like a wall before the point. It may be one, so it helps to close a room, but
  it says nothing of the light on that top: a person's head under a grid of bars had black scratches from it, the more the wider the sun. A strip
  of light no wider than a texel is in one drawing of the map and not in the next one, so such a strip counts less than open ground, but more than
  the dark on the point's other side: the ground between the shades of a beam and a board doesn't go dark and light as the sun moves. What
  no map can tell: a sun that shines exactly along a wall flush with the tower's side still comes in along the foot of that wall, as in
  1.0. A single map can miss the shadow of a rail or the rim of a ball completely hidden under a bar.
- **A shadow under a roof.** The sun's map only sees the first surface. Where a ray passes the edge of a roof it
  can still hit a pipe hidden behind that roof. For a soft sun at `medium` or `high` with `sunMeets`, a second
  view of the nearby casters occupies one extra 1024² depth page (4 MiB) after the spots. No spot loses a page.
  Below about 3° elevation the page stays allocated but undrawn, even through the horizon, so the lamps keep
  their maps at sunset and sunrise. A hard sun, a sun without shadows, `low` and 1.0 projects use no extra page.
  Four 512² tiles cover different heights. Each projects along the sun onto an 8 m square on a horizontal
  plane (15.625 mm per texel). The grid stays fixed on that plane as the sun turns, so a short post casts
  a shadow that moves with the height of the post even far from the world origin.
  The receiver's world height picks a band centred on the nearest multiple of 5 m. Clipping away everything
  more than 3.5 m above that centre can reveal the pipe even under several roofs. Changing the camera height
  moves the windows along the view direction while the cut for a given receiver stays at the same height.
  The four tiles share a render pass with ordinary shadow draws, including cutouts. Each tile tracks its own
  changes so a stationary light and camera can reuse the page or redraw only where an object moved.
  A crowd tests its casters against the four tiles together. A unit can cast here well beyond the first cascade.
  Where some rays came through a distant shadow, `sun_under` compares depth at the surface and a short distance
  toward the sun. The difference can only add shadow. An empty texel may have had a roof clipped away.
  The page covers a fraction of the light estimated from the rays, even if very few got past the beam.
  Counting a partly covered texel as another ray would turn the gaps between thin posts dark.
  Both maps must see a narrow edge before this second view can darken it. Otherwise the rays already softened
  the shadow and the extra comparison would make a thin rod's shadow too dark.
  The estimate fades out at the sides, at the height limits and as the sun approaches the horizon. Where the extra map
  still sees a distant caster or has no coverage, `sun_meets_beside` estimates the hidden part from visible
  depths along and across the projected vertical. A caster hidden in both maps can still lose its shadow.
- **For a sun wider than 3 degrees take 3 maps at `high`** (`shadow_cascades`, `shadow_quality`), and for one wider than 1.4 any
  quality but `low`, or the sun can shine through thin walls as in 1.0: everywhere else such a sun keeps 1.0's way
  (`SunSettings.sunMeets`), but for an edge half as wide ("Soft shadows"). A filter that wide reaches round a wall that a coarse map
  draws a few texels thick. A game that moves the width across that line, or the quality under a wide sun, sees its shadows jump
  once. The lamps' shadows meet what throws them all the same.

**How thick a wall makes a dark room:** 10 cm in a new project, which starts with one cascade over 40 m at `high`; `medium` and
`low` take 30 cm there. With three cascades, near the camera, it is 5 cm at `high` and 10 cm at the others. Behind a thinner
one a broken line of light is left where two walls meet, since a texel is 2 to 3 cm wide at `high`, twice that at `medium` and
four times at `low`: at 5 cm and `high` rows of dots along the joints, about a hundredth of what 1.0 let in. Three cascades
close such a room, or a `shadow_distance` of 20 m.

**What it costs:** the main pass at 1920x1080 on an M5, in milliseconds, the least of five rounds and more, under a hard sun and
under one 0.6 degrees wide. The room lies mostly in shade, in the yard most lies in the light. A soft sun that turns costs
the room 0.35 ms more than 1.0's way.

| | 1.0's way, hard / soft | this way, hard / soft |
| --- | --- | --- |
| room, three maps, `high` | 1.74 / 2.26 | 2.06 / 2.56 |
| room, three maps, `low` | 1.65 / 2.72 | 1.96 / 3.12 |
| room, one map, `high` | 1.65 / 3.15 | 1.95 / 3.53 |
| yard, one map, `high` | 0.51 / 1.00 | 0.61 / 1.10 |
| yard, one map, `low` | 0.50 / 0.69 | 0.58 / 0.73 |

**A lamp's shadow** meets what throws it by a bias in metres (`lamp_shadow_bias`). A point lamp's was a step of its
map's own depth, which is no line: 18 cm three metres from the lamp and 2.9 m at twelve, where it shone through a wall of
60 cm. It is now what a spot's always was: 1 cm, up to three texels more where the light falls aslant, looked from 1.5
texels beside the surface. A texel of a point lamp's map is 1.2 cm wide at 3 m and 4.7 cm at 12.

Everything that shades with `pbr.wgsl` agrees: toon and own surfaces, layers, height and voxel ground, crowds,
lit decals and contact shadows. The air and the effects read the map with a bias of their own, which has no
slope in it. A fragment shader that calls `shade` tells the mesh's normal first (`sun_normal_see`); for one that doesn't it
is the one it shades with. For the lamps the air and the effects take the bias in metres too, 2 cm.

**A game's own shader may ask for the sun at another place** than the one it draws, as water does for its bed. The
drawn pixel's normal says nothing there, so `sun_normal_at` takes the one that is handed in with the place, and
1.0's bias where that is zero. Only a game's own shader is built with this question (`SUN_ASKS_ELSEWHERE`), and only if its text
may ask it (`gpu/sun_asks.zig`, "Custom materials"). **On Direct3D 12 such a shader draws a soft sun's shadows with a hard edge**,
and so does one that asks about its own place more than twice, or in a scene with a `Weather` more than once, for the film of water asks
too (`ForwardPipeline.keepsHardSun`): FXC takes half a minute for all those rays, at every start.

**Where Windows draws in software** (headless, on a machine without a graphics driver) the hard edge comes sooner, for its driver gets
the rays wrong ("Traps"): in a shader that asks more than once, in a scene with a `Weather` in one that asks at all, for the film of water
asks too, and in the ground of a terrain with ground materials (`height_ground.sunsOf`), which it drew nearly black under either sun
where light bounces. Without that light it draws the ground right, and two questions as well; but the light comes in
behind a window's frames, each shader made from the text of the one before it (`pipeline_share.Twin`). A text that changed
with it would be compiled by the frame that asks, and the shadows' edges would turn hard before the player's eyes.

**No AMD, Intel or Qualcomm card has been tried through Direct3D 12**, which zigame takes on Windows only where there is no Vulkan driver.
If the ground turns nearly black there, a graphics driver with Vulkan helps the player, and `shadow_softness` 0 on the sun's `Light` the
game: every shadow of that sun has a hard edge then, and Direct3D 12's shaders none of these rays.

**A shader ends with who asks in it** (`gpu/sun_asks.zig`): `own`, where every pixel asks once, at the top, for itself and for no
other place (lit surfaces, layers, ground, crowds), `sides`, where a hard sun is asked about light by light, for a leaf may ask from
its other side (most of a game's own shaders), `alone` (decals, contact shadows), or `elsewhere`. What only a soft sun needs stands
there too (`shaders/sun_soft.wgsl`), and on Direct3D 12 it is left out under a hard one ("On Direct3D 12 the start is another one").
Only the last two hold the rays a second time (`shaders/sun_alone.wgsl`). No pixel ever came by that copy in the others, nor by a second one of the hard edge's reads,
but Direct3D 12's FXC took its time for them: 1.8 times as long for a lit pipeline as with the filter that a soft sun had before, and
up to three times for a custom one. With each once it is 1.2 to 1.4 times, and 1.15. Under a hard sun, without the rays, it is two
thirds. `lit_ahead_tests.zig` and `sun_asks_tests.zig` count the copies. What the light asks late in the shader costs more than the same at the top.

`sun_meets_render_tests.zig` holds closed rooms dark, surfaces alone without a stripe, the foot of a lit wall without teeth,
shadows to the foot of a post, slats, bars and a pipe on its wall without a row of dots, and a wide sun in coarse maps to 1.0's picture.

It is on in a new project. One from 1.0 keeps 1.0's bias, to the bit, until its `shadows_meet_casters` is on
(docs/PROJECT_FORMAT.md → "Behaviour").

### Glass lets light in

What is seen through throws no shadow: a surface with an `alpha` below 1 has no one depth to write into a map, and one
with more than half of `transmission`, as a glTF file's window pane has, lets the light through by its own word
(`ResolvedMaterial.letsLight`, `DrawCommand.lets_light`). Two kinds keep their whole shadow: glass that glows, and a
material whose **map** says which part of it is glass, such as a car of one material with its windows in the map. The
shadow pass doesn't read that map, and a car without a shadow is the worse fault. Glass keeps the rain out all the
same. In a project from 1.0 it throws a solid shadow until its `glass_lets_light_in` is on or the scene has bounced
light: that goes through glass ("Bounced light"), and with a shadow on the floor the walls would be lit by a patch of
sun that isn't there.
Neither tints the light nor throws part of a shadow. `glass_shadow_render_tests.zig` holds the ground behind a pane as
light as without it, under the sun and under a lamp.

### Soft shadows

`Light.shadow_softness` gives a sun or a spot a size, and its shadow becomes
**contact-hardening** (PCSS): sharp where it touches its caster, softer the further the
light travels past it. For a sun it is the disc's angular diameter in degrees (the real sun
is 0.5): `SunSettings.penumbraPerMetre` = tan(d/2), so many metres to either side of the edge per
metre of travel, uploaded as `ShadowData.sun_penumbra`. ⚠ 1.0 took the whole penumbra, 2·tan(d/2),
for one side, so its edges are twice as wide as the sun makes them. A project from then keeps
that until its `shadows_meet_casters` is on (docs/PROJECT_FORMAT.md → "Behaviour"). For a spot it
is the light's radius in metres, carried in `GpuLight.param_w` into `spot_params[i].x`. 0 — every
existing light — keeps the fixed 3×3 tent (a hard single-cascade sun keeps its bias in metres,
`sample_cascade`'s `single`). Point lights ignore it.

`sun_pcss` (`sun_soft.wgsl`) and `spot_pcss` (`pbr.wgsl`), per fragment: a **blocker search** of 16 Vogel-disk
`textureLoad`s over the widest penumbra anything between the light and the receiver could
throw (capped at 64 texels), averaging the depths nearer than the receiver (none → lit);
the **penumbra** from the gap — the sun's map is orthographic, so metres are the NDC gap ×
the cascade's depth range; the spot's perspective depths go back to metres along its axis
and the penumbra is `radius · (receiver − blocker) / blocker`; then **32 Vogel-disk
comparisons** over that radius (at least one texel, at most 64). The disk is turned per
world point (a hash of the position), so few taps read as fine grain rather than rings; it
is stable from frame to frame.

Measured (`gpu/pcss_render_tests.zig`, a 0.6 m pole 4 m tall seen from above, 85 px/m): a
hard sun's shadow edge is **1.0 px** at the foot and at the tip; with `shadow_softness = 3` it is
**2.0 px** at the foot and **14.7 px** at the tip (2.0, 2.0, 5.0 and 28.3 in a project from 1.0).
Behind a post and the edge of a roof, under suns 0.5 to 10 degrees wide, the edge is 0.94 to 1.04
times as wide as the sun's disc makes it by calculation. A spot 12 m up the same ray:
**4.0 / 5.0 px** hard, **4.3 / 13.7 px** with a 0.3 m radius.

**Only an edge reads the map.** Nearly every pixel's 48 reads are answered alike: in a room all of them
hit the roof, on open ground none hits anything. The sun's map is therefore known in **blocks** of 8x8
texels as well (`gpu/sun_blocks.zig`, `sun_blocks.wgsl`): for each the nearest and the farthest depth
within 2, 10, 18, 34 and 66 texels of it. `sun_known` in `sun_soft.wgsl` asks them first:

- nothing within the search is nearer to the light than the pixel: lit; all of it is: dark;
- else the nearest depth says how wide the filter can be at most. All lit within that: lit, since a
  surface the light falls on aslant stands before itself in the wide search and not in the filter. All
  dark within it: dark as soon as one read of the search meets a blocker, which the first nearly always
  does;
- else, for a filter of up to three texels, `sun_close` compares every texel it can touch, four at once
  and 16 times at most: ground under a low sun stands before itself within a block, too. All alike: that
  is the answer;
- else the search's 16 reads say how wide the filter is, most often far narrower than the blocks could
  promise, and `sun_close` looks once more;
- else the pixel is in an edge, and the filter reads its 32.

At 1920x1080, four to six pixels of a hundred make all 48 reads in a field of cubes under a sun 0.6 to 3
degrees wide, and seven in a furnished room.
Where a shadow meets what throws it, such a pixel follows eight rays instead ("The sun meets what throws the shadow"): each reads the map at
up to six heights, two on average in a forest, and ends where something catches it or the blocks know the rest.

The answer is the one the reads would give, to the bit: the search calls `depth < compare` a blocker and
the sampler calls everything else lit, the reaches count the texel a read beside a texel's middle takes
along, and where the window's edge would hold a read back the blocks know more than it sees, never less.
`sun_blocks_render_tests.zig` draws a room, a fence, a wire, a low sun, things that move and one to four
cascades both ways and holds them to each other byte for byte, and `sun_blocks_lookup_tests.zig` asks the
lookup itself at four million places of made-up maps. There an answer counts as right too that the reads give a rounding nearer or
deeper: Metal subtracts in another order where the blocks are asked.

**Where shadows meet what throws them** a pixel asks right beside the surface it is on, with next to no bias, and any ground the
light falls on aslant is before itself in a block. So such a project's blocks know a **bound** in the place of the nearest
depth: a plane, as a depth at the block's middle and a slope, before which nothing within reach lies. It is the ground
itself where that is flat, by the slope between the block's corners, and else the nearest depth; a wider level takes the
slope of its own block and moves the plane as far forward as its neighbours' planes ask. A pixel whose plane has nearly
the same slope then knows that nothing stands on the ground around it, however low the sun.

A frame makes the blocks anew where it drew the map, in one compute pass (`sun_blocks`) and most often
not at all (→ "Kept shadow maps"); a layer nobody made them for is made whole.

**They can cost more than they save where the map is drawn again and again.** So `SunBlocks.plan` has each
layer pay for its own. In every frame a layer saves up three blocks for each pixel of its share of the
picture (`blocks_a_pixel`; having them saves a pixel what 3.3 to 3.5 of them take, on an M5), and one that
can't pay for what is drawn of it is read as if it had none. A layer that isn't drawn keeps those it has.

A sun that turns has whole layers drawn, the near ones in every frame or every few, the far ones by turns. Then
all pay together, for the blocks of all or for none: nobody knows in which layer the pixels lie, and in a room
the far layers' blocks save nothing. This holds until no layer was drawn whole for 30 frames. A picture without
blocks saves up an eighth as fast meanwhile, and makes them only when enough is left to follow the next turn,
so that they are not thrown away at once. Once the sun stands, at `high` with four cascades, a picture of
1920x1080 has them in the next frame, one of 1280x720 after 16 and one of 640x360 after 33. On average a frame
of the room below takes 10.1 ms of the GPU in place of 12.5 at 1920x1080 while the sun turns; at 1280x720 none
are made there, and in the cubes they save 0.7 of 8.2 ms.

**Their room**: 3.8 MB a cascade at `medium` and 15 MB at `high`. With four cascades at `high` that is 60 MB beside the
256 MB of the maps themselves, 316 MB in all. In a project with 1.0's bias, whose blocks have no bounds, it is 40 MB, so
296 MB in all.
The blocks lie behind the clusters in the buffer of `cluster_offsets`, since a height ground names every texture
a shader may already; that buffer stays under the 128 MB a browser binds. They are held from the first frame
under a sun that has a size to the first without, and `zigame perf` names them ("the sun's shadows in
blocks").

**Only a soft sun's pipelines hold the lookup** (`LitVariant.soft_sun`, `override LIT_SOFT_SUN`): it is a
tenth more instructions on a Radeon 8060S, which a hard sun would carry for nothing. A scene has the one
kind or the other made, 48 at the start either way (→ "Spikes"). Both draw both kinds of sun, and the same
picture, so when a script gives the sun its size in the middle of a scene no frame waits: a surface goes on
with the pipeline it has until its own is made behind the frames. Layers, ground materials, crowds and
surfaces with depth or wear keep theirs until the next scene, and a shader of a game's own for as long as it
is loaded: they read the map for every pixel until then, as all did before. Three small compute pipelines
are made in that frame. The browser, which makes everything as it first draws it, makes the kind it draws.

**A hard sun's lean pipelines** (`LitVariant.lean`) hold none of a soft one's rays at all, which spares a Radeon
registers (→ "What a lit pixel costs"). They draw a hard sun alone, the same picture to the byte, so they only ever take
the place of one that is there (`LitPipelines.drawn`): a window makes them behind its frames, for what it shows and nothing
else, one at a time, once the workers have had nothing other to do for 30 frames (`lit_ahead.quiet_frames`). No frame waits
for one, and with the sun's size the others are back in that very frame. What is measured (`zigame bench`) has
each made between two pictures, which costs neither of them anything, and the browser makes them in the place of the others, as
it first draws them. On Metal none is made (`Adapter.gainsByLean`).

The main pass on an M5 at 1920x1080, the fastest tenth of 250 frames:

| Scene | All 48 reads | With the blocks | A hard sun |
| --- | --- | --- | --- |
| A furnished room, 280 objects | 11.4 ms | 2.3 ms | 1.8 ms |
| 100,000 cubes | 4.9 ms | 3.5 ms | 2.1 ms |
| The room, a sun that turns, `high`, four cascades | 8.7 ms | 2.2 ms, and 2.7 ms for the blocks | |
| The cubes, a camera that runs, `high`, four cascades | 5.8 ms | 3.2 ms, and 0.3 ms for the blocks | |

What is left over a hard sun is the edges, and in the cubes the close looks at the ground between them.

A reflection probe's capture reads its maps without blocks, and so do spots and lamps with a radius: each has
a map of its own, at another scale from pixel to pixel, and most are small.

### Point lights

Up to `MAX_SHADOW_CASTING_LIGHTS` (8) point lights get a 512² cubemap, chosen per frame by
`intensity · range² / distance²`. The cube stores the perspective NDC depth of the face's
own major axis, and `pbr.wgsl` rebuilds exactly that encoding (`pointShadowDepth` in Zig
is the same formula, and a test asserts the two agree — if they drift, every point-light
shadow silently turns fully on or fully off).

**On a device, until 2026-09-26, no point light ever cast a visible shadow** — and a
casting point light erased the sun's. Two defects, both invisible to the maths tests and
both found by `gpu/local_shadow_render_tests.zig` (a floor, a lamp, a cube on each side):

- Every shadow pass wrote its view-projection into one 64-byte uniform and all of them are
  recorded into one encoder, so every pass read the LAST matrix (the Traps entry on writing
  one buffer between passes). Each pass now has its own 256-byte slot, written once, bound
  by dynamic offset (`forward_pipeline.ShadowPassSlots`). Measured: the sun's shadow probe
  read 224 (lit) with a far-away casting point light in the scene, 136 alone; now 136 both.
- The face matrices were the OpenGL recipe (up = -Y on the side faces), which relies on GL's
  bottom-up framebuffer. WebGPU draws NDC +Y into row 0, the row its cube sampler reads for
  `t = 0`, so every face was upside down. `buildPointLightMatrices` flips Y;
  `shadow_system_tests.zig` checks twelve directions against the spec's face table.
  Measured: floor behind each of the four cubes 201 → 136 luma, open floor 200.6 unchanged.

### Spot lights

Up to `MAX_SPOT_SHADOWS` (8) casting spots get a `SPOT_SHADOW_SIZE` (1024²) perspective map
each — one layer of a 2D depth array (group 0, binding 13) — chosen per frame by the same
importance as point lights, in a budget of their own (`shadow_system.buildShadowFrame`).
`buildSpotShadow` looks down the cone from the light with a field of view that holds the
outer cone plus one texel on each side (capped at 80° half-angle), near 0.1 m, far = the
light's `range`; `shadow_system_tests.zig` checks the outer cone lands on the circle
inscribed in the map. `pbr.wgsl`'s `sample_spot_shadow` uses the sun's recipe: a normal
offset of 1.5 texels (a texel's width at the fragment's distance from the light), a bias of
1 cm plus 3 texels at grazing incidence turned into the perspective map's NDC depth at that
distance, and the 3×3 tent. The array is made the first frame a spot casts
(`ForwardPipeline.ensureSpotShadowMaps`, 32 MB); until then binding 13 is a 1×1 placeholder,
so a scene without a casting spot allocates nothing and renders byte for byte as before.

Measured (`local_shadow_render_tests.zig`, a spot 3 m over a floor with a cube beside the
cone's axis, seen from above): floor behind the cube **136.0** luma against **227.4** at the
mirror point (open floor, unchanged by the cube); `Light.cast_shadows = false` on the spot
gives 227.4 behind the cube again.

### The switches

| Where | Field | Carried as |
| --- | --- | --- |
| `Light` | `cast_shadows` | `GpuLight.param_z` (1 = casts). Gates both the depth pass and the shader's sampling. |
| `MeshRenderer` | `cast_shadows` | `DrawCommand.cast_shadows` — the depth passes skip the draw. |
| `MeshRenderer` | `receive_shadows` | `InstanceData.flags.x` → `VertexOut.receive_shadows`; the fragment keeps its full light. |

### Cost

Historical measurement at 2048² on an RTX 4080 SUPER at 1280×720, a ground plane plus 8 casters, 120 timed frames
per configuration (headless render + readback, so the absolute number includes the
readback): **1.25–1.36 ms with the sun not casting, 1.27–1.42 ms with it casting — a delta
of 0.03–0.06 ms** for the whole feature. Budget was 0.5 ms.

### What a lit pixel costs

⚠ **Never write a vector's lane by a running index** (`lit[i] = …` with `lit` a local `vec2`):
NVIDIA's Vulkan driver lost that write inside a loop, and no sun cast a shadow on an RTX 4080
SUPER while AMD and Apple drew it right. Use a plain `if`.
`gpu/shader_write_scan_tests.zig` fails on such a line on any machine; and a change to the lit
shader is run on the NVIDIA PC before a release.

⚠ **Never round a number by packing and unpacking it** (`unpack2x16float(pack2x16float(x))`): the same driver gives `x` back
as it was. The bound of a shadow map's block was held against a slope that no pixel reads, and something in it lay before that
bound by up to 0.000012 of the map's depth. Reflections had a coarser depth, and a far one ended a
few pixels off. Round the bits (`kept_halves` in `sun_blocks.wgsl`); the same scan finds such a line.

The main pass is the dearest after the full-screen effects, and at 4K what its shader is
made of matters more than how many draws there are. Four things make a shader dear without
changing a pixel:

- **An unrolled loop.** A driver that knows a loop's count unrolls it, at every place its
  function is inlined. The soft shadow's 16 + 32 taps did that at each cascade, spot and toon
  call: on a Radeon 8060S the lit shader was **8,700 instructions with 496 memory reads and
  144 vector registers**, in every scene, soft light or not. The tap count now comes from the
  uniform (`camera_forward.w`, `shadow_system.soft_filter_taps`).
- **A copy per call.** WGSL has no calls at run time: the filter is written once and read in a
  loop over the one or two cascades a pixel needs, and so is the atlas over the one or two sizes of a
  light's maps. Toon and plain surfaces share one loop over the lights (`shade_lights`) with one shadow
  lookup in it: a toon pipeline shades both kinds. A surface's heights (`height_at`) are read in a loop
  wherever several are wanted at once.
- **A branch at every read.** An `if` on a uniform, in a function that every read of a picture goes
  through, stays a branch at each of them, and the reads wait for one another. Where both sides are
  short, sums that give either do without (`bounded` in `temporal.wgsl` and `upscale.wgsl`): the
  upscaler's gather has 9 branches where it had 37, and its three passes take a fifth less.
- **A value kept through the dearest place.** A GPU gives every pixel the registers of the shader's worst path,
  whether it goes there or not, and the more that is, the fewer pixels it works on side by side: a Radeon
  takes 14 groups at once with 108 registers each, 18 with 84 and 20 with 72. The worst place is the shadow lookup in the
  loop over the lights, and what is read after it is kept through it. So everything that a light's own numbers
  say (what it gives a plain surface; the band, the painted dot and the texels a pixel spans for a toon one) is worked out
  **before** its shadow is looked up, and so are the clouds before the sun; what has nothing to do with the lights
  (fog, the grain against bands) comes after the loop. And a scene without a soft sun has none of its rays in
  the shader (`LitVariant.lean`, → "Soft shadows"). Together that took a toon pipeline from 108 registers to 84 and a plain one from
  96 to 72, with the same picture: to the byte on that Radeon, and on an M5 but for one to four of 518,400 pixels, by one
  step of 255. Whoever else asks for a light's shadow (fur, layers, depth, lit decals, contact shadows, a game's own
  shader) needs no more registers than before.
  The main pass at 1920x1080 on that Radeon, the middle of six rounds:

  | Game | All of it kept | Now |
  |---|---|---|
  | Mushroom Forest (plain) | 0.145 ms | 0.134 ms |
  | Afterimage (toon) | 0.341 ms | 0.305 ms |

  An M5 gains nothing by it. With the lean pipelines a toon surface even cost more there (Afterimage's main pass 3.69 ms in the
  place of 3.49), so on Metal none is made, and both games take as long as before.
  Windows' software driver has neither: it draws with the surface shader from before all of this (→ "Traps").

And one thing the other way round: **a short loop with few turns is written out** (`sun_tent`,
`sample_spot_shadow`, the painterly rows). A Radeon's compiler unrolls it by itself (no change there). On an M5, writing
the taps out took a fifth off Lamplighter's 4K frame without paint (15.3 to 12.4 million GPU
cycles) and 16 % with paint, so Apple's compiler most likely kept the loop, the guard wgpu adds to
it on Metal and the weights picked by index.

Under a hard sun a toon pipeline is at most **6,400 instructions, 147 reads, 84 registers** there. Read your
own with `RADV_DEBUG=nocache,shaderstats zigame bench <dir> --frames 2 --render 640x360`.
`gpu/shadow_system_tests.zig` ("what a lit pixel costs") holds these rules.

⚠ **What is in the shader is paid for once more when it is compiled**, and Direct3D 12's FXC (see "Traps")
pays more than in proportion: it puts every call's copy in its place and looks at all of it again and
again. Two copies of the shadow lookup, two of the atlas in each and a `switch` over a cube's faces made it
take more than twice as long over a toon pipeline, and `warmUp` builds dozens. A place is chosen with `select`
and a row an axis (`shadow_atlas_at`), with no early return and no lane picked by a running number.
`gpu/shadow_system_tests.zig` ("what a lit shader costs to compile") holds the copies.
What is asked again and again is asked in a loop, which has one copy, as the looks to both sides for the
floor behind a rock (`shade_water`).

The spots' own maps keep a filter of their own (`sample_spot_shadow`): one filter for them and the atlas
compiles no faster, and an NVIDIA card took longer over a scene that has no atlas.

**PBR is drawn without the toon code** (`LitVariant.toon`, `override LIT_TOON` in
`pbr.wgsl`). Toon and face shading are half the lit shader, and a PBR pixel paid for them
without running them: without, it is 5,200 instructions, 101 reads and 72 registers. Each draw
says whether one of its instances is toon (`DrawCommand.toon`; an instanced draw of both kinds
takes the pipeline that shades both), a crowd goes by its own material, and a custom material
never has it. A model's second UV layout and an occlusion picture of its own are switches of the
same kind (`override LIT_UV1`, `override LIT_OCCLUSION_MAP`), their pipelines built with a scene
whose materials name an occlusion picture, or when one of the two is first drawn (→ "Spikes"). An
occlusion picture is one more read; a second layout under it 32 more instructions; a wall of either
filling a 3840x2160 picture took as long as without, within the 0.1 ms five rounds agree to.
`override LIT_WEATHER` is one more: wet and snowed-on ground, only in a scene with a `Weather`; and
`override LIT_SOFT_SUN`, the blocks of the sun's map, only under a sun that has a size. At
3840x2160 on the Radeon 8060S the main pass went:

| Game | All PBR draws with toon code | Without |
|---|---|---|
| Knockabout | 2.89 ms | 2.43 ms |
| Mushroom Forest | 2.32 ms | 1.97 ms |
| Sky Climb | 2.00 ms | 1.71 ms |
| `sandbox3d` | 1.93 ms | 1.76 ms |
| Swarmfall | 2.85 ms | 2.65 ms |
| Seedworld | 0.92 ms | 0.91 ms |

(a Debug host, five rounds in turns that agree to 0.02 ms; Lamplighter and Afterimage are toon
games and did not move). At 1280x720 the picture is the same to the byte in all of them, and in
`toon_render_tests.zig`'s scene of both kinds. The second set of pipelines is built only by
`WorldRenderer.warmUp` (and by `bench --render`, which warms up as the game window does and draws one picture more before those it counts), on
several threads. The browser keeps its four, which draw everything.

**A mesh that has no holes is drawn without `discard`** (`LitVariant.holes`, `override
LIT_HOLES`). The alpha test and the occluder fade throw pixels away, and a shader that may do
that has to run before its pixel's depth is written, so what is drawn behind it in the
meantime is shaded for nothing, even in a game that uses neither. Each draw says whether one of
its instances cuts out or is fading (`DrawCommand.holes`); a crowd goes by its material;
blended draws, which write no depth, and custom materials keep the code. A wall that starts to
fade changes pipelines in that same frame, and `warmUp` has built both, so nothing is compiled
for it (`occluder_fade_render_tests.zig`). A surface with layers is the same: both of its
pipelines are built by the first frame that draws it. At 3840x2160 Lamplighter's main pass went from 0.302
to 0.264 of its painterly pass, Afterimage's from 7.45 to 6.52 of its composite (medians of
five and three rounds), shading 1.24 pixels for each of the screen's where it was 1.44, and
1.15 where it was 1.31; the other games' meshes hardly overlap and did not move. No pixel
differs in seven games at 1280x720.

**A toon pixel looks a shadow up only where something reads it.** The lookup is most of what
a light costs, and the toon loop did it for every light of the cluster: on the shadow side,
where the band is 0 whatever the map says, and for lights that stop short of the pixel. Now a
light with no radiance here is passed over (unless the pixel is in the surface's rim, which
counts its side), and the map is read only for a ramp, a band above 0, or the painted highlight.
Lamplighter's main pass at 3840x2160 went from 0.547 to 0.435 of its painterly pass (14.7 to
11.7 ms at that clock), Afterimage's from 1.66 to 1.62 of its edges, FXAA and bloom threshold;
no pixel of either moved at 1280x720. The PBR loop was given the same test and gained nothing
in six games, so it goes without.

**No loop inside a light.** The lit shader runs its light loop for every light of the cluster, so a
loop inside it is paid for again and again, its counting included. Which shadow map a light owns
is eight comparisons at once (`owned_map`) where it was a search, and the toon bands are four
steps at once (`toon_level`). The rim is worked out before the lights, so a light that stops
short of the pixel is only looked at in the rim. At 3840x2160 Lamplighter's main pass went from
1.642 to 1.434 of its painterly pass, Afterimage's from 6.44 to 5.79 of its composite (medians of
five rounds and three, a Debug host on a Radeon 8060S); over seven games at 1920x1080 one pixel
moved, by 1/255. Every lamp reading its own map of the eight is a test
(`local_shadow_render_tests.zig`).

Tried, and not worth their code: a toon-only pipeline without the PBR path (no change in
Lamplighter or Afterimage), and one without soft and spot shadows (no change once the toon
code is out).

**Half floats** (`shader-f16`) are not worth it on a Radeon either. With colours, weights and the
light's reflection as `f16`, and places, depths and light itself whole, a heavy scene at 3840x2160 on
the 8060S took (milliseconds at one GPU clock, medians of four rounds in turns):

| Pass | whole | half |
|---|---|---|
| the lit shader | 9.01 | 9.57 |
| rebuilt over time: follow, gather, sharpen | 0.66, 3.19, 0.96 | 0.68, 3.79, 0.97 |
| one frame enlarged | 2.67 | 2.72 |
| the composite | 0.68 | 0.68 |
| depth of field | 0.41 | 0.43 |

A texture and a uniform hand out whole floats, and turning them into halves and back is more
instructions than two halves at once save: 1,280 for the gather where it had 1,130. Without its
branches it was the same (1.60 whole, 1.74 half). So the device is not asked for the feature. Another
GPU may differ: measure there before trying again.

### What is left

- **Cascade polish.** Splits are fixed at λ = 0.5 (no per-cascade override), every cascade
  renders every caster (no per-cascade culling), and all layers share one size.
- **Filtering.** Point lights keep one hardware-filtered comparison (no PCSS on cube maps);
  PCSS's blocker average overestimates the penumbra right at the contact point (above).
- **Translucent shadows.** Blended materials do not cast shadows; opaque and alpha-tested
  materials do, glass among them. No light, coloured or not, comes through one to what is behind.

## Post-processing

A `PostProcess` component (`components/post_process.zig`) on a camera entity — the same one
`gameCamera` would pick (highest-priority active `CameraComponent`) — turns on a screen-space
effects stack: exposure, tone mapping, bloom, colour grading (saturation/contrast/tint),
vignette, chromatic aberration, film grain and FXAA 3.11. With no project
fallback, no component (or `enabled = false`) makes `WorldRenderer.render` take the path that predates this
feature: draws go straight into the caller's target, no intermediate texture, no extra pass,
no per-frame cost. A default `PostProcess{}` (every field at its default: `exposure` 0,
`tonemap` `.aces`, `bloom` 0, `vignette` 0, `saturation`/`contrast` 1, `color_tint` white,
`chromatic_aberration`/`film_grain` 0, `fxaa` false) renders **pixel-identical** to no
component — every field's default is a mathematical no-op, and `tonemap: aces` is exactly the
curve `pbr.wgsl`'s `fs_main` already bakes into every lit pixel today.

**Project defaults.** `project.json` → `rendering.post_process` configures the same
effects when the active camera has no `PostProcess` component. That camera's entire
component takes priority; explicitly disabled means off even when the project enables
effects. With no active camera, the project fallback still applies. An absent/null
fallback preserves existing projects' behavior. `/settings` → **Rendering** and
`zigame rendering <dir> ls|set <json-object>` edit it through the shared operations
(`get_rendering_settings` / `set_rendering_settings` over `project/rendering_settings.zig`),
which validate the whole patched manifest before one atomic save and work while playing or
paused; see docs/PROJECT_FORMAT.md for patch/reset semantics and validation. The Rendering page
drafts its values and records a direct edit only on Apply, starting from the saved values so
fields it has no row for survive. `rendering.textures` beside it is how much graphics memory
textures may take (docs/ASSETS.md → "Streamed textures").

Hosts call `WorldRenderer.renderWithSettings` with the requested session's settings
on each frame. `activePostParamsWithSettings` resolves priority and reuses the same
finite/clamp conversion as camera components. Settings do not remain in renderer
state: a screenshot of another session cannot change the next preview frame.
World-only `render`/`renderToPixels` remain neutral; callers with explicit project
context use `renderWithSettings`/`renderToPixelsWithSettings`. HUD and screen widgets
are painted after these world effects.

**Two fragment entry points, one shader file.** `pbr.wgsl`, `particles.wgsl` and
`sprites.wgsl` each grew a second entry point (`fs_main_hdr`) alongside the original
(`fs_main`): identical up to the final step, but returning **linear, un-tone-mapped** colour
(for the mesh shader: also un-gamma-encoded) instead of running the LDR pipeline's tone map +
gamma. `gpu/forward_pipeline.zig`, `gpu/sprite_pipeline.zig` and `gpu/particle_pipeline.zig`
each build a second, HDR-targeting pipeline object from the exact same shader module
(`LitVariant.hdr` in `ForwardPipeline.lit`, `ForwardPipeline.sky_pipeline_hdr`,
`SpritePipeline.pipeline_hdr`, `ParticlePipeline.{alpha,additive}_pipeline_hdr`). The
forward pipeline's HDR variants and its skinned main variant are built **the first frame that
draws through them** (`ensureVariantsFor`, called before the pass is
recorded), and so is FXAA's pipeline: each is a full compile of `pbr.wgsl` (or `fxaa.wgsl`),
and in a browser the first seconds of a game wait on every compile made at start-up — the web
gate's real-time check went from 50 steps a second to 42 when the shadow code grew
`pbr.wgsl`, and to 59 once five of the ten `pbr.wgsl` compiles moved to first use
(`forward_pipeline_tests.zig` counts `LitPipelines.built`: 4 at init). A native window
builds them before its first frame instead (`WorldRenderer.warmUp`, "Smooth motion" →
"Spikes"): there no browser waits, and a first use mid-game would cost that frame. `WorldRenderer.render` picks LDR or HDR pipelines with one `hdr: bool`, derived
once from `activePostParams` and threaded through every draw call for the frame.

**The frame, with post-processing active.** `gpu/post_pipeline.zig`'s `PostPipeline` owns an
RGBA16Float **HDR intermediate** the same size as the final target (lazily created —
`ensureSize` — the first frame any camera's `PostProcess` is active; a project that never
uses it allocates none of it) plus a **4-level bloom mip chain**, each level half the
resolution of the one before, starting at half the intermediate's own size. The mesh pass,
then the sprite pass, then the particle pass — in that order, unchanged from the LDR path —
all render into the HDR intermediate instead of the caller's target (sharing the same depth
buffer `ForwardPipeline` already owns, so sprite/particle depth-testing against opaque
geometry is untouched). Then, where the frame would otherwise be done, `WorldRenderer.render`
calls `PostPipeline.render`: a **bloom chain** (threshold → 3 downsamples → 3 upsamples,
skipped entirely while `bloom == 0` — the composite pass multiplies the bloom sample by
`bloom` regardless, so a stale bloom texture from an earlier bloom-on frame can never leak
into a bloom-off one) followed by **one full-screen composite pass** — exposure → bloom add →
tone map → colour grade → vignette → chromatic aberration → film grain — that writes the
graded, gamma-encoded result into the caller's actual target (or, with `fxaa`, into the
intermediate the FXAA pass then reads — below). This happens *after*
the particle pass and *before* the HUD overlay (drawn by the caller, outside `render`) and the
screenshot readback, so both see the post-processed picture.

**The dynamic-offset uniform scheme.** The bloom chain is up to 7 draws recorded into ONE
command encoder and submitted once, the same shape `gpu/forward_pipeline.zig`'s shadow passes
now use for their own per-pass uniform. Rewriting one small uniform buffer between those
draws with `wgpuQueueWriteBuffer` would not give each draw its own value — every
`wgpuQueueWriteBuffer` call made before the single `wgpuQueueSubmit` lands on the buffer
strictly before that submitted command buffer executes at all, so every recorded pass would
read only the LAST write. `post_pipeline.zig` writes every pass's own `BlurUniforms` into one
buffer in a single call before any pass is recorded, each at its own 256-byte-aligned slot,
and binds each pass with that slot's dynamic offset (mirroring `ForwardPipeline`'s shared
joint buffer).

**The clear-colour gotcha.** `world_renderer.clear_color` is a **display-referred** value:
the LDR main pass writes it straight into the target via the render pass's `clearValue`, with
no shader involved at all — background pixels (nothing drawn there) never go through
`fs_main`'s tone map/gamma. The composite pass has no such exemption: it runs over every pixel
of the HDR intermediate, background included, so clearing the HDR texture with the *same* raw
value would tone-map and gamma-encode an already-display-referred colour a second time (measured:
a background channel of `0.10` came back as `99` in the final 8-bit output instead of the
correct `25`). `ForwardPipeline.hdrClearColor`, refreshed every frame from the active camera's
parameters, is the *linear* colour that reproduces `clear_color` again after exactly one tone
map and one gamma encode: it inverts the selected curve (ACES's rational degree-2/2 form has
an exact quadratic inverse — no iteration; Reinhard is `y / (1 - y)`; `none` is the
identity) and the exposure gain, capped so a large negative exposure cannot ask for a value
that stores as `inf` in `RGBA16Float`. So any `PostProcess`'s background matches the LDR
path's — it used to be exact for ACES at 0 EV only (`reinhard` moved a 19/255 background to
30/255).

**Parameters are sanitised, not just typed.** The schema type-checks a float; it never
range-checks one, and a scene file can hold `NaN` or `inf`. `activePostParams` routes every
field through `finite(value, no_op)` first and then bounds the unbounded ones (exposure to
±32 EV so `exp2` stays finite, the grade gains, the bloom threshold, the grain seed) —
`gpu/post_params_tests.zig` covers it with no GPU. The order matters: see the `clamp` trap
below — a clamp does not remove a NaN, it turns it into the maximum.

**Resizing.** The HDR intermediate and the four bloom mips are recreated only on a real size
change (`ensureSize`); `Surface.deinit` must `wgpuTextureRelease` as well as
`wgpuTextureDestroy` (destroy frees the GPU allocation, it does not drop the handle), and
bind groups are dropped *before* the views they hold. The chain is not freed when a camera
later turns post-processing off — a retained ~7 MB at 720p rather than churn.

**`grain_seed`.** `PostProcess.grain_seed` is authored data, not a value the engine advances —
the renderer combines it with `WorldRenderer.render`'s own `time` parameter
(`grain_time = time + grain_seed`) to get a value that changes every rendered frame without a
dedicated `Session.tickSystems` entry; two cameras with different seeds show different grain
patterns even at the same instant.

**Bloom.** Threshold (`fs_threshold`, keeps only the excess luminance above
`bloom_threshold`, preserving hue) → three downsample passes (`fs_downsample`, a 4-tap box
average, the standard dual-filter/Kawase halving) → three upsample passes (`fs_upsample`, a
9-tap tent filter, additively blended onto the next-larger mip: `SrcFactor=One,
DstFactor=One`, `LoadOp=Load`) → the composite pass samples mip 0, bilinear-upsampled to full
res by the sampler, and adds it scaled by `bloom`.

**FXAA** is NVIDIA's FXAA 3.11 (Timothy Lottes, 2011): `FxaaPixelShader`'s PC quality path
at its default preset 12 (search steps 1.0, 1.5, 2.0, 4.0, 12.0) and default tuning (subpix
0.75, edge threshold 0.166, edge threshold min 0.0833), line for line in `shaders/fxaa.wgsl`.
It is its own pass after the composite: with `fxaa` on, the composite writes an RGBA8
intermediate (`PostPipeline.ldr`, made the first frame FXAA is asked for) and the FXAA pass
reads it — the display-referred, graded, vignetted, grained image, which is what FXAA is
designed for — and writes the target. Luma is `dot(rgb, (0.299, 0.587, 0.114))` of each
fetch, where 3.11 reads it from alpha; luma is linear in rgb, so it commutes with the
bilinear fetch. Every fetch is `textureSampleLevel`, which WGSL allows in the per-pixel
branches of the edge search. (It replaced a single-tap approximation inside the composite
that blended toward the 4-neighbour average — cheaper, and not FXAA.)

**The reference.** `gpu/fxaa_reference.zig` is the same 3.11 code on the CPU (core tier;
its unit tests check a straight edge against numbers worked by hand from the shader: 13 and
242 either side of a black|white step). `gpu/post_fxaa_render_tests.zig` renders a frame
with FXAA off, runs the reference on it, renders the same frame with FXAA on, and compares
every pixel. FXAA branches on comparisons that flat colours land *exactly* on — a span end
fetching 72.25/255 against a threshold of 52.25/255, a span that runs out with its end luma
at exactly 0 — where the answer is decided by the last bit of rounding (the GPU's bilinear
unit, fused multiply-adds; the two ends of one span can round opposite ways). The
reference therefore numbers every near-tie comparison it meets (`Probe`) and lists every
answer FXAA may give for a pixel (`answers`, flipping each combination of ties). Measured
at 320×240: the GPU is within 2/255 of one of FXAA's answers at **every** pixel; among the
pixels with a unique answer the worst difference is **1/255** (mean 0.0021 lit, 0.0006 flat);
the reference changed 1,338 pixels of the lit frame, 195 of them with two answers.

**Cost.** Headless-measured on an RTX 4080 SUPER, 1280×720, 60 timed frames (`renderToPixels`,
readback included): a scene with post-processing off (default path, unchanged) averages
**1.58 ms/frame**; the same scene with a `PostProcess` active and `bloom = 0` (composite pass
only, no bloom chain) averages **1.62 ms/frame** — a **0.03 ms** delta; with `bloom = 1` (the
full threshold + 3-down + 3-up chain, then composite) **1.72 ms/frame** — **0.13 ms** over the
disabled baseline, **0.10 ms** for the bloom chain alone.

### Screen-space effects

Between the scene and the composite, `gpu/post_effects.zig` runs the effects a camera's
`PostProcess` (or the project fallback) asks for — each a full-screen pass over the HDR
(linear) image that reads the main pass's depth buffer (`Depth32Float`, `textureLoad`):

```
scene HDR ─▶ SSAO ─▶ TAA ─▶ motion blur ─▶ depth of field ─▶ bloom + composite (reads the last one's output) ─▶ FXAA
                        ▲        ▲
              motion vectors (gpu/velocity_pass.zig)
```

The screen-space reflections come earlier, inside the scene: what is drawn over a floor lies
over its reflections ("Screen-space reflections", after the cost table).

`PostEffects.run` chains them through two ping-pong `RGBA16Float` surfaces and returns the
view the composite reads (`PostPipeline.renderFrom`, which makes its two source bind
groups for that frame when the view is not its own HDR intermediate). Nothing is compiled
or allocated until a frame asks for an effect (`WorldRenderer.effects` is made on first
use, each surface on its first pass), and a frame that asks for none never calls `run`: a
`PostProcess` with every effect at 0 renders as before (tested). Bind groups
are made per frame and released after the submit — their inputs are other objects' views,
recreated on every resize, and a cached group keyed by view pointer is the "released view
comes back at the same address" trap below. Fields are in the component table
(docs/PROJECT_FORMAT.md); the project fallback (`rendering.post_process`) carries the same
names, and the editor's Rendering page drafts the rows it shows while keeping the rest.

**SSAO** (`ssao` 0–1, `ssao_radius` metres, default 0.5). `fs_ssao` rebuilds the view-space
position from depth (the camera's projection, inverted) and the normal from the nearer
neighbour on each axis (so a silhouette does not bend the normal of what is behind it),
then takes 16 samples on a Fibonacci spiral over the hemisphere, denser and shorter near
the normal, turned per pixel by interleaved gradient noise. A sample counts where the
surface there is in front of it by more than 2.5 cm, faded out when that surface is
further than the radius (a wall far behind an edge hides nothing). It fades out where the radius is
under four pixels of the half-size picture, and is gone under two: at 1080p, with a field of view of
60° and a radius of 0.5 m, from 58 to 117 m. An orthographic camera's distance changes nothing, only
how much it shows. It also fades out where one step of the depth buffer comes near the 2.5 cm. That is
the near plane's doing, whatever the far one: with the default 0.1 m from 70 to 145 m, with 0.5 m from
about 200 to 300 m, so a larger radius or picture shows no further. Beyond, the samples read the steps, and hills
kilometres away had specks and lines (27,177 of 307,200 values changed, now 0). The open fraction goes to
the power `2.5 · ssao`. It is worked out for one of every four pixels. The samples land all
over a circle of the picture, and the pass is limited by what it reads (the same loop in fewer
instructions was no faster), so `fs_distances` first writes a quarter of the depth buffer as
distances (`R32Float`) and the samples read that. `fs_ssao` keeps the occlusion with its
distance (`RG16Float`); `fs_ssao_apply` averages the 3×3 texels around a pixel, a texel counting the less the further
its distance is from the pixel's (a tenth as much at 3 %, nothing past 10 %, so nothing
spills across a silhouette), and multiplies the scene by it — every light, not only the
ambient term, the usual screen-space compromise. A thing thinner than two pixels can fall
between the pixels worked out, and is then left alone. Measured
(`gpu/ssao_render_tests.zig`, a cube on a floor, sun overhead, no shadows): the floor 5 cm
from the cube **220.0 → 187.2** luma with `ssao = 1`, open floor and the cube's top **220.0 →
220.0**.

**Motion vectors.** Motion blur, TAA and a picture rebuilt over time ("Render scale") need, for
every pixel, where what it shows was on the last frame. A scene with `ModelScatter` or a glTF
model in a `TerrainScatter` rule uses the motion vectors below even without a
`rendering.resolution` block. This keeps the render size unchanged and lets all stationary
surfaces in that scene share the main pass’s depth.

Without a resolution block, successive screenshots still accumulate TAA
samples, including in a scene with scattered models. A resolution block
keeps its independent stills and its separate history for a film.

Without the block or scattered models, the game keeps zigame 1.0 motion blur and TAA.
Only whole meshes and the camera move (`gpu/mesh_velocity.zig`).
`gpu/older_look_render_tests.zig` checks those pictures. The rest of this part, and
"What has no surface" below, applies to scenes with the block or scattered models.

Most of a frame moves with the camera alone, and that is worked out from the
depth buffer: the pixel's clip position through `velocity_pass.reprojection` (this frame's
camera to the last one's, in doubles since the two nearly cancel, and no motion at all for a
camera that stood still). `gpu/velocity_pass.zig` draws again only what moved **by itself**,
with both frames' positions, into an `RG16Float` target: the move in uv since the last frame,
16 where nothing moved by itself. It has no depth buffer of its own: a pixel counts only
where the main pass's depth is this surface's, so a wall in front, a cutout's holes and a
crossfade's dither are right without being drawn. A still frame needs no vectors except for fur when
smoothing over time. Its visible samples carry a tag in the motion target's second
half float (`fur_velocity_tag.wgsl`). What each thing keeps of the last frame:

| What moves | Kept |
| --- | --- |
| a mesh | its matrix (`WorldRenderer.previousWorld`; at the end of a frame those that moved are written) |
| a skeleton | the joints: the frame's joint buffer changes places with the last one's (`JointStore`), and the pass skins each vertex twice |
| a morph, water, cloth | the vertices it was drawn with: this frame writes into the buffer of the one before (`gpu/world_motion.zig`), whether the processor writes it or the card; a morph that was at rest comes from its mesh |
| a crowd's units, near, mid-distance and as cards | the place every instance was drawn at, kept on the GPU by the unit's stable id (`gpu/crowd_motion.zig`, `shaders/crowd_motion.wgsl`), and the walk baked at the last frame's time |
| mesh particles | each particle's matrix, while it is the same particle |
| what grows on the ground and leans with the wind | nothing: the gather pass leans it by the last frame's wind as well, and both are drawn from its buffers |
| an outline | the motion of the mesh under it |
| a sprite, a tile map | where it was, and which part of which picture it showed (`gpu/sprite_motion.zig`) |

A new thing, one that was away or hidden on the last frame, one whose model was swapped, one that
has the id of something gone (after a rollback too), a level of detail that just changed or a new
world has no last frame and moves with the camera. On a window that has just been given another size
nothing has one, nor has the camera: the same point was elsewhere on it. Across a cut of a film
(`story/film_lens.zig` counts them; docs/STORY.md → "The picture") the camera has no last frame: the
picture is neither smeared nor mixed with the shot before. A mesh in the same pose, or
with the same morph weights, as on the last frame did not move. A frame without motion blur, TAA or a
rebuilt picture keeps nothing and draws no vectors.

⚠ Most draws are not made anew for a frame ("Kept draws"), and what nobody sees is not made at all
("Unseen characters"). So a frame notes every visible entity it draws, kept or not, or something that
stood still would come from nowhere on the frame it begins to move; a row that did not change is not
asked where it was; and a morph or a cloth that comes back into view has no last shape
(`world_motion.noteUnseen`). ⚠ Two lines of frames are drawn from one table, the window's and the
pictures somebody asks for (`gpu/frame_past.zig`): when the window goes on, every row that moved since its
own last frame is looked at again (`noteKeptMoved`). Each line has its own mesh of what is rewritten
on the CPU, and its own places of a crowd: with one for both, a picture asked for in between was what
the window's next frame measured from. The pictures' are let go when the window goes on. Until then
they cost 80 bytes for each instance of a crowd (0.8 MB for 10,000 units) and a second mesh for each
morph, sheet and lake they show: 5.8 MB for a lake of the finest grid (256 a side), 2.1 of them in
main memory.

Sprites leave no depth, so the pass draws them after the meshes, in their own order, and what a
cutout leaves open shows the motion of what is under it. Seen without perspective by a camera that
does not tilt, the picture slides as one whatever its depth, and only the sprites that move by
themselves are drawn. A sprite that turns to another cell of its sheet says so where the two cells
differ, in the last digit of its motion (`as_kept` of `velocity.wgsl`): what it showed there is no
past of what it shows now. The history is counted in **viewer frames**
(`WorldRenderer.view_frame`), never in `frame_index`: a reflection probe's capture draws the
world before the frame does, and moves `frame_index` too. Captures are never jittered, keep
nothing, and let go of no shape: what a probe does not see, the frame after it may.
⚠ An instance laid out outside `pushDraw` appends its previous model too
(`instance_previous`, in step with the instance buffer); a path that forgets falls back to
"nothing moved", with one warning. ⚠ A path that writes a drawn mesh's vertices goes through
`world_motion.rewrite`, or its last shape is lost.

Measured (`gpu/velocity_render_tests.zig`, 256×192, one thing moving under a still camera):
the mean change of its pixels since the last frame, and what is left of it once the vectors
carry the last picture along. What is left is edges without anti-aliasing, what came out from
behind them, and light that changed.

| | change | carried along |
| --- | --- | --- |
| a textured cube, by its transform | 71.1 | 3.0 |
| a walking fox, by its skeleton alone | 7.3 | 3.7 |
| a morph | 15.8 | 0.7 |
| cloth in a gust | 6.2 | 1.2 |
| a crowd: cubes, animated models, cards | 12.2, 27.9, 30.3 | 2.5, 8.5, 8.7 |
| mesh particles | 35.6 | 18.0 |
| an outline | 57.9 | 5.3 |
| water, against its own waves | | 1,595 of 1,600 points within half a pixel |

**What has no surface.** Particles, glass and every other blended layer but the sprites leave
neither a depth nor a vector, so their pixels follow whatever is behind them. TAA would then keep a
spark's place for frames after it flew on, and show it at a tenth of its light.
`gpu/layer_change.zig` marks those pixels as not to be trusted. The picture's luma is kept before
the first layer is drawn and taken again after the last, at half size (and around the sprites, which
have vectors and count for nothing here); the difference is the light the layers added, and
`shaders/layer_change.wgsl` holds it against what they added on the last frame, texel by texel over
the 3×3 around. More of this frame is taken where over 65 % of that light is there on only one of
the two frames, so that it has moved (all of it from 95 %), and the texel itself changed enough to be
seen, by over 4 % of the light there (all of it from 15 %): where the spark is and where it was.
⚠ How much light the layers have as a whole says nothing. A fade, a flash and a lamp that flickers
change it and stay where they are, and what is around them says what their past may look like, as for
a surface; doubted for that, still things shimmered. ⚠ Of a pane of glass that slides, half is where
the other half was, and by that rule nothing has moved. So where a see-through mesh moved by itself
on the screen (`gpu/moved_panes.zig`: up to 16 rectangles, and a windscreen that goes along with the
camera is none), it is enough that the change can be seen. The jitter alone moves every still edge by
up to a pixel, so what is compared with is an average of the last frames that starts again where
something did change. A window that stands still adds the same every frame and goes on being smoothed.
It runs only on frames that keep a history and draw such a layer, and on the one after.

Measured (`gpu/layer_change_render_tests.zig`): additive sparks flying three pixels a frame keep
**all** of their light through TAA (54 % without the mark) and leave none behind them, and small ones
over a bright wall **96 %** (26 % before their own rule). Bars of coloured glass sliding by are
**7.4** of 255 off through TAA, and 12.6 before the rectangles. Smoke, a fade, a flash and a sprite
that turns its pages are at most **1.3** further off than one frame drawn alone, and an edge creeping
behind a still window is smoothed as before (flicker energy **1.61 → 0.16**).

**Motion blur** (`motion_blur` 0–1: the share of the frame's motion smeared — a film
shutter; 0.5 is 180°). `fs_motion_blur` is McGuire et al.'s reconstruction filter ("A
Reconstruction Filter for Plausible Motion Blur", 2012): the fastest motion within 48 px
(a 5×5 grid) sets the streak, so the still background next to a moving object blurs over it
too. Every 8×8 block of pixels shares that search (`fs_motion_blocks` takes each block's
motion, `fs_motion_fastest` the fastest around it, both timed as `motion_search`); each of the
jittered taps along the streak, one for each pixel of it from 4 to 24, counts
where the tap's own motion carries it over this pixel and it is in front, where this
pixel's motion carries it over the tap and the tap is behind, or where both blur together.
Streaks are capped at 48 px. Measured (`gpu/motion_blur_render_tests.zig`, 320×240, a white
cube 0.6 m (35 px) further right in the second of two frames): pixels between 10 % and 90 %
across the row through it **0 → 25**, down the column **0 → 0**; the camera panning 0.6 m
past a still cube **33** across and **0** down, a still frame **0**. Left: the jitter reads as
grain on a single frame (TAA smooths it), and a sprite or a particle blurs with what is behind it.

**TAA** (`taa` bool; a project with `rendering.resolution` has "Render scale" → "Over time" in its
place). The scene's camera — only the main, sprite and particle passes; the
shadow fit, the motion vectors, the effects and the editor's gizmo overlay keep the true one —
is shifted by a sub-pixel offset every frame (`gpu/taa_jitter.zig`: Halton (2, 3), eight
offsets, applied to the projection so it works for orthographic cameras too;
`JitteredCamera`). What an effect file draws goes through the shifted camera as well, or what
lies on a floor far away would be under it in some frames. `fs_taa` then reprojects last frame's
result along the motion vector of
the nearest-depth pixel of the 3×3 (so an edge moves with the object in front), clamps it to
the colour range of this frame's 3×3 neighbourhood (a ghost — what the history holds and this
frame cannot — is cut off), and blends in 10 % of this frame, comparing and blending in
Karis's `c / (1 + max)` space so one bright pixel cannot keep a neighbourhood alight; where a
layer without a surface changed it takes as much of this frame as changed (above). In a project
with the block it also takes up to 70 % of this frame right beside what moves by itself: the past
there saw something else, and a running animal had a pale rim. The
history is two `RGBA16Float` surfaces ping-ponged inside `PostEffects`, good only for the very
next frame of the same world at the same size (otherwise the frame passes through as it is).
Motion blur and depth of field run on TAA's output. A single render (a screenshot) is frame 1:
no history, the jittered frame as it is — deterministic, since the jitter follows the
renderer's frame counter. Measured (`gpu/taa_render_tests.zig`, 160×120 orthographic, a white
panel whose slanted edge creeps 0.1 px a frame, frames 16–39): the edge's flicker energy (the
summed squared frame-to-frame change over the band it crosses) **128.98 → 20.21**, the band's
mean coverage 0.589 → 0.606 (the same picture). Left: TAA does not help a feature thinner
than a pixel that no jittered sample in the 3×3 hits (the clamp then removes it from the
history — the usual limit of neighbourhood clamping).

**Depth of field** (`depth_of_field` 0–1, `focus_distance` metres, default 10, `focus_range`
metres, default 3). A pixel's blur radius is 0 inside the sharp band (`focus_range` deep
around `focus_distance`) and grows to `depth_of_field × 16 px` (at 1080p, scaled with the
image) over another `focus_range` either side; the sky counts as far. The blur is worked out
at half size. `fs_dof_half` makes four pixels one, each counted by how blurred it is, so a
pixel in focus gives a blurred one nothing. `fs_dof` gathers 32
taps on a Vogel disk as wide as the texel's own blur, each weighted by how far *its* blur
reaches back to this one — so something in focus never smears into the blurred background
around it. `fs_dof_apply` lays that over the sharp picture where a pixel's own blur is wider
than half a pixel, fading in up to two; a pixel in focus keeps its bytes. Measured (`gpu/dof_render_tests.zig`, 8×8 checkerboards at 3 m and 20 m, 400×300,
sharpness = mean luma step between neighbours): focused on the near board, the near board
**50.65 → 50.65** and the far one **50.65 → 3.58**; focused far, the other way round; and behind
a sharp white board nothing grows brighter. Left: a
blurred foreground does not spread over an in-focus background behind it (a gather cannot;
that wants a separate near-field pass).

### What is left

Sprites, particles and
skinned meshes all get the same post-processing every mesh does (each renders into the HDR
intermediate through its own `fs_main_hdr` entry point — the skinned pipeline's variant came
with the hardening pass, pinned by `gpu/skinned_render_tests.zig`'s "skinned under a default
`PostProcess` matches no `PostProcess` within 2/255"). FXAA runs at preset 12 only (no
quality or console presets). The HDR chain is retained after a camera turns
post-processing off (~7 MB at 720p) rather than freed, and so are the effects' surfaces.

Of the screen-space effects: SSAO darkens every light, not only the ambient term (it runs
after lighting); depth of field has no near field (a blurred foreground does not spread over
an in-focus background); TAA's neighbourhood clamp drops detail thinner than a pixel. Run
together the effects are memory-bound (the cost table above) — a two-channel velocity target is the obvious saving. The browser build runs the
same shaders, but `node tools/web/check.mjs` only exercises the default frame and bounced light, so
of the effects only the reflections have been compared there ("Screen-space reflections", below).

## Render scale

`project.json` → `rendering.resolution` draws the scene at a share of the screen's size and shows
it at the screen's own. Half the side is a quarter of the pixels for everything the scene shades,
and the text stays as sharp as ever. Without the block, or at a `scale` of 1 with the `spatial`
upscaler, a frame is drawn as it always was, byte for byte, and nothing is made for it.
Settings → Rendering has a row for each field, under "The scene's size", and takes the block away
again at 100 % with nothing else set.

| Field | Default | What |
| --- | --- | --- |
| `scale` | 1 | the drawn picture's side against the screen's, 0.33 to 2; above 1 every pixel of the screen is the average of several (four at 2) |
| `min_scale`, `max_scale` | 0.5, 1 | what a player's own choice stays between; `scale` itself is always allowed |
| `frame_rate` | 0 | frames a second a window holds by changing the scale between those two; 0 leaves it alone ("Holding a frame rate" below) |
| `quality` | `project` | `project` keeps the scene's settings. With a frame rate, `auto` measures how long the GPU takes and chooses a level. Use `standard`, `balanced`, `low` or `minimum` to set one directly. |
| `quality_when` | empty | Optional game variable name, up to 23 bytes. While the flag or number is off or missing, Auto holds both the level and the scale. |
| `upscaler` | `temporal` | `temporal` rebuilds the picture from the frames before it, and is the better anti-aliasing at a `scale` of 1; `spatial` enlarges each frame alone, and at 1 leaves it as it is |
| `sharpness` | 0.5 | how much of the sharpness an average over time loses is given back, 0 to 1 |

**What is drawn at which size.** At the drawn size: everything in the scene, decals, glass,
reflections, SSAO, depth of field, the edges, the painterly pass and the god rays. At the screen's:
motion blur (with `spatial` at the drawn size), small particles (below), what falls from the sky ("Rain, snow and
sand"), bloom, exposure and the
grade, FXAA, vignette, grain, the pixel and CRT stages, the HUD, a game's screens and text, debug
lines and the editor's gizmos and outlines. `taa` does nothing under `temporal`, which takes its
place. The air's grid goes by the screen's size too, and so do the lamps' maps in their atlas. The other
shadow maps and a reflection probe's capture have sizes of their own and ignore it. A
screenshot, `probe_pixels` and a replay filmed draw the project's scale like any other frame and
answer in the size they were asked; a photo (`capture`) has every pixel.

`gpu/render_scale.zig`'s `FrameSize` is both sizes of one frame, made from the settings and the
target at the start of `renderWithSettings`. ⚠ A pass that reads the depth or the scene's picture
takes `size.width` and `size.height`; one that draws on the target takes the target's. The drawn size
is whole pixels, so its shape is a little off the screen's: the projection's aspect is always
`size.aspect()`, the screen's, and a custom camera hook must not work it out from the drawn size.
`zigame perf` tells both sizes, and names a lower `scale` as a step where the scene's pixels are what
the graphics card is slow with (docs/TESTING.md → "Why is it slow?"). ⚠ A new pass at the screen's
size is named in `harness/frame_report_words.zig` (`window_passes`), or it is held against the scene's.

A frame with post-processing draws its scene and effects in the HDR intermediate at the drawn size,
is enlarged there (`gpu/upscaler.zig`'s `light`), and goes on to bloom and the composite at the
screen's size. One without draws on a picture of the target's own format, and `show` puts it on the
target. The editor's lines test the smaller depth: below 1 a line is hidden only where the farthest
of the four depths around it is in front, so a line on a surface does not break up.

**Textures stay sharp.** A smaller picture would pick a coarser mip level, and the enlarged frame
would look out of focus. `scene.mip_bias` is log2 of the scale (0 at 1 and above), and every read of
a mipped texture in the scene's shaders takes it (`textureSampleBias`). What reads with gradients of
its own scales them by `scene.gradient_scale`: the height ground, a surface with depth, detail, wear
or a second layout of its textures (`pbr_surface.wgsl`), and a lit decal
(`gpu/render_scale_surface_render_tests.zig` holds each of them to the noise of a picture that is drawn
whole). Textures are streamed by the same level (docs/ASSETS.md → "Streamed textures"). A custom
material that reads a texture of its own passes `scene.mip_bias` too. Models pick their level of
detail by the larger of the two heights, so a scale that changes while the game runs never swaps a
mesh.

**One frame, enlarged** (`spatial`, `shaders/upscale.wgsl`) is a cubic through the 12 nearest pixels
(Keys, 1981), turned along the edge it lies on: the four pixels in the middle say which way the
picture changes (steering kernels: Takeda, Farsiu and Milanfar, 2007), and along the edge the filter
is wide, across it sharp. The result stays between those four, so nothing rings. It works on colours
squeezed to 0 to 1, so one very bright pixel does not grow; a lamp two or three drawn pixels across
has about half of its glow. Above 1 it is the plain average of the area a pixel covers.

**Small particles** (`gpu/small_particles.zig`, `shaders/particles_small.wgsl`). A spark two pixels
wide is one drawn pixel at half the side, and somewhere else on the next frame: nothing can be
rebuilt from that, and it came out softer, dimmer or not at all. So a particle less than 6 drawn
pixels high is left out of the scene and drawn onto the whole picture afterwards, from 6 to 10 a
part of it with each, and a larger one with the scene. The scene's depth hides them, by the drawn
pixel. Ribbons, mesh particles and an emitter behind a pane stay with the scene, and so do all of
them under depth of field and the painterly pass, which are done to the scene as a whole. ⚠ They lie
over whatever blended layer is in front of them, smoke too.

**A flat game**: sprites or tile maps before an orthographic camera, and nothing with a surface
(`world_sprites.isFlat`). Drawn with every pixel, each pixel of it is its artist's own and nothing
is left to rebuild, so at a `scale` of 1 `temporal` leaves it as it is, byte for byte. Below 1 it is
rebuilt over time like any scene, and so it is at 1 while a `frame_rate` is held, since the next
frame may be smaller and the look has to stay. ⚠ `spatial` is the worse choice for pixel art at a
size in between: at 0.67 or 0.8 of the side one frame has some of the artist's pixels drawn twice and
others once, and every edge is uneven.

**The player's own.** A `Setting` widget named `render_scale` puts it on an options screen
(docs/UI.md → "Options"): the choice is kept with the player's progress and replaces the project's
`scale` wherever the game is played (`gameflow_ops.renderingSettings`: the game's window, the
browser). Screenshots, the bench and tests keep the project's, whoever played before them.

### Over time

`temporal` (`gpu/temporal_upscaler.zig`, `shaders/temporal.wgsl`) moves the camera by a part of a
pixel every frame and keeps the picture so far at the screen's size. The places in a pixel are a
Halton sequence's, as many as give every pixel of the screen eight samples (`taa_jitter.turned`: 32
at half the side), shuffled inside every four, another way on every turn. ⚠ In their own order they
fall into step with ground that comes down the screen by two thirds of a drawn pixel a frame: the
samples land on the same spots of it again and again, a line between them goes unseen for 26 frames
instead of 3, and a band of the paving had no joints while the camera walked. Every regular order has
such speeds; shuffled, none is left.

Three passes add a frame to it:

1. **Follow**, at the drawn size: where every pixel was on the last frame. An edge moves with what
   is in front of it, so the motion is the nearest surface's of the 3×3 around, unless they are one
   surface on a slope. The past does not show a pixel that was behind everything around it then.
   ⚠ Around what moves by itself that is not enough: a leg is thinner than those nine, so nothing
   there was "behind". Such a place is marked instead: the ground starts anew once the leg has gone,
   and right beside the leg the past counts for a third. What crosses the screen by itself also
   forgets up to a third of its past every frame, since its light changes as it turns; a character
   the camera follows does not.
2. **Gather**, at the screen's: the past, read with a cubic and clipped to two standard deviations
   of the nine samples around, and this frame's samples, each counted by how near the middle of the
   screen's pixel it fell. That Gaussian is as wide as a drawn pixel where the past is gone or was
   clipped, and as wide as the screen's from one whole sample on (⚠ narrow from the start, it gives
   the pixel a sample fell on ten times what its neighbours get, and fast things are a grid of
   dots). ⚠ While the camera moves a pixel never has more than one or two, and a line that comes
   down the screen was a row of dots for the same reason: along a line, where the picture changes
   far less than across it, the Gaussian stays wide until there are three. The alpha counts the
   samples a pixel has, 8 at the most. ⚠ Reading the past between its pixels makes it a little
   softer every time, which adds up while the camera moves: a read half-way between two pixels costs
   a fifth of the samples, so a moving picture is made anew as fast as it blurs. The cubic is
   steeper than Keys' own as well (-0.7, not -0.5), which is meant for a picture that is read once:
   of stripes two pixels wide such a read keeps 95 % instead of 88 %. ⚠ On rough ground a shadow
   that has gone is within two deviations, like one more dark stone. So the mean of the past over
   the nine samples' own area is compared with theirs as well, twice as strictly. ⚠ Light is
   compared squeezed into 0 to 1, where 1 is light without end, and a cubic swings past an edge:
   beside a lamp a pixel came out at 65504, and bloom spread it over the screen. So nothing gets
   more light than the brightest around it, not even a little: every pixel of a small lamp has an
   edge beside it, so a quarter more was taken on every frame, and far lamps glowed up to half as
   much again. Left: the mean of squeezed light is darker than that of light, so a lamp two drawn
   pixels across has nine tenths of its glow and one of a single pixel half.
3. **Sharpen**: away from the mean of the four neighbours and never past the brightest or the
   darkest of them, and less where a pixel has fewer than two samples: there is nothing to give
   back.

**Thin things.** A wire thinner than a drawn pixel is in the picture only on some frames, and
clipping would take it out on the others. A pixel that stands out from every 2×2 block it is in is
held: the past may stray from what is around it by the wire's own contrast, and by less with every
frame no sample falls on it. What is held moves by the wire's distance, not by that of what is seen
behind it. ⚠ While the camera moves, a wire was in front of another place of the wall behind it on
the last frame, so it is not found where that wall was, and a cable before the sky lost half of
itself at a run. It is looked for up to seven drawn pixels on, the way nearer things go, and only a
thing that is as much nearer as those pixels take counts. Nothing that moves by itself is held. ⚠
Nor may a wire take the distance of what is in front of it: held at a post's, a cable was drawn once
more beside itself on every frame of a walk, and the copies lived off the real one. So of the four
notes around a place only those of one thing count, and what a nearer thing parts from on the screen
is let go. ⚠ A shadow must not be held: it leaves a streak of small squares behind whatever runs.
Its soft edge is unlike all of its neighbours too, but thin it is not, since the block on one side
is no darker and the one on the other no brighter. Its tip is thin, and so are painted lines, which
do need holding: with nothing held a still picture is 8.8 of 255 off instead of 6.6. What tells them
apart is the place a sample falls on. One that misses a line fell beside it, and the longer it is
missed the thinner it must be, so the past shows little of it there; where a shadow has gone, the
past still shows it right there, and it is let go at once. Left: where the edge of a running
animal's shadow has just passed over a joint thinner than a drawn pixel, that joint is broken for one
to three frames, until a sample falls on it in the new light.

**Stripes as fine as a drawn pixel.** All the samples of a place fall on the same part of its
stripes: it is all dark on one frame and all light on the next. Nothing around says that the past was
right, so it was clipped away each time, and a band of a printed chart flashed in a picture where
nothing moved: two frames were 38 of 255 apart there, 3 now. The first pass notes how light every
drawn pixel was on the last three frames. A place that went dark, light, dark and light on four in a
row swings, and for about a second its past may stray that far (`unrest_of`). ⚠ A wire comes and goes
too, but then the nine samples are further apart than two frames are, and such a frame counts as one
where nothing changed. A light that goes out and a flash never go back and forth. The thin shadows of a running
animal's feet can, and left dark specks behind for a second: a place that is alike on four frames in a row
swings no more, and stripes hardly ever are. Left:
what is lit on every other frame only is shown half as bright. ⚠ In an order of the samples that
comes back, some stripes never swing four frames in a row.

**What has no surface** (large sparks, smoke, glass) is taken from this frame where it changed
(`layer_change.zig`, "Motion vectors" above); small sparks are not in this picture at all ("Small
particles" above). A sprite and a tile map are followed like a mesh, and where a sprite shows another
part of its picture than on the last frame, it starts anew.

**Textures** are read one mip level finer than their size on the screen: many samples a pixel can
carry that.

**A frame without a past** has its samples in the middle of its pixels and is shown by `spatial`: the
first one, a cut (the camera looks more than 40 degrees elsewhere at once), a gap of over a quarter
of a second, another scene or size of the screen. ⚠ A picture somebody asks for (a screenshot, a
photo, `probe_pixels`, a play test's) never has one, so two of the same moment are the same picture
however many were asked for before: only a film goes on from its last picture
(`WorldRenderer.film`). It is worked out in rooms of its own (`gpu/frame_past.zig`) and changes
nothing in the window's. Above 1 and in the browser the upscaler is always `spatial`.

**Another `scale`** keeps the past, since that has the screen's size, and for three frames nothing is
clipped from it. ⚠ The samples fall on other places than before, and what is as fine as the new pixels
flashed until it was known to swing.

It keeps three pictures of the screen's size and three of the drawn one, 8 bytes a pixel, and two of
the drawn one at 4: 66 MB at 1080p and 265 MB at 4K, drawn at half the side. One of the three is the
finished picture (`Upscaler.wholeView`), which `spatial` fills too, and which the window and the pictures
asked for in between share. A window that is drawn at its own size again gives them all back.

**What it costs.** A street of lit stalls with reflections, shadows, SSAO and bloom takes a Radeon
8060S 30 ms a frame at 3840x2160 with every pixel drawn, 21 at 0.67, 13 at 0.5, and 41 rebuilt at 1
(the best frame of eight runs in turns). The three passes are 2.5 ms of that at half the side and 4 at
1, and `spatial` 1, whatever the scene costs. Reflections take a third more where the picture is
rebuilt at 1, a seventh at half the side: finer textures scatter the rays, and those are averaged.
⚠ So a cheap scene takes longer with it: Sky Climb 0.7 ms with every pixel drawn and 2.5 at 0.5.
Afterimage, at 3.9 and 4.2, is about where it begins to pay. Vertices and shadow maps cost the same at
every scale: a hundred thousand objects in a street, most of their time the sun's shadow map, gain
nothing at 1080p. The processor's work grows by less than 1 %.

**How near the truth.** The same yard (wires, leaves, a printed chart, a paved ground, a running fox)
against 16 samples a pixel, 384×216, root mean square of 255
(`gpu/temporal_upscaler_render_tests.zig`, `gpu/render_scale_render_tests.zig`):

| Drawn at | standing | walking |
| --- | --- | --- |
| every pixel, no block | 11.5 | 11.7 |
| every pixel, `taa` | 9.4 | 11.9 |
| 0.5, `spatial` | 13.8 | 14.2 |
| 0.33, `temporal` | 7.8 | 10.7 |
| 0.5, `temporal` | 6.5 | 8.7 |
| 0.67, `temporal` | 6.1 | 8.0 |
| 1, `temporal` | 5.6 | 7.2 |
| 2, averaged | 5.0 | |

An edge that creeps by a twentieth of a pixel a frame flickers with an energy of 129 as it is, 20
through TAA, 18 rebuilt at 1 and 14 at 0.5 (`gpu/taa_render_tests.zig`). The running fox is 14.2 of
255 off drawn with every pixel, 27.2 through the TAA of a project without the block, 19.1 through
that of one with it, 17.9 rebuilt at 0.5 and 10.9 at 1. Of it and its shadow 10 % is still seen where
they were through the first, and 2 % rebuilt at 0.5.

### Holding a frame rate

With a `frame_rate`, a window draws its scene as large as the GPU has time for: 60 on a screen of 60
Hz keeps a heavy view smooth and an empty one sharp. The scale starts at `scale` and stays between
`min_scale` and `max_scale`, or goes as far as `scale` where that lies outside them. A player can
choose the rate themselves (a `Setting` named `frame_rate`: Off, 30, 60, 90, 120, 144); with a
`render_scale` of their own, that is the most. While the window waits for its screen (`vsync`), the
screen's own rate is the most that is held: 144 on a screen of 60 Hz is 60.

`gpu/scale_hold.zig` decides, from how long the GPU worked on each frame (its passes on its own
clock; the vertices and pixels are not counted for this). It aims at 85 % of a frame's time, since
the HUD, the desktop and a frame dearer than the last need the rest.

- **Down as soon as the GPU is a frame behind**, as far as the pixels' cost says. What a frame takes
  too long adds up, what the next one takes less makes up for it, and none counts for more than a
  third of a frame. So a view twice too dear is drawn smaller after three frames, one late frame
  changes nothing, and nor do frames that waver but are in time on the whole.
- **Up after a second** in which a larger picture would have been in time on the whole: as much larger
  as is sure to fit, and a fifth at the most.
- **A size that was too large** is left alone for a few seconds, twice as long each time it fails
  within ten seconds, up to a minute. So a view on the edge does not swing, and a GPU that something
  slows down every few seconds stays at what fits then.
- The GPU answers a few frames late, so a frame carries the number of the size it was drawn at, and
  only answers about the present size count.

Every five seconds the game's window logs what it holds, after its pacing line ("Smooth motion"):
`holding 60 frames a second: drawn at 0.66 of the screen's side, 13.2 ms of GPU work a frame of the
14.2 it may take`.

⚠ **Only a window does this.** A host whose frames a player watches sets
`WorldRenderer.frame_rate.on`: `zigame run` and a packaged game. A screenshot, a capture, a replay's
check, a test and `zigame bench` draw at `scale` on every machine. A device that cannot time its passes
and a browser stay at `scale` too. `gpu/scale_hold_tests.zig` holds it against a GPU made of two
numbers, `gpu/frame_rate_render_tests.zig` on a device.

### Choosing picture quality

In **Settings → Rendering → More**, choose **Picture quality → Auto** and a frame rate to hold.
For a game that opens on its most important character, let the window measure on the title screen.
Set **When Auto may adjust** to a variable that is on there and off during play. The same settings in
`project.json` look like this.

```json
{
  "rendering": {
    "resolution": {
      "scale": 1,
      "min_scale": 0.33,
      "frame_rate": 60,
      "quality": "auto",
      "quality_when": "menu"
    }
  }
}
```

| Level | What the window draws |
| --- | --- |
| Standard | The scene's lights and effects. An automatic coat uses medium detail, up to 24 layers. |
| Balanced | The same coat. The sun uses its fixed shadow filter in place of a widening soft edge. Light that bounces is `medium` at most. Water one sees into has less in it ("Water one sees into"). |
| Low | Up to 12 layers on automatic coats and one layer in their shadows. Skips contact shadows. Light that bounces is `low`. Water one sees into is plainer still. |
| Minimum | Low with the sun's map capped at 1024, the cheapest shadow filter and no SSAO, FXAA or bloom. The camera's TAA runs at scene size when enabled. For a smaller HDR scene the final colour pass enlarges it. The interface stays at screen size. |

The window starts at Standard. At each level `gpu/quality_hold.zig` takes the median of nine GPU
times. It skips frames with files still loading and late answers from other levels. Once the files
are in, frames count even while finer texture detail streams in. Above 82% of the GPU budget it tries
the next level so a closer view has room. At Low the scale controller takes over unless the cost is
more than twice the budget. If just five of the nine frames exceed the limit, Auto takes two more
times and uses the median of all eleven. Three initial frames over six times the budget take a very
slow device straight to Minimum. There it starts at the smallest allowed size and aims for at most
30 frames a second.

No level turns `bounced_light` off where a scene has it: the sky would then light a closed room. While
the light for another level is made beside the frames, they keep the one they have and aren't counted.
Auto goes by the time a frame takes, not by memory: at 3840 × 2160 the light takes about 720 MB on the
graphics card at `high`, 270 MB at `medium` and 230 MB at `low` ("Bounced light").

The light can take longer than the title: a game's first one, or the one for the level Auto tries
next. Until there is any, Auto may step down from a level that is too slow without it, and the scale
follows the frames, but no level is final. If the gate closes meanwhile, Auto goes on behind it once
the light is there, through scene loads too, until a level is chosen and a frame is in time. From then
on it holds both.

Give Auto time to measure a representative view before turning off `menu`. While it is off or
missing, every scene you load keeps the chosen level and scale, also when the scene's file has `menu`
on and its script turns it off a moment later. Resizing the window keeps the same
percentage of the new size. If the game starts with the gate closed, it uses Standard and the
project's starting scale.

When the gate opens in a new scene, including a freshly loaded title, Auto starts again at Standard
and the project's starting scale. A different window size, target rate or scale limits also start a
new measurement. Reopening the gate in the same unchanged view resumes the earlier trial. Once a
level fits, only the scale can change until the next measurement.

The measurements stay with the window. Captures, tests, browsers and devices without timers keep
the project's scale and usual coat selection for Auto. The window logs its selected level and both
sizes every five seconds. A fixed level works in `zigame bench` and captures.

With Auto and a frame rate the rightmost stop of a `setting.render_scale` slider restores Auto.
The other stops fix both size and level. Right from the largest fixed size selects Auto. Left from
Auto returns to the largest fixed size. The frame rate row keeps showing the target Auto will use.
At 100% or more the level is Standard, at 80% Balanced, at 50% Low, and below 50% Minimum.
The game saves the player's percentage. A coat with its own explicit quality keeps it at every level.

## Screen-space reflections

A glossy surface mirrors what is on screen: the box over a polished floor, the trees over a
lake, the room in a metal crate. One switch on the camera's `PostProcess` (or the project
fallback), off by default:

| Field | Default | What |
| --- | --- | --- |
| `ssr` | 0 (off) | how much of the reflection is the screen's: 1 is all of it |
| `ssr_distance` | 30 | metres a reflected ray is followed; it fades over the last quarter |
| `ssr_thickness` | 0.25 | metres deep what is on screen is taken to be: a ray that passes further behind it goes on. Smaller for a scene of small things; larger where reflections of solid things have holes |
| `ssr_max_roughness` | 0.5 | the roughness at which a surface stops mirroring the screen: whole up to half of it, none from it on |

**What a ray does not find, the probe or the sky still answers.** The reflection is *swapped*,
not added: where a ray meets something on screen, the probe's or the sky's share of that pixel
is taken out and what the ray met is put in, by the same Fresnel weight; where it meets
nothing, the pixel is what it was. The ray counts for less near the edges of the picture (the
outer 8 %), at the end of its distance, deep behind what it passed, where it meets a face that
is turned away from it (the camera sees that face, the mirror does not), and when it comes
back towards the camera.

**Where it stands in the frame.** This is a forward renderer with no G-buffer, so the glossy
meshes are drawn a second time against the depth the main pass left:

```
opaque + sky ─▶ outlines ─▶ [reflections: solid] ─▶ decals ─▶ translucent meshes ─▶ [reflections: water, glass] ─▶ sprites ─▶ particles ─▶ the effects above
```

One run is, in order (`gpu/post_reflections.zig`, `shaders/reflections.wgsl`):

1. **The glossy surfaces** (`gpu/post_reflection_surface.zig`,
   `shaders/reflection_surface.wgsl`, `shaders/custom_mirror.wgsl` and `shaders/reflection_output.wgsl`): normal, roughness and depth; the sky's or the probe's
   reflection as the main pass added it; and the Fresnel weight. It shares the main pass's
   bindings, so normal maps, roughness maps, skinning, terrain and water's waves all count.
2. **A pyramid of nearest depths** from the depth buffer, six levels, once a frame.
3. **One mirror ray per glossy pixel** through that pyramid: big steps over open space, single
   pixels near something.
4. **Its result at five sizes**, so that a wide blur stays 16 reads.
5. **The resolve:** the blur grows with the roughness and with how far the ray went (a rough
   floor is sharp where a box touches it and soft above), over pixels of the same surface
   only, and the swap.

The solid run comes before anything translucent, so a pane, a particle or a sprite lies over
a finished reflection. Decals are in what the rays see, and are drawn over the result: paint
on a floor is not itself a mirror. Water and glass get their own run over the picture behind
them, so a lake mirrors its shore and still shows its bed.

**MSAA, TAA and the rest.** The main pass has no MSAA (only the editor's gizmos do), so there
is nothing to resolve. Under TAA the rays follow the jittered camera like everything else and
the history smooths them; there is no noise to hide, so a screenshot and a still frame look
the same without it. Depth of field, motion blur and bloom see the reflections as part of the
surface that carries them.

**In a project with `rendering.resolution`** ("Render scale", above) two more things hold, so that
a neon tube is still in the wet street at half the side, with about 70 % of the light it has there
when every pixel is drawn:

- *A thing a single drawn pixel wide is mirrored* (`stands_alone`). Which way a face is turned is
  told from the pixels beside it, and a lamp down the street has only the sky beside it. It counts
  for half, as of a lamp close by half the pixels are turned to the ray.
- *The rays of up to eight frames are averaged* where the picture is rebuilt over time
  (`fs_trace_over_time`, the solid run only). One frame's ray finds a small lamp from one pixel of
  the floor in ten, ten times as bright as the floor should be there, and rebuilding takes that for
  a mistake and cuts it off. The mean is looked for where the mirrored thing was on the last frame,
  begins again where the surface or what it mirrors moved by itself, and is of fewer frames the
  more polished the surface is. ⚠ So a light that goes out fades from a rough floor within half a
  second, not at once. The last frame's rays are kept for it: 24 bytes a drawn pixel, 50 MB at 4K
  drawn at half the side.

**It costs nothing off.** With `ssr` at 0, or with no mesh in view smooth enough, no pipeline
is compiled, no texture is made and the frame is what it was (tested). A
texture's roughness is only known per pixel, so a mesh with a roughness map counts as glossy
until its pixels say otherwise.

**Cost at 1080p**, measured as the table above was (`zigame bench … --render 1920x1080`,
ReleaseFast, the `sandbox3d` scene, the slope between 100 and 500 frames), but on an
integrated GPU — an AMD Radeon 8060S — so its numbers are several times the RTX 4080 SUPER's
and only compare with each other. The scene's ground is given a roughness of 0.15 and fills
over half of the picture. Best of nine runs, on a machine other builds were using (the same
configuration varied by up to 2 ms between runs):

| Configuration | ms/frame | Δ vs no `PostProcess` |
| --- | --- | --- |
| no `PostProcess` | 1.22 | — |
| `PostProcess{}` (composite only) | 1.44 | +0.2 |
| **`ssr = 1`**, the ground at roughness 0.15 | 5.89 | **+4.7** |
| `ssr = 1`, the ground at 0.4 (a wide blur) | 5.85 | +4.6 |
| `ssr = 1`, only one crate glossy | 3.43 | +2.2 |
| `ssr = 1` with `ssr_distance = 0.5` | 5.59 | +4.4 |
| `ssr = 1`, nothing glossy in view | 1.51 | +0.3, the composite's |
| `ssao = 1` | 4.57 | +3.4 |
| `depth_of_field = 1` | 4.47 | +3.3 |
| `motion_blur = 0.5` | 4.34 | +3.1 |
| `taa` | 3.07 | +1.9 |
| the last four and `fxaa` | 9.35 | +8.1 |
| … and `ssr = 1` | 11.56 | +10.3 (the reflections add 2.2 to the rest) |
| a lake over the lower half of the picture, `ssr` 0 → 1 | 3.57 → 7.27 | +3.7 for the reflections |

So it costs somewhat more than SSAO did at full size (these rows are older than "What halving
them saved"). Near half of it is there as soon as anything is glossy
(the surfaces' targets, the pyramid and the passes over the whole picture); the rest goes
with how much of the picture is. The length of the rays matters little.

**Measured** (`gpu/post_reflections_render_tests.zig`, 320 × 240, a red box over a glossy metal
floor under a sky):

| What | Without | With |
| --- | --- | --- |
| the box's image in the floor (R, G, B) | 94, 133, 185 | **217, 60, 60** (the box itself is 227, 73, 73) |
| the open floor beside it | 112, 145, 189 | the same |
| a mirror whose ray leaves the screen: under the sky | 97, 135, 186 | the same |
| … and inside a reflection probe that saw a red wall | 234, 60, 60 | the same |
| the floor whose ray meets the wall behind a nearer box | 109, 143, 188 | **218, 61, 61** (beside it 219, 61, 61) |
| a card's back in a mirror behind it (its face is red) | 150, 165, 182 | the same |
| the box in a lake | 104, 132, 171 | **193, 75, 98** |
| a poster on a wall, a decal, in the floor; paint on that floor | 107, 141, 187; 32, 231, 32 | **223, 27, 27**; the same |
| no `Environment`; an orthographic camera | 120, 120, 120; 68, 117, 183 | **216, 59, 59**; **217, 59, 59** |

The image's edge is **0**, **7** and **14** columns wide at roughness 0.05, 0.15 and 0.24. A
post close to the camera changes the floor's reflections beside it by **1.4** of 255 on
average (12.5 with a plain walk through the pyramid, which ran out of steps in the post's
depth cells). A headless Chromium draws the same three scenes (a room of shapes, a lake with
waves, a metal crate in a room with a probe) as the native build does, **0** of 255 apart on
the same GPU (AMD, RDNA 3).

**What is left.** It mirrors only what the camera sees: the underside of a table, the back of
a ball and whatever is off screen fall to the probe or the sky, so a room wants a
`ReflectionProbe` as well. One mirror ray and one bounce: a mirror in a mirror shows the
sky's or the probe's reflection. Glass and water show in no other surface's reflection (the
solid run is before them), and neither do sprites and particles; where glossy panes overlap,
the nearest one reflects. A custom material can mirror the screen by defining
`fn mirror(in: Surface) -> Mirror` (see “Custom materials”). Without that function it
can still appear in other reflections, as can a GPU-driven crowd. Nothing knows how deep a thing really is, so
a thin one can look drawn out in a mirror beside it (lower `ssr_thickness`). No specular
occlusion was added: `ssao` already darkens every light, the sky's reflection with it, and a
version of its own would need the lights kept apart. Tracing at half resolution is the
obvious saving, and is not done.

## Toon shading

`Material.model = toon` (`components/material.zig`) shades a
surface with the same lights, the same shadow maps and the same ambient term as the PBR model,
stepped instead of integrated. The renderer folds the toon fields into one entry of the frame's
**style buffer** (`gpu/gpu_types.StyleParams`, 128 bytes; group 0, binding 14, a read-only storage
array, `scene_uniforms.wgsl`) and puts its index in the instance's `flags.w`; `pbr.wgsl`'s `shade`
goes by that index in its one light loop (`shade_lights`). **Index 0
is PBR**: every scene that never asked keeps the sums it had
(`environment_render_tests.zig`'s five recorded scenes did not move; `toon_render_tests.zig` renders
a PBR material carrying every toon field set and compares the picture to one without them). A frame
deduplicates its styles by their bytes (`WorldRenderer.internStyle`), so a hundred crates in one
toon material are one entry, and reserves the buffer's room from a cheap upper bound BEFORE any
probe group or draw is handed a group 0 (`ForwardPipeline.ensureStyleCapacity`; a grown buffer
rebuilds the scene bind group, which everything collected earlier would name stale).

| Field | Default | What |
| --- | --- | --- |
| `toon_bands` | 1 | lit bands the light steps into (1–4): one is the two-tone shadow/lit, each more adds a step |
| `toon_thresholds` | `[0.5, 0.72, 0.88, 0.96]` | where band `i + 1` begins on the **half-Lambert** scale (`N·L × 0.5 + 0.5`: 0 facing away, 0.5 the terminator, 1 facing the light) |
| `toon_softness` | `0.04` each | half the width of each band's edge on that scale; 0 is a hard step. The first also widens a cast shadow's edge (below) |
| `shadow_tint` | `[0.55, 0.5, 0.7]` | multiplied into the base colour on the shadow side; the shadow keeps `TOON_SHADOW_LEAK` (half) of the light's radiance so a tint reads (`pbr.wgsl`); with bounced light only where light gets round to (below), without it in a dark room as well. The default is a lilac, and it colours the light that gets round into the shade as well: under a warm lamp the wall beside an open door is a little pink. A grey one, `[0.57, 0.57, 0.57]`, takes the colour out |
| `rim_width` / `rim_color` | 0 / white | a band along the silhouette where `1 - N·V` passes `1 - rim_width`, brighter on the lit side |
| `specular_size` / `specular_sharpness` | 0 / 0.8 | a painted dot where `N·H` is within `size / 2` of 1, its edge as hard as `sharpness`; only on the lit side, and only on a glossy surface: whole up to `roughness` 0.25, none from 0.5 (the default) |
| `ramp_texture` | none | a PNG or JPEG (sRGB) sampled across `u` by the light value; its colour replaces the bands AND the tint (a hand-painted gradient); group 1, binding 5 |

Per light, the bands step the light's angle and a cast shadow lays its own edge over them: the
band level is `Σ smoothstep(t_i − s_i, t_i + s_i, half_lambert) / bands × shadow` (with a ramp,
`mix(ramp(0), ramp(half_lambert), shadow)`), so a shadow map pulls the surface into the shadow tone
(`toon_render_tests`: the floor under a casting crate reads the shadow tone, 40+ luma below the same
floor with the caster not casting — a step, not a gradient); the diffuse is `albedo × mix(tint × leak,
1, level) × radiance / π` — Lambert's scale, the one `calculate_light_pbr` uses, so a toon surface at
full light is exactly as bright as its PBR twin and the templates' 2.5 sun lights both (without the
`/π` the first draft washed every toon scene out to pastel). Measured on the rig (a 2 m ball, a sun
from the side, 320²): two points on the lit half at different `N·L` differ by ≤ 3 luma in toon and
by more than 8 in PBR; across the ball's centre row a one-band material shows 2–4 tones, three
bands 4–7, PBR many more; the rim lifts the silhouette's red channel by 20+ and the specular dot
the highlight by 15+ luma (on a 0.25 grey — a white ball under that sun saturates and nothing can
add to it).

**With bounced light** the shadow side keeps that half only of a light that gets round to where it is. A lamp or the sun behind a
wall, a closed door or a building tints nothing there: a toon ball in a closed room was at 109 of 255 beside a plain one at 15, and is
as dark as that one now (`light_toon_tests.zig`). What a light does reach keeps its tinted shadow side in one even tone, also at night
under a lamp on ground that throws hardly any light back. Two things tell it, for the sun either of them and for a lamp the second, and
`probe_arrives` asks the probes for both, ten centimetres before the surface and 30 towards the eye. Nothing is in the way there, and
where a wall meets the ceiling a probe behind them would seem to see the surface itself:

- **The light from everywhere around**, by what the sun brings there (`TOON_AROUND`): nothing up to 8.2 hundredths, all of
  it from 11.2 on, and little of it at first. It tells by day. In a building's shadow, in a doorway and in an alley 2.5 metres wide it
  is 11 hundredths and more, indoors on the wall beside a door 1.6 metres wide in full sun 9 at most. Close by no probe counts for more
  than `toon_most` (`bounced_light.zig`), or beside a sunlit patch indoors, where one is far brighter than the next, the tone would come back within a hand's
  breadth, as a pale strip with an edge.
- **The share of its light that gets round to what lies around**, for each lamp its own (`TOON_ARRIVES`: up to a metre from
  the lamp 36 to 50 hundredths, from three metres on 36 to 70),
  whatever colour that has. It tells at night: close to a lamp and over dark ground the first is 1 or 2 hundredths, and beside lit
  ground it tinted one side of a figure behind a house, and a wall indoors beside a wide open door. Every probe keeps for each lamp
  how much of its light gets to where the probe's rays end, over how much would if nothing threw a shadow (`PROBE_GUIDE_LAMPS`).
  What a ray meets within four metres counts for less, and all of it hardly by its brightness: a figure's own shadow lies close by
  it, on the brightest ground under the lamp, and made a dark spot on the figure. So the share is 52 hundredths and more on a figure
  90 centimetres from a lamp. With the lamps outside the open door it is 26 at most on the wall beside it, at every quality, and
  right above it up to 35, however many they are. Through a door nearly as wide as the room 35 to 65 of them get to the walls, and with
  50 as the upper end there too those had dark clouds. The sky is not in it, or a clear night would count as the light of the lamp behind
  the house. Of the sun it takes twice that share: by day the first tells enough, and this one only has a say under a black sky.

Only probes that surely see the place have a say, since others may stand outdoors behind the wall. Far from the eye, where they stand two
metres apart and more, hardly any does (`PROBE_ARRIVES_SURELY`). There the bounced light that the surface itself gets stands for the first of
the two: with the probes alone a corner of a room glowed, and a figure in a doorway had bands.

**With several lamps** each has its own share. A ray of a probe asks one of the lights that would reach the place where it ends, the brighter ones
more often, and tells whether that one gets through. So a weak lamp in a room keeps its tone beside a strong one outside, and that one tints
nothing in there, wherever the two stand. A probe knows a lamp by its number: eleven for the lamps, and one for all suns together
(`gpu/lamp_numbers.zig`). A lamp keeps its number for as long as it is there, so nothing changes on a wall when another one goes. Of more than
eleven lamps some have the same number, and each of those has the share that they have together. Where hardly any of the light around a probe is
a lamp's, few rays have asked it, and for a small part it has the share of all lights together (`PROBE_LAMP_AS_ALL`). Where no lamp is known yet
the share is nothing, so that no figure behind a house lights up for a moment when one goes on. The tint of a figure that it does reach comes in
with the bounced light, in a quarter of a second.

In a doorway the tone goes softly from one to the other, and so it does on what stands in the light close to the edge of a building's shadow:
a ball 30 centimetres from it has a soft gradient, one a metre away has its even tone. Between the slats of a blind no probe surely sees the
place, the share is a guess there, and its way from none to all is longer at both ends (`TOON_UNSURE`), or the tone broke off along a ragged
line. Without bounced light nothing of this is asked, and the picture is what it was. The
rim (`rim_width`) doesn't follow it: a game sets that to keep a figure readable in the dark.

**It has a small picture of its own** (`light_toon`, `cs_probe_toon`), since to ask eight probes for every lamp costs a pixel more than all else
that it does. One texel is of 4 x 4 pixels at 1920 x 1080, 6 x 6 at `low`: twice the step of the picture of the light ("The picture of the
light"). In a very large picture little room is left for it below that one, and it is of more: at `high` 6 x 6 at 3840 x 2160 and 12 x 12 at
3840 x 2400. The light itself is no coarser for it. At `medium` and `high` one 7680 pixels high has no room left, and has the tone everywhere.

A texel holds the share of every lamp, what comes from around, and how far away its surface is: once for the pixel in its middle, and once for the
nearest surface among its pixels that is off that one's plane, a slat, a wire or a leaf. Every other texel tells the far end of either instead: of a
slat seen nearly from the side a single pixel is half a metre, and its two ends have different tones. A pixel takes it from between the four texels
around it that show its surface, so that a railing or a card of hair has nothing from the wall behind it (`toon_beside`; `TOON_BESIDE`, eight
centimetres off its plane). At the edge of a slat seen nearly from the side four pixels are half a metre, and the last ones had a tone from there in some frames and not
in others: beside an edge only what is within a few centimetres counts (`TOON_ALONG`). Where none of the four does, the one of all eight surfaces has
a say that is closest to the pixel's own.

⚠ A pixel keeps no more than where in that picture it reads, and reads each lamp's share in the loop over the lamps, right after its shadow. With all of
the shares in hand before the loop, or with a way to ask the probes for a pixel that no texel shows, the shader held more while it looked up the
shadows, fewer pixels ran side by side, and everything it does took longer: with nine lamps that was most of what all of this cost.

What blends isn't in the picture's depth and asks the probes itself (`toon_see`). In a world without anything toon there is neither the pass nor
room for it. The renderer looks through a world once when it first draws it; something toon that comes later is found by its first picture, which has
the tone everywhere, and a still picture and a reflection probe's look again. From then on the room stays, or a figure would glow for a picture at every
cut back to it, and the pass runs in the pictures that show something toon. `light_toon_tests.zig` holds it to a picture with a texel for each pixel (`toon_texel`).

**The shadow's edge** (`toon_shadow`) is the filtered shadow's coverage sharpened around its half
way: `smoothstep(0.5 − w, 0.5 + w, coverage)` over a 5×5 tent (`SHADOW_TENT_TOON`; a PBR surface keeps
its 3×3, byte for byte). Until 2026-10-18 the shadow multiplied into the value the bands threshold
(`x = half_lambert × shadow`), so a band's hard edge cut the coverage near its TAIL — 0.83 on a flat
floor, nearly 1.0 on a cliff whose half-Lambert sits at 0.52 — where the tent's lines of equal
coverage run along the map's texels: a cliff under a low sun drew stair-steps, a canopy saw-teeth.
Through the middle the 5×5 tent's coverage climbs about a third per texel, so `w = 0.05` spans 0.3
of a texel: a drawn line, its course the filter's own, round where the texels make corners. `w`
grows to twice the first band's softness for a soft style (the coverage runs 0–1 where the lit
half's light runs 0.5–1), and never draws the edge under 1.5 px (`TOON_SHADOW_EDGE_PIXELS`: the
light's texel size — `light_shadow_texel`, the cascade's or the spot's — against the fragment's
screen derivatives laid across the light), so a far shadow is antialiased instead of a pixel step.
Measured (a slab's shadow under a 15° sun, 640², a shadow texel 15 px long across the floor): the
edge's sharpest turn from one row to the next was 1.97 px/row before — each stair's corner — and
is 0.70 after, the edge 5.5 px wide where the plain filtered shadow is 21. At that magnification
what remains is the map's resolution, as a wave the edge follows without corners; more texels
there is the cascades' job ("Cascades").

**The highlight follows roughness.** The dot is painted at `gloss = 1 − smoothstep(0.25, 0.5,
roughness)` of its strength: a GGX lobe's peak over a mid-grey diffuse is `0.02 / r⁴` — five times
it at 0.25 (a glint), about equal at 0.375, a third and spread wide at 0.5 (a sheen, never a dot) —
so a toon surface paints a dot only where its PBR twin shows one. Grass, rock and fur (the art
pipeline's 0.85) and anything left at the engine's default 0.5 carry none; eyes (0.35), a gem (0.15),
lacquer and glass keep it (`toon_render_tests`: a size-0.3 dot lights 0 pixels on a 0.85 ball and on
a 0.5 one, 6,664 on a 0.15 one; before, the 0.85 ball lit 6,664 too).

**Cost:** one storage read per styled fragment, the same light loop, one extra `textureSampleLevel`
with a ramp; per shadowed sun or spot, 25 comparisons instead of 9 (the 5×5 tent) and the texel size
for the edge (a cascade pick); a scene without a toon material pays nothing. **Left:** the toon
ambient is the PBR ambient (flat or IBL), so a scene with an `Environment` lights a toon surface's
base the way it lights a PBR one; several lights each add their shadow-side leak; no per-light
tint; a point light's cube shadow is one comparison, unfiltered, so its toon edge is the map's own.

## Fur

Add a `Fur` to a `MeshRenderer` to grow a coat over the skin. A sphere with
`"Fur": {}` starts with 32 layers of warm, dry hair, up to 0.075 metres long.
Use `length` for metres, `density` for hair cells across a UV tile and `layers`
(8 to 96) for the maximum number of samples from skin to tip. Disabling the coat
or setting length or density to zero skips it.

Where light bounces (`bounced_light`), a hair has the light that arrives at the skin it grows from
(`fur_around` in `fur_light.wgsl`), so an animal in a dark room has none of the sky's. What bounces off the
animal does so off its skin: rays meet the body and no hair. Without it the coat has the sky's light
everywhere, as before. The water on a soaked lock mirrors the same light.

`wind` is a breeze along the three world axes, in hair lengths. Each value can
be **−32 to 32**. The dry curve limits the turn to eight, so this leaves room
for gusts and keeps the squared wind length finite. Scene files, tool edits
and Lua writes (including `set_many`) reject values outside that range.
When restoring live state, each axis is held to the nearest limit.

Each picture draws the hair by chance, and smoothing over time (`taa`, or the `temporal`
upscaler) makes strands of it. While an animal turns, `coat_past` of `temporal.wgsl` and
`post_effects.wgsl` compares sixteen places of the coat around a pixel, before and now: there the
chance evens out, so what is left is a wrong colour. The past is moved by it, or forgotten where
it shows something else. A coat keeps its own colours in a fast turn.

Eight frames of hairs drawn by chance leave a grain, most of all at the edge. So the
`temporal` upscaler takes up to 32 of a coat that rests: one that moves less than 0.4 pixels a
frame, as an animal that breathes does, and less and less of them up to 2 pixels. There the patch also
has to be off by far more than chance before it moves the past, and a read between two pixels costs
next to no samples. A dye, a cut or a turn still shows at once. Plain `taa` takes the same share of
every frame, so its coats keep more grain: give a game with fur a `rendering.resolution` block.
In a turn a pixel of the coat has few frames to average, so there the smoothing also takes this
frame's nine samples around it, and gives the locks back the contrast the past had. Where the nine
depths see past the coat, the pixel is on its rim: the picture on the screen is smoothed there while
the coat moves, and the next frame gets the pixel as it was. ⚠ Smoothing the whole coat that wide
costs a fifth of its detail, and a longer past leaves trails.

A game's options screen can set `quality` on each coat. For example,
`fox:set("Fur", { quality = "medium" })` changes the next picture without
changing the authored layer count, the maps or the simulation.

| Quality | Close view of long hair | Sun and lamp shadows |
| --- | --- | --- |
| `auto` | Follows the selected picture level above. With the default `project`, medium on a discrete GPU and low elsewhere. | As selected |
| `low` | Up to 12 | One layer |
| `medium` | Up to 24 | Two layers |
| `high` (default) | Up to 32 | Two layers |
| `full` | All authored layers at any distance | Six layers with individual strands |

Auto uses the adapter type at draw time. It stays steady under changing load.
The first four settings take fewer samples on short hair and when the longest
hair spans less than 128 pixels, down to six. The estimate uses the near side
of the coat bounds and respects orthographic cameras. The last sample moves
through the skin as the view changes. Colour and motion use the same heights.
Each sample covers more of the gap left by skipped layers to keep the
coat from darkening. At most five samples combine into one.
⚠ Where a sample stands for several layers, a cell of hair is as wide as the pixel sees it, not
rounded to a power of two by chance: a cell that changes its size from frame to frame is another
hair each time, and the coat boils in a turn. `full` and hair below 12 mm keep the old rule.
At low counts the fine tips can look thinner, especially in a single still.
Use `full` to compare a close cut at the authored count.

With a `rendering.resolution` block, temporal smoothing and TAA follow the
front hair in a 3×3 neighbourhood even when a sample sees the wall through
the coat. The temporal upscaler can also borrow the previous frame's motion
for one missed neighbourhood near a slow edge. A passing tool still uses
its own motion and the usual limits on old colour.

A dry coat is one coat: its hairs draw together on their way to the tips, with fine wisps and pale
underfur between the points. From a `clump` of 0.8 up to 1 the locks part down to the skin and end in
points, as in a shaggy or a wet animal. Fur of a few millimetres has no locks: its hairs lie in fine strokes along the comb,
some longer, paler or turned aside. Below 2 mm it is a smooth down. To see where a cut
or bare spot starts, [check the creature](ASSETS.md#check-a-creature).

Give `part` a model node name, as in `"Fur": {"part":"Body"}`, to cover just
that node. The other nodes keep their skin and animation. This uses the same
names as the fragment of `assets/fox.glb#Body`. Leave `part` empty to coat
the whole mesh. A missing node leaves the model bare and produces a warning.

Each picture is optional. Use non-interlaced RGBA8 PNG files under `assets/`,
all the same dimensions, up to 4096 pixels on each side. Preserve RGB under
transparent pixels when exporting. The shape and state maps carry numbers and
must bypass colour correction. An RGB8 dye picture gets opaque alpha.
For `region_map` use an 8-bit greyscale PNG or equal RGB channels. The
engine ignores alpha. Export the labels without colour correction or smoothing.
The linear tints multiply the dye and may exceed 1.

| Map | Channels | When omitted |
| --- | --- | --- |
| `shape_map` | RGB = 0.5 + 0.5 * lean in model rest space. A = fraction of `length`. | upright, full length |
| `color_map` | sRGB dye, multiplied by the linear root and tip tints. Leave alpha at 1. | white |
| `state_map` | R = wetness, G = dirt, B = brushed smooth: 0 hangs in locks, 1 has none. A reserved. | clean, dry, in locks |
| `region_map` | Read-only labels of the parts of a coat, one byte per root. Zero is unassigned. | all roots have label 0 |

Wet hair lies on the skin, hangs down, sticks together in dark, shiny locks and heeds no breeze:
a soaked animal is a thin one until it is dried. All its fluff is gone at a wetness of 0.6. Mud does half of that and hides the coat's own colour
under its brown. The tools of `zigame.fur` meet the hair where it lies. A flat blade (a cut with
`center` or `normal`) passes over a wet coat, so dry it first. A plain cut leaves its guard on wet hair too. ⚠ `fur_heavy` in `fur.wgsl` and `Maps.heavy` are the same rule twice.

A neutral grey (127 or 128 per channel) grows along the normal. Paint the lean
towards a direction on the surface. Its magnitude goes from zero (upright) to
one (flat). Use the **same rest-space vector on both sides of a seam**.
The coat uses the first UV layout. Give every part its own space, with even
texel density, padding around islands and no overlaps. Give matching vertices
the same positions and joint weights. Match the maps across the split and hide
seams on the underside where possible. Tangents are unnecessary. Individual
procedural hairs restart at UV cuts. Use zero length on eyes, claws and other
bare parts. A cut smaller than a triangle can disappear if no vertex or nearby
edge sample touches the remaining hair. Use more vertices where fine shaping matters.

The renderer keeps separate, copy-destination textures per entity, independent
of the streamed material cache. Unspecified maps use one-pixel defaults.
Each primitive takes one instanced draw after opaque surfaces. The outer layers
draw first with depth writes. A vertex samples the length at its root and along
incident edges, bends with the comb, gravity and wind, and uses the skin's joints.
The fragment tests its own length at the original UV. The light follows the
same bends, trims and bare spots. The cheaper shadows use continuous surfaces
at 55% and (with two layers) 28% of the length. The coat obeys the mesh's shadow switches.
A coat has the shadow of what lies on it, and none of its own strands: how dark it is deep in the coat
`strand_deep` says.

The body stands before every light itself (`turned` in `fur_light.wgsl`). Seen from the side the light fades from 37
degrees above the skin's horizon to as far below it as the hair is high: 20 degrees for a centimetre. So it runs out no
more abruptly than on bare skin, and the underside of a jaw is dark. Where the camera looks against the light, it comes
through the hair, and so the rim of a thin tail shines; within 18 to 37 degrees of the light itself the fade goes away
and the maps alone decide. ⚠ The lower rim of a tail under a sun behind it lies in the tail's own shadow, so it is darker
than the upper one.

**Under the sun** a hair asks two maps of its own, beside the one that everything else asks. `sun_things` has
all but the coats, and the hair asks it from where it is, so a hand that lies on the coat throws its shadow.
Skin that is turned away from the sun would be asked from up to 10 cm further out, past the jaw over a neck, so such hair
asks as if its skin stood along the light. On a coarse map it asks nearer to its skin, as bare skin does.
`sun_undercoats` is half as wide and has the coats' undercoats alone. An undercoat is one closed surface over
the skin (`src/fur/undercoat.zig`): 55% of the shortest hair of the triangles around, and beside shorter hair it
rises by no more than half a metre a metre. So it is smooth however uneven the hair is, and the hair asks from
just over it: what stands higher toward the sun is another part of the coat or of the body, such as the long
hair of a jaw over a neck that is cut short. Under a sun lower than 20 degrees over the skin the hair asks from
further out (`FUR_GRAZED`). Where one cascade ends the next one shows through before, in some of the pixels. Under a sun with
a size the edge is as wide as what throws it is far off, by sixteen reads on a spiral that every pixel turns another
way. A stroke of a tool works out the
undercoat only where the hair changed. ⚠ A crest of long hair that is narrower than it is high has no undercoat of its
length, and throws less shadow on short hair beside it than it would.

The maps are there as long as the scene has a coat, seen or not, and are let go four seconds after its last one is gone
(`ensureCoatMaps`): to make them takes 10 to 40 ms where the processor and the card share their memory. A picture draws
only the cascades that a coat in view reaches (`coat_reach`). Their depth has 16 bits (`MapDepth.short`), so a cascade takes
2.5 MB at `low`, 10 at `medium` and 40 at `high`. So a scene with a coat holds 10, 40 or 160 MB for them under a sun with four
cascades, whether the coat is in view or not, and one without a coat holds nothing. One step of that depth is 2 mm
and a sixteenth of a texel at most, and the hair asks from two steps off at least (`FUR_DEPTH`). A pipeline draws into maps of one
kind, so what throws shadows has a second one for these maps, made while a scene with a coat loads (`warmCoatShadows`). ⚠ With 32 bits and
`sun_things` half as wide, light shone in between a thin post and its shadow on the fur. `zigame perf` names the passes `sun_things` and `sun_undercoats`.

**A coat is made ready before it is seen** (`dressWaiting` in `gpu/world_instances.zig`), or the picture in which it comes in view would
stutter: the table of its mesh's places takes 5 ms for 30,000 corners, once a mesh, and its undercoat 1 to 2 ms. Coats out
of view take turns, the nearest first: in a scene's first picture for 60 ms, so that Play starts as fast as before, and then
one a picture. Only when a coat's buffers are made hangs on the clock, never what a picture shows. ⚠ A coat with painted maps
or brush strokes gets only its mesh's table ahead: its files are read when it comes in view, for reading them would hold up
a picture for a coat that nobody sees. ⚠ A turn does all parts of a model at once, so one with far more corners than that
holds up a picture, once. ⚠ One that stands in view in the picture in which it comes is made ready there and then, and that
picture takes so much longer.

⚠ One map over 40 m, a sun's defaults, is coarse for the shadow that the hair of a jaw throws on the neck under it: a hair
asks several centimetres further out there. For a furry figure that is seen from close by, set three maps
(`shadow_cascades`) or a shorter `shadow_distance`. With three maps over 40 m the lower part of that shadow is still
missing, about a quarter of it; a shorter `shadow_distance` brings most of it back.

**Under a lamp** there is one map, with the coat's shells in it. A hair asks it from where the light on its way
to it meets the outermost shell (`fur_outside` in `fur_light.wgsl`). A hand on the coat is between that place
and the light. `skin.w` says how high that shell stands: combed hair comes down again, and rises a third of its
length. The shells go straight from corner to corner of the mesh, so over short hair beside long they stand
higher than the length map says: `height.y` is the length they are drawn for, and `fur_climb` how that climbs
toward the light. The longest hair near the place counts, and a spot still leaves a few narrow dark places.
The levels under the length map on the card hold the longest of their texels, each stroke renews those above
it, and a coat without a map has none (`src/fur/longest.zig`).

⚠ Asked from its own depth in a map with the shells, all that is under the 55% lay in full shade, and a pale
coat had dark blotches. ⚠ Asked from straight above, by the hair's length, a hand on combed or wet hair threw no
shadow. ⚠ From the shells in one map nobody can tell longer hair from a low thing beside it, nor the hair of
another part of the body from the hair around: every rule by height or by angle either lost the shadow of a jaw
on the neck under it or left dark slits in an uneven coat.

Each pixel and layer has its own coverage threshold. Temporal anti-aliasing
moves the thresholds and shifts all layers by a fraction of a step each frame.
Single shots and views without temporal smoothing hold both fixed. For
animated coats use the temporal upscaler in the project's `rendering.resolution`
settings at scale 1 to track motion from the skin and the wind.
`zigame check` names missing, malformed and mismatched maps.

### Cutting, brushing and dyeing at run time

[The Lua tools](SCRIPTING.md#changing-fur-while-a-game-runs) work on the animation
pose at the simulation tick. A ray tests the outer envelope and samples
towards the skin at sharp length changes. The calculation uses the same
joint weights, incident edge taps, gravity, wind, lean and curl at half
and full height as the vertex shader. Individual gaps between locks and
per-pixel dither do not move the cursor. Presentation interpolation, morph
targets and camera-dependent detail meshes can differ from this surface.
Use the full mesh for close work. Fine cuts are limited by the mesh and map.

A stroke projects the skin along the incoming direction for depth and facing
checks, then visits nearby triangles in UV space. Give islands a border of
at least two texels. Paint the same region label on both sides of a seam,
including the padding. The ray takes the nearest label at the root UV.
Only those tools load this map. It stays out of the GPU textures
and saved tiles. Wetness, dirt and smoothness are independent of dye.
The renderer uploads changed 16 by 16 tiles. A missing one-pixel map grows
to its working size at first use. Each renderer remembers its own revision.
Restoring an older coat replaces its GPU copy on the next draw.

Edit `src/shaders/fur_strand.wgsl` to tune the locks, coverage, colour and shine:
"Shaders from disk" shows an edit without a new build.

## Outlines

`Outline` (`components/outline.zig`) draws a mesh again as an **inverted hull**
(`shaders/outline.wgsl`, `ForwardPipeline.renderOutlines`): its vertices pushed out along the
**hull normals** by `width` pixels of a 1080-pixel-tall picture (scaled with the height, so a 4K
capture keeps the look), front faces culled, depth tested and written, one flat `color` —
gamma-encoded like an unlit surface on the LDR path, linear on the HDR one. The hull normals are
the mesh's normals smoothed over every vertex that shares a position (`gpu/outline_normals.zig`,
pure; built once at upload into `MeshBuffer.outline_normal_buffer`, slot 3 of the outline
pipelines), never the shading normals: a flat-shaded mesh — every engine primitive but the sphere,
every hard-edged prop — carries one normal per face corner, and a hull pushed along those splits at
every edge, its side faces stay edge-on, and the line comes only from a back face reaching past the
silhouette, which a face pushed straight back never does (the humanoid's torso measured a 4 px
sliver for 12 asked). Smoothed, a box's corners move out along their diagonals, so the line reads
`width / √2` straight across a box's side and `width` around a sphere. The offset is computed in **pixel space**
(`push_outline`: the projected normal scaled by the screen size, normalised, then back to NDC by
`2 / screen × clip.w`), so a diagonal edge is as wide as a vertical one and the width does not change
with distance. Only the hull's back faces survive the depth test, and only where they poke out past
the mesh's own silhouette — which is the line. The pass runs after the opaque pass and before the
decals, loading the colour and depth; no `Outline`, no pass. The hull's instance is one more
`InstanceData` in the frame's buffer, read by the outline shader as colour (`material`) and
`flags = [width, has_colours, follow_alpha, 0]`; a skinned mesh's hull runs the same joint blend
through group 1 (`vs_outline_skin`), so the line follows the pose.

`vertex_alpha_width` multiplies the width by each vertex's `COLOR_0` alpha: an artist paints thin
lines at the fingers and none inside the hair by painting alpha. The loader reads `COLOR_0`
(`assets/gltf.zig`: VEC3 or VEC4 of FLOAT or normalized UNSIGNED_BYTE/SHORT, carried through the
flat-normal unweld) into `Primitive.colors` as RGBA bytes; `assets/cache.zig` uploads them as the
mesh's `MeshBuffer.color_buffer` (unorm8x4, slot 2 of the outline and custom pipelines). A mesh
without colours binds its own vertex buffer in that slot — long enough, and `flags.y = 0` says never
to read it — so no fallback buffer is kept. Measured (`outline_render_tests.zig`, 1280×720): a width
of 12 draws a line 8 px wide (±2.5) where the ball's silhouette crosses its centre row; on the
humanoid with `vertex_alpha_width` the legs' line (alpha 0.5) is half the torso's; an `Outline` that is
off or of width 0 leaves the bytes untouched. `zigame check` warns about an `Outline` with no
`MeshRenderer` and about `vertex_alpha_width` on a primitive (which has no vertex colours).

The other kind of line — one pass over everything, from depth and normal discontinuities — is
`PostProcess.edges` ("Stylized post" below). **Left:** the hull ignores the mesh's material alpha (a
translucent mesh gets a solid line); the 16-attribute limit keeps vertex colours out of the main
skinned pipeline, so a skinned custom material reads white (`custom_vs.wgsl`).

## Anime face shading

`FaceShading` (`components/face_shading.zig`) on a toon head replaces the `N·L` term on that mesh
with an **SDF face-shadow map**: a grey PNG in which each texel holds, in 0..1 for 0..180°, the
light angle around the head at which that spot falls into shadow as the light swings from the front
toward the head's **+X** side (the side the map's `u` runs toward). `pbr.wgsl`'s `face_light`
projects the light onto the head's horizontal plane, takes its angle from the head's forward vector,
mirrors the map when the light comes from the −X side, and lights a texel while its value is past the
angle (`smoothstep(threshold − softness, threshold + softness, sdf)`); the result is the toon `x`,
so the material's bands, tint or ramp still colour the shadow and the face and the body stay one
palette. The head's axes are the `head` entity's world matrix rows — +Z forward, the way a glTF model
faces (glTF's convention), +X the side — or the face mesh's own when `head` is unset; they ride the
style entry (`face_forward`, `face_side`), and the map is group 1, binding 6 (linear). Measured
(`face_shading_render_tests.zig`, the humanoid's head, 320²): with the light from +X the +X cheek is
40+ luma above the −X cheek where `N·L` alone reads both within 3; from −X the shadow mirrors; from the
front both cheeks are lit within 4 of each other, from behind both dark. `zigame check` names a
missing map, a `FaceShading` without a `MeshRenderer` or without a toon `Material`, and a `head` that
is not in the scene. **Left:** stylized hair highlights are not here.

## Presentation

Four small pieces for a hit to read:

- **Stepped animation** — `Animator.step_fps`: the pose is sampled at whole steps of that many a
  second ("on twos" is 12 of a 24 fps clip) while the clip's own clock, root motion and a cross-fade
  keep running smoothly (`animation/motion.zig`'s `steppedTime`, applied where the recipe is built);
  because the recipe is the renderer's pose-cache key, a stepped clip evaluates its skin only when the
  step changes (`stepped_animation_tests.zig`: two frames inside one step build byte-equal recipes).
- **Hit flash** — `HitFlash { color, strength, decay }`: `color × strength` is added to the mesh's
  emission (before the tone map, so it blooms on a post-processed camera) and `strength` decays by
  `decay` per second toward 0 in `components/presentation.tick`, run by `Session.tickSystems` with
  the behaviours. A script or a reaction row sets `strength = 1` on the hit and nothing else.
- **Impact frames** — `PostProcess.impact_frames` (counted down one per tick by the same system) and
  `impact_style`: `invert`, `posterize` (black and white by luma) or `invert_posterize`, over the whole
  finished frame. `stylized_post_render_tests.zig`: the dark clear colour comes back above 200
  inverted, and two ticks later the frame is the plain one.
- **Speed lines** — `PostProcess.speed_lines`: 72 angular buckets of streaks racing outward from the
  centre, a new set every twentieth of a second, brighter and longer with the strength; the border
  brightens, the centre stays within 2 luma.

## Stylized post

`PostProcess` grew the stylized set, every field a no-op at its
default — `stylized_post_render_tests.zig` renders every one at its default and compares the bytes to
a plain `PostProcess{}`. Three are passes of `gpu/post_effects.zig` over the HDR image (they need
depth): the **edge lines**, the **paint** and the **god rays**, run after depth of field in that order
(the paint first, so the lines stay crisp over it). The rest are stages of the composite
(`shaders/postprocess.wgsl`), in two places: the CRT's curvature and the pixel blocks move WHERE a
pixel reads the picture from, before the sample; the LUT, posterize/dither, halftone, scanlines, speed
lines and the impact frame work on the finished, gamma-encoded picture (`stylize`) — a LUT expects the
display-referred values, a halftone dot is ink on the print.

| Field | Pass | Measured (320×180 rig) |
| --- | --- | --- |
| `edges`, `edge_color`, `edge_thickness` | `fs_edges`: a line where the depth jumps by more than 4 % of the nearer depth or two depth-rebuilt normals' cosine drops under 0.8, `thickness` px at 1080p | 150+ red pixels along the crate's and slab's silhouettes; 0 without |
| `lut`, `lut_strength` | the composite samples an Adobe `.cube` (`assets/cube_lut.zig`, 2..65³) uploaded as an RGBA8 3D texture (`post_pipeline.LutTexture`; the identity when none), trilinear at texel centres | the warm fixture: mean red +3, blue −3, green within 2; strength 0 is byte-identical |
| `pixelate` | uv snapped to `pixelate × height / 1080` blocks before the sample | distinct colours fall to under a quarter |
| `posterize`, `dither` | `round(c × (levels − 1) + bayer) / (levels − 1)`, the Bayer 4×4 offset scaled by `dither` | two levels: every channel 0 or 255; dither moves 200+ bytes and stays on the levels |
| `halftone`, `halftone_size` | a dot per cell whose radius is `sqrt(1 − luma)`, ink over paper, mixed in by the strength | 500+ more near-black pixels |
| `crt`, `crt_curvature` | alternate rows darkened by up to 60 %; a barrel warp of the read position, black past the glass | even and odd rows differ by 8+ luma; the corner pixel is black |
| `painterly` | `fs_paint_rows`, `fs_paint_windows`, `fs_paint`: Kuwahara, four `radius`-wide quadrant windows (8 px at most, whatever the target's size), the least-variance mean | the neighbour luma step falls under 80 %; every pixel is its flattest window's mean, radius 0 to 8 (`painterly_tests.zig`) |
| `god_rays`, `god_rays_density` | `fs_god_rays`: 48 samples from the pixel toward the sun's screen position (the first directional light projected 500 m out; none behind the camera), each on the sky adding light decayed by `density`, fading as the sun leaves the frame | the sky by the sun +8 luma |
| `speed_lines` | radial streaks (see "Presentation") | border +6, centre within 2 |
| `impact_frames`, `impact_style` | see "Presentation" | inverted sky > 200; spent after the count |

`EffectsUniforms` (`post_effects.zig`, 352 bytes) carries the edge, paint and sun numbers; the sun
is `world_camera.sunOnScreen`. `PostUniforms` (128 bytes) carries the composite's three `stylize`
rows; sizes authored at 1080p scale with the target's height. `zigame check` names a LUT that is
missing, not a `.cube`, or malformed (with its line). **Left:** the edge pass has no object-id
channel, so two same-depth coplanar surfaces show no line between them; the god rays are
screen-space (a sun off the picture throws none); the painterly pass is the plain Kuwahara, not the
anisotropic one; none of these has been measured in the browser.

**What the painterly pass costs.** A pixel's four windows are windows of other pixels too, and a
window is its rows put together. So the filter is three passes, all timed as `painterly`: the mean
and spread of every row of `radius + 1` texels, the same for every window from its rows, then each
pixel picks from four windows. That is 23 texels a pixel at radius 8 where reading the windows
whole took 324. Lamplighter at 3840x2160 (radius 8, the cap) went from 16.7 to 3.7 ms on a Radeon
8060S, its unchanged main pass 6.4 ms beside both; at 1920x1080 (radius 6) from 2.7 to 0.9 ms
(medians of five and three rounds). Half floats hold the tables, so a mean can be off in its last
places: 3 to 8 % of Lamplighter's pixels at 1920x1080 moved, nearly all by 1/255, and under 0.1 %
moved by more than 2/255, where two windows are as flat as each other and the other one won. The
two tables are 8 pixels larger than the picture and cost 133 MB at 3840x2160 and 33 MB at
1920x1080, made the first time a picture of that size is painted.
Tried: building the windows in the last pass saves one table and costs 5 % more time.

## Screen shaders

Give a camera's `PostProcess` a `shader` such as `assets/shaders/ink.wgsl`.
It shades the whole picture, including the sky, people, sprites and particles.
The file defines one function and may include helpers and constants. The engine
owns the bindings and entry points. This example inks the nearer side of a
depth break and fades the line out by 100 metres.

```wgsl
fn screen(in: Screen) -> vec3<f32> {
    if (in.sky) { return in.color; }
    let other = screen_distance(in.uv + vec2<f32>(in.pixel_size.x, 0.0));
    let edge = smoothstep(0.01, 0.08, (other - in.distance) / max(1.0, in.distance));
    let weight = edge * (1.0 - smoothstep(30.0, 100.0, in.distance));
    return mix(in.color, vec3<f32>(0.02), weight);
}
```

`shader_stage` chooses what `in.color` holds and what the function returns.

- `after_tonemap` (default) sees display RGB after grading, gamma encoding and
  the stylized composite, before film grain, FXAA and the game's UI.
- `before_tonemap` sees linear HDR light before bloom, exposure and the tone
  curve. Values above one can bloom.

Both stages follow the camera's depth effects, TAA and any upscaling. TAA
keeps the scene before the project shader, so new lines and changes to the
shader's numbers take effect in that frame. A screenshot and `zigame capture`
use the same pass. A camera without a shader allocates nothing for it.

| `Screen` field | What it holds |
| --- | --- |
| `color`, `uv`, `pixel_size` | RGB here, UV from the top left and one output pixel in UV units |
| `distance`, `sky`, `world_position` | Metres from the eye, a bool for clear depth, world XYZ in metres. On the sky the position is at the far plane. |
| `ray`, `normal` | Unit world direction into the picture and a world normal rebuilt from neighbouring depths (zero on sky) |
| `time`, `camera_position` | Scene seconds and world XYZ of the eye |
| `sun_direction`, `sun_light` | Direction towards the first directional light and its linear RGB times intensity. Both zero without one. |
| `fog_color`, `fog_params`, `fog_params2` | The three `env` vectors. Colour RGB and mode (0 off, 1 linear, 2 exponential), then start, end, density and height falloff. `fog_params2.x` is the reference height. |
| `values` | `array<f32, 16>` from `PostProcess.shader_values`, in order starting at index 0, padded with zeros |

`screen_color(uv)`, `screen_distance(uv)` and `screen_normal(uv)` read the
input picture, clamped at its edges. Depth is the closest depth-writing surface.
A translucent layer can change colour while the depth and normal still belong to
what is behind it. At a render scale below one, the pass follows the local depth slope between
samples to keep a receding floor smooth. The frame's `scene` and `env` are available as in a
material shader.

`shader_texture1` and `shader_texture2` each name a PNG or JPEG under `assets/`.
They default to white. Read either in linear light with the repeating sampler,
for example `textureSampleLevel(shader_texture1, shader_sampler, in.uv * 4.0, 0.0).rgb`.
Set the numbers from Lua with `self:set("PostProcess", {shader_values = {0.5, 2}})`.

`zigame check` catches a missing file, a wrong signature, bindings and entry
points. A compiler error leaves the picture alone and logs the file and line
once. Editing the file retries it. See "Custom materials" for browser uniformity.

**No frame compiles it** (`gpu/picture_shader.zig`). The shaders of all of a scene's
cameras are made before its first frame, each on a thread of its own, and that frame
waits for the active camera's for up to 3 seconds. One that a script names later, or
that a file change brings, is made while the frames go on without it, and so is one
that a slow driver needs longer for: after 10 seconds the log names the file. A
screenshot waits until a minute after it was begun, and a checkpoint's own picture is
taken once it is there. A browser shows the original picture until its
compiler accepts the pass.

**No loop goes on for ever** (`gpu/shader_steps.zig`). A card that is held for
seconds is lost to the whole program, so the loops of one pixel take 16,384 steps
together, and then each is left. A `for` from a number to a number that takes at most
1024 steps, the loops inside it included, always runs to its end and may read a texture
with a derivative. It must not change its own variable or call a function of the file,
its numbers lie within 65,536 of zero, and a `const` among them has a name that nothing
else in the file has. In a browser nothing is counted: that has a guard of its own.

## Custom materials

A `Terrain` can wear a custom shader through a material file or a `Material`
beside it, on both a height map and noise ground. The UV covers the whole
square from 0 to 1 before the material's scale and offset. Vertex colour
is white. A shader takes precedence over `TerrainMaterials` for drawing.
`zigame check` warns about this combination. Growth still reads the rows.
`double_sided` draws both faces with a custom shader too. On a back
`Surface.normal` is turned, so it is that of the side one sees.

A project may carry **WGSL material shaders as assets**, `assets/shaders/<name>.wgsl`, named
by `Material.shader` (inline or in a material file: `"shader": "assets/shaders/x.wgsl"`). The
file must define this function (`shaders/custom_material.wgsl`, `project/shader_check.zig`)

```wgsl
fn surface(in: Surface) -> vec4<f32>
```

It returns linear radiance and alpha. `Surface` carries `world_position`, `normal`, `view_dir`,
`uv`, the vertex `color` (`COLOR_0`, white without one), `base_color` (with its map) and
`base_factor` (without), `alpha`, `metallic`, `roughness`, `emissive` and `emissive_factor`,
`occlusion` (baked shading from an ORM picture, 1 without one), `time`,
`screen_uv`, `clip_position` and `receive_shadows`. A texture the file samples itself takes
`textureSampleBias(…, scene.mip_bias)`, or it blurs when the scene is drawn smaller than the screen
("Render scale"). Three helpers are in scope — `pbr_lighting(in)`
(the engine's own PBR of that surface, with the metal, roughness and occlusion `in` holds; call it
once and unconditionally: it samples the maps, and Direct3D 12 can refuse it inside a `switch`),
`direct_light(in)` (every light's radiance × N·L × its shadow) and `ambient_light(in)` — and so is
everything `pbr.wgsl` defines (`light_radiance`, `light_shadow`, the environment functions). Where light
bounces ("Bounced light"), `pbr_lighting`, `ambient_light` and `ambient_image_based` give what arrives
at the pixel; `sh_irradiance` and `env_specular_sample` go on giving the sky, indoors as well. A shader
written for 1.0.0 compiles unchanged: no function it could call was renamed or takes anything else.
`probe_…`, `PROBE_…` and `Probe…` are the engine's names since. A shader may
ask for the shadow of a place far from what it draws, so in a scene that has one no caster is left out
of a map for throwing its shadow where nobody looks ("Culling").

**To mirror the screen**, turn up `PostProcess.ssr` and add the optional `mirror` function
beside `surface`. Here a wet floor reflects a blue sky where the ray finds nothing.

```wgsl
const sky = vec3f(0.08, 0.16, 0.32);
const shine = vec3f(0.6);

fn surface(s: Surface) -> vec4f {
    return vec4f(0.1 * s.base_color + sky * shine, 1.0);
}

fn mirror(s: Surface) -> Mirror {
    return Mirror(s.normal, 0.08, shine, sky * shine);
}
```

The engine supplies `Mirror`. Give it these four fields in order.

| Field | Type | What to give |
| --- | --- | --- |
| `normal` | `vec3f` | Unit shading normal in world space, including any ripples |
| `roughness` | `f32` | Zero or less skips this pixel. Positive values blur and fade out at `ssr_max_roughness`, regardless of the material's own roughness |
| `weight` | `vec3f` | Multiplier per colour channel for reflected light, from 0 to 1 |
| `replaced` | `vec3f` | The reflected light already included in `surface`, with its weight applied. Use `vec3f(0)` if there is none |

The reflection pass calls `mirror` with the same inputs as `surface`. Share any cutout
test between the two functions so both discard the same pixels. The engine applies the
camera fade, weather, fog and air. A hit changes the linear colour by
`found * (screen * weight - replaced)`, where `found` includes the screen reflection's
strength and fades. A miss leaves the colour alone. See “Screen-space reflections”.

This works on ordinary, skinned, double-sided and instanced meshes, including
`ModelScatter` and both kinds of `Terrain`. A file without this signature adds no
reflection code or pipeline. An unrelated helper called `mirror` or a file's own
definition of `Mirror` keeps its original meaning.

**Hand the lights `in.world_position` as it stands** and leave a `Surface`'s place alone, unless the shader is about another
place, as water is about its bed. On a Windows PC without a Vulkan driver a shader that asks how much sun comes to another place, or
more than twice how much comes to its own, draws a soft sun's shadows with a hard edge: with soft ones every start would take
half a minute longer, for nothing keeps what FXC has made. In a scene with a `Weather` more than once is too often already, for its film
of water asks as well; light that bounces changes nothing. Where Windows draws in software one question is the most, and with a `Weather`
none ("The sun meets what throws the shadow").
`sun_asks.mayAskElsewhere` reads the first from the file: a place of its own handed to `light_shadow` or `sample_sun_shadow` (a
`let p = in.world_position;` counts as one), one set in a copy of `in`, a `Surface` made from nothing, or a pointer. Everywhere
else it is the same picture either way.

The engine's module is concatenated AHEAD of the file (the scene bindings, the lights, `pbr.wgsl`,
the `Surface` builder) and the fragment entry points AFTER it (`fs_custom` for LDR,
`fs_custom_hdr` for linear HDR and optionally `fs_custom_mirror` for reflections).
The file may declare helpers and constants but not bindings
(`@group`), entry points (`@vertex`/`@fragment`/`@compute`) or the engine's names; `shader_check`
finds the first breach with its line and `zigame check` prints it as `<file>:<line>: <message>`, once
however many materials use the file. A byte order mark that an editor wrote at the start of a file
is skipped.

**The engine's names are those 1.0.0 had** (`src/surface/1.0.0-shaders.txt`): in this major version
each of them keeps what it takes and gives, and a file may declare any other. Where a newer zigame
has a function of the name a file gave its own helper, the module that file is compiled in calls one
of the two something else (`gpu/custom_module.zig`), on the same line.

`WorldRenderer.customFor` reads the file through the asset cache (`readText`), runs the contract
check, and compiles the module
(`ForwardPipeline.buildCustomPipelines`, whose `ShaderAnswer` holds what the compiler says of it)
into an LDR and an HDR pipeline, plus the reflection pipeline when requested. All use the
same vertex stage, unskinned with the vertex colours
as slot 2 (`custom_vs.wgsl`, location 14), skinned through `standard_skin_vs.wgsl` with white
colours (the attribute slots are full). The pipelines are cached by path, skinning and sidedness and dropped by
`invalidateAsset` (the watcher's asset change), so an edited shader shows on the next frame. **A
shader that fails** — unreadable, a breach, a compile error — draws the surface **unlit magenta**
(`failed_shader_material`), logs ONE line (`<file>:<line>: <what the compiler says is wrong>`, in the
lines and the names of the file: `custom_module.tell`) and is not tried again until the file changes.
Measured (`custom_material_render_tests.zig`, 256²): the stripes fixture reads yellow at x = 0.25 and
dark at 0.75, and the whole frame matches its recorded picture; a broken shader is magenta with `custom_failures` 1 after two frames;
`pbr_lighting` from a custom material is the engine's PBR within 2/255 over the whole frame; a
skinned humanoid wears the stripes. The browser build compiles the same module through the WebGPU
bridge; Tint is stricter than naga about uniform control flow, so a shader that samples a texture
inside a branch compiles natively and not in a browser — the file comment on `zg_surface` says why
the engine samples first.

**A browser says a few frames later whether it takes a shader**, and refuses a whole frame that has a
refused one in it. So nothing is drawn with a shader before the browser has answered: until then its
surface has the look its material's other fields give it, then the shader's, or magenta and the one
line (`WorldRenderer.takeShaderAnswers`, ahead of every frame; a reflection probe takes its picture
again, once, when the last shader that waits is answered for). The graphics driver's own compiler has
a say too: Direct3D 12 can refuse a shader that Tint takes, and says all its warnings first. The log's
line begins at its first error and takes 600 bytes of it, so it always has the file's name.

## Views of what a picture costs

`zigame perf` names what costs the most ("Why is it slow?", docs/TESTING.md). A view shows **where on
the picture**: the same meshes, sprites and particles, in the colours of one question, darker where a
surface turns away so that you see what you are looking at.

| View | The colour of a pixel | What to do where it is dear |
| --- | --- | --- |
| `overdraw` | how many times it is drawn: meshes, sprites, particles and effects over one another | fewer or smaller particles, fewer see-through layers |
| `lights` | how many lights reach that part of the picture | a shorter `range`, or fewer lights there |
| `detail` | the detail level its model is drawn at; red is a model of 5,000 triangles or more that has none | its detail levels on ("Level of detail"), or a `Lod` |
| `shadows` | the triangles that its mesh, with all its copies, adds to the shadow maps this frame draws: what stands still is kept in them ("Kept shadow maps") and adds none | `cast_shadows` off, or fewer lights that cast a shadow |
| `textures` | the texels of its base colour picture under one pixel, along one side | that picture at half its size; where it is dark blue, a larger one, or more room for all of them |
| `hidden` | grey is drawn; an orange box is a thing that an `Occluder` hides | with few boxes: an `Occluder` on the walls and floors that stand in front of much |

```bash
zigame screenshot . --view overdraw --out overdraw.png
```

```
What is drawn is drawn 5.3 times, and 20% of it ten times or more.
Next: Where it is red, draw less over the same place: fewer or smaller particles, fewer see-through layers, or an `alpha_mode` of cutout in place of a see-through one.

  light blue  50%        twice
  dark blue   30%        drawn once
  red         20%        ten times or more
```

- **In the editor** the performance panel (`F3`) has a **Views** page: a press shows the view in the
  game's place, live, with what each colour is under it. Closing the panel gives the game back.
- **`zigame screenshot --view <name>`** and the `screenshot` tool's `view` make a picture of one and say
  in words what it shows: `says`, `next` and each colour's share of what is drawn.
- **`set_debug_draw`** with `view` shows the person one: the panel opens on that page.
  `get_debug_draw` tells which is shown.

A screenshot that names no view is the game's picture, whatever the editor shows. A view changes no
file, nothing of the game and no digest.

**How it is drawn** (`gpu/frame_views.zig`, `shaders/frame_views.wgsl`). The frame is drawn as ever.
Then its draw lists are drawn once more, through the frame's own vertex stages, into a picture of
numbers (`rgba16float`, with a depth buffer of its own), and `frame_view_colors.wgsl` puts a colour in
the place of each number. So a view is of what the frame drew: what was culled is not in it, and a crowd
is what its passes on the graphics card left. The light in the air, the fog and the sky are in no view, so
thick fog hides nothing in one. `debug_draw/views.zig` has every name, colour and word.
It has the window's size at any `scale` ("Render scale"), and none of the shift by a part of a pixel that
tells the frames of a rebuilt picture (or TAA's) apart: in the editor a view of a still scene stands still.
⚠ A new vertex stage in the frame needs its line in `frame_views.Stage`, or what it draws is missing
from every view; `frame_views_tests.zig` draws one of each kind. What effects draw comes from lists on
the graphics card, with vertex stages of its own: `world_effects.countPixels` draws it once more.

**What is counted.**

- `overdraw` counts what the graphics card shades, in the order the frame draws it: a mesh behind one
  that is drawn already is not. The holes of a cut-out are: they are shaded and thrown away. Of effects
  it counts particles, beams, ribbons and boxes of smoke, for a quarter where they are drawn at half
  the resolution (docs/EFFECTS.md), and not the hot air that bends what is behind it.
- In the other views the nearest thing gives the colour, a see-through one too.
- `lights` counts the lights whose `range` and cone reach the pixel, the sun among them. A scene without
  a light has the renderer's own sun.
- `detail` and `shadows` are of the levels the game draws, in a screenshot too, where the game's picture
  has every mesh whole.
- `textures` reads the base colour picture as it is on the graphics card: where only its smaller levels
  are there, for the moment or for want of room (docs/ASSETS.md → "Streamed textures"), the largest of
  those. The smaller ones that a pixel far off is read from do not count. It lies as the surface lays it:
  in metres with `mapping`, larger far off with `far_scale` ("Close and far").

**What is not:** outlines, decals, screen effects, 2D lights and the game's screens; the layers of a
terrain's ground; a material's other maps. A custom material is counted by its mesh. The holes of a
cut-out are where its mesh's own layout has them, also with `mapping` or `far_scale` on it; `textures`
alone lays them as the surface does. `hidden` is about
what an `Occluder` hides: what the graphics card leaves out by itself, a crowd's units among it, has no box,
and of a crowd it is told in words how many.

**What it costs.** Nothing while no view is shown: no texture, no buffer, no pipeline and no pass is
made, and what the last one took is given back (`frame_views_tests.zig`, "with none asked for").
Shown, in four of the templates at 1920x1080 on a Radeon 8060S: up to 0.15 ms of the graphics card for
the numbers and 0.1 ms for the colours, whichever the view, and 12 bytes a pixel, 25 MB there. The CPU
writes the frame's draws once more.

## Capture

For a player taking a picture, see [Photo mode](SCRIPTING.md#photo-mode).
`zigame.photo.take()` renders the game camera into a separate full-size target.
It starts a fresh history and draws up to 32 samples at the same game time.
A game window draws at least eight, then checks GPU time in pairs, aiming
for about 250 ms. The first eight can take longer. Tests, replays and
headless runs always draw 32. Each pass resolves the whole picture and only
the final pass is read back. That settles fine moving samples such as fur without
advancing animation or using the window's old framing. Drawing and readback
take place on the render thread. A worker compresses and writes the PNG.

`capture` (`ops/capture_ops.zig`; `zigame capture`, the `capture` MCP tool, `/capture`) is the photo
mode and the marketing capture. A **still** renders one frame of the session — the game camera, the
editor's view or a saved camera view — at any size up to 8192 on a side (3840×2160 by default)
through the session's renderer into a PNG at that size: full resolution, never scaled. A project
that draws its scene smaller (`rendering.resolution`) has every pixel here all the same, and one
with a `scale` above 1 keeps it (`rendering_settings.Settings.forPhoto`). A **sequence**
(`--replay r.replay`, the command line only: `api.CaptureRequest.replay`, which the tool never sets)
re-runs the recording in a **second `Session`** — the live world is untouched, exactly as `replay`
does, with the header's screens and local players and every row (controllers, the join screen)
injected as `replay` injects it — and renders every fixed step (every second one at `--fps 30`), at
the project's own scale and rebuilt over time if that is how the game is played, into `out/frame_00001.png` …,
each frame's state digest taken before the step, the same digest the recording's checkpoints hold, so
a frame's picture is what the game state at that frame is; the result names the first frame that
disagreed. A recording from another zigame is drawn by this one, and a `note:` says so
(docs/TESTING.md → "Who plays a recording"). When ffmpeg is on PATH (`util/program_path.find`) the frames are joined into
`out/capture.mp4` at `--fps` (`libx264`, `yuv420p`, crf 18); without it the result says `no_ffmpeg`
and the frames are kept; `--no-video` skips it. A 4K frame is encoded at deflate's fastest level
(33 MB of pixels a frame). The gate (`gpu/gate22_tests.zig`) captures a two-second replay at 4K: 120
frames, every digest the recording's. Tests: `ops/capture_ops_tests.zig` (the refusals, no GPU),
`gpu/capture_render_tests.zig` (a still at size from each camera door; six frames of twelve at
fps 30 with the recording's digests; a video exactly when ffmpeg is there; the first diverging frame
named).

**A recording as one video.** An `out` that ends in `.avi` or `.mp4` writes that file and no frames
(`ops/video_capture.zig`), at 1280×720 and 30 pictures a second unless told: what the editor's Record
makes (docs/EDITOR.md → "Record a video"), in a process of its own beside the editor
(`editor/video_maker.zig`). The engine writes the AVI itself, with nothing installed: each picture a
JPEG (`image/jpeg_encode.zig`, 4:2:0, quality 82), the sound the run mixed as 16-bit stereo beside it
(`video/avi.zig`, which stops short of the format's 2 GB). With ffmpeg on `PATH`, an `.mp4` is made
from it (H.264 and AAC) and the AVI goes; without, the `.avi` is the answer. The file has its name only once
it is whole (`.part` until then). `--progress` prints a line per picture. Tests:
`image/jpeg_encode_tests.zig` and `video/avi_tests.zig` (read back by a decoder of our own),
`ops/video_capture_tests.zig`.

## Art styles

The look of a whole game, picked by name: `get_art_style` / `set_art_style`
(tools; `ops/art_style_ops.zig` over `project/art_styles.zig`, pure and core tier),
`zigame style <dir> ls|set <name>`, `/style` (bare, the swatch sheet `editor/style_sheet.zig`;
 with a name, the op — as are `/get_art_style` and
`/set_art_style`) and the "Art style" recipe. `get_art_style` answers the project's style and
each style's name, label and one-line summary; `detail: true` adds what each writes and its
hints.
**A style is data, never a renderer of its own**: values the engine already draws — the
`Material` model and its toon dials, an `Outline`, the camera's `PostProcess` stages, a
`Sprite`'s / `Tilemap`'s filter — written into the world, where the drawer, the scene file,
`check` and a diff all see them, plus hints for what it cannot set (the sky and sun, the
palette, the UI theme, the assets that fit).

| Style | Surface | Line | Post | What tells it apart (`art_style_render_tests.zig`, 960×540) |
| --- | --- | --- | --- | --- |
| `realistic` | the meshes' own PBR | none | bloom 0.12, vignette, SSAO 0.6, FXAA | no ink; the plain scene's every-pixel detail (31,761 mixed 3 px blocks) |
| `low_poly` | toon, 3 crisp bands, cool shadow | none | saturation 1.12, SSAO 0.5, FXAA | no ink; stepped light |
| `toon` | toon, 2 bands, rim, glints on glossy things | 6 px, near-black | saturation 1.1, FXAA | the outline's dark ring: 3,426 pixels its `Outline`s alone darken by 40+ luma |
| `anime` | toon, 1 hard band, lavender shadow, rim, a small highlight on glossy things | 3.5 px, plum | a soft glow | a thinner ring than toon's (1,663) |
| `comic` | toon, 1 band, dark shadow, hard glints on glossy things | 7 px, black | edges, halftone 0.55, saturation 1.3 | the thickest ring (4,098) and 4× toon's ink overall (halftone dots) |
| `pixel` | toon, 2 hard bands | none | pixelate 6, posterize 10, dither 0.35 | every channel on the ten levels; every 3 px block one colour |
| `painterly` | toon, 3 soft bands, warm rim | none | painterly 6, warm grade, vignette | detail brushed flat: 0.79× low_poly's neighbour step |
| `retro` | PBR | none | pixelate 3, posterize 16, CRT 0.55 + curvature, grain, fringing | scanlines step 56 luma row to row; the corner black past the glass |

`none` writes every owned field back to its default and is the undressed
scene. **Cut**, and why: a watercolour or a sketch/hatching look (no stage of the renderer
draws paper, washes or hatching — a custom WGSL material, can), a LUT grade (a `.cube` is
a per-project asset a style cannot ship), god rays, speed lines and impact frames (a scene's
sun and a game's moments, not a look). 2D pixel art is `pixel` on sprites: their filter goes
`nearest`; every other style hands it back to `auto` (the texture's sidecar).

**What a style owns.** `surface_fields` (`model`, the toon bands, thresholds, softness, shadow
tint, rim, specular), `ink_fields` (`enabled`, `width`, `color`) and `post_fields` (the grade,
SSAO, FXAA and the stylized stages); every other field is left as it was. Every style writes
the whole list, so A, then B, then A again leaves the world as A alone left it — held for every
pair on three templates and on a whole project's files (`art_styles_tests.zig`,
`ops/art_style_ops_tests.zig`). ⚠ A new style field joins its list for EVERY look, or a
round trip through a style that does not write it leaves the last one's value behind.

**What gets what.** Every `MeshRenderer` takes the surface, except an unlit one or a custom
shader (the person's own look, counted `kept`). A mesh with a `Material` has the owned fields
written into it; one with none gets a `Material` with **`keep_base`** on ("Materials"), so its
own colours, metal and glow — each glTF primitive's material, a preset — stay and only the
lighting model changes. Its roughness stays too, which is what places the toon looks' highlight:
a kit's eyes, gems and glass (roughness under 0.5) glint, its grass, rock and fur stay matte
("Toon shading" → "The highlight follows roughness"). A mesh wearing a material FILE has the file restyled. The line goes on
every such mesh that is a thing in the world: not the `plane` (the ground), not a mesh that
casts no shadow (floors, backdrops), not a translucent one (the hull would ring the glass).
Every camera takes the post stages (a `PostProcess` is made when it has none). A style removes
only what a style wrote: a `Material` left equal to `Material{ .keep_base = true }`, an
`Outline` that is exactly some style's ink (a person's own width or colour stays), and for
`none` a camera's `PostProcess` left at its defaults.

**Where it lives**: `project.json` → `art_style` (`{"style": "toon"}`), read leniently
(`Manifest.art_style` keeps the raw value; `check` warns about a name this engine does not
draw), and the style's post fields in
`rendering.post_process`, the fallback a level whose camera has no `PostProcess` draws (the
fallback carries the stylized stages for this). `set_art_style` refuses while playing
(`PlayInProgress`) and otherwise dresses, in one `edit:` checkpoint: the project's prefab files
(least nested first; the live instances are rebuilt from them through
`Session.onPrefabChanged`, so a `Spawner` makes styled things and no instance carries the style
as an override), the
loaded scenes, every other scene under `scenes/` on disk (the levels a game loads later), the
material files they wear, then `project.json`. A package's prefabs are never written (their
hash is pinned): their instances carry it as overrides. After that, `spawn`, `instantiate`
and an import placed in the scene dress what they make (what `spawn` names explicitly wins) —
⚠ through `art_style_ops.styleNew`, which any new door that makes an entity for the person
calls too, so it wears the style. A
hand edit of `art_style` changes only what comes after; `set_art_style` is what restyles. Undo
reverts the commit; the project's files come back through hot reload.

**Pixel art dithers in its own pixels.** With `pixelate` on, the posterize dither steps per
block (`postprocess.wgsl`, `bayer4(floor(pixel / block))`), so a block stays one colour; before
this the Bayer pattern ran per screen pixel and broke 50,466 of the frame's 3 px blocks.

**Tests:** `art_styles_tests.zig` (every pair, three templates), `ops/art_style_ops_tests.zig`
(the checkpoint, undo, levels and prefabs on disk, new things dressed),
`gpu/art_style_render_tests.zig` (a pixel property per style), `editor/style_sheet_tests.zig`.

**Left:** the line is the inverted hull (`Outline`), so a mesh without smoothable normals or a
skinned custom material keeps the hull's limits ("Outlines"); a script that builds a mesh at
runtime is not dressed; the styles' numbers were tuned on the swatch scene under a noon sky, not
on every kit.

## GPU errors

A device the engine makes (the editor's window, `zigame mcp`, `screenshot`, the tests' shared one) is
given the callbacks in `gpu/gpu_errors.zig`, never wgpu-native's defaults, which panic on the first
error nothing catches. A GPU error no error scope catches is logged with wgpu's own message (the
first eight, then one in a hundred) and counted, and the work recorded since the last submit is
dropped: `submit.submitEncoder` does not hand that command buffer to `wgpuQueueSubmit`, which
wgpu-native treats as fatal for an invalid buffer, callback or not. The next frame records afresh
and draws, so a frame that fails every time shows the last good picture and the editor stays
usable (undo the change that broke it) rather than stopping the preview. What the GPU works out
ahead of a frame ("Kept draws", "What hides what") is submitted with it, so both are dropped or
neither, and the instances it keeps are written again after that. Where a frame is
submitted in pieces ("What is far away") an error drops it from there on. A height map's tiles and a
reflection probe's capture, submitted by themselves, are made again in the next frame. With crash
reports on, the first few messages are also written beside them as `gpu-error-<UTC time>.txt`
(docs/PRIVACY.md).

A lost device is said plainly ("save your work and restart") and nothing is submitted after it:
wgpu-native's `wgpuQueueSubmit` to a lost device is fatal whatever it is handed. wgpu-native (v29)
seldom says so through the device-lost callback: it reports an operation on a lost device as a
validation error with wgpu-core's words "Parent device is lost" (`gpu_errors.lost_words`), and
that error marks the device lost. A device destroyed or released on purpose (the reasons
`Destroyed` and `CallbackCancelled`, as when the editor drops a headless one) is not a loss and
changes nothing. A readback after a loss fails at once with `error.DeviceLost`
(`headless.readback`; `compute.mapBufferSync` gives null) instead of waiting on work that cannot
run, and one whose copy was dropped fails with `error.CopyDropped` instead of reading a buffer the
copy never filled.

**A still has no next frame.** When a GPU error takes work out of a screenshot, a capture, a picture of
a sequence or a checkpoint's (`headless.renderWithScreens`), it is drawn once more, of the same moment:
no tick runs, no digest changes, and a sequence has as many pictures as before. The second one doesn't
go on from the frames before it, so in a film it has no motion blur. When work is dropped again there
is no picture but `error.CardRefused`, and the log, the CLI and a tool's result say what to do about it
(`ops/picture_errors.zig`): close what fills the graphics card's memory, or ask for a smaller picture. A
checkpoint is then made without its picture, and the log says so. Work that is submitted again at once
by whoever recorded it, a piece of a path-traced picture, doesn't count (`gpu_errors.madeAgain`): a long
picture never begins again for one piece.

A photo that a game takes of itself is drawn in up to 32 samples, each onto those before it, so one that
lacks something spoils the rest. It ends there and begins again from the first, with a time of its own to
draw in. Refused again there is no photo, and the game's `photo` event has the reason in `error`. The
window's own past stays as it was either way.

**Nothing is kept whose work was dropped**, in a still or in a window's frame. What is made once and
used from then on is made again by the next frame: the cards of a far crowd, the pictures of a ground's
materials, the shapes the clouds are cut from, a model on a game's screen, the small waves
of water, all that the effects keep. A GPU emitter takes the step it missed, and a reflection probe that
goes over to its new capture does too.
What a frame hands on to the next one is no different: after one that lacks something the next starts as a
renderer's first does, without the past that TAA, the motion vectors, the picture rebuilt over time, the fog and the
light of what is far away go on from (`frame_past.lost`). So a still that follows such a frame of the window is
right, and so is the window. Only the first frame without the effects the card has no room for counts here: the
ones after it lack nothing the frame before had, though the card refuses them again.
A sheet that is baked is a file of its own, which nothing makes again: it is an error, and no file.
Effects the card has no room for wait 30 pictures before they ask again, but never in a still, nor in a
photo that a game takes of itself while its window goes without them: it has them, or it is an error.

Every submit in `src/` goes through `submit.submitEncoder`, or `submitEncoderChecked` when the
caller reads the work back; `submit_scan_tests.zig` fails on any other `wgpuQueueSubmit`
(`src/web/` is left out: in the browser neither case is fatal). wgpu-native's poll, mapped-range
and surface calls are fatal when they fail too, so the readback and the pane test harness do not
poll a lost device. dvui's own wgpu backend still submits once without the check, in
`textureReadTarget` (the blur backdrop's coverage read). What the callback cannot catch, and
must be fixed where it is: a panic inside wgpu-native that is not a reported error (a released
handle used again, `Storage::get` "is no longer alive"; see "Traps"). Tests keep their error
scopes; a test with none that meets a GPU error fails, that test only (`gpu_errors_tests.zig`,
`device_lost_tests.zig`).

## Traps

- ⚠ **A GPU-driven draw has no instances in the instance buffer.** A pass that walks
  `WorldRenderer.draws` and reads `instance_offset`/`instance_count` (the velocity pass, a new
  pass) must skip a draw whose `indirect` is set, or it reads another draw's instances; its
  `instance_count` is the last read-back count, for the frame's stats only. An indirect draw's
  `firstInstance` must stay 0 (WebGPU's `indirect-first-instance` is not requested), so each
  list is its own bind group at a 256-byte-aligned offset, never one buffer with a base.

- ⚠ **Several passes in one encoder never get several values out of one uniform buffer.**
  Every `wgpuQueueWriteBuffer` before the submit lands before ANY recorded pass runs, so
  N shadow passes sharing one 64-byte uniform all drew with the last matrix written — a
  point light's six faces from one view, and the sun's cascade from a point light's. No
  validation error, no crash: just shadows that are missing or in the wrong place. One
  slot per pass, written once, bound by dynamic offset (`ShadowPassSlots`, the joint
  buffer, the bloom chain all do this).

- ⚠ **A wgpu error scope does not save you from a mismatched pass.** A render pass whose
  attachment format is not its pipeline's is rejected at `wgpuCommandEncoderFinish` — that
  much a `wgpuDevicePushErrorScope` catches — but wgpu-native's `wgpuQueueSubmit` of the
  rejected command buffer is **fatal** (`Error in wgpuQueueSubmit: Validation Error`, a Rust
  panic, exit code 9), scope or no scope. Anything that draws into a view it did not create
  checks the format first (`standalone.drawFrame`), and a test that wants to COUNT the error
  finishes the encoder and drops the buffer without submitting
  (`surface_present_tests.zig`). And never assume a swapchain format: "The swapchain" above.
- ⚠ **An inside-out mesh looks like a flat disc, not like a broken mesh.** Back-face
  culling turns a reversed winding into a *plausible* picture: right silhouette, right
  shadow, right depth, right pick — and no highlight, because what is being shaded is the
  inside of the far side of the object. Three of the six primitives shipped this way and
  the symptom that finally gave it away was cosmetic ("the gold ball is a sticker") and
  positional (a sphere sunk into the floor drew as a ring with the ground through the
  middle), never an error. **Reach for the winding census
  (`scene/mesh/mesh.windingCensus`) before reaching for the shader**: it answers in one
  number per mesh, and setting the material `double_sided` to see whether the picture
  comes back is the one-line experiment that distinguishes this from every lighting bug.
  See "The winding contract" above.
- ⚠ **dvui's `renderTarget` does not work on our wgpu render backend**, which is what keeps
  the editor's frosted-glass chrome un-blurred. It is two
  defects in `dvui/src/backends/render/wgpu.zig:1013`, both in `renderTarget()`: it leaves
  `viewport_width`/`viewport_height` on the WINDOW's size, so a batch handed `clipr = null`
  sets a scissor bigger than the target and `wgpuCommandEncoderFinish` rejects the frame's
  whole command buffer (wgpu-native's default handler then panics — our device passes
  `callback = null`); and it writes the target's projection into the ONE uniform buffer
  between passes recorded into the SAME encoder, which is the trap below about growing/
  writing shared GPU state mid-frame — every pass reads the last value written. Anything in
  this engine that wants an offscreen dvui pass (a backdrop blur, a `Picture` over a
  sub-rect) is blocked on both being fixed: the second needs a uniform slot per target
  switch bound with a dynamic offset, the same shape as the joint buffer.
- ⚠ **A `depthReadOnly: true` attachment must declare `LoadOp: Undefined`/`None`, not
  `Load`.** The particle pass tests against the main pass's depth without writing it, which
  reads as "just set `depthReadOnly = true` and keep `Load`/`Store` like every other
  attachment" — but WebGPU's validation is explicit: *"LoadOp must be None for read-only
  attachments."* Getting this wrong is not a silent wrong picture like most entries below —
  it is `wgpuCommandEncoderFinish` raising a validation error that wgpu-native turns into an
  unwinding Rust panic across the FFI boundary, which aborts the whole process
  (`gpu/particle_pipeline.zig`'s `render`; caught via `gpu/particle_render_tests.zig` crashing
  outright rather than failing an assertion).
- ⚠ **A `Transform` read straight out of the ECS is a LOCAL transform.** For most of this
  engine's life nothing was parented, so `world.getComponent(entity, Transform)` and "where
  the thing is" were the same value — and every read site was written that way. The moment a
  scene uses `parent`, each of those sites is silently wrong in its own direction: the mesh
  teleports to its local coordinates, the camera stops following, the sprite ignores the
  parent, the light points the wrong way, the picker selects empty space. There is no error
  and no warning. Read positions through `scene/world_matrices.zig` — the cached
  `self.world_matrices.worldOf(entity)` inside the renderer, the stateless
  `world_matrices.worldOf(world, entity)` everywhere else.
- ⚠ **Never grow a GPU buffer in the middle of the collect loop.** Growing releases the old
  buffer, so everything already written this frame is gone and the draws that referenced it
  read zeros — no validation error. Count first, size once, then upload (the instance,
  sprite, particle and joint buffers all do this now; the joint buffer did not, and the 9th
  skinned character silently collapsed the first 8).
- ⚠ **A released texture view can come back at the same address.** wgpu-native reuses
  the handle of a view it just freed for the next one it makes, so "rebind when the view
  pointer changed" misses a rebuild: the scene bind group keeps naming the DESTROYED
  texture and the next submit is a Rust panic across the FFI (`panicked at src\lib.rs`,
  exit code 9 — found by the IBL cache test switching an HDRI sky to a gradient).
  `ForwardPipeline.bindEnvironmentMaps` rebinds on the maps' build generation as well as the
  views. Anything that caches a bind group by view pointer has the same hole, and so has one that
  goes by a buffer: a face kept the weights of the frame before when a second one came in beside it,
  because the larger buffer lay where the smaller had. What is compared is held as long as the group
  (`wgpuBufferAddRef`, `morph_pass.Groups`), so nothing else can come to its address.
- ⚠ **Free a view only when nothing can name it any more.** The forward pipeline keeps the
  environment maps' views (not references) from one `bindEnvironmentMaps` to the next, and
  rebuilds the scene bind group from them whenever the sun's shadow map is resized or the
  light buffers grow. A background HDRI used to be uploaded first thing in the frame, which
  freed the old maps eighty lines before the bind: on the frame it landed together with a
  `shadow_quality` or cascade change, the bind group was built from released views and the
  editor died in wgpu-native (a Rust panic, `0xc0000409`). Maps change only inside
  `EnvironmentMaps.prepare`, whose answer is bound on the next line, and the maps it replaces
  live until the next `prepare` (`gpu/environment_land_tests.zig`).
  A bind group the frame already built keeps its textures alive by itself, so a texture it may
  name is released, never destroyed (`wgpuTextureDestroy` frees it under the group and the submit
  is fatal): the spot shadow placeholder, replaced inside the render after the reflection probes'
  groups were built around it, was destroyed and took the process down the frame a spot first cast.
- ⚠ **`std.math.clamp` launders a NaN into the upper bound.** It is `@max(lower, @min(val,
  upper))` and `@max`/`@min` return the non-NaN operand, so `clamp(NaN, 0, 1)` is **1**: a
  NaN `bloom` was full bloom, a NaN `vignette` a black frame edge. Test for finiteness
  *before* clamping (`activePostParams`'s `finite()`).
- ⚠ **`wgpuTextureDestroy` is not `wgpuTextureRelease`.** Destroy frees the GPU memory and
  leaves the handle's reference alive; a resize path that only destroys leaks one texture
  object per surface per size step (measured with `wgpuGenerateReport`: 205 live textures
  after 40 resizes where 5 is right). Release too, and drop bind groups before the views
  they hold.
- ⚠ **A `getPtr` into a `StringHashMapUnmanaged` is valid only until the next insert.** The
  values live in one array that moves on rehash; `resolveMaterial` held a base-colour texture
  across the emissive map's load — same map, one insert later. `AssetCache` boxes every
  cached value and the map holds only the box pointer, so a lookup lives until that entry is
  invalidated (`ensureUnusedCapacity` would only have postponed the move to the next
  unbounded insert).
- ⚠ **`zm.orthographicRh(w, h, near, far)` wants positive distances.** In a right-handed
  light space the visible z values are *negative*, so handing the raw view-space z bounds
  straight in produces NDC depths well past 1 — the rasteriser then clips every caster, the
  depth map keeps its 1.0 clear, and every receiver reads "lit". **This was the bug that
  made shadows invisible for the whole life of the world renderer**, and it is silent:
  there is no validation error, no acne, no artefact, just a scene that looks unlit-flat.
  `shadow_system_tests.zig` asserts the projected depths land inside [0, 1].
- ⚠ **The cascade must be fitted to the camera that is rendering.** `world_renderer` used
  to pass its module-level `z_near` / `z_far` (0.1 / 100) into the fit while the camera
  actually projected with the `Camera` component's own near/far (0.1 / 1000 in the sandbox
  template), so the reconstructed "frustum corners" were not the frustum. Depths now come
  from the camera's own `view_proj`, which also makes the fit projection-agnostic
  (orthographic cameras work without a special case).
- ⚠ **A `var<workgroup>` starts with whatever the last group left in it.** WebGPU says it starts at
  zero, and a browser sees to it; wgpu-native does not. One graphics card happened to hand it over
  clean, Mesa's software driver did not, and there nothing was hidden behind anything, with every
  picture right. Write it first and put a `workgroupBarrier()` before the first use
  (`kept_hide.wgsl`'s `hide`).
- ⚠ **A depth bias of a few steps is not enough for a face seen nearly edge on.** Its depth changes
  so much from one pixel to the next that a driver which works it out from a corner of the picture
  rounds those steps away, and the face then loses to its own depth: a pixel of wall was missing.
  Give it a slope scale too (`depth_pyramid.zig`'s `pixels_back`).
- ⚠ **Matrices upload untransposed.** zmath is row-major with row vectors (`p * M`); that
  memory layout is exactly what WGSL reads as a column-major `mat4x4` used as `M * p`. See
  `math.matToColMajor` — transposing here would only be right for a `p * M` shader.
- ⚠ **`WGPUBindGroupLayoutEntry` must be zeroed except for the part in use.** The
  `*_Undefined` enum values are `1`, not `0`, so a partially-initialised entry reads as a
  buffer *and* a texture *and* a sampler binding. `bindGroupLayoutEntry` in
  `forward_pipeline.zig` zeroes the struct first.
- ⚠ **A layered texture's default view is not a layered view.** A bind group layout that
  declares `2DArray` / `CubeArray` needs a view created with that `dimension` and an
  explicit `arrayLayerCount`; `wgpuTextureCreateView(texture, null)` gives a 2D view of
  layer 0 and the bind group fails.
- ⚠ **Judging a render by eye is not verification.** Every visual claim here is backed by a
  numeric probe: `gpu/shadow_render_tests.zig` and `gpu/material_render_tests.zig` project
  world points through the same view-projection the renderer uses and compare 3×3 luma/RGB
  patches, so the assertions survive a camera tweak instead of silently measuring the wrong
  pixel. The first shadow attempt put the probe camera on the shadow's own axis and measured
  the *cube* — the tests only became meaningful once the probe's pixel was checked against a
  picture. The material tests found their own version of this: a hand-picked margin
  (`readings[1] < readings[0] - 40.0`) that looked safe on paper landed exactly on the real
  GPU's actual delta (40.0 vs 40.0) and failed — the fix was to run it, read the true number,
  and set the margin below *that*, not to trust an estimate.
- ⚠ **A texture bound in the wrong colour space silently corrupts every value.** A
  metallic-roughness or normal map is numbers, not colour; uploading it `RGBA8UnormSrgb` (the
  base-colour format) makes the hardware gamma-decode on sample, which is a no-op for the
  colour-adjacent midtones but visibly wrong at the extremes — a hard 0.0/1.0 metallic edge
  survives, a 0.5 roughness does not. There is no error, no warning, nothing to flag it; the
  render just looks subtly wrong. `assets/texture.zig`'s `ColorSpace` enum and
  `assets/cache.zig`'s two texture maps (`texture()` sRGB, `linearTexture()` linear) exist
  specifically so a slot's colour space is a type-level choice at the call site, not a
  parameter that can default to the wrong thing.
- ⚠ **`dpdx`/`dpdy` cannot go inside a branch that depends on per-instance data.** WGSL's
  `derivative_uniformity` analysis needs the compiler to prove every invocation in a quad
  takes the branch together; whether a normal map is bound varies per draw, which the
  compiler cannot prove uniform even though every pixel *of one draw* agrees. `pbr.wgsl`
  computes the derivatives unconditionally in `fs_main` and only branches on what to *do*
  with them inside `bend_normal`'s caller — moving the `dpdx` calls into the `if
  (normal_scale > 0.0)` block is a compile error, not a runtime one, so it fails loud rather
  than silently misrendering.
- ⚠ **A `BindGroupLayoutEntry`'s `hasDynamicOffset` was silently dropped for every storage
  binding.** `forward_pipeline.zig`'s `bindGroupLayoutEntry` helper hardcoded
  `.hasDynamicOffset = @intFromBool(false)` in the `.storage` case instead of reading it off
  the caller's own `wgpu.WGPUBufferBindingLayout` payload — harmless for the three existing
  storage bindings (lights, cluster indices, cluster offsets), which never wanted a dynamic
  offset anyway and already passed `false` explicitly, but it silently defeated the new joint
  buffer's per-draw offset. The failure is loud, at least: wgpu's own validation panics at
  `wgpuCommandEncoderFinish` ("BindGroup … expects 0 dynamic offset. However 1 … were
  provided") the first time `setBindGroup` is called with a non-null offset against a layout
  that does not declare one.
- ⚠ **A translate-c'd `WGPUFilterMode_*` constant is `c_int`; the descriptor field it fills is
  `c_uint`.** A *direct* struct-literal assignment (`.magFilter = wgpu.WGPUFilterMode_Linear`)
  compiles because the reference is comptime-known and Zig checks the *value* against the
  target type; routing the same constant through a runtime `switch` (`createSampler`'s `filter`
  parameter picking between `linear`/`nearest`) loses that comptime-known-ness — the switch's
  result type is `c_int` again, and Zig refuses the implicit `c_int → c_uint` narrowing for a
  genuinely runtime value (`error: expected type 'c_uint', found 'c_int'`, "unsigned 32-bit int
  cannot represent all possible signed 32-bit values"). Fix: `@intCast` each branch into an
  explicitly `c_uint`-typed `const` (`assets/texture.zig`'s `createSampler`).
- ⚠ **An Apple GPU can draw a pixel that two `discard`s in a row threw away**, black and with its
  depth, with no error from anybody. `pbr_layers.wgsl` had two (the alpha cut-out, then the fade).
  They did what they should until the air was laid over the surface after them; then a varnished
  model that faded between two detail levels had 600 black pixels on an M5. One `discard` that asks
  both is right on every card (`detail_render_tests.zig`, "the levels of a varnished model share the
  pixels too"). No other GPU shows it, so run a change to a shader that throws pixels away on a Mac.
- ⚠ **Slopes and branches: an Apple GPU can read a picture from a far too small copy**, a grey dot,
  also with `textureSampleGrad`, which is told its slopes. The driver works a slope (`dpdx`, `dpdy`
  and what is made of them) out inside the branch that uses it, where the pixels beside it may be
  missing. On an M5 this happens when every use of the slope lies in ONE branch on the pixel, that
  branch reads a picture, and the slopes are not simply those of the coordinate it reads. An early
  `return` is such a branch for all that comes after it: the effects' `shade` ended where nothing was
  left of a puff, and grey dots lay along the foot of the smoke. It is right when the slope is used
  outside the branch as well, in two branches or in a loop, after a `discard`, and when it is no
  derivative (`decals_lit.wgsl` works its own out from the depths). `||` in the condition and
  `select` over the slopes do not mend it. So read first and end after, or branch on what is the same
  all over the triangle. No scan of the text can tell the one from the other: the pictures do, on a
  Mac and on no other GPU. `effects_ball_tests.zig` holds it for effects,
  `small_copies_render_tests.zig` for every kind of surface, `height_ground_tests.zig` for the ground;
  a new way to read a picture on a surface gets its line there.
- ⚠ **Direct3D 12's FXC refuses WGSL that every other backend takes.** On Direct3D 12 wgpu
  compiles each pipeline's HLSL with FXC (`d3dcompiler_47`) on a machine without
  `dxcompiler.dll`, and a pipeline FXC refuses is an uncaptured error that ends the process.
  Two `discard`s in a row after a texture sample made it answer "internal error: argument
  pulled into unrelated predicate", so `pbr.wgsl`'s `shade_maps` tests the alpha cut-out and
  the occluder fade and throws the pixel away with ONE `discard`. Keep a pixel shader to one
  `discard` per path. It refuses `shade_maps` (so `pbr_lighting`) and `shade_toon` inside a
  `switch`, and a `switch` that calls functions with a `switch` of their own ("no storage type for
  block output"): an `if` in its place compiles. And each call that goes over the lights costs
  it time: a custom shader with six took 50 s. It puts a function in at every place that calls it, also where no pixel
  can ever come by, an `if` on a constant included, and drops that only afterwards: what a shader never does must not
  stand in its text, and what it does four times is one call in a loop. `sun_asks_tests.zig` counts the soft sun's rays.
  Water that lit both sides of its surface and asked the sun for its bed the way a surface does took over twenty times as long as a
  lit surface; with one `water_lit` and `water_sun_at`, one comparison, it takes less than twice as long. So a file of your own
  water calls `water_shaded` or `water_lit` once.
  Five test files build every pipeline on a Direct3D 12 device that compiles with FXC (Windows only;
  WARP will do; `gpu/d3d12_fxc_fixture.zig`), so that the nightly run shares them out between its
  jobs. `gpu/d3d12_fxc_lit_tests.zig` has every lit variant, `d3d12_fxc_surface_tests.zig` the layers
  and parts of a surface, custom materials and decals, `d3d12_fxc_water_tests.zig` the water
  at every picture quality, `d3d12_fxc_fur_tests.zig` the fur. `d3d12_fxc_frame_tests.zig` has the
  passes a frame builds on first use, everything an effect is drawn with (`effects_ahead.Needs`, kind
  by kind), one frame with an outline, a crowd and GPU particles, each view of what a picture costs
  over one of everything there is to draw, a few frames of kept draws with some hidden, bounced light,
  what falls and the lit air. To see what a change to one shader costs that compiler, run its file by name.
- ⚠ **FXC can also get a shader wrong without a word.** With a ray and a `return` for each kind of
  light in `trace_lit`, path-traced pictures were black on Direct3D 12 or never done, and right with
  its newer compiler and everywhere else. One ray and one way out mended it. Only a picture tells:
  after a change to `shaders/trace_scene.wgsl` or `path_tracer.wgsl` run `path_tracer_tests` on
  Windows with `ZIGAME_ADAPTER=software ZIGAME_BACKEND=d3d12`.
  What a function hands back as a structure from more than one place that compiler may lose, and give
  what nobody has set. `gpu/wgsl_tests.zig` holds all functions of the light to one way out.
  And it may leave a branch out: in a large program it took it that a number held to 0 and 1 (`saturate`) is never quite 0 or 1, so with
  `probe_within(…) < 1.0` as the question every place was past the last grid. No picture tells that, only a count of who came by, as in
  `light_picture_tests.zig`. Ask the number that isn't held to them (`probe_left`).
- ⚠ **Windows' software driver runs some large shaders wrongly** (WARP: where a computer has no graphics driver, and on GitHub's machines).
  `cs_probe_far` never came to its end there in about one of five starts of a program, and where it did, the picture could differ from
  start to start. With a limit on every loop of every shader the program hung more often, with that pass left out too: that came from the
  limit in the drawing shaders. And the pass's counters held numbers that nothing had written, though FXC makes the same sound program of
  it every time. One thread, one invocation a group, direct dispatches and Microsoft's newest version of the driver changed nothing; leaving
  out a part that never runs did. What counts seems to be how many registers FXC gives the program (`dcl_temps` in its listing): no version of
  it with 73 or fewer hung in 45 starts, and each with 82 or more did. It has 87, and any change to it moves that. So the driver gets none of
  those rays (`light_picture.findsFar`), as it gets no surface with everything at once (`surface_pipeline.isDrawnFlat`). A hang or a wrong
  picture that only this driver has says nothing about a graphics card. One has been tried through Direct3D 12, an NVIDIA RTX 4080 SUPER:
  it ran these rays right, in an earlier state of their shader and with a limit on every loop, which none of them reached.
- ⚠ **Windows' software driver may never come to the end of a pixel of the surface shader as it is now.** Since that works out all
  that a light says before it looks up its shadow (→ "What a lit pixel costs"), 27 of 670 starts of a program stood still there within
  its first frames with light that bounces, all in the same program for pixels and on every kind of processor, and three more ended
  with a fault. With the order before that none of 311 did. Nothing in the text says why, and the picture is the same. So that
  driver alone is given the older order (`gpu/software_surface.zig`), and no lean pipelines: `shaders/pbr_software.diff` is the way
  there from `pbr.wgsl`, as `git diff` writes it, and is carried out as a module is made. What a device was made on decides it
  (`adapter_class.madeOn`, said before the first renderer) and not what a test says it draws on (`note`); a renderer of a test that was
  begun before that, or on another driver, gives an error in place of a frame. Whoever changes a line of `pbr.wgsl` that stands in the
  diff changes it in both: `software_surface_tests` fails until they fit again. Only many starts tell whether the driver comes to the end
  of a new form: one in twenty-five is what you look for, so a hundred without one is the least.
- ⚠ **Windows' software driver can't draw a large shader of water one sees into.** The picture is there without the water, the frame never
  ends, or the program is gone (a segmentation fault in `d3d10warp.dll`), now this and now that. What counts here is how many instructions
  FXC makes of it (`D3DDisassemble` calls them slots): four forms with 7,246 to 8,606 were right in every round, and those from 8,608 on
  were not, with 51 or 52 registers all of them. So one more line in any function of it can take it over, and a soft sun (about 1,700) or
  light that bounces (about 1,050) does. Version 10.0.26100 of the driver does that, which Windows Server 2025 has; Microsoft's newest,
  1.0.23, draws the larger ones too. So Windows' software driver gets the smallest whatever the frame asks for, and under a hard sun
  (`water_pipeline.Look`): 7,995, or 8,574 with light that bounces, which is close. `water_detail_render_tests.zig` draws it under both suns and in both lights.
  A page whose browser draws in software gets the same: it learns that much and not whose driver it is.
- ⚠ **Metal has no sum of a structure's whole `vec3<i32>`.** Such a field lies packed in its
  structure, wgpu writes `+`, `-` and `*` with it as ones of `as_type<uint3>`, and Metal's compiler
  refuses that ("as_type cast … of different size"): the pipeline is missing on every Mac and right
  everywhere else. Take it lane by lane (`pair.number.x + 1`). `gpu/shader_write_scan_tests.zig`
  fails on such a line on any machine.
- ⚠ **A browser has no plain read of an atomic.** wgpu's compiler takes `found.rays` for `atomicLoad(&found.rays)`. Chrome's refuses the
  whole shader for it, and every pass in that file is missing in a game on the web. The same test fails on such a line. `web-check` compiles
  no shader: `node tools/web/check.mjs` does.
- ⚠ **Windows' software driver got the sun's shadow wrong as well.** `tent_axis` returned its structure from two places, and once the
  edge of a shadow was read twice, everything a soft sun shone on was black or random on Direct3D 12, and right everywhere
  else. One way out mended it, and its pipelines compile sooner. It came back when `sun_meets_look`, `sun_meets_soft`
  and `sun_cascades` did the same: a landscape under a soft sun was black in the open and partly lit in a closed room, and a game's own
  shader that asks for another place than it draws never ended. What such a function gives then depends on what was drawn before, so
  a picture drawn first can be right. Many other functions do it and are right. `sun_asks_tests.zig` holds the sun's to one way out.
  That was no cure where a game's own shader asks a soft sun about two places, as water does, or three times about its own: all of it was
  black, or lit in the shade too, and some never ended. Where light bounces (`bounced_light`) two questions were too many already,
  and in a `Weather` the film of water over the shader's colour is one of them. So a shader that asks about another place or more
  than once has none of the rays there (`sun_asks.most_with_rays`).
  It is that driver, and not what FXC makes: another one for Direct3D 12 (vkd3d-proton, on Mesa's software Vulkan) drew the same code
  right, a landscape with light that bounces and a shader that asks twice, in a `Weather` too. The one graphics card that has been tried,
  an NVIDIA RTX 4080 SUPER, drew them right as well, and water, with an earlier state of these shaders and a limit on every loop.
  Only a picture tells: after a change to how the sun's map is read run `sun_meets_render_tests` on Windows; WARP will do.
- ⚠ **A loop in a shader has a most of its own.** A shader that doesn't end stops everything the card draws until
  its driver restarts it, and a count out of a buffer is only as good as what filled it. So bound it where it is used:
  `min(u32(veils.count.x), MOST_VEILS)`, or by `arrayLength` of what it runs over. `gpu/shader_loop_scan_tests.zig`
  fails on a loop of the effects without one.
- ⚠ **Vulkan waits for a time stamp that nobody wrote, for ever.** A pass whose work was dropped has none, and asking
  for them hangs the card until its driver restarts it. A frame's stamps are only asked for when all its timed passes
  were submitted (`passes.arrived`).

## Runtime camera, animation, particles, and tilemap APIs

- **Camera projection, picking, and shake (`zigame.camera.*`)**:
  - `zigame.camera.world_to_screen(pos)` projects a world point through the active camera into physical viewport pixels (`{ x, y, on_screen, distance }` or `nil`).
  - `zigame.camera.screen_to_ray(x, y)` unprojects a screen pixel into `{ origin, direction }` for both perspective and orthographic cameras.
  - `zigame.camera.viewport_size()` returns `{ width, height }`.
  - `zigame.camera.shake(intensity [, duration [, entity]])` triggers deterministic damped presentation shake on the active (or specified) `Camera` (`CameraComponent.shakeOffset`). A NaN or infinite intensity or duration is ignored.
- **Animation queries, completion, and `BoneAttachment` (`zigame.animation.*`)**:
  - Non-looping clips clamp at clip duration and fire `"animation_finished"` (`{ entity, clip }`, and `layer` for a layer's) on `session.bus` and `zigame.on`. Outgoing crossfades step using captured `from_speed` and `from_loop`.
  - `BoneAttachment` (`target`, `bone`, `offset`, `follow_rotation`, `enabled`) snaps an entity's transform to a named skeleton bone after animation updates each tick. A `target` that is the entity itself or sits under it is skipped: following it would chase its own bone and drift every tick.
  - `zigame.animation.duration(entity [, clip])`, `clips(entity)`, `bones(entity)`, `is_finished(entity [, layer])`, `layer(entity, layer)` and `bone_transform(entity, bone_name)` expose skeletal playback and bone poses to Lua (and read-only console `animation.*`); `set_layer(entity, layer, fields)` changes a layer of `AnimationLayers`.
- **Particles (`zigame.particles.*`)**:
  - `burst(entity)`, `burst_at(entity, pos [, count])`, `clear(entity)`, and `count(entity)` work on CPU pools and forward burst/clear sequence counters (`gpu_burst_seq`, `gpu_clear_seq`) and `local_space` to GPU compute emitters.
- **Tilemap runtime edits and live auto-tiling (`zigame.tilemap.*`)**:
  - `zigame.tilemap.get(entity, col, row)`, `set(entity, col, row, tile)`, `world_to_cell(entity, pos)`, and `cell_to_world(entity, col, row)` read and mutate tiles via the hidden POD `TilePatch` component (snapshot/rollback safe), bumping `Tilemap.edit_revision` so both `WorldRenderer` (with live 4-bit `auto_tile` bitmask evaluation) and Jolt/Box2D tile colliders rebuild immediately. `world_to_cell` answers nil for a point no cell holds (huge, infinite or NaN).
- **Pause freezing**: when a `pauses_world` screen is shown, `Session.tickSystems` pauses `Animator`, `ParticleEmitter`, `Spinner`, `Session.elapsed`, and world audio buses (`AudioEngine.setWorldPaused(true)`) while keeping UI audio active.
- **Mouse input & cursor control**: `ActionMap` bypasses analog `dead_zone` for `mousedx`/`mousedy`; both standalone and editor preview forward `mousedx`, `mousedy`, and `MouseWheel`. Scripts read `zigame.input.mouse_pos()`, `mouse_delta()`, `mouse_wheel()`, and control capture/visibility via `set_cursor_locked(bool)` and `set_cursor_visible(bool)` (auto-released while a capturing screen is up).
