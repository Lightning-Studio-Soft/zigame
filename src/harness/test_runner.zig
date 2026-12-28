//! Scripted play tests: `tests/*.lua` (docs/TESTING.md → "Play tests").
//!
//! ```lua
//! test("the player collects a coin", function(t)
//!   t.load("scenes/main.json")
//!   t.press("right", 0.5)
//!   t.press("jump")
//!   t.step(120)
//!   t.expect_near(t.entity("Player").x, 4.2, 0.5)
//!   t.expect(t.var("coins") == 1, "one coin should be collected")
//! end)
//! ```
//!
//! The file is Lua because that is the language the project's behaviour is
//! already written in, and because a test the agent writes must be a plain file
//! a human can read and edit. The DSL is deliberately small and **imperative in
//! frames**: `press` then `step` then assert. There is no waiting on wall-clock
//! time anywhere — a test is as deterministic as the simulation under it.
//!
//! This file owns the DSL and the runner loop; it reaches the engine only
//! through `Host`, a vtable `ops.Session` fills in. That keeps the runner in the
//! core tier (so `zig build test` covers it), keeps a fake host possible in its
//! own tests, and keeps the "one implementation behind three doors" rule: the
//! CLI's `zigame test`, the `run_tests` op and the MCP tool all run this.
const std = @import("std");
const zlua = @import("zlua");
const events_mod = @import("events.zig");
const input_mod = @import("input.zig");
const golden_mod = @import("golden.zig");
const bench_mod = @import("bench.zig");
const guards = @import("guards.zig");
const screen_tests = @import("screen_tests.zig");
const haptics = @import("../runtime/haptics.zig");
const limits = @import("../scripting/limits.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const Lua = zlua.Lua;
const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;

/// Simulation step every `t.press(action, seconds)` converts seconds with.
pub const fixed_dt: f64 = 1.0 / 60.0;

/// Events attached to a failure so the reader sees what led up to it.
pub const failure_event_count: usize = 20;

/// What the runner needs from the engine. `ops.Session` implements it; the
/// runner's own tests implement a fake.
pub const Host = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Back to the state a test starts from: the scene reloaded, play
        /// stopped, the event log and injected input cleared, frame 0.
        reset: *const fn (ctx: *anyopaque) anyerror!void,
        /// Load a project-relative scene and start it playing.
        loadScene: *const fn (ctx: *anyopaque, path: []const u8) anyerror!void,
        /// A test file is about to run: back to the scene the run started
        /// with, so no file leans on what the one before it loaded.
        beginFile: *const fn (ctx: *anyopaque) anyerror!void,
        /// Write the live world to `snapshots/<name>.json`.
        snapshot: *const fn (ctx: *anyopaque, name: []const u8) anyerror!void,
        /// Make `snapshots/<name>.json` the world (and the next Play's start).
        loadSnapshot: *const fn (ctx: *anyopaque, name: []const u8) anyerror!void,
        /// Queue an injection for the next stepped frame.
        inject: *const fn (ctx: *anyopaque, request: input_mod.Request) anyerror!void,
        /// Advance the simulation by `frames` fixed steps.
        step: *const fn (ctx: *anyopaque, frames: u32) anyerror!void,
        /// The entity with that name, or null.
        findEntity: *const fn (ctx: *anyopaque, name: []const u8) ?Entity,
        /// World position of an entity, or null when it has no Transform.
        entityPosition: *const fn (ctx: *anyopaque, entity: Entity) ?[3]f32,
        /// One component's fields as JSON (arena-allocated by the host).
        componentJson: *const fn (ctx: *anyopaque, allocator: Allocator, entity: Entity, component: []const u8) anyerror![]u8,
        /// A game variable by name, or null when the project has none.
        variable: *const fn (ctx: *anyopaque, name: []const u8) ?f64,
        /// Copy matching events into `out`, oldest first.
        collectEvents: *const fn (ctx: *anyopaque, filter: events_mod.Filter, out: []events_mod.Record) []events_mod.Record,
        /// Render to `.zigame/test-out/<name>.png`.
        screenshot: *const fn (ctx: *anyopaque, name: []const u8) anyerror!void,
        /// Pixel statistics over a rectangle of a freshly rendered frame.
        probe: *const fn (ctx: *anyopaque, rect: golden_mod.Rect) anyerror!golden_mod.Stats,
        /// Compare a rendered frame with `tests/golden/<name>.png`; when
        /// `update` the golden is rewritten and the result is a pass.
        goldenCompare: *const fn (ctx: *anyopaque, name: []const u8, tolerance: f64, update: bool) anyerror!golden_mod.Difference,
        /// The state digest right now.
        digest: *const fn (ctx: *anyopaque) u64,
        /// The current simulation frame.
        frame: *const fn (ctx: *anyopaque) u64,
        /// Milliseconds of the worst frame stepped so far in this test.
        worstFrameMs: *const fn (ctx: *anyopaque) f64,
        /// Nanoseconds this host's pictures have waited, since it began, for the
        /// graphics driver to compile shaders. Null: it does not say.
        compileNs: ?*const fn (ctx: *anyopaque) u64 = null,

        // ─── The game's flow (docs/TESTING.md -> "A whole game") ─────────
        // Optional: a host without them answers "not here" and the calls
        // fail the case with that sentence.

        /// What a game host does at launch: the start screens up, the
        /// player's options applied (`t.start_game()`).
        startGame: ?*const fn (ctx: *anyopaque) anyerror!void = null,
        /// Whether a screen is up and, when it is, the name of the widget the
        /// focus is on ("" for none), written into `buffer`.
        screen: ?*const fn (ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8 = null,
        /// The level being played, or null.
        level: ?*const fn (ctx: *anyopaque) ?LevelState = null,
        /// The `get_progress` document (allocated with `allocator`).
        progressJson: ?*const fn (ctx: *anyopaque, allocator: Allocator) anyerror![]u8 = null,
        /// What a game variable says, when it is one of words; null for any other.
        words: ?*const fn (ctx: *anyopaque, name: []const u8) ?[]const u8 = null,
        /// What is on a screen, read or worked by its name (`screen_tests.zig`). The
        /// answer lives in `arena`.
        byName: ?*const fn (ctx: *anyopaque, arena: Allocator, request: screen_tests.Ask) anyerror!screen_tests.Answer = null,
    };
};

/// The level being played, as `t.level()` reads it. `name` is borrowed for
/// the length of the call.
pub const LevelState = struct {
    number: u32,
    name: []const u8,
    /// Seconds of play in it (a pause does not count).
    time: f64,
    /// Completed: the time stands still.
    finished: bool,
};

/// Why a case did not run or did not pass.
pub const Outcome = enum { passed, failed, skipped };

/// One case's result. Strings are owned by the `RunResult`'s arena.
pub const CaseResult = struct {
    name: []const u8,
    /// Project-relative test file.
    file: []const u8,
    outcome: Outcome = .passed,
    /// The failing assertion, or the picture nobody looked at (`skipped`); "" when passed.
    message: []const u8 = "",
    /// Simulation frame the failure happened on.
    frame: u64 = 0,
    duration_ms: f64 = 0,
    /// The last events before the failure, as a JSON array; "[]" otherwise.
    events_json: []const u8 = "[]",
};

pub const RunResult = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    cases: []const CaseResult = &.{},
    duration_ms: f64 = 0,

    pub fn ok(self: RunResult) bool {
        return self.failed == 0;
    }
};

