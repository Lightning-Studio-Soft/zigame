//! **`run_tests`** (docs/TESTING.md -> "Play tests"): the project's
//! `tests/*.lua` played against this session through the test host
//! `harness/test_runner.zig` drives, giving back the world it found.
//! `Session` wires the op into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const play_changes_mod = @import("play_changes.zig");
const png = @import("../image/png.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const scene_set_mod = @import("../scene/scene_set.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness_ops = @import("harness_ops.zig");
const input_ops = @import("input_ops.zig");
const named_hands = @import("named_hands.zig");
const prefab_ops = @import("prefab_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const story_ops = @import("story_ops.zig");
const test_children = @import("test_children.zig");
const tests_background = @import("tests_background.zig");
const variables_mod = @import("../components/variables.zig");
const prefab_mod = @import("../scene/prefab.zig");
const harness = @import("../harness/harness.zig");
const events_mod = harness.events;
const inject_mod = harness.input;
const golden_mod = harness.golden;
const test_runner = harness.test_runner;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Free a `runTests` result.
pub fn freeTestRunResult(allocator: Allocator, result: api.TestRunResult) void {
    for (result.cases) |case| {
        allocator.free(case.name);
        allocator.free(case.file);
        allocator.free(case.message);
        allocator.free(case.events_json);
    }
    if (result.cases.len != 0) allocator.free(result.cases);
}

// ─── Tests ───────────────────────────────────────────────────────────

const test_host_vtable = test_runner.Host.VTable{
    .reset = hostReset,
    .loadScene = hostLoadScene,
    .beginFile = hostBeginFile,
    .snapshot = hostSnapshot,
    .loadSnapshot = hostLoadSnapshot,
    .inject = hostInject,
    .step = hostStep,
    .findEntity = hostFindEntity,
    .entityPosition = hostEntityPosition,
    .componentJson = hostComponentJson,
    .variable = hostVariable,
    .words = hostWords,
    .collectEvents = hostCollectEvents,
    .screenshot = hostScreenshot,
    .probe = hostProbe,
    .goldenCompare = hostGoldenCompare,
    .digest = hostDigest,
    .frame = hostFrame,
    .worstFrameMs = hostWorstFrameMs,
    .compileNs = hostCompileNs,
    .startGame = gameflow_ops.hostStartGame,
    .screen = gameflow_ops.hostScreen,
    .level = gameflow_ops.hostLevel,
    .progressJson = gameflow_ops.hostProgressJson,
    .byName = named_hands.hostByName,
};

/// The test runner's view of this session.
pub fn testHost(self: *Session) test_runner.Host {
    return .{ .ctx = self, .vtable = &test_host_vtable };
}

/// Between two test cases: back to the state the last `t.load` /
/// `t.load_snapshot` established, frame 0, empty trace, nothing held.
/// A case must never inherit the previous one's world.
fn hostReset(ctx: *anyopaque) anyerror!void {
    const self = from(ctx);
    try self.ops().setPlayState(.stopped);
    if (self.play_start_override) |json| {
        // A snapshot is armed: come back to it, not to the scene file.
        var fresh = World.init(self.allocator);
        errdefer fresh.deinit();
        var diag = serialization.Diag{};
        try serialization.worldFromJsonDiag(self.allocator, &fresh, &self.registry, json, &diag);
        scene_file_ops.adoptWorld(self, fresh);
        self.photos.limits = self.photos.armed;
    } else if (self.scene_path != null) {
        try self.reloadScene();
    }
    harness_ops.resetHarness(self);
    gameflow_ops.newCase(self);
    try self.ops().setPlayState(.playing);
}

/// A test file starts where the run did: the scene open then, and the snapshot
/// armed then if one was. Nothing to do for a run's first file.
fn hostBeginFile(ctx: *anyopaque) anyerror!void {
    const self = from(ctx);
    const start = self.play_tests.start orelse return;
    const path = start.scene_path orelse return;
    const same_scene = if (self.scene_path) |open| std.mem.eql(u8, open, path) else false;
    if (same_scene and self.play_start_override == null and start.play_start_override == null) return;
    const armed: ?[]u8 = if (start.play_start_override) |json| try self.allocator.dupe(u8, json) else null;
    if (self.play_start_override) |json| self.allocator.free(json);
    self.play_start_override = armed;
    self.photos.armed = start.armed_photos;
    try self.ops().setPlayState(.stopped);
    if (!same_scene) try self.ops().loadScene(path);
}

fn hostLoadScene(ctx: *anyopaque, path: []const u8) anyerror!void {
    const self = from(ctx);
    try self.ops().loadScene(path);
    // Naming a scene disarms any snapshot a previous case loaded.
    if (self.play_start_override) |json| self.allocator.free(json);
    self.play_start_override = null;
    try self.ops().setPlayState(.playing);
}

fn hostSnapshot(ctx: *anyopaque, name: []const u8) anyerror!void {
    return from(ctx).ops().snapshot(.{ .name = name });
}

fn hostLoadSnapshot(ctx: *anyopaque, name: []const u8) anyerror!void {
    const self = from(ctx);
    try self.ops().loadSnapshot(name);
    try self.ops().setPlayState(.playing);
}

fn hostInject(ctx: *anyopaque, request: inject_mod.Request) anyerror!void {
    return inject(from(ctx), request);
}

/// One input of a play test: the game's on the next frame, a recording's, and in the trace.
pub fn inject(self: *Session, request: inject_mod.Request) anyerror!void {
    try self.submitInjection(request);
    if (self.recorder) |recording| try recording.addInput(self.frame, request);
    harness_ops.recordInjection(self, request);
}

/// The steps a test counts. What is left of a film it skipped is played at once
/// between two of them, as a frame of the host plays it.
fn hostStep(ctx: *anyopaque, frames: u32) anyerror!void {
    const self = from(ctx);
    const trips = self.error_trips;
    for (0..frames) |_| {
        try self.ops().step(1);
        // The frame that failed is the last (`pause_on_error`).
        if (self.error_trips != trips) return;
        story_ops.hurryToEnd(self);
    }
}

fn hostFindEntity(ctx: *anyopaque, name: []const u8) ?Entity {
    return from(ctx).findEntityByName(name);
}

fn hostEntityPosition(ctx: *anyopaque, entity: Entity) ?[3]f32 {
    const self = from(ctx);
    const transform = self.world.getComponent(entity, components.Transform) orelse return null;
    return .{ transform.position[0], transform.position[1], transform.position[2] };
}

fn hostComponentJson(ctx: *anyopaque, allocator: Allocator, entity: Entity, component: []const u8) anyerror![]u8 {
    const self = from(ctx);
    const meta = self.registry.getMetaByName(component) orelse return error.InvalidComponent;
    const ptr = self.world.getComponentByMeta(entity, meta) orelse return error.NotFound;
    return serialization.componentToJsonWith(allocator, meta, ptr, self.registry.extraFields(meta, ptr));
}

fn hostVariable(ctx: *anyopaque, name: []const u8) ?f64 {
    return variables_mod.getNumber(&from(ctx).world, name);
}

fn hostWords(ctx: *anyopaque, name: []const u8) ?[]const u8 {
    const table = variables_mod.tableConst(&from(ctx).world) orelse return null;
    const row = table.get(name) orelse return null;
    return if (row.kind == .text) row.getText() else null;
}

fn hostCollectEvents(ctx: *anyopaque, filter: events_mod.Filter, out: []events_mod.Record) []events_mod.Record {
    return from(ctx).event_log.collect(filter, out);
}

/// A test is about to look at a picture: start the GPU a host held back.
pub fn startRenderer(self: *Session) void {
    const late = self.play_tests.late_renderer orelse return;
    self.play_tests.late_renderer = null;
    if (self.renderer != null) return;
    if (late.start(late.ctx)) |renderer| self.setRenderer(renderer);
}

fn hostScreenshot(ctx: *anyopaque, name: []const u8) anyerror!void {
    const self = from(ctx);
    startRenderer(self);
    // Asked here: the op would log an error, and this is none.
    if (self.renderer == null) return error.NotSupported;
    const path = try std.fmt.allocPrint(self.allocator, "{s}/{s}.png", .{ golden_mod.output_dir, name });
    defer self.allocator.free(path);
    self.ops().screenshot(.{ .path = path }) catch |err| {
        // A check wants to know whether the game is right, not to have the file, and may look at a project it can't write to.
        // The op has logged why there is none.
        if (err == error.IoFailed and !self.play_tests.make_golden) return;
        return err;
    };
}

fn hostProbe(ctx: *anyopaque, rect: golden_mod.Rect) anyerror!golden_mod.Stats {
    const self = from(ctx);
    startRenderer(self);
    if (self.renderer == null) return error.NotSupported;
    const result = try harness_ops.opProbePixels(self, .{
        .x = rect.x,
        .y = rect.y,
        .width = rect.width,
        .height = rect.height,
    });
    return .{
        .pixels = result.pixels,
        .rect = .{ .x = result.x, .y = result.y, .width = result.width, .height = result.height },
        .luma_mean = result.luma_mean,
        .luma_min = result.luma_min,
        .luma_max = result.luma_max,
        .red_mean = result.red_mean,
        .green_mean = result.green_mean,
        .blue_mean = result.blue_mean,
        .alpha_mean = result.alpha_mean,
    };
}

/// Render, write what we saw under `.zigame/test-out/`, then compare with
/// `tests/golden/<name>.png` — or rewrite the golden when asked. Writing
/// the actual frame ALWAYS (pass or fail) is the point: a failure report
/// without the image is a failure report nobody can act on.
fn hostGoldenCompare(ctx: *anyopaque, name: []const u8, tolerance: f64, update: bool) anyerror!golden_mod.Difference {
    const self = from(ctx);
    startRenderer(self);
    const renderer = self.renderer orelse return error.NotSupported;
    const width: u32 = 640;
    const height: u32 = 360;
    const pixels = try renderer.renderSession(self.allocator, self, .game, width, height);
    defer self.allocator.free(pixels);

    const actual_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}.png", .{ golden_mod.output_dir, name });
    defer self.allocator.free(actual_path);
    // The comparison needs no file, and a project that can't be written to can still be looked at.
    writePng(self, actual_path, width, height, pixels) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => log.warn("what the test saw is not kept: {s}: {t}", .{ actual_path, err }),
    };

    const golden_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}.png", .{ golden_mod.golden_dir, name });
    defer self.allocator.free(golden_path);
    if (update) {
        try writePng(self, golden_path, width, height, pixels);
        log.info("golden updated: {s}", .{golden_path});
        return .{ .ok = true };
    }
    const absolute = try self.resolveInside(golden_path);
    defer self.allocator.free(absolute);
    const golden_bytes = std.Io.Dir.cwd().readFileAlloc(self.io, absolute, self.allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            if (!self.play_tests.make_golden) return error.NoGolden;
            // No golden yet: write it and pass, so the first run of a new
            // test records the reference instead of failing on its absence.
            try writePng(self, golden_path, width, height, pixels);
            log.info("golden created: {s} (first run)", .{golden_path});
            return .{ .ok = true };
        },
        else => return err,
    };
    defer self.allocator.free(golden_bytes);
    return golden_mod.compareGoldenPng(self.allocator, golden_bytes, pixels, width, height, tolerance);
}

