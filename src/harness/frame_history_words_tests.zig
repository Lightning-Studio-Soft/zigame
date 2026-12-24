//! Tests for `frame_history_words.zig`: a hitch says what happened in it, and
//! what to do about the likeliest cause.
const std = @import("std");
const frame_history = @import("frame_history.zig");
const report = @import("frame_report.zig");
const history_words = @import("frame_history_words.zig");

const testing = std.testing;
const Hitch = frame_history.Hitch;
const Happened = frame_history.Happened;

fn hitchOf(happened: []const Happened) Hitch {
    var hitch: Hitch = .{ .ms = 84.2, .usual_ms = 7, .frames = 1, .system = .render, .system_ms = 70 };
    @memcpy(hitch.happened[0..happened.len], happened);
    hitch.happened_len = @intCast(happened.len);
    return hitch;
}

fn expectSaid(cause: []const u8, next: []const u8, hitch: *const Hitch) !void {
    return expectSaidOf(false, cause, next, hitch);
}

fn expectShort(short: []const u8, hitch: *const Hitch) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(short, try history_words.causeShort(arena_state.allocator(), hitch));
}

fn expectSaidOf(in_run: bool, cause: []const u8, next: []const u8, hitch: *const Hitch) !void {
    return expectSaidIn(.{ .in_run = in_run }, cause, next, hitch);
}

fn expectSaidIn(around: history_words.Around, cause: []const u8, next: []const u8, hitch: *const Hitch) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(cause, try history_words.cause(arena, hitch));
    try testing.expectEqualStrings(next, try history_words.hitchNext(arena, hitch, around));
}

test "a hitch says what was loaded and made in it, and what to do about the first" {
    try expectSaid(
        "scenes/level2.json was loaded, 14 shaders were made and 5 assets were read, assets/boss.glb the last",
        "Open scenes/level2.json behind a fade (a `SceneLoader` with `fade`), or load it `additive` before the player gets there.",
        &hitchOf(&.{
            .{ .kind = .scene, .name = .of("scenes/level2.json") },
            .{ .kind = .shader, .count = 14 },
            .{ .kind = .asset, .count = 5, .name = .of("assets/boss.glb") },
        }),
    );
    try expectSaid(
        "a shader was made",
        "Have one of what appeared there in the picture from the start, behind the title: its shaders are made then.",
        &hitchOf(&.{.{ .kind = .shader }}),
    );
    try expectSaid(
        "1,200 entities were made, Crate the first and Lua cleared 3.2 MB its scripts had thrown away",
        "Make them a few each frame, or make them at the start and move them in when they are needed.",
        &hitchOf(&.{ .{ .kind = .spawn, .count = 1200, .name = .of("Crate") }, .{ .kind = .garbage, .count = 3_355_443 } }),
    );
}

test "a hitch in which nothing happened names who took the time" {
    var hitch = hitchOf(&.{});
    hitch.system = .scripts;
    hitch.system_ms = 79;
    hitch.script = 4;
    hitch.script_ms = 78;
    hitch.script_path = .of("scripts/boss.lua");
    hitch.script_name = .of("Boss");
    try expectSaid(
        "scripts/boss.lua on Boss took 78.0 ms of it",
        "Spread what scripts/boss.lua did in that frame over several, or do it before it is needed.",
        &hitch,
    );
    hitch.system = .physics;
    try expectSaid(
        "physics took 79.0 ms of it",
        "Ask for a run of it (`frames` or `replay`): it says what each system and each pass of the picture did.",
        &hitch,
    );
    try testing.expect(history_words.ours(&hitch));
    // A run is what that asks for: there the frame can be opened.
    hitch.number = 179;
    try expectSaidOf(true, "physics took 79.0 ms of it", "Open that frame: the same run with `frame` 179 says what each system took of it.", &hitch);
    hitch.system_ms = 2;
    try expectSaid(
        "nothing the game did explains it",
        "Nothing in the game: the computer was busy with something else.",
        &hitch,
    );
    try testing.expect(!history_words.ours(&hitch));
}