/// What one test file gave: its cases in order, and the counts.
pub const FileResult = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    cases: []CaseResult = &.{},

    pub fn deinit(self: *FileResult, allocator: Allocator) void {
        for (self.cases) |case| freeCase(allocator, case);
        if (self.cases.len != 0) allocator.free(self.cases);
        self.* = .{};
    }
};

/// **Someone who runs whole files meanwhile** (`ops/test_children.zig`: more
/// `zigame test` processes). This run goes through the files in order and
/// asks before each one; the helper takes them from the other end. Only a
/// suite whose files each stand alone (`filesStandAlone`) is shared out, so a
/// case gives the same result whoever runs it.
pub const Helper = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The files about to run, by name, in the run's order. Called once,
        /// before the first; false when the helper wants none of them.
        start: *const fn (ctx: *anyopaque, names: []const []const u8) bool,
        /// Take file `index` for this run; false when the helper has it.
        claim: *const fn (ctx: *anyopaque, index: usize) bool,
        /// Wait for file `index`, which the helper took. Null when it could
        /// not run it: this run then does.
        collect: *const fn (ctx: *anyopaque, allocator: Allocator, index: usize) error{OutOfMemory}!?FileResult,
    };
};

pub const Options = struct {
    /// The seconds a case gets when the caller names none.
    pub const default_timeout_seconds: f64 = guards.Watchdog.default_seconds;

    /// Absolute path of the directory holding the `*.lua` test files.
    dir: []const u8,
    /// Project-relative form of `dir`, for the report.
    dir_label: []const u8 = "tests",
    /// Only cases whose name or file contains this; empty runs all.
    filter: []const u8 = "",
    /// Rewrite golden PNGs instead of comparing against them.
    update_golden: bool = false,
    /// Wall-clock seconds one case may take before it is called a hang.
    timeout_seconds: f64 = guards.Watchdog.default_seconds,
    /// Whether `t.expect_frame_ms` may FAIL a case. Null asks the environment
    /// (`bench.timingTrust`), which is what production wants: assert on a
    /// developer's machine, measure-and-report on CI. Tests of the runner
    /// itself set it explicitly so they do not depend on where they run.
    assert_frame_budgets: ?bool = null,
    /// Largest test file read.
    max_file_bytes: usize = 1024 * 1024,
    /// Most bytes one test file's Lua state may hold. Past it an allocation
    /// fails inside the case's pcall and the case fails with Lua's "not enough
    /// memory" — the process that runs the tests (`zigame check`, the editor
    /// behind `run_tests`) is never the one to run out.
    memory_limit_bytes: usize = 256 * 1024 * 1024,
    /// Runs some of the files at the same time, in other processes.
    helper: ?Helper = null,
};

/// The Lua libraries a test file gets: the game scripts' own set
/// (`scripting/bindings.zig`), never `io`, `os`, `package` or `debug`. A
/// project's tests are a stranger's code as much as its scripts are, and
/// `zigame check` runs them.
const removed_base_globals = [_][:0]const u8{ "load", "loadfile", "dofile", "collectgarbage" };

/// VM instructions between two looks at the case's watchdog.
const watchdog_hook_interval: i32 = 10_000;

pub const Error = error{
    /// The tests directory does not exist.
    NoTestsDirectory,
    /// The Lua state could not be created.
    LuaStateFailed,
    OutOfMemory,
};

/// Run every `*.lua` file in `options.dir` (or the one file it names).
/// Results (and their strings) are allocated with `allocator`; free with
/// `freeResult`.
pub fn run(allocator: Allocator, io: std.Io, host: Host, options: Options) Error!RunResult {
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |path| allocator.free(path);
        files.deinit(allocator);
    }
    listFiles(allocator, io, options.dir, &files) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoTestsDirectory,
    };

    var cases: std.ArrayList(CaseResult) = .empty;
    errdefer {
        for (cases.items) |case| freeCase(allocator, case);
        cases.deinit(allocator);
    }
    var result = RunResult{};
    var total = guards.Watchdog.start(io, 0);

    const results = allocator.alloc(FileResult, files.items.len) catch return error.OutOfMemory;
    @memset(results, .{});
    defer {
        for (results) |*file| file.deinit(allocator);
        allocator.free(results);
    }
    try runFiles(allocator, io, host, options, files.items, results);
    // In the files' order, whoever ran them and whichever finished first.
    for (results) |*file| {
        result.passed += file.passed;
        result.failed += file.failed;
        result.skipped += file.skipped;
        cases.appendSlice(allocator, file.cases) catch return error.OutOfMemory;
        if (file.cases.len != 0) allocator.free(file.cases);
        file.cases = &.{};
    }
    result.duration_ms = total.elapsedSeconds() * 1000;
    result.cases = cases.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return result;
}

fn runFiles(allocator: Allocator, io: std.Io, host: Host, options: Options, files: []const []const u8, results: []FileResult) Error!void {
    const helper = options.helper orelse return runOwn(allocator, io, host, options, files, results, null);
    // A golden being rewritten, or files that share something: one by one.
    if (files.len < 2 or options.update_golden or !filesStandAlone(allocator, io, files)) {
        return runOwn(allocator, io, host, options, files, results, null);
    }
    const names = allocator.alloc([]const u8, files.len) catch return error.OutOfMemory;
    defer allocator.free(names);
    for (files, names) |path, *name| name.* = std.fs.path.basename(path);
    if (!helper.vtable.start(helper.ctx, names)) return runOwn(allocator, io, host, options, files, results, null);
    try runOwn(allocator, io, host, options, files, results, helper);
}

/// Run the files one by one, all of them or (with a `helper`) those it has
/// not taken; then wait for its own, and run what it could not.
fn runOwn(allocator: Allocator, io: std.Io, host: Host, options: Options, files: []const []const u8, results: []FileResult, shared: ?Helper) Error!void {
    const helper = shared orelse {
        for (files, results) |path, *file| try runFile(allocator, io, host, options, path, file);
        return;
    };
    const helped = allocator.alloc(bool, files.len) catch return error.OutOfMemory;
    defer allocator.free(helped);
    for (files, results, helped, 0..) |path, *file, *taken, index| {
        taken.* = !helper.vtable.claim(helper.ctx, index);
        if (!taken.*) try runFile(allocator, io, host, options, path, file);
    }
    for (files, results, helped, 0..) |path, *file, taken, index| {
        if (!taken) continue;
        if (try helper.vtable.collect(helper.ctx, allocator, index)) |given| file.* = given else try runFile(allocator, io, host, options, path, file);
    }
}

/// Whether each of `files` gives the same results run in a process of its own,
/// beside the others. Two files that touch snapshots can touch the same one,
/// and a frame budget wants the machine to itself.
pub fn filesStandAlone(allocator: Allocator, io: std.Io, files: []const []const u8) bool {
    var snapshots: u32 = 0;
    var writes_snapshots = false;
    for (files) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return false;
        defer allocator.free(source);
        if (std.mem.indexOf(u8, source, ".expect_frame_ms") != null) return false;
        if (std.mem.indexOf(u8, source, "snapshot") != null) snapshots += 1;
        if (std.mem.indexOf(u8, source, ".snapshot") != null) writes_snapshots = true;
    }
    return !writes_snapshots or snapshots < 2;
}

/// Free a `run` result.
pub fn freeResult(allocator: Allocator, result: RunResult) void {
    for (result.cases) |case| freeCase(allocator, case);
    if (result.cases.len != 0) allocator.free(result.cases);
}

pub fn freeCase(allocator: Allocator, case: CaseResult) void {
    allocator.free(case.name);
    allocator.free(case.file);
    if (case.message.len != 0) allocator.free(case.message);
    if (case.events_json.len != 0) allocator.free(case.events_json);
}

