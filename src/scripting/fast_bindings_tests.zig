//! **The cheap ways to move things from Lua** (docs/SCRIPTING.md → "What a
//! script costs"): a `set` that reads its table once, the component-name
//! cache, the Transform shortcuts (`position` / `set_position` and kin) and the
//! batch calls `zigame.world.get_many` / `set_many`, which read or write one
//! field of many entities in one crossing. Plus the instruction budget, which
//! these must not change: it still counts every VM instruction, exactly.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Transform = support.Transform;
const Spinner = support.components.Spinner;
const Entity = core.ecs.Entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

fn expectFailure(harness: *Harness, wanted: []const u8) !void {
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    if (std.mem.indexOf(u8, failure.message, wanted) == null) {
        std.debug.print("wanted \"{s}\" in: {s}\n", .{ wanted, failure.message });
        return error.WrongMessage;
    }
}

fn position(harness: *Harness, entity: Entity) [3]f32 {
    const transform = harness.world.getComponent(entity, Transform).?;
    return .{ transform.position[0], transform.position[1], transform.position[2] };
}

fn named(harness: *Harness, name: []const u8) !Entity {
    var iter = harness.world.entityIterator();
    while (iter.next()) |entity| {
        const current = harness.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, current, name)) return entity;
    }
    return error.NotFound;
}

test "a set reads the table it is given once" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // Every lane name the engine asks the vector table for goes through
    // `__index`: x, y and z, once each. Checking every value before writing
    // any used to walk the table twice, so a set cost two reads of it.
    try harness.write("scripts/reads.lua",
        \\local reads = 0
        \\local lanes = setmetatable({}, { __index = function(_, key)
        \\  reads = reads + 1
        \\  if key == "x" then return 5 end
        \\end })
        \\function on_start(self)
        \\  self:set("Transform", { position = lanes })
        \\  self:set("Spinner", { degrees_per_second = reads })
        \\end
    );
    const entity = try harness.spawnScript("Reads", "scripts/reads.lua");
    try harness.world.setComponent(entity, Transform, .{});
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 5), position(&harness, entity)[0], 1e-6);
    try expectApprox(@as(f32, 3), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "the component-name cache forgets a component the registry dropped" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const Wobble = struct { amplitude: f32 = 1 };
    const wobble_fields = [_]core.ecs.FieldDescriptor{
        .{ .name = "amplitude", .field_type = .float, .min = 0, .max = 10 },
    };
    const builtins = harness.registry.count();
    try harness.registry.registerType(Wobble, core.ecs.describe(Wobble, .{ .name = "Wobble" }, &wobble_fields));
    try harness.write("scripts/wobble.lua",
        \\function on_update(self, dt)
        \\  self:set("Transform", { position = { 1, 2, 3 } })
        \\  self:set("Wobble", { amplitude = 2 })
        \\end
    );
    const entity = try harness.spawnScript("Wobbly", "scripts/wobble.lua");
    try harness.world.setComponent(entity, Transform, .{});
    try harness.world.setComponent(entity, Wobble, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 2), harness.world.getComponent(entity, Wobble).?.amplitude, 1e-6);

    // A native library reloads: its components are dropped from the registry
    // (`ComponentRegistry.truncate`). The name the script cached is gone too.
    harness.registry.truncate(builtins);
    harness.runtime.update(0.016);
    try expectFailure(&harness, "unknown component \"Wobble\"");
}

