//! Tests for script fields: finding the declaration in a file without running
//! it, the layout it produces, and what survives a hot reload.
const std = @import("std");
const script_fields = @import("script_fields.zig");
const test_support = @import("test_support.zig");
const core = @import("../core.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the declaration is found in the file, and comments and strings cannot end it" {
    const source =
        \\-- zigame.fields { decoy = 1 }
        \\local greeting = "zigame.fields { another = 2 }"
        \\zigame.fields {
        \\  speed = { 5, min = 0, max = 20, desc = "metres per second" },
        \\  label = "hi } there",   -- a brace inside a string
        \\}
        \\
        \\function on_update(self, dt) end
        \\
    ;
    const table = script_fields.findTable(source).?;
    try expect(std.mem.startsWith(u8, table, "{"));
    try expect(std.mem.endsWith(u8, table, "}"));
    try expect(std.mem.indexOf(u8, table, "speed") != null);
    try expect(std.mem.indexOf(u8, table, "decoy") == null);
    try expect(std.mem.indexOf(u8, table, "another") == null);
    // A file that declares nothing says so.
    try expect(script_fields.findTable("function on_update() end") == null);
}

test "a declaration becomes descriptors of the Script component" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua",
        \\zigame.fields {
        \\  speed = { 5, min = 0, max = 20, desc = "metres per second" },
        \\  colour = { { 1, 0, 0, 1 } },
        \\  chatty = true,
        \\  title = "hello",
        \\}
        \\
    );
    const declaration = harness.runtime.fields.get("scripts/tuned.lua").?;
    try expectEqualStrings("", declaration.problem);
    try expectEqual(@as(usize, 4), declaration.descriptors.len);

    // Alphabetical, because a Lua table has no order to read back.
    try expectEqualStrings("chatty", declaration.descriptors[0].name);
    try expectEqualStrings("colour", declaration.descriptors[1].name);
    try expectEqualStrings("speed", declaration.descriptors[2].name);
    try expectEqualStrings("title", declaration.descriptors[3].name);

    const speed = declaration.field("speed").?;
    try expectEqual(core.ecs.FieldType.float, speed.field_type);
    try expectEqual(@as(f64, 0), speed.min);
    try expectEqual(@as(f64, 20), speed.max);
    try expectEqualStrings("metres per second", speed.tooltip);
    try expectEqual(core.ecs.FieldType.color, declaration.field("colour").?.field_type);
    try expectEqual(core.ecs.FieldType.bool, declaration.field("chatty").?.field_type);
    try expectEqual(core.ecs.FieldType.string, declaration.field("title").?.field_type);

    // Every offset lands inside the component's values buffer.
    const size = @sizeOf(core.components.ScriptComponent);
    for (declaration.descriptors) |descriptor| {
        try expect(descriptor.offset >= script_fields.valuesOffset());
        try expect(descriptor.offset + descriptor.size <= size);
    }
}

test "the declared defaults are what a fresh component reads" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua",
        \\zigame.fields { speed = { 7.5, min = 0, max = 20 }, chatty = true, title = "hi" }
        \\
    );
    var script = core.components.ScriptComponent{};
    script.setPath("scripts/tuned.lua");
    harness.runtime.fields.applyDefaults("scripts/tuned.lua", &script.values);

    const declaration = harness.runtime.fields.get("scripts/tuned.lua").?;
    const bytes = std.mem.asBytes(&script);
    const access = core.ecs.field_access;
    try expectEqual(@as(f64, 7.5), access.readFloat(bytes.ptr, declaration.field("speed").?));
    try expect(access.readBool(bytes.ptr, declaration.field("chatty").?));
    try expectEqualStrings("hi", access.readString(bytes.ptr, declaration.field("title").?));
}

test "a declaration the engine cannot read is a problem, not a crash" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/broken.lua",
        \\zigame.fields { speed = function() end }
        \\
    );
    const declaration = harness.runtime.fields.get("scripts/broken.lua").?;
    try expect(declaration.problem.len > 0);
    try expectEqual(@as(usize, 0), declaration.descriptors.len);
}

