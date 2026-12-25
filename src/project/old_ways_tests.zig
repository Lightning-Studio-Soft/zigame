//! What is written the old way in a project, found by `check` and rewritten by
//! the upgrade: with changes and renames made up here, for nothing real is
//! renamed and no format has changed.
const std = @import("std");
const formats = @import("formats.zig");
const old_keys = @import("old_keys.zig");
const old_ways = @import("old_ways.zig");
const old_calls = @import("old_calls.zig");
const old_calls_tests = @import("old_calls_tests.zig");
const lua_old_names = @import("../scripting/lua_old_names.zig");
const tool_table = @import("../ops/api/tool_table.zig");
const args = @import("../cli/args.zig");
const manifest = @import("manifest.zig");
const migrate = @import("upgrade_migrate.zig");
const upgrade = @import("upgrade.zig");
const validate = @import("validate.zig");
const project_mod = @import("project.zig");
const components = @import("../components/mod.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Sandbox = @import("../package/update_engine_testing.zig").Sandbox;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// 1.2.0 calls a prompts file's `ideas` `prompts`.
fn promptsRenamed(arena: Allocator, file: *Value) error{OutOfMemory}!void {
    const kept = file.object.fetchOrderedRemove("ideas") orelse return;
    try file.object.put(arena, "prompts", kept.value);
}

/// 1.3.0 drops the prompts that say nothing.
fn promptsNotBlank(_: Allocator, file: *Value) error{OutOfMemory}!void {
    const list = file.object.getPtr("prompts") orelse return;
    if (list.* != .array) return;
    var index: usize = 0;
    while (index < list.array.items.len) {
        if (list.array.items[index] == .string and list.array.items[index].string.len == 0) _ = list.array.orderedRemove(index) else index += 1;
    }
}

/// 1.2.0 writes a scene's Camera `fov` in degrees, where it was a share of a turn.
fn cameraInDegrees(_: Allocator, file: *Value) error{OutOfMemory}!void {
    const entities = file.object.getPtr("entities") orelse return;
    if (entities.* != .array) return;
    for (entities.array.items) |*entity| {
        if (entity.* != .object) continue;
        const parts = entity.object.getPtr("components") orelse continue;
        if (parts.* != .object) continue;
        const camera = parts.object.getPtr("Camera") orelse continue;
        if (camera.* != .object) continue;
        const fov = camera.object.getPtr("fov") orelse continue;
        const turns = formats.asNumber(fov.*) orelse continue;
        if (turns <= 1) fov.* = .{ .integer = @intFromFloat(turns * 360) };
    }
}

const made_up = [_]formats.Step{
    .{ .which = .prompts, .since = "1.2.0", .what = "a prompts file's \"ideas\" is \"prompts\"", .run = promptsRenamed },
    .{ .which = .scene, .since = "1.2.0", .what = "a camera's fov is in degrees", .run = cameraInDegrees },
    .{ .which = .prompts, .since = "1.3.0", .what = "a prompt that says nothing is gone", .run = promptsNotBlank },
};

const keys = [_]old_keys.OldKey{.{ .path = "title", .now = "name", .since = "1.3.0" }};

/// A registry whose `Grip` was called `Clasp`.
fn renamedRegistry() !ComponentRegistry {
    var registry = ComponentRegistry.init(allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    try registry.register(renamed_fixture.grip);
    return registry;
}

fn write(root: []const u8, path: []const u8, text: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ root, path });
    defer allocator.free(full);
    if (std.fs.path.dirname(full)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = text });
}

fn expectFile(root: []const u8, path: []const u8, text: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ root, path });
    defer allocator.free(full);
    const bytes = try Dir.cwd().readFileAlloc(io, full, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    errdefer std.debug.print("in {s}\n", .{path});
    try expectEqualStrings(text, bytes);
}

/// What an entity is asked for is known here…
const old_script =
    \\-- Clasp
    \\function on_start(self)
    \\  self:get("Clasp").range = 3
    \\end
    \\
;
/// …and not here, where a script has a `get` of its own.
const old_bag =
    \\local Bag = {}
    \\function Bag:get(name) return self[name] end
    \\function hold(thing) return thing:get("Clasp") end
    \\
;

const old_scene =
    \\{
    \\  "zigame_scene": 1,
    \\  "entities": [
    \\    { "id": 0, "name": "Eye", "components": { "Camera": { "fov": 0.25 } } },
    \\
    \\    { "id": 1, "name": "Hand", "components": { "Clasp": { "range": 3 } } },
    \\    { "id": 2, "name": "Claw", "components": { "Clasp": { "range": 4 } } }
    \\  ]
    \\}
    \\
;

