//! **What each script costs** — the per-instance timing the perf monitor names
//! an offending script by (`ScriptRuntime.slowest`, docs/SCRIPTING.md → "What
//! a script costs").
//!
//! Timed on a VIRTUAL clock that advances with the Lua the runtime has run
//! (`instructions_total`), so a busy loop takes "time" in exact proportion to
//! its work and every assertion is a number, on any machine. One test holds
//! the same claim on the real clock, where only an order of magnitude can be
//! trusted.
const std = @import("std");
const bench = @import("../harness/bench.zig");
const support = @import("test_support.zig");
const runtime_mod = @import("runtime.zig");

const Harness = support.Harness;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Ten nanoseconds per VM instruction, which is about what Lua 5.4 does on
/// this class of machine in a release build.
const ns_per_instruction: i96 = 10;

/// A clock whose reading is the Lua the runtime has run so far.
const LuaClock = struct {
    runtime: *const runtime_mod.ScriptRuntime,

    fn read(ctx: *anyopaque) i96 {
        const self: *LuaClock = @ptrCast(@alignCast(ctx));
        return @as(i96, @intCast(self.runtime.instructions_total)) * ns_per_instruction;
    }

    fn clock(self: *LuaClock) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }
};

/// A script that spins `count` times in `on_update`.
fn busySource(comptime count: u32) []const u8 {
    return std.fmt.comptimePrint(
        \\function on_update(self, dt)
        \\  local total = 0
        \\  for i = 1, {d} do total = total + i end
        \\end
    , .{count});
}

const idle_source =
    \\function on_update(self, dt)
    \\  local x = 1
    \\end
;

test "the slowest script is the one that spent the frame spinning" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    try harness.write("scripts/idle.lua", idle_source);
    try harness.write("scripts/busy.lua", busySource(200_000));
    const first_idle = try harness.spawnScript("Idle", "scripts/idle.lua");
    const busy = try harness.spawnScript("Tower", "scripts/busy.lua");
    const second_idle = try harness.spawnScript("Idle 2", "scripts/idle.lua");

    // The first frame loads every chunk; measure the steady one after it.
    harness.runtime.update(1.0 / 60.0);
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();

    const slowest = harness.runtime.slowest() orelse return error.NothingTimed;
    try expectEqual(busy, slowest.entity);
    try std.testing.expectEqualStrings("scripts/busy.lua", slowest.path);
    // 200 000 iterations is several hundred thousand instructions: milliseconds
    // on this clock, while an idle script never crosses one hook interval
    // (10 000 instructions, 0.1 ms) on its own.
    try expect(slowest.ns >= 2_000_000);
    for ([_]support.Entity{ first_idle, second_idle }) |idle| {
        const instance = harness.runtime.find(idle) orelse return error.NoInstance;
        try expect(instance.frame_ns < slowest.ns / 10);
    }
}

test "a frame's cost is that frame's: the counters start from zero every update" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    // Busy on the second frame only.
    try harness.write("scripts/once.lua",
        \\frames = 0
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  if frames == 2 then
        \\    local total = 0
        \\    for i = 1, 100000 do total = total + i end
        \\  end
        \\end
    );
    const entity = try harness.spawnScript("Once", "scripts/once.lua");
    harness.runtime.update(1.0 / 60.0);
    harness.runtime.update(1.0 / 60.0);
    const spike = (harness.runtime.find(entity) orelse return error.NoInstance).frame_ns;
    try expect(spike >= 1_000_000);
    harness.runtime.update(1.0 / 60.0);
    harness.runtime.update(1.0 / 60.0);
    const after = (harness.runtime.find(entity) orelse return error.NoInstance).frame_ns;
    try expect(after < spike / 10);
    try harness.expectNoErrors();
}

test "a timer's and a coroutine's work is billed to the script that started it" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    try harness.write("scripts/idle.lua", idle_source);
    // Nothing in on_update: every instruction is in the timer and the
    // coroutine it started.
    try harness.write("scripts/deferred.lua",
        \\function on_start(self)
        \\  zigame.every(0.01, function()
        \\    local total = 0
        \\    for i = 1, 60000 do total = total + i end
        \\  end)
        \\  zigame.spawn(function()
        \\    while true do
        \\      local total = 0
        \\      for i = 1, 60000 do total = total + i end
        \\      zigame.wait(0)
        \\    end
        \\  end)
        \\end
    );
    _ = try harness.spawnScript("Idle", "scripts/idle.lua");
    const deferred = try harness.spawnScript("Deferred", "scripts/deferred.lua");
    for (0..3) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const slowest = harness.runtime.slowest() orelse return error.NothingTimed;
    try expectEqual(deferred, slowest.entity);
    try expect(slowest.ns >= 1_000_000);
}

