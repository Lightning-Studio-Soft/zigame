//! The format a project's agent reads is the parser's own (`moves_format.zig`):
//! every key the parser reads is described, every key described is read, every
//! default described is the one used, and the written text holds them all.
const std = @import("std");
const format = @import("moves_format.zig");
const frame_data = @import("frame_data.zig");
const motion = @import("motion.zig");
const match = @import("match.zig");

const allocator = std.testing.allocator;

/// The smallest file with one of `object` in it, and only its required keys.
fn smallest(object: format.Object) []const u8 {
    return switch (object) {
        .moveset => "{}",
        .stance => "{\"standing\":{}}",
        .scaling => "{\"scaling\":{}}",
        .animation => "{\"animation\":{}}",
        .clip => "{\"animation\":{\"idle\":{\"clip\":\"stand\"}}}",
        .move => "{\"moves\":[{\"name\":\"jab\",\"command\":\"L\",\"frames\":10}]}",
        .box => "{\"moves\":[{\"name\":\"jab\",\"command\":\"L\",\"frames\":10,\"boxes\":[{\"frames\":[2,3],\"kind\":\"hit\",\"box\":[0,0,1,1]}]}]}",
        .hit => "{\"moves\":[{\"name\":\"jab\",\"command\":\"L\",\"frames\":10,\"hit\":{}}]}",
        .cancel => "{\"moves\":[{\"name\":\"jab\",\"command\":\"L\",\"frames\":10,\"cancels\":[{\"frames\":[2,3],\"into\":[\"jab\"]}]}]}",
        .movement => "{\"moves\":[{\"name\":\"jab\",\"command\":\"L\",\"frames\":10,\"movement\":[{\"frames\":[2,3]}]}]}",
        .projectile => "{\"moves\":[{\"name\":\"jab\",\"command\":\"L\",\"frames\":10,\"projectile\":{\"frame\":2}}]}",
    };
}

/// Where that object is in `smallest`'s tree.
fn inside(object: format.Object, root: *std.json.Value) *std.json.ObjectMap {
    const jab = struct {
        fn get(top: *std.json.Value) *std.json.ObjectMap {
            return &top.object.getPtr("moves").?.array.items[0].object;
        }
    }.get;
    return switch (object) {
        .moveset => &root.object,
        .stance => &root.object.getPtr("standing").?.object,
        .scaling => &root.object.getPtr("scaling").?.object,
        .animation => &root.object.getPtr("animation").?.object,
        .clip => &root.object.getPtr("animation").?.object.getPtr("idle").?.object,
        .move => jab(root),
        .box => &jab(root).getPtr("boxes").?.array.items[0].object,
        .hit => &jab(root).getPtr("hit").?.object,
        .cancel => &jab(root).getPtr("cancels").?.array.items[0].object,
        .movement => &jab(root).getPtr("movement").?.array.items[0].object,
        .projectile => &jab(root).getPtr("projectile").?.object,
    };
}

fn parse(arena: std.mem.Allocator, text: []const u8) !frame_data.Moveset {
    var diagnostic: frame_data.Diagnostic = .{};
    return frame_data.parse(arena, text, &diagnostic);
}

/// `smallest(object)` with `key` set to `replacement`, or taken out.
fn changed(arena: std.mem.Allocator, object: format.Object, key: []const u8, replacement: ?[]const u8) ![]const u8 {
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, smallest(object), .{});
    const map = inside(object, &root);
    if (replacement) |text| {
        try map.put(arena, key, try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}));
    } else {
        _ = map.orderedRemove(key);
    }
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(root, .{})});
}

fn written(arena: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try format.write(&out.writer);
    return out.written();
}

test "moves format: the parser asks for a key only through the list the agent reads" {
    const source = @embedFile("frame_data.zig");
    if (std.mem.indexOf(u8, source, ".get(")) |at| {
        const end = std.mem.indexOfScalarPos(u8, source, at, '\n') orelse source.len;
        std.debug.print("frame_data.zig reads a key past moves_format.value, so nothing holds the guide to it: {s}\n", .{source[at..end]});
        return error.KeyReadPastTheFormat;
    }
}

test "moves format: every key listed is one the parser reads, and a required one is required" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(format.Object)) |object| {
        _ = try parse(arena, smallest(object));
        for (object.keys()) |key| {
            // Nothing in the file may be null: a key that is read refuses it.
            if (parse(arena, try changed(arena, object, key.name, "null"))) |_| {
                std.debug.print("the parser never reads \"{s}\" of a {t}\n", .{ key.name, object });
                return error.KeyNotRead;
            } else |err| try std.testing.expectEqual(error.InvalidMoveset, err);
            const without = parse(arena, try changed(arena, object, key.name, null));
            if (key.required != std.meta.isError(without)) {
                std.debug.print("\"{s}\" of a {t}: required is {}, and leaving it out says otherwise\n", .{ key.name, object, key.required });
                return error.RequiredIsWrong;
            }
            if (!key.required) _ = try without;
        }
    }
}

