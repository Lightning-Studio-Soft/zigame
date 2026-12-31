const std = @import("std");
const builtin = @import("builtin");

// ─── The engine's version ────────────────────────────────────
// Written once, in src/version.zig, which every reader in the engine imports.
// build.zig.zon keeps a copy of its own because ZON cannot import a Zig file,
// so the build refuses to configure while the two differ — a release bump
// that forgets one of them never produces a binary.
const engine_version = @import("src/version.zig");
// Which shards a `-Dtest-part` runs: the same split the test runner reads.
const test_shard = @import("tools/test_runner/shard.zig");
const test_environment = @import("tools/test_runner/environment.zig");
comptime {
    const manifest_version = @import("build.zig.zon").version;
    if (!std.mem.eql(u8, manifest_version, engine_version.engine)) @compileError(
        "build.zig.zon's .version \"" ++ manifest_version ++ "\" is not src/version.zig's \"" ++
            engine_version.engine ++ "\": the engine's version is written in both (DECISIONS D29)",
    );
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ─── Feature options ─────────────────────────────────────────────────────
    // Games don't set these manually — the build system picks defaults.
    // Override with: zig build -Dgpu=false -Dprocgen=false
    const enable_gpu = b.option(bool, "gpu", "Enable GPU rendering (requires wgpu + SDL3)") orelse true;
    const enable_procgen = b.option(bool, "procgen", "Enable procedural generation") orelse true;
    const game_path = b.option([]const u8, "game", "Path to game source directory") orelse "game";
    // A probe is a probe only if it compiles one test: a root over the editor
    // pulls in the whole suite (1,500 tests, eight minutes), and the filter has
    // to be on the COMPILE line because the test runner has no runtime one.
    // Given more than once, a test runs when its name contains any of the words
    // (CI runs a shard of the core tier as one list: docs/TESTING.md -> "CI").
    const test_filters: []const []const u8 = b.option([]const []const u8, "test-filter", "Only build and run tests whose name contains this; give it again for more words (`test`, `test:core`, `test:all`)") orelse &.{};
    // Stock Zig compiles Debug code for Windows with LLVM. Its own x86_64 backend compiles it
    // faster, but only a Zig whose COFF linker writes unwind tables and debug info links our
    // tree with it: zigame-zig, which tools/zig takes for such a build when it is installed
    // (docs/COMMANDS.md -> "Build, test and the toolchain").
    const own_zig = std.mem.find(u8, builtin.zig_version_string, ".zigame.") != null;
    const zig_backend = b.option(ZigBackend, "zig-backend", "What compiles a Windows Debug build's Zig code: `self`, Zig's own x86_64 backend, which needs zigame-zig (the default with it), or `llvm` (the default with stock Zig) (docs/COMMANDS.md)") orelse if (own_zig) ZigBackend.self else ZigBackend.llvm;
    const use_llvm: ?bool = if (zig_backend == .self and optimize == .debug and target.result.os.tag == .windows) false else null;
    // The core and full test binaries each run as several processes at once,
    // every one with a share of the tests and a world of its own
    // (docs/TESTING.md -> "Shards").
    const sharding = Sharding.fromOptions(b, test_filters);
    const planned = b.option(bool, "test-planned", "The -Dtest-filter words are those of `tools/graph plan`, which found a test for each: one that this system does not build is no mistake (what CI's own runs pass)") orelse false;
    // The Tracy profiler (docs/TESTING.md): compiles its client from a
    // Tracy checkout (`-Dtracy-src`, never vendored, never fetched) into the
    // `zigame` executable and turns `src/util/trace.zig`'s zones on. Off, the
    // zones are nothing at all.
    const enable_tracy = b.option(bool, "tracy", "Build the Tracy profiler client into zigame (zones in the tick and the render; free when off; needs -Dtracy-src)") orelse false;
    // What the release workflow builds (docs/PACKAGING.md -> "Engines kept side by side"):
    // a release starts the version a project names, a development build opens everything itself.
    const released = b.option(bool, "release", "This is a released zigame: it starts the version a project names (release.yml passes it; a build without it opens every project itself)") orelse false;
    // What players get is stock Zig's work alone, whoever asks: the web step below refuses it too.
    if (own_zig and (released or optimize != .debug))
        std.process.fatal("this is zigame-zig {s}, which builds Debug programs for our own work only: run a release build through tools/zig, with ZIG_PINNED unset", .{builtin.zig_version_string});
    // A release is for every PC of its kind, and a build with neither -Dtarget nor -Dcpu is for the
    // CPU it is built on: one made where there is AVX-512 stops at once where there is none.
    if (released and !std.Target.Cpu.baseline(target.result.cpu.arch, target.result.os).features.isSuperSetOf(target.result.cpu.features))
        std.process.fatal("-Drelease=true is for every PC, and this build is for {s} only: pass -Dcpu=baseline (on a Mac, build on an M1)", .{target.result.cpu.model.name});
    const tracy_src = b.option([]const u8, "tracy-src", "A checkout of wolfpld/tracy (v0.11.1) whose public/TracyClient.cpp -Dtracy=true compiles");

    // ─── External dependencies ───────────────────────────────────────────────
    // zmath is vendored (vendor/zmath). Everything GPU/platform/UI comes through the
    // dvui-ds design system, which wires SDL3 + dvui + the wgpu renderer exactly once
    // and re-exports the wired modules (`dvui`, `sdl3`, `wgpu`, `dvui_ds`,
    // `dvui_sdl3_backend`). Never build a second dvui instance here: it would carry no
    // platform backend and no renderer.
    const zmath = b.dependency("zmath", .{});
    const ds_dep: ?*std.Build.Dependency = if (enable_gpu)
        (b.lazyDependency("dvui_ds", .{ .target = target, .optimize = optimize }) orelse return)
    else
        null;
    // The design system's own dependencies fetch lazily (the wgpu-native archive for
    // the target, freetype). On a cold cache their build scripts return
    // error.LazyDependencyNeeded before registering modules and the build runner
    // fetches + re-runs configure; asking for the modules now would panic.
    if (b.graph.needed_lazy_dependencies.count() != 0) return;
    const gpu: ?GpuModules = if (ds_dep) |dep| .{
        .wgpu = dep.module("wgpu"),
        .sdl3 = dep.module("sdl3"),
        .dvui = dep.module("dvui"),
        .dvui_ds = dep.module("dvui_ds"),
    } else null;

    // ─── Core dependencies: zmath + Lua ─────────────────────────────────────
    // Lua 5.4 (the behaviour layer) is compiled from C source by Zig
    // itself, so the core module still needs no prebuilt or system library and the
    // fast `zig build test` covers scripting too. `.lang = .lua54` is mandatory:
    // the package defaults to 5.5. `docs/SCRIPTING.md` is embedded so a project's
    // generated agent guide can ship the Lua reference next to it.
    const zlua = b.dependency("zlua", .{ .target = target, .optimize = optimize, .lang = .lua54 });
    patchZlua(b, zlua); // zigame's Lua patch: the budget counted in Lua's loop (vendor/lua/PORTING.md)

    // ─── Physics: Jolt (3D) and Box2D (2D) ──────────────────────────────────
    // the rule. Both compile from C/C++ source for every target, so — like
    // Lua — they need no prebuilt library and the fast `zig build test` covers
    // physics. `zphysics` is vendored (vendor/zphysics/PORTING.md: upstream stops
    // at Zig 0.15); `box2d` is upstream, unmodified, by URL.
    //
    // Jolt runs with `enable_cross_platform_determinism` (the package default):
    // the same scene steps to the same floats on every platform, so a physics
    // test can assert exact positions.
    //
    // Box2D is compiled but not selected: `src/physics/box2d_world.zig` is a
    // skeleton behind the same interface, and building it here is what keeps it
    // honest in CI (`zig build test`).
    const zphysics = b.dependency("zphysics", .{ .target = target, .optimize = optimize });
    const box2d = b.dependency("box2d", .{ .target = target, .optimize = optimize });

    // ─── Audio: miniaudio (+ stb_vorbis for OGG) ────────────────────────────
    // Vendored as plain C (vendor/miniaudio/README.md), compiled
    // here for whatever target Zig is building — so, like Lua and physics, audio
    // stays in the core layer and `zig build test` covers it with no device.
    const audio = audioModules(b, target, optimize, &.{});

    // The fuzz seed corpus lives in `tests/fuzz/`, outside `src/`, so it is
    // its own module (a module embeds only files under its own folder), and
    // its folder is handed over as a path so a test can find a seed file the
    // list forgot (docs/TESTING.md -> "Fuzzing").
    const fuzz_paths = b.addOptions();
    fuzz_paths.addOptionPath("corpus_file", b.path("tests/fuzz/corpus.zig"));

    // The games older versions made, replayed by `src/ops/museum_tests.zig`
    // (docs/TESTING.md -> "The museum"): the list, and where the folder is.
    const museum_paths = b.addOptions();
    museum_paths.addOptionPath("games_file", b.path("tests/museum/museum.zig"));

    // Native code: a project's `src/` is compiled by the Zig
    // this engine was built with, and on a developer's machine that is the
    // compiler running this build — the third place `src/native/compiler.zig`
    // looks, after ZIGAME_ZIG and `zig/` beside zigame.
    const native_build = b.addOptions();
    native_build.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    const steam = b.option(bool, "steam", "Allow trusted desktop games to use a separately supplied Steam runtime") orelse false;
    native_build.addOption(bool, "steam", steam);

    const shader_files = b.option(bool, "shader-files", "Work on the engine's shaders: zigame uses the files of the folder ZIGAME_SHADERS names wherever they differ from the ones built in, so an edit needs no new build (docs/RENDERING.md -> \"Shaders from disk\"). Not for a release") orelse false;
    if (shader_files and released) std.debug.panic("-Dshader-files is for working on the engine: a release has the shaders it was built with", .{});
    const shader_build = b.addOptions();
    shader_build.addOption([]const []const u8, "names", if (shader_files) shaderNames(b) else &.{});

    const core_deps = CoreDeps{
        .zmath = zmath.module("root"),
        .zlua = zlua.module("zlua"),
        .zphysics = zphysics.module("root"),
        .joltc = zphysics.artifact("joltc"),
        .box2d = box2dModule(b, box2d),
        .miniaudio = audio.translated,
        .miniaudio_lib = audio.library,
        .scripting_reference = b.path("docs/SCRIPTING.md"),
        .testing_reference = b.path("docs/TESTING.md"),
        .project_format_doc = b.path("docs/PROJECT_FORMAT.md"),
        .docs_bundle = docsBundle(b),
        .third_party_notices = b.path("THIRD_PARTY_NOTICES.md"),
        .engine_license = b.path("LICENSE"),
        .web_page = b.path("web/page.zig"),
        .bundled_fonts = b.path("assets/fonts/bundled.zig"),
        .fuzz_corpus = b.path("tests/fuzz/corpus.zig"),
        .fuzz_paths = fuzz_paths,
        .museum = b.path("tests/museum/museum.zig"),
        .museum_paths = museum_paths,
        .native_guard = b.path("src/native/guard.c"),
        .native_build = native_build,
        .shader_build = shader_build,
    };

    // ─── Core module (no prebuilt C deps; Lua from source) ──────────────────
    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_deps.addTo(core_mod);

    // ─── Scene module (no C deps) ───────────────────────────────────────────
    const scene_mod = b.createModule(.{
        .root_source_file = b.path("src/scene_mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    scene_mod.addImport("zmath", zmath.module("root"));

    // ─── Full engine module (all features) ──────────────────────────────────
    // Exported as `zigame` (`addModule`), so a program outside this repo that
    // depends on it by path imports the engine as a library — CharLab's app
    // (`~/dev/charlab/app`, its ADR 0002: "Own app ... move code from zigame
    // into shared libraries as needed ... Never duplicate").
    const engine_mod = b.addModule("zigame", .{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_deps.addTo(engine_mod);
    if (gpu) |g| g.addTo(engine_mod);

    // ─── Engine static library ──────────────────────────────────────────────
    const engine_lib = b.addLibrary(.{
        .name = "zigame",
        .root_module = engine_mod,
        .linkage = .static,
    });
    b.installArtifact(engine_lib);

    // ─── The `zigame` executable (src/main.zig: CLI, editor, MCP host) ──────
    // Named `zigame`, not `game`: Windows auto-registers a binary called game.exe as a
    // game and applies Auto HDR to its window (verified 2026-09-02: the same binary
    // renders exact colours under any other name). One binary per
    // docs/ARCHITECTURE.md "Target layout".
    // Kept for `perf-check`, which benches this very executable.
    var zigame_artifact: ?*std.Build.Step.Compile = null;
    if (gpu) |g| {
        const zigame_mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        core_deps.addTo(zigame_mod);
        g.addTo(zigame_mod);
        // FBX and OBJ are read by the import doors alone (vendor/ufbx/PORTING.md).
        ufbxModules(b, target, optimize).addTo(zigame_mod);
        // `src/main.zig` reads this to set `zigame_tracy`, which is what turns
        // `util/trace.zig` on for this one binary.
        const trace_options = b.addOptions();
        trace_options.addOption(bool, "tracy", enable_tracy);
        zigame_mod.addOptions("trace_options", trace_options);
        // `src/main.zig` reads this to set `zigame_released` (`package/engine_store_start.zig`).
        const release_options = b.addOptions();
        release_options.addOption(bool, "released", released);
        zigame_mod.addOptions("release_options", release_options);
        if (enable_tracy) linkTracy(b, zigame_mod, target, tracy_src);

        const zigame_exe = b.addExecutable(.{
            .name = "zigame",
            .root_module = zigame_mod,
            .use_llvm = use_llvm,
        });
        b.installArtifact(zigame_exe);
        b.step("zigame", "Build the zigame binary alone, without the game template: half the time and memory of a plain build").dependOn(&b.addInstallArtifact(zigame_exe, .{}).step);
        zigame_artifact = zigame_exe;
        // `check`: nothing asks this one for its binary, so the compiler stops after its errors.
        // CI asks a pull request for it for Windows, from Linux (docs/TESTING.md -> "CI").
        b.step("check", "Compile zigame as far as the compiler's errors go, and make no binary: with -Dtarget=x86_64-windows-gnu, the Windows check a machine without Windows can make")
            .dependOn(&b.addExecutable(.{ .name = "zigame", .root_module = zigame_mod, .use_llvm = use_llvm }).step);

        // `zig build run -- <args>` runs the CLI; with no args it opens the editor on
        // the current directory when it is a project (Zig master: `b.args` is gone,
        // passthru args go through the run step).
        const run_cmd = b.addRunArtifact(zigame_exe);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
        const run_step = b.step("run", "Build and run zigame (the editor when the cwd is a project)");
        run_step.dependOn(&run_cmd.step);
    }

    // ─── Game template (game/game.zig, or -Dgame=<path>) ────────────────────
    // A user game imports the engine as "zigame"; building it keeps the template
    // honest. It runs inside the editor on the project in the current directory.
    const game_root = b.path(b.fmt("{s}/game.zig", .{game_path}));
    const game_mod = b.createModule(.{
        .root_source_file = game_root,
        .target = target,
        .optimize = optimize,
        .link_libc = if (enable_gpu) true else null,
    });
    game_mod.addImport("zigame", engine_mod);
    game_mod.addImport("zmath", zmath.module("root"));
    if (gpu) |g| g.addTo(game_mod);
    const game_exe = b.addExecutable(.{
        .name = "game-template",
        .root_module = game_mod,
        .use_llvm = use_llvm,
    });
    // It runs in the editor, whose renderer `-Dgpu=false` leaves out: that build
    // installs `zigame-server` instead (`serverBuild`).
    if (enable_gpu) {
        b.installArtifact(game_exe);
        b.step("game-template", "Build the game template alone, the program a game's own code is compiled into").dependOn(&b.addInstallArtifact(game_exe, .{}).step);
    }

    // ─── MCP stub server (dev / interop testing; owned by src/mcp) ─────────────
    // Serves the ops contract over a stub implementation so MCP clients (Claude
    // Code, curl) can be exercised without a project or a GPU.
    {
        const stub_mod = b.createModule(.{
            .root_source_file = b.path("src/mcp/stub_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = if (enable_gpu) true else null,
        });
        stub_mod.addImport("zigame", engine_mod);
        const stub_exe = b.addExecutable(.{ .name = "mcp-stub", .root_module = stub_mod });
        const stub_run = b.addRunArtifact(stub_exe);
        stub_run.addPassthruArgs();
        const stub_step = b.step("mcp-stub", "Run the MCP stub server (dev)");
        stub_step.dependOn(&stub_run.step);
    }

    // ─── Sample assets (dev): `zig build fixtures -- <dir>` ─────────────────
    // Writes the glTF/GLB/PNG fixtures the asset tests use, for trying imports
    // in a project by hand. Core module only, so it needs no GPU deps.
    var fixtures_artifact: ?*std.Build.Step.Compile = null;
    {
        const fixtures_mod = b.createModule(.{
            .root_source_file = b.path("src/assets/fixtures_main.zig"),
            .target = target,
            .optimize = optimize,
        });
        fixtures_mod.addImport("zigame_core", core_mod);
        const fixtures_exe = b.addExecutable(.{ .name = "zigame-fixtures", .root_module = fixtures_mod });
        fixtures_artifact = fixtures_exe;
        const fixtures_run = b.addRunArtifact(fixtures_exe);
        fixtures_run.addPassthruArgs();
        const fixtures_step = b.step("fixtures", "Write the sample assets (cube.glb, checker.png, ...) into a directory (dev)");
        fixtures_step.dependOn(&fixtures_run.step);
    }

    // ─── Agent probe (dev): `zig build agent-probe -- chat|approve|interrupt|question`
    // Drives the real Claude Code CLI through the ClaudeHost adapter and records
    // the protocol. Costs API money per run.
    {
        const probe_mod = b.createModule(.{
            .root_source_file = b.path("src/agent/probe_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = if (enable_gpu) true else null,
        });
        probe_mod.addImport("zigame", engine_mod);
        const probe_exe = b.addExecutable(.{ .name = "agent-probe", .root_module = probe_mod });
        const probe_run = b.addRunArtifact(probe_exe);
        probe_run.addPassthruArgs();
        const probe_step = b.step("agent-probe", "Probe the real Claude Code CLI through the agent host (dev, costs API money)");
        probe_step.dependOn(&probe_run.step);
    }

    // Both browser builds (the check below and the web game after it) are
    // ReleaseSmall unless told otherwise: the comptime JSON code inlines ~11x in
    // the other release modes. `-Dweb-optimize=debug` is for a stack
    // trace out of a trap, never for shipping.
    const web_optimize = b.option(
        std.builtin.Optimize,
        "web-optimize",
        "Optimize mode for the browser builds: web-check, web, web-test (default: small)",
    ) orelse .small;

    // ─── Browser-clean check ────────────────────────────────
    // The browser build ships after 1.0; what is guarded now is the seam. This
    // compiles `src/core_web.zig` — the pure tier: ECS, math, components, the
    // registry-driven scene JSON, the schema export, PNG, the ops vocabulary —
    // for `wasm32-freestanding` and asserts the artefact imports NOTHING (no
    // libc, no WASI, no JS glue). Note what is NOT here: `core_deps.addTo`.
    // zlua/zphysics/box2d/miniaudio are C libraries that need a host, and
    // handing them to this module would only hide the regression the step exists
    // to catch; `zmath` is the one import, and it is pure Zig.
    //
    // ReleaseSmall on purpose: the comptime JSON code inlines ~11× in the other
    // release modes (D16 measured it), so Small is the only sane web mode.
    //
    // The web game below adds its own half: the whole of it, read for errors.
    const web_check_step = b.step("web-check", "Compile the browser-clean core for wasm32-freestanding and assert it imports nothing (D16); compile the browser's game as far as the compiler's errors go");
    {
        const web_mod = b.createModule(.{
            .root_source_file = b.path("src/core_web.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = web_optimize,
        });
        web_mod.addImport("zmath", zmath.module("root"));
        // `project/agent_files.zig` embeds the Lua reference the same way the
        // core module does; the module needs the file, not a dependency.
        web_mod.addAnonymousImport("scripting_reference", .{
            .root_source_file = core_deps.scripting_reference,
        });
        web_mod.addAnonymousImport("testing_reference", .{
            .root_source_file = core_deps.testing_reference,
        });
        web_mod.addAnonymousImport("project_format_doc", .{
            .root_source_file = core_deps.project_format_doc,
        });

        // `-fno-entry` + `rdynamic`: a wasm library, not a program with a `main`.
        const web_exe = b.addExecutable(.{ .name = "zigame_core", .root_module = web_mod });
        web_exe.entry = .disabled;
        web_exe.rdynamic = true;
        const install_web = b.addInstallArtifact(web_exe, .{
            .dest_dir = .{ .override = .{ .custom = "web" } },
        });

        // The import assertion runs on the host over the bytes just produced:
        // the wasm is `@embedFile`d into the checker, so CI needs no Node, no
        // browser and no second toolchain.
        const check_mod = b.createModule(.{
            .root_source_file = b.path("src/core_web_tests.zig"),
            .target = target,
            .optimize = optimize,
        });
        check_mod.addAnonymousImport("zigame_core_wasm", .{
            .root_source_file = web_exe.getEmittedBin(),
        });
        const check_tests = b.addTest(.{ .root_module = check_mod });
        const run_check = testRun(b, check_tests);
        // Always run: a cached run prints nothing, and the size of the artefact is
        // half of what this step is for. It costs ~20 ms; the compile stays cached.
        run_check.has_side_effects = true;
        run_check.step.dependOn(&install_web.step);

        web_check_step.dependOn(&run_check.step);
    }

    // ─── macOS compile check (Phase 15; docs/RENDERING.md -> "The surface, per platform")
    // What can be checked for macOS on a machine that is not a Mac, with no Apple
    // SDK: the core tier's test binary for aarch64-macos, compiled and LINKED
    // (Zig ships libSystem's stubs) but never run. miniaudio's CoreAudio backend
    // is left out of this one build — its headers are Apple framework headers —
    // on both the translate-c and the C side (`ma_mac_check_defines`), so the two
    // layouts still agree. The editor and game tiers cannot join: castholm/SDL
    // refuses to configure a macOS cross-build without an SDK.
    {
        const mac_target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos });
        const mac_audio = audioModules(b, mac_target, optimize, &ma_mac_check_defines);
        const mac_zlua = b.dependency("zlua", .{ .target = mac_target, .optimize = optimize, .lang = .lua54 });
        patchZlua(b, mac_zlua);
        const mac_zphysics = b.dependency("zphysics", .{ .target = mac_target, .optimize = optimize });
        const mac_box2d = b.dependency("box2d", .{ .target = mac_target, .optimize = optimize });
        var mac_deps = core_deps;
        mac_deps.zlua = mac_zlua.module("zlua");
        mac_deps.zphysics = mac_zphysics.module("root");
        mac_deps.joltc = mac_zphysics.artifact("joltc");
        mac_deps.box2d = box2dModule(b, mac_box2d);
        mac_deps.miniaudio = mac_audio.translated;
        mac_deps.miniaudio_lib = mac_audio.library;
        const mac_mod = b.createModule(.{
            .root_source_file = b.path("src/core.zig"),
            .target = mac_target,
            .optimize = optimize,
            .link_libc = true,
        });
        mac_deps.addTo(mac_mod);
        mac_mod.addOptions("stand_in", standIn(b, mac_target, optimize, null));
        if (steam) steamFixture(b, mac_mod, mac_target);
        // With the runner `zig build test` uses on a Mac, so the check covers it too.
        const mac_tests = b.addTest(.{ .name = "core-aarch64-macos", .root_module = mac_mod, .test_runner = sharding.testRunner() });
        const mac_step = b.step("mac-check", "Compile and link the core tier's tests for aarch64-macos without running them (no Mac, no Apple SDK)");
        mac_step.dependOn(&mac_tests.step);
    }

    // ─── The web game: wasm32-wasi (docs/WEB.md) ───────────────────────
    // The game as a `wasm32-wasi` module: WASI gives `std.Io` real file calls,
    // Lua runs through the exception-handling proposal, and the page drives it
    // frame by frame through `src/web/host.zig`'s exports.
    //
    // `web` builds it (zig-out/web/zigame.wasm, ReleaseSmall). `web-test` runs
    // the core tier's browser-sensitive tests (`src/core_wasi_tests.zig`) as a
    // wasm32-wasi binary under Node's WASI (`tools/web/run_wasi.mjs`) — the
    // claim is the wasm build, so a native run of the same file proves
    // nothing. It needs `node` (22+) on PATH; nothing else in the build does.
    //
    // `web-check` reads the web game for errors and makes no module, and
    // `test:all` compiles it whole (`web_game_compile`, below): a thread or a
    // process spawn reachable from the Session is a compile error there, and so
    // is a 64-bit count where the browser's 32-bit `usize` is asked for.
    var web_game_compile: ?*std.Build.Step = null;
    {
        const web_target = webTarget(b);
        if (webLua(b, zlua, web_target, web_optimize)) |web_zlua| {
            // The core tier for the browser: everything `src/core.zig` names,
            // over the web Lua, Box2D and a device-less miniaudio. No
            // `zphysics`: Jolt is not on the web, and
            // `physics/world.zig` never reaches it there.
            const web_audio = audioModules(b, web_target, web_optimize, &ma_web_defines);
            const web_box2d = b.dependency("box2d", .{ .target = web_target, .optimize = web_optimize });
            var web_deps = core_deps;
            web_deps.zlua = web_zlua;
            web_deps.zphysics = null;
            web_deps.joltc = null;
            web_deps.box2d = box2dModule(b, web_box2d);
            web_deps.miniaudio = web_audio.translated;
            web_deps.miniaudio_lib = web_audio.library;
            // Jolt on the web (docs/WEB.md -> "Jolt on the web"): the vendored
            // Jolt + JoltC, single-threaded, so a 3D-physics project plays (the
            // top-down template is one). `-Dweb-jolt=false` leaves it out
            // (1.2 MB smaller) and a project with 3D bodies is refused with a
            // sentence instead.
            const web_jolt = b.option(bool, "web-jolt", "Build Jolt (3D physics) into the browser build, single-threaded (default: true)") orelse true;
            if (web_jolt) {
                const web_zphysics = b.dependency("zphysics", .{ .target = web_target, .optimize = web_optimize });
                web_deps.zphysics = web_zphysics.module("root");
                web_deps.joltc = webJolt(b, web_zphysics, web_target, web_optimize);
            }
            const web_build = b.addOptions();
            web_build.addOption(bool, "jolt", web_jolt);

            // The engine the page's module draws with: `src/engine.zig` over
            // those deps plus the wasm32 `wgpu` module (src/web/wgpu.zig,
            // generated; every wgpu* an import the page's WebGPU bridge
            // implements, docs/WEB.md -> "The WebGPU bridge"). Nothing the host
            // names reaches SDL or dvui, so neither is wired.
            const web_wgpu = b.createModule(.{
                .root_source_file = b.path("src/web/wgpu.zig"),
                .target = web_target,
                .optimize = web_optimize,
            });
            const web_engine = b.createModule(.{
                .root_source_file = b.path("src/engine.zig"),
                .target = web_target,
                .optimize = web_optimize,
                .link_libc = true,
            });
            web_deps.addTo(web_engine);
            web_engine.addImport("wgpu", web_wgpu);
            web_engine.addOptions("web_build", web_build);

            // The module the page loads: a WASI *reactor* (no `main`; the page
            // calls `_initialize`, then the `zigame_web_*` exports), with its
            // function table exported for the bridge's callbacks.
            const host_mod = b.createModule(.{
                .root_source_file = b.path("src/web/host.zig"),
                .target = web_target,
                .optimize = web_optimize,
                .link_libc = true,
            });
            host_mod.addImport("zigame", web_engine);

            // The engine archive (D30 (9), docs/WEB.md -> "Native code"): the
            // host and the engine as a wasm32-wasi static library, which
            // `zigame build --web` links a project's own Zig into. A Zig
            // static library carries its own object and its modules' C (Lua)
            // but not the libraries it links (Box2D, miniaudio, Jolt), so
            // `zig ar` merges those in: one file, everything the module is
            // made of but libc, libc++ and compiler_rt, which the pinned Zig
            // supplies at the link.
            const web_engine_lib = b.addLibrary(.{ .name = "zigame-web-engine", .root_module = host_mod, .linkage = .static });
            // Nothing asks this one for its library, so the compiler stops after its errors, as `check` does.
            web_check_step.dependOn(&b.addLibrary(.{ .name = "zigame-web-engine", .root_module = host_mod, .linkage = .static }).step);
            const merge_archive = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "qcLs" });
            const web_archive = merge_archive.addOutputFileArg("libzigame-web.a");
            merge_archive.addArtifactArg(web_engine_lib);
            merge_archive.addArtifactArg(web_box2d.artifact("box2d"));
            merge_archive.addArtifactArg(web_audio.library);
            if (web_deps.joltc) |joltc| merge_archive.addArtifactArg(joltc);

            // `zigame.wasm` is linked FROM that archive, exactly as a native
            // project's module is but with no project: the engine is compiled
            // once, and every `zig build web` proves the archive links. Nothing
            // refers to the host's object, so its first export is forced in
            // (the rest come with it, `rdynamic`).
            const host_link = b.createModule(.{
                .target = web_target,
                .optimize = web_optimize,
                .link_libc = true,
                .link_libcpp = true,
            });
            host_link.addObjectFile(web_archive);
            host_link.export_symbol_names = &.{"zigame_web_version"};
            const host_exe = b.addExecutable(.{ .name = "zigame", .root_module = host_link });
            host_exe.wasi_exec_model = .reactor;
            host_exe.entry = .disabled;
            host_exe.rdynamic = true;
            host_exe.export_table = true;
            const install_host = b.addInstallArtifact(host_exe, .{
                .dest_dir = .{ .override = .{ .custom = "web" } },
            });
            const install_archive = b.addInstallFileWithDir(web_archive, .{ .custom = "web" }, "libzigame-web.a");
            const web_game_step = b.step("web", "Build the game for the browser: zig-out/web/zigame.wasm and the engine archive libzigame-web.a (wasm32-wasi, D28, D30 (9))");
            if (own_zig) {
                web_game_step.dependOn(&b.addFail("the browser's game goes to players, so stock Zig builds it, not zigame-zig: run it through tools/zig, with ZIG_PINNED unset").step);
            } else {
                web_game_step.dependOn(&install_host.step);
                web_game_step.dependOn(&install_archive.step);
            }
            web_game_compile = &host_exe.step;

            const wasi_test_mod = b.createModule(.{
                .root_source_file = b.path("src/core_wasi_tests.zig"),
                .target = web_target,
                .optimize = web_optimize,
                .link_libc = true,
            });
            web_deps.addTo(wasi_test_mod);
            wasi_test_mod.addOptions("web_build", web_build);
            // Filtered to the files the root names: each of them reaches the
            // component registry, whose `test {}` blocks would otherwise pull
            // the whole core suite in — and most of it wants a writable temp
            // directory, git or `realpath`, none of which a web game has.
            const wasi_tests = b.addTest(.{
                .name = "core_wasi_tests",
                .root_module = wasi_test_mod,
                .filters = if (web_jolt) &web_test_filters ++ web_jolt_test_filters else &web_test_filters,
            });
            const run_wasi_tests = b.addSystemCommand(&.{"node"});
            run_wasi_tests.addFileArg(b.path("tools/web/run_wasi.mjs"));
            run_wasi_tests.addArtifactArg(wasi_tests);
            run_wasi_tests.has_side_effects = true;
            const web_test_step = b.step("web-test", "Run the core tier's browser tests as a wasm32-wasi binary under Node's WASI (D28; needs node 22+)");
            web_test_step.dependOn(&run_wasi_tests.step);
        }
    }

    // ─── Tests (core only — no GPU deps needed) ─────────────────────────────
    // The Lua scripting layer's tests run here too: its only C dependency is Lua,
    // which Zig builds from source for every target.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_deps.addTo(test_mod);
    const stand_in = standIn(b, target, optimize, use_llvm);
    test_mod.addOptions("stand_in", stand_in);
    if (steam) steamFixture(b, test_mod, target);
    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
        .test_runner = sharding.testRunner(),
        .use_llvm = use_llvm,
    });
    const test_step = b.step("test", "Run unit tests");
    const core_step = b.step("test:core", "Run the core tier's own test binary (src/core.zig) only: what CI splits across its runners, each running its share on all its cores");
    sharding.addRuns(unit_tests, "core", &.{ test_step, core_step });

    // ─── Release tools ───────────────────
    // Plain Zig over the standard library — no engine module, no C — so they
    // build in seconds, and their tests join the fast `zig build test`.
    releaseTools(b, target, optimize, test_filters, test_step, core_deps.docs_bundle);
    testRunnerTests(b, target, optimize, test_filters, test_step, sharding);
    perfCheck(b, target, optimize, test_filters, test_step, zigame_artifact, fixtures_artifact);
    // ─── The server build: `zigame-server` (docs/NETWORKING.md -> "The container")
    serverBuild(b, target, optimize, core_deps, enable_gpu, test_filters, test_step);
    publicSurface(b, target, optimize, core_deps);
    luaPatchTests(b, test_filters, test_step);
    // ─── tools/graph: the code lookup agents run (docs/TESTING.md -> "Finding code: tools/graph")
    // The pinned compiler's own parser over the tree and no engine module;
    // always ReleaseFast (about 40 s to build, then 0.3 s to index the tree).
    // `tools/graph` builds the same file itself when it is missing or older
    // than its sources.
    {
        const graph_exe = b.addExecutable(.{ .name = "zigame-graph", .root_module = b.createModule(.{ .root_source_file = b.path("tools/code_graph/main.zig"), .target = target, .optimize = .ReleaseFast }) });
        b.step("graph", "Build zigame-graph, the code lookup tools/graph runs (docs/TESTING.md -> \"Finding code: tools/graph\")").dependOn(&b.addInstallArtifact(graph_exe, .{}).step);
        // ReleaseSafe, whatever the build: they index the whole tree, and a Debug
        // one took over a minute on Windows, where the runner gives a test up.
        const graph_tests_mod = b.createModule(.{ .root_source_file = b.path("tools/code_graph/graph_tests.zig"), .target = target, .optimize = .ReleaseSafe });
        // Where the checkout is: some tests ask the real tree.
        const graph_repo = b.addOptions();
        graph_repo.addOptionPath("build_zig", b.path("build.zig"));
        graph_tests_mod.addOptions("graph_repo", graph_repo);
        const graph_tests = b.addTest(.{ .name = "graph_tests", .root_module = graph_tests_mod, .filters = test_filters, .test_runner = runnerOf(b) });
        const run_graph_tests = testRun(b, graph_tests);
        // It reads the tree, which no cached result can vouch for.
        run_graph_tests.has_side_effects = true;
        test_step.dependOn(&run_graph_tests.step);
        if (b.top_level_steps.get("test:tools")) |tools| tools.step.dependOn(&run_graph_tests.step);
    }

    // `test` is the core tier's own binary and the rest: CI runs the binary split across
    // runners (`test:core` with a list of `-Dtest-filter` words, in shards on each runner's
    // cores) and the rest once (docs/TESTING.md -> "CI"). Everything `test` depends on is
    // wired by now.
    const rest_step = b.step("test:rest", "Run everything `test` runs but the core tier's own binary: the release tools, perf-check's and the server's tests");
    for (test_step.dependencies.items) |dep| {
        if (std.mem.indexOfScalar(*std.Build.Step, core_step.dependencies.items, dep) == null) rest_step.dependOn(dep);
    }

    // ─── Fuzzing (docs/TESTING.md -> "Fuzzing") ─────────────────────────────
    // Only the fuzz tests (`src/fuzz/`): every parser of a stranger's file in
    // corpus mode, run every time (a cached run would prove nothing about a new
    // seed). `ZIGAME_FUZZ_ITERATIONS` / `ZIGAME_FUZZ_SEED` say how long and
    // where; `zig build fuzz --fuzz=<amount>` on a 64-bit Linux host adds
    // coverage-guided fuzzing of the same targets (not on Windows on this pin).
    // LLVM, always: the self-hosted x86_64 backend emits no coverage points, so
    // `--fuzz` on Linux stopped at "corrupted coverage file: pcs_len was zero".
    {
        const fuzz_tests = b.addTest(.{ .name = "fuzz", .root_module = test_mod, .filters = &.{"fuzz."}, .use_llvm = true });
        const run_fuzz = testRun(b, fuzz_tests);
        run_fuzz.has_side_effects = true;
        const fuzz_step = b.step("fuzz", "Fuzz every parser of a stranger's file: corpus mode, or coverage-guided with --fuzz (Linux)");
        fuzz_step.dependOn(&run_fuzz.step);
    }

    // ─── Full tests (all modules, needs GPU deps) ───────────────────────────
    if (enable_gpu or enable_procgen) {
        const full_test_mod = b.createModule(.{
            .root_source_file = b.path("src/engine.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        core_deps.addTo(full_test_mod);
        full_test_mod.addOptions("stand_in", stand_in);
        if (steam) steamFixture(b, full_test_mod, target);
        // engine.zig re-exports dvui + dvui_ds, so the full test build needs them.
        if (gpu) |g| g.addTo(full_test_mod);
        ufbxModules(b, target, optimize).addTo(full_test_mod);
        // The UI fixtures and the lint baseline live in `tests/ui/`, OUTSIDE
        // the module root, so `@embedFile` cannot reach them (it may not escape
        // `src/`). The test binary is told where they are instead, which also
        // lets a failing fixture write the frame it actually rendered next to
        // the one it expected. docs/TESTING.md → "The UI dump and lint".
        const ui_paths = b.addOptions();
        // A LazyPath option must name a FILE (a directory fails the cache
        // hash with "file_hash IsDir"), so the baseline names itself and the
        // fixture directory is its dirname.
        ui_paths.addOptionPath("baseline_file", b.path("tests/ui/lint-baseline.json"));
        full_test_mod.addOptions("ui_paths", ui_paths);
        // The baseline's CONTENT is embedded as well as located: a build option
        // carries only the path, so editing the file would not invalidate the
        // cached test run and a stale ratchet would report success. Embedded,
        // it is a compile input and any edit re-runs the gate.
        full_test_mod.addAnonymousImport("ui_lint_baseline", .{
            .root_source_file = b.path("tests/ui/lint-baseline.json"),
        });
        // What this COMPILE was told to filter, handed to the tests themselves.
        // `src/test_reachability_tests.zig` asks the binary which `*_tests.zig`
        // files made it in, and a filtered build neither compiles nor lists the
        // tests it filtered out — so under a filter that question has no honest
        // answer and the test skips with the needle in the reason.
        const test_meta = b.addOptions();
        test_meta.addOption(?[]const u8, "filter", if (test_filters.len == 0) null else std.mem.join(b.allocator, " ", test_filters) catch @panic("OOM"));
        full_test_mod.addOptions("test_build", test_meta);
        // The browser's `wgpu` module (docs/WEB.md -> "The WebGPU bridge") as a SEPARATE
        // module, so `web/wgpu_tests.zig` can hold it against the native translation. Never
        // `@import` its files from `src/`: a web build makes that module the engine's `wgpu`,
        // and a file may belong to one module only.
        full_test_mod.addAnonymousImport("wgpu_web", .{ .root_source_file = b.path("src/web/wgpu.zig") });
        // Lanes: the two-lane test starts real `zigame worker`s
        // from the zigame this build makes (`src/lanes/workers_e2e_tests.zig`).
        const lane_paths = b.addOptions();
        if (zigame_artifact) |zigame| lane_paths.addOptionPath("zigame_exe", zigame.getEmittedBin());
        full_test_mod.addOptions("lane_paths", lane_paths);
        const full_tests = b.addTest(.{
            .root_module = full_test_mod,
            .filters = test_filters,
            .test_runner = sharding.testRunner(),
            .use_llvm = use_llvm,
        });
        // A test that measures how deep the editor goes as it opens paints 16 MB of the stack
        // for that, as much as a program's first thread has. No test needs more than 9 MB of
        // its own (docs/TESTING.md → "The stack a call takes").
        full_tests.stack_size = 32 * 1024 * 1024;
        const full_test_step = b.step("test:all", "Run all tests (requires GPU deps)");
        const engine_step = b.step("test:engine", "Run the whole engine's test binary (src/engine.zig) alone: `test:all` without the browser game's compile, which CI's GPU jobs split with -Dtest-part (docs/TESTING.md -> \"CI\")");
        sharding.addRuns(full_tests, "all", &.{ full_test_step, engine_step });
        // The browser game compiles as part of "all": see `web_game_compile`.
        if (web_game_compile) |compile| full_test_step.dependOn(compile);

        const libraries_step = b.step("libraries", "Build only what zigame and its tests link that is not Zig, and the translated C headers: what tools/warm.sh keeps for the next worktree");
        for (full_tests.getCompileDependencies(false)) |compile| addForeignCode(compile, libraries_step);
        if (zigame_artifact) |zigame| for (zigame.getCompileDependencies(false)) |compile| addForeignCode(compile, libraries_step);
    }
    if (!planned) lookForFilters(b, test_filters);
}

/// Makes `step` build `compile` when it is C or C++ code, and the C headers translated for it when it is Zig's.
fn addForeignCode(compile: *std.Build.Step.Compile, step: *std.Build.Step) void {
    if (compile.root_module.root_source_file == null) step.dependOn(&compile.step);
    for (compile.root_module.getGraph().modules) |module| {
        const source = module.root_source_file orelse continue;
        if (source != .generated) continue;
        const maker = step.owner.graph.generated_files.items[@backingInt(source.generated.index)];
        // A module of options is made in no time, and one of the tests' names the program itself (`lane_paths`).
        if (maker.tag != .options) step.dependOn(maker);
    }
}

/// What compiles a Debug build's Zig code for Windows (`-Dzig-backend`).
/// `self` needs zigame-zig (tools/zigame_zig.txt).
const ZigBackend = enum { llvm, self };

/// **The stand-in** (`tests/stand_in/main.zig`), as `stand_in.exe` to a test
/// binary for the same target: the small program a test starts in the place of
/// one that is not zigame's own (docs/TESTING.md -> "Two kinds of test").
fn standIn(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, use_llvm: ?bool) *std.Build.Step.Options {
    const exe = b.addExecutable(.{
        .name = "zigame-stand-in",
        .root_module = b.createModule(.{ .root_source_file = b.path("tests/stand_in/main.zig"), .target = target, .optimize = optimize }),
        .use_llvm = use_llvm,
    });
    exe.root_module.addAnonymousImport("exit_code", .{ .root_source_file = b.path("src/util/exit_code.zig") });
    const place = b.addOptions();
    place.addOptionPath("exe", exe.getEmittedBin());
    return place;
}

// Only test modules can see the fixture. Embed it so a cross-built test can
// run on another machine without access to the build tree.
fn steamFixture(b: *std.Build, tests: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    for ([_][]const u8{ "steam_fixture", "old_fixture", "next_fixture", "no_utils_fixture" }, 0..) |name, index| {
        const fake = b.addLibrary(.{
            .name = name,
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/steam/service.zig"),
                .target = target,
                .optimize = .ReleaseSmall,
            }),
        });
        const options = b.addOptions();
        options.addOption(bool, "old", index == 1);
        options.addOption(bool, "next", index == 2);
        options.addOption(bool, "no_utils", index == 3);
        fake.root_module.addOptions("fixture", options);
        tests.addAnonymousImport(name, .{ .root_source_file = fake.getEmittedBin() });
    }
}

/// **A test binary run as several processes at once** (docs/TESTING.md ->
/// "Shards"). Zig's own runner runs a binary's tests one after another in one
/// process, so the core tier's thousands of tests used one core. Here one
/// compile gets `jobs` Run steps, which `zig build` runs side by side; our
/// runner (`tools/test_runner/runner.zig`) runs only shard `i` of them and
/// reports only that shard's tests, so the summary's totals are the suite's.
/// Each shard gets a world of its own (`--world`): its own temp folder, home
/// and app-data folders, so two shards never write to the same place.
///
///   -Dtest-jobs=N    shards per binary (default: the cores, at most 16; 1 = one process)
///   -Dtest-shard=i   only shard i of N: rerun the one that failed
///   -Dtest-part=i/n  only shards i, i + n, ...: one of n machines (CI's GPU jobs)
///   -Dtest-times=dir every test's time, a file per shard, to remake the weights
///   -Dtest-weights=f the weights to deal by (default tools/test_runner/slow-tests.tsv)
///   -Dtest-card=own  take the graphics card for one of its own, or for a `shared` one (`ZIGAME_CARD`)
///   -Dtest-seconds=n start no test after n seconds, the first -Dtest-filter's first
///   -Dtest-own=f     the tests this file names, one a line, each before all others, whose seconds begin after them
///   -Dtest-own-seconds=n  start none of those after n seconds
const Sharding = struct {
    /// What a graphics card can be taken for. Any other word stops the build: many tests that draw are skipped where
    /// there is no device, so a misspelt one they met themselves could pass for green.
    const Card = enum { own, shared };

    b: *std.Build,
    jobs: u32,
    only: ?u32,
    part: test_shard.Shard,
    times_dir: ?[]const u8,
    weights: []const u8,
    card: ?Card,
    seconds: ?u32,
    own: ?[]const u8,
    own_seconds: ?u32,
    /// The `-Dtest-filter` words, one a line, when `seconds` is given: the order
    /// the tests are dealt and run in.
    first: ?std.Build.LazyPath,

    /// More shards than this gains nothing: the slowest few tests bound the
    /// time, and each shard is a process with its own GPU device.
    const default_cap = 16;

    fn fromOptions(b: *std.Build, test_filters: []const []const u8) Sharding {
        const cores: u32 = @intCast(@min(std.Thread.getCpuCount() catch 1, default_cap));
        const jobs = b.option(u32, "test-jobs", "Run each big test binary (test and test:core, test:all), filtered or not, as this many processes at once (default: the cores, at most 16; 1 = one process)") orelse cores;
        const only = b.option(u32, "test-shard", "Run only this shard (1 to -Dtest-jobs) of each big test binary: what a failing shard's name says");
        const times_dir = b.option([]const u8, "test-times", "Write every test's time to this folder, a file per shard, to remake tools/test_runner/slow-tests.tsv");
        const weights = b.option([]const u8, "test-weights", "Deal the big test binaries' shards by this weights file, relative to the build root (default: tools/test_runner/slow-tests.tsv, a GPU machine's; CI's lavapipe jobs pass tools/test_runner/slow-tests-lavapipe.tsv)") orelse "tools/test_runner/slow-tests.tsv";
        const card = b.option(Card, "test-card", "Take the graphics card for one of its own (own) or for one inside the processor (shared), whatever it is: what `auto` asks (ZIGAME_CARD, docs/TESTING.md -> \"CI\")");
        const part_text = b.option([]const u8, "test-part", "Run only part i of n (i/n) of each big test binary's shards: shards i, i + n, i + 2n, ... of -Dtest-jobs, so n machines share them");
        const seconds = b.option(u32, "test-seconds", "Start no test once a process has run its tests this long, and run them in the order of the -Dtest-filter words; each one left counts as skipped (what CI checks a pull request with: docs/TESTING.md -> \"CI\")");
        const own = b.option([]const u8, "test-own", "Run the tests this file names before all others, each dealt to a process by itself: whole names as the runner prints them, one a line (a change's new and changed tests: tools/ci/own_tests.sh). -Dtest-seconds begins after them");
        const own_seconds = b.option(u32, "test-own-seconds", "Start none of the tests -Dtest-own names once a process has run them this long");
        if (jobs == 0) std.debug.panic("-Dtest-jobs=0: a test binary needs at least one process", .{});
        if (only) |number| if (number == 0 or number > jobs)
            std.debug.panic("-Dtest-shard={d}: the shards are 1 to {d} (-Dtest-jobs)", .{ number, jobs });
        const part: test_shard.Shard = if (part_text) |text| test_shard.Shard.parse(text) catch
            std.debug.panic("-Dtest-part={s}: a part is i/n, with i from 1 to n", .{text}) else .whole;
        if (part.count > jobs)
            std.debug.panic("-Dtest-part={d}/{d}: more parts than the {d} shards (-Dtest-jobs)", .{ part.number, part.count, jobs });
        if (only != null and part.count > 1)
            std.debug.panic("-Dtest-shard and -Dtest-part: give one or the other", .{});
        const first: ?std.Build.LazyPath = if (seconds != null and test_filters.len > 0)
            b.addWriteFiles().add("first.txt", std.mem.join(b.allocator, "\n", test_filters) catch @panic("OOM"))
        else
            null;
        return .{ .b = b, .jobs = jobs, .only = only, .part = part, .times_dir = times_dir, .weights = weights, .card = card, .seconds = seconds, .own = own, .own_seconds = own_seconds, .first = first };
    }

    fn testRunner(sharding: Sharding) std.Build.Step.Compile.TestRunner {
        return runnerOf(sharding.b);
    }

    /// The Run steps of `tests`, one per shard, each a dependency of every
    /// step in `parents`. `label` names them: "run core tests, shard 3/8".
    fn addRuns(sharding: Sharding, tests: *std.Build.Step.Compile, label: []const u8, parents: []const *std.Build.Step) void {
        const b = sharding.b;
        var number: u32 = 1;
        while (number <= sharding.jobs) : (number += 1) {
            if (sharding.only) |only| if (only != number) continue;
            if (!test_shard.inPart(sharding.part, number)) continue;
            const run = testRun(b, tests);
            if (sharding.jobs > 1) run.addArg(b.fmt("--shard={d}/{d}", .{ number, sharding.jobs }));
            // A file argument: an edit to the weights re-runs the shards.
            run.addFileArg2(b.path(sharding.weights), .{ .prefix = "--weights=" });
            // The build runner's folder for this step; the runner makes its own
            // of a random name in it, so even two builds running the same shard
            // of the same binary with one cache never share a world.
            _ = run.addOutputDirectoryArg2("world", .{ .prefix = "--world=" });
            if (sharding.times_dir) |dir| {
                run.addArg(b.fmt("--times={s}{c}{s}-{d}-of-{d}.tsv", .{ dir, std.fs.path.sep, label, number, sharding.jobs }));
                run.has_side_effects = true;
            }
            if (sharding.card) |card| {
                run.setEnvironmentVariable("ZIGAME_CARD", @tagName(card));
                // Never the result kept from a run that took the card for what it is.
                run.has_side_effects = true;
            }
            if (sharding.own) |own| run.addFileArg2(.{ .cwd_relative = own }, .{ .prefix = "--own=" });
            if (sharding.own_seconds) |seconds| {
                run.addArg(b.fmt("--own-seconds={d}", .{seconds}));
                run.has_side_effects = true;
            }
            if (sharding.seconds) |seconds| {
                run.addArg(b.fmt("--seconds={d}", .{seconds}));
                if (sharding.first) |first| run.addFileArg2(first, .{ .prefix = "--first=" });
                // A run that left tests out is no result to keep.
                run.has_side_effects = true;
            }
            run.setName(if (sharding.jobs > 1)
                b.fmt("run {s} tests, shard {d}/{d}", .{ label, number, sharding.jobs })
            else
                b.fmt("run {s} tests", .{label}));
            for (parents) |parent| parent.dependOn(&run.step);
        }
    }
};

/// A run of `tests`. Its result is kept for the environment it saw (`test_environment`): one on another
/// backend is another run. A file says so and no variable of the run's own, which would freeze all of
/// the environment (docs/TESTING.md).
fn testRun(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    const seen = environment_seen orelse made: {
        // What a configuration that is kept had read would be the first shell's for ever.
        b.graph.poisonCache();
        const text = test_environment.text(b.allocator, &b.graph.environ_map) catch @panic("OOM");
        environment_seen = b.addWriteFiles().add("test-environment.txt", text);
        break :made environment_seen.?;
    };
    run.addFileInput(seen);
    return run;
}

var environment_seen: ?std.Build.LazyPath = null;

/// The runner of every test program whose tests `-Dtest-filter` chooses.
fn runnerOf(b: *std.Build) std.Build.Step.Compile.TestRunner {
    return .{ .path = b.path("tools/test_runner/runner.zig"), .mode = .server };
}

/// **A `-Dtest-filter` word that no test has in its name fails the run** (docs/TESTING.md -> "A filter that names no
/// test"): it chose nothing, and the unnamed `test {}` blocks that every run has pass all the same. Of each step that
/// runs tests, one program says which words none of its names holds and hands those to the next, and the last one
/// fails if any are left. A program with Zig's own runner cannot say, so none
/// of these steps has one.
fn lookForFilters(b: *std.Build, test_filters: []const []const u8) void {
    if (test_filters.len == 0) return;
    const words = b.addWriteFiles().add("words.txt", std.mem.join(b.allocator, "\n", test_filters) catch @panic("OOM"));
    for ([_][]const u8{ "test", "test:core", "test:rest", "test:tools", "test:engine", "test:all" }) |name| {
        const tested = b.top_level_steps.get(name) orelse continue;
        var programs: std.ArrayList(*std.Build.Step.Compile) = .empty;
        for (tested.step.dependencies.items) |dependency| {
            const run = dependency.cast(std.Build.Step.Run) orelse continue;
            const tests = run.producer orelse continue;
            if (tests.test_runner == null or std.mem.indexOfScalar(*std.Build.Step.Compile, programs.items, tests) != null) continue;
            programs.append(b.allocator, tests) catch @panic("OOM");
        }
        var left = words;
        for (programs.items, 1..) |tests, number| {
            const look = std.Build.Step.Run.create(b, b.fmt("look for the -Dtest-filter words, {s} {d}/{d}", .{ name, number, programs.items.len }));
            look.addArtifactArg(tests);
            look.addFileArg2(left, .{ .prefix = "--words=" });
            if (number < programs.items.len) {
                left = look.addOutputFileArg2("left.txt", .{ .prefix = "--left=" });
            } else {
                look.expectExitCode(0);
                tested.step.dependOn(&look.step);
            }
        }
    }
}

/// The test runner's own tests (`tools/test_runner/`): the split, and a small
/// binary built with the runner, run in shards both ways a test binary runs.
fn testRunnerTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_filters: []const []const u8,
    test_step: *std.Build.Step,
    sharding: Sharding,
) void {
    const fixture = b.addTest(.{
        .name = "test_runner_fixture",
        // libc, as the engine's test binaries have: the world sets its copy too.
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/test_runner/fixture_tests.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .test_runner = sharding.testRunner(),
    });
    const paths = b.addOptions();
    paths.addOptionPath("fixture_exe", fixture.getEmittedBin());
    paths.addOptionPath("build_zig", b.path("build.zig"));
    const tests_mod = b.createModule(.{ .root_source_file = b.path("tools/test_runner/runner_tests.zig"), .target = target, .optimize = optimize });
    tests_mod.addOptions("runner_paths", paths);
    // A copy of the runner: these tests import its files, and a file is part of one module only.
    const runner = b.addWriteFiles().addCopyDirectory(b.path("tools/test_runner"), "runner", .{ .include_extensions = &.{".zig"} });
    const tests = b.addTest(.{ .name = "test_runner_tests", .root_module = tests_mod, .filters = test_filters, .test_runner = .{ .path = runner.path(b, "runner.zig"), .mode = .server } });
    const run = testRun(b, tests);
    test_step.dependOn(&run.step);
    if (b.top_level_steps.get("test:tools")) |tools| tools.step.dependOn(&run.step);
}

/// What every module rooted in `src/` needs: the math library, the Lua binding
/// (`src/scripting/` lives inside the core tree), the two physics engines
/// (`src/physics/`), miniaudio (`src/audio/`) and the embedded Lua
/// reference (`@embedFile("scripting_reference")` in `src/project/agent_files.zig`).
///
/// None of these is a prebuilt or system library — Zig compiles Lua, Jolt,
/// Box2D and miniaudio from source for every target — so `src/core.zig` stays
/// buildable anywhere and `zig build test` covers scripting, physics and audio.
const CoreDeps = struct {
    zmath: *std.Build.Module,
    zlua: *std.Build.Module,
    /// The Zig API over Jolt's C wrapper (types only; the code is in `joltc`).
    /// Null for the browser build, which has no Jolt.
    zphysics: ?*std.Build.Module,
    /// Jolt + its C wrapper, compiled. The module above only declares them, so
    /// every consumer has to link this or nothing resolves.
    joltc: ?*std.Build.Step.Compile,
    /// Box2D v3's translated header; upstream's module already links its library.
    box2d: *std.Build.Module,
    /// miniaudio's declarations, translated. Like `zphysics` it declares
    /// only; the code is in `miniaudio_lib`.
    miniaudio: *std.Build.Module,
    /// miniaudio + stb_vorbis compiled from `vendor/miniaudio/ma_impl.c`.
    miniaudio_lib: *std.Build.Step.Compile,
    scripting_reference: std.Build.LazyPath,
    /// `docs/TESTING.md`, embedded the same way (the harness reference).
    testing_reference: std.Build.LazyPath,
    /// `docs/PROJECT_FORMAT.md`, embedded so `components/docs_tests.zig` can
    /// compare the built-in component table it holds with the one this binary
    /// generates -- the doc cannot go stale without a red test.
    project_format_doc: std.Build.LazyPath,
    /// `docsBundle`: every `docs/*.md` (and the root's README, AGENTS.md and
    /// CHANGELOG.md), embedded. The docs site renders it, and
    /// `src/project/engine_docs.zig` writes the docs into every project's
    /// `.zigame/docs/`, so an agent reads a cited `docs/<NAME>.md` without
    /// leaving the project (docs/PROJECT_FORMAT.md -> "The agent guide").
    docs_bundle: *std.Build.Module,
    /// `THIRD_PARTY_NOTICES.md` and `LICENSE`, embedded so every game `zigame
    /// build` writes carries them beside the game (`src/package/notices.zig`).
    third_party_notices: std.Build.LazyPath,
    engine_license: std.Build.LazyPath,
    /// `web/page.zig`: the page `zigame build --web` writes, embedded (index.html,
    /// zigame.js and the WebGPU bridge; docs/WEB.md -> "The page"). A module of its
    /// own because a module can only embed files under its own folder.
    web_page: std.Build.LazyPath,
    /// `assets/fonts/bundled.zig`: the display fonts zigame ships, embedded
    /// (docs/ASSETS.md -> "Bundled fonts"); a wasm build embeds none.
    bundled_fonts: std.Build.LazyPath,
    /// `tests/fuzz/corpus.zig`: the fuzz seed corpus, embedded
    /// (`src/fuzz/`, docs/TESTING.md -> "Fuzzing").
    fuzz_corpus: std.Build.LazyPath,
    /// Where that corpus is on disk (`fuzz_paths.corpus_file`).
    fuzz_paths: *std.Build.Step.Options,
    /// `tests/museum/museum.zig`: the list of games older versions made, and
    /// where it is on disk (`museum_paths.games_file`).
    museum: std.Build.LazyPath,
    museum_paths: *std.Build.Step.Options,
    /// `src/native/guard.c`: the setjmp guard a native system runs inside, so
    /// a panic in a project's library comes back instead of ending the process
    /// (D30 (6)). Never compiled for wasm, which loads no library.
    native_guard: std.Build.LazyPath,
    /// `native_build.zig_exe`: the compiler running this build (D30 (3)).
    native_build: *std.Build.Step.Options,
    /// `shader_build.names`: the shader files `src/gpu/shader_files.zig` can
    /// read from disk; none without `-Dshader-files`.
    shader_build: *std.Build.Step.Options,

    fn addTo(self: CoreDeps, mod: *std.Build.Module) void {
        mod.addImport("zmath", self.zmath);
        mod.addImport("zlua", self.zlua);
        if (self.zphysics) |zphysics| mod.addImport("zphysics", zphysics);
        if (self.joltc) |joltc| mod.linkLibrary(joltc);
        mod.addImport("box2d", self.box2d);
        mod.addImport("miniaudio", self.miniaudio);
        mod.linkLibrary(self.miniaudio_lib);
        mod.addAnonymousImport("scripting_reference", .{ .root_source_file = self.scripting_reference });
        mod.addAnonymousImport("testing_reference", .{ .root_source_file = self.testing_reference });
        mod.addAnonymousImport("project_format_doc", .{ .root_source_file = self.project_format_doc });
        mod.addImport("docs_bundle", self.docs_bundle);
        mod.addAnonymousImport("third_party_notices", .{ .root_source_file = self.third_party_notices });
        mod.addAnonymousImport("engine_license", .{ .root_source_file = self.engine_license });
        mod.addAnonymousImport("web_page", .{ .root_source_file = self.web_page });
        mod.addAnonymousImport("bundled_fonts", .{ .root_source_file = self.bundled_fonts });
        mod.addAnonymousImport("fuzz_corpus", .{ .root_source_file = self.fuzz_corpus });
        mod.addOptions("fuzz_paths", self.fuzz_paths);
        mod.addAnonymousImport("museum", .{ .root_source_file = self.museum });
        mod.addOptions("museum_paths", self.museum_paths);
        mod.addOptions("native_build", self.native_build);
        mod.addOptions("shader_build", self.shader_build);
        const wasm = if (mod.resolved_target) |resolved| resolved.result.cpu.arch.isWasm() else false;
        if (!wasm) mod.linkLibrary(nativeGuardLibrary(mod, self.native_guard));
    }
};

/// **The setjmp guard as a static library of its own**, for `mod`'s target and
/// mode. Compiled into the module it was instrumented with `-ffuzz` in the
/// coverage-guided fuzz build, whose runtime defines no `trace_cmp` hooks:
/// "ld.lld: undefined symbol: __sanitizer_cov_trace_const_cmp8" (CI's first
/// Linux fuzz run since early September). A library step is never built in
/// fuzz mode, like Jolt's and miniaudio's.
fn nativeGuardLibrary(mod: *std.Build.Module, source: std.Build.LazyPath) *std.Build.Step.Compile {
    const b = mod.owner;
    const guard_module = b.createModule(.{
        .target = mod.resolved_target,
        .optimize = mod.optimize,
        .link_libc = true,
    });
    guard_module.addCSourceFile(.{ .file = source });
    return b.addLibrary(.{ .name = "zigame_native_guard", .root_module = guard_module, .linkage = .static });
}

/// **Tracy's client, compiled into `module`** (`-Dtracy=true`, docs/TESTING.md): the one translation unit `public/TracyClient.cpp` of the checkout
/// `-Dtracy-src` names, with `TRACY_ENABLE`, the C++ runtime, and on Windows the
/// system libraries it calls (sockets for the profiler connection, symbol lookup
/// for call stacks). A checkout rather than a `build.zig.zon` dependency: this Zig
/// pin hashed the same Tracy tarball two ways (fetched from the URL, and re-read
/// from its own cache), so a pinned hash failed one of the two — and a profiler is
/// a developer's tool, cloned once next to the engine.
fn linkTracy(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, source: ?[]const u8) void {
    const checkout = source orelse {
        std.debug.print("-Dtracy=true needs -Dtracy-src=<a checkout of https://github.com/wolfpld/tracy at v0.11.1> (docs/TESTING.md)\n", .{});
        std.process.exit(1);
    };
    module.addCSourceFile(.{
        .file = .{ .cwd_relative = b.pathJoin(&.{ checkout, "public", "TracyClient.cpp" }) },
        .flags = &.{ "-DTRACY_ENABLE", "-fno-sanitize=undefined", "-std=c++17" },
    });
    module.link_libcpp = true;
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "ws2_32", "dbghelp", "advapi32", "user32" }) |library| {
            module.linkSystemLibrary(library, .{});
        }
    }
}