test "position, rotation and scale read and write a Transform without a table" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/move.lua",
        \\function on_start(self)
        \\  local x, y, z = self:position()
        \\  self:set_position(x + 1, nil, z + 3) -- nil keeps y
        \\  local qx, qy, qz, qw = self:rotation()
        \\  self:set_rotation(qx, qy, qz + 0.6, qw - 0.2)
        \\  local sx, sy, sz = self:scale()
        \\  self:set_scale(sx * 2, sy, sz * 4)
        \\  self:set("Spinner", { degrees_per_second = x + y + z + qw + sy })
        \\end
    );
    const entity = try harness.spawnScript("Mover", "scripts/move.lua");
    try harness.world.setComponent(entity, Transform, .{ .position = .{ 10, 20, 30, 0 } });
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const transform = harness.world.getComponent(entity, Transform).?;
    try expectEqual([3]f32{ 11, 20, 33 }, position(&harness, entity));
    try expectApprox(@as(f32, 0.6), transform.rotation[2], 1e-6);
    try expectApprox(@as(f32, 0.8), transform.rotation[3], 1e-6);
    try expectApprox(@as(f32, 2), transform.scale[0], 1e-6);
    try expectApprox(@as(f32, 4), transform.scale[2], 1e-6);
    // 10 + 20 + 30 + the identity's w (1) + a unit scale (1).
    try expectApprox(@as(f32, 62), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "the Transform shortcuts name a missing Transform and a value that is not a number" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/bare.lua",
        \\function on_start(self) self:set_position(1, 2, 3) end
    );
    _ = try harness.spawnScript("Bare", "scripts/bare.lua");
    harness.runtime.update(0.016);
    try expectFailure(&harness, "has no Transform (add it first)");

    var second: Harness = undefined;
    try second.start(.{});
    defer second.deinit();
    try second.write("scripts/typo.lua",
        \\function on_start(self) self:set_position(1, "2", 3) end
    );
    const entity = try second.spawnScript("Typo", "scripts/typo.lua");
    try second.world.setComponent(entity, Transform, .{ .position = .{ 4, 5, 6, 0 } });
    second.runtime.update(0.016);
    try expectFailure(&second, "set_position: y must be a number or nil");
    try expectEqual([3]f32{ 4, 5, 6 }, position(&second, entity));
}

