//! The agent's Lua (`run_lua.zig`, docs/SCRIPTING.md → "The agent's Lua"): a
//! chunk runs with the scripts' own API and answers JSON, writes reach the
//! World, and the sandbox holds — no `io`/`os`/`load`, the instruction budget
//! (with no `pcall` or `string.rep` way round it), the memory cap, read-only
//! shared libraries, and globals that die with the chunk. Every write is read
//! back from the World, never from the chunk's word.
const std = @import("std");
const support = @import("test_support.zig");
const run_lua = @import("run_lua.zig");

const Harness = support.Harness;
const Transform = support.Transform;
const components = support.components;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// The entity called `name`, or null.
fn findNamed(world: *const support.World, name: []const u8) ?support.Entity {
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (std.mem.eql(u8, world.getName(entity) orelse "", name)) return entity;
    }
    return null;
}

/// A runtime over a world with a Player at (0, 0.6, 2).
const Fixture = struct {
    harness: Harness = undefined,
    player: support.Entity = 0,

    fn start(self: *Fixture, options: support.Options) !void {
        self.* = .{};
        try self.harness.start(options);
        self.player = try self.harness.world.createNamedEntity("Player");
        try self.harness.world.setComponent(self.player, Transform, .{ .position = .{ 0, 0.6, 2, 0 } });
    }

    fn deinit(self: *Fixture) void {
        self.harness.deinit();
    }

    /// Run `source`, expecting an answer; the JSON is checked and freed.
    fn expectAnswer(self: *Fixture, source: []const u8, wanted: []const u8) !void {
        const outcome = try run_lua.run(self.harness.runtime, source, allocator);
        switch (outcome) {
            .ok => |json| {
                defer allocator.free(json);
                expectEqualStrings(wanted, json) catch |err| {
                    std.debug.print("{s}\n", .{source});
                    return err;
                };
            },
            .failed => |text| {
                defer allocator.free(text);
                std.debug.print("{s} -> failed: {s}\n", .{ source, text });
                return error.ChunkFailed;
            },
        }
    }

    /// Run `source`, expecting a failure whose words contain `needle`.
    fn expectFailure(self: *Fixture, source: []const u8, needle: []const u8) !void {
        const outcome = try run_lua.run(self.harness.runtime, source, allocator);
        switch (outcome) {
            .ok => |json| {
                defer allocator.free(json);
                std.debug.print("{s} -> answered {s}, expected a failure with \"{s}\"\n", .{ source, json, needle });
                return error.ChunkAnswered;
            },
            .failed => |text| {
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, needle) == null) {
                    std.debug.print("{s} -> failed: {s} (wanted \"{s}\")\n", .{ source, text, needle });
                    return error.WrongFailure;
                }
            },
        }
    }
};

test "a chunk answers what it returns as JSON: one value, several as a list, nothing as null, a handle as its id" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();

    try fixture.expectAnswer("return 1 + 1", "2");
    // A lone expression needs no `return`.
    try fixture.expectAnswer("zigame.world.find(\"Player\"):get(\"Transform\").position.y", "0.6000000238418579");
    try fixture.expectAnswer("return \"a\", true, nil", "[\"a\",true,null]");
    try fixture.expectAnswer("local x = 3", "null");
    try fixture.expectAnswer("", "null");
    try fixture.expectAnswer("return { coins = 3, names = { \"a\", \"b\" } }", "{\"coins\":3,\"names\":[\"a\",\"b\"]}");
    var wanted: [16]u8 = undefined;
    try fixture.expectAnswer("return zigame.world.find(\"Player\")", try std.fmt.bufPrint(&wanted, "{d}", .{fixture.player}));
    try fixture.expectFailure("return function() end", "has no JSON spelling");
    try fixture.expectFailure("return 0/0", "not finite");
}

