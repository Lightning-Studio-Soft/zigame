//! Rows from Lua (`row_tables.zig`, docs/SCRIPTING.md → "Rows"): the scene
//! file's shape written with `entity:set` and `:add`, read back from the World;
//! what the file refuses refused in the file's words; and a refused list
//! leaving every row as it was.
const std = @import("std");
const support = @import("test_support.zig");
const core = @import("../core.zig");
const run_lua = @import("run_lua.zig");
const steady_memory = @import("../util/steady_memory.zig");

const components = support.components;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const Fixture = struct {
    harness: support.Harness = undefined,
    door: support.Entity = 0,

    fn start(self: *Fixture) !void {
        self.* = .{};
        try self.harness.start(.{});
        self.door = try self.harness.world.createNamedEntity("Door");
    }

    fn deinit(self: *Fixture) void {
        self.harness.deinit();
    }

    /// Run `source`: "" when it finished, else its error. Caller frees.
    fn run(self: *Fixture, source: []const u8) ![]u8 {
        switch (try run_lua.run(self.harness.runtime, source, allocator)) {
            .ok => |json| {
                allocator.free(json);
                return allocator.dupe(u8, "");
            },
            .failed => |text| return text,
        }
    }

    fn expectRuns(self: *Fixture, source: []const u8) !void {
        const text = try self.run(source);
        defer allocator.free(text);
        try expectEqualStrings("", text);
    }

    fn expectRefused(self: *Fixture, source: []const u8, words: []const u8) !void {
        const text = try self.run(source);
        defer allocator.free(text);
        try expectEqualStrings(words, text);
    }

    fn get(self: *Fixture, comptime T: type) *const T {
        return self.harness.world.getComponent(self.door, T).?;
    }
};

fn lanes(vector: [4]f32) [3]f32 {
    return vector[0..3].*;
}

test "a script writes a row table in the scene file's shape: strings, numbers, enums, the rows it leaves out at their defaults" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectRuns(
        \\local door = zigame.world.find("Door")
        \\door:add("Screens", { pause_screen = "pause", screens = {
        \\  { name = "title", show_on_start = true },
        \\  { name = "pause", path = "ui/stop.json" },
        \\} })
        \\door:add("Trigger", { size = { 2, 3, 4 }, reactions = {
        \\  { on = "enter", ["do"] = "add_to_variable", target = "coins", value = "1" },
        \\} })
        \\door:add("Variables", { vars = { { name = "coins", number = 3 }, { name = "key", kind = "flag", flag = true } } })
    );
    const screens = fixture.get(components.Screens);
    try expectEqualStrings("pause", screens.getPauseScreen());
    try expectEqual(@as(usize, 2), screens.rows().len);
    try expectEqualStrings("title", screens.rows()[0].getName());
    try expect(screens.rows()[0].show_on_start);
    try expectEqualStrings("ui/stop.json", screens.rows()[1].getPath());
    try expect(!screens.rows()[1].show_on_start);
    const trigger = fixture.get(components.Trigger);
    try expectEqual(@as(f32, 4), trigger.size[2]);
    try expectEqual(@as(u8, 1), trigger.reaction_count);
    const reaction = &trigger.reactions[0];
    try expectEqual(components.reactions.Action.add_to_variable, reaction.do);
    try expectEqualStrings("coins", reaction.getTarget());
    const variables = fixture.get(components.Variables);
    try expectEqual(@as(f64, 3), variables.get("coins").?.number);
    try expectEqual(@as(usize, 2), variables.all().len);
}

test "the list replaces every row, an empty one clears them, and what get answers can be changed and written back" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectRuns(
        \\local door = zigame.world.find("Door")
        \\door:add("Vehicle", { wheels = {
        \\  { position = { x = 1, z = 3 }, entity = door },
        \\  { position = { 4, 5, 6 }, radius = 0.25 },
        \\} })
        \\local cart = door:get("Vehicle")
        \\cart.wheels[1].position.y = 9
        \\cart.wheels[2].radius = 0.5
        \\door:set("Vehicle", cart)
    );
    const cart = fixture.get(components.Vehicle);
    try expectEqual(@as(u8, 2), cart.wheel_count);
    try expectEqual([3]f32{ 1, 9, 3 }, lanes(cart.wheels[0].position));
    try expectEqual(fixture.door, cart.wheels[0].entity);
    try expectEqual([3]f32{ 4, 5, 6 }, lanes(cart.wheels[1].position));
    try expectEqual(@as(f32, 0.5), cart.wheels[1].radius);
    try expect(cart.wheels[1].entity != fixture.door);
    try fixture.expectRuns("zigame.world.find(\"Door\"):set(\"Vehicle\", { wheels = {} })");
    try expectEqual(@as(u8, 0), fixture.get(components.Vehicle).wheel_count);
}

