//! **A stage says its options** (`stage_params.zig`): every stage's header
//! reads, says every key its script reads and nothing it does not, and a key
//! a stage does not take is refused with the ones it does.
const std = @import("std");
const scripts = @import("scripts.zig");
const stage_params = @import("stage_params.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The script under its opening comment (where the header is).
fn body(source: []const u8) []const u8 {
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "#")) return source[offset..];
        offset += line.len + 1;
    }
    return "";
}

/// Each key the script reads as `p.get("key"` or `p["key"]`.
fn readKeys(arena: std.mem.Allocator, code: []const u8) ![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "p.get(\"", "p[\"" }) |opening| {
        var start: usize = 0;
        while (std.mem.indexOfPos(u8, code, start, opening)) |at| {
            start = at + opening.len;
            // `zigame.p.get` or `xp.get` is not this script's params.
            if (at > 0 and (std.ascii.isAlphanumeric(code[at - 1]) or code[at - 1] == '_' or code[at - 1] == '.')) continue;
            const end = std.mem.indexOfScalarPos(u8, code, start, '"') orelse continue;
            try keys.append(arena, code[start..end]);
        }
    }
    return keys.items;
}

test "blender_stages: every stage's header reads, and says every key its script reads and none it does not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (scripts.stages) |named| {
        const header = stage_params.parse(arena, named.source) catch |err| {
            std.debug.print("stage {s}: its params header does not read ({s})\n", .{ named.name, @errorName(err) });
            return err;
        };
        const params = (try stage_params.paramsOf(arena, named.name)).?;
        const code = body(named.source);
        if (header.from.len > 0) {
            for (header.from) |from| try expect(scripts.stage(from) != null);
            continue;
        }
        for (try readKeys(arena, code)) |key| {
            for (params) |param| {
                if (std.mem.eql(u8, param.name, key)) break;
            } else {
                std.debug.print("stage {s}: reads \"{s}\", its header does not say it\n", .{ named.name, key });
                return error.Undeclared;
            }
        }
        for (params) |param| {
            const quoted = try std.fmt.allocPrint(arena, "\"{s}\"", .{param.name});
            if (std.mem.indexOf(u8, code, quoted) == null) {
                std.debug.print("stage {s}: its header says \"{s}\", the script never reads it\n", .{ named.name, param.name });
                return error.NeverRead;
            }
        }
    }
}

test "blender_stages: a header reads its kinds, defaults, lines going on and an object's keys" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\# Stage: test. What it does.
        \\#
        \\# params:
        \\#   name: string = "Rock" -- the object's name
        \\#   size: number[3] = [1.2, 1.0, 0.8] -- width, depth, height
        \\#       in metres
        \\#   palette: object{rock, top} = {"rock": "#8e93a4"} -- colours
        \\#   objects: array -- the meshes; empty takes every one
        \\import bpy
    ;
    const header = try stage_params.parse(arena, source);
    try expectEqual(@as(usize, 4), header.params.len);
    try expectEqualStrings("name", header.params[0].name);
    try expectEqualStrings("string", header.params[0].kind);
    try expectEqualStrings("\"Rock\"", header.params[0].default);
    try expectEqualStrings("width, depth, height in metres", header.params[1].about);
    try expectEqualStrings("number[3]", header.params[1].kind);
    try expectEqual(@as(usize, 2), header.params[2].keys.?.len);
    try expectEqualStrings("top", header.params[2].keys.?[1]);
    try expectEqualStrings("", header.params[3].default);
    try expect(header.params[3].keys == null);
    // A parameter with no line, or no header at all, does not read.
    try std.testing.expectError(error.BadHeader, stage_params.parse(arena, "# params:\n#   name: string = \"x\"\nimport bpy\n"));
    try std.testing.expectError(error.NoHeader, stage_params.parse(arena, "import bpy\n"));
    const from = try stage_params.parse(arena, "# params: from base_mesh, retopo\n");
    try expectEqual(@as(usize, 2), from.from.len);
}

