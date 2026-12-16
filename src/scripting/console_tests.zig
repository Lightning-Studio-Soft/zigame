//! The console's Lua (`console.zig`, docs/SCRIPTING.md → "The console"): the
//! watch language, the read-only mode the agent's `eval` and every watch use,
//! the write mode the person's console line uses, and the value rendering.
//! Every assertion is read back from the World, never from the line's word.
const std = @import("std");
const support = @import("test_support.zig");
const console = @import("console.zig");

const Harness = support.Harness;
const Transform = support.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A runtime over a world with a Player at (0, 0.6, 2), a Start Flag and a
/// console state to evaluate against.
const Fixture = struct {
    harness: Harness = undefined,
    envs: console.Envs = .{},
    buffer: [console.max_output]u8 = undefined,
    player: support.Entity = 0,

    fn start(self: *Fixture) !void {
        self.* = .{};
        try self.harness.start(.{});
        self.player = try self.harness.world.createNamedEntity("Player");
        try self.harness.world.setComponent(self.player, Transform, .{ .position = .{ 0, 0.6, 2, 0 } });
        const flag = try self.harness.world.createNamedEntity("Start Flag");
        try self.harness.world.setComponent(flag, Transform, .{ .position = .{ -3, 0, 0, 0 } });
    }

    fn deinit(self: *Fixture) void {
        self.harness.deinit();
    }

    fn read(self: *Fixture, source: []const u8) console.Outcome {
        return console.evaluate(self.harness.runtime, &self.envs, source, .read_only, &self.buffer);
    }

    fn write(self: *Fixture, source: []const u8) console.Outcome {
        return console.evaluate(self.harness.runtime, &self.envs, source, .write, &self.buffer);
    }

    fn expectValue(self: *Fixture, source: []const u8, wanted: []const u8) !void {
        const outcome = self.read(source);
        if (!outcome.ok) {
            std.debug.print("{s} -> error {s}\n", .{ source, outcome.text });
            return error.EvalFailed;
        }
        try expectEqualStrings(wanted, outcome.text);
    }

    fn playerY(self: *Fixture) f32 {
        return self.harness.world.getComponent(self.player, Transform).?.position[1];
    }
};

test "a watch expression reads a component field of an entity by name" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectValue("Player.Transform.position.y", "0.6");
    try fixture.expectValue("Player.Transform.position.x + 1", "1");
    // A vector reads as a vector, not as a table of six keys.
    try fixture.expectValue("Player.Transform.position", "(0, 0.6, 2)");
    try fixture.expectValue("Player.name", "\"Player\"");
}

test "a name that is not an identifier is reached through entity(), and so is an id" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectValue("entity(\"Start Flag\").Transform.position.x", "-3");
    var line: [64]u8 = undefined;
    const by_id = try std.fmt.bufPrint(&line, "entity({d}).name", .{fixture.player});
    try fixture.expectValue(by_id, "\"Player\"");
}

test "a name nothing has is nil, and indexing it names the global in the error" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectValue("Nobody", "nil");
    const outcome = fixture.read("Nobody.Transform.position.y");
    try expect(!outcome.ok);
    try expect(std.mem.startsWith(u8, outcome.text, "console:1:"));
    try expect(std.mem.indexOf(u8, outcome.text, "Nobody") != null);
    // A component the registry does not have is named too.
    const typo = fixture.read("Player.Transfrom");
    try expect(!typo.ok);
    try expect(std.mem.indexOf(u8, typo.text, "Transfrom") != null);
}

test "read-only refuses every write and leaves the world as it was" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const refused = [_][]const u8{
        "Player.Transform = { position = { y = 5 } }",
        "Player:set(\"Transform\", { position = { y = 5 } })",
        "vars.coins = 3",
        "speed = 5",
        "string.rep = nil",
        "zigame.world.destroy(Player)",
    };
    for (refused) |source| {
        const outcome = fixture.read(source);
        if (outcome.ok) {
            std.debug.print("read-only ran a write: {s}\n", .{source});
            return error.WriteAllowed;
        }
    }
    try expectEqual(@as(f32, 0.6), fixture.playerY());
    // The game's randomness is not the console's to draw from: a watch that
    // called `math.random` would shift every number the game draws after it.
    try fixture.expectValue("math.random", "nil");
    // The libraries a game script shares are intact.
    try fixture.expectValue("string.rep(\"ab\", 2)", "\"abab\"");
}

test "a watch reads the Transform shortcuts and get_many, and only a console line writes through them" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectValue("select(2, Player:position())", "0.6, 2");
    try fixture.expectValue("world.get_many({ Player, entity(\"Start Flag\") }, \"Transform\", \"position\")[2]", "-3");
    const refused = [_][]const u8{
        "Player:set_position(nil, 5)",
        "world.set_many({ Player }, \"Transform\", \"position\", nil, { 5 })",
        "zigame.world.set_many({ Player }, \"Transform\", \"position\", nil, { 5 })",
    };
    for (refused) |source| {
        const outcome = fixture.read(source);
        if (outcome.ok) {
            std.debug.print("read-only ran a write: {s}\n", .{source});
            return error.WriteAllowed;
        }
    }
    try expectEqual(@as(f32, 0.6), fixture.playerY());
    try expect(fixture.write("Player:set_position(nil, 5)").ok);
    try expectEqual(@as(f32, 5), fixture.playerY());
    try expect(fixture.write("zigame.world.set_many({ Player }, \"Transform\", \"position\", nil, { 7 })").ok);
    try expectEqual(@as(f32, 7), fixture.playerY());
}

