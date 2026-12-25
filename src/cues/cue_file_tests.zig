//! Tests for the cue file (`cue_file.zig`): what one says, what a wrong one is
//! told, and what a name means.
const std = @import("std");
const cue_file = @import("cue_file.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a cue file is read, written and read again the same" {
    var cue: cue_file.Cue = undefined;
    var diag: serialization.Diag = .{};
    try cue_file.parse(allocator,
        \\{ "effect": "prefabs/sparks.json", "life": 1.5, "sound": "assets/hit.wav",
        \\  "volume": 0.8, "pitch_spread": 0.25, "animation": "Flinch", "layer": "Upper", "range": 40 }
    , &cue, &diag);
    try expectEqualStrings("prefabs/sparks.json", cue.getEffect());
    try expectEqualStrings("assets/hit.wav", cue.getSound());
    try expectEqualStrings("Flinch", cue.getAnimation());
    try expectEqualStrings("Upper", cue.getLayer());
    try expectEqual(@as(f32, 1.5), cue.life);
    try expectEqual(@as(f32, 40), cue.range);
    // What it does not say is as it always is.
    try expectEqual(@as(f32, 1), cue.pitch);
    try expect(!cue.follow and !cue.isEmpty());

    const text = try cue_file.encode(allocator, &cue);
    defer allocator.free(text);
    var again: cue_file.Cue = undefined;
    try cue_file.parse(allocator, text, &again, &diag);
    const second = try cue_file.encode(allocator, &again);
    defer allocator.free(second);
    try expectEqualStrings(text, second);
}

test "a wrong cue file says which key is wrong" {
    var cue: cue_file.Cue = undefined;
    var diag: serialization.Diag = .{};
    try std.testing.expectError(error.InvalidJson, cue_file.parse(allocator, "[1, 2]", &cue, &diag));
    try std.testing.expectError(error.InvalidJson, cue_file.parse(allocator, "{ \"sound\": ", &cue, &diag));
    try std.testing.expectError(error.InvalidField, cue_file.parse(allocator, "{ \"sond\": \"assets/hit.wav\" }", &cue, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "sond") != null);
    try std.testing.expectError(error.InvalidField, cue_file.parse(allocator, "{ \"life\": \"long\" }", &cue, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "life") != null);
}

test "an effect is a prefab of the project's or of a package's, or an effect by its name, and no file elsewhere" {
    for ([_][]const u8{ "prefabs/sparks.json", "prefabs/fx/sparks.json", "packages/fx/prefabs/burst.json" }) |path| try expectEqual(cue_file.Look.prefab, cue_file.lookOf(path));
    for ([_][]const u8{ "explosion", "boss/slam", "effects/slam.effect.json" }) |name| try expectEqual(cue_file.Look.effect, cue_file.lookOf(name));
    for ([_][]const u8{
        "",                                   "prefabs/sparks.glb",       "assets/prefabs/sparks.json",
        "packages/prefabs/sparks.json",       "packages/fx/a.json",       "prefabs/../sparks.json",
        "packages/fx/prefabs/../../old.json", "/tmp/prefabs/sparks.json", "effects/slam.json",
        "effects/../slam.effect.json",        "/tmp/slam.effect.json",    "assets\\slam",
        &@as([96]u8, @splat('x')),
    }) |path| try expectEqual(cue_file.Look.neither, cue_file.lookOf(path));
}

test "a name is a cue's, a sound's or a prefab's" {
    try expectEqual(cue_file.Kind.file, cue_file.kindOf("hit"));
    try expectEqual(cue_file.Kind.file, cue_file.kindOf("cues/hit.cue.json"));
    try expectEqual(cue_file.Kind.sound, cue_file.kindOf("assets/hit.WAV"));
    try expectEqual(cue_file.Kind.prefab, cue_file.kindOf("prefabs/sparks.json"));
    try expectEqual(cue_file.Kind.prefab, cue_file.kindOf("effects/slam.effect.json"));
    var buffer: cue_file.PathBuffer = undefined;
    try expectEqualStrings("cues/hit.cue.json", cue_file.pathOf(&buffer, "hit").?);
    try expectEqualStrings("cues/big/boom.cue.json", cue_file.pathOf(&buffer, "big/boom").?);
    try expectEqualStrings("cues/hit.cue.json", cue_file.pathOf(&buffer, "cues/hit.cue.json").?);
    try expect(cue_file.pathOf(&buffer, "") == null);
}

test "a session's cues are read once, a bad one is nothing, and a changed file is read again" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "cues");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cues/hit.cue.json", .data = "{ \"sound\": \"assets/a.wav\" }" });
    var cache: cue_file.Cache = .{};
    defer cache.deinit(allocator);
    const hit = cache.get(allocator, root, "hit").?;
    try expectEqualStrings("assets/a.wav", hit.getSound());
    try expectEqual(hit, cache.get(allocator, root, "hit").?);
    try expectEqualStrings("assets/x.wav", cache.get(allocator, root, "assets/x.wav").?.getSound());
    try expectEqualStrings("prefabs/x.json", cache.get(allocator, root, "prefabs/x.json").?.getEffect());
    try expect(cache.get(allocator, root, "nothing") == null);
    // A stranger's name never leaves the project.
    try expect(cache.get(allocator, root, "../../etc/hit") == null);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cues/hit.cue.json", .data = "{ \"sound\": \"assets/b.wav\" }" });
    cache.clear(allocator);
    try expectEqualStrings("assets/b.wav", cache.get(allocator, root, "hit").?.getSound());
}