test "blender_stages: a key a stage does not take is refused, naming the ones it takes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What it takes passes, and so does nothing at all.
    try expect(try stage_params.refusal(arena, "rock", "{\"seed\": 2, \"size\": [1, 1, 1]}") == null);
    try expect(try stage_params.refusal(arena, "rock", "{}") == null);
    try expect(try stage_params.refusal(arena, "rock", "") == null);
    // A misspelt key.
    const misspelt = (try stage_params.refusal(arena, "rock", "{\"sede\": 2}")).?;
    try expect(std.mem.indexOf(u8, misspelt, "stage rock takes no parameter \"sede\"") != null);
    try expect(std.mem.indexOf(u8, misspelt, "seed") != null);
    try expect(std.mem.indexOf(u8, misspelt, "blender_stages") != null);
    // A key inside an object that names its keys.
    const inner = (try stage_params.refusal(arena, "rock", "{\"palette\": {\"stone\": \"#000000\"}}")).?;
    try expect(std.mem.indexOf(u8, inner, "palette takes no \"stone\"") != null);
    // `character` takes its stages' parameters.
    try expect(try stage_params.refusal(arena, "character", "{\"height\": 1.6, \"triangle_budget\": 3000}") == null);
    try expect(try stage_params.refusal(arena, "character", "{\"heigth\": 1.6}") != null);
    // A stage nobody knows is not this file's to refuse.
    try expect(try stage_params.refusal(arena, "nope", "{\"a\": 1}") == null);
}

test "blender_stages: creature accepts anime_eyes and an iris colour" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verdict = try stage_params.refusal(
        arena,
        "creature",
        "{\"preset\":\"kit\",\"features\":{\"anime_eyes\":true},\"palette\":{\"iris\":\"#2fb89e\"}}",
    );
    if (verdict) |why| {
        std.debug.print("unexpected refusal: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

/// The value at the start of `text`, as a header writes a default: a number, a
/// string, `true` or `false`. Null when the script works it out.
fn literalOf(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    if (text.len == 0) return null;
    if (text[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, text, 1, '"') orelse return null;
        return text[0 .. end + 1];
    }
    const end = std.mem.indexOfAny(u8, text, "), ") orelse text.len;
    const word = text[0..end];
    if (std.mem.eql(u8, word, "True")) return "true";
    if (std.mem.eql(u8, word, "False")) return "false";
    if (std.fmt.parseFloat(f64, word)) |_| {} else |_| return null;
    // Alone (`0.05 * height` is worked out), or a length of the description.
    if (end < text.len and text[end] == ' ' and !std.mem.startsWith(u8, text[end..], " * unit")) return null;
    return try arena.dupe(u8, word);
}

fn sameDefault(said: []const u8, used: []const u8) bool {
    if (std.mem.eql(u8, said, used)) return true;
    const first = std.fmt.parseFloat(f64, said) catch return false;
    const second = std.fmt.parseFloat(f64, used) catch return false;
    return first == second;
}

test "blender_stages: every default a header says is the one its script uses" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var checked: usize = 0;
    for (scripts.stages) |named| {
        const header = try stage_params.parse(arena, named.source);
        const code = body(named.source);
        for (header.params) |param| {
            const opening = try std.fmt.allocPrint(arena, "p.get(\"{s}\", ", .{param.name});
            const at = std.mem.indexOf(u8, code, opening) orelse continue;
            const used = (try literalOf(arena, code[at + opening.len ..])) orelse {
                // Worked out from the others: the line has to say how.
                if (param.default.len == 0 and std.mem.indexOf(u8, param.about, "default") == null and std.mem.indexOf(u8, param.about, "empty") == null and param.parts.len == 0) {
                    std.debug.print("stage {s}: \"{s}\" has a default its header does not say\n", .{ named.name, param.name });
                    return error.DefaultNotSaid;
                }
                continue;
            };
            if (param.default.len == 0 and std.mem.eql(u8, used, "\"\"")) continue;
            if (!sameDefault(param.default, used)) {
                std.debug.print("stage {s}: its header says \"{s}\" is {s}, the script uses {s}\n", .{ named.name, param.name, param.default, used });
                return error.OtherDefault;
            }
            checked += 1;
        }
    }
    try expect(checked > 60);
}

test "blender_stages: a stage takes a `to` when it writes a model itself, by default the one the engine waits for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var checked: usize = 0;
    for (scripts.stages) |named| {
        const to = for ((try stage_params.paramsOf(arena, named.name)).?) |param| {
            if (std.mem.eql(u8, param.name, "to")) break param;
        } else null;
        const own = to orelse {
            try std.testing.expectEqualStrings("", named.writes);
            continue;
        };
        const said = try std.fmt.allocPrint(arena, "default assets/models/<file name>{s}", .{named.writes});
        if (named.writes.len == 0 or !std.mem.endsWith(u8, own.about, said) or std.mem.indexOf(u8, body(named.source), named.writes) == null) {
            std.debug.print("stage {s} says \"{s}\", scripts.zig \"{s}\"\n", .{ named.name, own.about, named.writes });
            return error.OtherFile;
        }
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), checked);
}

