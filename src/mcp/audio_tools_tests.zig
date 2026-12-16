//! The audio tools on a real session: `get_buses` answers each strip's live
//! meter next to its volume (docs/AUDIO.md → "Meters"), so the agent can check
//! that a sound it added is actually coming out of the mix — a number, not a
//! screenshot of a silent game.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const wav = @import("../audio/wav.zig");

const allocator = std.testing.allocator;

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

/// The row for `bus` in a `get_buses` answer.
fn row(arena: std.mem.Allocator, answer: []const u8, bus: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, answer, .{});
    for (parsed.value.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("bus").?.string, bus)) return item.object;
    }
    return error.NoSuchBus;
}

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        else => -1,
    };
}

test "get_buses answers every strip's live meter next to its volume" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const clip = try std.fs.path.join(allocator, &.{ root, "assets", "tone.wav" });
    defer allocator.free(clip);
    try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 1.0, 330);

    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    _ = try session.ops().spawn(.{ .name = "Radio", .components_json = "{\"AudioSource\":{\"clip\":\"assets/tone.wav\",\"bus\":\"voice\"}}" });

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    // Before anything is mixed, every meter reads silence.
    const quiet = try call(ctx, arena, "get_buses", "{}");
    try std.testing.expectEqual(@as(f64, 0), number((try row(arena, text(quiet), "voice")).get("rms").?));

    // Stopped, audio still syncs (docs/AUDIO.md): the source starts, and a
    // 100 ms pull of the no-device mix is what the meters measure.
    session.tick(1.0 / 60.0);
    var block: [4800 * 2]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 4800), session.audio.?.readFrames(&block));

    const playing = try call(ctx, arena, "get_buses", "{}");
    const voice = try row(arena, text(playing), "voice");
    try std.testing.expect(number(voice.get("rms").?) > 0.1);
    try std.testing.expect(number(voice.get("peak").?) > number(voice.get("rms").?));
    try std.testing.expect(number((try row(arena, text(playing), "master")).get("rms").?) > 0.1);
    try std.testing.expectEqual(@as(f64, 0), number((try row(arena, text(playing), "music")).get("rms").?));
    try std.testing.expectEqual(@as(f64, 1), number(voice.get("volume").?));
}