fn oldProject(root: []const u8) !void {
    try write(root, "project.json", "{\n  \"title\": \"Old\",\n  \"engine\": \"1.0.0\"\n}\n");
    try write(root, "prompts.json", "{ \"ideas\": [\"Jump\", \"\"] }\n");
    try write(root, "scenes/main.json", old_scene);
    try write(root, "scenes/empty.json", "{ \"zigame_scene\": 1, \"entities\": [] }\n");
    try write(root, "saves/slot.json", "{ \"zigame_save\": 1, \"entities\": [{ \"id\": 1, \"components\": { \"Clasp\": { \"range\": 3 } } }] }\n");
    try write(root, "packages/claws/prefabs/claw.json", old_scene);
    try write(root, "assets/levels.json", "{ \"range\": 3 }\n");
    try write(root, "scripts/hand.lua", old_script);
    try write(root, "scripts/bag.lua", old_bag);
    try write(root, "packages/claws/scripts/claw.lua", old_script);
}

test "old_ways: the upgrade takes each file through every version's step, then writes the new names" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    try oldProject(root);
    var registry = try renamedRegistry();
    defer registry.deinit();
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    manifest.pretend_renamed = &keys;
    defer manifest.pretend_renamed = &.{};

    const steps = try migrate.bringForward(arena, io, root, "1.0.0", &.{ "1.1.0", "1.2.0", "1.3.0-rc.1" }, .{ .registry = &registry });
    try expectEqual(@as(usize, 3), steps.len);
    // Nothing came with 1.1.0.
    try expectEqual(@as(usize, 0), steps[0].did.len + steps[0].changed.len);
    const told = [_][]const []const u8{
        &.{ "a prompts file's \"ideas\" is \"prompts\": 1 file", "a camera's fov is in degrees: 1 file" },
        // The candidate has what its release will.
        &.{
            "a prompt that says nothing is gone: 1 file",
            "project.json's \"title\" is called \"name\" since zigame 1.3.0: 1 place in 1 file",
            "the component Clasp is called Grip since zigame 1.2.0: 3 places in 2 files",
            "Grip.range is called Grip.reach since zigame 1.2.0: 3 places in 2 files",
            "scripts/bag.lua:3: the component Clasp is called Grip since zigame 1.2.0. " ++ lua_old_names.left.own,
            "the project still behaves as on zigame 1.0.0: strict_save_keys, keep_new_variables, online_menus, host_runs_every_scene, clients_act_at_once, hear_script_variables, slow_motion_in_window, day_events, scenes_follow_origin, saves_follow_origin, even_mouse_look, sky_follows_origin, spin_follows_origin, ground_made_anew, screens_draw_as_written, speak_translations, screens_leave_matches_alone, plant_every_leg, overlaps_find_all, animations_play_effects",
        },
    };
    for (told, steps[1..]) |lines, step| {
        try expectEqual(lines.len, step.did.len);
        for (lines, step.did) |line, did| try expectEqualStrings(line, did);
    }
    try expectEqual(@as(usize, 2), steps[1].changed.len);
    try expectEqual(@as(usize, 4), steps[2].changed.len);

    try expectFile(root, "project.json", "{\n  \"name\": \"Old\",\n  \"engine\": \"1.3.0-rc.1\",\n  \"behaviour\": {\n    \"as\": \"1.0.0\"\n  }\n}\n");
    try expectFile(root, "prompts.json", "{ \"zigame_prompts\": 3, \"prompts\": [\"Jump\"] }\n");
    // Every other byte is as it was.
    try expectFile(root, "scenes/main.json",
        \\{
        \\  "zigame_scene": 2,
        \\  "entities": [
        \\    { "id": 0, "name": "Eye", "components": { "Camera": { "fov": 90 } } },
        \\
        \\    { "id": 1, "name": "Hand", "components": { "Grip": { "reach": 3 } } },
        \\    { "id": 2, "name": "Claw", "components": { "Grip": { "reach": 4 } } }
        \\  ]
        \\}
        \\
    );
    // What no step changes, a player's save, a package and a game's own JSON stay.
    try expectFile(root, "scenes/empty.json", "{ \"zigame_scene\": 1, \"entities\": [] }\n");
    try expectFile(root, "saves/slot.json", "{ \"zigame_save\": 1, \"entities\": [{ \"id\": 1, \"components\": { \"Clasp\": { \"range\": 3 } } }] }\n");
    try expectFile(root, "packages/claws/prefabs/claw.json", old_scene);
    try expectFile(root, "assets/levels.json", "{ \"range\": 3 }\n");
    try expectFile(root, "scripts/hand.lua", "-- Clasp\nfunction on_start(self)\n  self:get(\"Grip\").reach = 3\nend\n");
    try expectFile(root, "scripts/bag.lua", old_bag);
    try expectFile(root, "packages/claws/scripts/claw.lua", old_script);

    // A second time there is nothing left to do but what is somebody's to look at.
    const again = try migrate.bringForward(arena, io, root, "1.3.0-rc.1", &.{"1.3.0"}, .{ .registry = &registry });
    try expectEqual(@as(usize, 2), again[0].did.len);
    for (told[1][4..], again[0].did) |line, did| try expectEqualStrings(line, did);
    try expectEqual(@as(usize, 1), again[0].changed.len);
}