/// Each `"key": value` of a Python dictionary's text, laid over `table`.
fn readTable(table: *std.array_hash_map.String([]const u8), arena: std.mem.Allocator, text: []const u8) !void {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '"')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open + 1, '"') orelse return;
        const colon = close + 1;
        if (!std.mem.startsWith(u8, rest[colon..], ": ")) return error.NotATable;
        const end = std.mem.indexOfAnyPos(u8, rest, colon + 2, ",}\n") orelse rest.len;
        try table.put(arena, rest[open + 1 .. close], std.mem.trim(u8, rest[colon + 2 .. end], " "));
        rest = rest[@min(end + 1, rest.len)..];
    }
}

fn between(text: []const u8, opening: []const u8, closing: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, text, opening) orelse return error.TextMissing) + opening.len;
    const end = std.mem.indexOfPos(u8, text, start, closing) orelse return error.TextMissing;
    return text[start..end];
}

test "blender_stages: creature names every shape and features key with what each preset has, and no other" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const code = body(scripts.stage("creature").?.source);
    const params = (try stage_params.paramsOf(arena, "creature")).?;
    const presets = [_][]const u8{ "fox", "cat", "kit" };
    const face = try between(code, "FOX_FACE = {", "\n}");
    for (params) |param| {
        const is_shape = std.mem.eql(u8, param.name, "shape");
        if (!is_shape and !std.mem.eql(u8, param.name, "features")) continue;
        try expect(param.parts.len > 0);
        for (presets) |preset| {
            const block = try between(code, try std.fmt.allocPrint(arena, "    \"{s}\": {{\n", .{preset}), "\n    },");
            var table: std.array_hash_map.String([]const u8) = .empty;
            if (is_shape) try readTable(&table, arena, face);
            try readTable(&table, arena, if (is_shape) try between(block, "\"shape\": dict(FOX_FACE, **{", "})") else try between(block, "\"features\": {", "}"));
            var had: usize = 0;
            for (param.parts) |part| {
                const said = stage_params.defaultFor(part, &presets, preset);
                const has = table.get(part.name) orelse {
                    // One the presets leave to the script (`tail_brush`): the same
                    // for all of them, and read with that default.
                    if (said == null) continue;
                    const reading = try std.fmt.allocPrint(arena, ".get(\"{s}\", ", .{part.name});
                    const at = std.mem.indexOf(u8, code, reading) orelse {
                        std.debug.print("creature {s}: the header has {s}.{s} for it, the preset does not\n", .{ preset, param.name, part.name });
                        return error.NotThePresets;
                    };
                    const used = (try literalOf(arena, code[at + reading.len ..])) orelse return error.NoLiteral;
                    if (!sameDefault(said.?, used)) {
                        std.debug.print("creature: {s}.{s} is {s} in the header, {s} in the script\n", .{ param.name, part.name, said.?, used });
                        return error.OtherDefault;
                    }
                    continue;
                };
                had += 1;
                const value = if (std.mem.eql(u8, has, "True")) "true" else if (std.mem.eql(u8, has, "False")) "false" else has;
                if (said == null or !sameDefault(said.?, value)) {
                    std.debug.print("creature {s}: {s}.{s} is {s} in the header, {s} in the preset\n", .{ preset, param.name, part.name, said orelse "nothing", value });
                    return error.OtherDefault;
                }
            }
            // Every key of the preset has its line.
            try expectEqual(table.count(), had);
        }
    }
}