/// The browser build's target (docs/WEB.md): `wasm32-wasi` plus the
/// exception-handling proposal, which is the only way Lua's setjmp/longjmp
/// exist in WebAssembly (every Lua error is a longjmp). Node 22 and every
/// current browser run it.
fn webTarget(b: *std.Build) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });
}

/// zlua's `Language`, spelled again for the `config` options the binding reads
/// (`@import("config").lang`); only `lua54` is ever built.
const WebLuaLanguage = enum { lua51, lua52, lua53, lua54, lua55, luajit, luau };

/// **Lua 5.4 for `wasm32-wasi`** (docs/WEB.md -> "Lua on wasm32-wasi"): the
/// `zlua` module the engine imports, over the same pinned Lua 5.4.8 tarball
/// zlua builds natively (reached through zlua's own dependency, so the two can
/// never be different Luas), compiled here rather than by zlua's build script.
///
/// Why not zlua's build with a different target: it defines `LUA_USE_POSIX` for
/// every OS it does not name, and on WASI that means `popen`, `mkstemp` and
/// `<sys/wait.h>`, none of which exist — and a define added from outside cannot
/// take one away. So the web Lua is ISO C Lua (`LUA_USE_POSIX` unset; io/os are
/// never opened by the engine anyway, `scripting/bindings.zig`) plus exactly
/// what WASI needs, each measured as a compile or link error without it:
///
/// - `+exception_handling` (the target) and `-mllvm -wasm-enable-sjlj`: setjmp
///   becomes a `try`, longjmp a `throw` (without the flag: "undefined symbol:
///   setjmp"; without the feature, `setjmp.h` refuses to compile);
/// - `src/web/lua_wasi_support.c`: the `__c_longjmp` tag both halves throw,
///   which nothing defines on this Zig pin ("undefined symbol: __c_longjmp"),
///   and `tmpfile`/`tmpnam`/`system`, which wasi-libc declares and never
///   defines ("undefined symbol: tmpfile" once `io`/`os` are opened — the play
///   test runner opens every library);
/// - `_WASI_EMULATED_SIGNAL`: `lstate.h` needs `sig_atomic_t` from `<signal.h>`;
/// - `L_tmpnam`: `loslib.c` sizes a buffer with it and WASI's `<stdio.h>` has
///   none (the `os` library is never opened, so `tmpnam` is never linked).
///
/// zlua's Zig binding (`src/lib.zig`) is reused unmodified over our own
/// translation of `lua_all.h` for the target. Returns null while the Lua
/// tarball is still being fetched (the build re-runs once it is).
fn webLua(
    b: *std.Build,
    zlua_dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) ?*std.Build.Module {
    const upstream = zlua_dep.builder.lazyDependency("lua54", .{}) orelse return null;

    // `lua_all.h` for the target, through the SAME translate-c package zlua
    // uses natively (its `Translator`, spelled out: a build script cannot
    // import a dependency's dependency). Not `b.addTranslateC`: its output's
    // `__helpers.sizeof` reads `Type.Pointer.is_const`, which this Zig pin
    // renamed, so `LUA_EXTRASPACE` (the script runtime's back pointer) does
    // not compile ("no field named 'is_const' in struct 'lang.Type.Pointer'").
    const translate_c = zlua_dep.builder.dependency("translate_c", .{});
    const translate = b.addRunArtifact(translate_c.artifact("translate-c"));
    translate.setName("translate-c lua_all.h (web)");
    const translated = translate.addPrefixedOutputFileArg("-o=", "lua_all.zig");
    translate.addArg(b.fmt("-O={t}", .{optimize}));
    translate.addArg(b.fmt("--target={s}", .{target.query.zigTriple(b.graph.arena) catch @panic("OOM")}));
    translate.addArg(b.fmt("-mcpu={s}", .{target.query.serializeCpuAlloc(b.graph.arena) catch @panic("OOM")}));
    translate.addArg("-lc");
    translate.addPrefixedDirectoryArg("--zig-lib=", .zig_lib);
    translate.addArg("-fmodule-libs");
    translate.addArg("--");
    translate.addFileArg(zlua_dep.path("build/include/lua_all.h"));
    translate.addArgs(&.{ "-MD", "-MV", "-MF" });
    _ = translate.addDepFileOutputArg("deps.d");
    translate.addArg("-w");
    translate.addArg("-resource-dir");
    translate.addDirectoryArg(translate_c.namedLazyPath("aro_resource_dir"));
    translate.addArg("-I");
    translate.addDirectoryArg(upstream.path("src"));
    const lua_c = b.createModule(.{
        .root_source_file = translated,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lua_c.addImport("c_builtins", translate_c.module("c_builtins"));
    lua_c.addImport("helpers", translate_c.module("helpers"));

    const config = b.addOptions();
    config.addOption(WebLuaLanguage, "lang", .lua54);
    config.addOption(bool, "luau_use_4_vector", false);

    const module = b.createModule(.{
        .root_source_file = zlua_dep.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_c = .off,
    });
    module.addOptions("config", config);
    module.addImport("c", lua_c);
    module.addIncludePath(upstream.path("src"));
    const flags = [_][]const u8{
        "-std=gnu99",
        "-mllvm",
        "-wasm-enable-sjlj",
        "-D_WASI_EMULATED_SIGNAL",
        "-DL_tmpnam=20",
    };
    module.addCSourceFiles(.{ .root = upstream.path("src"), .files = &web_lua_sources, .flags = &flags });
    swapLuaSources(b, zlua_dep, module);
    module.addCSourceFile(.{ .file = b.path("src/web/lua_wasi_support.c"), .flags = &.{} });
    return module;
}

/// Lua 5.4.8's library sources: every `.c` in `src/` but the two programs
/// (`lua.c`, `luac.c`) — the same list zlua compiles natively.
const web_lua_sources = [_][]const u8{
    "lapi.c",     "lcode.c",    "lctype.c",  "ldebug.c",   "ldo.c",      "ldump.c",
    "lfunc.c",    "lgc.c",      "llex.c",    "lmem.c",     "lobject.c",  "lopcodes.c",
    "lparser.c",  "lstate.c",   "lstring.c", "ltable.c",   "ltm.c",      "lundump.c",
    "lvm.c",      "lzio.c",     "lauxlib.c", "lbaselib.c", "lcorolib.c", "ldblib.c",
    "liolib.c",   "lmathlib.c", "loadlib.c", "loslib.c",   "lstrlib.c",  "ltablib.c",
    "lutf8lib.c", "linit.c",
};

// ─── zigame's Lua patch (vendor/lua/PORTING.md) ─────────────────────────────

/// The Lua sources `vendor/lua/zigame.patch` changes. Every Lua this build
/// compiles takes them from the patched copies instead of the tarball.
const lua_patched_files = [_][]const u8{ "ldebug.c", "ldo.c", "lvm.c" };

/// The patched copies, made once on the host from the tarball zlua pins: they
/// are the same for every target. Null until that lazy dependency is fetched.
var lua_patched_dir: ?std.Build.LazyPath = null;

fn luaPatched(b: *std.Build, zlua_dep: *std.Build.Dependency) ?std.Build.LazyPath {
    if (lua_patched_dir) |dir| return dir;
    const upstream = zlua_dep.builder.lazyDependency("lua54", .{}) orelse return null;
    const tool = b.addExecutable(.{
        .name = "lua-patch",
        .root_module = b.createModule(.{ .root_source_file = b.path("vendor/lua/apply_patch.zig"), .target = b.graph.host }),
    });
    const run = b.addRunArtifact(tool);
    run.addFileArg(b.path("vendor/lua/zigame.patch"));
    run.addDirectoryArg(upstream.path(""));
    lua_patched_dir = run.addOutputDirectoryArg("lua-patched");
    run.addArgs(&lua_patched_files);
    return lua_patched_dir;
}

/// Box2D's bindings. A Debug build checks its C for undefined behaviour, but for
/// one thing: putting a world back (docs/PHYSICS.md -> "Going back a few ticks")
/// clears an empty list, zero bytes at a null pointer.
fn box2dModule(b: *std.Build, box2d: *std.Build.Dependency) *std.Build.Module {
    for (box2d.module("box2dc").link_objects.items) |object| {
        if (object != .c_source_files) continue;
        const sources = object.c_source_files;
        sources.flags = std.mem.concat(b.allocator, []const u8, &.{ sources.flags, &.{"-fno-sanitize=nonnull-attribute"} }) catch @panic("OOM");
    }
    return box2d.module("box2d");
}

/// zlua's own Lua library for its target, patched. zlua adds that library
/// only once the tarball is fetched.
fn patchZlua(b: *std.Build, zlua_dep: *std.Build.Dependency) void {
    if (zlua_dep.builder.lazyDependency("lua54", .{}) == null) return;
    swapLuaSources(b, zlua_dep, zlua_dep.artifact("lua").root_module);
}

/// Takes `lua_patched_files` out of `module`'s C sources and compiles the
/// patched copies instead, with the same flags. Stops the build when the
/// module does not compile exactly those three: a zlua bump moved them.
fn swapLuaSources(b: *std.Build, zlua_dep: *std.Build.Dependency, module: *std.Build.Module) void {
    const patched = luaPatched(b, zlua_dep) orelse return;
    var flags: []const []const u8 = &.{};
    var swapped: usize = 0;
    for (module.link_objects.items) |object| switch (object) {
        .c_source_files => |sources| {
            var kept: std.ArrayList([]const u8) = .empty;
            for (sources.files) |file| {
                const name = std.fs.path.basename(file);
                for (lua_patched_files) |patched_name| {
                    if (std.mem.eql(u8, name, patched_name)) break;
                } else {
                    kept.append(b.graph.arena, file) catch @panic("OOM");
                    continue;
                }
                swapped += 1;
                flags = sources.flags;
            }
            sources.files = kept.items;
        },
        else => {},
    };
    if (swapped != lua_patched_files.len) {
        std.debug.panic("zigame's Lua patch: this Lua compiles {d} of ldebug.c, ldo.c and lvm.c, not 3 (vendor/lua/PORTING.md -> \"On a Lua bump\")", .{swapped});
    }
    module.addCSourceFiles(.{ .root = patched, .files = &lua_patched_files, .flags = flags });
}

/// `apply_patch.zig`'s own tests, in `test` and `test:tools`.
fn luaPatchTests(b: *std.Build, test_filters: []const []const u8, test_step: *std.Build.Step) void {
    const tests = b.addTest(.{
        .name = "lua_patch_tool_tests",
        .root_module = b.createModule(.{ .root_source_file = b.path("vendor/lua/apply_patch.zig"), .target = b.graph.host }),
        .filters = test_filters,
        .test_runner = runnerOf(b),
    });
    const run = testRun(b, tests);
    test_step.dependOn(&run.step);
    if (b.top_level_steps.get("test:tools")) |tools| tools.step.dependOn(&run.step);
}

/// **Jolt for `wasm32-wasi`** (docs/WEB.md -> "Jolt on the web"): the vendored
/// Jolt 5.3.1 + JoltC compiled by us rather than zphysics' build script, because
/// three things differ on a single-threaded target and none of them is a define:
///
/// - `src/web/jolt/wasi_threads.h`, force-included: `std::mutex`,
///   `std::shared_mutex`, `std::shared_lock`, `std::thread`,
///   `std::condition_variable` and `std::this_thread` for a libc++ built without
///   threads (Jolt's `Mutex.h` names them all: "no member named 'mutex' in
///   namespace 'std'"). One thread: every lock is free, no thread can start;
/// - `src/web/jolt/joltc_wasi.cpp` compiles `JoltPhysicsC.cpp` with its
///   `JobSystemThreadPool` built as Jolt's `JobSystemSingleThreaded`;
/// - `src/web/jolt/joltc_extensions_wasi.cpp` compiles the extensions without
///   their compile-time layout asserts, two of which (the character settings)
///   are stale in the binding and fail on wasm32 — zigame checks those structs
///   against the C++ constructors at run time instead (`physics/jolt_world.zig`).
///
/// `JPH_PLATFORM_WASM` because Jolt only recognises Emscripten; the determinism
/// define is the native build's, so the same scene steps to the same floats.
fn webJolt(
    b: *std.Build,
    zphysics_dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .sanitize_c = .off,
    });
    module.addIncludePath(zphysics_dep.path("libs"));
    module.addIncludePath(zphysics_dep.path("libs/JoltC"));
    module.addCMacro("JPH_CROSS_PLATFORM_DETERMINISTIC", "");
    module.addCMacro("JPH_PLATFORM_WASM", "");
    const flags = [_][]const u8{
        "-std=c++17",
        "-fno-exceptions",
        "-fno-access-control",
        "-fno-sanitize=undefined",
        // As natively (vendor/zphysics/build.zig): no fused multiply-add, which
        // is what makes the same scene step to the same floats everywhere.
        "-ffp-contract=off",
        // Relative to the build root, where C compiles run: an `-include`
        // found through `-I` leaves a bare name in the depfile and Zig's cache
        // fails every file ("CacheCheckFailed").
        "-include",
        "src/web/jolt/wasi_threads.h",
    };
    module.addCSourceFiles(.{ .root = zphysics_dep.path("libs"), .files = &web_jolt_sources, .flags = &flags });
    module.addCSourceFiles(.{ .root = b.path("src/web/jolt"), .files = &.{ "joltc_wasi.cpp", "joltc_extensions_wasi.cpp" }, .flags = &flags });
    return b.addLibrary(.{ .name = "joltc_web", .root_module = module, .linkage = .static });
}

