//! The Lua half of project tools: what a tools file registers, what its top
//! level may not touch, a handler's answer and its error in words, and a
//! reload only when a file changed.
const std = @import("std");
const project_tools = @import("project_tools.zig");
const test_support = @import("test_support.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const waves =
    \\-- tools/waves.lua
    \\local spawned = 0
    \\register_tool {
    \\  name = "spawn_wave",
    \\  description = "Spawn a wave of enemies.",
    \\  schema = { properties = { count = { type = "integer", minimum = 1 } }, required = { "count" } },
    \\  handler = function(args)
    \\    for index = 1, args.count do
    \\      zigame.world.spawn("Enemy" .. index)
    \\    end
    \\    spawned = spawned + args.count
    \\    return { spawned = spawned, first = zigame.world.find("Enemy1") }
    \\  end,
    \\}
    \\register_tool {
    \\  name = "boom",
    \\  description = "Fails on purpose.",
    \\  handler = function(args) error("no arena in this scene") end,
    \\}
;

fn findNamed(harness: *test_support.Harness, name: []const u8) ?test_support.Entity {
    var entities = harness.world.entityIterator();
    while (entities.next()) |entity| {
        const found = harness.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

fn start(harness: *test_support.Harness) !void {
    try harness.start(.{});
    try harness.tmp.dir.createDirPath(std.testing.io, "tools");
}

test "a tools file registers its tools; a handler reaches the world and answers JSON" {
    var harness: test_support.Harness = undefined;
    try start(&harness);
    defer harness.deinit();
    var tools: project_tools.ProjectTools = .{};
    defer tools.deinit(harness.runtime);
    try harness.write("tools/waves.lua", waves);
    tools.refresh(harness.runtime);
    try expectEqual(@as(usize, 0), tools.problems.items.len);
    try expectEqual(@as(usize, 2), tools.registrations.items.len);
    const wave = tools.find("spawn_wave").?;
    try expectEqualStrings("Spawn a wave of enemies.", wave.description);
    try expectEqualStrings("tools/waves.lua", wave.file);
    try expect(std.mem.indexOf(u8, wave.schema_json, "\"minimum\":1") != null);
    try expectEqualStrings("", tools.find("boom").?.schema_json);

    // Listing ran the file's top level; it touched nothing.
    try expectEqual(@as(usize, 0), harness.world.entityCount());

    var arguments = try std.json.parseFromSlice(std.json.Value, allocator, "{\"count\":2}", .{});
    defer arguments.deinit();
    const outcome = try tools.call(harness.runtime, wave, &arguments.value, allocator);
    switch (outcome) {
        .ok => |text| {
            defer allocator.free(text);
            const first = findNamed(&harness, "Enemy1").?;
            var expected: [64]u8 = undefined;
            try expectEqualStrings(try std.fmt.bufPrint(&expected, "{{\"first\":{d},\"spawned\":2}}", .{first}), text);
        },
        .failed => |text| {
            defer allocator.free(text);
            std.debug.print("{s}\n", .{text});
            return error.HandlerFailed;
        },
    }
    try expectEqual(@as(usize, 2), harness.world.entityCount());

    const boom = try tools.call(harness.runtime, tools.find("boom").?, &arguments.value, allocator);
    switch (boom) {
        .failed => |text| {
            defer allocator.free(text);
            try expectEqualStrings("tools/waves.lua:18: no arena in this scene", text);
        },
        .ok => |text| {
            allocator.free(text);
            return error.ExpectedFailure;
        },
    }
}

test "a tools file's top level cannot touch the world, and a bad registration is named" {
    var harness: test_support.Harness = undefined;
    try start(&harness);
    defer harness.deinit();
    var tools: project_tools.ProjectTools = .{};
    defer tools.deinit(harness.runtime);
    try harness.write("tools/a_bad.lua", "zigame.world.spawn('Sneaky')\n");
    try harness.write("tools/b_names.lua",
        \\register_tool { name = "Bad Name", description = "x", handler = function() end }
    );
    try harness.write("tools/c_syntax.lua", "register_tool {\n");
    try harness.write("tools/d_handler.lua",
        \\register_tool { name = "ok_one", description = "Fine.", handler = function() return "done" end }
        \\register_tool { name = "no_handler", description = "Missing.", handler = 3 }
    );
    tools.refresh(harness.runtime);
    try expectEqual(@as(usize, 0), harness.world.entityCount());
    try expectEqual(@as(usize, 4), tools.problems.items.len);
    try expectEqualStrings("tools/a_bad.lua", tools.problems.items[0].file);
    try expect(std.mem.indexOf(u8, tools.problems.items[0].message, "zigame is not available while a tools file loads") != null);
    try expect(std.mem.indexOf(u8, tools.problems.items[1].message, "name must be") != null);
    try expectEqualStrings("tools/c_syntax.lua", tools.problems.items[2].file);
    try expect(std.mem.indexOf(u8, tools.problems.items[3].message, "handler must be a function") != null);
    // A file that failed part-way registered nothing, even what came first.
    try expectEqual(@as(usize, 0), tools.registrations.items.len);
}

test "the files are re-read only when one changed, and a handler cannot keep a timer" {
    var harness: test_support.Harness = undefined;
    try start(&harness);
    defer harness.deinit();
    var tools: project_tools.ProjectTools = .{};
    defer tools.deinit(harness.runtime);
    try harness.write("tools/t.lua",
        \\register_tool { name = "later", description = "Tries a timer.", handler = function() zigame.after(1, function() end) end }
    );
    tools.refresh(harness.runtime);
    tools.refresh(harness.runtime);
    try expectEqual(@as(u32, 1), tools.loads);
    const digest = tools.find("later").?.digest;
    try harness.write("tools/t.lua",
        \\register_tool { name = "later", description = "Tries a timer, edited.", handler = function() zigame.after(1, function() end) end }
    );
    tools.refresh(harness.runtime);
    try expectEqual(@as(u32, 2), tools.loads);
    try expect(tools.find("later").?.digest != digest);

    var arguments = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    defer arguments.deinit();
    const outcome = try tools.call(harness.runtime, tools.find("later").?, &arguments.value, allocator);
    switch (outcome) {
        .failed => |text| allocator.free(text),
        .ok => |text| {
            allocator.free(text);
            return error.TimerAllowed;
        },
    }
}

test "a tools file's digest is the first 64 bits of its SHA-256, and one byte changes it" {
    // The digest an "Always allow" is kept for across sessions: not a
    // hash an agent rewriting the file could steer back to the approved one.
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(waves, &hash, .{});
    try expectEqual(std.mem.readInt(u64, hash[0..8], .big), project_tools.fileDigest(waves));
    try expect(project_tools.fileDigest(waves) != project_tools.fileDigest(waves ++ " "));
}
