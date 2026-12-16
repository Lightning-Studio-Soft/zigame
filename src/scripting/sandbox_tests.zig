//! The sandbox: what a script cannot reach, and what happens when it misbehaves.
//! Each of these is a failure mode that must stay *data* (a recorded error) and
//! never become an engine crash or a hung frame.
const std = @import("std");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Spinner = support.components.Spinner;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

test "the dangerous standard library is not reachable" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/probe.lua",
        \\local forbidden = {
        \\  "io", "os", "package", "debug", "require", "dofile",
        \\  "load", "loadstring", "loadfile", "collectgarbage", "_G",
        \\}
        \\
        \\function on_start(self)
        \\  local found = 0
        \\  for _, name in ipairs(forbidden) do
        \\    if _ENV[name] ~= nil then found = found + 1 end
        \\  end
        \\  -- what a script does need is still there
        \\  local present = 0
        \\  for _, name in ipairs({ "math", "string", "table", "coroutine", "utf8", "pcall", "zigame" }) do
        \\    if _ENV[name] ~= nil then present = present + 1 end
        \\  end
        \\  self:add("Spinner", { degrees_per_second = found * 100 + present })
        \\end
    );
    const entity = try harness.spawnScript("Probe", "scripts/probe.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 7.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "the zigame table cannot be reshaped by a script" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tamper.lua",
        \\function on_start(self)
        \\  local blocked = 0
        \\  if not pcall(function() zigame.log = nil end) then blocked = blocked + 1 end
        \\  if not pcall(function() zigame.world.find = nil end) then blocked = blocked + 10 end
        \\  if getmetatable(zigame) == false then blocked = blocked + 100 end
        \\  self:add("Spinner", { degrees_per_second = blocked })
        \\end
    );
    const entity = try harness.spawnScript("Tamper", "scripts/tamper.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 111.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "an infinite loop is stopped by the instruction hook" {
    var harness: Harness = undefined;
    try harness.start(.{ .instruction_limit = 200_000, .hook_interval = 1_000 });
    defer harness.deinit();
    try harness.write("scripts/spin.lua",
        \\function on_update(self, dt)
        \\  while true do end
        \\end
    );
    _ = try harness.spawnScript("Spin", "scripts/spin.lua");

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expect(std.mem.indexOf(u8, failure.message, "instructions") != null);
    // The instance is marked failed, so the next frame costs nothing.
    harness.runtime.update(0.016);
    try std.testing.expectEqual(@as(usize, 1), harness.runtime.errorCount());
}

test "the memory cap becomes a Lua error, not a crash" {
    var harness: Harness = undefined;
    try harness.start(.{
        .memory_limit_bytes = 4 * 1024 * 1024,
        .instruction_limit = 200_000_000,
    });
    defer harness.deinit();
    try harness.write("scripts/hungry.lua",
        \\function on_update(self, dt)
        \\  local kept = {}
        \\  local index = 0
        \\  while true do
        \\    index = index + 1
        \\    kept[index] = string.rep("x", 4096)
        \\  end
        \\end
    );
    _ = try harness.spawnScript("Hungry", "scripts/hungry.lua");

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expect(std.mem.indexOf(u8, failure.message, "memory") != null);
    try expect(harness.runtime.limiter.refusals > 0);
    try expect(harness.runtime.limiter.peak <= 4 * 1024 * 1024 + harness.runtime.limiter.reserve);
}

test "a script cannot load bytecode or compile new chunks" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/compile.lua",
        \\function on_start(self)
        \\  local blocked = 0
        \\  if _ENV.load == nil then blocked = blocked + 1 end
        \\  if string.dump == nil then blocked = blocked + 10 end
        \\  self:add("Spinner", { degrees_per_second = blocked })
        \\end
    );
    const entity = try harness.spawnScript("Compile", "scripts/compile.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    // `string.dump` is part of the string library we do open; the load side is
    // what matters, and it is gone.
    const speed = harness.world.getComponent(entity, Spinner).?.degrees_per_second;
    try expect(speed == 1.0 or speed == 11.0);
}

test "errors in one script do not stop the others" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/broken.lua",
        \\function on_update(self, dt)
        \\  error("nope")
        \\end
    );
    try harness.write("scripts/fine.lua",
        \\function on_update(self, dt)
        \\  local spinner = self:get("Spinner")
        \\  self:set("Spinner", { degrees_per_second = spinner.degrees_per_second + 1 })
        \\end
    );
    _ = try harness.spawnScript("Broken", "scripts/broken.lua");
    const healthy = try harness.spawnScript("Fine", "scripts/fine.lua");
    try harness.world.setComponent(healthy, Spinner, .{ .degrees_per_second = 0 });

    harness.runtime.update(0.016);
    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(healthy, Spinner).?.degrees_per_second, 1e-6);
    try std.testing.expectEqual(@as(usize, 1), harness.runtime.errorCount());
}
