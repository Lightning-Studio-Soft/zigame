//! The line a script's time goes to (docs/SCRIPTING.md → "What a script
//! costs"), on a clock that counts the Lua instructions run, so each line's
//! time is its work.
const std = @import("std");
const bench = @import("../harness/bench.zig");
const action_calls = @import("action_calls.zig");
const actions = @import("../net/actions.zig");
const support = @import("test_support.zig");
const runtime_mod = @import("runtime.zig");

const Harness = support.Harness;
const testing = std.testing;

/// A clock whose reading is the instructions run so far: exact with a count
/// hook on every one of them (`every_instruction`).
const LuaClock = struct {
    runtime: *const runtime_mod.ScriptRuntime,

    fn read(ctx: *anyopaque) i96 {
        const self: *LuaClock = @ptrCast(@alignCast(ctx));
        return @intCast(self.runtime.instructions_total);
    }

    fn clock(self: *LuaClock) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }
};

const every_instruction: support.Options = .{ .hook_interval = 1 };

fn placeOf(harness: *Harness, entity: support.Entity) !u32 {
    const instance = harness.runtime.find(entity) orelse return error.NoInstance;
    return instance.cost_place orelse error.NotCounted;
}

test "the line finder names the line of the loop, in the module it is in" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    try harness.write("scripts/heavy.lua",
        \\local M = {}
        \\function M.sum(count)
        \\  local total = 0
        \\  for i = 1, count do total = total + i end
        \\  return total
        \\end
        \\return M
    );
    try harness.write("scripts/caller.lua",
        \\local heavy = zigame.require("scripts/heavy.lua")
        \\function on_update(self, dt)
        \\  local x = 1
        \\  heavy.sum(20000)
        \\  x = x + 1
        \\end
    );
    try harness.write("scripts/own.lua",
        \\function on_update(self, dt)
        \\  local total = 0
        \\  for i = 1, 100 do
        \\    total = total + i * 2 + i * 3 + i * 4
        \\  end
        \\end
    );
    const caller = try harness.spawnScript("Caller", "scripts/caller.lua");
    const own = try harness.spawnScript("Own", "scripts/own.lua");
    harness.runtime.update(1.0 / 60.0);

    try harness.runtime.lookForLines(3, null);
    for (0..3) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const finder = harness.runtime.finder.?;
    const heavy = finder.top(try placeOf(&harness, caller)) orelse return error.NoLine;
    try testing.expectEqualStrings("scripts/heavy.lua", heavy.path);
    try testing.expectEqual(4, heavy.line);
    try testing.expect(heavy.share > 0.9);
    // Another script's lines are its own.
    const line = finder.top(try placeOf(&harness, own)) orelse return error.NoLine;
    try testing.expectEqualStrings("scripts/own.lua", line.path);
    try testing.expectEqual(4, line.line);
    try testing.expect(line.share < 0.95);
}

test "the line finder bills a call into the engine to the line that made it" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // On the real clock: one line copies eight million bytes, the others add.
    try harness.write("scripts/text.lua",
        \\function on_update(self, dt)
        \\  local x = 1
        \\  local text = string.rep("x", 8000000)
        \\  x = x + 1
        \\  x = x + 1
        \\end
    );
    const entity = try harness.spawnScript("Text", "scripts/text.lua");
    harness.runtime.update(1.0 / 60.0);
    try harness.runtime.lookForLines(3, null);
    for (0..3) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const found = harness.runtime.finder.?.top(try placeOf(&harness, entity)) orelse return error.NoLine;
    try testing.expectEqual(3, found.line);
    try testing.expect(found.share > 0.5);
}

