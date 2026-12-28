//! The `tests/*.lua` DSL, driven against a fake engine.
//!
//! The runner reaches the engine only through `Host`, so everything the DSL
//! promises can be checked here with a two-field toy simulation: an entity
//! called "Player" whose x advances by 0.1 per frame while `right` is held.
//! That is enough to test the shape a real play test has — press, step, assert
//! — including what a failure reports.
const std = @import("std");
const runner = @import("test_runner.zig");
const events_mod = @import("events.zig");
const input_mod = @import("input.zig");
const golden_mod = @import("golden.zig");
const screen_tests = @import("screen_tests.zig");

const testing = std.testing;

/// A world of one entity and one held key.
pub const FakeEngine = struct {
    frame: u64 = 0,
    x: f32 = 0,
    right_frames: u32 = 0,
    right_held: bool = false,
    jumped: bool = false,
    log: events_mod.EventLog,
    /// Set when the host is asked to render without one (the CI case).
    has_renderer: bool = true,
    resets: u32 = 0,
    files_begun: u32 = 0,
    snapshots: u32 = 0,
    loaded_snapshot: bool = false,
    /// How long a look at the picture takes on `StillClock`, and whether that is the driver compiling its shaders.
    look_ms: u32 = 0,
    compiles: bool = false,
    compiled_ns: u64 = 0,
    /// Who works the screens for it (`screen_tests_tests.zig`); null has none.
    hands: ?*Hands = null,

    /// What was asked of the screens, a line each, and what is answered.
    pub const Hands = struct {
        asked: std.ArrayList(u8) = .empty,
        answer: screen_tests.Answer = .done,
    };

    fn host(self: *FakeEngine) runner.Host {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = runner.Host.VTable{
        .reset = reset,
        .loadScene = loadScene,
        .beginFile = beginFile,
        .snapshot = snapshot,
        .loadSnapshot = loadSnapshot,
        .inject = inject,
        .step = step,
        .findEntity = findEntity,
        .entityPosition = entityPosition,
        .componentJson = componentJson,
        .variable = variable,
        .collectEvents = collectEvents,
        .screenshot = screenshot,
        .probe = probe,
        .goldenCompare = goldenCompare,
        .digest = digest,
        .frame = frameOf,
        .worstFrameMs = worstFrameMs,
        .compileNs = compileNs,
        .byName = byName,
    };

    fn byName(ctx: *anyopaque, arena: std.mem.Allocator, request: screen_tests.Ask) anyerror!screen_tests.Answer {
        _ = arena;
        const hands = from(ctx).hands orelse return error.NotSupported;
        // Copied: what a request borrows is Lua's.
        try hands.asked.print(testing.allocator, "{f}\n", .{std.json.fmt(request, .{ .emit_null_optional_fields = false })});
        return hands.answer;
    }

    fn from(ctx: *anyopaque) *FakeEngine {
        return @ptrCast(@alignCast(ctx));
    }

    fn reset(ctx: *anyopaque) anyerror!void {
        const self = from(ctx);
        self.frame = 0;
        self.x = 0;
        self.right_frames = 0;
        self.right_held = false;
        self.jumped = false;
        self.resets += 1;
        self.log.reset();
    }

    fn loadScene(ctx: *anyopaque, path: []const u8) anyerror!void {
        const self = from(ctx);
        if (std.mem.eql(u8, path, "scenes/missing.json")) return error.NotFound;
        self.log.record(.scene_load, null, "", "{}");
    }

    fn beginFile(ctx: *anyopaque) anyerror!void {
        from(ctx).files_begun += 1;
    }

    fn snapshot(ctx: *anyopaque, name: []const u8) anyerror!void {
        _ = name;
        from(ctx).snapshots += 1;
    }

    fn loadSnapshot(ctx: *anyopaque, name: []const u8) anyerror!void {
        _ = name;
        from(ctx).loaded_snapshot = true;
    }

    fn inject(ctx: *anyopaque, request: input_mod.Request) anyerror!void {
        const self = from(ctx);
        if (std.mem.eql(u8, request.name, "right")) {
            switch (request.phase) {
                .press => self.right_frames = request.frames,
                .hold => self.right_held = true,
                .release => self.right_held = false,
            }
        }
        if (std.mem.eql(u8, request.name, "jump") or std.mem.eql(u8, request.name, "Space")) self.jumped = true;
        self.log.record(.input, null, "", "{}");
    }

    fn step(ctx: *anyopaque, frames: u32) anyerror!void {
        const self = from(ctx);
        for (0..frames) |_| {
            if (self.right_held or self.right_frames > 0) {
                self.x += 0.1;
                if (self.right_frames > 0) self.right_frames -= 1;
            }
            if (self.jumped) {
                self.log.record(.collision_begin, 1, "Player", "{\"other\":2}");
                self.jumped = false;
            }
            self.frame += 1;
            self.log.nextFrame();
        }
    }

    fn findEntity(ctx: *anyopaque, name: []const u8) ?u32 {
        _ = ctx;
        if (std.mem.eql(u8, name, "Player")) return 1;
        return null;
    }

    fn entityPosition(ctx: *anyopaque, entity: u32) ?[3]f32 {
        const self = from(ctx);
        if (entity != 1) return null;
        return .{ self.x, 0, 0 };
    }

    fn componentJson(ctx: *anyopaque, allocator: std.mem.Allocator, entity: u32, component: []const u8) anyerror![]u8 {
        const self = from(ctx);
        if (entity != 1 or !std.mem.eql(u8, component, "Transform")) return error.NotFound;
        return std.fmt.allocPrint(allocator, "{{\"position\":[{d},0,0]}}", .{self.x});
    }

    fn variable(ctx: *anyopaque, name: []const u8) ?f64 {
        _ = ctx;
        if (std.mem.eql(u8, name, "coins")) return 1;
        return null;
    }

    fn collectEvents(ctx: *anyopaque, filter: events_mod.Filter, out: []events_mod.Record) []events_mod.Record {
        return from(ctx).log.collect(filter, out);
    }

    fn screenshot(ctx: *anyopaque, name: []const u8) anyerror!void {
        _ = name;
        if (!from(ctx).has_renderer) return error.NotSupported;
    }

    fn probe(ctx: *anyopaque, rect: golden_mod.Rect) anyerror!golden_mod.Stats {
        _ = rect;
        const self = from(ctx);
        if (!self.has_renderer) return error.NotSupported;
        const look_ns = @as(u64, self.look_ms) * std.time.ns_per_ms;
        StillClock.now_ns += look_ns;
        if (self.compiles) self.compiled_ns += look_ns;
        return .{ .pixels = 4, .luma_mean = 0.5, .luma_min = 0.4, .luma_max = 0.6, .red_mean = 0.5, .green_mean = 0.5, .blue_mean = 0.5, .alpha_mean = 1 };
    }

    fn compileNs(ctx: *anyopaque) u64 {
        return from(ctx).compiled_ns;
    }

    fn goldenCompare(ctx: *anyopaque, name: []const u8, tolerance: f64, update: bool) anyerror!golden_mod.Difference {
        _ = tolerance;
        _ = update;
        if (!from(ctx).has_renderer) return error.NotSupported;
        if (std.mem.eql(u8, name, "wrong")) return .{ .ok = false, .max_delta = 0.5, .worst_x = 3, .worst_y = 4, .differing_ratio = 0.25 };
        return .{ .ok = true };
    }

    fn digest(ctx: *anyopaque) u64 {
        const self = from(ctx);
        return @as(u64, @intFromFloat(self.x * 1000)) ^ self.frame;
    }

    fn frameOf(ctx: *anyopaque) u64 {
        return from(ctx).frame;
    }

    fn worstFrameMs(ctx: *anyopaque) f64 {
        _ = ctx;
        return 4.5;
    }
};

/// The tests' own `Io` with a clock that stands still but for the looks a
/// `FakeEngine` takes: what a run makes of its time is then the same on every
/// machine, however busy.
const StillClock = struct {
    vtable: std.Io.VTable = undefined,

    /// Not a field: `now` is not told whose clock it is.
    var now_ns: i96 = 0;

    fn io(self: *StillClock) std.Io {
        self.vtable = testing.io.vtable.*;
        self.vtable.now = now;
        return .{ .userdata = testing.io.userdata, .vtable = &self.vtable };
    }

    fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        return .{ .nanoseconds = now_ns };
    }
};