test "rows a scene file refuses are refused in its words, counted from 1, and every row stays as it was" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.expectRuns("zigame.world.find(\"Door\"):add(\"Variables\", { vars = { { name = \"coins\", number = 3 } } })");
    const set = "local door = zigame.world.find('Door')\ndoor:set(\"Variables\", { vars = ";
    try fixture.expectRefused(set ++ "{ { name = 'a' }, { name = 'b', number = 'two' } } })", "run_lua:2: Variables.vars[2].number must be a number");
    try fixture.expectRefused(set ++ "{ { name = 'a', count = 1 } } })", "run_lua:2: Variables.vars[1] has no field \"count\"");
    try fixture.expectRefused(set ++ "{ { name = 'a', kind = 'colour' } } })", "run_lua:2: Variables.vars[1].kind: unknown variant \"colour\" (expected one of: number, text, flag)");
    try fixture.expectRefused(set ++ "{ name = 'a', number = 1 } })", "run_lua:2: Variables.vars must be a list of rows with no gaps and no other keys: { { … }, { … } }");
    try fixture.expectRefused(set ++ "{ { name = 'a' }, 'b' } })", "run_lua:2: Variables.vars[2] must be a table of that row's fields");
    try fixture.expectRefused(set ++ "'coins' })", "run_lua:2: Variables.vars must be a list of rows: { { … }, { … } }");
    try fixture.expectRefused(set ++ "{ { 'coins', 3 } } })", "run_lua:2: Variables.vars[1]: a row's keys are its field names");
    try fixture.expectRefused(
        "local rows = {}\nfor index = 1, 200 do rows[index] = { name = 'v' .. index } end\nzigame.world.find('Door'):set('Variables', { vars = rows })",
        std.fmt.comptimePrint("run_lua:3: Variables.vars holds at most {d} rows (got 200)", .{components.variables_mod.capacity}),
    );
    const variables = fixture.get(components.Variables);
    try expectEqual(@as(usize, 1), variables.all().len);
    try expectEqual(@as(f64, 3), variables.get("coins").?.number);
}

test "a row is refused at the first name it does not have, however many more there are" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const runtime = fixture.harness.runtime;
    var counted = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
    const real = runtime.allocator;
    runtime.allocator = counted.allocator();
    defer runtime.allocator = real;
    const text = try fixture.run("local row = { name = 'a' }\nfor i = 1, 20000 do row['k' .. i] = i end\nzigame.world.find('Door'):add('Variables', { vars = { row } })");
    defer allocator.free(text);
    try expect(std.mem.startsWith(u8, text, "run_lua:3: Variables.vars[1] has no field \"k"));
    // A list of all these names is more than a megabyte, and no limit on
    // instructions counts the time it takes.
    try expect(counted.allocated_bytes < 16 * 1024);
}

test "every component with rows takes back what get answers of it, byte for byte" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const world = &fixture.harness.world;
    var tables: usize = 0;
    for (&components.builtin_metas) |*meta| {
        for (meta.rows) |*table| {
            errdefer std.debug.print("of {s}.{s}\n", .{ meta.name, table.name });
            const add = try std.fmt.allocPrint(allocator, "zigame.world.find('Door'):add('{s}', {{ {s} = {{ {s} }} }})", .{
                meta.name, table.name, if (table.numbers) "1.5, 2" else if (table.capacity > 1) "{}, {}" else "{}",
            });
            defer allocator.free(add);
            try fixture.expectRuns(add);
            const before = try allocator.dupe(u8, world.getComponentByMeta(fixture.door, meta).?[0..meta.size]);
            defer allocator.free(before);
            try expectEqual(@min(2, table.capacity), core.ecs.field_access.rowCount(before.ptr, table));
            const back = try std.fmt.allocPrint(allocator, "local door = zigame.world.find('Door')\ndoor:set('{s}', door:get('{s}'))", .{ meta.name, meta.name });
            defer allocator.free(back);
            try fixture.expectRuns(back);
            try std.testing.expectEqualSlices(u8, before, world.getComponentByMeta(fixture.door, meta).?[0..meta.size]);
            world.removeComponentByMeta(fixture.door, meta);
            tables += 1;
        }
    }
    try expect(tables >= 34);
}

test "a game's own script writes rows too" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.harness.write("scripts/rows.lua",
        \\function on_start(self)
        \\  self:add("Variables", { vars = { { name = "lives", number = 3 } } })
        \\end
    );
    try fixture.harness.attach(fixture.door, "scripts/rows.lua");
    fixture.harness.runtime.update(1.0 / 60.0);
    try expectEqual(@as(f64, 3), fixture.get(components.Variables).get("lives").?.number);
}

test "screen shader values are sixteen numbers a script can change every frame" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    try fixture.harness.world.setComponent(fixture.door, components.PostProcess, .{});
    try fixture.harness.write("scripts/look.lua",
        \\function on_update(self, dt)
        \\  local values = self:get("PostProcess").shader_values
        \\  local next = (values[1] or 0) + 0.25
        \\  for i = 1,16 do values[i] = next * i end
        \\  self:set("PostProcess", {shader_values = values})
        \\end
    );
    try fixture.harness.attach(fixture.door, "scripts/look.lua");
    for (1..4) |frame| {
        fixture.harness.runtime.update(1.0 / 60.0);
        const look = fixture.get(components.PostProcess);
        try expectEqual(16, look.shader_value_count);
        try expectEqual(@as(f32, @floatFromInt(frame * 4)), look.shader_values[15].value);
    }
    try fixture.expectRuns("zigame.world.find('Door'):set('PostProcess', { shader_values = { 0.1 } })");
    try expectEqual(1, fixture.get(components.PostProcess).shader_value_count);
    try expectEqual(0, fixture.get(components.PostProcess).shader_values[15].value);
}
