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
