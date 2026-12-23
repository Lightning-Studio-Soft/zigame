//! The old names a script says, found by parsing it, and the script saying
//! today's. The renames are made up: of the API in `old_lua_tests.rows`, and of
//! the component `Grip`, which was `Clasp` (`ecs/renamed_fixture.zig`).
const std = @import("std");
const core = @import("../core.zig");
const component_meta = @import("../ecs/component_meta.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const old_names = @import("../scene/old_names.zig");
const old_lua_names = @import("old_lua_names.zig");
const old_lua_tests = @import("old_lua_tests.zig");
const lua_old_names = @import("lua_old_names.zig");
const run_lua = @import("run_lua.zig");
const support = @import("test_support.zig");

const left = lua_old_names.left;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Scripts of a project whose engine made the made-up renames.
const Scripts = struct {
    arena_state: std.heap.ArenaAllocator,
    registry: core.ecs.ComponentRegistry,
    own: lua_old_names.Own = .{},
    pretended: []const old_lua_names.OldLua,

    fn init() !Scripts {
        var self: Scripts = .{
            .arena_state = .init(std.testing.allocator),
            .registry = .init(std.testing.allocator),
            .pretended = old_lua_names.pretend(&old_lua_tests.rows),
        };
        try core.components.registerBuiltins(&self.registry);
        try renamed_fixture.register(&self.registry);
        return self;
    }

    fn deinit(self: *Scripts) void {
        _ = old_lua_names.pretend(self.pretended);
        self.registry.deinit();
        self.arena_state.deinit();
    }

    fn find(self: *Scripts, text: []const u8) ![]const lua_old_names.Found {
        const arena = self.arena_state.allocator();
        try self.own.add(arena, text);
        return lua_old_names.find(arena, &self.registry, &self.own, text);
    }

    /// `text` is rewritten to `expected`, which has nothing left to rewrite.
    fn expectRewritten(self: *Scripts, expected: []const u8, text: []const u8) !void {
        const arena = self.arena_state.allocator();
        try expectEqualStrings(expected, try old_names.rewrite(arena, text, try self.find(text)));
        try expectEqualStrings(expected, try old_names.rewrite(arena, expected, try self.find(expected)));
    }

    /// Nothing in `text` is rewritten, and what is said of it is `lines`:
    /// `<line>: <old name>: <why it stays>`.
    fn expectLeft(self: *Scripts, lines: []const []const u8, text: []const u8) !void {
        const found = try self.find(text);
        for (found, 0..) |one, index| {
            const said = try std.fmt.allocPrint(self.arena_state.allocator(), "{d}: {s}: {s}", .{ one.line, one.use.was, one.left });
            if (index == lines.len) {
                std.debug.print("also: {s}\n", .{said});
                return error.FoundMore;
            }
            try expectEqualStrings(lines[index], said);
        }
        try expectEqual(lines.len, found.len);
        try expectEqualStrings(text, try old_names.rewrite(self.arena_state.allocator(), text, found));
    }
};

test "lua_old: every kind of old name is written anew, and no other byte changes" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectRewritten(
        \\-- zigame.world.locate, Clasp and range are said here as well
        \\local W = zigame.world
        \\local grip, speed = nil, 4
        \\
        \\function on_update(self, dt)
        \\  local hand = W.find("Hand") or zigame.world.find('Claw')
        \\  local other = zigame.world.find("Other")
        \\  hand:set_position(1, 2, 3)
        \\  if self:has("Grip") and hand:get("Grip").reach > 3 then
        \\    grip = self:get [[Grip]]
        \\    grip.reach = grip.reach + 1; grip["reach"] = 2
        \\    self:set("Grip", { reach = 3, shape = "box", note = "Clasp range cube" })
        \\  end
        \\  local fields = { ["reach"] = 5 }
        \\  fields.shape = "box"
        \\  hand:add("Grip", fields)
        \\  if grip.shape == "box" or "box" ~= grip.shape then print("range") end
        \\  for _, finger in ipairs(grip.fingers) do finger.size = 2 end
        \\  grip.fingers[1].size = 1
        \\  for _, each in ipairs(zigame.world.find_with("Grip")) do each:set_position(0, 0, 0) end
        \\  local sizes = zigame.world.get_many(W.find_in_radius(0, 0, 0, 5, "Grip"), "Grip", "reach")
        \\  local timer = zigame.after(1, function() print("done") end)
        \\  timer:cancel()
        \\end
        \\
    ,
        \\-- zigame.world.locate, Clasp and range are said here as well
        \\local W = zigame.scenery
        \\local grip, speed = nil, 4
        \\
        \\function on_frame(self, dt)
        \\  local hand = W.locate("Hand") or zigame.world.locate('Claw')
        \\  local other = zigame.locate("Other")
        \\  hand:shift(1, 2, 3)
        \\  if self:has("Clasp") and hand:get("Clasp").range > 3 then
        \\    grip = self:get [[Clasp]]
        \\    grip.range = grip.distance + 1; grip["range"] = 2
        \\    self:set("Clasp", { range = 3, shape = "cube", note = "Clasp range cube" })
        \\  end
        \\  local fields = { ["range"] = 5 }
        \\  fields.shape = "cube"
        \\  hand:add("Clasp", fields)
        \\  if grip.shape == "cube" or "cube" ~= grip.shape then say("range") end
        \\  for _, finger in ipairs(grip.digits) do finger.width = 2 end
        \\  grip.digits[1].width = 1
        \\  for _, each in ipairs(zigame.world.find_with("Clasp")) do each:shift(0, 0, 0) end
        \\  local sizes = zigame.world.get_many(W.find_in_radius(0, 0, 0, 5, "Clasp"), "Clasp", "range")
        \\  local timer = zigame.after(1, function() say("done") end)
        \\  timer:stop()
        \\end
        \\
    );
}