/// What `web-test` runs as wasm (`src/core_wasi_tests.zig`): each file's own
/// tests, and none of the rest of the core suite they would pull in.
const web_test_filters = [_][]const u8{ "web.lua_wasi_tests", "web.keys_tests", "web.pads_tests", "harness.digest_tests", "save.paths", "package.web_wasm_tests", "util.span_tests", "image.png_wasm32_tests", "assets.gltf_wasm32_tests", "native.native_tests", "fighting.", "procgen.golden_tests", "util.jobs_tests", "crowd.golden_tests", "nav.golden_tests", "cloth.layer_tests", "sound_design.golden_tests", "scripting.lua_patch_tests", "web.download_tests", "image.jpeg_wasm32_tests", "util.state_block" };

/// …and with Jolt in the web build, Jolt itself as wasm: bodies falling and
/// colliding, and the character (whose settings struct is where wasm32's
/// layout differs, `physics/jolt_world.zig` -> `CharacterVirtualSettingsAbi`).
const web_jolt_test_filters = [_][]const u8{
    "physics.physics_tests.test.a sphere falls",
    "physics.physics_tests.test.a collision event",
    "physics.physics_tests.test.a character",
    "physics.physics_tests.test.move walks",
    "physics.physics_tests.test.jump leaves",
    "physics.physics_tests.test.2D",
    // Joints, buoyancy and a vehicle in both engines, hashed and PINNED to the
    // native run's floats: native == browser, bit for bit (Phase 17).
    "physics.cross_platform_tests",
    // Physics that goes back a few ticks, which a rollback match does every
    // tick: one block of memory, its books and Jolt's pointers 32 bits wide.
    "physics.rewind_tests",
};