/// One wrong set of parameters, and what the refusal says of it.
const Wrong = struct { stage: []const u8, params: []const u8, says: []const []const u8 };

test "blender_stages: a value a stage cannot use is refused in words that name the place and what to give" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Wrong{
        // A preset of one body turned into the other: its keys are named.
        .{ .stage = "creature", .params = "{\"preset\": \"kit\", \"kind\": \"quadruped\"}", .says = &.{ "preset \"kit\" is a biped and has no numbers for a quadruped", "start from \"fox\" or \"cat\"", "body_length, body_height, hip_radius, head_height, chest_tuft, paw_radius, leg_spread" } },
        .{ .stage = "creature", .params = "{\"kind\": \"biped\"}", .says = &.{ "preset \"fox\" is a quadruped", "start from \"kit\"", "leg_length", "hand_radius" } },
        .{ .stage = "creature", .params = "{\"preset\": \"wolf\"}", .says = &.{ "creature's preset is \"wolf\"", "\"fox\", \"cat\" or \"kit\"" } },
        .{ .stage = "creature", .params = "{\"shape\": {\"ear_lenght\": 0.2}}", .says = &.{ "shape takes no \"ear_lenght\"", "did you mean \"ear_length\"?", "tail_length" } },
        .{ .stage = "creature", .params = "{\"preset\": \"kit\", \"shape\": {\"body_height\": 0.2}}", .says = &.{ "shape takes no \"body_height\" for a kit (biped)", "torso_length" } },
        .{ .stage = "creature", .params = "{\"shape\": {\"ear_length\": \"long\"}}", .says = &.{ "shape.ear_length is \"long\"", "a number above 0" } },
        .{ .stage = "creature", .params = "{\"shape\": {\"head_radius\": 0}}", .says = &.{ "shape.head_radius is 0", "above 0" } },
        .{ .stage = "creature", .params = "{\"shape\": 3}", .says = &.{ "shape is 3", "an object" } },
        .{ .stage = "creature", .params = "{\"features\": {\"scarf\": \"yes\"}}", .says = &.{ "features.scarf is \"yes\"", "true or false" } },
        .{ .stage = "creature", .params = "{\"features\": {\"wings\": true}}", .says = &.{ "features takes no \"wings\"", "anime_eyes" } },
        .{ .stage = "creature", .params = "{\"palette\": {\"fur\": \"orange\"}}", .says = &.{ "palette.fur is \"orange\"", "#rrggbb" } },
        .{ .stage = "creature", .params = "{\"palette\": {\"fur\": [240, 120, 44]}}", .says = &.{ "palette.fur is [240,120,44]", "from 0 to 1" } },
        .{ .stage = "creature", .params = "{\"clips\": [\"idle\", \"dance\"]}", .says = &.{ "clips[1] is \"dance\"", "\"walk\"" } },
        .{ .stage = "creature", .params = "{\"clips\": \"idle\"}", .says = &.{ "clips is \"idle\"", "an array" } },
        .{ .stage = "creature", .params = "{\"scale\": -1}", .says = &.{ "scale is -1", "above 0" } },
        .{ .stage = "rock", .params = "{\"size\": [1, 2]}", .says = &.{ "size is [1,2]", "3 numbers above 0 in an array" } },
        .{ .stage = "rock", .params = "{\"size\": [1, -3, 1]}", .says = &.{ "size[1] is -3", "a number above 0" } },
        .{ .stage = "rock", .params = "{\"size\": 2}", .says = &.{ "size is 2", "in an array" } },
        .{ .stage = "rock", .params = "{\"facets\": 2.5}", .says = &.{ "facets is 2.5", "a whole number from 0 to 1000" } },
        .{ .stage = "rock", .params = "{\"depth\": [0, 0]}", .says = &.{ "depth[0] is 0", "above 0" } },
        .{ .stage = "rock", .params = "{\"voxel\": 0}", .says = &.{ "voxel is 0", "above 0" } },
        .{ .stage = "rock", .params = "{\"palette\": {\"rock\": {\"emission\": \"#ffffff\"}}}", .says = &.{"palette.rock is"} },
        .{ .stage = "crystal", .params = "{\"sides\": 2}", .says = &.{ "sides is 2", "from 3 to 128" } },
        .{ .stage = "tree", .params = "{\"kind\": \"palm\"}", .says = &.{ "kind is \"palm\"", "\"round\" or \"pine\"" } },
        .{ .stage = "tree", .params = "{\"height\": \"tall\"}", .says = &.{"height is \"tall\""} },
        .{ .stage = "lantern", .params = "{\"style\": \"floating\"}", .says = &.{ "style is \"floating\"", "\"hanging\" or \"standing\"" } },
        .{ .stage = "base_mesh", .params = "{\"subdivisions\": 0}", .says = &.{ "subdivisions is 0", "from 1 to 6" } },
        .{ .stage = "materials", .params = "{\"colors\": {\"skin\": \"red\"}}", .says = &.{"colors.skin is \"red\""} },
        .{ .stage = "poses", .params = "{\"walk_frames\": 0}", .says = &.{ "walk_frames is 0", "above 0" } },
        .{ .stage = "poses", .params = "{\"interpolation\": \"SMOOTH\"}", .says = &.{ "interpolation is \"SMOOTH\"", "\"BEZIER\"" } },
        .{ .stage = "retopo", .params = "{\"triangle_budget\": 0}", .says = &.{"triangle_budget is 0"} },
        .{ .stage = "lods", .params = "{\"view\": {\"fov\": 180}}", .says = &.{ "view.fov is 180", "above 0 and below 180" } },
        .{ .stage = "lods", .params = "{\"view\": {\"distnace\": 3}}", .says = &.{"did you mean \"distance\"?"} },
        .{ .stage = "lods", .params = "{\"levels\": [2, 0]}", .says = &.{"levels[1] is 0"} },
        // One set for the stages it runs.
        .{ .stage = "character", .params = "{\"height\": 0}", .says = &.{ "stage character's height is 0", "above 0" } },
    }) |case| {
        const words = (try stage_params.refusal(arena, case.stage, case.params)) orelse {
            std.debug.print("{s} {s} was not refused\n", .{ case.stage, case.params });
            return error.NotRefused;
        };
        for (case.says) |part| if (std.mem.indexOf(u8, words, part) == null) {
            std.debug.print("{s} {s}: expected \"{s}\" in:\n{s}\n", .{ case.stage, case.params, part, words });
            return error.TextMissing;
        };
    }
}