fn lessThanPath(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// `dir_path`'s test files in the order a run takes them: each path absolute
/// when the folder is, allocated with `allocator`.
pub fn listFiles(allocator: Allocator, io: std.Io, dir_path: []const u8, out: *std.ArrayList([]u8)) !void {
    try collectFiles(allocator, io, dir_path, out);
    std.mem.sort([]u8, out.items, {}, lessThanPath);
}

fn collectFiles(allocator: Allocator, io: std.Io, dir_path: []const u8, out: *std.ArrayList([]u8)) !void {
    if (std.mem.endsWith(u8, dir_path, ".lua")) {
        const named = std.Io.Dir.cwd().statFile(io, dir_path, .{}) catch return error.FileNotFound;
        if (named.kind == .file) {
            const copy = try allocator.dupe(u8, dir_path);
            errdefer allocator.free(copy);
            return out.append(allocator, copy);
        }
    }
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = dir.iterate();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".lua")) continue;
        const joined = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        errdefer allocator.free(joined);
        try out.append(allocator, joined);
    }
}

// ─── One file ────────────────────────────────────────────────────────────────

/// Registered by `test(name, fn)` while the file's top level runs.
const Case = struct {
    name: []u8,
    fn_ref: i32,
};

/// The runner state one file is executed with. Its address lives in the Lua
/// state's extra space, which is how the DSL functions find it.
pub const FileRunner = struct {
    allocator: Allocator,
    io: std.Io,
    host: Host,
    options: Options,
    lua: *Lua,
    /// Project-relative file name shown in results.
    label: []const u8,
    cases: std.ArrayList(Case) = .empty,
    /// Set by a failing assertion (owned; moved into the result).
    failure: ?[]u8 = null,
    /// Frame the failure happened on.
    failure_frame: u64 = 0,
    /// The first picture this case asks about that nobody looked at: it can fail, but not pass.
    unseen: ?[]u8 = null,
    /// The clock of whatever Lua is running now (the file's top level, then
    /// each case): the instruction hook stops Lua code that outlives it.
    watch: guards.Watchdog,
    /// `compileNs` when that clock started.
    compiled_before_ns: u64 = 0,

    pub fn fromState(lua: *Lua) *FileRunner {
        const extra = lua.getExtraSpace();
        var address: usize = 0;
        @memcpy(std.mem.asBytes(&address), extra[0..@sizeOf(usize)]);
        return @ptrFromInt(address);
    }

    fn stash(self: *FileRunner) void {
        const extra = self.lua.getExtraSpace();
        const address = @intFromPtr(self);
        @memcpy(extra[0..@sizeOf(usize)], std.mem.asBytes(&address));
    }

    fn startWatch(self: *FileRunner) void {
        self.watch = .start(self.io, self.options.timeout_seconds);
        self.compiled_before_ns = self.compileNs();
    }

    /// Whether what runs now has outlived its time. **What the driver took to
    /// compile the shaders of its pictures is not counted**: Direct3D 12,
    /// which draws on a Windows PC without a Vulkan driver, can take more than a minute
    /// for a game with large shaders of its own, and that says nothing of the game. A
    /// game that hangs compiles nothing.
    fn timeIsUp(self: *FileRunner) bool {
        self.watch.excused_ns = self.compileNs() -| self.compiled_before_ns;
        return self.watch.expired();
    }

    fn compileNs(self: *const FileRunner) u64 {
        const ask = self.host.vtable.compileNs orelse return 0;
        return ask(self.host.ctx);
    }

    /// A question about a picture stays open here. The case goes on, for its other questions still count.
    fn leaveUnseen(self: *FileRunner, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        if (self.unseen == null) self.unseen = try std.fmt.allocPrint(self.allocator, format, args);
    }

    fn setFailure(self: *FileRunner, text: []const u8) void {
        if (self.failure != null) return;
        self.failure = self.allocator.dupe(u8, text) catch null;
        self.failure_frame = self.host.vtable.frame(self.host.ctx);
    }
};

fn runFile(
    allocator: Allocator,
    io: std.Io,
    host: Host,
    options: Options,
    path: []const u8,
    result: *FileResult,
) Error!void {
    var cases: std.ArrayList(CaseResult) = .empty;
    // What ran before the memory did is the caller's to free with the rest.
    defer result.cases = cases.toOwnedSlice(allocator) catch blk: {
        for (cases.items) |case| freeCase(allocator, case);
        cases.deinit(allocator);
        break :blk &.{};
    };
    const label = std.fs.path.basename(path);
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(options.max_file_bytes)) catch |err| {
        try appendLoadFailure(allocator, &cases, result, label, "test file not read", @errorName(err));
        return;
    };
    defer allocator.free(source);

    // Declared before the state and never moved: the state keeps a pointer to it.
    var limiter = limits.MemoryLimiter{ .child = allocator, .limit = options.memory_limit_bytes };
    const lua = Lua.init(limiter.allocator()) catch return error.LuaStateFailed;
    defer lua.deinit();
    var runner = FileRunner{
        .allocator = allocator,
        .io = io,
        .host = host,
        .options = options,
        .lua = lua,
        .label = label,
        .watch = guards.Watchdog.start(io, options.timeout_seconds),
    };
    defer {
        for (runner.cases.items) |case| allocator.free(case.name);
        runner.cases.deinit(allocator);
        if (runner.failure) |text| allocator.free(text);
        if (runner.unseen) |text| allocator.free(text);
    }
    runner.stash();
    openSandbox(lua);
    installDsl(&runner);
    lua.setHook(zlua.wrap(watchdogHook), .{ .count = true }, watchdog_hook_interval);

    // The file's top level only registers cases; it must not touch the world.
    const chunk_name = std.fmt.allocPrintSentinel(allocator, "@{s}", .{label}, 0) catch return error.OutOfMemory;
    defer allocator.free(chunk_name);
    lua.loadBuffer(source, chunk_name, .text) catch {
        const text = lua.toString(-1) catch "syntax error";
        lua.pop(1);
        try appendLoadFailure(allocator, &cases, result, label, "syntax error", text);
        return;
    };
    runner.startWatch();
    lua.protectedCall(.{ .args = 0, .results = 0 }) catch {
        const text = lua.toString(-1) catch "error while registering tests";
        lua.pop(1);
        try appendLoadFailure(allocator, &cases, result, label, "test file failed to load", text);
        return;
    };
    // A picture asked about outside every test belongs to none of them: the file itself says that nobody looked.
    if (runner.unseen) |text| {
        runner.unseen = null;
        try appendForFile(allocator, &cases, result, label, .skipped, text);
    }

    host.vtable.beginFile(host.ctx) catch |err| {
        try appendLoadFailure(allocator, &cases, result, label, "the starting scene did not load", @errorName(err));
        return;
    };
    for (runner.cases.items) |case| {
        if (!matchesFilter(options.filter, case.name, label)) {
            result.skipped += 1;
            continue;
        }
        const outcome = try runCase(&runner, case);
        switch (outcome.outcome) {
            .passed => result.passed += 1,
            .failed => result.failed += 1,
            .skipped => result.skipped += 1,
        }
        cases.append(allocator, outcome) catch return error.OutOfMemory;
    }
}

fn matchesFilter(filter: []const u8, name: []const u8, file: []const u8) bool {
    if (filter.len == 0) return true;
    if (std.mem.indexOf(u8, name, filter) != null) return true;
    return std.mem.indexOf(u8, file, filter) != null;
}