/// Jolt 5.3.1's sources as vendor/zphysics/build.zig compiles them, minus
/// `JoltPhysicsC.cpp` and `JoltPhysicsC_Extensions.cpp` (compiled through the
/// `src/web/jolt/` wrappers) and `JobSystemThreadPool.cpp` (no threads), plus
/// zigame's `JoltPhysicsC_Zigame.cpp`.
const web_jolt_sources = [_][]const u8{
    "Jolt/AABBTree/AABBTreeBuilder.cpp",
    "Jolt/Core/Color.cpp",
    "Jolt/Core/Factory.cpp",
    "Jolt/Core/IssueReporting.cpp",
    "Jolt/Core/JobSystemSingleThreaded.cpp",
    "Jolt/Core/JobSystemWithBarrier.cpp",
    "Jolt/Core/LinearCurve.cpp",
    "Jolt/Core/Memory.cpp",
    "Jolt/Core/Profiler.cpp",
    "Jolt/Core/RTTI.cpp",
    "Jolt/Core/Semaphore.cpp",
    "Jolt/Core/StringTools.cpp",
    "Jolt/Core/TickCounter.cpp",
    "Jolt/Geometry/ConvexHullBuilder.cpp",
    "Jolt/Geometry/ConvexHullBuilder2D.cpp",
    "Jolt/Geometry/Indexify.cpp",
    "Jolt/Geometry/OrientedBox.cpp",
    "Jolt/Math/Vec3.cpp",
    "Jolt/ObjectStream/ObjectStream.cpp",
    "Jolt/ObjectStream/ObjectStreamBinaryIn.cpp",
    "Jolt/ObjectStream/ObjectStreamBinaryOut.cpp",
    "Jolt/ObjectStream/ObjectStreamIn.cpp",
    "Jolt/ObjectStream/ObjectStreamOut.cpp",
    "Jolt/ObjectStream/ObjectStreamTextIn.cpp",
    "Jolt/ObjectStream/ObjectStreamTextOut.cpp",
    "Jolt/ObjectStream/SerializableObject.cpp",
    "Jolt/ObjectStream/TypeDeclarations.cpp",
    "Jolt/Physics/Body/Body.cpp",
    "Jolt/Physics/Body/BodyCreationSettings.cpp",
    "Jolt/Physics/Body/BodyInterface.cpp",
    "Jolt/Physics/Body/BodyManager.cpp",
    "Jolt/Physics/Body/MassProperties.cpp",
    "Jolt/Physics/Body/MotionProperties.cpp",
    "Jolt/Physics/Character/Character.cpp",
    "Jolt/Physics/Character/CharacterBase.cpp",
    "Jolt/Physics/Character/CharacterVirtual.cpp",
    "Jolt/Physics/Collision/BroadPhase/BroadPhase.cpp",
    "Jolt/Physics/Collision/BroadPhase/BroadPhaseBruteForce.cpp",
    "Jolt/Physics/Collision/BroadPhase/BroadPhaseQuadTree.cpp",
    "Jolt/Physics/Collision/BroadPhase/QuadTree.cpp",
    "Jolt/Physics/Collision/CastConvexVsTriangles.cpp",
    "Jolt/Physics/Collision/CastSphereVsTriangles.cpp",
    "Jolt/Physics/Collision/CollideConvexVsTriangles.cpp",
    "Jolt/Physics/Collision/CollideSphereVsTriangles.cpp",
    "Jolt/Physics/Collision/CollisionDispatch.cpp",
    "Jolt/Physics/Collision/CollisionGroup.cpp",
    "Jolt/Physics/Collision/EstimateCollisionResponse.cpp",
    "Jolt/Physics/Collision/GroupFilter.cpp",
    "Jolt/Physics/Collision/GroupFilterTable.cpp",
    "Jolt/Physics/Collision/ManifoldBetweenTwoFaces.cpp",
    "Jolt/Physics/Collision/NarrowPhaseQuery.cpp",
    "Jolt/Physics/Collision/NarrowPhaseStats.cpp",
    "Jolt/Physics/Collision/PhysicsMaterial.cpp",
    "Jolt/Physics/Collision/PhysicsMaterialSimple.cpp",
    "Jolt/Physics/Collision/Shape/BoxShape.cpp",
    "Jolt/Physics/Collision/Shape/CapsuleShape.cpp",
    "Jolt/Physics/Collision/Shape/CompoundShape.cpp",
    "Jolt/Physics/Collision/Shape/ConvexHullShape.cpp",
    "Jolt/Physics/Collision/Shape/ConvexShape.cpp",
    "Jolt/Physics/Collision/Shape/CylinderShape.cpp",
    "Jolt/Physics/Collision/Shape/DecoratedShape.cpp",
    "Jolt/Physics/Collision/Shape/EmptyShape.cpp",
    "Jolt/Physics/Collision/Shape/HeightFieldShape.cpp",
    "Jolt/Physics/Collision/Shape/MeshShape.cpp",
    "Jolt/Physics/Collision/Shape/MutableCompoundShape.cpp",
    "Jolt/Physics/Collision/Shape/OffsetCenterOfMassShape.cpp",
    "Jolt/Physics/Collision/Shape/PlaneShape.cpp",
    "Jolt/Physics/Collision/Shape/RotatedTranslatedShape.cpp",
    "Jolt/Physics/Collision/Shape/ScaledShape.cpp",
    "Jolt/Physics/Collision/Shape/Shape.cpp",
    "Jolt/Physics/Collision/Shape/SphereShape.cpp",
    "Jolt/Physics/Collision/Shape/StaticCompoundShape.cpp",
    "Jolt/Physics/Collision/Shape/TaperedCapsuleShape.cpp",
    "Jolt/Physics/Collision/Shape/TaperedCylinderShape.cpp",
    "Jolt/Physics/Collision/Shape/TriangleShape.cpp",
    "Jolt/Physics/Collision/TransformedShape.cpp",
    "Jolt/Physics/Constraints/ConeConstraint.cpp",
    "Jolt/Physics/Constraints/Constraint.cpp",
    "Jolt/Physics/Constraints/ConstraintManager.cpp",
    "Jolt/Physics/Constraints/ContactConstraintManager.cpp",
    "Jolt/Physics/Constraints/DistanceConstraint.cpp",
    "Jolt/Physics/Constraints/FixedConstraint.cpp",
    "Jolt/Physics/Constraints/GearConstraint.cpp",
    "Jolt/Physics/Constraints/HingeConstraint.cpp",
    "Jolt/Physics/Constraints/MotorSettings.cpp",
    "Jolt/Physics/Constraints/PathConstraint.cpp",
    "Jolt/Physics/Constraints/PathConstraintPath.cpp",
    "Jolt/Physics/Constraints/PathConstraintPathHermite.cpp",
    "Jolt/Physics/Constraints/PointConstraint.cpp",
    "Jolt/Physics/Constraints/PulleyConstraint.cpp",
    "Jolt/Physics/Constraints/RackAndPinionConstraint.cpp",
    "Jolt/Physics/Constraints/SixDOFConstraint.cpp",
    "Jolt/Physics/Constraints/SliderConstraint.cpp",
    "Jolt/Physics/Constraints/SpringSettings.cpp",
    "Jolt/Physics/Constraints/SwingTwistConstraint.cpp",
    "Jolt/Physics/Constraints/TwoBodyConstraint.cpp",
    "Jolt/Physics/DeterminismLog.cpp",
    "Jolt/Physics/IslandBuilder.cpp",
    "Jolt/Physics/LargeIslandSplitter.cpp",
    "Jolt/Physics/PhysicsScene.cpp",
    "Jolt/Physics/PhysicsSystem.cpp",
    "Jolt/Physics/PhysicsUpdateContext.cpp",
    "Jolt/Physics/Ragdoll/Ragdoll.cpp",
    "Jolt/Physics/SoftBody/SoftBodyCreationSettings.cpp",
    "Jolt/Physics/SoftBody/SoftBodyMotionProperties.cpp",
    "Jolt/Physics/SoftBody/SoftBodyShape.cpp",
    "Jolt/Physics/SoftBody/SoftBodySharedSettings.cpp",
    "Jolt/Physics/StateRecorderImpl.cpp",
    "Jolt/Physics/Vehicle/MotorcycleController.cpp",
    "Jolt/Physics/Vehicle/TrackedVehicleController.cpp",
    "Jolt/Physics/Vehicle/VehicleAntiRollBar.cpp",
    "Jolt/Physics/Vehicle/VehicleCollisionTester.cpp",
    "Jolt/Physics/Vehicle/VehicleConstraint.cpp",
    "Jolt/Physics/Vehicle/VehicleController.cpp",
    "Jolt/Physics/Vehicle/VehicleDifferential.cpp",
    "Jolt/Physics/Vehicle/VehicleEngine.cpp",
    "Jolt/Physics/Vehicle/VehicleTrack.cpp",
    "Jolt/Physics/Vehicle/VehicleTransmission.cpp",
    "Jolt/Physics/Vehicle/Wheel.cpp",
    "Jolt/Physics/Vehicle/WheeledVehicleController.cpp",
    "Jolt/RegisterTypes.cpp",
    "Jolt/Renderer/DebugRenderer.cpp",
    "Jolt/Renderer/DebugRendererPlayback.cpp",
    "Jolt/Renderer/DebugRendererRecorder.cpp",
    "Jolt/Renderer/DebugRendererSimple.cpp",
    "Jolt/Skeleton/SkeletalAnimation.cpp",
    "Jolt/Skeleton/Skeleton.cpp",
    "Jolt/Skeleton/SkeletonMapper.cpp",
    "Jolt/Skeleton/SkeletonPose.cpp",
    "Jolt/TriangleSplitter/TriangleSplitter.cpp",
    "Jolt/TriangleSplitter/TriangleSplitterBinning.cpp",
    "Jolt/TriangleSplitter/TriangleSplitterMean.cpp",
    // zigame's own C glue over the same Jolt (joints, vehicles, buoyancy —
    // vendor/zphysics/PORTING.md): compiled unchanged, it needs no wrapper.
    "JoltC/JoltPhysicsC_Zigame.cpp",
};