/// Errors caught, coroutines, tail calls and calls inside calls: everything
/// that ends a Lua function some other way than its last line.
const awkward_source =
    \\local function deep(depth) if depth == 0 then error("bottom") end return deep(depth - 1) end
    \\local function nested(depth) if depth == 0 then return 0 end local x = nested(depth - 1) return x + 1 end
    \\function on_start(self)
    \\  self.state.sum = 0
    \\  zigame.spawn(function()
    \\    while true do
    \\      self.state.sum = self.state.sum + nested(250)
    \\      zigame.wait(0)
    \\    end
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  local ok = pcall(deep, 30)
    \\  if not ok then self.state.sum = self.state.sum + 1 end
    \\  for i = 1, 500 do self.state.sum = self.state.sum + i % 3 end
    \\  self:set_position(self.state.sum, 0, 0)
    \\end
;

fn runAwkward(look: bool) !struct { x: f32, instructions: u64 } {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    try harness.write("scripts/awkward.lua", awkward_source);
    const entity = try harness.spawnScript("Awkward", "scripts/awkward.lua");
    try harness.world.setComponent(entity, support.Transform, support.Transform.ident);
    harness.runtime.update(1.0 / 60.0);
    if (look) try harness.runtime.lookForLines(4, null);
    for (0..5) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    if (look) try testing.expect(harness.runtime.finder.?.top(try placeOf(&harness, entity)) != null);
    const transform = harness.world.getComponent(entity, support.Transform) orelse return error.NoTransform;
    return .{ .x = transform.position[0], .instructions = harness.runtime.instructions_total };
}

test "the line finder changes nothing a script does, nor how its budget is counted" {
    const without = try runAwkward(false);
    const with = try runAwkward(true);
    try testing.expectEqual(without.x, with.x);
    try testing.expectEqual(without.instructions, with.instructions);
}

test "one script's lines are looked for until it did what it does in a frame, and nothing of that is counted" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    const runtime = harness.runtime;
    var lua_clock = LuaClock{ .runtime = runtime };
    runtime.clock = lua_clock.clock();
    // Dear in every fourth frame, on line 6.
    try harness.write("scripts/wave.lua",
        \\local frame = 0
        \\function on_update(self, dt)
        \\  frame = frame + 1
        \\  if frame % 4 ~= 0 then return end
        \\  local sum = 0
        \\  for i = 1, 5000 do sum = sum + i end
        \\end
    );
    try harness.write("scripts/other.lua", "function on_update(self, dt)\n  self.state.time = dt\nend");
    const wave = try harness.spawnScript("Wave", "scripts/wave.lua");
    const other = try harness.spawnScript("Other", "scripts/other.lua");
    for (0..8) |_| runtime.update(1.0 / 60.0);
    const frames = runtime.costs.frames;
    try testing.expect(!try runtime.lookForLinesOf("scripts/gone.lua", 1));
    try testing.expect(try runtime.lookForLinesOf("scripts/wave.lua", 5000));
    // Three frames in which it does next to nothing, and the one it is asked
    // about. The other script is not watched, but is in those frames too.
    for (0..4) |_| {
        try testing.expect(try runtime.lookForLinesOf("scripts/wave.lua", 5000));
        runtime.update(1.0 / 60.0);
        try testing.expect(runtime.was_watched);
        try testing.expectEqual(frames, runtime.costs.frames);
    }
    const found = runtime.foundLines().?;
    const line = found.top(try placeOf(&harness, wave)) orelse return error.NoLine;
    try testing.expectEqual(6, line.line);
    try testing.expect(line.share > 0.9);
    try testing.expectEqual(null, found.top(try placeOf(&harness, other)));
    // Known now: nobody looks again, until the script has changed.
    try testing.expect(!try runtime.lookForLinesOf("scripts/wave.lua", 5000));
    runtime.update(1.0 / 60.0);
    try testing.expect(!runtime.was_watched);
    try testing.expectEqual(frames + 1, runtime.costs.frames);
    // One line's answer is not lost to the next question.
    try testing.expect(try runtime.lookForLinesOf("scripts/other.lua", 1));
    try testing.expectEqual(6, runtime.foundLines().?.top(try placeOf(&harness, wave)).?.line);
    runtime.update(1.0 / 60.0);
    try testing.expectEqual(2, runtime.foundLines().?.top(try placeOf(&harness, other)).?.line);
    try testing.expectEqual(6, runtime.foundLines().?.top(try placeOf(&harness, wave)).?.line);
    runtime.reloadPath("scripts/wave.lua");
    try testing.expect(try runtime.lookForLinesOf("scripts/wave.lua", 1));
}