fn appendLoadFailure(
    allocator: Allocator,
    cases: *std.ArrayList(CaseResult),
    result: *FileResult,
    label: []const u8,
    what: []const u8,
    detail: []const u8,
) Error!void {
    const message = std.fmt.allocPrint(allocator, "{s}: {s}", .{ what, firstLine(detail) }) catch return error.OutOfMemory;
    try appendForFile(allocator, cases, result, label, .failed, message);
}

/// What there is to say about a file and none of its tests, as a case with the file's name. `message` is the case's from here on.
fn appendForFile(
    allocator: Allocator,
    cases: *std.ArrayList(CaseResult),
    result: *FileResult,
    label: []const u8,
    outcome: Outcome,
    message: []u8,
) Error!void {
    errdefer allocator.free(message);
    const name = try allocator.dupe(u8, label);
    errdefer allocator.free(name);
    const file = try allocator.dupe(u8, label);
    errdefer allocator.free(file);
    const events = try allocator.dupe(u8, "[]");
    errdefer allocator.free(events);
    try cases.append(allocator, .{ .name = name, .file = file, .outcome = outcome, .message = message, .events_json = events });
    switch (outcome) {
        .passed => result.passed += 1,
        .failed => result.failed += 1,
        .skipped => result.skipped += 1,
    }
}

fn runCase(runner: *FileRunner, case: Case) Error!CaseResult {
    const allocator = runner.allocator;
    if (runner.failure) |text| {
        allocator.free(text);
        runner.failure = null;
    }
    if (runner.unseen) |text| {
        allocator.free(text);
        runner.unseen = null;
    }
    runner.startWatch();

    runner.host.vtable.reset(runner.host.ctx) catch |err| {
        runner.setFailure(@errorName(err));
    };

    const lua = runner.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    _ = lua.getIndexRaw(zlua.registry_index, case.fn_ref);
    _ = lua.getGlobal("t");
    const failed_in_lua = if (lua.protectedCall(.{ .args = 1, .results = 0 })) |_| false else |_| true;
    if (failed_in_lua and runner.failure == null) {
        const text = lua.toString(-1) catch "test failed";
        runner.setFailure(firstLine(text));
    }
    if (runner.failure == null and runner.timeIsUp()) {
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "the test ran for {d:.1} s without finishing (watchdog)", .{runner.watch.elapsedSeconds()}) catch "the test hung";
        runner.setFailure(text);
    }

    const passed = runner.failure == null;
    var result = CaseResult{
        .name = allocator.dupe(u8, case.name) catch return error.OutOfMemory,
        .file = allocator.dupe(u8, runner.label) catch return error.OutOfMemory,
        .outcome = if (!passed) .failed else if (runner.unseen != null) .skipped else .passed,
        .frame = runner.host.vtable.frame(runner.host.ctx),
        .duration_ms = runner.watch.elapsedSeconds() * 1000,
        .events_json = allocator.dupe(u8, "[]") catch return error.OutOfMemory,
    };
    if (passed) {
        result.message = runner.unseen orelse "";
        runner.unseen = null;
    } else {
        result.message = runner.failure.?;
        runner.failure = null;
        result.frame = runner.failure_frame;
        allocator.free(result.events_json);
        result.events_json = tailEventsJson(runner) catch (allocator.dupe(u8, "[]") catch return error.OutOfMemory);
    }
    return result;
}