/// Encode and write RGBA8 pixels to a project-relative PNG path.
fn writePng(self: *Session, relative: []const u8, width: u32, height: u32, pixels: []const u8) !void {
    const encoded = try png.encodeRgba(self.allocator, width, height, pixels);
    defer self.allocator.free(encoded);
    const absolute = try self.resolveInside(relative);
    defer self.allocator.free(absolute);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| try cwd.createDirPath(self.io, dir);
    try cwd.writeFile(self.io, .{ .sub_path = absolute, .data = encoded });
}

fn hostDigest(ctx: *anyopaque) u64 {
    return from(ctx).stateDigest();
}

fn hostFrame(ctx: *anyopaque) u64 {
    return from(ctx).frame;
}

fn hostWorstFrameMs(ctx: *anyopaque) f64 {
    return from(ctx).timings.worstFrameMs();
}

fn hostCompileNs(ctx: *anyopaque) u64 {
    const renderer = from(ctx).renderer orelse return 0;
    const ask = renderer.vtable.compileNs orelse return 0;
    return ask(renderer.ctx);
}

/// **The world `run_tests` puts back** — taken the way Play takes its
/// snapshot (the scene JSON, the scenes loaded and who belongs to which,
/// the open scene's name), plus what a test's scene loads replace: the
/// prefab texts the world was expanded from, the play-mode changes
/// waiting for Keep, and whether a snapshot arms the next Play.
pub const KeptWorld = struct {
    json: []u8,
    scene_set: scene_set_mod.Snapshot,
    scene_path: ?[]u8,
    prefabs: prefab_mod.Library,
    play_changes: play_changes_mod.PlayEditLog,
    play_start_override: ?[]u8,
    armed_photos: @import("photo_ops.zig").Limits,

    fn take(session: *Session) api.Error!KeptWorld {
        const allocator = session.allocator;
        const json = try serialization.worldToJson(allocator, &session.world, &session.registry);
        errdefer allocator.free(json);
        var scene_set = try scene_set_mod.capture(allocator, &session.scene_set, &session.world);
        errdefer scene_set.deinit(allocator);
        const scene_path: ?[]u8 = if (session.scene_path) |path| try allocator.dupe(u8, path) else null;
        errdefer if (scene_path) |path| allocator.free(path);
        const play_start_override: ?[]u8 = if (session.play_start_override) |armed| try allocator.dupe(u8, armed) else null;
        // Nothing below fails: the prefab texts move out whole, and the
        // tests' first load gives the session a library of its own.
        const prefabs = session.prefabs;
        session.prefabs = prefab_ops.newPrefabLibrary(session);
        return .{
            .json = json,
            .scene_set = scene_set,
            .scene_path = scene_path,
            .prefabs = prefabs,
            .play_changes = session.play_changes,
            .play_start_override = play_start_override,
            .armed_photos = session.photos.armed,
        };
    }

    /// Stop whatever the last test left playing and put the kept world
    /// back. Never fails: a world that could not be rebuilt leaves the
    /// last test's in place, with one line saying so.
    fn putBack(self: *KeptWorld, session: *Session) void {
        const allocator = session.allocator;
        session.ops().setPlayState(.stopped) catch {};
        var fresh = World.init(allocator);
        var diag = serialization.Diag{};
        const rebuilt = if (serialization.worldFromJsonDiag(allocator, &fresh, &session.registry, self.json, &diag)) true else |err| blk: {
            log.err("run_tests: the world before the tests could not be put back ({s}); the last test's stays", .{@errorName(err)});
            fresh.deinit();
            break :blk false;
        };
        if (rebuilt) {
            // The open scene's name first: `adoptWorld` makes it the base.
            if (session.scene_path) |old| allocator.free(old);
            session.scene_path = self.scene_path;
            self.scene_path = null;
            session.prefabs.deinit();
            session.prefabs = self.prefabs;
            scene_file_ops.adoptWorld(session, fresh);
            scene_set_mod.restore(&self.scene_set, &session.scene_set, &session.world) catch |err| {
                log.err("run_tests: the loaded scenes could not be put back ({s})", .{@errorName(err)});
            };
            session.play_changes = self.play_changes;
            if (session.play_start_override) |armed| allocator.free(armed);
            session.play_start_override = self.play_start_override;
            session.photos.armed = self.armed_photos;
            self.play_start_override = null;
        } else {
            self.prefabs.deinit();
        }
        allocator.free(self.json);
        self.scene_set.deinit(allocator);
        if (self.scene_path) |path| allocator.free(path);
        if (self.play_start_override) |armed| allocator.free(armed);
        self.* = undefined;
    }
};