test "blender_stages: what the stages could always use still goes through" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { stage: []const u8, params: []const u8 }{
        // Every preset as it is, and one turned into another kind with all of
        // that kind's numbers given.
        .{ .stage = "creature", .params = "{\"preset\": \"fox\"}" },
        .{ .stage = "creature", .params = "{\"preset\": \"cat\", \"kind\": \"quadruped\"}" },
        .{ .stage = "creature", .params = "{\"preset\": \"kit\", \"kind\": \"quadruped\", \"shape\": {\"body_length\": 0.2, \"body_height\": 0.2, \"hip_radius\": 0.1, \"head_height\": 0.4, \"chest_tuft\": 0, \"paw_radius\": 0.03, \"leg_spread\": 0.05}}" },
        .{ .stage = "creature", .params = "{\"shape\": {\"ear_length\": 0.3, \"tail_brush\": 0.2, \"eye_yaw\": -20}, \"features\": {\"scarf_size\": 0.03, \"scarf\": 0}, \"clips\": []}" },
        .{ .stage = "creature", .params = "{\"palette\": {\"fur\": \"#ff8800\", \"white\": [1, 0.9, 0.8], \"eye\": \"331100\", \"nose\": {\"color\": \"#201010\", \"roughness\": 0.2}}}" },
        // A number written as text, a whole number written with a point.
        .{ .stage = "rock", .params = "{\"seed\": \"4\", \"facets\": 12.0, \"triangle_budget\": 0, \"noise\": -0.1, \"moss\": true}" },
        .{ .stage = "crystal", .params = "{\"palette\": {\"crystal\": {\"color\": [0.2, 0.9, 1], \"emission\": \"#66eeff\", \"strength\": 3}}}" },
        .{ .stage = "tree", .params = "{\"sway_seconds\": 0, \"lean\": -2, \"kind\": \"pine\"}" },
        .{ .stage = "uvs", .params = "{\"angle_limit\": 120, \"island_margin\": 0}" },
        .{ .stage = "materials", .params = "{\"colors\": {\"skin\": [0.9, 0.7, 0.6], \"hair\": \"#332211\"}}" },
        .{ .stage = "lods", .params = "{\"levels\": [2], \"view\": {\"distance\": 4}, \"camera\": {\"fov\": 50}, \"objects\": [\"Rock\"]}" },
        // A null is a value not given.
        .{ .stage = "creature", .params = "{\"preset\": null, \"shape\": {\"ear_length\": null}, \"scale\": null, \"palette\": null}" },
    }) |case| if (try stage_params.refusal(arena, case.stage, case.params)) |words| {
        std.debug.print("{s} {s} was refused: {s}\n", .{ case.stage, case.params, words });
        return error.Refused;
    };
}

