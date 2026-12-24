//! Tests for `Music`: the fade in, the crossfade and the fade out, all as
//! numbers with no audio device anywhere near them.
const std = @import("std");
const music_mod = @import("music.zig");
const support = @import("behaviour_test_support.zig");
const math = @import("../math/vec.zig");

const Music = music_mod.Music;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn playing(track: []const u8, fade_in: f32, fade_out: f32) Music {
    var music = Music{ .fade_in = fade_in, .fade_out = fade_out };
    @memcpy(music.track[0..track.len], track);
    music.track_len = @intCast(track.len);
    return music;
}

/// Run `seconds` of fades on a bare component (no world needed).
fn advance(music: *Music, seconds: f32) void {
    var left: usize = @intFromFloat(@round(seconds / support.dt));
    while (left > 0) : (left -= 1) music_mod.step(music, support.dt);
}

test "it comes up over fade_in and stops at one" {
    var music = playing("assets/theme.ogg", 2, 1);
    advance(&music, 0.5);
    try expect(music.gain > 0.2 and music.gain < 0.3);
    advance(&music, 1.0);
    try expect(music.gain > 0.7 and music.gain < 0.8);
    advance(&music, 1.0);
    try expectEqual(@as(f32, 1), music.gain);
    try expectEqualStrings("assets/theme.ogg", music.getActive());
}

test "a new track crossfades: the old one is still audible under it" {
    var music = playing("assets/theme.ogg", 1, 1);
    advance(&music, 1.5);
    try expectEqual(@as(f32, 1), music.gain);

    const boss = "assets/boss.ogg";
    @memcpy(music.track[0..boss.len], boss);
    music.track_len = boss.len;
    advance(&music, 0.25);
    try expect(music.gain > 0.2 and music.gain < 0.3);
    try expect(music.previous_gain > 0.7);
    try expectEqualStrings("assets/boss.ogg", music.getActive());
    try expectEqualStrings("assets/theme.ogg", music.getPrevious());

    advance(&music, 1.0);
    try expectEqual(@as(f32, 1), music.gain);
    try expectEqual(@as(f32, 0), music.previous_gain);
    try expectEqualStrings("", music.getPrevious());
}

test "playing off fades out rather than cutting" {
    var music = playing("assets/theme.ogg", 0.5, 1);
    advance(&music, 1.0);
    try expectEqual(@as(f32, 1), music.gain);

    music.playing = false;
    advance(&music, 0.5);
    try expect(music.gain > 0.4 and music.gain < 0.6);
    advance(&music, 0.6);
    try expectEqual(@as(f32, 0), music.gain);
    // Silence forgets the track, so turning it back on fades in from the start.
    try expectEqualStrings("", music.getActive());
    music.playing = true;
    advance(&music, 0.1);
    try expect(music.gain > 0 and music.gain < 0.3);
}

test "a fade of zero snaps, which is what no fade means" {
    var music = playing("assets/theme.ogg", 0, 0);
    advance(&music, 0.02);
    try expectEqual(@as(f32, 1), music.gain);
    music.playing = false;
    advance(&music, 0.02);
    try expectEqual(@as(f32, 0), music.gain);
}

test "volume multiplies the fade, and the bus is a name" {
    var music = playing("assets/theme.ogg", 0, 0);
    music.volume = 0.5;
    advance(&music, 0.02);
    try expectEqual(@as(f32, 0.5), music.activeVolume());
    try expectEqualStrings("music", music.getBus());
}

test "the game's music goes quiet under a time line's and comes back where it was" {
    var music = playing("assets/theme.ogg", 0, 1);
    advance(&music, 0.1);
    try expectEqual(@as(f32, 1), music.activeVolume());
    // Asked again every step, as a time line does while its own music is on.
    for (0..90) |_| {
        music.quiet_steps = 2;
        music_mod.step(&music, support.dt);
    }
    try expectEqual(@as(f32, 0), music.activeVolume());
    // The track itself plays on, unheard: it does not start again after.
    try expectEqual(@as(f32, 1), music.gain);
    try expectEqualStrings("assets/theme.ogg", music.getActive());
    advance(&music, 0.5);
    try expect(music.activeVolume() > 0.4 and music.activeVolume() < 0.6);
    advance(&music, 0.6);
    try expectEqual(@as(f32, 1), music.activeVolume());
}

test "a track set in code is cut to the room there is" {
    var music = Music{};
    music.setTrack("assets/sounds/quiet.ogg");
    try expectEqualStrings("assets/sounds/quiet.ogg", music.getTrack());
    const long: [music_mod.max_track_len + 40]u8 = @splat('a');
    music.setTrack(&long);
    try expectEqual(music_mod.max_track_len, music.getTrack().len);
}

test "an empty track never plays anything" {
    var music = Music{ .fade_in = 0.1 };
    advance(&music, 1.0);
    try expectEqual(@as(f32, 0), music.gain);
    try expectEqualStrings("", music.getActive());
}

test "it fades in the world too, through the behaviour phase" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const game = try fixture.spawnAt("Game", math.vec3(0, 0, 0));
    try fixture.world.setComponent(game, Music, playing("assets/theme.ogg", 1, 1));

    fixture.runSeconds(0.5);
    const gain = fixture.world.getComponent(game, Music).?.gain;
    try expect(gain > 0.45 and gain < 0.55);
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 7), music_mod.fields.len);
    for (music_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(music_mod.meta.field("gain") == null);
    try expect(music_mod.meta.field("previous") == null);
    try expect(music_mod.meta.field("active") == null);
}
