//! **What a script's error leaves behind in the engine.** A Lua error leaves a
//! binding by jumping over its `defer`s, so engine memory such a `defer` was to
//! give back is lost, each time, for as long as the game runs. Here a script
//! with next to no memory left asks for answers that need more: each call fails
//! halfway through its answer. The runtime's memory is counted, so what is lost
//! is a failed test.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const allocator = std.testing.allocator;
const components = support.components;

/// `fill()` answers what to hold on to: with it, the script is under sixty
/// bytes from its limit. What runs then is one call inside a `pcall` begun
/// before: even a new `pcall` can need memory of its own.
const fill =
    \\local function fill()
    \\  local kept, size = nil, 262144
    \\  local function one() kept = { kept, string.rep("x", size) } end
    \\  local function link() kept = setmetatable({}, kept) end
    \\  -- What is garbage once this returns is memory again.
    \\  local all = { one, link }
    \\  while size >= 32 do if not pcall(one) then size = size // 2 end end
    \\  while pcall(link) do end
    \\  return all
    \\end
    \\-- `call` works, fails a few times with the memory full, and works again.
    \\local function starve(call)
    \\  assert(call())
    \\  local function full()
    \\    local kept = fill()
    \\    call()
    \\    return kept
    \\  end
    \\  for _ = 1, 3 do assert(not pcall(full), "the memory was not full") end
    \\  assert(call())
    \\end
    \\
;

fn play(harness: *support.Harness, comptime script: []const u8) !void {
    try harness.write("scripts/greedy.lua", fill ++ script);
    _ = try harness.spawnScript("Greedy", "scripts/greedy.lua");
    harness.runtime.update(0);
    try harness.expectNoErrors();
}

/// Little enough that filling it takes a moment.
const options: support.Options = .{ .memory_limit_bytes = 3 * 1024 * 1024 };

test "lost_memory: a crowd query that runs out of memory" {
    var harness: support.Harness = undefined;
    try harness.start(options);
    defer harness.deinit();
    var crowds = core.crowd.Crowds.init(allocator, std.testing.io);
    harness.runtime.crowds = &crowds;
    defer {
        harness.runtime.crowds = null;
        crowds.deinit();
    }
    const swarm = try harness.world.createNamedEntity("Swarm");
    try harness.world.setComponent(swarm, support.Transform, .{});
    try harness.world.setComponent(swarm, components.Crowd, .{ .capacity = 256, .spawn_at_start = 200, .spawn_radius = 5, .region_size = 40 });
    try crowds.sync(&harness.world);
    try play(&harness,
        \\function on_start(self)
        \\  local swarm, middle, ahead = zigame.world.find("Swarm"), { x = 0, z = 0 }, { x = 1, z = 0 }
        \\  starve(function() return #zigame.crowd.in_radius(swarm, middle, 30, 200) == 200 end)
        \\  starve(function() return #zigame.crowd.in_cone(swarm, middle, ahead, 30, 360, 200) > 100 end)
        \\end
    );
}

test "lost_memory: a path that runs out of memory" {
    var harness: support.Harness = undefined;
    try harness.start(options);
    defer harness.deinit();
    try play(&harness,
        \\function on_start(self)
        \\  local from, to = { 0, 0, 0 }, { 6, 0, 4 }
        \\  starve(function() return #zigame.nav.find_path(from, to) >= 2 end)
        \\end
    );
}

test "lost_memory: the entities around a point, with no memory for their list" {
    var harness: support.Harness = undefined;
    try harness.start(options);
    defer harness.deinit();
    for (0..60) |index| {
        const entity = try harness.world.createNamedEntity("Crate");
        try harness.world.setComponent(entity, support.Transform, .{ .position = .{ @floatFromInt(index), 0, 0, 0 } });
    }
    try play(&harness,
        \\function on_start(self)
        \\  local middle = { 0, 0, 0 }
        \\  starve(function() return #zigame.world.find_in_radius(middle, 100) >= 60 end)
        \\end
    );
}

test "lost_memory: a module asked for with no memory for its name" {
    var harness: support.Harness = undefined;
    try harness.start(options);
    defer harness.deinit();
    // Past forty bytes Lua makes every string anew, also one it has.
    const name = "scripts/a_module_whose_name_is_longer_than_the_strings_that_lua_keeps_only_once_each.lua";
    try harness.write(name, "return { answer = 42 }\n");
    try play(&harness,
        \\function on_start(self)
        \\  starve(function() return zigame.require("scripts/a_module_whose_name_is_longer_than_the_strings_that_lua_keeps_only_once_each.lua").answer == 42 end)
        \\end
    );
}

test "lost_memory: a module that once had no memory to load is loaded when there is some" {
    var harness: support.Harness = undefined;
    try harness.start(options);
    defer harness.deinit();
    // A little more memory each time, so that each step of the loading is the
    // one that fails: the name, the chunk, the module's environment, its run.
    for (0..60) |step| {
        var name: [32]u8 = undefined;
        try harness.write(try std.fmt.bufPrint(&name, "scripts/module_{d}.lua", .{step}), "return { answer = 42 }\n");
    }
    try play(&harness,
        \\function on_start(self)
        \\  local failed = 0
        \\  for step = 0, 59 do
        \\    local name = "scripts/module_" .. step .. ".lua"
        \\    local function nearly_full()
        \\      local spare = string.rep("y", 41 + step * 32)
        \\      local kept = fill()
        \\      spare = nil
        \\      zigame.require(name)
        \\      return kept
        \\    end
        \\    local loaded, why = pcall(nearly_full)
        \\    if not loaded then
        \\      failed = failed + 1
        \\      assert(why == "not enough memory", why)
        \\    end
        \\    assert(zigame.require(name).answer == 42)
        \\  end
        \\  assert(failed > 10 and failed < 60, failed)
        \\end
    );
}

test "lost_memory: no binding holds engine memory by a `defer` while it can raise" {
    // The rule behind the tests above, for the bindings of tomorrow: a function
    // that is given the Lua state can leave through an error, so it hands the
    // memory over (`bindings.Handover`) or leaves the list to a function that
    // returns its error.
    const files = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "bindings.zig", .source = @embedFile("bindings.zig") },
        .{ .name = "player_bindings.zig", .source = @embedFile("player_bindings.zig") },
        .{ .name = "pad_bindings.zig", .source = @embedFile("pad_bindings.zig") },
        .{ .name = "subtitle_bindings.zig", .source = @embedFile("subtitle_bindings.zig") },
    };
    var found: usize = 0;
    for (files) |file| {
        var lines = std.mem.splitScalar(u8, file.source, '\n');
        var number: usize = 0;
        var raises = false;
        while (lines.next()) |line| {
            number += 1;
            if (std.mem.startsWith(u8, line, "fn ") or std.mem.startsWith(u8, line, "pub fn ")) {
                raises = std.mem.indexOf(u8, line, "lua: *Lua") != null;
            } else if (std.mem.eql(u8, line, "}")) {
                raises = false;
            }
            if (!raises or std.mem.indexOf(u8, line, "defer ") == null) continue;
            if (std.mem.indexOf(u8, line, "allocator") == null and std.mem.indexOf(u8, line, ".deinit(") == null) continue;
            found += 1;
            std.debug.print("src/scripting/{s}:{d}: {s}\n", .{ file.name, number, std.mem.trim(u8, line, " ") });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), found);
}