test "lua_old: a function uses what another one, further down, sets" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectRewritten(
        \\local find, grip
        \\function on_update(self) held.reach = grip.reach + find("Hand"):get("Grip").reach end
        \\function on_start(self)
        \\  find = zigame.world.find
        \\  grip = self:get("Grip")
        \\  held = self:get("Grip")
        \\end
    ,
        \\local find, grip
        \\function on_update(self) held.range = grip.range + find("Hand"):get("Clasp").range end
        \\function on_start(self)
        \\  find = zigame.world.locate
        \\  grip = self:get("Clasp")
        \\  held = self:get("Clasp")
        \\end
    );
}

test "lua_old: a callback given as a value, and called by the script itself" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectRewritten(
        \\on_update = function(self) self:get("Grip").reach = 1 end
        \\function on_start(self) on_update(self, 0) end
    ,
        \\on_frame = function(self) self:get("Clasp").range = 1 end
        \\function on_start(self) on_frame(self, 0) end
    );
    // A function of the script's own has the new name: the two would be one.
    try scripts.expectLeft(&.{ "1: script:on_frame: " ++ left.named_too, "3: script:on_frame: " ++ left.named_too },
        \\function on_frame(self) on_update(self, 5) end
        \\function on_update(self, metres) end
        \\function on_start(self) on_frame(self) end
    );
    // A function of the file's own is not the engine's.
    try scripts.expectRewritten(
        \\local function on_frame(self) end
        \\on_frame()
    ,
        \\local function on_frame(self) end
        \\on_frame()
    );
}