test "of a system with others in its time, the one that took it is named, or all of them" {
    const ask = "Ask for a run of it (`frames` or `replay`): it says what each system and each pass of the picture did.";
    var hitch = hitchOf(&.{});
    hitch.system = .behaviours;
    hitch.system_ms = 79;
    try expectSaid("the built-in behaviours took 79.0 ms of it", ask, &hitch);
    // The project's own code took it: nobody is sent to look for a Mover.
    hitch.parts = .initMany(&.{ .native, .fights });
    hitch.part = .native;
    hitch.part_name = .of("pathfinding");
    hitch.part_ms = 75;
    try expectSaid("the native system pathfinding took 75.0 ms of it", ask, &hitch);
    try expectShort("the native system pathfinding", &hitch);
    // None of them took half: it is any of the three.
    hitch.part = null;
    try expectSaid("the built-in behaviours, the native code and the fights took 79.0 ms of it", ask, &hitch);
    // What ran in another system's time has nothing to do with it.
    hitch.system = .physics;
    try expectSaid("physics took 79.0 ms of it", ask, &hitch);
}

test "a frame that waited for a texture is told to have it there from the start" {
    var hitch = hitchOf(&.{});
    hitch.system_ms = 79;
    hitch.parts = .initMany(&.{ .loading, .decals });
    hitch.part = .loading;
    hitch.part_ms = 71;
    const next = "Have what is read there in the scene from the start, or make it smaller: the larger a texture or a model is, the longer it takes to bring in.";
    try expectSaid("bringing in textures and models took 71.0 ms of it", next, &hitch);
    try expectShort("bringing in textures and models", &hitch);
    // Alone among quick ones: that something else held it up is likelier.
    try expectSaidIn(.{ .in_run = false, .alone = true }, "bringing in textures and models took 71.0 ms of it", "Ask for a run (`zigame perf`, `get_perf` with `frames`): it plays such a frame again, and only the game's own is slow there too.", &hitch);
}

test "a hitch only other programs were behind is theirs, whatever happened in it" {
    const fewer_tables = "Make fewer tables each frame: keep what `get` gave in a local, and use `set_position` instead of `set(\"Transform\", …)`.";
    var hitch = hitchOf(&.{.{ .kind = .garbage, .count = 700_000 }});
    hitch.others_ms = 80;
    hitch.held_up = true;
    try expectSaid("other programs had the processor for 80.0 ms of it", "Nothing in the game: the computer was busy with something else.", &hitch);
    try testing.expect(!history_words.ours(&hitch));
    // They had a part in one of its own, and then next to none.
    hitch.held_up = false;
    hitch.others_ms = 38;
    try expectSaid("Lua cleared 0.7 MB its scripts had thrown away, and other programs had the processor for 38.0 ms of it", fewer_tables, &hitch);
    try testing.expect(history_words.ours(&hitch));
    hitch.others_ms = 3;
    try expectSaid("Lua cleared 0.7 MB its scripts had thrown away", fewer_tables, &hitch);
}

test "a frame that was quick when it was played again is said to be that, and nobody is named for it" {
    var hitch = hitchOf(&.{});
    hitch.held_up = true;
    hitch.again_ms = 1.6;
    try expectSaidOf(true, "the same frame took 1.6 ms when it was played again", "Nothing in the game: the computer was busy with something else.", &hitch);
    try expectShort("the computer, not the game", &hitch);
}

