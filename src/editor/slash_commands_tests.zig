//! The `/` command table and its argument parsing, without a window.
//!
//! The first group is the guard the brief asks for: **every `api.tools` row
//! (and every person-only op) has a `/` door or a reasoned exclusion**, so a
//! tool added to the contract without one fails here by name.
const std = @import("std");
const api = @import("../ops/api.zig");
const slash = @import("slash_commands.zig");
const mentions = @import("mentions.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn hasRow(tool: []const u8) bool {
    for (slash.commands) |command| {
        if (std.mem.eql(u8, command.tool, tool)) return true;
    }
    return false;
}

fn builtinDoor(tool: []const u8) ?[]const u8 {
    for (slash.builtin_doors) |door| {
        if (std.mem.eql(u8, door.tool, tool)) return door.command;
    }
    return null;
}

fn isExcluded(tool: []const u8) bool {
    for (slash.excluded) |entry| {
        if (std.mem.eql(u8, entry.tool, tool)) return true;
    }
    return false;
}

fn isBuiltin(name: []const u8) bool {
    for (mentions.commands) |command| {
        if (std.mem.eql(u8, command.name, name)) return true;
    }
    return false;
}

test "every api.tools row has a / command, a built-in door, or a reasoned exclusion" {
    var missing: usize = 0;
    for (api.tools) |tool| {
        if (hasRow(tool.name) or builtinDoor(tool.name) != null or isExcluded(tool.name)) continue;
        std.debug.print("api.tools \"{s}\" has no / command: add a row to slash_commands.commands, or say why not in slash_commands.excluded\n", .{tool.name});
        missing += 1;
    }
    try expectEqual(@as(usize, 0), missing);
}

test "every person-only op has a / command or a built-in door, and is never behind the MCP handler" {
    var missing: usize = 0;
    for (api.forbidden_tool_names) |name| {
        var found = builtinDoor(name) != null or isExcluded(name);
        for (slash.commands) |command| {
            const person = command.person orelse continue;
            if (std.mem.eql(u8, @tagName(person), name)) {
                found = true;
                // A person-only op runs its own flow, never `mcp/tools.call`.
                try expectEqualStrings("", command.tool);
            }
        }
        if (!found) {
            std.debug.print("person-only op \"{s}\" has no / command\n", .{name});
            missing += 1;
        }
    }
    try expectEqual(@as(usize, 0), missing);
    // …and every `Person` tag IS a forbidden name, spelled the same.
    for (std.enums.values(slash.Person)) |person| {
        var forbidden = false;
        for (api.forbidden_tool_names) |name| {
            if (std.mem.eql(u8, name, @tagName(person))) forbidden = true;
        }
        try expect(forbidden);
    }
}

test "the exclusions and built-in doors name real tools and say why" {
    for (slash.excluded) |entry| {
        try expect(entry.reason.len > 20);
        try expect(!hasRow(entry.tool));
        var real = false;
        for (api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, entry.tool)) real = true;
        }
        try expect(real);
    }
    for (slash.builtin_doors) |door| {
        if (!isBuiltin(door.command)) {
            std.debug.print("builtin door /{s} for {s} is not a built-in command\n", .{ door.command, door.tool });
            return error.MissingBuiltin;
        }
    }
}

test "/set_rendering_settings names every part it can set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const command = for (&slash.commands) |*command| {
        if (std.mem.eql(u8, command.name, "set_rendering_settings")) break command;
    } else return error.NoCommand;
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), slash.toolOf(command).?.input_schema, .{});
    const settings = schema.object.get("properties").?.object.get("settings").?;
    for (settings.object.get("properties").?.object.keys()) |part| {
        errdefer std.debug.print("{s} does not name {s}\n", .{ command.usage, part });
        try expect(std.mem.indexOf(u8, command.usage, part) != null);
    }
}

test "every row runs a real tool, and every positional and flag is one of its arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (&slash.commands) |*command| {
        try expect(command.usage.len > 1 and command.usage[0] == '/');
        try expect(std.mem.startsWith(u8, command.usage[1..], command.name));
        try expect(command.required <= command.positionals.len);
        try expect(slash.oneLine(command).len > 0);
        if (command.person != null) continue;
        const tool = slash.toolOf(command) orelse {
            std.debug.print("/{s} names \"{s}\", which is not in api.tools\n", .{ command.name, command.tool });
            return error.UnknownTool;
        };
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool.input_schema, .{});
        const properties = root.object.get("properties").?.object;
        // A builder of its own reads its words its own way (`/vars set x 1`).
        if (command.builder != .generic) continue;
        for (command.positionals) |name| {
            if (properties.get(name) == null) {
                std.debug.print("/{s}: positional <{s}> is not an argument of {s}\n", .{ command.name, name, tool.name });
                return error.UnknownArgument;
            }
        }
        for (command.options) |mapped| {
            // `--size` writes width and height; `--bump` writes bump or version.
            if (mapped.option == .size) {
                try expect(properties.get("width") != null and properties.get("height") != null);
                continue;
            }
            if (properties.get(mapped.property) == null) {
                std.debug.print("/{s}: {s} maps to <{s}>, which is not an argument of {s}\n", .{ command.name, mapped.option.flag(), mapped.property, tool.name });
                return error.UnknownArgument;
            }
        }
    }
}