test "an entity default too large for an id is read without a crash" {
    // Declarations are read on project open, by the inspector and by `check`,
    // without playing: `@intFromFloat` of 5e9 into a u32 aborted the editor
    // before anything ran.
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/huge.lua",
        \\zigame.fields {
        \\  target = { kind = "entity", default = 5e9 },
        \\  other = { kind = "entity", default = -3 },
        \\  nothing = { kind = "entity", default = 0 / 0 },
        \\}
        \\
    );
    const declaration = harness.runtime.fields.get("scripts/huge.lua").?;
    try expectEqual(@as(usize, 3), declaration.descriptors.len);
}

test "more fields than fit are dropped, and said so" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // Eight strings are 264 bytes; the buffer holds 256.
    try harness.write("scripts/many.lua",
        \\zigame.fields { a = "1", b = "2", c = "3", d = "4", e = "5", f = "6", g = "7", h = "8" }
        \\
    );
    const declaration = harness.runtime.fields.get("scripts/many.lua").?;
    try expect(declaration.descriptors.len < 8);
    try expect(std.mem.indexOf(u8, declaration.problem, "do not fit") != null);
}

test "a hot reload carries the values across a changed layout" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua",
        \\zigame.fields { speed = { 5, min = 0, max = 20 } }
        \\
    );
    const entity = try harness.world.createNamedEntity("Drifter");
    var script = core.components.ScriptComponent{};
    script.setPath("scripts/tuned.lua");
    harness.runtime.fields.applyDefaults("scripts/tuned.lua", &script.values);
    try harness.world.setComponent(entity, core.components.ScriptComponent, script);

    // A person drags the slider to 12.
    {
        const declaration = harness.runtime.fields.get("scripts/tuned.lua").?;
        const live = harness.world.getComponentMut(entity, core.components.ScriptComponent).?;
        core.ecs.field_access.writeFloat(std.mem.asBytes(live).ptr, declaration.field("speed").?, 12);
    }

    // The agent adds a field BEFORE it alphabetically, which moves `speed`.
    try harness.write("scripts/tuned.lua",
        \\zigame.fields { colour = { { 1, 0, 0, 1 } }, speed = { 5, min = 0, max = 20 } }
        \\
    );
    harness.runtime.fields.rebind(&harness.world, "scripts/tuned.lua");

    const declaration = harness.runtime.fields.get("scripts/tuned.lua").?;
    try expectEqual(@as(usize, 2), declaration.descriptors.len);
    const live = harness.world.getComponent(entity, core.components.ScriptComponent).?;
    // 12 followed the field to its new offset; the new field starts at its own
    // declared default.
    try expectEqual(@as(f64, 12), core.ecs.field_access.readFloat(std.mem.asBytes(live).ptr, declaration.field("speed").?));
    const lanes = core.ecs.field_access.readLanes(std.mem.asBytes(live).ptr, declaration.field("colour").?);
    try expectEqual(@as(f32, 1), lanes[0]);
    try expectEqual(@as(f32, 0), lanes[1]);
}

test "a controller's tunables are one script's fields: twenty numbers and four vectors" {
    // Run 6 (docs/GAME_QUALITY.md): a script exposed at most eight fields, so
    // the fox's controller kept the rest of its tunables as Lua constants that
    // no drawer could reach.
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var source: std.Io.Writer.Allocating = .init(allocator);
    defer source.deinit();
    try source.writer.writeAll("zigame.fields {\n");
    for (1..21) |index| try source.writer.print("  speed_{d:0>2} = {d},\n", .{ index, index });
    for (1..5) |index| try source.writer.print("  offset_{d} = {{ {{ 0, {d}, -6 }} }},\n", .{ index, index });
    try source.writer.writeAll("}\n");
    try harness.write("scripts/controller.lua", source.written());

    const declaration = harness.runtime.fields.get("scripts/controller.lua").?;
    try expectEqualStrings("", declaration.problem);
    try expectEqual(@as(usize, 24), declaration.descriptors.len);
    var script = core.components.ScriptComponent{};
    script.setPath("scripts/controller.lua");
    harness.runtime.fields.applyDefaults("scripts/controller.lua", &script.values);
    const bytes = std.mem.asBytes(&script);
    const access = core.ecs.field_access;
    try expectEqual(@as(f64, 20), access.readFloat(bytes.ptr, declaration.field("speed_20").?));
    try expectEqual(@as(f32, 4), access.readLanes(bytes.ptr, declaration.field("offset_4").?)[1]);
    for (declaration.descriptors) |descriptor| {
        try expect(descriptor.offset + descriptor.size <= @sizeOf(core.components.ScriptComponent));
    }
}