test "moves format: every default listed is the one the parser uses" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var defaults: usize = 0;
    for (std.enums.values(format.Object)) |object| {
        const base = try parse(arena, smallest(object));
        for (object.keys()) |key| {
            if (key.default.len == 0) continue;
            defaults += 1;
            const explicit = try parse(arena, try changed(arena, object, key.name, key.default));
            std.testing.expectEqualDeep(base, explicit) catch |err| {
                std.debug.print("\"{s}\" of a {t} is not {s} when left out\n", .{ key.name, object, key.default });
                return err;
            };
        }
    }
    try std.testing.expect(defaults >= 40);
}

test "moves format: the written text names every key under its object, every value a key takes, and the numbers the engine uses" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try written(arena);
    for (std.enums.values(format.Object)) |object| {
        const heading = try std.fmt.allocPrint(arena, "\n## {s}\n", .{object.title()});
        const start = std.mem.indexOf(u8, text, heading) orelse {
            std.debug.print("no section for a {t}\n", .{object});
            return error.ObjectMissing;
        };
        const end = std.mem.indexOfPos(u8, text, start + 1, "\n## ") orelse text.len;
        for (object.keys()) |key| {
            if (std.mem.indexOf(u8, text[start..end], try std.fmt.allocPrint(arena, "`{s}`", .{key.name})) == null) {
                std.debug.print("a {t}'s \"{s}\" is not in its section\n", .{ object, key.name });
                return error.KeyMissing;
            }
        }
    }
    const Landed = enum { hit, block, whiff };
    inline for (.{ frame_data.Level, frame_data.Guard, frame_data.BoxKind, Landed }) |Values| {
        for (std.enums.values(Values)) |one| {
            if (std.mem.indexOf(u8, text, try std.fmt.allocPrint(arena, "`{t}`", .{one})) == null) {
                std.debug.print("the value \"{t}\" is not in the format\n", .{one});
                return error.ValueMissing;
            }
        }
    }
    for ([_][]const u8{
        try std.fmt.allocPrint(arena, "at most {d} moves", .{frame_data.max_moves}),
        try std.fmt.allocPrint(arena, "capitals, at most {d}", .{frame_data.max_buttons}),
        try std.fmt.allocPrint(arena, "1 to {d}", .{frame_data.max_step}),
        try std.fmt.allocPrint(arena, "waits {d} frames", .{match.buffer_leniency}),
    }) |phrase| {
        if (std.mem.indexOf(u8, text, phrase) == null) {
            std.debug.print("the format does not say \"{s}\"\n", .{phrase});
            return error.NumberMissing;
        }
    }
}

test "moves format: every command it shows is one the parser takes" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try written(arena);
    const start = (std.mem.indexOf(u8, text, "\n## Commands\n") orelse return error.NoCommands);
    const rows_end = std.mem.indexOfPos(u8, text, start, "\n\nA held") orelse return error.NoCommands;
    var seen: usize = 0;
    var rows = std.mem.splitSequence(u8, text[start..rows_end], "\n- ");
    _ = rows.next();
    while (rows.next()) |row| {
        // The commands a row is about: the backticked words before its colon.
        var pieces = std.mem.splitScalar(u8, row, '`');
        _ = pieces.next();
        while (pieces.next()) |notation| {
            const document = try std.fmt.allocPrint(arena, "{{\"moves\":[{{\"name\":\"a\",\"command\":\"{s}\",\"frames\":5}}]}}", .{notation});
            _ = parse(arena, document) catch |err| {
                std.debug.print("\"{s}\" is not a command\n", .{notation});
                return err;
            };
            seen += 1;
            const after = pieces.next() orelse break;
            if (std.mem.startsWith(u8, after, ":")) break;
        }
    }
    try std.testing.expect(seen >= 8);
}