/// The last `failure_event_count` events as a JSON array — what a reader needs
/// most and never has: what the game was doing just before the assertion.
fn tailEventsJson(runner: *FileRunner) ![]u8 {
    var records: [failure_event_count]events_mod.Record = undefined;
    const found = runner.host.vtable.collectEvents(runner.host.ctx, .{ .max = failure_event_count }, &records);
    var out: std.Io.Writer.Allocating = .init(runner.allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginArray();
    for (found) |*record| try events_mod.writeJson(&json, record);
    try json.endArray();
    return out.toOwnedSlice();
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return std.mem.trim(u8, text[0..end], " \t\r");
}

/// Open the game scripts' libraries and take out of the base library what
/// reads files or loads code (`load` would also take a binary chunk, which Lua
/// does not verify).
fn openSandbox(lua: *Lua) void {
    lua.openBase();
    lua.openTable();
    lua.openString();
    lua.openMath();
    lua.openCoroutine();
    lua.openUtf8();
    // The watchdog hook never runs inside C: bound the two functions that loop there.
    _ = limits.installBounds(lua);
    for (removed_base_globals) |name| {
        lua.pushNil();
        lua.setGlobal(name);
    }
}

/// Every `watchdog_hook_interval` instructions: stop Lua code that has run past
/// the case's watchdog. Only Lua time counts here — a long `t.step` is the
/// host's, and is measured after the case like before.
fn watchdogHook(lua: *Lua, event: zlua.Event, info: *zlua.DebugInfo) void {
    _ = event;
    _ = info;
    const runner = FileRunner.fromState(lua);
    if (!runner.timeIsUp()) return;
    var buffer: [128]u8 = undefined;
    const text: [:0]const u8 = std.mem.printSentinel(&buffer, "the test ran for {d:.1} s without finishing (watchdog)", .{runner.watch.elapsedSeconds()}, 0) catch "the test hung (watchdog)";
    lua.raiseErrorStr("%s", .{text.ptr});
}

// ─── The DSL ─────────────────────────────────────────────────────────────────

fn installDsl(runner: *FileRunner) void {
    const lua = runner.lua;
    lua.pushFunction(zlua.wrap(luaRegisterTest));
    lua.setGlobal("test");

    lua.newTable();
    setFn(lua, "load", luaLoad);
    setFn(lua, "snapshot", luaSnapshot);
    setFn(lua, "load_snapshot", luaLoadSnapshot);
    setFn(lua, "press", luaPress);
    setFn(lua, "hold", luaHold);
    setFn(lua, "release", luaRelease);
    setFn(lua, "key", luaKey);
    setFn(lua, "mouse", luaMouse);
    setFn(lua, "gamepad", luaGamepad);
    installPlayerTables(lua);
    setFn(lua, "plug_in", luaPlugIn);
    setFn(lua, "unplug", luaUnplug);
    setFn(lua, "join_screen", luaJoinScreen);
    setFn(lua, "join_press", luaJoinPress);
    setFn(lua, "step", luaStep);
    setFn(lua, "wait", luaWait);
    setFn(lua, "entity", luaEntity);
    setFn(lua, "component", luaComponent);
    setFn(lua, "var", luaVariable);
    setFn(lua, "events", luaEvents);
    setFn(lua, "rumbles", luaRumbles);
    setFn(lua, "expect", luaExpect);
    setFn(lua, "expect_near", luaExpectNear);
    setFn(lua, "expect_event", luaExpectEvent);
    setFn(lua, "screenshot", luaScreenshot);
    setFn(lua, "expect_pixels", luaExpectPixels);
    setFn(lua, "expect_golden", luaExpectGolden);
    setFn(lua, "expect_frame_ms", luaExpectFrameMs);
    setFn(lua, "digest", luaDigest);
    setFn(lua, "frame", luaFrame);
    setFn(lua, "log", luaLog);
    setFn(lua, "start_game", luaStartGame);
    setFn(lua, "screen", luaScreen);
    setFn(lua, "level", luaLevel);
    setFn(lua, "progress", luaProgress);
    screen_tests.install(lua);
    lua.setGlobal("t");
}

pub fn setFn(lua: *Lua, name: [:0]const u8, comptime function: anytype) void {
    lua.pushFunction(zlua.wrap(function));
    lua.setField(-2, name);
}

/// Longest failure a case shows.
const max_message: usize = 1100;

/// Raise a Lua error (unwinds to `protectedCall`; hold no Zig resources).
pub fn raise(lua: *Lua, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [max_message]u8 = undefined;
    const text: [:0]const u8 = std.mem.printSentinel(&buffer, format, args, 0) catch
        "assertion failed (message too long)";
    lua.raiseErrorStr("%s", .{text.ptr});
}

/// Record the failure on the runner (so the frame and the event tail are
/// captured at the moment it happened) and then unwind Lua.
pub fn fail(runner: *FileRunner, lua: *Lua, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [max_message]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch "assertion failed";
    runner.setFailure(text);
    raise(lua, "{s}", .{text});
}

fn hostCall(runner: *FileRunner, lua: *Lua, comptime what: []const u8, result: anytype) void {
    result catch |err| fail(runner, lua, what ++ " failed: {s}", .{@errorName(err)});
}

fn luaRegisterTest(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    lua.checkType(2, .function);
    const owned = runner.allocator.dupe(u8, name) catch raise(lua, "out of memory registering a test", .{});
    lua.pushValue(2);
    const fn_ref = lua.ref(zlua.registry_index);
    runner.cases.append(runner.allocator, .{ .name = owned, .fn_ref = fn_ref }) catch {
        runner.allocator.free(owned);
        raise(lua, "out of memory registering a test", .{});
    };
    return 0;
}

fn luaLoad(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const path = lua.checkString(1);
    hostCall(runner, lua, "t.load", runner.host.vtable.loadScene(runner.host.ctx, path));
    return 0;
}

fn luaSnapshot(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    hostCall(runner, lua, "t.snapshot", runner.host.vtable.snapshot(runner.host.ctx, name));
    return 0;
}

fn luaLoadSnapshot(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    hostCall(runner, lua, "t.load_snapshot", runner.host.vtable.loadSnapshot(runner.host.ctx, name));
    return 0;
}

/// Frames for a duration in seconds (at least one).
pub fn framesFromSeconds(seconds: ?f64) u32 {
    const value = seconds orelse fixed_dt;
    if (!(value > 0)) return 1;
    const frames = @round(value / fixed_dt);
    if (frames >= @as(f64, std.math.maxInt(u32))) return std.math.maxInt(u32);
    return @max(1, @as(u32, @intFromFloat(frames)));
}

// ─── Players (docs/NETWORKING.md -> "Players") ──────────────────────────────
//
// `t.player(n)` is a table with the same `press`, `hold`, `release`, `key`,
// `mouse` and `gamepad` as `t`, bound to player slot `n`: the SAME functions,
// carrying the slot as an upvalue (a plain `t.press` has none and reads as
// slot 1). Made once per file, so a test asking for one allocates nothing.

/// Install `player` on the `t` table at the top of the stack.
fn installPlayerTables(lua: *Lua) void {
    lua.createTable(input_mod.max_players, 0);
    var slot: u8 = 1;
    while (slot <= input_mod.max_players) : (slot += 1) {
        lua.createTable(0, 7);
        lua.pushInteger(slot);
        lua.setField(-2, "slot");
        setPlayerFn(lua, "press", luaPress, slot);
        setPlayerFn(lua, "hold", luaHold, slot);
        setPlayerFn(lua, "release", luaRelease, slot);
        setPlayerFn(lua, "key", luaKey, slot);
        setPlayerFn(lua, "mouse", luaMouse, slot);
        setPlayerFn(lua, "gamepad", luaGamepad, slot);
        lua.setIndex(-2, slot);
    }
    lua.setField(-2, "__players");
    setFn(lua, "player", luaPlayer);
}

fn setPlayerFn(lua: *Lua, name: [:0]const u8, comptime function: anytype, slot: u8) void {
    lua.pushInteger(slot);
    lua.pushClosure(zlua.wrap(function), 1);
    lua.setField(-2, name);
}

/// `t.player(n)` — the input functions bound to player slot `n`.
fn luaPlayer(lua: *Lua) i32 {
    const slot = lua.checkInteger(1);
    if (slot < 1 or slot > input_mod.max_players) raise(lua, "t.player: a player is 1 to {d}", .{input_mod.max_players});
    if (lua.getGlobal("t") != .table) raise(lua, "t.player: t is not a table", .{});
    if (lua.getField(-1, "__players") != .table) raise(lua, "t.player: the player tables are missing", .{});
    _ = lua.getIndex(-1, slot);
    return 1;
}

/// The player slot an input function is bound to: its upvalue, or 1 for the
/// plain `t.press` family, which has none.
fn slotOf(lua: *Lua) u8 {
    const raw = lua.toInteger(Lua.upvalueIndex(1)) catch return 1;
    return std.math.cast(u8, raw) orelse 1;
}

/// The index of an input function's first real argument: 2 when it was called
/// as a method on a player table (`t.player(2):press("jump")`), else 1.
fn argBase(lua: *Lua) i32 {
    return if (lua.typeOf(1) == .table) 2 else 1;
}

/// `t.plug_in(name)` — a controller is plugged in, and the game seats it as it
/// would a real one (docs/PROJECT_FORMAT.md -> "Gamepads"). They are numbered
/// from 1 in the order they came; one named like one that left is that one back.
fn luaPlugIn(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    if (name.len == 0) raise(lua, "t.plug_in: give the controller a name", .{});
    hostCall(runner, lua, "t.plug_in", runner.host.vtable.inject(runner.host.ctx, .{
        .kind = .controller,
        .name = name,
        .phase = .press,
        .player = 0,
    }));
    return 0;
}

/// `t.unplug(number)` — that controller leaves; its player waits for it.
fn luaUnplug(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    hostCall(runner, lua, "t.unplug", runner.host.vtable.inject(runner.host.ctx, .{
        .kind = .controller,
        .name = "",
        .phase = .release,
        .value = @floatCast(lua.checkNumber(1)),
        .player = 0,
    }));
    return 0;
}

/// `t.join_screen([minimum])` — put the join screen up, every seat empty, as a
/// person's Play of a game for two or more does; a play test is dealt
/// its seats otherwise. `minimum` is how many seats Start waits for (the
/// project's `input.join_minimum` if left out).
fn luaJoinScreen(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const minimum = lua.optInteger(1) orelse 0;
    if (minimum < 0 or minimum > 8) raise(lua, "t.join_screen: the minimum is 1 to 8 seats", .{});
    runner.host.vtable.inject(runner.host.ctx, .{
        .kind = .join,
        .name = "",
        .phase = .hold,
        .value = @floatFromInt(minimum),
        .player = 0,
    }) catch |err| switch (err) {
        // The one thing that keeps the screen down.
        error.UnknownInput => fail(runner, lua, "t.join_screen: the join screen is for 2 or more players, and this game has 1; set 2 first (\"local_players\": 2 in project.json's input block, or zigame.input.local_players(2) from the game)", .{}),
        else => fail(runner, lua, "t.join_screen failed: {s}", .{@errorName(err)}),
    };
    return 0;
}

/// `t.join_press(device[, button])` — device 0 (the keyboard) or controller
/// `device` presses `button` on the join screen: left out, it takes the next
/// free seat; `start` or `Return` plays; `east` or `Escape` gives it back. With
/// no screen up, in a game people join as it runs (`input.drop_in`), it takes a
/// place: the first device ever pressed is player 1's.
fn luaJoinPress(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const device = lua.checkInteger(1);
    if (device < 0 or device > 16) raise(lua, "t.join_press: the device is 0 (the keyboard) or a controller's number", .{});
    runner.host.vtable.inject(runner.host.ctx, .{
        .kind = .join,
        .name = lua.optString(2) orelse "",
        .phase = .press,
        .value = @floatFromInt(device),
        .player = 0,
    }) catch |err| switch (err) {
        error.UnknownInput => fail(runner, lua, "t.join_press: nothing took the press: the join screen is not up (t.join_screen() puts it up), or there is no controller {d} (t.plug_in plugs one in); in a game people join as it runs (\"drop_in\": true) every place is taken, or that device plays already", .{device}),
        else => fail(runner, lua, "t.join_press failed: {s}", .{@errorName(err)}),
    };
    return 0;
}

/// `t.press(action, seconds)` — press for a duration and step through it, so
/// the common case is one line and the frames are never forgotten.
fn luaPress(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const base = argBase(lua);
    const name = lua.checkString(base);
    const frames = framesFromSeconds(lua.optNumber(base + 1));
    injectNamed(runner, lua, name, .press, frames, slotOf(lua));
    hostCall(runner, lua, "t.press", runner.host.vtable.step(runner.host.ctx, frames));
    return 0;
}

fn luaHold(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    injectNamed(runner, lua, lua.checkString(argBase(lua)), .hold, 1, slotOf(lua));
    return 0;
}

fn luaRelease(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    injectNamed(runner, lua, lua.checkString(argBase(lua)), .release, 1, slotOf(lua));
    return 0;
}

/// `t.key("Space", seconds)` — the raw-key layer, below actions.
fn luaKey(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const base = argBase(lua);
    const name = lua.checkString(base);
    const frames = framesFromSeconds(lua.optNumber(base + 1));
    hostCall(runner, lua, "t.key", runner.host.vtable.inject(runner.host.ctx, .{
        .kind = .key,
        .name = name,
        .phase = .press,
        .frames = frames,
        .player = slotOf(lua),
    }));
    hostCall(runner, lua, "t.key", runner.host.vtable.step(runner.host.ctx, frames));
    return 0;
}

/// An action name when the input map knows it, a raw key otherwise — so
/// `t.hold("jump")` and `t.hold("Space")` both do what the reader expects.
fn injectNamed(runner: *FileRunner, lua: *Lua, name: []const u8, phase: input_mod.Phase, frames: u32, player: u8) void {
    // An ACTION first, because that is the vocabulary a game is written in;
    // a raw key only when the project's input map has no such action. Asking
    // the host rather than a table is what lets a project rename everything.
    const request = input_mod.Request{ .kind = .action, .name = name, .phase = phase, .frames = frames, .player = player };
    runner.host.vtable.inject(runner.host.ctx, request) catch {
        hostCall(runner, lua, "input injection", runner.host.vtable.inject(runner.host.ctx, .{
            .kind = .key,
            .name = name,
            .phase = phase,
            .frames = frames,
            .player = player,
        }));
    };
}

fn luaMouse(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const base = argBase(lua);
    const x: f32 = @floatCast(lua.checkNumber(base));
    const y: f32 = @floatCast(lua.checkNumber(base + 1));
    const button = lua.optString(base + 2);
    if (button) |name| {
        hostCall(runner, lua, "t.mouse", runner.host.vtable.inject(runner.host.ctx, .{
            .kind = .mouse_button,
            .name = name,
            .phase = .press,
            .frames = 1,
            .x = x,
            .y = y,
            .player = slotOf(lua),
        }));
    } else {
        hostCall(runner, lua, "t.mouse", runner.host.vtable.inject(runner.host.ctx, .{
            .kind = .mouse_move,
            .x = x,
            .y = y,
            .player = slotOf(lua),
        }));
    }
    return 0;
}

fn luaGamepad(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const base = argBase(lua);
    const name = lua.checkString(base);
    const value: f32 = @floatCast(lua.optNumber(base + 1) orelse 0);
    hostCall(runner, lua, "t.gamepad", runner.host.vtable.inject(runner.host.ctx, .{
        .kind = .gamepad_axis,
        .name = name,
        .value = value,
        .player = slotOf(lua),
    }));
    return 0;
}

fn luaStep(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const frames = std.math.lossyCast(u32, lua.optNumber(1) orelse 1);
    hostCall(runner, lua, "t.step", runner.host.vtable.step(runner.host.ctx, frames));
    return 0;
}

fn luaWait(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const frames = framesFromSeconds(lua.optNumber(1));
    hostCall(runner, lua, "t.wait", runner.host.vtable.step(runner.host.ctx, frames));
    return 0;
}

/// `t.entity("Player")` → `{ id, name, x, y, z }`, or nil when there is none.
fn luaEntity(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    const entity = runner.host.vtable.findEntity(runner.host.ctx, name) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 5);
    lua.pushInteger(@intCast(entity));
    lua.setField(-2, "id");
    _ = lua.pushString(name);
    lua.setField(-2, "name");
    const position = runner.host.vtable.entityPosition(runner.host.ctx, entity) orelse [3]f32{ 0, 0, 0 };
    lua.pushNumber(position[0]);
    lua.setField(-2, "x");
    lua.pushNumber(position[1]);
    lua.setField(-2, "y");
    lua.pushNumber(position[2]);
    lua.setField(-2, "z");
    return 1;
}

