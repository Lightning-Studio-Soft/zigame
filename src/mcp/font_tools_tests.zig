//! The font doors on a real session (docs/ASSETS.md -> "Bundled fonts"):
//! `list_fonts` names every face a game can draw in with its look, and
//! `set_theme` says which bundled faces it brought into the project.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const project_fonts = @import("../project/fonts.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

fn call(ctx: tools.Context, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, name, arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

/// The `list_fonts` row called `name`.
fn font(arena: std.mem.Allocator, answer: []const u8, name: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, answer, .{});
    for (parsed.value.object.get("fonts").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
    }
    return error.NoSuchFont;
}

test "list_fonts gives each bundled face's look, and set_theme says which faces it brought in" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    defer project_fonts.reset();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const before = text(try call(ctx, arena, "list_fonts", "{}"));
    try expectEqualStrings("engine", (try font(arena, before, "sans")).get("kind").?.string);
    const neon = try font(arena, before, "Monoton");
    try expectEqualStrings("bundled", neon.get("kind").?.string);
    try expect(neon.get("path") == null);
    try expect(std.mem.indexOf(u8, neon.get("look").?.string, "neon") != null);

    const themed = text(try call(ctx, arena, "set_theme", "{\"theme\":{\"styles\":{\"title\":{\"font\":\"Monoton\",\"glow\":20}}}}"));
    try expect(std.mem.indexOf(u8, themed, "Monoton came into the project (assets/fonts/Monoton/Monoton-Regular.ttf") != null);
    // Only fonts: no theme words, the face named.
    const brought = text(try call(ctx, arena, "set_theme", "{\"fonts\":[\"Creepster\"]}"));
    try expect(std.mem.startsWith(u8, brought, "The fonts are in."));
    try expect(std.mem.indexOf(u8, brought, "Creepster came into the project") != null);
    try expect(std.mem.indexOf(u8, brought, "Monoton") == null);

    const after = text(try call(ctx, arena, "list_fonts", "{}"));
    try expectEqualStrings("assets/fonts/Creepster/Creepster-Regular.ttf", (try font(arena, after, "Creepster")).get("path").?.string);
}