test "of a frame that stood out alone while somebody played, the computer may have been behind it" {
    const ask = "Ask for a run (`zigame perf`, `get_perf` with `frames`): it plays such a frame again, and only the game's own is slow there too.";
    const alone: history_words.Around = .{ .alone = true };
    var hitch = hitchOf(&.{});
    hitch.system = .physics;
    try expectSaidIn(alone, "physics took 70.0 ms of it", ask, &hitch);
    try testing.expect(alone.unsure(&hitch));
    // A run did play it again.
    try expectSaidIn(.{ .alone = true, .in_run = true }, "physics took 70.0 ms of it", "Open that frame: the same run with `frame` 0 says what each system took of it.", &hitch);
    hitch.on_gpu = true;
    try expectSaidIn(alone, "the graphics card took that long over the picture", ask, &hitch);
    hitch = hitchOf(&.{});
    hitch.system = .scripts;
    hitch.script_ms = 68;
    hitch.script_path = .of("scripts/boss.lua");
    hitch.script_name = .of("Boss");
    const spread = "pread what scripts/boss.lua did in that frame over several, or do it before it is needed.";
    try expectSaidIn(alone, "scripts/boss.lua on Boss took 68.0 ms of it", "Ask for a run (`zigame perf`, `get_perf` with `frames`). If it is slow there too, s" ++ spread, &hitch);
    try expectSaidIn(.{}, "scripts/boss.lua on Boss took 68.0 ms of it", "S" ++ spread, &hitch);
    try testing.expect(!(history_words.Around{}).unsure(&hitch));
    // What happened in a frame explains it.
    const made = hitchOf(&.{.{ .kind = .shader }});
    try expectSaidIn(alone, "a shader was made", "Have one of what appeared there in the picture from the start, behind the title: its shaders are made then.", &made);
    try testing.expect(!alone.unsure(&made));
}

test "the sentence about a frame says that the computer may have been busy, and not where it was" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hitch: report.Hitch = .{ .frame = 36, .ms = 243, .usual_ms = 4.3, .seconds_ago = 13, .cause = "physics took 242.3 ms of it", .next = "", .unsure = true };
    try testing.expectEqualStrings("Frame 36, 13 seconds ago, took 243.0 ms where 4.3 is usual: physics took 242.3 ms of it, or the computer was busy.", try history_words.hitchWhat(arena, &hitch));
    try testing.expectEqualStrings("What happened: physics took 242.3 ms of it, or the computer was busy.", try history_words.openedCause(arena, 36, &hitch));
    // It was: with how much is known, and in the cause.
    hitch.others_ms = 164;
    hitch.cause = "physics took 242.3 ms of it, and other programs had the processor for 164.0 ms of it";
    try testing.expectEqualStrings("What happened: physics took 242.3 ms of it, and other programs had the processor for 164.0 ms of it.", try history_words.openedCause(arena, 36, &hitch));
}

test "the same is behind two frames when the same took the time in both" {
    var left = hitchOf(&.{});
    var right = hitchOf(&.{});
    try testing.expect(history_words.sameBehind(&left, &right));
    right.system = .physics;
    try testing.expect(!history_words.sameBehind(&left, &right));
    left.system = .scripts;
    right.system = .scripts;
    left.script_path = .of("scripts/boss.lua");
    right.script_path = .of("scripts/boss.lua");
    try testing.expect(history_words.sameBehind(&left, &right));
    right.script_path = .of("scripts/tower.lua");
    try testing.expect(!history_words.sameBehind(&left, &right));
    // Of a picture the pass counts, and not what the processor did beside it.
    left.on_gpu = true;
    try testing.expect(!history_words.sameBehind(&left, &right));
    right.on_gpu = true;
    try testing.expect(history_words.sameBehind(&left, &right));
    left.pass = .of("main");
    try testing.expect(!history_words.sameBehind(&left, &right));
}