test "get_many and set_many move many entities in one call" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/flock.lua",
        \\function on_start(self)
        \\  local dots = {}
        \\  for i = 1, 4 do
        \\    local dot = zigame.world.spawn("Dot " .. i)
        \\    dot:add("Transform", { position = { i, 0, 7 } })
        \\    dot:add("Spinner", { degrees_per_second = i, enabled = i % 2 == 0 })
        \\    -- handles and plain ids both name an entity
        \\    dots[i] = (i % 2 == 0) and dot or dot.id
        \\  end
        \\  local xs, ys, zs = zigame.world.get_many(dots, "Transform", "position")
        \\  assert(#xs == 4 and #ys == 4 and #zs == 4 and zs[3] == 7)
        \\  for i = 1, 4 do xs[i], ys[i] = xs[i] * 10, -i end
        \\  zigame.world.set_many(dots, "Transform", "position", xs, ys) -- z is left alone
        \\
        \\  -- arrays to fill instead of new ones, and a number and a boolean field
        \\  local speeds, on = {}, {}
        \\  local got, flags = zigame.world.get_many(dots, "Spinner", "degrees_per_second", speeds)
        \\  assert(got == speeds and #speeds == 4)
        \\  flags = zigame.world.get_many(dots, "Spinner", "enabled", on)
        \\  assert(flags == on and on[1] == false and on[2] == true)
        \\  for i = 1, 4 do speeds[i], on[i] = speeds[i] * 100, not on[i] end
        \\  zigame.world.set_many(dots, "Spinner", "degrees_per_second", speeds)
        \\  zigame.world.set_many(dots, "Spinner", "enabled", on)
        \\  -- a nil lane keeps that lane, and no entities is no work
        \\  zigame.world.set_many(dots, "Transform", "position", nil, nil, { 1, 2, 3, 4 })
        \\  zigame.world.set_many({}, "Transform", "position", {}, {})
        \\  assert(#zigame.world.get_many({}, "Transform", "position") == 0)
        \\end
    );
    _ = try harness.spawnScript("Flock", "scripts/flock.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    for (1..5) |i| {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "Dot {d}", .{i});
        const dot = try named(&harness, name);
        const index: f32 = @floatFromInt(i);
        try expectEqual([3]f32{ index * 10, -index, index }, position(&harness, dot));
        const spinner = harness.world.getComponent(dot, Spinner).?;
        try expectApprox(index * 100, spinner.degrees_per_second, 1e-4);
        try expectEqual(i % 2 != 0, spinner.enabled);
    }
}

test "a rejected set_many writes nothing and names what is wrong" {
    const Case = struct { line: []const u8, wanted: []const u8 };
    const cases = [_]Case{
        .{ .line = "zigame.world.set_many(dots, \"Transform\", \"position\", { 1, \"x\" })", .wanted = "Transform.position x[2] must be a number" },
        .{ .line = "zigame.world.set_many(dots, \"Transform\", \"position\", { 1 })", .wanted = "Transform.position x[2] must be a number (got nil)" },
        .{ .line = "zigame.world.set_many(dots, \"Spinner\", \"degrees_per_second\", { 1, 5000 })", .wanted = "Spinner.degrees_per_second[2] must be between" },
        .{ .line = "zigame.world.set_many(dots, \"Spinner\", \"enabled\", { true, 1 })", .wanted = "Spinner.enabled[2] must be true or false" },
        .{ .line = "zigame.world.set_many({ dots[1], self }, \"Spinner\", \"enabled\", { true, true })", .wanted = "entities[2] (entity" },
        .{ .line = "zigame.world.set_many({ dots[1], \"Dot\" }, \"Transform\", \"position\", { 1, 2 })", .wanted = "entities[2] is not an entity" },
        .{ .line = "zigame.world.set_many(dots, \"Script\", \"path\", { \"a\", \"b\" })", .wanted = "Script.path is a string" },
        .{ .line = "zigame.world.set_many(dots, \"Transform\", \"spot\", { 1, 2 })", .wanted = "Transform has no field \"spot\"" },
        .{ .line = "zigame.world.get_many({ dots[1], self }, \"Spinner\", \"enabled\")", .wanted = "has no Spinner" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.start(.{});
        defer harness.deinit();
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        try source.print(std.testing.allocator,
            \\function on_start(self)
            \\  local dots = {{}}
            \\  for i = 1, 2 do
            \\    dots[i] = zigame.world.spawn("Dot " .. i)
            \\    dots[i]:add("Transform", {{ position = {{ i, i, i }} }})
            \\    dots[i]:add("Spinner", {{ degrees_per_second = i }})
            \\  end
            \\  {s}
            \\end
        , .{case.line});
        try harness.write("scripts/bad.lua", source.items);
        _ = try harness.spawnScript("Bad", "scripts/bad.lua");

        harness.runtime.update(0.016);
        expectFailure(&harness, case.wanted) catch |err| {
            std.debug.print("line: {s}\n", .{case.line});
            return err;
        };
        // The first entity's values were fine; nothing was written to it.
        const first = try named(&harness, "Dot 1");
        try expectEqual([3]f32{ 1, 1, 1 }, position(&harness, first));
        try expectApprox(@as(f32, 1), harness.world.getComponent(first, Spinner).?.degrees_per_second, 1e-6);
    }
}

test "the budget still counts every instruction, exactly" {
    // One hook call per instruction: the count is the VM's own.
    var harness: Harness = undefined;
    try harness.start(.{ .instruction_limit = 1_000, .hook_interval = 1 });
    defer harness.deinit();
    try harness.write("scripts/count.lua",
        \\function on_update(self, dt)
        \\  if self.state.spin then while true do end end
        \\  local total = 0
        \\  for i = 1, 100 do total = total + i end
        \\  self.state.spin = true
        \\end
    );
    _ = try harness.spawnScript("Counter", "scripts/count.lua");
    harness.runtime.update(0.016); // loads the chunk and runs on_update once
    try harness.expectNoErrors();

    // A second runtime runs only the chunk, so the difference is one call.
    var chunk_only: Harness = undefined;
    try chunk_only.start(.{ .instruction_limit = 1_000, .hook_interval = 1 });
    defer chunk_only.deinit();
    try chunk_only.write("scripts/count.lua", "function on_update(self, dt) end");
    _ = try chunk_only.spawnScript("Counter", "scripts/count.lua");
    chunk_only.runtime.update(0.016);
    try chunk_only.expectNoErrors();

    // Lua 5.4.8's bytecode for that call, counted by hand: the `if` (GETFIELD
    // self.state, GETFIELD .spin, TEST, whose jump runs inside it: 3),
    // `total = 0` (1), the loop's three LOADIs and FORPREP (4), 100 x (ADD,
    // which skips its MMBIN when both sides are integers, and FORLOOP) (200),
    // the store (GETFIELD, SETFIELD: 2) and RETURN0 (1): 211, less the empty
    // on_update's RETURN0. The same 210 before this round's changes.
    const call = harness.runtime.instructions_total - chunk_only.runtime.instructions_total;
    try expectEqual(@as(u64, 210), call);

    // The second call is over budget at instruction 1,001: not one before.
    const before = harness.runtime.instructions_total;
    harness.runtime.update(0.016);
    try expectFailure(&harness, "script exceeded 1000 instructions in one tick");
    try expectEqual(@as(u64, 1_001), harness.runtime.instructions);
    try expectEqual(@as(u64, 1_001), harness.runtime.instructions_total - before);
}