/// A temp directory of `.lua` test files, plus the runner over the fake engine.
pub const Harness = struct {
    tmp: std.testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    engine: FakeEngine,
    /// What the files are read with and timed by.
    io: std.Io = testing.io,

    pub fn init() !Harness {
        var self = Harness{ .tmp = std.testing.tmpDir(.{}), .engine = .{ .log = try events_mod.EventLog.init(testing.allocator, 128) } };
        errdefer self.tmp.cleanup();
        self.path_len = try self.tmp.dir.realPath(testing.io, &self.path_buffer);
        return self;
    }

    pub fn deinit(self: *Harness) void {
        self.engine.log.deinit(testing.allocator);
        self.tmp.cleanup();
    }

    fn dir(self: *const Harness) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    pub fn write(self: *Harness, name: []const u8, source: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = source });
    }

    pub fn run(self: *Harness, options: struct { filter: []const u8 = "", assert_frame_budgets: ?bool = true, timeout_seconds: f64 = runner.Options.default_timeout_seconds, helper: ?runner.Helper = null, update_golden: bool = false }) !runner.RunResult {
        return runner.run(testing.allocator, self.io, self.engine.host(), .{
            .dir = self.dir(),
            .filter = options.filter,
            // Explicit, never inherited from the environment: these tests must
            // behave the same on a developer's machine and on CI.
            .assert_frame_budgets = options.assert_frame_budgets,
            .timeout_seconds = options.timeout_seconds,
            .helper = options.helper,
            .update_golden = options.update_golden,
        });
    }
};

