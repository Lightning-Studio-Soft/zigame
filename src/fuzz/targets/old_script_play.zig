//! Fuzz target: what a project's script does, before an upgrade and after it
//! (`scripting/lua_old_names.zig`). The input's bytes choose a script that says
//! the made-up old names in the ways a game's does: of a component's table, of
//! one that another table may stand for, of a table of its own that it hands
//! over, reads, copies and compares. It is run where the names are still the old
//! ones, then where they are today's, as it is and rewritten: it prints the same.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const component_meta = @import("../../ecs/component_meta.zig");
const reactions_mod = @import("../../components/reactions.zig");
const renamed_fixture = @import("../../ecs/renamed_fixture.zig");
const old_names = @import("../../scene/old_names.zig");
const lua_old_names = @import("../../scripting/lua_old_names.zig");
const old_lua_names = @import("../../scripting/old_lua_names.zig");
const old_lua_tests = @import("../../scripting/old_lua_tests.zig");
const run_lua = @import("../../scripting/run_lua.zig");
const Harness = @import("../../scripting/test_support.zig").Harness;

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Grip = renamed_fixture.Grip;

/// What of an input is read: a script of about 3 KB. The coverage-guided fuzzer
/// hands over up to 64 KiB, and a script of that many statements is longer than
/// `run_lua` compiles.
const max_input_bytes = 160;

/// What a project's Lua does once its old names are rewritten.
pub const target = Target{
    .name = "old_script_play",
    .format = .binary,
    .run = runOldScriptPlay,
    .budget = .{ .base = 32 << 20 },
    .max_input_bytes = max_input_bytes,
};

/// `Grip` as it was, by the names of the zigame the script was written for.
const Clasp = struct {
    range: f32 = 1.5,
    shape: Shape = .ball,
    note: [32]u8 = @splat(0),
    note_len: u8 = 0,
    shows: [64]u8 = @splat(0),
    shows_len: u8 = 0,
    digits: [4]Digit = @splat(.{}),
    digit_count: u8 = 0,
    reactions: [reactions_mod.capacity]reactions_mod.Row = @splat(.{}),
    reaction_count: u8 = 0,

    const Shape = enum(u8) { cube, ball };
    const Digit = struct { width: f32 = 0.25, shape: Shape = .ball };
};

const clasp = component_meta.describeWithRows(Clasp, .{ .name = "Clasp", .category = "Test" }, &.{
    .{ .name = "range", .field_type = .float, .min = 0, .max = 100 },
    .{ .name = "shape", .field_type = .enum_field },
    .{ .name = "note", .field_type = .string, .len_field = "note_len" },
    .{ .name = "shows", .field_type = .string, .len_field = "shows_len", .names = .list },
}, &.{
    .{ .name = "digits", .count_field = "digit_count", .fields = &.{ .{ .name = "width", .field_type = .float }, .{ .name = "shape", .field_type = .enum_field } } },
    reactions_mod.rows_descriptor,
});

/// How much one script showed.
pub const Shown = struct {
    /// How many things it said.
    said: usize = 0,
    /// Whether that was held against what it says once it is rewritten.
    rewritten: bool = false,
    /// And against what it says on this zigame as it is.
    kept: bool = false,
};

fn runOldScriptPlay(allocator: Allocator, input: []const u8) anyerror!void {
    _ = try play(allocator, input);
}

/// Plays the script that `input` chooses, and fails where it says something else.
pub fn play(allocator: Allocator, input: []const u8) anyerror!Shown {
    const before = old_lua_names.pretend(&old_lua_tests.rows);
    defer _ = old_lua_names.pretend(before);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var maker: Maker = .{ .arena = arena, .bytes = input[0..@min(input.len, max_input_bytes)] };
    const script = try maker.make();

    var then: Harness = undefined;
    try then.startOn(allocator, .{});
    defer then.deinit();
    try then.registry.register(clasp);
    var now: Harness = undefined;
    try now.startOn(allocator, .{});
    defer now.deinit();
    try renamed_fixture.register(&now.registry);

    var own: lua_old_names.Own = .{};
    try own.add(arena, script);
    const found = try lua_old_names.find(arena, &now.registry, &own, script);
    const today = try old_names.rewrite(arena, script, found);
    const was = try played(arena, &then, script);
    var shown: Shown = .{ .said = std.mem.countScalar(u8, was, ' ') };
    // The engine answers today's word, so what a script compares with an old one
    // is rewritten, or left for somebody to look at.
    for (found) |one| {
        if (std.mem.eql(u8, one.left, lua_old_names.left.compared)) break;
    } else {
        const is = try played(arena, &now, today);
        if (!std.mem.eql(u8, was, is)) return other(arena, "old_script_play: a script does something else once its names are rewritten", script, today, was, is);
        shown.rewritten = true;
    }
    if (maker.compares) return shown;
    const is = try played(arena, &now, script);
    if (!std.mem.eql(u8, was, is)) return other(arena, "old_script_play: a script of an older zigame does something else on this one", script, "", was, is);
    shown.kept = true;
    return shown;
}