/// `Session.play_tests`: what a run of the project's tests needs of its host.
pub const State = struct {
    /// Start more processes of this executable for a long suite
    /// (`test_children.zig`). Unset (a test, an embedder), every file runs here.
    exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    exe_len: usize = 0,
    /// Helper processes at most; null asks the machine's cores.
    helpers: ?usize = null,
    /// How long this session's own run goes on alone before they start.
    patience_ms: u32 = test_children.patience_ms,
    /// How a file is run elsewhere; a test hands in its own.
    launch: test_children.Launch = test_children.launchProcess,
    environ: ?*const std.process.Environ.Map = null,
    /// The agent's `run_tests` off the frame (`tests_background.zig`).
    jobs: tests_background.Jobs = .{},
    /// The GPU, started when a test first asks for a picture: opening it takes
    /// longer than most suites run (`zigame test`). Asked once.
    late_renderer: ?LateRenderer = null,
    /// Where the run in progress started (`hostBeginFile`).
    start: ?*const KeptWorld = null,
    /// `TestRunRequest.make_golden` of the run in progress.
    make_golden: bool = true,

    pub const LateRenderer = struct {
        ctx: *anyopaque,
        /// Null when there is no GPU here: a test that asks about a picture is skipped.
        start: *const fn (ctx: *anyopaque) ?ops_mod.Renderer,
    };

    /// Let long suites use this executable. Without its path they run here.
    pub fn allowHelpers(self: *State, io: std.Io) void {
        self.exe_len = std.process.executablePath(io, &self.exe_buffer) catch 0;
    }

    pub fn exePath(self: *const State) ?[]const u8 {
        return if (self.exe_len == 0) null else self.exe_buffer[0..self.exe_len];
    }
};