test "a player's action that the engine runs is told with the next frame: its time, its line, and that it was watched" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    const runtime = harness.runtime;
    var lua_clock = LuaClock{ .runtime = runtime };
    runtime.clock = lua_clock.clock();
    try harness.write("scripts/other.lua", "function on_update(self, dt)\n  self.state.time = dt\nend");
    try harness.write("scripts/skill.lua",
        \\function on_start(self)
        \\  zigame.net.on_action("burn", function(action)
        \\    local sum = 0
        \\    for i = 1, 5000 do sum = sum + i end
        \\  end)
        \\end
    );
    const other = try harness.spawnScript("Other", "scripts/other.lua");
    const skill = try harness.spawnScript("Skill", "scripts/skill.lua");
    for (0..2) |_| runtime.update(1.0 / 60.0);
    const place = try placeOf(&harness, skill);
    try testing.expect(runtime.costs.files.items[place].frame_ns < 100);

    const burn = actions.Action{ .name = .of("burn"), .slot = 1, .number = 1 };
    try testing.expect(action_calls.run(runtime, &burn, .{}).?.verdict == .done);
    runtime.update(1.0 / 60.0);
    try testing.expect(runtime.costs.files.items[place].frame_ns > 5000);
    try testing.expectEqual(skill, runtime.slowest().?.entity);
    runtime.update(1.0 / 60.0);
    try testing.expect(runtime.costs.files.items[place].frame_ns < 100);

    // Looked for in every script: the handler's lines are its own, and not the last one's that ran.
    const frames = runtime.costs.frames;
    try runtime.lookForLines(1, null);
    try testing.expect(action_calls.run(runtime, &burn, .{}).?.verdict == .done);
    try testing.expect(runtime.was_watched);
    runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const finder = runtime.foundLines().?;
    const line = finder.top(place) orelse return error.NoLine;
    try testing.expectEqualStrings("scripts/skill.lua", line.path);
    try testing.expectEqual(4, line.line);
    try testing.expect(line.share > 0.9);
    try testing.expectEqual(2, finder.top(try placeOf(&harness, other)).?.line);
    try testing.expectEqual(frames, runtime.costs.frames);

    // In that script alone, which does nothing in the frame itself: that one is no measure either.
    try testing.expect(try runtime.lookForLinesOf("scripts/skill.lua", 1));
    try testing.expect(action_calls.run(runtime, &burn, .{}).?.verdict == .done);
    runtime.update(1.0 / 60.0);
    try testing.expect(runtime.was_watched);
    try testing.expectEqual(frames, runtime.costs.frames);
    runtime.update(1.0 / 60.0);
    try testing.expectEqual(frames + 1, runtime.costs.frames);
}

/// A module with `loops` additions on its fourth line.
fn writeModule(harness: *Harness, path: []const u8, loops: u32) !void {
    var buffer: [160]u8 = undefined;
    try harness.write(path, try std.fmt.bufPrint(&buffer, "local M = {{}}\nfunction M.work()\n  local sum = 0\n  for i = 1, {d} do sum = sum + i end\n  return sum\nend\nreturn M\n", .{loops}));
}

test "the line finder has room for a game of a hundred modules, and names the dear one's line" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    const modules = 100;
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    const out = &source.writer;
    for (0..modules) |number| {
        var buffer: [64]u8 = undefined;
        try writeModule(&harness, try std.fmt.bufPrint(&buffer, "scripts/part_{d}.lua", .{number}), if (number + 1 == modules) 5000 else 10);
        try out.print("local part_{d} = zigame.require(\"scripts/part_{d}.lua\")\n", .{ number, number });
    }
    try out.writeAll("function on_update(self, dt)\n");
    for (0..modules) |number| try out.print("  part_{d}.work()\n", .{number});
    try out.writeAll("end\n");
    try harness.write("scripts/game.lua", source.written());
    const game = try harness.spawnScript("Game", "scripts/game.lua");
    harness.runtime.update(1.0 / 60.0);
    try harness.runtime.lookForLines(2, null);
    for (0..2) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const found = harness.runtime.foundLines().?.top(try placeOf(&harness, game)) orelse return error.NoLine;
    try testing.expectEqualStrings("scripts/part_99.lua", found.path);
    try testing.expectEqual(4, found.line);
    try testing.expect(found.share > 0.5);
}

test "a script with more lines than there is room for is told no line, when the dear one may be among them" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("function on_update(self, dt)\n  local x = 0\n");
    for (0..3200) |_| try out.writeAll("  x = x + 1\n");
    try out.writeAll("  for i = 1, 20000 do x = x + i end\nend\n");
    try harness.write("scripts/long.lua", source.written());
    const long = try harness.spawnScript("Long", "scripts/long.lua");
    harness.runtime.update(1.0 / 60.0);
    try harness.runtime.lookForLines(1, null);
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    try testing.expectEqual(null, harness.runtime.foundLines().?.top(try placeOf(&harness, long)));
}