fn other(arena: Allocator, comptime what: []const u8, script: []const u8, today: []const u8, was: []const u8, is: []const u8) anyerror {
    std.debug.print("\n{s}\n\n  rewritten:\n{s}\n", .{ script, today });
    return common.oracle(what, try std.fmt.allocPrint(arena, "it said {s}", .{was}), try std.fmt.allocPrint(arena, "it said {s}", .{is}));
}

/// What `script` answers in the world of `harness`, in today's names.
fn played(arena: Allocator, harness: *Harness, script: []const u8) ![]const u8 {
    var entities = harness.world.entityIterator();
    var gone: std.ArrayList(@TypeOf(entities.next().?)) = .empty;
    while (entities.next()) |entity| try gone.append(arena, entity);
    for (gone.items) |entity| _ = harness.world.destroyEntity(entity);
    for ([_][]const u8{ "Bare", "Hand", "Claw" }, 0..) |name, index| {
        const entity = try harness.world.createNamedEntity(name);
        if (index == 0) continue;
        if (harness.registry.getMetaByName("Grip") != null) {
            var grip: Grip = .{ .reach = @floatFromInt(index * 2), .shape = if (index == 1) .box else .ball, .finger_count = 1 };
            grip.fingers[0].size = 0.5;
            try harness.world.setComponent(entity, Grip, grip);
        } else {
            var one: Clasp = .{ .range = @floatFromInt(index * 2), .shape = if (index == 1) .cube else .ball, .digit_count = 1 };
            one.digits[0].width = 0.5;
            try harness.world.setComponent(entity, Clasp, one);
        }
    }
    var words = switch (try run_lua.run(harness.runtime, script, arena)) {
        .ok => |answer| answer,
        .failed => |why| return other(arena, "old_script_play: a script did not run to its end", script, "", "all of it", why),
    };
    for ([_][2][]const u8{ .{ "cube", "box" }, .{ "range", "reach" }, .{ "digits", "fingers" }, .{ "width", "size" } }) |renamed| {
        words = try std.mem.replaceOwned(u8, arena, words, renamed[0], renamed[1]);
    }
    return words;
}