/// The warnings `check` gives of what is written the old way.
fn oldWarnings(arena: Allocator, root: []const u8, registry: *const ComponentRegistry) ![]const []const u8 {
    var project = try project_mod.Project.openWith(allocator, root, .{ .side_files = false });
    defer project.deinit();
    const found = try validate.validateProject(allocator, &project, registry);
    defer validate.freeDiagnostics(allocator, found);
    var out: std.ArrayList([]const u8) = .empty;
    for (found) |one| {
        if (std.mem.indexOf(u8, one.message, "zigame upgrade") == null) continue;
        try expectEqual(validate.Severity.warn, one.severity);
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}: {s}", .{ one.path.?, one.line orelse 0, one.message }));
    }
    return out.items;
}

test "old_ways: check names each file in an older format and each old name, with its line" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    try oldProject(root);
    var registry = try renamedRegistry();
    defer registry.deinit();
    {
        // Nothing is renamed and no format changed: nothing is said, or looked for.
        var today = ComponentRegistry.init(allocator);
        defer today.deinit();
        try components.registerBuiltins(&today);
        try expect(!old_ways.any(&today));
    }
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    manifest.pretend_renamed = &keys;
    defer manifest.pretend_renamed = &.{};

    const said = try oldWarnings(arena, root, &registry);
    const wanted = [_][]const u8{
        "project.json:2: project.json's \"title\" is called \"name\" since zigame 1.3.0. The old name still works, and `zigame upgrade` writes the new one",
        "prompts.json:0: written before zigame 1.2.0: a prompts file's \"ideas\" is \"prompts\". It is read as it is, and `zigame upgrade` writes it anew",
        "prompts.json:0: written before zigame 1.3.0: a prompt that says nothing is gone. It is read as it is, and `zigame upgrade` writes it anew",
        "scenes/main.json:0: written before zigame 1.2.0: a camera's fov is in degrees. It is read as it is, and `zigame upgrade` writes it anew",
        "scenes/main.json:6: the component Clasp is called Grip since zigame 1.2.0 (here and 1 more time). The old name still works, and `zigame upgrade` writes the new one",
        "scenes/main.json:6: Grip.range is called Grip.reach since zigame 1.2.0 (here and 1 more time). The old name still works, and `zigame upgrade` writes the new one",
        "scripts/bag.lua:3: the component Clasp is called Grip since zigame 1.2.0. " ++ lua_old_names.left.own,
        "scripts/hand.lua:3: the component Clasp is called Grip since zigame 1.2.0. The old name still works, and `zigame upgrade` writes the new one",
        "scripts/hand.lua:3: Grip.range is called Grip.reach since zigame 1.2.0. The old name still works, and `zigame upgrade` writes the new one",
    };
    for (wanted, 0..) |line, index| try expectEqualStrings(line, if (index < said.len) said[index] else "(nothing)");
    try expectEqual(wanted.len, said.len);

    // An upgrade leaves it the one that is somebody's to look at.
    _ = try migrate.bringForward(arena, io, root, "1.0.0", &.{"1.3.0"}, .{ .registry = &registry });
    const after = try oldWarnings(arena, root, &registry);
    try expectEqual(@as(usize, 1), after.len);
    try expectEqualStrings(wanted[6], after[0]);
}

test "old_ways: a script that can't be read and a file too large are said, and stop nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    try oldProject(root);
    try write(root, "scripts/broken.lua", "function on_start(self\n");
    // A game may keep what it likes under `assets/`. Only its length is written.
    {
        const huge = try Dir.cwd().createFile(io, try std.fs.path.join(arena, &.{ root, "assets/huge.json" }), .{});
        defer huge.close(io);
        try huge.setLength(io, old_ways.max_bytes + 1);
    }
    var registry = try renamedRegistry();
    defer registry.deinit();
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    manifest.pretend_renamed = &keys;
    defer manifest.pretend_renamed = &.{};
    const unread = [_][]const u8{
        "assets/huge.json: " ++ old_ways.unread.too_large,
        "scripts/broken.lua: " ++ old_ways.unread.not_lua,
    };

    var said: usize = 0;
    for (try oldWarnings(arena, root, &registry)) |line| {
        if (std.mem.indexOf(u8, line, "not looked at") == null) continue;
        const at = std.mem.indexOf(u8, line, ":0: ").?;
        try expectEqualStrings(unread[said], try std.mem.concat(arena, u8, &.{ line[0..at], line[at + ":0".len ..] }));
        said += 1;
    }
    try expectEqual(unread.len, said);

    // The upgrade writes the rest anew, and its report says the same two.
    try expect(try old_ways.anyToWrite(allocator, root, &registry));
    const steps = try migrate.bringForward(arena, io, root, "1.0.0", &.{"1.3.0"}, .{ .registry = &registry });
    for (unread) |line| {
        for (steps[0].did) |did| {
            if (std.mem.eql(u8, line, did)) break;
        } else {
            std.debug.print("{s} is not in the report\n", .{line});
            return error.NotSaid;
        }
    }
    try expectFile(root, "scripts/broken.lua", "function on_start(self\n");
    try expect(!try old_ways.anyToWrite(allocator, root, &registry));
}