test "moves format: the example fighter has a move of each level, stance and kind, and one that uses each part of a move" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: frame_data.Diagnostic = .{};
    const juniper = frame_data.parse(arena, format.fighter.text, &diagnostic) catch |err| {
        std.debug.print("{s}: {s}\n", .{ diagnostic.pathText(), diagnostic.messageText() });
        return err;
    };
    var levels = std.EnumSet(frame_data.Level).empty;
    var crouching = false;
    var airborne = false;
    for (juniper.moves) |move| {
        levels.insert(move.level);
        if (move.from.crouching and !move.from.standing) crouching = true;
        if (move.from.airborne) airborne = true;
    }
    try std.testing.expect(levels.eql(.full));
    try std.testing.expect(crouching and airborne);

    // Every key it uses is one that is read: the parser ignores the rest.
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, format.fighter.text, .{});
    try onlyKeys(.moveset, root.object);
    for (root.object.get("moves").?.array.items) |move| {
        try onlyKeys(.move, move.object);
        if (move.object.get("hit")) |hit| try onlyKeys(.hit, hit.object);
        if (move.object.get("projectile")) |projectile| try onlyKeys(.projectile, projectile.object);
        for ([_]struct { []const u8, format.Object }{ .{ "boxes", .box }, .{ "cancels", .cancel }, .{ "movement", .movement } }) |list| {
            const items = move.object.get(list[0]) orelse continue;
            for (items.array.items) |item| try onlyKeys(list[1], item.object);
        }
    }
}

fn onlyKeys(object: format.Object, map: std.json.ObjectMap) !void {
    for (map.keys()) |key| {
        if (object.has(key)) continue;
        std.debug.print("the example fighter's {t} has \"{s}\", which nothing reads\n", .{ object, key });
        return error.KeyNotRead;
    }
}

test "moves format: an unknown key in any object is a warning that names its place, and the file still loads" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(format.Object)) |object| {
        const text = try changed(arena, object, "zzbogus", "1");
        // An unknown animation state is already refused by `parse`; every other key is read as its default.
        if (object != .animation) _ = try parse(arena, text);
        const found = try frame_data.unknownKeys(arena, text);
        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expectEqualStrings("zzbogus", found[0].key);
        try std.testing.expect(found[0].suggestion == null);
    }
    // The places read the way a refusal's are.
    const move = try frame_data.unknownKeys(arena, "{\"moves\":[{\"name\":\"a\",\"command\":\"L\",\"frames\":9},{\"name\":\"b\",\"command\":\"M\",\"frames\":9,\"startpu\":3}]}");
    try std.testing.expectEqualStrings("moves[1]", move[0].path);
    const hit = try frame_data.unknownKeys(arena, "{\"moves\":[{\"name\":\"a\",\"command\":\"L\",\"frames\":9,\"hit\":{\"damge\":5}}]}");
    try std.testing.expectEqualStrings("moves[0].hit", hit[0].path);
    try std.testing.expectEqualStrings("damge", hit[0].key);
    try std.testing.expectEqualStrings("damage", hit[0].suggestion.?);
    // A fireball's own hit, and a clip with a hold.
    const deep = try frame_data.unknownKeys(arena, "{\"animation\":{\"idle\":{\"clip\":\"x\",\"holld\":1}},\"moves\":[{\"name\":\"a\",\"command\":\"L\",\"frames\":9,\"projectile\":{\"frame\":2,\"hit\":{\"chp\":1}}}]}");
    try std.testing.expectEqual(@as(usize, 2), deep.len);
    try std.testing.expectEqualStrings("animation.idle", deep[0].path);
    try std.testing.expectEqualStrings("hold", deep[0].suggestion.?);
    try std.testing.expectEqualStrings("moves[0].projectile.hit", deep[1].path);
    // Text that is not a moveset has nothing to warn about: `parse` refuses it.
    try std.testing.expectEqual(@as(usize, 0), (try frame_data.unknownKeys(arena, "[1, 2")).len);
    try std.testing.expectEqual(@as(usize, 0), (try frame_data.unknownKeys(arena, "{}")).len);
}

test "moves format: the example fighter and the written guide have no unknown key" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try frame_data.unknownKeys(arena_state.allocator(), format.fighter.text)).len);
}

test "moves format: every moves file the engine ships has no unknown key" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const files = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = "fixtures/rei", .text = @embedFile("fixtures/rei.moves.json") },
        .{ .name = "afterimage/rei", .text = @embedFile("../templates/afterimage/assets/fighters/rei.moves.json") },
        .{ .name = "afterimage/kai", .text = @embedFile("../templates/afterimage/assets/fighters/kai.moves.json") },
    };
    for (files) |file| {
        const found = try frame_data.unknownKeys(arena_state.allocator(), file.text);
        for (found) |unknown| std.debug.print("{s}: {s}: unknown key \"{s}\"\n", .{ file.name, unknown.path, unknown.key });
        try std.testing.expectEqual(@as(usize, 0), found.len);
    }
}