test "a chunk changes the world through the scripts' own API: set, add, spawn, destroy" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();
    const world = &fixture.harness.world;
    const before = world.entityCount();

    try fixture.expectAnswer(
        \\local player = zigame.world.find("Player")
        \\player:set("Transform", { position = { y = 5 } })
        \\for index = 1, 3 do
        \\  local coin = zigame.world.spawn("Coin " .. index)
        \\  coin:add("Transform", { position = { x = index, y = 1, z = 0 } })
        \\end
        \\return #zigame.world.entities()
    , "4");
    try expectEqual(@as(f32, 5), world.getComponent(fixture.player, Transform).?.position[1]);
    try expectEqual(before + 3, world.entityCount());
    const second = findNamed(world, "Coin 2") orelse return error.NoCoin;
    try expectEqual(@as(f32, 2), world.getComponent(second, Transform).?.position[0]);

    try fixture.expectAnswer("return zigame.world.destroy(zigame.world.find(\"Coin 3\"))", "true");
    try expect(findNamed(world, "Coin 3") == null);
}

test "io, os, load, require, debug, package and dofile are not there" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();

    try fixture.expectAnswer(
        "return { io == nil, os == nil, load == nil, loadstring == nil, require == nil, debug == nil, package == nil, dofile == nil, loadfile == nil, collectgarbage == nil, _G == nil }",
        "[true,true,true,true,true,true,true,true,true,true,true]",
    );
    try fixture.expectFailure("io.open(\"project.json\", \"w\")", "attempt to index a nil value (global 'io')");
    try fixture.expectFailure("os.execute(\"echo hi\")", "attempt to index a nil value (global 'os')");
    try fixture.expectFailure("load(\"return 1\")()", "attempt to call a nil value (global 'load')");
}

test "the budget stops a runaway chunk, pcall buys it no fresh one, string.rep is bounded, and the state works after" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();

    try fixture.expectFailure("while true do end", "exceeded 5000000 instructions");
    try fixture.expectFailure(
        \\while true do
        \\  pcall(function() while true do end end)
        \\end
    , "exceeded 5000000 instructions");
    try fixture.expectFailure("return string.rep(\"x\", 1 << 40)", "at most 16777216 repeats");
    try fixture.expectFailure("return (\"\"):rep(1e18)", "at most 16777216 repeats");
    // A fresh budget for the next chunk: it runs as any other.
    try fixture.expectAnswer("local total = 0 for index = 1, 1000 do total = total + index end return total", "500500");
}

test "the memory cap is an error for the chunk, not a crash, and the state works after" {
    var fixture: Fixture = undefined;
    try fixture.start(.{ .memory_limit_bytes = 4 * 1024 * 1024 });
    defer fixture.deinit();

    try fixture.expectFailure(
        \\local hoard = {}
        \\for index = 1, 10000000 do hoard[index] = { index } end
    , "not enough memory");
    try fixture.expectAnswer("return 6 * 7", "42");
}

test "the shared libraries are read-only, a chunk's globals die with it, and it owns no timers" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();

    try fixture.expectFailure("string.format = nil", "string is shared by every script");
    try fixture.expectFailure("math.random = function() return 4 end", "math is shared by every script");
    try fixture.expectAnswer("return string.format(\"%d coins\", 3)", "\"3 coins\"");
    try fixture.expectAnswer("speed = 2 return speed", "2");
    try fixture.expectAnswer("return speed", "null");
    try fixture.expectFailure("zigame.after(1, function() end)", "only works inside a script");
    try fixture.expectFailure("zigame.world = nil", "the zigame API is read-only");
}

test "an error names run_lua and its line, and what ran before it stays done" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();

    try fixture.expectFailure("local x = \nx(", "run_lua:");
    try fixture.expectFailure(
        \\zigame.world.spawn("Before the error")
        \\local missing = zigame.world.find("Nobody")
        \\missing:set("Transform", {})
    , "run_lua:3:");
    try expect(findNamed(&fixture.harness.world, "Before the error") != null);
    // A chunk past the size limit is refused before it is compiled.
    const huge = try allocator.alloc(u8, run_lua.max_source + 1);
    defer allocator.free(huge);
    @memset(huge, 'x');
    try fixture.expectFailure(huge, "run_lua compiles at most");
}

test "the answer is bounded: a larger one is refused with the reason" {
    var fixture: Fixture = undefined;
    try fixture.start(.{});
    defer fixture.deinit();
    try fixture.expectFailure("local big = {} for index = 1, 4000 do big[index] = string.rep(\"x\", 100) end return big", "larger than 256 KiB");
    _ = components;
}