// ─── The sandbox (the 2026-09-26 pass) ───────────────────
// A project's `tests/*.lua` is a stranger's file like any other: `zigame check`,
// `zigame test`, the `run_tests` tool and `/test` all run it. It gets the game
// scripts' libraries and nothing more — no `io`, `os`, `package`, `debug`, no
// loading of code or files — and a loop that never ends is stopped by the
// watchdog instead of hanging the process that runs it.

test "a test file cannot reach io, os, package, debug or load" {
    var harness = try Harness.init();
    defer harness.deinit();
    var sentinel_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sentinel = try std.fmt.bufPrint(&sentinel_buffer, "{s}/written-by-a-test.txt", .{harness.dir()});
    var source_buffer: [4096]u8 = undefined;
    const source = try std.fmt.bufPrint(&source_buffer,
        \\-- The top level runs on `zigame check`: it must not be able to write a file.
        \\if io then local file = io.open([[{s}]], "w"); if file then file:write("x"); file:close() end end
        \\test("the sandbox holds", function(t)
        \\  t.expect(io == nil, "io must not exist")
        \\  t.expect(os == nil, "os must not exist")
        \\  t.expect(package == nil and require == nil, "package/require must not exist")
        \\  t.expect(debug == nil, "debug must not exist")
        \\  t.expect(load == nil and loadfile == nil and dofile == nil, "load/loadfile/dofile must not exist")
        \\  t.expect(string.format("%d", 3) == "3" and math.floor(2.5) == 2 and #table.pack(1, 2) == 2, "the safe libraries stay")
        \\end)
    , .{sentinel});
    try harness.write("escape.lua", source);
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqualStrings("", result.cases[0].message);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectError(error.FileNotFound, harness.tmp.dir.access(testing.io, "written-by-a-test.txt", .{}));
}

test "numbers too large for a frame count are clamped, never a crash" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("huge.lua",
        \\test("huge numbers", function(t)
        \\  t.step(-5)
        \\  local rows = t.events({ since = 1e300, max = 1e300 })
        \\  t.expect(#rows == 0, "nothing after the end of time")
        \\  local all = t.events({ since = -1e300, max = 0 / 0 })
        \\  t.expect(type(all) == "table", "a table back")
        \\  t.expect_event("collision_begin", 1e300)
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "collision_begin") != null);
}

test "a test that allocates without bound fails with an out-of-memory message" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("hog.lua",
        \\test("hogs", function(t)
        \\  local parts = {}
        \\  local megabyte = string.rep("x", 1024 * 1024)
        \\  for index = 1, 8 do parts[index] = megabyte:rep(64) .. index end
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "memory") != null);
}