/// `t.component("Player", "Transform")` → the component's fields as a JSON
/// string. Deliberately a string: the DSL stays tiny, and a test that needs one
/// number reads it with `t.entity(...)` or a pattern match.
fn luaComponent(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const entity_name = lua.checkString(1);
    const component = lua.checkString(2);
    const entity = runner.host.vtable.findEntity(runner.host.ctx, entity_name) orelse
        fail(runner, lua, "there is no entity called \"{s}\"", .{entity_name});
    var arena: std.heap.ArenaAllocator = .init(runner.allocator);
    defer arena.deinit();
    const json = runner.host.vtable.componentJson(runner.host.ctx, arena.allocator(), entity, component) catch |err|
        fail(runner, lua, "\"{s}\" has no {s} ({s})", .{ entity_name, component, @errorName(err) });
    _ = lua.pushString(json);
    return 1;
}

fn luaVariable(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    const words = if (runner.host.vtable.words) |wordsOf| wordsOf(runner.host.ctx, name) else null;
    if (words) |text| {
        _ = lua.pushString(text);
    } else if (runner.host.vtable.variable(runner.host.ctx, name)) |value| {
        lua.pushNumber(value);
    } else {
        lua.pushNil();
    }
    return 1;
}

/// `t.events{ kind = "collision_begin", since = 10, max = 50 }` → an array of
/// `{ frame, kind, entity, name, detail }` tables.
fn luaEvents(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    var filter = events_mod.Filter{};
    if (!lua.isNoneOrNil(1)) {
        lua.checkType(1, .table);
        if (lua.getField(1, "kind") == .string) {
            const text = lua.toString(-1) catch "";
            filter.kind = events_mod.Kind.parse(text) orelse
                fail(runner, lua, "\"{s}\" is not an event kind", .{text});
        }
        lua.pop(1);
        if (lua.getField(1, "since") == .number) filter.since_frame = std.math.lossyCast(u64, lua.toNumber(-1) catch 0);
        lua.pop(1);
        if (lua.getField(1, "max") == .number) filter.max = @max(1, std.math.lossyCast(@TypeOf(filter.max), lua.toNumber(-1) catch 1));
        lua.pop(1);
    }
    var records: [256]events_mod.Record = undefined;
    filter.max = @min(filter.max, records.len);
    const found = runner.host.vtable.collectEvents(runner.host.ctx, filter, &records);
    lua.createTable(@intCast(found.len), 0);
    for (found, 1..) |*record, index| {
        lua.createTable(0, 5);
        lua.pushInteger(@intCast(record.frame));
        lua.setField(-2, "frame");
        _ = lua.pushString(record.kind.name());
        lua.setField(-2, "kind");
        if (record.entityId()) |entity| {
            lua.pushInteger(@intCast(entity));
        } else {
            lua.pushNil();
        }
        lua.setField(-2, "entity");
        _ = lua.pushString(record.entityName());
        lua.setField(-2, "name");
        _ = lua.pushString(record.detail());
        lua.setField(-2, "detail");
        lua.setIndex(-2, @intCast(index));
    }
    return 1;
}

