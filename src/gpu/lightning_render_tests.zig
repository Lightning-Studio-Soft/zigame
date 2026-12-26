//! **Lightning, drawn** (docs/RENDERING.md → "Lightning"), in pixels on the
//! headless renderer: a strike lights the clouds and the land for a moment, a
//! bolt is a thin bright line down to the ground, and who takes no flashes sees
//! a slow, weak light in its place.
//!
//! A night with a bolt and a yard lit by one are written for a person where
//! `sky_stage_fixture.keep` finds a folder for them.
const std = @import("std");
const headless = @import("headless.zig");
const components = @import("../components/mod.zig");
const lightning = @import("../environment/lightning.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const Stage = stage_fixture.Stage;
const width = stage_fixture.width;
const height = stage_fixture.height;
const brightness = stage_fixture.brightness;
const lookingFrom = stage_fixture.lookingFrom;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Weather = components.Weather;
const seed = 4;

/// A storm that has gone on for `age` ticks, without its rain, whose drops
/// would be other ones.
fn storm(age: u32, rain: f32) Weather {
    return .{
        .kind = .storm,
        .seed = seed,
        .begun = true,
        .heading = .storm,
        .change = 1,
        .now_sky = .{ 1, 0.9, 1, 0.001 },
        .now_fall = .{ rain, 0, 0, 1 },
        .now_wind = .{ 4, 0, 0, 0 },
        .age = age,
    };
}

/// The first bolt that strikes alone and strong.
fn firstBolt() lightning.Strike {
    for (0..200) |turn| {
        const all = lightning.inTurn(seed, 1, @intCast(turn), .{ 0, 0, 0 }, .{});
        if (all.len == 1 and all.items[0].bolt and all.items[0].strength > 0.6) return all.items[0];
    }
    unreachable;
}

const Night = struct {
    stage: Stage,
    strike: lightning.Strike,

    /// A camera so many metres from where it strikes.
    fn init(far: f32) !Night {
        var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = 23 });
        errdefer stage.deinit();
        try stage.cloud(.{ .wind = .{ 0, 0, 0, 0 } });
        try stage.land();
        const strike = firstBolt();
        const place = strike.place;
        stage.view = lookingFrom(.{ place[0], 3, place[2] + far }, .{ place[0], 3 + far * 0.25, place[2] });
        return .{ .stage = stage, .strike = strike };
    }

    /// The picture so many ticks after it began. Caller frees.
    fn at(self: *Night, ticks: i32) ![]u8 {
        const age: u32 = @intCast(@as(i32, @intCast(self.strike.began)) + ticks);
        try self.stage.world.setComponent(self.stage.sky, Weather, storm(age, 0));
        return self.stage.picture();
    }
};

/// Rows over the horizon with a line in them that is brighter than both sides.
fn rowsWithLine(pixels: []const u8) usize {
    var rows: usize = 0;
    for (5..height / 2) |y| {
        var found = false;
        for (width / 4..width * 3 / 4) |x| {
            const here = brightness(pixels, @intCast(x), @intCast(y), 1, 1);
            const left = brightness(pixels, @intCast(x - 7), @intCast(y), 1, 1);
            const right = brightness(pixels, @intCast(x + 7), @intCast(y), 1, 1);
            if (here > left + 12 and here > right + 12) found = true;
        }
        rows += @intFromBool(found);
    }
    return rows;
}

test "lightning: a strike lights the clouds and the land, and is gone in a moment" {
    var night = try Night.init(900);
    defer night.stage.deinit();
    const dark = try night.at(-1);
    defer allocator.free(dark);
    const flash = try night.at(0);
    defer allocator.free(flash);
    const after = try night.at(110);
    defer allocator.free(after);
    try expect(brightness(flash, 0, 0, width, 30) > brightness(dark, 0, 0, width, 30) + 30);
    try expect(brightness(flash, 0, height - 15, width, 15) > brightness(dark, 0, height - 15, width, 15) + 10);
    try expect(stage_fixture.apart(dark, after) < 1.5);
}

test "lightning: a strike lights the land where light bounces, too" {
    var night = try Night.init(900);
    defer night.stage.deinit();
    night.stage.renderer.bounced.rounds = 4;
    night.stage.world.getComponentMut(night.stage.sky, components.Environment).?.bounced_light = .low;
    const dark = try night.at(-1);
    defer allocator.free(dark);
    const flash = try night.at(0);
    defer allocator.free(flash);
    try expect(brightness(flash, 0, height - 15, width, 15) > brightness(dark, 0, height - 15, width, 15) + 10);
}

test "lightning: a bolt is a line from the clouds to the ground" {
    var night = try Night.init(260);
    defer night.stage.deinit();
    const dark = try night.at(-1);
    defer allocator.free(dark);
    const flash = try night.at(0);
    defer allocator.free(flash);
    try expect(rowsWithLine(dark) <= 2);
    try expect(rowsWithLine(flash) >= 10);
}

test "lightning: who takes no flashes sees it grow slowly and stay weak" {
    var night = try Night.init(900);
    defer night.stage.deinit();
    const dark = try night.at(-1);
    defer allocator.free(dark);
    const flash = try night.at(0);
    defer allocator.free(flash);
    night.stage.world.viewer.flash = 0;
    const begun = try night.at(2);
    defer allocator.free(begun);
    const most = try night.at(36);
    defer allocator.free(most);
    const sky = [_]f64{ brightness(dark, 0, 0, width, 30), brightness(begun, 0, 0, width, 30), brightness(most, 0, 0, width, 30), brightness(flash, 0, 0, width, 30) };
    try expect(sky[1] < sky[0] + 8);
    try expect(sky[2] > sky[1] + 5);
    try expect(sky[3] > sky[2] + 15);
}

test "lightning: large pictures for a person to judge" {
    var night = try Night.init(1400);
    defer night.stage.deinit();
    try night.stage.world.setComponent(night.stage.sky, Weather, storm(night.strike.began, 1));
    const pixels = try headless.renderToPixelsWithSettings(allocator, &night.stage.renderer, night.stage.device.instance, &night.stage.world, night.stage.view.camera(), 1280, 720, 3, null, night.stage.settings);
    defer allocator.free(pixels);
    try stage_fixture.keep("storm-bolt.png", 1280, 720, pixels);
    try stage_fixture.yard("yard-lightning.png", 23, storm(night.strike.began, 1));
}