test "no two / commands share a name, and only /theme and /style share one with a built-in" {
    for (slash.commands, 0..) |command, index| {
        for (slash.commands[index + 1 ..]) |other| {
            try expect(!std.mem.eql(u8, command.name, other.name));
        }
        // `/theme` alone is the built-in sheet; `/theme pixel` is set_theme.
        // `/style` the same: the swatch sheet, or set_art_style with a name.
        if (isBuiltin(command.name)) try expect(std.mem.eql(u8, command.name, "theme") or std.mem.eql(u8, command.name, "style"));
    }
}

test "the destructive ones ask first: the table's requires_user_interaction plus the person's deletes" {
    try expect(slash.needsConfirmation(slash.find("destroy").?));
    try expect(slash.needsConfirmation(slash.find("delete_camera_bookmark").?));
    try expect(slash.needsConfirmation(slash.find("remove_package").?));
    try expect(slash.needsConfirmation(slash.find("remove_file").?));
    try expect(slash.needsConfirmation(slash.find("fetch_asset").?));
    // A project edit the person types runs at once, as the agent's does.
    try expect(!slash.needsConfirmation(slash.find("save_scene").?));
    try expect(!slash.needsConfirmation(slash.find("apply_prefab").?));
    try expect(slash.needsConfirmation(slash.find("delete_scene").?));
    try expect(slash.needsConfirmation(slash.find("delete_version").?));
    try expect(!slash.needsConfirmation(slash.find("spawn").?));
    try expect(!slash.needsConfirmation(slash.find("set").?));
}

test "a - may stand for a _ in a typed name" {
    try expectEqualStrings("set_component", slash.find("set-component").?.name);
    try expect(slash.find("no_such_command") == null);
}

// ─── Words ─────────────────────────────────────────────────────────────────

test "a line splits into words the way a shell would, with JSON kept whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const words = try slash.splitWords(arena, "12 Transform {\"position\": [0, 2, 0]}  \"Big Cube\" 'a b' --at 1,0,2");
    try expectEqual(@as(usize, 7), words.len);
    try expectEqualStrings("12", words[0]);
    try expectEqualStrings("Transform", words[1]);
    try expectEqualStrings("{\"position\": [0, 2, 0]}", words[2]);
    try expectEqualStrings("Big Cube", words[3]);
    try expectEqualStrings("a b", words[4]);
    try expectEqualStrings("--at", words[5]);
    try expectEqualStrings("1,0,2", words[6]);

    // A brace inside a JSON string does not end the value.
    const braces = try slash.splitWords(arena, "{\"text\":\"}{\"} next");
    try expectEqual(@as(usize, 2), braces.len);
    try expectEqualStrings("{\"text\":\"}{\"}", braces[0]);
    // An escaped quote stays in a double-quoted word.
    const quoted = try slash.splitWords(arena, "\"say \\\"hi\\\"\"");
    try expectEqualStrings("say \"hi\"", quoted[0]);

    try std.testing.expectError(error.UnclosedQuote, slash.splitWords(arena, "\"open"));
    try std.testing.expectError(error.UnclosedBracket, slash.splitWords(arena, "{\"a\":1"));
    try expectEqual(@as(usize, 0), (try slash.splitWords(arena, "   ")).len);
}

test "a composer line splits into its name and the rest" {
    const line = slash.splitLine("  /spawn   Big Cube  ").?;
    try expectEqualStrings("spawn", line.name);
    try expectEqualStrings("Big Cube", line.tail);
    try expectEqualStrings("", slash.splitLine("/list_entities").?.tail);
    try expect(slash.splitLine("spawn Cube") == null);
    try expect(slash.splitLine("/") == null);
}

// ─── Arguments ─────────────────────────────────────────────────────────────

const scene = [_]api.EntitySummary{
    .{ .id = 3, .name = "Cube", .components = &.{} },
    .{ .id = 7, .name = "Enemy", .components = &.{} },
    .{ .id = 8, .name = "Enemy", .components = &.{} },
    .{ .id = 12, .name = "Big Cube", .components = &.{} },
};