/// `t.rumbles{ since = 10 }` → every `rumble` row as a table of NUMBERS:
/// `{ frame, low, high, seconds, pad, player, from, muted, entity, name, pattern,
/// strength, left, right }`, oldest first. `player` is whose controllers (1 unless
/// it says), `pad` the one controller named, or nil, `pattern` the one it played,
/// or nil (`low` and `high` are then the most it gets, `seconds` the whole of
/// it). A rumble is output nobody can see, so this
/// is how a test says "the hit shook the pad this hard, on this frame" without
/// picking a JSON string apart (docs/TESTING.md -> "Rumble").
fn luaRumbles(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    var filter = events_mod.Filter{ .kind = .rumble, .max = 256 };
    if (!lua.isNoneOrNil(1)) {
        lua.checkType(1, .table);
        if (lua.getField(1, "since") == .number) filter.since_frame = std.math.lossyCast(u64, lua.toNumber(-1) catch 0);
        lua.pop(1);
    }
    var records: [256]events_mod.Record = undefined;
    const found = runner.host.vtable.collectEvents(runner.host.ctx, filter, &records);
    lua.createTable(@intCast(found.len), 0);
    for (found, 1..) |*record, index| {
        const detail = haptics.parseDetail(record.detail()) orelse haptics.Detail{};
        lua.createTable(0, 10);
        lua.pushInteger(@intCast(record.frame));
        lua.setField(-2, "frame");
        lua.pushNumber(detail.low);
        lua.setField(-2, "low");
        lua.pushNumber(detail.high);
        lua.setField(-2, "high");
        lua.pushNumber(detail.seconds);
        lua.setField(-2, "seconds");
        if (detail.pad) |pad| lua.pushInteger(pad) else lua.pushNil();
        lua.setField(-2, "pad");
        lua.pushInteger(detail.player orelse 1);
        lua.setField(-2, "player");
        _ = lua.pushString(@tagName(detail.from));
        lua.setField(-2, "from");
        lua.pushBoolean(detail.muted);
        lua.setField(-2, "muted");
        if (record.entityId()) |entity| lua.pushInteger(@intCast(entity)) else lua.pushNil();
        lua.setField(-2, "entity");
        _ = lua.pushString(record.entityName());
        lua.setField(-2, "name");
        if (detail.pattern.len != 0) _ = lua.pushString(detail.pattern.slice()) else lua.pushNil();
        lua.setField(-2, "pattern");
        inline for (.{ "strength", "left", "right" }) |name| {
            lua.pushNumber(@field(detail, name));
            lua.setField(-2, name);
        }
        lua.setIndex(-2, @intCast(index));
    }
    return 1;
}

fn luaExpect(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    if (lua.toBoolean(1)) return 0;
    const message = lua.optString(2) orelse "expectation failed";
    fail(runner, lua, "{s}", .{message});
}

fn luaExpectNear(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const actual = lua.checkNumber(1);
    const expected = lua.checkNumber(2);
    const epsilon = lua.optNumber(3) orelse 0.001;
    const message = lua.optString(4) orelse "";
    if (@abs(actual - expected) <= epsilon) return 0;
    if (message.len != 0) {
        fail(runner, lua, "{s} (expected {d:.4} +- {d:.4}, got {d:.4})", .{ message, expected, epsilon, actual });
    }
    fail(runner, lua, "expected {d:.4} +- {d:.4}, got {d:.4}", .{ expected, epsilon, actual });
}

/// `t.expect_event("collision_begin", 60)` — an event of that kind within the
/// last N frames (default: since the test started).
fn luaExpectEvent(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const kind_text = lua.checkString(1);
    const kind = events_mod.Kind.parse(kind_text) orelse
        fail(runner, lua, "\"{s}\" is not an event kind", .{kind_text});
    const now = runner.host.vtable.frame(runner.host.ctx);
    const within = lua.optNumber(2);
    var filter = events_mod.Filter{ .kind = kind, .max = 256 };
    if (within) |frames| {
        const back = std.math.lossyCast(u64, frames);
        filter.since_frame = if (now > back) now - back else 0;
    }
    var records: [256]events_mod.Record = undefined;
    const found = runner.host.vtable.collectEvents(runner.host.ctx, filter, &records);
    if (found.len != 0) {
        lua.pushInteger(@intCast(found[found.len - 1].frame));
        return 1;
    }
    if (within) |frames| {
        fail(runner, lua, "no \"{s}\" event in the last {d} frames (now frame {d})", .{ kind_text, std.math.lossyCast(u64, frames), now });
    }
    fail(runner, lua, "no \"{s}\" event happened (now frame {d})", .{ kind_text, now });
}

/// `t.screenshot(name)` — evidence, not an assertion: where nothing draws (no
/// graphics card, or `--no-pictures`) there is no picture, and a test whose logic
/// passed still passes (run 4 of the dogfood game switched its tour pictures off to
/// keep `check` green).
fn luaScreenshot(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    runner.host.vtable.screenshot(runner.host.ctx, name) catch |err| {
        if (err == error.NotSupported) return 0; // no GPU here: not a failure
        fail(runner, lua, "t.screenshot failed: {s}", .{@errorName(err)});
    };
    return 0;
}

/// `t.expect_pixels({x=0,y=0,w=64,h=64}, {luma_min=0.1, luma_max=0.9})` —
/// "verify by numbers, not by eye". Where nothing draws, the case counts as skipped.
fn luaExpectPixels(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    var rect = golden_mod.Rect{};
    if (!lua.isNoneOrNil(1)) {
        lua.checkType(1, .table);
        rect.x = readRectField(lua, 1, "x");
        rect.y = readRectField(lua, 1, "y");
        rect.width = readRectField(lua, 1, "w");
        rect.height = readRectField(lua, 1, "h");
    }
    const stats = runner.host.vtable.probe(runner.host.ctx, rect) catch |err| {
        if (err == error.NotSupported) return leaveUnseen(runner, lua, "t.expect_pixels: " ++ nothing_draws, .{});
        fail(runner, lua, "t.expect_pixels could not render ({s})", .{@errorName(err)});
    };
    if (lua.isNoneOrNil(2)) return 0;
    lua.checkType(2, .table);
    checkRange(runner, lua, stats.luma_mean, 2, "luma_min", "luma_max", "mean luma");
    checkRange(runner, lua, stats.red_mean, 2, "red_min", "red_max", "mean red");
    checkRange(runner, lua, stats.green_mean, 2, "green_min", "green_max", "mean green");
    checkRange(runner, lua, stats.blue_mean, 2, "blue_min", "blue_max", "mean blue");
    return 0;
}

const nothing_draws = "nobody looked at the picture, for nothing draws here (no graphics card, or --no-pictures)";

fn leaveUnseen(runner: *FileRunner, lua: *Lua, comptime format: []const u8, args: anytype) i32 {
    runner.leaveUnseen(format, args) catch fail(runner, lua, "out of memory", .{});
    return 0;
}

fn readRectField(lua: *Lua, table_index: i32, key: [:0]const u8) u32 {
    defer lua.pop(1);
    if (lua.getField(table_index, key) != .number) return 0;
    const value = lua.toNumber(-1) catch 0;
    return std.math.lossyCast(u32, value);
}