test "of a picture that took long is told what was measured, and no more" {
    var hitch = hitchOf(&.{});
    hitch.ms = 60;
    hitch.on_gpu = true;
    const ask = "Ask for a run of it (`frames` or `replay`): it says what each system and each pass of the picture did.";
    try expectSaid("the graphics card took that long over the picture", ask, &hitch);
    for ([_][2][]const u8{
        .{ "main", "the scene" },
        .{ "translucent", "the see-through things" },
        .{ "spot_shadow", "the shadows" },
        .{ "particles", "the particles" },
        .{ "hud", "the game's screens" },
        .{ "screen_models", "the 3D models on the screens" },
        .{ "bloom_down", "`bloom`" },
        .{ "copy_depth", "`copy_depth`" },
        .{ "velocity", "how each pixel moves (for `taa`, `motion_blur` and `resolution`)" },
        .{ "layer_change", "where glass and particles changed (for `taa` and `resolution`)" },
        .{ "temporal_gather", "the picture at its full size (`resolution`)" },
        .{ "upscale", "the picture at its full size (`resolution`)" },
    }) |named| {
        const pass, const name = named;
        hitch.pass = .of(pass);
        hitch.pass_grew_ms = 41.3;
        const said = try std.fmt.allocPrint(testing.allocator, "the graphics card took 41.3 ms longer than usual to draw {s}", .{name});
        defer testing.allocator.free(said);
        try expectSaid(said, ask, &hitch);
        try testing.expect(history_words.ours(&hitch));
    }
    // One with as much in it is drawn in no time: the game did not do this.
    hitch.held_up = true;
    hitch.usual_picture_ms = 0.42;
    try expectSaid("the graphics card took that long over a picture that usually takes 0.42 ms", "Nothing in the game: the computer was busy with something else.", &hitch);
    try testing.expect(!history_words.ours(&hitch));
}

test "in a row with its time beside it, a hitch is told in a few words" {
    // What it is most likely to have been, and no more of that than there is room for.
    try expectShort("scenes/level2.json was loaded", &hitchOf(&.{ .{ .kind = .scene, .name = .of("scenes/level2.json") }, .{ .kind = .shader, .count = 14 } }));
    try expectShort("14 shaders were made", &hitchOf(&.{.{ .kind = .shader, .count = 14 }}));
    try expectShort("3 assets were read", &hitchOf(&.{.{ .kind = .asset, .count = 3, .name = .of("assets/noise.png") }}));
    try expectShort("assets/noise.png was read", &hitchOf(&.{.{ .kind = .asset, .count = 1, .name = .of("assets/noise.png") }}));
    try expectShort("1,200 entities were made", &hitchOf(&.{.{ .kind = .spawn, .count = 1200, .name = .of("Bullet") }}));
    try expectShort("Lua cleared 0.7 MB", &hitchOf(&.{.{ .kind = .garbage, .count = 700_000 }}));

    // When nothing did, who took the time.
    var hitch = hitchOf(&.{});
    try expectShort("making the picture", &hitch);
    hitch.system = .scripts;
    try expectShort("the scripts", &hitch);
    hitch.script_path = .of("scripts/boss.lua");
    hitch.script_name = .of("Boss");
    try expectShort("scripts/boss.lua on Boss", &hitch);
    hitch.on_gpu = true;
    try expectShort("the graphics card", &hitch);
    hitch.pass = .of("point_shadow");
    try expectShort("drawing the shadows", &hitch);
    hitch.held_up = true;
    try expectShort("the graphics card, not the game", &hitch);
    hitch.on_gpu = false;
    hitch.others_ms = 80;
    try expectShort("other programs", &hitch);
    hitch = hitchOf(&.{});
    hitch.system_ms = 2;
    try expectShort("nothing in the game", &hitch);
}

