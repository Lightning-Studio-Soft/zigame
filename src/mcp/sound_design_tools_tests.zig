//! `make_sound` and `make_music` through the agent's door, on a real session
//! (docs/AUDIO.md → "Making sounds and music"): the answer says what was
//! made in numbers an agent that cannot hear can judge; a refusal is an error
//! result in words; and the verify loop the recipe teaches works — a `Music`
//! on the made track is an `audio_play` row with `"music": true`, and
//! `get_buses` reads it on the music bus's meter.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");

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

fn answer(arena: std.mem.Allocator, reply: std.json.ObjectMap) !std.json.ObjectMap {
    try std.testing.expect(reply.get("isError") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, text(reply), .{});
    return parsed.value.object;
}

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        else => -1,
    };
}

test "make_sound and make_music answer what they made, and a Music on the track is heard on its bus" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    // A laser falls: the answer's two pitches say so.
    const laser = try answer(arena, try call(ctx, arena, "make_sound", "{\"preset\":\"laser\",\"seed\":1}"));
    try std.testing.expectEqualStrings("assets/sounds/laser.wav", laser.get("path").?.string);
    try std.testing.expectEqualStrings("assets/sounds/laser.wav.recipe.json", laser.get("recipe").?.string);
    try std.testing.expect(laser.get("credited").?.bool);
    try std.testing.expect(number(laser.get("end_hz").?) < number(laser.get("start_hz").?));
    try std.testing.expectEqualStrings("square", laser.get("params").?.object.get("wave").?.string);

    const track = try answer(arena, try call(ctx, arena, "make_music", "{\"mood\":\"chiptune\",\"bars\":2,\"key\":\"G\"}"));
    try std.testing.expectEqualStrings("assets/music/chiptune.wav", track.get("path").?.string);
    try std.testing.expectEqualStrings("G major", track.get("key").?.string);
    try std.testing.expectEqualStrings("assets/music/chiptune.wav.import.json", track.get("import_settings").?.string);
    try std.testing.expect(number(track.get("loop_start").?) > 1.5);
    try std.testing.expect(track.get("chords").?.string.len > 0);

    // A refusal is an error result, in words.
    const refused = try call(ctx, arena, "make_sound", "{\"preset\":\"boing\"}");
    try std.testing.expect(refused.get("isError").?.bool);
    try std.testing.expect(std.mem.startsWith(u8, text(refused), "Nothing was made: preset: \"boing\" is not one of jump,"));

    // The verify loop: a Music on a made track starts (a row marked music)…
    // A track with no intro, so its first frames are the loop itself, not a
    // fade from silence.
    const loop = try answer(arena, try call(ctx, arena, "make_music", "{\"mood\":\"upbeat\",\"bars\":1,\"intro_bars\":0}"));
    try std.testing.expectEqual(@as(f64, 0), number(loop.get("loop_start").?));
    _ = try call(ctx, arena, "spawn", "{\"name\":\"Jukebox\",\"components\":{\"Music\":{\"track\":\"assets/music/upbeat.wav\",\"fade_in\":0}}}");
    _ = try call(ctx, arena, "play", "{}");
    _ = try call(ctx, arena, "step", "{\"frames\":5}");
    const rows = try call(ctx, arena, "events", "{\"kind\":\"audio_play\"}");
    try std.testing.expect(std.mem.indexOf(u8, text(rows), "assets/music/upbeat.wav") != null);
    try std.testing.expect(std.mem.indexOf(u8, text(rows), "\\\"music\\\":true") != null or std.mem.indexOf(u8, text(rows), "\"music\":true") != null);
    // …and the music bus's meter reads it once the mix is pulled. A track
    // streams (its pages decode on miniaudio's job thread), so the mix is
    // pulled until the meter has it, for at most two and a half seconds.
    var block: [4800 * 2]f32 = undefined;
    var heard = false;
    var pulls: usize = 0;
    while (!heard and pulls < 25) : (pulls += 1) {
        _ = session.audio.?.readFrames(&block);
        const buses = try call(ctx, arena, "get_buses", "{}");
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, text(buses), .{});
        for (parsed.value.array.items) |item| {
            if (std.mem.eql(u8, item.object.get("bus").?.string, "music")) heard = number(item.object.get("rms").?) > 0.01;
        }
    }
    try std.testing.expect(heard);
}