test "lua_old: the game's own names stay, whatever they are" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectLeft(&.{},
        \\local range, width = 3, 4
        \\local bag = { range = 3, Clasp = 1, locate = 2, digits = {} }
        \\bag.range = bag.locate + range
        \\local world = { locate = function(name) return name end }
        \\world.locate("Clasp")
        \\do local zigame = { locate = print } zigame.locate("x") end
        \\local function say(text) print(text) end
        \\say("Clasp")
        \\local grip = { range = 1 }
        \\print(grip.range, "cube", 'Clasp', [[range]], #"range")
        \\goto range
        \\::range::
        \\return { range = range }
    );
    // Nor in a scope that has ended, or not begun.
    try scripts.expectLeft(&.{},
        \\do local grip = zigame.world.find("Hand"):get("Grip") end
        \\grip = {}
        \\grip.range = 1
        \\repeat local range = 1 until range == 1
        \\for range = 1, 2 do print(range) end
        \\for range in pairs(grip) do print(range) end
    );
    // A local that is given two things stands for neither.
    try scripts.expectLeft(&.{},
        \\local fields = zigame.world.find("Hand")
        \\fields = { range = 3 }
        \\print(fields.range)
    );
}

test "lua_old: what is a component's table in one case and something else in another keeps its names, and they are said" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    // The table after an `or` has the old name, and nothing answers for it.
    try scripts.expectLeft(&.{ "2: range: " ++ left.perhaps, "3: range: " ++ left.perhaps, "4: range: " ++ left.perhaps },
        \\local grip = zigame.world.find("Hand"):get("Grip") or { range = 3 }
        \\print(grip.range)
        \\print((zigame.world.find("Hand"):get("Grip") or {}).range)
        \\grip.range = 4
    );
    // The same where the name is given its table in two places.
    try scripts.expectLeft(&.{"3: range: " ++ left.perhaps},
        \\local grip = zigame.world.find("Hand"):get("Grip")
        \\if not grip then grip = { range = 3 } end
        \\print(grip.range)
    );
    // A row of one, and the list of them.
    try scripts.expectLeft(&.{ "2: width: " ++ left.perhaps, "3: digits: " ++ left.perhaps, "3: width: " ++ left.perhaps },
        \\local grip = zigame.world.find("Hand"):get("Grip")
        \\for _, finger in ipairs(grip.fingers or {}) do print(finger.width) end
        \\for _, finger in ipairs((grip or {}).digits) do print(finger.width) end
    );
    // A word that is compared with one of these: no longer the engine's for sure.
    try scripts.expectLeft(&.{ "1: cube: " ++ left.compared, "2: cube: " ++ left.compared },
        \\local grip = zigame.world.find("Hand"):get("Grip") or { shape = "cube" }
        \\print(grip.shape == "cube")
    );
    // An old word in the field's place: written anew it would be another
    // word to whoever else reads it, and the comparison alone never holds.
    try scripts.expectLeft(&.{ "2: cube: " ++ left.compared, "2: cube: " ++ left.compared },
        \\local grip = zigame.world.find("Hand"):get("Grip")
        \\print((grip and grip.shape or "cube") == "cube")
    );
    // Nothing else with an old name can stand there: these are written anew.
    try scripts.expectRewritten(
        \\local grip = false or zigame.world.find("Hand"):get("Grip") or nil
        \\print(grip.reach, (grip and grip.shape or "none") == "box")
    ,
        \\local grip = false or zigame.world.find("Hand"):get("Clasp") or nil
        \\print(grip.range, (grip and grip.shape or "none") == "cube")
    );
}

test "lua_old: an entity's field and a table of rows are written anew only where any other field is" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.registry.register(rope);
    try scripts.expectLeft(&.{ "2: owner: " ++ left.read_too, "2: size: " ++ left.read_too, "2: knots: " ++ left.read_too },
        \\function on_start(self)
        \\  local fields = { owner = self, size = 4, knots = {} }
        \\  self:set("Rope", fields)
        \\  print(fields.owner, fields.size, fields.knots)
        \\end
    );
    try scripts.expectLeft(&.{ "1: owner: " ++ left.said_too, "1: knots: " ++ left.said_too }, "function on_start(self) self:set(\"Rope\", { owner = self, holder = self, knots = {}, ties = {} }) end");
    try scripts.expectRewritten(
        "function on_start(self) self:set(\"Rope\", { holder = self, ties = {} }) end",
        "function on_start(self) self:set(\"Rope\", { owner = self, knots = {} }) end",
    );
}