/// `/<line>` built against the fixed scene: `tool {json}`, `problem: …` or
/// `help`, allocated in `arena`.
fn built(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    const parts = slash.splitLine(line).?;
    const command = slash.find(parts.name).?;
    var entities: slash.Entities = .{ .list = &scene };
    return switch (try slash.build(arena, command, parts.tail, &entities)) {
        .call => |call| blk: {
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.print("{s} ", .{call.tool});
            try std.json.Stringify.value(std.json.Value{ .object = call.arguments }, .{}, &out.writer);
            break :blk out.written();
        },
        .problem => |problem| try std.fmt.allocPrint(arena, "problem: {s}", .{problem}),
        .help => "help",
        .words => |words| blk: {
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll("words");
            for (words.positionals) |word| try out.writer.print(" [{s}]", .{word});
            break :blk out.written();
        },
    };
}

test "the brief's five examples become the tool arguments the agent would send" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings("spawn {\"name\":\"Cube\"}", try built(arena, "/spawn Cube"));
    try expectEqualStrings(
        "set_component {\"entity\":12,\"component\":\"Transform\",\"fields\":{\"position\":[0,2,0]}}",
        try built(arena, "/set 12 Transform {\"position\":[0,2,0]}"),
    );
    try expectEqualStrings("select {\"filter\":\"@enemy\"}", try built(arena, "/select @enemy"));
    try expectEqualStrings("set_theme {\"preset\":\"pixel\"}", try built(arena, "/theme pixel"));
    try expectEqualStrings("set_variable {\"name\":\"score\",\"number\":0}", try built(arena, "/vars set score 0"));
}

test "entities are named by id, #id, @Name, Name#id or an unambiguous name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings("destroy {\"entity\":3}", try built(arena, "/destroy 3"));
    try expectEqualStrings("destroy {\"entity\":3}", try built(arena, "/destroy #3"));
    try expectEqualStrings("destroy {\"entity\":3}", try built(arena, "/destroy @Cube"));
    try expectEqualStrings("destroy {\"entity\":8}", try built(arena, "/destroy Enemy#8"));
    try expectEqualStrings("destroy {\"entity\":12}", try built(arena, "/destroy \"Big Cube\""));
    try expectEqualStrings("destroy {\"entity\":3}", try built(arena, "/destroy cube"));
    try expectEqualStrings(
        "problem: 2 entities are called \"Enemy\" (#7, #8): name one by its id, e.g. #7",
        try built(arena, "/destroy Enemy"),
    );
    try expectEqualStrings("problem: no entity is called \"Ghost\"", try built(arena, "/destroy Ghost"));
    // A list names several, and a parent of "none" is the top of the tree.
    try expectEqualStrings("duplicate {\"entities\":[3,12]}", try built(arena, "/duplicate Cube,12"));
    try expectEqualStrings("duplicate {\"entities\":[3,7,12]}", try built(arena, "/duplicate 3 7 #12"));
    try expectEqualStrings("reparent {\"entity\":3,\"parent\":null}", try built(arena, "/reparent Cube none"));
}

test "flags are the command line's own, checked the same way" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings(
        "instantiate {\"path\":\"prefabs/crate.json\",\"position\":[1,0,2],\"standing\":true,\"parent\":3}",
        try built(arena, "/instantiate prefabs/crate.json --at 1,0,2 --standing --parent 3"),
    );
    try expectEqualStrings(
        "transform {\"entities\":[3,7],\"position\":[0,1,0],\"mode\":\"absolute\",\"space\":\"local\"}",
        try built(arena, "/move 3,7 0 1 0 --absolute --space local"),
    );
    try expectEqualStrings(
        "reparent {\"entity\":3,\"parent\":12,\"index\":0,\"keep_world\":false}",
        try built(arena, "/reparent 3 12 --index 0 --local"),
    );
    try expectEqualStrings(
        "set_input_map {\"action\":\"jump\",\"keys\":[\"Space\",\"W\"],\"buttons\":[\"south\"]}",
        try built(arena, "/set_input_map jump --keys Space,W --buttons south"),
    );
    try expectEqualStrings("screen_layout {\"screen\":\"title\",\"width\":800,\"height\":600}", try built(arena, "/screen_layout title --size 800x600"));
    try expectEqualStrings("plan_publish {\"version\":\"1.2.0\"}", try built(arena, "/plan_publish --bump 1.2.0"));
    try expectEqualStrings("plan_publish {\"bump\":\"minor\"}", try built(arena, "/plan_publish --bump minor"));
    // The perf baseline's flags (docs/TESTING.md).
    try expectEqualStrings(
        "bench {\"runs\":3,\"compare\":true,\"baseline\":\"bench/laptop.json\"}",
        try built(arena, "/bench --compare --baseline bench/laptop.json --runs 3"),
    );
    try expect(std.mem.startsWith(u8, try built(arena, "/bench --runs 0"), "problem: invalid option value"));
    // The CLI refuses the same bad values, in the same words.
    try expectEqualStrings("problem: option needs a value", try built(arena, "/instantiate prefabs/crate.json --parent"));
    try expect(std.mem.startsWith(u8, try built(arena, "/instantiate prefabs/crate.json --at 1,0"), "problem: invalid option value"));
    // A flag the command does not take is refused by name, not ignored.
    try expectEqualStrings("problem: --standing does nothing for /spawn", try built(arena, "/spawn Cube --standing"));
    try expectEqualStrings("problem: unknown option", try built(arena, "/spawn Cube --bogus 1"));
    try expectEqualStrings("help", try built(arena, "/spawn --help"));
}