test "ten smooth minutes are said to be, with what held them up and what nobody saw" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const smooth = struct {
        fn said(in: std.mem.Allocator, hitches: *const report.Hitches, seen: *const report.Seen) ![]const u8 {
            return history_words.smooth(in, hitches, seen, 16.6);
        }
    }.said;
    try testing.expectEqualStrings("Smooth: no frame in the last 40 seconds took much longer than the rest.", try smooth(arena, &.{ .seconds = 40 }, &.{}));
    // Under it stands a list of them.
    const short: report.Hitch = .{ .frame = 9, .ms = 20, .usual_ms = 7, .cause = "", .next = "" };
    var some: report.Hitches = .{ .seconds = 40, .list = &.{ short, short, short } };
    try testing.expectEqualStrings("Smooth: no frame in the last 40 seconds took long enough to be seen.", try smooth(arena, &some, &.{}));
    var first = short;
    first.at_start = true;
    first.ms = 310;
    for ([_][]const report.Hitch{ &.{first}, &.{ short, first } }, [_][]const u8{
        "Smooth, but for the first frame after Play: no other in the last 40 seconds took much longer than the rest.",
        "Smooth, but for the first frame after Play: no other in the last 40 seconds took long enough to be seen.",
    }) |list, said| try testing.expectEqualStrings(said, try smooth(arena, &.{ .seconds = 40, .list = list }, &.{}));
    try testing.expectEqualStrings("Smooth, but for what else this computer does: that held it up once in the last 40 seconds, for 82.1 ms.", try smooth(arena, &some, &.{ .held_up = 1, .held_up_ms = 82.1 }));
    try testing.expectEqualStrings("Smooth, but for what else this computer does: that held it up 3 times in the last 40 seconds, for up to 82.1 ms.", try smooth(arena, &some, &.{ .held_up = 3, .held_up_ms = 82.1 }));

    // Slow in every frame is not smooth, however alike they are.
    const slow = "Slow in every frame: 190.0 ms is usual, and 60 pictures a second leave 16.6 ms. ";
    try testing.expectEqualStrings(slow ++ "None in the last 40 seconds stood out by much.", try smooth(arena, &.{ .seconds = 40, .usual_ms = 190 }, &.{}));
    try testing.expectEqualStrings(slow ++ "But for the first after Play, none in the last 40 seconds stood out by much.", try smooth(arena, &.{ .seconds = 40, .usual_ms = 190, .list = &.{first} }, &.{}));
    try testing.expectEqualStrings(slow ++ "And what else this computer does held it up once in the last 40 seconds, for 401.0 ms.", try smooth(arena, &.{ .seconds = 40, .usual_ms = 190, .list = &.{short} }, &.{ .held_up = 1, .held_up_ms = 401 }));

    // No number is said to be all of them when some may be forgotten.
    some = .{ .seconds = 600, .list = some.list, .more = true };
    try testing.expectEqualStrings("Smooth, but for what else this computer does: that held it up at least 3 times in the last 10 minutes, for up to 82.1 ms.", try smooth(arena, &some, &.{ .held_up = 3, .held_up_ms = 82.1 }));
    for ([_]u64{ 1, 128 }, [_][]const u8{
        "It stutters: at least once in the last 10 minutes a frame took much longer than the usual 7.0 ms, up to 20.0 ms.",
        "It stutters: at least 128 times in the last 10 minutes a frame took much longer than the usual 7.0 ms, up to 20.0 ms.",
    }) |count, said| try testing.expectEqualStrings(said, try history_words.stutters(arena, &some, count, &short));
}

test "a hitch is told with its frame and how long ago it was" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hitch: report.Hitch = .{ .frame = 5210, .ms = 84.2, .usual_ms = 7, .cause = "a shader was made", .next = "" };
    try testing.expectEqualStrings("Frame 5210 took 84.2 ms where 7.0 is usual: a shader was made.", try history_words.hitchWhat(arena, &hitch));
    for ([_]f64{ 0.4, 12.3, 250 }, [_][]const u8{ "just now", "12 seconds ago", "4 minutes ago" }, [_][]const u8{ "just now", "12 s ago", "4 min ago" }) |seconds, said, short| {
        hitch.seconds_ago = seconds;
        try testing.expectEqualStrings(short, try history_words.agoShort(arena, seconds));
        const expected = try std.fmt.allocPrint(arena, "Frame 5210, {s}, took 84.2 ms where 7.0 is usual: a shader was made.", .{said});
        try testing.expectEqualStrings(expected, try history_words.hitchWhat(arena, &hitch));
    }
}