test "lua_old: a word is said wherever a file reads a member of that name, whatever it reads it from" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectLeft(&.{"1: cube: " ++ left.compared}, "local function is_box(grip) return grip.shape == \"cube\" end");
    try scripts.expectLeft(&.{ "2: cube: " ++ left.compared, "4: cube: " ++ left.compared },
        \\local hand = {}
        \\local sizes = { cube = 1 }
        \\function hand:start(entity) self.grip = entity:get("Grip") end
        \\function hand:is_box() return self.grip["shape"] == "cube" end
    );
    // A table the script wrote out itself has the words it was given.
    try scripts.expectLeft(&.{}, "local mine = { shape = \"cube\" }\nprint(mine.shape == \"cube\")");
    // And another member's words are not this one's.
    try scripts.expectLeft(&.{}, "local function is_box(grip) return grip.kind == \"cube\" end");
    // One that is given a word is not read, but what it is given may be.
    try scripts.expectLeft(&.{}, "local function hold(grip) grip.shape = \"cube\" print(\"cube\") end");
    try scripts.expectLeft(&.{"1: cube: " ++ left.compared}, "local function hold(grip, hand) grip.shape = hand.shape print(\"cube\") end");
    try scripts.expectLeft(&.{"1: cube: " ++ left.compared}, "local function hold(grip, held) held[grip.shape].range, grip.shape = 1, \"ball\" print(\"cube\") end");
}

test "lua_old: what may be the game's own is said, and stays" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    // Nothing in the project makes a `get`: this is an entity's.
    try scripts.expectRewritten("local function hold(thing) return thing:get(\"Grip\").reach end", "local function hold(thing) return thing:get(\"Clasp\").range end");
    // Another script does.
    try scripts.own.add(scripts.arena_state.allocator(), "local Bag = {}\nfunction Bag:get(name) return self[name] end\nBag.shift = print");
    try scripts.expectLeft(&.{
        "2: Clasp: " ++ left.own,
        "3: entity:shift: " ++ left.own,
    },
        \\local function hold(thing)
        \\  thing:get("Clasp").range = 1
        \\  thing:shift(1, 0, 0)
        \\end
    );
    // `self` of a callback is an entity all the same.
    try scripts.expectRewritten("function on_start(self) self:get(\"Grip\") self:set_position(1, 0, 0) end", "function on_start(self) self:get(\"Clasp\") self:shift(1, 0, 0) end");
}

test "lua_old: a table that does more than be handed over keeps its names" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectLeft(&.{
        "2: range: " ++ left.read_too,
        "2: cube: " ++ left.read_too,
        "3: range: " ++ left.read_too,
    },
        \\function on_start(self)
        \\  local fields = { range = 3, shape = "cube" }
        \\  fields.range = 4
        \\  self:set("Grip", fields)
        \\  print(fields.range)
        \\end
    );
    // `reach` is a name of today's, and does what `range` did.
    try scripts.expectLeft(&.{"1: range: " ++ left.said_too}, "function on_start(self) self:set(\"Grip\", { range = 3, reach = 4 }) end");
    // Of two old ones the newer does.
    const one = "function on_start(self) self:set(\"Grip\", { distance = 5, reach = 3 }) end";
    try scripts.expectRewritten(one, "function on_start(self) self:set(\"Grip\", { distance = 5, range = 3 }) end");
    try scripts.expectLeft(&.{"1: distance: " ++ left.said_too}, one);
}

test "lua_old: a name that comes through a variable is said, and stays" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectLeft(&.{
        "1: Clasp: " ++ left.variable,
        "1: range: " ++ left.variable,
        "1: cube: " ++ left.compared,
    },
        \\local name, field, shape = "Clasp", "range", "cube"
        \\function on_start(self)
        \\  local grip = self:get(name)
        \\  zigame.world.get_many({}, name, field)
        \\  return grip.shape == shape
        \\end
    );
}