/// Whether another process can run this project's tests as this session would:
/// there is an executable to start, no native code loaded here (a helper runs
/// without, `--no-native`), and no armed snapshot, which is this session's and
/// no file on disk.
pub fn canRunElsewhere(self: *const Session) bool {
    return self.play_tests.exePath() != null and self.native == null and self.play_start_override == null;
}

/// Whether a test in this session can look at a picture.
pub fn hasPictures(self: *const Session) bool {
    return self.renderer != null or self.play_tests.late_renderer != null;
}

/// The helpers this session's run may have, or null.
fn childrenFor(self: *Session, request: api.TestRunRequest, dir: []const u8) ?test_children.Children {
    if (!canRunElsewhere(self)) return null;
    const exe_path = self.play_tests.exePath().?;
    const helpers = self.play_tests.helpers orelse test_children.helpersFor(std.Thread.getCpuCount() catch 1);
    if (helpers == 0 or test_children.projectSaves(self.allocator, self.io, self.project.root)) return null;
    return .{
        .io = self.io,
        .launch = self.play_tests.launch,
        .helpers = helpers,
        .patience_ms = self.play_tests.patience_ms,
        .command = .{
            .exe_path = exe_path,
            .root = self.project.root,
            .dir = dir,
            .filter = request.filter,
            // Set once the world is kept: a test's `t.load` frees the session's.
            .scene = null,
            .no_pictures = !hasPictures(self),
            .make_golden = request.make_golden,
            .environ = self.play_tests.environ,
        },
    };
}