test "the lines of the scripts that are asked for are looked for, and no other is slowed" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    const runtime = harness.runtime;
    try harness.write("scripts/dear.lua", "function on_update(self, dt)\n  for i = 1, 100 do self.state.sum = i end\nend");
    try harness.write("scripts/other.lua", "function on_update(self, dt)\n  self.state.time = dt\nend");
    const dear = try harness.spawnScript("Dear", "scripts/dear.lua");
    const other = try harness.spawnScript("Other", "scripts/other.lua");
    runtime.update(1.0 / 60.0);
    try runtime.lookForLines(2, &.{try placeOf(&harness, dear)});
    for (0..2) |_| runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    try testing.expectEqual(2, runtime.foundLines().?.top(try placeOf(&harness, dear)).?.line);
    try testing.expectEqual(null, runtime.foundLines().?.top(try placeOf(&harness, other)));
}

test "a coroutine that a script makes while its lines are looked at is let go of when the look is over" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const runtime = harness.runtime;
    try harness.write("scripts/routine.lua",
        \\local function work(self)
        \\  while true do
        \\    local sum = 0
        \\    for i = 1, 20000 do sum = sum + i end
        \\    coroutine.yield()
        \\  end
        \\end
        \\function on_start(self) self.frame = 0 end
        \\function on_update(self, dt)
        \\  self.frame = self.frame + 1
        \\  if self.frame == 2 then self.co = coroutine.create(work) end
        \\  if self.co then assert(coroutine.resume(self.co, self)) end
        \\end
        \\
    );
    const routine = try harness.spawnScript("Routine", "scripts/routine.lua");
    runtime.update(1.0 / 60.0);
    try runtime.lookForLines(1, null);
    // The one in which it is made, and two to let go of it.
    for (0..3) |_| runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    try testing.expect(runtime.foundLines() != null);
    const lua = runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    runtime.pushRef(runtime.find(routine).?.self_ref);
    _ = lua.getField(-1, "co");
    const mask = (try lua.toThread(-1)).getHookMask();
    try testing.expect(mask.count and !mask.line and !mask.call and !mask.ret);
}

test "a script with a long path is told its line, however many entities run it" {
    var harness: Harness = undefined;
    try harness.start(every_instruction);
    defer harness.deinit();
    var lua_clock = LuaClock{ .runtime = harness.runtime };
    harness.runtime.clock = lua_clock.clock();
    const path = "scripts/enemies/ground/patrolling_guard_with_a_torch.lua";
    try harness.tmp.dir.createDirPath(testing.io, "scripts/enemies/ground");
    try harness.write(path,
        \\function on_update(self, dt)
        \\  local x = 1
        \\  for i = 1, 300 do x = x + i end
        \\end
        \\
    );
    const first = try harness.spawnScript("Guard", path);
    for (1..20) |_| _ = try harness.spawnScript("Guard", path);
    harness.runtime.update(1.0 / 60.0);
    try harness.runtime.lookForLines(1, null);
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    const finder = harness.runtime.foundLines().?;
    const found = finder.top(try placeOf(&harness, first)) orelse return error.NoLine;
    try testing.expectEqualStrings(path, found.path);
    try testing.expectEqual(3, found.line);
    try testing.expect(found.share > 0.9);
    // Each entity's own copy of that path is the same file.
    try testing.expectEqual(1, finder.source_count);
}

test "a runtime nobody asked for lines watches the instruction count and nothing else" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/idle.lua", "function on_update(self, dt) end");
    _ = try harness.spawnScript("Idle", "scripts/idle.lua");
    harness.runtime.update(1.0 / 60.0);
    const quiet = harness.runtime.lua.getHookMask();
    try testing.expect(quiet.count and !quiet.line and !quiet.call and !quiet.ret);
    try testing.expectEqual(null, harness.runtime.foundLines());
    try harness.runtime.lookForLines(2, null);
    for (0..2) |_| {
        // Asked again meanwhile, it is the same look: it ends when it would.
        try testing.expectEqual(null, harness.runtime.foundLines());
        try harness.runtime.lookForLines(2, null);
        harness.runtime.update(1.0 / 60.0);
        try testing.expect(harness.runtime.lua.getHookMask().line);
    }
    // And it is as before once the frames asked about are over: the answer stays.
    harness.runtime.update(1.0 / 60.0);
    const after = harness.runtime.lua.getHookMask();
    try testing.expect(after.count and !after.line and !after.call and !after.ret);
    try testing.expect(harness.runtime.foundLines() != null);
    // Of the file as it was: a script that changed has other lines.
    harness.runtime.reloadPath("scripts/idle.lua");
    try testing.expect(harness.runtime.finder == null);
    try harness.runtime.lookForLines(1, null);
    harness.runtime.update(1.0 / 60.0);
    try testing.expect(harness.runtime.foundLines() != null);
    harness.runtime.stopAll();
    try testing.expect(harness.runtime.finder == null);
}