test "lua_old: a word that is looked up, not compared, is said" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    const looked_up =
        \\local sizes = { cube = 1, ball = 2 }
        \\function on_start(self) print(sizes[self:get("Grip").shape], sizes.cube, "cube", "cubes") end
    ;
    try scripts.expectLeft(&.{ "1: cube: " ++ left.compared, "2: cube: " ++ left.compared, "2: cube: " ++ left.compared }, looked_up);
    // Not in a script that reads no such field.
    try scripts.expectLeft(&.{}, "local sizes = { cube = 1, ball = 2 }\nprint(sizes.cube)");
}

test "lua_old: a function in another table is written out anew, but not through a name of the script's own" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.expectRewritten(
        \\print(zigame.world.find("a"), zigame.world.find("b"), zigame.world.find)
    ,
        \\print(zigame.locate("a"), zigame["locate"]("b"), zigame . locate)
    );
    try scripts.expectLeft(&.{"2: zigame.locate: " ++ left.moved}, "local Z = zigame\nprint(Z.locate(\"Hand\"))");
}

test "lua_old: a script is read the same with either line end" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    const arena = scripts.arena_state.allocator();
    const script = "local text = \"one\\\ntwo\\z\n  three\" -- c\n--[[ a\nb ]] local long = [[\n]]\nfunction on_start(self) self:get(\"Clasp\") end\n";
    for ([_][]const u8{ "\n", "\r\n", "\n\r", "\r" }) |line_end| {
        const found = try scripts.find(try std.mem.replaceOwned(u8, arena, script, "\n", line_end));
        try expectEqual(1, found.len);
        try expectEqual(7, found[0].line);
    }
}

test "lua_old: a script that cannot be read is said, and whatever it names may be its own" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    const arena = scripts.arena_state.allocator();
    const broken = "local Bag = {}\nfunction Bag:get(name) return self[name] end\nfunction Bag:shift() end return = Bag";
    try std.testing.expectError(error.NotLua, scripts.find(broken));
    const user = "local bag = require(\"bag\")\nfunction on_start(self) bag:get(\"Clasp\") bag:shift(1, 2, 3) end";
    const found = try lua_old_names.find(arena, &scripts.registry, &scripts.own, user);
    try expectEqual(2, found.len);
    for (found) |one| try expectEqualStrings(left.own, one.left);
}

test "lua_old: a text that is no Lua, or a stranger's, holds nothing and ends" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    const arena = scripts.arena_state.allocator();
    for ([_][]const u8{
        "",
        "function on_frame(self",
        "zigame.world.locate(",
        "local x = = 3 zigame.world.locate()",
        "return 1 zigame.world.locate()",
        "end",
        "local t = { range = }",
        "for in do end",
        "x = zigame.world.locate \"open",
    }, 0..) |text, index| if (index == 0) try expectEqual(0, (try scripts.find(text)).len) else try std.testing.expectError(error.NotLua, scripts.find(text));
    // Deeper than Lua's own compiler goes.
    const deep = try arena.alloc(u8, 100_000);
    for ([_]u8{ '(', '{', '-' }) |sign| {
        @memset(deep, sign);
        if (sign == '-') for (deep, 0..) |*byte, index| {
            byte.* = if (index % 2 == 0) '-' else ' ';
        };
        const text = try std.mem.concat(arena, u8, &.{ "x = ", deep });
        try std.testing.expectError(error.NotLua, scripts.find(text));
    }
}