test "one field past the most a script declares is dropped, and said so" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var source: std.Io.Writer.Allocating = .init(allocator);
    defer source.deinit();
    try source.writer.writeAll("zigame.fields {\n");
    for (0..script_fields.max_fields + 1) |index| try source.writer.print("  n{d:0>3} = 1,\n", .{index});
    try source.writer.writeAll("}\n");
    try harness.write("scripts/crowded.lua", source.written());

    const declaration = harness.runtime.fields.get("scripts/crowded.lua").?;
    try expectEqual(script_fields.max_fields, declaration.descriptors.len);
    var expected: [64]u8 = undefined;
    try expect(std.mem.indexOf(u8, declaration.problem, try std.fmt.bufPrint(&expected, "at most {d} fields", .{script_fields.max_fields})) != null);
}

/// The number `entity`'s Script has for what its file declares as `name`.
fn declaredNumber(harness: *test_support.Harness, entity_name: []const u8, name: []const u8) !f64 {
    var entities = harness.world.entityIterator();
    const entity = while (entities.next()) |entity| {
        if (std.mem.eql(u8, harness.world.getName(entity) orelse "", entity_name)) break entity;
    } else return error.NoSuchEntity;
    const script = harness.world.getComponent(entity, core.components.ScriptComponent).?;
    const declaration = harness.runtime.fields.get(script.getPath()).?;
    return core.ecs.field_access.readFloat(std.mem.asBytes(script).ptr, declaration.field(name).?);
}

test "a script sets the fields another script's file declares, and only those" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua", "zigame.fields { speed = { 5, min = 0, max = 20 }, height = { 3 } }\n");
    try harness.write("scripts/other.lua", "zigame.fields { speed = { 2, min = 0, max = 50 }, height = { 7 } }\n");
    try harness.write("scripts/driver.lua",
        \\function on_start(self)
        \\  local one = zigame.world.spawn("One")
        \\  one:add("Script", { path = "scripts/tuned.lua" })
        \\  one:set("Script", { speed = 9 })
        \\  local function refused(wrong, ...)
        \\    local done, why = pcall(one.set, one, "Script", wrong)
        \\    assert(not done, "it was taken")
        \\    for _, word in ipairs({ ... }) do assert(why:find(word, 1, true), why) end
        \\  end
        \\  refused({ speed = 21 }, "speed", "20")
        \\  refused({ speed = "fast" }, "speed")
        \\  refused({ sped = 9 }, "sped", "scripts/tuned.lua")
        \\  -- Another file, and a value for it: the rest is what that file says.
        \\  local two = zigame.world.spawn("Two")
        \\  two:add("Script", { path = "scripts/tuned.lua", height = 4 })
        \\  two:set("Script", { speed = 40, path = "scripts/other.lua" })
        \\  zigame.world.spawn("Three"):add("Script", { path = "scripts/tuned.lua", speed = 1 })
        \\end
        \\
    );
    _ = try harness.spawnScript("Driver", "scripts/driver.lua");
    harness.runtime.update(0);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 9), try declaredNumber(&harness, "One", "speed"));
    try expectEqual(@as(f64, 3), try declaredNumber(&harness, "One", "height"));
    try expectEqual(@as(f64, 40), try declaredNumber(&harness, "Two", "speed"));
    try expectEqual(@as(f64, 7), try declaredNumber(&harness, "Two", "height"));
    try expectEqual(@as(f64, 1), try declaredNumber(&harness, "Three", "speed"));
    try expectEqual(@as(f64, 3), try declaredNumber(&harness, "Three", "height"));
}