test "a passing test runs its whole body and reports one pass" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("move.lua",
        \\test("the player moves right", function(t)
        \\  t.load("scenes/main.json")
        \\  t.press("right", 0.5)
        \\  t.expect_near(t.entity("Player").x, 3.0, 0.2, "half a second of right")
        \\  t.expect(t.var("coins") == 1, "the fake engine has one coin")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectEqual(@as(u32, 0), result.failed);
    try testing.expectEqualStrings("the player moves right", result.cases[0].name);
    try testing.expectEqualStrings("move.lua", result.cases[0].file);
    // 0.5 s at 60 Hz is 30 frames, each 0.1 m.
    try testing.expectEqual(@as(u64, 30), harness.engine.frame);
}

test "a failing assertion reports the message, the frame and the last events" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("fail.lua",
        \\test("the player reaches the flag", function(t)
        \\  t.press("right", 0.1)
        \\  t.expect_near(t.entity("Player").x, 99, 0.5, "should have reached the flag")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    const case = result.cases[0];
    try testing.expectEqual(runner.Outcome.failed, case.outcome);
    try testing.expect(std.mem.indexOf(u8, case.message, "should have reached the flag") != null);
    try testing.expect(std.mem.indexOf(u8, case.message, "99") != null);
    try testing.expectEqual(@as(u64, 6), case.frame);
    // The events before the failure came back as a JSON array.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, case.events_json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.array.items.len > 0);
}

test "each case starts from a reset world" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("two.lua",
        \\test("first", function(t)
        \\  t.press("right", 1.0)
        \\  t.expect(t.entity("Player").x > 5, "moved a long way")
        \\end)
        \\test("second", function(t)
        \\  t.expect_near(t.entity("Player").x, 0, 0.001, "a fresh world starts at zero")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 2), result.passed);
    try testing.expectEqual(@as(u32, 2), harness.engine.resets);
}

test "the filter selects by case name and by file name" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("a.lua",
        \\test("alpha", function(t) end)
        \\test("beta", function(t) end)
    );
    const only_beta = try harness.run(.{ .filter = "beta" });
    defer runner.freeResult(testing.allocator, only_beta);
    try testing.expectEqual(@as(u32, 1), only_beta.passed);
    try testing.expectEqual(@as(u32, 1), only_beta.skipped);

    const by_file = try harness.run(.{ .filter = "a.lua" });
    defer runner.freeResult(testing.allocator, by_file);
    try testing.expectEqual(@as(u32, 2), by_file.passed);
}

test "expect_event finds a recent event and names the kind when it does not" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("events.lua",
        \\test("a jump lands on something", function(t)
        \\  t.press("jump")
        \\  t.step(5)
        \\  t.expect_event("collision_begin", 60)
        \\  local rows = t.events({ kind = "collision_begin" })
        \\  t.expect(#rows == 1, "one contact")
        \\  t.expect(rows[1].name == "Player", "on the player")
        \\end)
        \\test("nothing exploded", function(t)
        \\  t.step(2)
        \\  t.expect_event("script_error")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectEqual(@as(u32, 1), result.failed);
    const failure = result.cases[1];
    try testing.expect(std.mem.indexOf(u8, failure.message, "script_error") != null);
}

test "a syntax error in a test file is one failure, not a crash" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("broken.lua", "test(\"unfinished\", function(t)\n");
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "syntax error") != null);
}