test "words take the types the tool's schema gives them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings("set_bus_volume {\"bus\":\"music\",\"volume\":0.5}", try built(arena, "/set_bus_volume music 0.5"));
    try expectEqualStrings("problem: <volume> wants a number, not \"loud\"", try built(arena, "/set_bus_volume music loud"));
    try expectEqualStrings("show_screen {\"name\":\"pause\",\"toggle\":true}", try built(arena, "/show_screen pause true"));
    try expectEqualStrings("problem: <toggle> wants true or false, not \"maybe\"", try built(arena, "/show_screen pause maybe"));
    try expectEqualStrings("load_scene {\"path\":\"scenes/l2.json\",\"mode\":\"additive\"}", try built(arena, "/load_scene scenes/l2.json additive"));
    // A string's last word takes the rest of the line.
    try expectEqualStrings("rename {\"entity\":3,\"name\":\"Big Red Cube\"}", try built(arena, "/rename 3 Big Red Cube"));
    try expectEqualStrings("fork {\"name\":\"Boss fight\",\"from\":\"abc123\"}", try built(arena, "/fork Boss fight --from abc123"));
    // A `{…}` fills the next object slot, even past a string one…
    try expectEqualStrings("set_environment {\"environment\":{\"fog\":\"linear\"}}", try built(arena, "/set_environment {\"fog\":\"linear\"}"));
    try expectEqualStrings("set_environment {\"preset\":\"sunset\"}", try built(arena, "/set_environment sunset"));
    try expectEqualStrings("set_environment {\"weather\":{\"kind\":\"rain\"}}", try built(arena, "/weather rain"));
    try expectEqualStrings("set_environment {\"weather\":{\"wind\":9,\"blend_seconds\":2.5}}", try built(arena, "/weather {\"wind\":9} --in 2.5"));
    try expectEqualStrings("get_environment {}", try built(arena, "/weather"));
    try expectEqualStrings("get_environment {}", try built(arena, "/weather ls"));
    try expectEqualStrings("problem: too many words", try built(arena, "/weather rain soon"));
    try expectEqualStrings("set_window_settings {\"window\":{\"title\":\"My game\"}}", try built(arena, "/set_window_settings {\"title\":\"My game\"}"));
    // …and with no object slot left it IS the arguments: every property of
    // every tool, spelled as the agent's schema spells it.
    try expectEqualStrings(
        "set_camera_bookmark {\"slot\":3,\"name\":\"Boss\",\"position\":[0,5,10]}",
        try built(arena, "/set_camera_bookmark 3 {\"name\":\"Boss\",\"position\":[0,5,10]}"),
    );
    // A Lua expression keeps its quotes and spaces.
    try expectEqualStrings("eval {\"expression\":\"\\\"a\\\" .. 'b'\"}", try built(arena, "/eval \"a\" .. 'b'"));
    try expectEqualStrings("set_debug_draw {\"only\":[\"colliders\",\"triggers\"]}", try built(arena, "/set_debug_draw only colliders,triggers"));
    try expectEqualStrings("set_debug_draw {\"view\":\"overdraw\"}", try built(arena, "/set_debug_draw view overdraw"));
    try expectEqualStrings("set_variable {\"name\":\"alive\",\"flag\":true}", try built(arena, "/set_variable alive true"));
    try expectEqualStrings("set_variable {\"name\":\"hero\",\"text\":\"Ada\"}", try built(arena, "/vars set hero Ada"));
    try expectEqualStrings("set_variable {\"name\":\"coins\",\"number\":5,\"add\":true}", try built(arena, "/vars add coins 5"));
    try expectEqualStrings("get_variables {}", try built(arena, "/vars"));
}