test "lua_old: a rewritten script does what it did, and says no old name" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    const old_script =
        \\local held
        \\function on_frame(self, dt)
        \\  held = zigame.world.locate("Hand"):get("Clasp")
        \\  self:set("Clasp", { range = held.range + 1, shape = "cube" })
        \\  self:shift(held.range, 0, 0)
        \\  if self:get("Clasp").shape ~= "cube" then error("the word") end
        \\end
    ;
    const new_script = try old_names.rewrite(scripts.arena_state.allocator(), old_script, try scripts.find(old_script));
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try renamed_fixture.register(&harness.registry);
    try harness.write("scripts/hand.lua", new_script);
    const entity = try harness.world.createNamedEntity("Hand");
    try harness.world.setComponent(entity, core.Transform, .{});
    try harness.world.setComponent(entity, renamed_fixture.Grip, .{ .reach = 2 });
    try harness.attach(entity, "scripts/hand.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(usize, 0), harness.runtime.old_names.len);
    try expectEqual(@as(f32, 3), harness.world.getComponent(entity, renamed_fixture.Grip).?.reach);
    try expectEqual(@as(f32, 2), harness.world.getComponent(entity, core.Transform).?.position[0]);
}

/// A component whose entity, number and rows had other names.
const Rope = struct { holder: u32 = 0, length: f32 = 1, ties: [2]Tie = @splat(.{}), tie_count: u8 = 0 };
const Tie = struct { at: f32 = 0 };
const rope = component_meta.describeWithRows(Rope, .{ .name = "Rope", .category = "Test" }, &.{
    .{ .name = "holder", .was = &.{.{ .name = "owner", .since = "1.2.0" }}, .field_type = .entity },
    .{ .name = "length", .was = &.{.{ .name = "size", .since = "1.2.0" }}, .field_type = .float },
}, &.{
    .{ .name = "ties", .was = &.{.{ .name = "knots", .since = "1.2.0" }}, .count_field = "tie_count", .fields = &.{.{ .name = "at", .field_type = .float }} },
});