test "blender_stages: a null is taken out before the script reads it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("{\"scale\":2,\"shape\":{\"ear_length\":0.2}}", try stage_params.withoutNulls(arena, "{\"scale\": 2, \"fps\": null, \"shape\": {\"head_radius\": null, \"ear_length\": 0.2}, \"palette\": null}"));
    // Nothing to take out: the text as it came.
    const plain = "{\"name\": \"none\"}";
    try expect((try stage_params.withoutNulls(arena, plain)).ptr == plain.ptr);
    try expectEqualStrings("[null]", try stage_params.withoutNulls(arena, "[null]"));
}

test "blender_stages: a header's types, keys with a line each and defaults by preset read, and a type nobody knows does not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const header = try stage_params.parse(arena,
        \\# params:
        \\#   preset: "fox" | "kit" = "fox" -- to start from
        \\#   shape: object -- laid over the preset's
        \\#   shape.ear: number(>0) = fox 0.19, kit 0.2 -- the ears,
        \\#       both of them
        \\#   shape.tail: number(0..) = fox 0.4 -- the tail
        \\import bpy
    );
    try expectEqual(@as(usize, 2), header.params.len);
    const shape = header.params[1];
    try expectEqual(@as(usize, 2), shape.parts.len);
    try expectEqualStrings("tail", shape.keys.?[1]);
    try expectEqualStrings("the ears, both of them", shape.parts[0].about);
    const presets = [_][]const u8{ "fox", "kit" };
    try expectEqualStrings("0.2", stage_params.defaultFor(shape.parts[0], &presets, "kit").?);
    try expect(stage_params.defaultFor(shape.parts[1], &presets, "kit") == null);
    for ([_][]const u8{ "numbers", "number(", "number(3)", "number(..)", "array of nothing", "object of", "integer[x]", "" }) |kind| {
        const source = try std.fmt.allocPrint(arena, "# params:\n#   size: {s} = 1 -- how big\n", .{kind});
        try std.testing.expectError(error.BadHeader, stage_params.parse(arena, source));
    }
    // A key of an object nobody named.
    try std.testing.expectError(error.BadHeader, stage_params.parse(arena, "# params:\n#   shape.ear: number = 1 -- the ears\n"));
}