test "read-only holds for an entity handle found inside a component, too" {
    // The console wrapped the handles `entity()` and a global name give; an
    // entity FIELD of a component came back as a real handle, with `set`, `add`
    // and `remove` on it — `eval` and every watch could write through it.
    // Read-only is now the runtime's rule, not the
    // environment's shape.
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const camera = try fixture.harness.world.createNamedEntity("Cam");
    try fixture.harness.world.setComponent(camera, support.components.FollowCamera, .{ .target = fixture.player });
    const refused = [_][]const u8{
        "Cam.FollowCamera.target:set(\"Transform\", { position = { y = 99 } })",
        "Cam.FollowCamera.target:remove(\"Transform\")",
        "Cam.FollowCamera.target:add(\"Spinner\", {})",
        "(function() Cam.FollowCamera.target:set(\"Transform\", { position = { y = 42 } }) end)()",
    };
    for (refused) |source| {
        const outcome = fixture.read(source);
        if (outcome.ok) {
            std.debug.print("read-only ran a write: {s}\n", .{source});
            return error.WriteAllowed;
        }
    }
    try expectEqual(@as(f32, 0.6), fixture.playerY());
    try expect(fixture.harness.world.getComponent(fixture.player, support.components.Spinner) == null);
    // Reading through the same handle is still what a watch is for.
    try fixture.expectValue("Cam.FollowCamera.target.name", "\"Player\"");
    // And write mode, the person's console, still writes.
    try expect(fixture.write("Cam.FollowCamera.target:set(\"Transform\", { position = { y = 5 } })").ok);
    try expectEqual(@as(f32, 5), fixture.playerY());
}

test "pcall, string.rep and table.move cannot hide a runaway line from the budget" {
    // The hook reset the count BEFORE raising, so `pcall` caught the error and
    // the loop went on with a fresh budget, forever; and `string.rep("", n)`
    // and `table.move` loop in C, where the count hook never runs — a
    // `zigame.fields` default of `(""):rep(1e18)` hung the editor at open.
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    for ([_][]const u8{
        "while true do pcall(function() while true do end end) end",
        "string.rep(\"\", 1 << 62)",
        "(\"\"):rep(1e18)",
        "table.move({}, 1, 1 << 62, 1)",
    }) |source| {
        const outcome = fixture.write(source);
        try expect(!outcome.ok);
    }
    try fixture.expectValue("1 + 1", "2");
    try fixture.expectValue("string.rep(\"ab\", 3)", "\"ababab\"");
    try fixture.expectValue("#table.move({1, 2, 3}, 1, 3, 1, {})", "3");
}

test "write mode sets a component, defines console globals and reaches the zigame API" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const set = fixture.write("Player.Transform = { position = { y = 5 } }");
    try expect(set.ok);
    try expectEqual(@as(f32, 5), fixture.playerY());
    try expect(fixture.write("Player:set(\"Transform\", { position = { y = 7 } })").ok);
    try expectEqual(@as(f32, 7), fixture.playerY());
    // A global a line defines is there for the next line.
    try expect(fixture.write("step = 2").ok);
    const next = fixture.write("step * 3");
    try expect(next.ok);
    try expectEqualStrings("6", next.text);
    try expect(fixture.write("zigame.world.find(\"Player\") ~= nil").ok);
    // …and none of it leaked into the read-only environment.
    try fixture.expectValue("step", "nil");
}

test "a runaway line is stopped by the instruction budget and the next one runs" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const outcome = fixture.write("while true do end");
    try expect(!outcome.ok);
    try expect(std.mem.indexOf(u8, outcome.text, "instructions") != null);
    try fixture.expectValue("1 + 1", "2");
}

test "values render compactly: numbers trimmed, strings quoted, tables sorted, several results joined" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectValue("1 / 3", "0.3333");
    try fixture.expectValue("-0.0300001", "-0.03");
    try fixture.expectValue("\"hi\"", "\"hi\"");
    try fixture.expectValue("{ b = 2, a = true }", "{a = true, b = 2}");
    try fixture.expectValue("1, 2", "1, 2");
    try fixture.expectValue("nil", "nil");
    const statement = fixture.write("local unused = 1");
    try expect(statement.ok);
    try expectEqualStrings("", statement.text);
    var wanted: [64]u8 = undefined;
    try fixture.expectValue("Player", try std.fmt.bufPrint(&wanted, "entity {d} \"Player\"", .{fixture.player}));
}

test "a syntax error is reported with the console's own name, not a script's" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const outcome = fixture.read("Player.Transform.");
    try expect(!outcome.ok);
    try expect(std.mem.startsWith(u8, outcome.text, "console:1:"));
    // Nothing the console did is a script failure.
    try expectEqual(@as(usize, 0), fixture.harness.runtime.errorCount());
}