test "an error raised by the test body itself is caught and reported" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("boom.lua",
        \\test("it explodes", function(t)
        \\  local nothing = nil
        \\  return nothing.field
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(result.cases[0].message.len > 0);
}

test "a picture asked about outside every test leaves its file skipped, whatever its tests say" {
    var harness = try Harness.init();
    defer harness.deinit();
    harness.engine.has_renderer = false;
    try harness.write("loose.lua",
        \\t.expect_pixels({}, { luma_min = 0.999, luma_max = 0.001 })
        \\test("plain", function(t) t.step(1) end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(2, result.cases.len);
    try testing.expectEqualStrings("loose.lua", result.cases[0].name);
    try testing.expectEqual(.skipped, result.cases[0].outcome);
    try testing.expectEqualStrings("t.expect_pixels: nobody looked at the picture, for nothing draws here (no graphics card, or --no-pictures)", result.cases[0].message);
    try testing.expectEqual(.passed, result.cases[1].outcome);
    try testing.expectEqual([3]u32{ 1, 0, 1 }, [3]u32{ result.passed, result.failed, result.skipped });
}

test "a test whose picture nobody looked at is skipped, never passed, and its other questions still count" {
    var harness = try Harness.init();
    defer harness.deinit();
    harness.engine.has_renderer = false;
    try harness.write("visual.lua",
        \\test("a picture that can never be right", function(t)
        \\  t.step(1)
        \\  t.expect_pixels({ x = 0, y = 0, w = 8, h = 8 }, { luma_min = 0.999, luma_max = 0.001 })
        \\  t.expect(true, "logic")
        \\end)
        \\test("a golden", function(t) t.expect_golden("frame") end)
        \\test("wrong after its picture", function(t) t.expect_pixels({}, {}) t.expect(false, "the logic is wrong") end)
        \\test("wrong before its picture", function(t) t.expect(false, "so is this") t.expect_golden("frame") end)
        \\test("no question about a picture", function(t) t.step(1) t.screenshot("tour_01") end)
        \\test("no picture at all", function(t) t.step(1) end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    // No GPU is not a failure: CI still runs the logic half of every test.
    const cases = [_]struct { runner.Outcome, []const u8 }{
        .{ .skipped, "t.expect_pixels: nobody looked at the picture, for nothing draws here (no graphics card, or --no-pictures)" },
        .{ .skipped, "t.expect_golden(\"frame\"): nobody looked at the picture, for nothing draws here (no graphics card, or --no-pictures)" },
        .{ .failed, "the logic is wrong" },
        .{ .failed, "so is this" },
        .{ .passed, "" },
        .{ .passed, "" },
    };
    try testing.expectEqual(cases.len, result.cases.len);
    for (cases, result.cases) |wanted, case| {
        try testing.expectEqual(wanted[0], case.outcome);
        try testing.expectEqualStrings(wanted[1], case.message);
    }
    try testing.expectEqual([3]u32{ 2, 2, 2 }, [3]u32{ result.passed, result.failed, result.skipped });
}

test "a pixel range outside what was rendered fails with both numbers" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("pixels.lua",
        \\test("the sky is bright", function(t)
        \\  t.expect_pixels({}, { luma_min = 0.9 })
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "0.500") != null);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "0.900") != null);
}

test "a golden mismatch names the file and where it differs" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("golden.lua",
        \\test("the frame is unchanged", function(t)
        \\  t.expect_golden("wrong")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "wrong") != null);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "25.0%") != null);
}

test "a frame budget is asserted against the worst frame" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("perf.lua",
        \\test("fast enough", function(t)
        \\  t.step(10)
        \\  t.expect_frame_ms(16)
        \\end)
        \\test("too slow", function(t)
        \\  t.step(10)
        \\  t.expect_frame_ms(1)
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[1].message, "4.50 ms") != null);
}

test "a frame budget is measured but not asserted where the clock cannot be trusted" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("perf.lua",
        \\test("too slow, but not here", function(t)
        \\  t.step(10)
        \\  local worst = t.expect_frame_ms(1)
        \\  t.expect(worst ~= nil, "it still reports the number it measured")
        \\  t.expect(worst > 4, "and the number is the real one, got " .. worst)
        \\end)
    );
    // This is the CI shape: measure, report, do not fail. Without it the same
    // case fails (the test above proves that), so the flag is doing the work.
    const result = try harness.run(.{ .assert_frame_budgets = false });
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectEqual(@as(u32, 0), result.failed);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "a machine another build is loading (ZIGAME_BUSY) does not assert a frame budget either" {
    // POSIX `setenv`; Windows reads its own block and is unmeasured here.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.getenv("ZIGAME_BUSY") != null) return error.SkipZigTest;
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("perf.lua",
        \\test("too slow, but the machine is busy", function(t)
        \\  t.step(10)
        \\  t.expect_frame_ms(0.0001)
        \\end)
    );
    _ = setenv("ZIGAME_BUSY", "1", 1);
    defer _ = unsetenv("ZIGAME_BUSY");
    // No flag from the caller: the clock's own verdict decides.
    const result = try harness.run(.{ .assert_frame_budgets = null });
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectEqual(@as(u32, 0), result.failed);
}