/// What `source` says with `out(…)` when it is played for one frame as Hand's
/// script, or the first error of it.
fn played(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try renamed_fixture.register(&harness.registry);
    try harness.registry.register(rope);
    try harness.write("scripts/hand.lua", try std.mem.concat(arena, u8, &.{
        \\local said = {}
        \\local function out(value)
        \\  said[#said + 1] = type(value) == "number" and ("%g"):format(value) or tostring(value)
        \\  zigame.world.find("Out"):set("Tag", { value = table.concat(said, " ") })
        \\end
        \\
        ,
        source,
    }));
    const heard = try harness.world.createNamedEntity("Out");
    try harness.world.setComponent(heard, core.components.Tag, .{});
    _ = try harness.world.createNamedEntity("Bare");
    const entity = try harness.world.createNamedEntity("Hand");
    try harness.world.setComponent(entity, core.Transform, .{});
    try harness.world.setComponent(entity, renamed_fixture.Grip, .{ .reach = 2 });
    try harness.world.setComponent(entity, Rope, .{});
    try harness.attach(entity, "scripts/hand.lua");
    harness.runtime.update(0.016);
    const errors = harness.runtime.takeErrors();
    defer harness.runtime.freeErrors(errors);
    if (errors.len > 0) return std.fmt.allocPrint(arena, "error: {s}", .{errors[0].message});
    const tag = harness.world.getComponent(heard, core.components.Tag).?;
    return arena.dupe(u8, tag.value[0..tag.len]);
}

test "lua_old: a script does the same before it is rewritten and after" {
    var scripts = try Scripts.init();
    defer scripts.deinit();
    try scripts.registry.register(rope);
    const arena = scripts.arena_state.allocator();
    var others: usize = 0;
    for ([_]struct { says: []const u8, script: []const u8 }{
        .{ .says = "3 2", .script =
        \\function on_update(self)
        \\  local bare = zigame.world.find("Bare"):get("Clasp") or { range = 3 }
        \\  local held = self:get("Clasp") or { range = 3 }
        \\  out(bare.range) out(held.range)
        \\end
        },
        .{ .says = "3", .script =
        \\function on_update(self)
        \\  out((zigame.world.find("Bare"):get("Clasp") or { range = 3 }).range)
        \\end
        },
        .{ .says = "3", .script =
        \\local defaults = { range = 3 }
        \\function on_update(self)
        \\  local bare = zigame.world.find("Bare")
        \\  local grip = bare:has("Clasp") and bare:get("Clasp") or defaults
        \\  out(grip.range)
        \\end
        },
        .{ .says = "true", .script =
        \\function on_update(self)
        \\  local grip = zigame.world.find("Bare"):get("Clasp") or { shape = "cube" }
        \\  out(grip.shape == "cube")
        \\end
        },
        .{ .says = "3", .script =
        \\function on_update(self)
        \\  local grip = zigame.world.find("Bare"):get("Clasp")
        \\  if not grip then grip = { range = 3 } end
        \\  out(grip.range)
        \\end
        },
        .{ .says = "2 nil", .script =
        \\function on_update(self)
        \\  local grip = self:get("Clasp") or {}
        \\  local bare = zigame.world.find("Bare"):get("Clasp") or {}
        \\  out(grip.range) out(bare.range)
        \\end
        },
        .{ .says = "3 2", .script =
        \\local function far(grip) grip = grip or { range = 3 } return grip.range end
        \\function on_update(self) out(far()) out(far(self:get("Clasp"))) end
        },
        .{ .says = "2", .script =
        \\function on_update(self)
        \\  local grip = self:get("Clasp")
        \\  for _, name in ipairs({ "range" }) do out(grip[name]) end
        \\end
        },
        .{ .says = "3", .script =
        \\local fields = { range = 3 }
        \\local function show() out(fields.range) end
        \\function on_update(self) self:set("Clasp", fields) show() end
        },
        .{ .says = "4", .script =
        \\function on_update(self)
        \\  local fields = { range = 3 }
        \\  self:set("Clasp", fields)
        \\  fields.range = 4
        \\  self:set("Clasp", fields)
        \\  out(self:get("Clasp").range)
        \\end
        },
        .{ .says = "5", .script =
        \\function on_update(self, dt)
        \\  self:set("Clasp", dt > 1 and { range = 3 } or { range = 5 })
        \\  out(self:get("Clasp").range)
        \\end
        },
        .{ .says = "7", .script =
        \\function on_update(self)
        \\  local fields = setmetatable({}, { __index = { range = 7 } })
        \\  self:set("Clasp", { range = fields.range })
        \\  out(self:get("Clasp").range)
        \\end
        },
        .{ .says = "range", .script =
        \\function on_update(self)
        \\  local fields = { range = 7 }
        \\  self:set("Clasp", fields)
        \\  for name in pairs(fields) do out(name) end
        \\end
        },
        .{ .says = "9", .script =
        \\function on_update(self)
        \\  local copy = {}
        \\  for name, value in pairs(self:get("Clasp")) do if type(value) == "number" then copy[name] = value end end
        \\  copy.reach = nil
        \\  copy.range = 9
        \\  self:set("Clasp", copy)
        \\  out(self:get("Clasp").range)
        \\end
        },
        .{ .says = "9 9", .script =
        \\local kinds = { small = { range = 1 }, big = { range = 9 } }
        \\function on_update(self)
        \\  self:set("Clasp", kinds.big)
        \\  out(kinds.big.range) out(self:get("Clasp").range)
        \\end
        },
        .{ .says = "true 4", .script =
        \\function on_update(self)
        \\  local fields = { owner = self, size = 4 }
        \\  self:set("Rope", fields)
        \\  out(fields.owner ~= nil) out(fields.size)
        \\end
        },
        .{ .says = "true", .script =
        \\function on_update(self)
        \\  self:set("Rope", { owner = zigame.world.find("Bare"), holder = self })
        \\  out(self:get("Rope").holder == self)
        \\end
        },
        .{ .says = "true", .script =
        \\function on_update(self)
        \\  self:set("Rope", { holder = self, owner = zigame.world.find("Bare") })
        \\  out(self:get("Rope").holder == self)
        \\end
        },
        .{ .says = "true", .script =
        \\function on_update(self)
        \\  local other = zigame -- the world
        \\    .locate("Bare")
        \\  out(other ~= nil)
        \\end
        },
    }) |case| {
        const before = try played(arena, case.script);
        const today = try old_names.rewrite(arena, case.script, try scripts.find(case.script));
        const after = try played(arena, today);
        if (std.mem.eql(u8, case.says, before) and std.mem.eql(u8, before, after)) continue;
        std.debug.print("\"{s}\" before and \"{s}\" after, where it is \"{s}\":\n{s}\nwritten anew:\n{s}\n", .{ before, after, case.says, case.script, today });
        others += 1;
    }
    try expectEqual(0, others);
}

/// The Session's side of `zigame.world.spawn_prefab`.
const Claw = struct {
    fn spawn(ctx: *anyopaque, _: []const u8, _: ?[3]f32, _: ?[]const u8, _: ?core.ecs.Entity) ?core.ecs.Entity {
        const world: *core.ecs.World = @ptrCast(@alignCast(ctx));
        return world.createNamedEntity("Claw") catch null;
    }
    fn claim(_: *anyopaque, _: core.ecs.Entity, _: core.ecs.Entity) void {}
    fn reparented(_: *anyopaque, _: core.ecs.Entity) void {}
};

test "lua_old: what the finder knows of the API is what the API does" {
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const script =
        \\local function entity(value) assert(type(value.set_position) == "function" and value.get and value.set and value.has and value.add and value.remove) end
        \\local function entities(list) assert(#list > 0) for _, each in ipairs(list) do entity(each) end end
        \\local function handle(value) assert(value.cancel and not value.set_position) end
        \\function on_start(self)
        \\  entity(self)
        \\  self:add("Tag", { value = "hand" })
        \\  entity(zigame.world.find("Hand"))
        \\  entity(zigame.world.get(self.id))
        \\  entity(zigame.world.spawn("New"))
        \\  entity(zigame.world.spawn_prefab("prefabs/claw.json"))
        \\  entities(zigame.world.find_by_tag("hand"))
        \\  entities(zigame.world.find_with("Tag"))
        \\  entities(zigame.world.find_in_radius(0, 0, 0, 5, "Tag"))
        \\  entities(zigame.world.find_in_radius({ 0, 0, 0 }, 5, "Tag"))
        \\  entities(zigame.world.entities())
        \\  local child = zigame.world.spawn("Finger")
        \\  child:set_parent(self)
        \\  entity(child:parent())
        \\  entity(self:find_child("Finger"))
        \\  entities(self:children())
        \\  handle(zigame.after(1, print))
        \\  handle(zigame.every(1, print))
        \\  handle(zigame.spawn(function() end))
        \\  handle(zigame.on("done", print))
        \\  local list = { self }
        \\  assert(zigame.world.get_many(list, "Transform", "position"))
        \\  zigame.world.set_many(list, "Transform", "position", { 1, 2, 3 })
        \\  assert(self:get("Transform").position.x == 1 and self:add("Transform").position.x == 1)
        \\end
        \\function on_update(self) entity(self) updated = true end
        \\function on_reload(self) entity(self) end
        \\function on_destroy(self) entity(self) end
    ;
    try harness.write("scripts/hand.lua", script);
    // A prefab is the Session's to make.
    harness.runtime.world_hook = .{ .ctx = &harness.world, .spawnPrefab = Claw.spawn, .claimLike = Claw.claim, .afterReparent = Claw.reparented };
    const entity = try harness.world.createNamedEntity("Hand");
    try harness.world.setComponent(entity, core.Transform, .{});
    try harness.attach(entity, "scripts/hand.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    // Every row is proved above; physics needs a world of its own.
    for (lua_old_names.gives) |row| if (!std.mem.startsWith(u8, row.path, "zigame.physics.")) try expect(std.mem.indexOf(u8, script, row.path) != null);
    for (lua_old_names.takes) |row| try expect(std.mem.indexOf(u8, script, row.path) != null);
    for (lua_old_names.callbacks) |name| try expect(std.mem.indexOf(u8, script, name) != null);
}