test "the package and project-tool rows become the arguments the agent's tools take" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("add_package {\"url\":\"zigame:coins\"}", try built(arena, "/add_package zigame:coins"));
    try expectEqualStrings("add_package {\"url\":\"https://example.com/kit.git\",\"rev\":\"v2\"}", try built(arena, "/add_package https://example.com/kit.git v2"));
    try expectEqualStrings("remove_package {\"name\":\"kit\",\"force\":true}", try built(arena, "/remove_package kit --force"));
    try expectEqualStrings("list_packages {}", try built(arena, "/packages"));
    try expectEqualStrings("call_project_tool {\"name\":\"spawn_wave\",\"arguments\":{\"count\":2}}", try built(arena, "/tool spawn_wave {\"count\":2}"));
    try expectEqualStrings("list_project_tools {}", try built(arena, "/tools"));
    // Fetching someone's code, and running the project's own code, ask first.
    try expect(slash.needsConfirmation(slash.find("add_package").?));
    try expect(slash.needsConfirmation(slash.find("tool").?));
}

test "the physics kit's rows become break_now and ragdoll_pose arguments, --limp and --recover one switch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("break_now {\"entity\":12}", try built(arena, "/break_now \"Big Cube\""));
    try expectEqualStrings(
        "ragdoll_pose {\"entity\":3,\"pose\":{\"ForearmLeft\":90},\"strength\":0.5,\"limp\":true}",
        try built(arena, "/ragdoll_pose Cube {\"ForearmLeft\":90} --strength 0.5 --limp"),
    );
    try expectEqualStrings("ragdoll_pose {\"entity\":3,\"balance\":2,\"limp\":false}", try built(arena, "/ragdoll_pose 3 --balance 2 --recover"));
    try expect(std.mem.startsWith(u8, try built(arena, "/ragdoll_pose 3 --strength 5"), "problem: invalid option value"));
}

test "/pose_bones takes an entity, a JSON word of bones, and its switches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("pose_bones {\"entity\":3,\"bones\":{\"Head\":[0,20,0]},\"ease\":0.5}", try built(arena, "/pose_bones Cube {\"Head\":[0,20,0]} --ease 0.5"));
    try expectEqualStrings(
        "pose_bones {\"entity\":3,\"release_all\":true,\"limb\":\"LeftHand\",\"to\":\"ik\",\"save_as\":\"Look left\",\"detail\":true}",
        try built(arena, "/pose_bones 3 --release --limb LeftHand --to ik --save-as \"Look left\" --detail"),
    );
}

test "/blend_shapes takes an entity, a JSON word of shapes, and its switches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("blend_shapes {\"entity\":3}", try built(arena, "/blend_shapes 3"));
    try expectEqualStrings(
        "blend_shapes {\"entity\":3,\"shapes\":{\"Smile\":0.5,\"Blink\":null},\"only\":true,\"replace\":false,\"filter\":\"brow\",\"detail\":true}",
        try built(arena, "/blend_shapes Cube {\"Smile\":0.5,\"Blink\":null} --only --instead off --filter brow --detail"),
    );
}

test "/render_asset takes the clip it is to play by its name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try expectEqualStrings(
        "render_asset {\"file\":\"assets/a.glb\",\"clip\":\"Get up back\",\"turntable_frames\":12,\"body\":true}",
        try built(arena_state.allocator(), "/render_asset assets/a.glb --clip \"Get up back\" --frames 12 --body"),
    );
}

test "/borrow_clips takes two models, a JSON word of clips, and its corrections" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("borrow_clips {\"model\":\"assets/a.glb\"}", try built(arena, "/borrow_clips assets/a.glb"));
    try expectEqualStrings(
        "borrow_clips {\"model\":\"assets/a.glb\",\"from\":\"assets/b.glb\",\"clips\":{\"Walk\":\"walk_forward\"},\"bones\":{\"Tail1\":\"\"},\"turns\":{\"Arm\":[0,0,6]},\"stride\":0.5,\"feet\":true,\"hands\":false,\"detail\":true}",
        try built(arena, "/borrow_clips assets/a.glb assets/b.glb {\"Walk\":\"walk_forward\"} --bones {\"Tail1\":\"\"} --turns {\"Arm\":[0,0,6]} --stride 0.5 --feet on --hands off --detail"),
    );
    try expectEqualStrings("borrow_clips {\"model\":\"assets/a.glb\",\"from\":\"assets/b.glb\",\"remove\":true}", try built(arena, "/borrow_clips assets/a.glb assets/b.glb --remove"));
}