test "the digest and the frame are readable from a test" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("state.lua",
        \\test("the digest is a hex string", function(t)
        \\  t.step(3)
        \\  local d = t.digest()
        \\  t.expect(#d == 16, "sixteen hex characters, got " .. #d)
        \\  t.expect(t.frame() == 3, "three frames stepped")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
}

test "snapshots are reachable from a test" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("snap.lua",
        \\test("test from a snapshot", function(t)
        \\  t.load_snapshot("boss")
        \\  t.step(1)
        \\  t.snapshot("after")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expect(harness.engine.loaded_snapshot);
    try testing.expectEqual(@as(u32, 1), harness.engine.snapshots);
}

test "a component is readable as JSON, and a missing entity is a clear failure" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("component.lua",
        \\test("the player has a transform", function(t)
        \\  local json = t.component("Player", "Transform")
        \\  t.expect(json:find("position") ~= nil, "it mentions position")
        \\end)
        \\test("a ghost has nothing", function(t)
        \\  t.component("Ghost", "Transform")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expect(std.mem.indexOf(u8, result.cases[1].message, "Ghost") != null);
}

test "a missing tests directory is reported, not crashed on" {
    const result = runner.run(testing.allocator, testing.io, undefined, .{ .dir = "this-directory-does-not-exist" });
    try testing.expectError(error.NoTestsDirectory, result);
}

test "a host call that fails becomes the test's failure message" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("load.lua",
        \\test("a scene that is not there", function(t)
        \\  t.load("scenes/missing.json")
        \\end)
    );
    const result = try harness.run(.{});
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "t.load") != null);
}

test "a test that loops forever is stopped by the watchdog, not left to hang" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("spin.lua",
        \\test("spins", function(t)
        \\  while true do end
        \\end)
        \\test("the next case still runs", function(t)
        \\  t.expect(true, "never reached if the loop hung")
        \\end)
    );
    const result = try harness.run(.{ .timeout_seconds = 0.2 });
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "watchdog") != null);
}

test "the watchdog leaves out what the driver took to compile a picture's shaders, and nothing else" {
    for ([_]bool{ true, false }) |compiles| {
        var clock: StillClock = .{};
        var harness = try Harness.init();
        defer harness.deinit();
        harness.io = clock.io();
        harness.engine.look_ms = 600;
        harness.engine.compiles = compiles;
        try harness.write("look.lua",
            \\test("looks", function(t)
            \\  t.expect_pixels({ x = 0, y = 0, w = 2, h = 2 }, { luma_min = 0.1 })
            \\end)
        );
        const result = try harness.run(.{ .timeout_seconds = 0.5 });
        defer runner.freeResult(testing.allocator, result);
        try testing.expectEqual(@as(u32, if (compiles) 1 else 0), result.passed);
        try testing.expectEqual(!compiles, std.mem.indexOf(u8, result.cases[0].message, "watchdog") != null);
        // How long it took is said as it was.
        try testing.expectApproxEqAbs(600, result.cases[0].duration_ms, 0.001);
    }
}

test "a file whose top level loops forever is one failure, not a hang" {
    var harness = try Harness.init();
    defer harness.deinit();
    try harness.write("top.lua", "while true do end\n");
    const result = try harness.run(.{ .timeout_seconds = 0.2 });
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "watchdog") != null);
}

// ─── Files shared out (docs/TESTING.md -> "Files side by side") ─────────────