/// The GPU/platform/UI module set the design system re-exports.
const GpuModules = struct {
    wgpu: *std.Build.Module,
    sdl3: *std.Build.Module,
    dvui: *std.Build.Module,
    dvui_ds: *std.Build.Module,

    fn addTo(self: GpuModules, mod: *std.Build.Module) void {
        mod.addImport("wgpu", self.wgpu);
        mod.addImport("sdl3", self.sdl3);
        mod.addImport("dvui", self.dvui);
        mod.addImport("dvui_ds", self.dvui_ds);
    }
};

/// The ONE list of miniaudio configuration macros. It is applied
/// identically to the translate-c step and to the C compile below, and that is
/// not a style choice: several `MA_NO_*` flags gate `#ifdef MA_SUPPORT_*` members
/// inside the PUBLIC `ma_context` / `ma_device` structs, so a define on one side
/// only changes `@sizeOf` on the Zig side with no diagnostic at all. The symptom
/// is corrupted memory on the audio thread. `vendor/miniaudio/README.md`.
const ma_defines = [_][2][]const u8{
    // Backends: keep WASAPI (Windows), CoreAudio (macOS), ALSA + PulseAudio
    // (Linux) and the `null` backend (a device with no hardware, for CI hosts
    // that have no sound card). Drop the legacy and duplicate ones.
    .{ "MA_NO_DSOUND", "1" },
    .{ "MA_NO_WINMM", "1" },
    .{ "MA_NO_JACK", "1" },
    .{ "MA_NO_WEBAUDIO", "1" },
    .{ "MA_NO_SNDIO", "1" },
    .{ "MA_NO_AUDIO4", "1" },
    .{ "MA_NO_OSS", "1" },
    // Decoders: WAV is built in and stays; OGG comes from stb_vorbis (below).
    // FLAC and MP3 are dropped — docs/AUDIO.md "Formats" says so out loud.
    .{ "MA_NO_FLAC", "1" },
    .{ "MA_NO_MP3", "1" },
    // stb_vorbis is compiled into `ma_impl.c`, so miniaudio registers Ogg.
    .{ "ZG_WITH_VORBIS", "1" },
};