/// Writes the script its bytes choose. With none left it chooses the first of
/// everything, which ends. Among its seeds `fallback.txt`, `read-too.txt` and
/// `compared.txt` spell three scripts that once did something else rewritten.
const Maker = struct {
    arena: Allocator,
    bytes: []const u8,
    at: usize = 0,
    text: std.ArrayList(u8) = .empty,
    depth: usize = 0,
    /// Whether it reads words: one script in four. Every old one it says is then
    /// left for somebody to look at, and nothing holds it against the script
    /// rewritten.
    reads_words: bool = false,
    /// Whether it compares a word with another.
    compares: bool = false,

    const start =
        \\local said = {}
        \\local function out(value) said[#said + 1] = type(value) == "number" and ("%g"):format(value) or tostring(value) end
        \\local function first(one, other) return one or other end
        \\local function show(grip) if grip then out(grip.range) end end
        \\local hand, bare = zigame.world.find("Hand"), zigame.world.locate("Bare")
        \\local kinds = { small = { range = 1 }, big = { range = 7 } }
        \\local one, two, three
        \\
    ;
    /// What it holds before the first statement.
    const holds = [_][]const u8{
        "",
        "one = hand:get(\"Clasp\")\n",
        "one, two = hand:get(\"Clasp\"), { range = 5 }\n",
        "one, two, three = { range = 5 }, hand:get(\"Clasp\"), bare:get(\"Clasp\") or { range = 3 }\n",
    };
    /// A statement that fails ends it: what it said until then still counts.
    const run = "local done, why = pcall(function()\n";
    const finish =
        \\end)
        \\if not done then out("failed on line " .. (tostring(why):match(":(%d+):") or "?")) end
        \\return table.concat(said, " ") .. " "
        \\
    ;
    const places = [_][]const u8{ "one", "two", "three" };
    const entities = [_][]const u8{ "hand", "bare", "zigame.world.find(\"Claw\")", "zigame.locate(\"Hand\")" };

    fn make(self: *Maker) ![]const u8 {
        self.reads_words = self.choose(4) == 3;
        try self.text.appendSlice(self.arena, start);
        try self.text.appendSlice(self.arena, holds[self.choose(holds.len)]);
        try self.text.appendSlice(self.arena, run);
        while (self.at < self.bytes.len) try self.statement();
        try self.text.appendSlice(self.arena, finish);
        return self.text.items;
    }

    fn choose(self: *Maker, count: usize) usize {
        if (self.at == self.bytes.len) return 0;
        defer self.at += 1;
        return self.bytes[self.at] % count;
    }

    fn write(self: *Maker, comptime format: []const u8, values: anytype) !void {
        try self.text.print(self.arena, format, values);
    }

    fn place(self: *Maker) []const u8 {
        return places[self.choose(places.len)];
    }

    fn entity(self: *Maker) []const u8 {
        return entities[self.choose(entities.len)];
    }

    /// One of the tables inside a table of the script's own.
    fn kind(self: *Maker) []const u8 {
        return if (self.choose(2) == 0) "kinds.big" else "kinds.small";
    }

    /// A table of the script's own with the component's fields.
    fn literal(self: *Maker) !void {
        const number = self.choose(9);
        switch (self.choose(6)) {
            0 => try self.write("{{ range = {d} }}", .{number}),
            1 => try self.write("{{ [\"range\"] = {d}, shape = \"cube\" }}", .{number}),
            2 => try self.write("{{ shape = \"cube\" }}", .{}),
            3 => try self.write("{{ range = {d}, note = \"range\" }}", .{number}),
            4 => try self.write("{{}}", .{}),
            else => try self.write("{{ range = {d}, shape = \"ball\" }}", .{number}),
        }
    }

    /// Something that may be a component's table.
    fn table(self: *Maker) !void {
        switch (self.choose(11)) {
            0 => try self.write("{s}:get(\"Clasp\")", .{self.entity()}),
            1 => {
                try self.write("{s}:get(\"Clasp\") or ", .{self.entity()});
                try self.literal();
            },
            2 => try self.literal(),
            3 => try self.write("{s}", .{self.place()}),
            4 => try self.write("first({s}, {s}:get(\"Clasp\"))", .{ self.place(), self.entity() }),
            5 => {
                const which = self.entity();
                try self.write("{s}:has(\"Clasp\") and {s}:get(\"Clasp\") or {s}", .{ which, which, self.place() });
            },
            6 => {
                try self.write("{s} or ", .{self.place()});
                try self.literal();
            },
            7 => try self.write("nil", .{}),
            8 => try self.write("{s}", .{self.kind()}),
            9 => {
                try self.write("{s}:add(\"Clasp\", ", .{self.entity()});
                try self.literal();
                try self.write(")", .{});
            },
            else => try self.either(),
        }
    }

    fn either(self: *Maker) !void {
        try self.write("{s} and ", .{self.place()});
        try self.literal();
        try self.write(" or ", .{});
        try self.literal();
    }

    fn statement(self: *Maker) !void {
        switch (self.choose(if (self.reads_words) 28 else 24)) {
            0 => {
                try self.write("{s} = ", .{self.place()});
                try self.table();
            },
            1 => {
                const name = self.place();
                try self.write("if {s} then out({s}.range) end", .{ name, name });
            },
            2 => {
                const name = self.place();
                try self.write("if {s} then out({s}[\"range\"]) end", .{ name, name });
            },
            3 => {
                const name = self.place();
                try self.write("if {s} then {s}.range = {d} end", .{ name, name, self.choose(9) });
            },
            4 => {
                const which = self.entity();
                try self.write("if {s}:has(\"Clasp\") then {s}:set(\"Clasp\", ", .{ which, which });
                try self.literal();
                try self.write(") end", .{});
            },
            5 => {
                const name = self.place();
                // A component's own table holds its rows, which no script sets.
                try self.write("if {s} then pcall(hand.set, hand, \"Clasp\", {s}) end", .{ name, name });
            },
            6 => {
                const name = self.place();
                try self.write("if {s} then pcall(function() {s}:set(\"Clasp\", {s}) end) end", .{ name, self.entity(), name });
            },
            7 => {
                try self.write("out(({s}:get(\"Clasp\") or ", .{self.entity()});
                try self.literal();
                try self.write(").range)", .{});
            },
            8 => try self.write("show({s})", .{self.place()}),
            9 => {
                const name = self.place();
                try self.write("if {s} then {s}.shape = \"cube\" end", .{ name, name });
            },
            10 => {
                const name = self.place();
                const with = self.place();
                try self.write("{s}, {s} = {s}, {s}", .{ name, with, with, name });
            },
            11 => {
                const name = self.place();
                try self.write("if not {s} then {s} = ", .{ name, name });
                try self.literal();
                try self.write(" end", .{});
            },
            12 => {
                try self.write("local {s} = ", .{self.place()});
                try self.table();
            },
            13 => {
                const name = self.place();
                try self.write("if {s} then local names = {{}} for name in pairs({s}) do names[#names + 1] = name end table.sort(names) out(table.concat(names, \",\")) end", .{ name, name });
            },
            14 => try self.write("for _, digit in ipairs(({s}:get(\"Clasp\") or {{}}).digits or {{}}) do out(digit.width) end", .{self.entity()}),
            15 => try self.write("function hold(grip) {s} = grip end hold({s}:get(\"Clasp\"))", .{ self.place(), self.entity() }),
            16 => try self.block(),
            17 => {
                try self.write("{s}:add(\"Clasp\", ", .{self.entity()});
                try self.literal();
                try self.write(")", .{});
            },
            18 => try self.write("{s}:remove(\"Clasp\")", .{self.entity()}),
            19 => {
                try self.write("pcall(function() {s}:set(\"Clasp\", ", .{self.entity()});
                try self.either();
                try self.write(") end)", .{});
            },
            20 => {
                const name = self.place();
                try self.write("if {s} then pcall(function() {s}:set(\"Clasp\", {{ range = {s}.range }}) end) end", .{ name, self.entity(), name });
            },
            21 => try self.write("pcall(function() {s}:set(\"Clasp\", {s}) end)", .{ self.entity(), self.kind() }),
            22 => try self.write("out({s}.range)", .{self.kind()}),
            23 => {
                const name = self.place();
                try self.write("for _, name in ipairs({{ \"range\" }}) do if {s} then out({s}[name]) end end", .{ name, name });
            },
            24 => {
                self.compares = true;
                const name = self.place();
                try self.write("out({s} ~= nil and {s}.shape == \"cube\")", .{ name, name });
            },
            25 => {
                self.compares = true;
                try self.write("if (hand:get(\"Clasp\") or {{}}).shape ~= \"cube\" then out(\"other\") end", .{});
            },
            26 => {
                const name = self.place();
                try self.write("if {s} then out({s}.shape) end", .{ name, name });
            },
            else => {
                self.compares = true;
                try self.write("local function is_cube(grip) return grip ~= nil and grip.shape == \"cube\" end out(is_cube({s}))", .{self.place()});
            },
        }
        try self.write("\n", .{});
    }

    fn block(self: *Maker) error{OutOfMemory}!void {
        if (self.depth == 3) return self.write("out(\"deep\")", .{});
        self.depth += 1;
        defer self.depth -= 1;
        const name = self.place();
        switch (self.choose(4)) {
            0 => try self.write("do\n", .{}),
            1 => try self.write("for index = 1, 2 do\n", .{}),
            2 => try self.write("if {s} and ({s}.range or 0) > {d} then\n", .{ name, name, self.choose(9) }),
            else => try self.write("local function later(grip)\n", .{}),
        }
        const called = self.text.items.len;
        for (0..1 + self.choose(4)) |_| try self.statement();
        const is_function = std.mem.endsWith(u8, self.text.items[0..called], "later(grip)\n");
        try self.write("end", .{});
        if (is_function) try self.write(" later({s})", .{name});
    }
};