test "/aim takes a point and /look_at an entity by name, --flat one switch; /place a JSON table; /make_texture a shape, a size and a JSON word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("aim {\"entity\":3,\"at\":[0,1.5,-4]}", try built(arena, "/aim Cube 0 1.5 -4"));
    try expectEqualStrings("aim {\"entity\":12,\"target\":3,\"flat\":true}", try built(arena, "/look_at \"Big Cube\" Cube --flat"));
    try expectEqualStrings(
        "place {\"entities\":[{\"name\":\"Title\",\"components\":{\"Screen\":{}}}],\"scene\":\"ui/title.json\",\"clear\":true}",
        try built(arena, "/place [{\"name\":\"Title\",\"components\":{\"Screen\":{}}}] --scene ui/title.json --clear"),
    );
    try expectEqualStrings("place {\"entities\":[{\"position\":[1,0,2]}],\"group\":\"Coin\"}", try built(arena, "/place [{\"position\":[1,0,2]}] --group Coin"));
    try expectEqualStrings(
        "make_texture {\"shape\":\"star\",\"size\":32,\"color\":[1,0.8,0.2],\"points\":5,\"path\":\"assets/fx/spark.png\"}",
        try built(arena, "/make_texture star 32 {\"color\":[1,0.8,0.2],\"points\":5} --out assets/fx/spark.png"),
    );
    try expectEqualStrings("make_texture {\"shape\":\"dot\"}", try built(arena, "/make_texture dot"));
}

test "/set_timeline takes shots in words, quoted as in a shell, or a JSON word of edits; /timeline_strip its seconds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("get_timeline {}", try built(arena, "/get_timeline"));
    try expectEqualStrings("get_timeline {\"name\":\"intro\",\"at\":2.5}", try built(arena, "/get_timeline intro {\"at\":2.5}"));
    try expectEqualStrings(
        "set_timeline {\"name\":\"intro\",\"shots\":\"wide on the gate, 4 s; back to the player\"}",
        try built(arena, "/set_timeline intro wide on the gate, 4 s; back to the player"),
    );
    try expectEqualStrings(
        "set_timeline {\"name\":\"intro\",\"shots\":\"close on the guard: \\\"Halt!\\\"\"}",
        try built(arena, "/set_timeline intro 'close on the guard: \"Halt!\"'"),
    );
    try expectEqualStrings(
        "set_timeline {\"name\":\"intro\",\"edits\":[{\"path\":\"keys[3].at\",\"value\":2}]}",
        try built(arena, "/set_timeline intro {\"edits\":[{\"path\":\"keys[3].at\",\"value\":2}]}"),
    );
    try expectEqualStrings("timeline_strip {\"name\":\"intro\",\"at\":[0.5,2],\"out\":\"out/strip.png\"}", try built(arena, "/timeline_strip intro 0.5 2 --out out/strip.png"));
    try expectEqualStrings("play_timeline {\"name\":\"intro\",\"action\":\"seek\",\"at\":3}", try built(arena, "/play_timeline intro seek 3"));
}