/// What the browser build adds to `ma_defines`: no device I/O and no
/// threads — the web host mixes nothing yet, and a wasm32-wasi module has one
/// thread. The same `noDevice` engine every headless host already runs
/// (docs/AUDIO.md), so the web digest sees the audio state a native headless
/// run does.
const ma_web_defines = [_][2][]const u8{
    .{ "MA_NO_DEVICE_IO", "1" },
    .{ "MA_NO_THREADING", "1" },
    // stb_vorbis includes <alloca.h> only for the platforms it names, and WASI
    // is not one ("call to undeclared function 'alloca'"); wasi-libc's own
    // <alloca.h> is exactly this line.
    .{ "alloca", "__builtin_alloca" },
};

/// What `zig build mac-check` adds to `ma_defines`: no CoreAudio. Its headers
/// (`<CoreAudio/CoreAudio.h>`, AudioToolbox) are Apple framework headers that a
/// machine without Apple's SDK does not have and Zig does not bundle. Only that
/// check uses this list; a real macOS build (on a Mac, the release workflow's
/// macos-latest job) keeps CoreAudio.
const ma_mac_check_defines = [_][2][]const u8{
    .{ "MA_NO_COREAUDIO", "1" },
};

/// miniaudio's translated declarations plus the compiled library.
const AudioModules = struct {
    translated: *std.Build.Module,
    library: *std.Build.Step.Compile,
};