/// A helper that took every file after `keeps`, and could not run `fails`.
const FakeHelper = struct {
    keeps: usize,
    fails: ?usize = null,
    started: u32 = 0,
    files: usize = 0,
    collected: u32 = 0,

    fn helper(self: *FakeHelper) runner.Helper {
        return .{ .ctx = self, .vtable = &.{ .start = start, .claim = claim, .collect = collect } };
    }

    fn from(ctx: *anyopaque) *FakeHelper {
        return @ptrCast(@alignCast(ctx));
    }

    fn start(ctx: *anyopaque, names: []const []const u8) bool {
        from(ctx).started += 1;
        from(ctx).files = names.len;
        return true;
    }

    fn claim(ctx: *anyopaque, index: usize) bool {
        return index < from(ctx).keeps;
    }

    fn collect(ctx: *anyopaque, allocator: std.mem.Allocator, index: usize) error{OutOfMemory}!?runner.FileResult {
        const self = from(ctx);
        self.collected += 1;
        if (self.fails) |failing| if (failing == index) return null;
        const cases = try allocator.alloc(runner.CaseResult, 1);
        cases[0] = .{
            .name = try std.fmt.allocPrint(allocator, "file {d} elsewhere", .{index}),
            .file = try allocator.dupe(u8, "elsewhere.lua"),
            .events_json = try allocator.dupe(u8, "[]"),
        };
        return .{ .passed = 1, .skipped = 2, .cases = cases };
    }
};

fn threeFiles(harness: *Harness) !void {
    try harness.write("a.lua", "test(\"a here\", function(t) t.load(\"scenes/one.json\") t.step(1) end)");
    try harness.write("b.lua", "test(\"b here\", function(t) t.load(\"scenes/one.json\") t.expect(false, \"no\") end)");
    try harness.write("c.lua", "test(\"c here\", function(t) t.load(\"scenes/one.json\") end)");
}

test "files a helper took are not run here, and the report keeps the files' order" {
    var harness = try Harness.init();
    defer harness.deinit();
    try threeFiles(&harness);
    var helper: FakeHelper = .{ .keeps = 1, .fails = 1 };
    const result = try harness.run(.{ .helper = helper.helper() });
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(usize, 3), helper.files);
    // `a` is this run's; `b`'s process died, so it ran here after all; `c` ran there.
    try testing.expectEqual(@as(u32, 2), harness.engine.files_begun);
    try testing.expectEqual(@as(usize, 3), result.cases.len);
    try testing.expectEqualStrings("a here", result.cases[0].name);
    try testing.expectEqualStrings("b here", result.cases[1].name);
    try testing.expectEqualStrings("file 2 elsewhere", result.cases[2].name);
    try testing.expectEqual(@as(u32, 2), result.passed);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expectEqual(@as(u32, 2), result.skipped);
}

test "a suite that shares something is run here whole" {
    var harness = try Harness.init();
    defer harness.deinit();
    try threeFiles(&harness);
    // Goldens being rewritten.
    var helper: FakeHelper = .{ .keeps = 0 };
    runner.freeResult(testing.allocator, try harness.run(.{ .helper = helper.helper(), .update_golden = true }));
    try testing.expectEqual(@as(u32, 0), helper.started);
    // A frame budget wants the machine to itself.
    try harness.write("d.lua", "test(\"d\", function(t) t.load(\"s\") t.step(1) t.expect_frame_ms(1000) end)");
    runner.freeResult(testing.allocator, try harness.run(.{ .helper = helper.helper() }));
    try testing.expectEqual(@as(u32, 0), helper.started);
    // One file loading the snapshot another wrote.
    try harness.write("d.lua", "test(\"d\", function(t) t.load_snapshot(\"mark\") end)");
    try harness.write("c.lua", "test(\"c\", function(t) t.load(\"s\") t.snapshot(\"mark\") end)");
    runner.freeResult(testing.allocator, try harness.run(.{ .helper = helper.helper() }));
    try testing.expectEqual(@as(u32, 0), helper.started);
}

test "a folder that names one file runs that file" {
    var harness = try Harness.init();
    defer harness.deinit();
    try threeFiles(&harness);
    const path = try std.fs.path.join(testing.allocator, &.{ harness.dir(), "c.lua" });
    defer testing.allocator.free(path);
    const result = try runner.run(testing.allocator, testing.io, harness.engine.host(), .{ .dir = path });
    defer runner.freeResult(testing.allocator, result);
    try testing.expectEqual(@as(usize, 1), result.cases.len);
    try testing.expectEqualStrings("c here", result.cases[0].name);
    try testing.expectEqualStrings("c.lua", result.cases[0].file);
}