test "/tool runs a project tool as the person: no approval, and the row's own checkpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var project = try @import("../ops/ops.zig").Project.createWithOptions(std.testing.allocator, path[0..length], "empty", "Slash", .{ .git = false });
    project.deinit();
    const Session = @import("../ops/ops.zig").Session;
    const session = try Session.open(std.testing.allocator, std.testing.io, path[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.project.writeFile("tools/waves.lua", @import("../ops/project_tool_ops_tests.zig").waves_tool);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Unconfirmed, it asks (the table's rule for a requires_user_interaction tool).
    const asked = try slash.run(arena, session, "/tool spawn_wave {\"count\":2}", .{});
    try expect(asked == .confirm);
    const outcome = try slash.run(arena, session, "/tool spawn_wave {\"count\":2}", .{ .confirmed = true });
    try expect(outcome == .done);
    try expect(!outcome.done.failed);
    try expect(std.mem.indexOf(u8, outcome.done.text, "\"spawned\":2") != null);
    try expect(session.findEntityByName("slime_2") != null);
    // Arguments that do not fit are the usage line, not a run.
    const bad = try slash.run(arena, session, "/tool spawn_wave {\"count\":0}", .{ .confirmed = true });
    try expect(bad.done.failed);
    try expect(std.mem.indexOf(u8, bad.done.text, "must be at least 1") != null);
}

test "/lua runs a chunk as the person, and stopped, the row's edit: checkpoint names the chunk" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The chunk is one word, quotes and all, like /eval's expression.
    try expectEqualStrings("run_lua {\"code\":\"zigame.world.spawn(\\\"Coin\\\")\"}", try built(arena, "/lua zigame.world.spawn(\"Coin\")"));
    try expectEqualStrings("problem: missing <code>", try built(arena, "/lua"));
    // It changes the game, but typed by the person it needs no card.
    try expect(!slash.needsConfirmation(slash.find("lua").?));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var project = try @import("../ops/ops.zig").Project.createWithOptions(std.testing.allocator, path[0..length], "empty", "Slash", .{ .git = true });
    project.deinit();
    const Session = @import("../ops/ops.zig").Session;
    const session = try Session.open(std.testing.allocator, std.testing.io, path[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();

    const outcome = try slash.run(arena, session, "/lua local coin = zigame.world.spawn(\"Coin\") coin:add(\"Transform\", {}) return coin", .{});
    try expect(outcome == .done);
    try expect(!outcome.done.failed);
    try expect(std.mem.indexOf(u8, outcome.done.text, "\"spawned\":true") != null);
    try expect(session.findEntityByName("Coin") != null);
    const checkpoint = outcome.done.checkpoint orelse return error.NoCheckpoint;
    try expect(checkpoint.files_changed > 0);
    const git_process = @import("../util/git_process.zig");
    const result = try git_process.run(std.testing.allocator, std.testing.io, path[0..length], &.{ "git", "log", "-1", "--format=%s%n%b" });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try expect(std.mem.startsWith(u8, result.stdout, "edit: /lua local coin = zigame.world.spawn(\"Coin\")"));
    try expect(std.mem.indexOf(u8, result.stdout, "\nrun_lua: local coin = zigame.world.spawn(\"Coin\") coin:add(") != null);
    try expect(std.mem.indexOf(u8, result.stdout, " (1 change)") != null);
}

test "/remove_file asks first, takes a path with spaces, and makes one edit: checkpoint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("remove_file {\"path\":\"assets/old fox.png\"}", try built(arena, "/remove_file assets/old fox.png"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    const Session = @import("../ops/ops.zig").Session;
    var project = try @import("../ops/ops.zig").Project.createWithOptions(std.testing.allocator, path[0..length], "empty", "Slash", .{ .git = true });
    defer project.deinit();
    if (!project.exists(".git/refs/heads")) return error.SkipZigTest;
    try project.writeFile("assets/old fox.png", "png");
    const session = try Session.open(std.testing.allocator, std.testing.io, path[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();
    const made = try session.ops().checkpoint(arena, .{ .summary = "drew a fox" });
    try expect(made.commit.len > 0);

    try expect((try slash.run(arena, session, "/remove_file assets/old fox.png", .{})) == .confirm);
    try expect(session.project.exists("assets/old fox.png"));
    const outcome = try slash.run(arena, session, "/remove_file assets/old fox.png", .{ .confirmed = true });
    try expect(outcome == .done and !outcome.done.failed);
    try expectEqual(@as(u32, 1), (outcome.done.checkpoint orelse return error.NoCheckpoint).files_changed);
    try expect(!session.project.exists("assets/old fox.png"));
    _ = try session.undoLastCheckpoint(arena);
    try expect(session.project.exists("assets/old fox.png"));
}

test "/delete_aside asks first and deletes the one set, and /redo says what stands in its way" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    const Session = @import("../ops/ops.zig").Session;
    var project = try @import("../ops/ops.zig").Project.createWithOptions(std.testing.allocator, path[0..length], "empty", "Slash", .{ .git = true });
    defer project.deinit();
    if (!project.exists(".git/refs/heads")) return error.SkipZigTest;
    const session = try Session.open(std.testing.allocator, std.testing.io, path[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();
    try project.writeFile("plan.txt", "a plan\n");
    _ = try session.ops().checkpoint(arena, .{ .summary = "a plan" });
    const back = try session.ops().rollback(arena, .{ .id = "HEAD~1", .choices = .{ .deleted = .keep_aside } });
    const line = try std.fmt.allocPrint(arena, "/delete_aside {s}", .{back.aside orelse return error.NothingKept});

    try expect((try slash.run(arena, session, line, .{})) == .confirm);
    try expectEqual(@as(usize, 1), (try session.ops().listAside(arena)).items.len);
    const outcome = try slash.run(arena, session, line, .{ .confirmed = true });
    try expect(outcome == .done and !outcome.done.failed);
    try expect(std.mem.indexOf(u8, outcome.done.text, "Deleted 1 file, 7 B, that was kept aside as ") != null);
    try expect(outcome.done.checkpoint == null);
    try expectEqual(@as(usize, 0), (try session.ops().listAside(arena)).items.len);
    const again = try slash.run(arena, session, line, .{ .confirmed = true });
    try expect(again == .done and again.done.failed);

    _ = try session.ops().returnToLatest(arena, .{});
    try project.writeFile("list.txt", "a list\n");
    _ = try session.ops().checkpoint(arena, .{ .summary = "a list" });
    _ = try session.undoLastCheckpoint(arena);
    try project.writeFile("list.txt", "a new one\n");
    const stopped = try slash.run(arena, session, "/redo", .{});
    try expect(stopped == .done and stopped.done.failed);
    try expectEqualStrings("/redo → a new file of yours is where one comes back (the log names it): move it away, then redo again", stopped.done.text);
}

test "a command that is missing a word says which, and too many words is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings("problem: missing <name>", try built(arena, "/spawn"));
    try expectEqualStrings("problem: missing <fields>", try built(arena, "/set 3 Transform"));
    try expect(std.mem.startsWith(u8, try built(arena, "/get_entity 3 4"), "problem: too many words"));
    try expectEqualStrings("problem: missing <expression>", try built(arena, "/eval"));
    // A person-only op hands its words to its own flow.
    try expectEqualStrings("words [abc123]", try built(arena, "/rollback abc123"));
    try expectEqualStrings("problem: missing <id>", try built(arena, "/rollback"));
}

test "a result row is what was typed and the answer, JSON lists one item a line, capped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings("/spawn Cube → {\"entity\":12,\"name\":\"Cube\"}", try slash.row(arena, "/spawn Cube", "{\"entity\": 12, \"name\": \"Cube\"}"));
    try expectEqualStrings("/list_saves → (none)", try slash.row(arena, "/list_saves", "[]"));
    try expectEqualStrings("/list_scenes →\n{\"a\":1}\n{\"b\":2}", try slash.row(arena, "/list_scenes", "[{\"a\":1},{\"b\":2}]"));
    try expectEqualStrings("/rename 3 X → Entity 3 renamed to \"X\".", try slash.row(arena, "/rename 3 X", "Entity 3 renamed to \"X\"."));

    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.writeByte('[');
    for (0..20) |index| try many.writer.print("{s}{d}", .{ if (index == 0) "" else ",", index });
    try many.writer.writeByte(']');
    const capped = try slash.row(arena, "/x", many.written());
    try expect(std.mem.endsWith(u8, capped, "\n11\n… 8 more lines"));
}

test "a report is shown in its own two sentences, and no other answer is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings(
        "/get_perf →\nToo slow: a frame takes 20 ms.\nNext: Do less in scripts/slow.lua every frame.",
        try slash.row(arena, "/get_perf", "{\"why\":\"Too slow: a frame takes 20 ms.\",\"next\":\"Do less in scripts/slow.lua every frame.\",\"frame_ms\":20.0,\"findings\":[]}"),
    );
    try expectEqualStrings(
        "/get_perf →\nFast enough: a frame takes 2 ms.\nNothing has to be done.",
        try slash.row(arena, "/get_perf", "{\"why\":\"Fast enough: a frame takes 2 ms.\",\"next\":\"Nothing has to be done.\"}"),
    );
    // Half of it is no report.
    try expectEqualStrings("/x → {\"why\":\"a\"}", try slash.row(arena, "/x", "{\"why\": \"a\"}"));
    try expectEqualStrings("/x → {\"why\":1,\"next\":2}", try slash.row(arena, "/x", "{\"why\": 1, \"next\": 2}"));
}

test "the popup's one line is the tool's own first sentence" {
    try expectEqualStrings("Destroy an entity and its children.", slash.oneLine(slash.find("destroy").?));
    try expectEqualStrings("Set some fields of one component (set_component).", slash.oneLine(slash.find("set").?));
    try expectEqualStrings("One.", slash.firstSentence("One. Two."));
    try expectEqualStrings("No stop", slash.firstSentence("No stop"));
    // A full stop inside a word (a path, a version) does not end the sentence.
    try expectEqualStrings("Load scenes/main.json now.", slash.firstSentence("Load scenes/main.json now. Then play."));
}

test "/merge_lane takes the command line's merge flags, and a choices object as it is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("merge_lane {\"name\":\"sky\"}", try built(arena, "/merge_lane sky"));
    try expectEqualStrings(
        "merge_lane {\"name\":\"sky\",\"plan\":true,\"take\":\"lane\",\"files\":[\"a.txt\",\"b.png\"],\"entities\":[\"scenes/main.json#4\"]}",
        try built(arena, "/merge_lane sky --plan --take lane --files a.txt,b.png --entities scenes/main.json#4"),
    );
    try expectEqualStrings(
        "merge_lane {\"name\":\"sky\",\"choices\":{\"scenes/main.json#1\":\"main\"}}",
        try built(arena, "/merge_lane sky {\"choices\":{\"scenes/main.json#1\":\"main\"}}"),
    );
    // The merge is its own checkpoint: no `edit:` after it.
    try std.testing.expectEqual(slash.Checkpoint.never, slash.find("merge_lane").?.checkpoint);
}