/// Translate `vendor/miniaudio/miniaudio.h` (declarations only — the
/// implementation hides behind `MINIAUDIO_IMPLEMENTATION`, which is why this
/// needs no fork) and compile the one implementation TU next to it.
fn audioModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    /// Target-specific additions to `ma_defines`, applied to BOTH sides like
    /// the list itself (`ma_web_defines` for the browser; empty natively).
    extra_defines: []const [2][]const u8,
) AudioModules {
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("vendor/miniaudio/ma_translate.c"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(b.path("vendor/miniaudio"));
    for (ma_defines) |define| translate.defineCMacro(define[0], define[1]);
    for (extra_defines) |define| translate.defineCMacro(define[0], define[1]);
    // Not a miniaudio setting, a toolchain one (zig-toolchain skill, migrations):
    // in ReleaseSafe Zig sets _FORTIFY_SOURCE=2, mingw's <string.h>/<wchar.h> then
    // switch to fortified inline wrappers that master's translate-c emits with
    // unused local constants ("error: unused local constant"). Every translate-c
    // step in the tree needs this line (the level macro itself is derived from
    // _FORTIFY_SOURCE unconditionally, so predefining it does nothing); it
    // changes no struct, so it stays out of `ma_defines`.
    if (target.result.os.tag == .windows and target.result.abi == .gnu)
        translate.defineCMacro("_FORTIFY_SOURCE", "0");

    const c_module = b.createModule(.{ .target = target, .optimize = optimize });
    c_module.addIncludePath(b.path("vendor/miniaudio"));
    c_module.link_libc = true;

    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-std=c99") catch @panic("OOM");
    // stb_vorbis reads a few bytes past the end of a packet on purpose and
    // signs-shifts; UBSan turns both into a trap in a Debug build.
    flags.append(b.allocator, "-fno-sanitize=undefined") catch @panic("OOM");
    for (ma_defines) |define|
        flags.append(b.allocator, b.fmt("-D{s}={s}", .{ define[0], define[1] })) catch @panic("OOM");
    for (extra_defines) |define|
        flags.append(b.allocator, b.fmt("-D{s}={s}", .{ define[0], define[1] })) catch @panic("OOM");
    c_module.addCSourceFile(.{
        .file = b.path("vendor/miniaudio/ma_impl.c"),
        .flags = flags.items,
    });

    return .{
        .translated = translate.createModule(),
        .library = b.addLibrary(.{
            .name = "miniaudio",
            .root_module = c_module,
            .linkage = .static,
        }),
    };
}

/// What ufbx is compiled without: `UFBX_NO_STDIO` so it can open no file, and
/// the parts the importer never calls. Applied to both sides like `ma_defines`.
const ufbx_defines = [_][]const u8{
    "UFBX_NO_STDIO",
    "UFBX_NO_SUBDIVISION",
    "UFBX_NO_TESSELLATION",
    "UFBX_NO_GEOMETRY_CACHE",
    "UFBX_NO_SCENE_EVALUATION",
    "UFBX_NO_SKINNING_EVALUATION",
};

/// ufbx's translated declarations plus the compiled library.
const UfbxModules = struct {
    translated: *std.Build.Module,
    library: *std.Build.Step.Compile,

    fn addTo(self: UfbxModules, mod: *std.Build.Module) void {
        mod.addImport("ufbx", self.translated);
        mod.linkLibrary(self.library);
    }
};

/// The FBX and OBJ reader (`vendor/ufbx/PORTING.md`): only for the modules
/// that convert a model on import, so never the core tier or the browser.
fn ufbxModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) UfbxModules {
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("vendor/ufbx/ufbx_translate.c"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(b.path("vendor/ufbx"));
    for (ufbx_defines) |define| translate.defineCMacro(define, "1");
    // As in `audioModules`: master's translate-c and mingw's fortified headers.
    if (target.result.os.tag == .windows and target.result.abi == .gnu)
        translate.defineCMacro("_FORTIFY_SOURCE", "0");

    const c_module = b.createModule(.{ .target = target, .optimize = optimize });
    c_module.addIncludePath(b.path("vendor/ufbx"));
    c_module.link_libc = true;
    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-std=c99") catch @panic("OOM");
    for (ufbx_defines) |define| flags.append(b.allocator, b.fmt("-D{s}=1", .{define})) catch @panic("OOM");
    c_module.addCSourceFile(.{ .file = b.path("vendor/ufbx/ufbx.c"), .flags = flags.items });

    return .{
        .translated = translate.createModule(),
        .library = b.addLibrary(.{ .name = "ufbx", .root_module = c_module, .linkage = .static }),
    };
}

/// **The release tools**: the changelog
/// keeper and the docs site, each a build step, each with its tests in the
/// fast `zig build test`.
///
///   zig build changelog [-- update|check|release [<v>]]   CHANGELOG.md from the history
///   zig build docs-site [-- --out <dir> --ref <ref>]      docs/ -> zig-out/docs-site/
///
/// Neither imports the engine: they are the standard library over text, so
/// they build in seconds on a machine with no GPU and no C toolchain in play.
fn releaseTools(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_filters: []const []const u8,
    test_step: *std.Build.Step,
    bundle: *std.Build.Module,
) void {
    const filters: []const []const u8 = test_filters;

    // ─── The changelog ───────────────────────────────────────────────────────
    const changelog_exe = b.addExecutable(.{
        .name = "zigame-changelog",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/changelog/main.zig"), .target = target, .optimize = optimize }),
    });
    const changelog_run = b.addRunArtifact(changelog_exe);
    // It reads git and writes CHANGELOG.md: never a cached result.
    changelog_run.has_side_effects = true;
    changelog_run.setCwd(b.path("."));
    changelog_run.addPassthruArgs();
    const changelog_step = b.step("changelog", "Keep CHANGELOG.md from the commit history (-- update|check|release [<version>])");
    changelog_step.dependOn(&changelog_run.step);

    const changelog_tests_mod = b.createModule(.{ .root_source_file = b.path("tools/changelog/changelog_tests.zig"), .target = target, .optimize = optimize });
    // Embedded, not located: an edit to any of the three re-runs the tests.
    changelog_tests_mod.addAnonymousImport("changelog_md", .{ .root_source_file = b.path("CHANGELOG.md") });
    changelog_tests_mod.addAnonymousImport("version_source", .{ .root_source_file = b.path("src/version.zig") });
    const changelog_tests = b.addTest(.{ .name = "changelog_tests", .root_module = changelog_tests_mod, .filters = filters, .test_runner = runnerOf(b) });
    const run_changelog_tests = testRun(b, changelog_tests);
    test_step.dependOn(&run_changelog_tests.step);
    // Just the release tools' tests, in seconds (they are in `test` too).
    const tools_test_step = b.step("test:tools", "Run the release tools' tests only (changelog, docs site)");
    tools_test_step.dependOn(&run_changelog_tests.step);

    // ─── The docs site ───────────────────────────────────────────────────────
    // `bundle` is `CoreDeps.docs_bundle`: the core modules embed it too.
    const docs_mod = b.createModule(.{ .root_source_file = b.path("tools/docs_site/main.zig"), .target = target, .optimize = optimize });
    docs_mod.addImport("docs_bundle", bundle);
    const docs_exe = b.addExecutable(.{ .name = "zigame-docs-site", .root_module = docs_mod });
    const docs_run = b.addRunArtifact(docs_exe);
    docs_run.has_side_effects = true;
    docs_run.addArg("--repo");
    docs_run.addDirectoryArg(b.path("."));
    docs_run.addArg("--out");
    const docs_out = docs_run.addOutputDirectoryArg("docs-site");
    docs_run.addPassthruArgs();
    const docs_step = b.step("docs-site", "Render README, AGENTS.md, CHANGELOG.md, docs/*.md and the component reference into zig-out/docs-site/, failing on a broken link");
    docs_step.dependOn(&b.addInstallDirectory(.{ .source_dir = docs_out, .install_dir = .prefix, .install_subdir = "docs-site" }).step);

    const docs_tests_mod = b.createModule(.{ .root_source_file = b.path("tools/docs_site/docs_site_tests.zig"), .target = target, .optimize = optimize });
    docs_tests_mod.addImport("docs_bundle", bundle);
    // Where the repository is, so a link to one of its files can be checked
    // to exist (a LazyPath option must name a file, not a directory).
    const repo_paths = b.addOptions();
    repo_paths.addOptionPath("agents_md", b.path("AGENTS.md"));
    docs_tests_mod.addOptions("repo_paths", repo_paths);
    const docs_tests = b.addTest(.{ .name = "docs_site_tests", .root_module = docs_tests_mod, .filters = filters, .test_runner = runnerOf(b) });
    const run_docs_tests = testRun(b, docs_tests);
    test_step.dependOn(&run_docs_tests.step);
    tools_test_step.dependOn(&run_docs_tests.step);
}

/// **`zigame-server`, the dedicated server with no graphics code**
/// (docs/NETWORKING.md -> "The container"):
///
///   zig build server [-Doptimize=ReleaseFast] [-Dtarget=x86_64-linux-gnu.2.36]
///
/// `src/server_main.zig` over the same core modules as `zigame` (the same game
/// code, compiled the same way) and none of the GPU ones: no wgpu, SDL3, dvui or
/// dvui-ds is in its import table, so a path from `serve` into the graphics code
/// is a compile error, and `tools/server/link_check.zig` then reads the binary
/// for their names before it is installed. Needs no GPU dependency, so it
/// builds under `-Dgpu=false` too, where it is part of the default install.
fn serverBuild(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    core_deps: CoreDeps,
    enable_gpu: bool,
    test_filters: []const []const u8,
    test_step: *std.Build.Step,
) void {
    const server_mod = b.createModule(.{
        .root_source_file = b.path("src/server_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_deps.addTo(server_mod);
    const server_exe = b.addExecutable(.{ .name = "zigame-server", .root_module = server_mod });

    // The checker runs on this machine, whatever the server is built for.
    const checker = b.addExecutable(.{
        .name = "server-link-check",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/server/link_check.zig"), .target = b.graph.host, .optimize = .Debug }),
    });
    const check_run = b.addRunArtifact(checker);
    check_run.addArtifactArg(server_exe);
    check_run.expectExitCode(0);
    // ELF and Mach-O keep their names in the binary; a Windows build keeps them
    // in its .pdb, so there is nothing to read (the module still has no GPU
    // module, so a reach into graphics code does not compile anywhere).
    const readable = target.result.os.tag != .windows;
    const install = b.addInstallArtifact(server_exe, .{});
    if (readable) install.step.dependOn(&check_run.step);
    const server_step = b.step("server", "Build zigame-server: `serve` and the other headless doors with no graphics code, checked by reading the binary (docs/NETWORKING.md -> \"The container\")");
    server_step.dependOn(&install.step);
    if (!enable_gpu) b.getInstallStep().dependOn(&install.step);

    // The core tier builds it too, and reads it, when the run is not filtered:
    // a path from `serve` into graphics code fails `zig build test` itself.
    if (test_filters.len == 0 and readable) test_step.dependOn(&check_run.step);

    const filters: []const []const u8 = test_filters;
    // Its dispatch's tests compile against the server's own module, so they
    // too build with no GPU module at all. Only they: the engine's own tests,
    // reached through `serve`, already run in the other test binaries.
    const server_tests = b.addTest(.{ .name = "server_tests", .root_module = server_mod, .filters = &.{"server build: "}, .test_runner = runnerOf(b) });
    test_step.dependOn(&testRun(b, server_tests).step);
    const check_tests = b.addTest(.{
        .name = "server_link_check_tests",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/server/link_check_tests.zig"), .target = target, .optimize = optimize }),
        .filters = filters,
        .test_runner = runnerOf(b),
    });
    const run_check_tests = testRun(b, check_tests);
    test_step.dependOn(&run_check_tests.step);
    if (b.top_level_steps.get("test:tools")) |tools| tools.step.dependOn(&run_check_tests.step);
}

/// **The public surface** (docs/COMMANDS.md): what a project, a script, a
/// command line or an agent can name, and whether a release's is still whole.
///
///   zig build surface [-- print|check|release]
///
/// `src/surface_main.zig` over the core modules, Lua with them. The check runs
/// in `zig build test` too (`src/surface/surface_tests.zig`).
fn publicSurface(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core_deps: CoreDeps) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/surface_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_deps.addTo(module);
    const run = b.addRunArtifact(b.addExecutable(.{ .name = "zigame-surface", .root_module = module }));
    // `release` writes a file, and `print` is read from its output.
    run.has_side_effects = true;
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("surface", "What projects, scripts, commands and agents can name, held to each release's (-- print|check|release)").dependOn(&run.step);
}

/// **The perf gate on this machine** (docs/TESTING.md):
///
///   zig build perf-check -Doptimize=ReleaseFast [-- --write --reason R | --only a,b | --inject S:MS]
///
/// benches the ReleaseFast `zigame` this build makes over every scenario in
/// `tools/perf_check/perf_check.zig`, each compared with its checked-in
/// `tests/perf/<name>.json` (which names the machine that recorded it). Any
/// other optimize mode is refused at the step: a Debug frame measures the
/// build, not the engine. The driver is the standard library over processes;
/// its tests (and the check that every baseline matches its scenario) run in
/// the fast `zig build test`.
fn perfCheck(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_filters: []const []const u8,
    test_step: *std.Build.Step,
    zigame_exe: ?*std.Build.Step.Compile,
    fixtures_exe: ?*std.Build.Step.Compile,
) void {
    const filters: []const []const u8 = test_filters;
    const step = b.step("perf-check", "Bench every scenario against its checked-in baseline in tests/perf/ (needs -Doptimize=ReleaseFast; -- --write --reason R re-records; docs/TESTING.md)");
    if (optimize != .fast) {
        step.dependOn(&b.addFail("perf-check measures a ReleaseFast zigame against baselines recorded in ReleaseFast: run `tools/zig build perf-check -Doptimize=ReleaseFast`").step);
    } else if (zigame_exe) |zigame| {
        const driver = b.addExecutable(.{
            .name = "zigame-perf-check",
            .root_module = b.createModule(.{ .root_source_file = b.path("tools/perf_check/main.zig"), .target = target, .optimize = optimize }),
        });
        const run = b.addRunArtifact(driver);
        // It measures wall-clock time: never a cached result.
        run.has_side_effects = true;
        run.setCwd(b.path("."));
        run.addArg("--zigame");
        run.addArtifactArg(zigame);
        if (fixtures_exe) |fixtures| {
            run.addArg("--fixtures");
            run.addArtifactArg(fixtures);
        }
        run.addPassthruArgs();
        step.dependOn(&run.step);
    } else {
        step.dependOn(&b.addFail("perf-check needs the zigame executable (-Dgpu=true)").step);
    }

    const tests_mod = b.createModule(.{ .root_source_file = b.path("tools/perf_check/perf_check_tests.zig"), .target = target, .optimize = optimize });
    // Where the repository is, so the tests can read tests/perf/ (a LazyPath
    // option must name a file, not a directory).
    const repo_paths = b.addOptions();
    repo_paths.addOptionPath("build_zig", b.path("build.zig"));
    tests_mod.addOptions("repo_paths", repo_paths);
    const tests = b.addTest(.{ .name = "perf_check_tests", .root_module = tests_mod, .filters = filters, .test_runner = runnerOf(b) });
    test_step.dependOn(&testRun(b, tests).step);
}

/// Every file of `src/shaders`, by name. Listed anew each time: `docsBundle` has configure run always.
fn shaderNames(b: *std.Build) []const []const u8 {
    const io = b.graph.io;
    var names: std.ArrayList([]const u8) = .empty;
    var dir = b.root.openDir(io, "src/shaders", .{ .iterate = true }) catch |err| std.debug.panic("cannot list src/shaders ({t})", .{err});
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.debug.panic("cannot list src/shaders ({t})", .{err})) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".wgsl")) continue;
        names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return names.items;
}