fn checkRange(
    runner: *FileRunner,
    lua: *Lua,
    value: f64,
    table_index: i32,
    min_key: [:0]const u8,
    max_key: [:0]const u8,
    label: []const u8,
) void {
    if (lua.getField(table_index, min_key) == .number) {
        const minimum = lua.toNumber(-1) catch 0;
        lua.pop(1);
        if (value < minimum) fail(runner, lua, "{s} is {d:.3}, below the {d:.3} the test asked for", .{ label, value, minimum });
    } else lua.pop(1);
    if (lua.getField(table_index, max_key) == .number) {
        const maximum = lua.toNumber(-1) catch 0;
        lua.pop(1);
        if (value > maximum) fail(runner, lua, "{s} is {d:.3}, above the {d:.3} the test asked for", .{ label, value, maximum });
    } else lua.pop(1);
}

fn luaExpectGolden(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    const tolerance = lua.optNumber(2) orelse golden_mod.default_tolerance;
    const difference = runner.host.vtable.goldenCompare(runner.host.ctx, name, tolerance, runner.options.update_golden) catch |err| {
        if (err == error.NotSupported) return leaveUnseen(runner, lua, "t.expect_golden(\"{s}\"): " ++ nothing_draws, .{name});
        if (err == error.NoGolden) return leaveUnseen(runner, lua, "t.expect_golden(\"{s}\"): there is no {s}/{s}.png yet to compare with, and `zigame test` makes it", .{ name, golden_mod.golden_dir, name });
        fail(runner, lua, "t.expect_golden(\"{s}\") could not render ({s})", .{ name, @errorName(err) });
    };
    if (difference.ok) return 0;
    if (difference.size_mismatch) {
        fail(runner, lua, "golden \"{s}\" is a different size than the frame; delete it and rerun with --update-golden", .{name});
    }
    fail(runner, lua, "golden \"{s}\" differs: worst channel {d:.3} at ({d}, {d}), {d:.1}% of pixels changed (see .zigame/test-out/{s}.png)", .{
        name,
        difference.max_delta,
        difference.worst_x,
        difference.worst_y,
        difference.differing_ratio * 100,
        name,
    });
}

/// `t.expect_frame_ms(max)` — the worst frame so far against a budget.
///
/// Always MEASURED and always reported; only asserted where the clock means
/// something (`bench.clockVerdict`). Returns the number it measured, so a test
/// can print or compare it itself.
fn luaExpectFrameMs(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const budget = lua.checkNumber(1);
    const worst = runner.host.vtable.worstFrameMs(runner.host.ctx);
    lua.pushNumber(worst);

    // `clockVerdict`, not `timingTrust`: a machine another build is loading
    // (`ZIGAME_BUSY`) cannot hold a frame budget either.
    const verdict = bench_mod.clockVerdict();
    const asserting = runner.options.assert_frame_budgets orelse verdict.trusted;
    if (!asserting) {
        // Loud on purpose: the number belongs in the CI log even though it is
        // not allowed to fail the run.
        std.log.scoped(.@"test").info(
            "frame budget not asserted here ({s}): worst frame {d:.2} ms against a {d:.2} ms budget",
            .{ verdict.reason, worst, budget },
        );
        return 1;
    }
    if (worst <= budget) return 1;
    fail(runner, lua, "a frame took {d:.2} ms, over the {d:.2} ms budget", .{ worst, budget });
}

fn luaDigest(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    var buffer: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{x:0>16}", .{runner.host.vtable.digest(runner.host.ctx)}) catch "";
    _ = lua.pushString(text);
    return 1;
}

fn luaFrame(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    lua.pushInteger(@intCast(runner.host.vtable.frame(runner.host.ctx)));
    return 1;
}

// ─── The game's flow ─────────────────────────────────────────────────────────

/// `t.start_game()` — what a game host does at launch: the scene's start
/// screens come up and the player's options apply. `t.load` alone opens the
/// scene to work on, the way the editor does (docs/UI.md).
fn luaStartGame(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const call = runner.host.vtable.startGame orelse fail(runner, lua, "t.start_game: this host has no game start", .{});
    hostCall(runner, lua, "t.start_game", call(runner.host.ctx));
    return 0;
}

/// `t.screen("title")` — nil when that screen is not up, else `{ focus = name }`
/// (the widget the focus is on, "" for none).
fn luaScreen(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const name = lua.checkString(1);
    const call = runner.host.vtable.screen orelse fail(runner, lua, "t.screen: this host shows no screens", .{});
    var buffer: [96]u8 = undefined;
    const focus = call(runner.host.ctx, name, &buffer) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 1);
    _ = lua.pushString(focus);
    lua.setField(-2, "focus");
    return 1;
}

/// `t.level()` — `{ number, name, time, finished }` of the level being
/// played, or nil.
fn luaLevel(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const call = runner.host.vtable.level orelse fail(runner, lua, "t.level: this host plays no levels", .{});
    const state = call(runner.host.ctx) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 4);
    lua.pushInteger(@intCast(state.number));
    lua.setField(-2, "number");
    _ = lua.pushString(state.name);
    lua.setField(-2, "name");
    lua.pushNumber(state.time);
    lua.setField(-2, "time");
    lua.pushBoolean(state.finished);
    lua.setField(-2, "finished");
    return 1;
}

/// `t.progress()` — the `get_progress` document as a table: `levels` (each
/// `{ number, name, scene, unlocked, completed, best_time, best_score }`),
/// `current`, `level_time`, `volume` (bus -> share), `fullscreen`,
/// `render_scale` and `frame_rate`. A play
/// test plays from no progress, and what it earns is never written.
fn luaProgress(lua: *Lua) i32 {
    const runner = FileRunner.fromState(lua);
    const call = runner.host.vtable.progressJson orelse fail(runner, lua, "t.progress: this host keeps no progress", .{});
    var arena: std.heap.ArenaAllocator = .init(runner.allocator);
    defer arena.deinit();
    const json = call(runner.host.ctx, arena.allocator()) catch |err| fail(runner, lua, "t.progress failed: {s}", .{@errorName(err)});
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch
        fail(runner, lua, "t.progress: the host's answer is not JSON", .{});
    pushJson(lua, parsed, 0);
    return 1;
}

/// A JSON value as a Lua one (objects and arrays as tables, null as nil).
pub fn pushJson(lua: *Lua, value: std.json.Value, depth: usize) void {
    if (depth > 8) {
        lua.pushNil();
        return;
    }
    switch (value) {
        .null => lua.pushNil(),
        .bool => |flag| lua.pushBoolean(flag),
        .integer => |number| lua.pushInteger(@intCast(number)),
        .float => |number| lua.pushNumber(number),
        .number_string, .string => |text| _ = lua.pushString(text),
        .array => |array| {
            lua.createTable(@intCast(array.items.len), 0);
            for (array.items, 1..) |item, index| {
                pushJson(lua, item, depth + 1);
                lua.setIndex(-2, @intCast(index));
            }
        },
        .object => |object| {
            lua.createTable(0, @intCast(object.count()));
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                _ = lua.pushString(entry.key_ptr.*);
                pushJson(lua, entry.value_ptr.*, depth + 1);
                lua.setTable(-3);
            }
        },
    }
}

fn luaLog(lua: *Lua) i32 {
    const text = lua.toStringEx(1);
    std.log.scoped(.@"test").info("{s}", .{text});
    return 0;
}

test {
    _ = @import("test_runner_tests.zig");
}