test "no script ran: nobody is the slowest" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try expect(harness.runtime.slowest() == null);
    harness.runtime.update(1.0 / 60.0);
    try expect(harness.runtime.slowest() == null);
}

test "on the real clock a spinning script still out-costs an idle one by far" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/idle.lua", idle_source);
    try harness.write("scripts/busy.lua", busySource(300_000));
    const idle = try harness.spawnScript("Idle", "scripts/idle.lua");
    const busy = try harness.spawnScript("Busy", "scripts/busy.lua");
    harness.runtime.update(1.0 / 60.0);
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const slowest = harness.runtime.slowest() orelse return error.NothingTimed;
    try expectEqual(busy, slowest.entity);
    const idle_ns = (harness.runtime.find(idle) orelse return error.NoInstance).frame_ns;
    try expect(slowest.ns > idle_ns);
}

test "a script file's cost is all its entities' together, and names the one that took longest" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    try harness.write("scripts/idle.lua", idle_source);
    // Each does the work its entity's place asks for: the second three times the first's.
    try harness.write("scripts/busy.lua",
        \\function on_update(self, dt)
        \\  local x = self:position()
        \\  local total = 0
        \\  for i = 1, 100000 * x do total = total + i end
        \\end
    );
    _ = try harness.spawnScript("Idle", "scripts/idle.lua");
    const small = try harness.spawnScript("Small", "scripts/busy.lua");
    try harness.world.setComponent(small, support.Transform, support.Transform.ident.translate(.{ 1, 0, 0, 0 }));
    const big = try harness.spawnScript("Big", "scripts/busy.lua");
    try harness.world.setComponent(big, support.Transform, support.Transform.ident.translate(.{ 3, 0, 0, 0 }));
    for (0..4) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();

    const costs = &harness.runtime.costs;
    try expectEqual(@as(u64, 4), costs.frames);
    const busy = for (costs.files.items) |*file| {
        if (std.mem.eql(u8, file.path, "scripts/busy.lua")) break file;
    } else return error.NotCounted;
    try expectEqual(@as(u32, 2), busy.entities);
    try expectEqual(@as(?support.Entity, big), busy.dearest);
    const both = (harness.runtime.find(small) orelse return error.NoInstance).frame_ns + (harness.runtime.find(big) orelse return error.NoInstance).frame_ns;
    try expectEqual(both, busy.frame_ns);
    // Four loops' worth a frame.
    try std.testing.expectApproxEqRel(@as(f64, @floatFromInt(both)) / std.time.ns_per_ms, costs.recent().ms(busy), 0.05);

    // A file nobody runs any more costs nothing now, and keeps its place.
    harness.world.destroyEntity(small);
    harness.world.destroyEntity(big);
    harness.runtime.update(1.0 / 60.0);
    try expectEqual(@as(u64, 0), busy.frame_ns);
    costs.reset();
    try expectEqual(@as(f64, 0), costs.recent().ms(busy));
}

test "a script that takes many seconds a frame has all of them" {
    var costs = @import("costs.zig").Costs{};
    defer costs.deinit(std.testing.allocator);
    const maze = costs.placeOf(std.testing.allocator, "scripts/maze.lua").?;
    for (0..3) |_| {
        costs.beginFrame();
        costs.add(maze, 1, 20 * std.time.ns_per_s);
        costs.endFrame();
    }
    try std.testing.expectApproxEqAbs(@as(f64, 20_000), costs.recent().ms(&costs.files.items[maze]), 1e-6);
}

test "what a script takes is not what the first frame or a single long one took" {
    var costs = @import("costs.zig").Costs{};
    defer costs.deinit(std.testing.allocator);
    const door = costs.placeOf(std.testing.allocator, "scripts/door.lua").?;
    const lamp = costs.placeOf(std.testing.allocator, "scripts/lamp.lua").?;
    const ms = std.time.ns_per_ms;
    for (0..100) |frame| {
        costs.beginFrame();
        // The level is made in the first frame, and a door opens in the 90th.
        costs.add(door, 1, if (frame == 0 or frame == 90) 400 * ms else ms);
        if (frame % 2 == 0) costs.add(lamp, 2, 2 * ms);
        costs.endFrame();
        if (frame == 4) try std.testing.expectApproxEqAbs(@as(f64, 1), costs.recent().ms(&costs.files.items[door]), 1e-9);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), costs.recent().ms(&costs.files.items[door]), 1e-9);
    // Run in every second frame, it takes half of that.
    try std.testing.expectApproxEqAbs(@as(f64, 1), costs.recent().ms(&costs.files.items[lamp]), 0.05);
}