/// The `runTests` op: `Session.ops()` calls it through the vtable.
pub fn opRunTests(ctx: *anyopaque, allocator: Allocator, request: api.TestRunRequest) api.Error!api.TestRunResult {
    const self = from(ctx);
    // A play test's rumbles are for its trace (`t.rumbles()`), not for the
    // hands of the person who asked the agent to run it.
    input_ops.silenceRumble(self);
    const device = self.haptics;
    self.haptics = null;
    defer self.haptics = device;
    // …and a failing script in a play test is the test's finding, not a
    // reason to freeze the run halfway (docs/TESTING.md -> "Time controls").
    const pausing = self.pause_on_error;
    self.pause_on_error = false;
    defer self.pause_on_error = pausing;
    const relative = if (request.dir.len == 0) "tests" else request.dir;
    const absolute = try self.resolveInside(relative);
    defer self.allocator.free(absolute);
    // Play tests step frames too; they are the harness's, not a person's,
    // and a slow case must not leave a budget warning behind.
    const perf_enabled = self.perf.enabled;
    self.perf.enabled = false;
    defer self.perf.enabled = perf_enabled;

    // ⚠ **The world the tests found comes back** (docs/TESTING.md → "Play
    // tests"). They run in THIS session and load scenes of their own, and
    // `run_tests` is on the agent's allowlist — its own verify loop — so
    // the last test's scene must never become the world a turn's
    // checkpoint saves. A running game is stopped first: its edit-mode
    // world is the one that comes back, unsaved edits and all.
    if (self.play_state != .stopped) try self.ops().setPlayState(.stopped);
    // A play test plays from no progress and keeps none: completing a
    // level in a test must not unlock it for the person running them.
    const progress_kept = gameflow_ops.beginScratch(self);
    defer gameflow_ops.endScratch(self, progress_kept);
    // …and no real controller: a test plugs in its own (`t.plug_in`).
    const controllers_kept = self.controllers;
    defer self.controllers = controllers_kept;
    // The project's map still says what the join screen's keys are (its
    // hands, its join actions, a rebound Start).
    self.controllers = .{ .players = self.input_map.local_players, .bindings = &self.input_map };
    var children: ?test_children.Children = childrenFor(self, request, relative);
    defer if (children) |*live| live.deinit();
    var kept = try KeptWorld.take(self);
    if (children) |*live| live.command.scene = kept.scene_path;
    const result = blk: {
        defer kept.putBack(self);
        self.play_tests.start = &kept;
        defer self.play_tests.start = null;
        self.play_tests.make_golden = request.make_golden;
        defer self.play_tests.make_golden = true;
        break :blk test_runner.run(allocator, self.io, testHost(self), .{
            .dir = absolute,
            .dir_label = relative,
            .filter = request.filter,
            .update_golden = request.update_golden,
            .helper = if (children) |*live| live.helper() else null,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoTestsDirectory => return fail("run_tests: no such directory", relative, error.NotFound),
            error.LuaStateFailed => return fail("run_tests", "the Lua state could not be created", error.NotSupported),
        };
    };
    errdefer test_runner.freeResult(allocator, result);
    return toApi(allocator, result);
}

/// The runner's result as the op answers it, the strings moved.
pub fn toApi(allocator: Allocator, result: test_runner.RunResult) error{OutOfMemory}!api.TestRunResult {
    const cases = try allocator.alloc(api.TestCaseResult, result.cases.len);
    for (result.cases, cases) |case, *out| {
        out.* = .{
            .name = case.name,
            .file = case.file,
            .outcome = switch (case.outcome) {
                .passed => .passed,
                .failed => .failed,
                .skipped => .skipped,
            },
            .message = case.message,
            .frame = case.frame,
            .duration_ms = case.duration_ms,
            .events_json = case.events_json,
        };
    }
    // The strings moved into `cases`; only the case array itself is freed.
    if (result.cases.len != 0) allocator.free(result.cases);
    log.info("tests: {d} passed, {d} failed, {d} skipped in {d:.0} ms", .{ result.passed, result.failed, result.skipped, result.duration_ms });
    return .{
        .passed = result.passed,
        .failed = result.failed,
        .skipped = result.skipped,
        .duration_ms = result.duration_ms,
        .cases = cases,
    };
}