test "old_ways: the project's own calls are looked through, and its rules written anew" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    try write(root, "project.json", "{ \"name\": \"Old\", \"engine\": \"1.0.0\" }\n");
    try write(root, ".github/workflows/ci.yml", "jobs:\n  - run: zigame picture .\n");
    try write(root, ".claude/settings.json", "{ \"permissions\": { \"deny\": [\"mcp__zigame__advance_frames\"] } }\n");
    const codex = "[mcp_servers.zigame]\ndisabled_tools = [\"advance_frames\"]\n";
    try write(root, ".codex/config.toml", codex);
    try write(root, ".codex/hooks/play.sh", "zigame picture .\n");
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const commands = args.old_commands.pretend(&old_calls_tests.commands);
    defer _ = args.old_commands.pretend(commands);
    const tools = tool_table.pretend(&old_calls_tests.tools);
    defer _ = tool_table.pretend(tools);

    const said = try oldWarnings(arena, root, &registry);
    try expectEqual(@as(usize, 4), said.len);
    try expectEqualStrings(".claude/settings.json:1: the tool advance_frames is called advance_ticks since zigame 1.2.0. A rule under the old name does nothing, and `zigame upgrade` writes the new one", said[0]);
    try expectEqualStrings(".codex/config.toml:2: the tool advance_frames is called advance_ticks since zigame 1.2.0. " ++ old_calls.left_others_rule, said[1]);
    try expectEqualStrings(".codex/hooks/play.sh:1: `zigame picture` is `zigame screenshot` since zigame 1.2.0. " ++ old_calls.left_command, said[2]);
    try expectEqualStrings(".github/workflows/ci.yml:2: `zigame picture` is `zigame screenshot` since zigame 1.2.0. " ++ old_calls.left_command, said[3]);

    const steps = try migrate.bringForward(arena, io, root, "1.0.0", &.{"1.3.0"}, .{ .registry = &registry });
    // The rule, the three lines that stay, and whose behaviour the project has.
    try expectEqual(@as(usize, 5), steps[0].did.len);
    try expectFile(root, ".codex/config.toml", codex);
    try expectFile(root, ".claude/settings.json", "{ \"permissions\": { \"deny\": [\"mcp__zigame__advance_ticks\"] } }\n");
    try expectFile(root, ".github/workflows/ci.yml", "jobs:\n  - run: zigame picture .\n");
}

test "old_ways: the number of a project's own file stays in it when a setting is written" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    try write(root, "project.json", "{\n  \"called\": \"Old\",\n  \"engine\": \"1.0.0\"\n}\n");
    const step = [_]formats.Step{.{ .which = .project, .since = "1.2.0", .what = "a project's \"called\" is \"name\"", .run = struct {
        fn run(inner: Allocator, file: *Value) error{OutOfMemory}!void {
            const kept = file.object.fetchOrderedRemove("called") orelse return;
            try file.object.put(inner, "name", kept.value);
        }
    }.run }};
    const before = formats.pretend(&step);
    defer _ = formats.pretend(before);
    var project = try project_mod.Project.openWith(allocator, root, .{ .side_files = true });
    defer project.deinit();
    try expectEqualStrings("Old", project.manifest().name);
    // Opening it changed nothing on disk; writing a setting writes today's file.
    try expectFile(root, "project.json", "{\n  \"called\": \"Old\",\n  \"engine\": \"1.0.0\"\n}\n");
    try project.setManifestKey(allocator, "window", "{\"width\":800}");
    const path = try std.fs.path.join(arena, &.{ root, "project.json" });
    const now = try std.json.parseFromSliceLeaky(Value, arena, try Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)), .{});
    try expectEqual(@as(i64, 2), now.object.get("zigame_project").?.integer);
    try expectEqualStrings("Old", now.object.get("name").?.string);
    try expect(!now.object.contains("called"));
}