/// **The Markdown the docs site renders, embedded**: README.md, AGENTS.md,
/// CHANGELOG.md, CONTRIBUTING.md and every `docs/*.md`, listed from the folder at configure
/// time, which runs on every build so that a doc that is added or removed counts,
/// and copied beside a generated root, so each file's CONTENT is a
/// compile input and an edit re-renders and re-checks the site. The same
/// module is the engine's (`CoreDeps.docs_bundle`): every project gets the
/// docs in `.zigame/docs/`.
fn docsBundle(b: *std.Build) *std.Build.Module {
    const io = b.graph.io;
    const files = b.addWriteFiles();
    var paths: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "README.md", "AGENTS.md", "CHANGELOG.md", "CONTRIBUTING.md" }) |path| paths.append(b.allocator, path) catch @panic("OOM");

    // Zig does not track a folder yet (its Maker.zig: `.directory => {}, // TODO`), so a document that a
    // branch adds was missing from the build while the cache of before was there: configure runs every
    // time instead, a twentieth of a second.
    b.graph.poisonCache();
    var docs: std.ArrayList([]const u8) = .empty;
    var dir = b.root.openDir(io, "docs", .{ .iterate = true }) catch |err| std.debug.panic("docs site: cannot list docs/ ({t})", .{err});
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.debug.panic("docs site: cannot list docs/ ({t})", .{err})) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        docs.append(b.allocator, b.fmt("docs/{s}", .{entry.name})) catch @panic("OOM");
    }
    std.mem.sort([]const u8, docs.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    paths.appendSlice(b.allocator, docs.items) catch @panic("OOM");

    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator,
        \\//! Generated by build.zig (`docsBundle`): the Markdown the docs site renders.
        \\
        \\/// One embedded file, by its repository path.
        \\pub const File = struct { path: []const u8, bytes: []const u8 };
        \\
    ) catch @panic("OOM");
    source.appendSlice(b.allocator, b.fmt("/// The engine version (src/version.zig).\npub const engine = \"{s}\";\n\n", .{engine_version.engine})) catch @panic("OOM");
    source.appendSlice(b.allocator, "/// Every file, root files first, then docs/ by name.\npub const files = [_]File{\n") catch @panic("OOM");
    for (paths.items) |path| {
        _ = files.addCopyFile(b.path(path), path);
        source.appendSlice(b.allocator, b.fmt("    .{{ .path = \"{s}\", .bytes = @embedFile(\"{s}\") }},\n", .{ path, path })) catch @panic("OOM");
    }
    source.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    const root = files.add("docs_bundle.zig", source.items);
    return b.createModule(.{ .root_source_file = root });
}
