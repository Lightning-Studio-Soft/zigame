const std = @import("std");
const QualityHold = @import("quality_hold.zig").QualityHold;
const ScaleHold = @import("scale_hold.zig").ScaleHold;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const full_hd = QualityHold.Request{
    .world = 1,
    .width = 1920,
    .height = 1080,
    .scale = .{ .frame_rate = 60, .least = 0.33, .most = 1, .start = 1 },
};

fn frames(trial: *QualityHold, hold: *ScaleHold, ms: f32, count: usize) void {
    for (0..count) |_| trial.heardOf(hold, ms, hold.number);
}

test "picture quality: fast frames keep the authored lighting through spikes, invalid and stale timings" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |bad| frames(&trial, &hold, bad, 12);
    for (0..12) |_| trial.heardOf(&hold, 300, hold.number -% 1);
    try equal(0, trial.count);
    frames(&trial, &hold, 900, 2);
    frames(&trial, &hold, 5, 7);
    try expect(trial.fixed);
    try equal(.standard, trial.level);
    try equal(1, hold.scale);
}

test "picture quality: measure each cheaper picture anew and never alternate at the boundary" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    const first = hold.number;
    frames(&trial, &hold, 16.5, 9);
    try equal(.balanced, trial.level);
    for (0..10) |_| trial.heardOf(&hold, 100, first);
    try equal(0, trial.count);
    frames(&trial, &hold, 9.5, 9);
    try expect(trial.fixed);
    try equal(1, hold.scale);
    for (0..30) |_| {
        frames(&trial, &hold, 18, 30);
        frames(&trial, &hold, 5, 120);
        try equal(.balanced, trial.level);
    }
}

test "picture quality: entering a close view freezes both trials and size, even with replies in flight" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    frames(&trial, &hold, 20, 8);
    const first = hold.number;
    trial.begin(&hold, full_hd, false);
    frames(&trial, &hold, 90, 120);
    try equal(.standard, trial.level);
    try equal(1, hold.scale);
    trial.begin(&hold, full_hd, true);
    trial.heardOf(&hold, 20, first);
    try equal(.standard, trial.level);
    frames(&trial, &hold, 20, 10);
    try equal(.low, trial.level);
    frames(&trial, &hold, 17, 12);
    try expect(hold.scale < 1);
    trial.begin(&hold, full_hd, false);
    const when_closed = hold.scale;
    frames(&trial, &hold, 100, 120);
    frames(&trial, &hold, 1, 180);
    var resized = full_hd;
    resized.width *= 2;
    trial.begin(&hold, resized, false);
    try equal(when_closed, hold.scale);
    try equal(.low, trial.level);
    trial.begin(&hold, resized, true);
    try equal(.standard, trial.level);
    try equal(1, hold.scale);
}

test "picture quality: the title's choice holds through scene loads and a resize until the next open scene" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    frames(&trial, &hold, 24, 60);
    const level = trial.level;
    const scale = hold.scale;
    const mark = hold.number;
    try equal(.low, level);
    try expect(scale < 1);

    var scene = full_hd;
    for (2..5) |world| {
        scene.world = world;
        trial.begin(&hold, scene, false);
        try equal(level, trial.level);
        try equal(scale, hold.scale);
        scene.width += 80;
        trial.begin(&hold, scene, false);
        frames(&trial, &hold, 200, 60);
        try equal(level, trial.level);
        try equal(scale, hold.scale);
    }

    // Load the title again at its original size. Only the world differs.
    scene = full_hd;
    scene.world = 5;
    trial.begin(&hold, scene, true);
    try equal(.standard, trial.level);
    try equal(full_hd.scale.start, hold.scale);
    trial.heardOf(&hold, 200, mark);
    try equal(0, trial.count);
    frames(&trial, &hold, 5, 9);
    try expect(trial.fixed);
    try equal(.standard, trial.level);
}

test "picture quality: a gate that is open for a moment in the next scene changes nothing" {
    for ([_]usize{ 1, 8, 20 }) |open_frames| {
        var trial: QualityHold = .{};
        var hold: ScaleHold = .{};
        var scene = full_hd;
        trial.begin(&hold, scene, true);
        frames(&trial, &hold, 24, 60);
        const level = trial.level;
        const scale = hold.scale;
        try expect(trial.fixed and level != .standard and scale < 1);

        // The file of the next scene has the variable on. Its script shuts it.
        scene.world += 1;
        trial.begin(&hold, scene, true);
        frames(&trial, &hold, 24, open_frames);
        const late = hold.number;
        trial.begin(&hold, scene, false);
        try equal(level, trial.level);
        try equal(scale, hold.scale);
        trial.heardOf(&hold, 200, late);
        try equal(scale, hold.scale);

        // The next view that stays open is measured afresh.
        trial.begin(&hold, scene, true);
        try equal(.standard, trial.level);
        try equal(full_hd.scale.start, hold.scale);
    }
}

test "picture quality: five slow startup frames followed by a fast view keep Standard" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    frames(&trial, &hold, 30, 5);
    frames(&trial, &hold, 5, 4);
    try expect(!trial.fixed);
    try equal(.standard, trial.level);
    frames(&trial, &hold, 5, 2);
    try expect(trial.fixed);
    try equal(.standard, trial.level);
    try equal(1, hold.scale);
}

test "picture quality: a very slow device goes straight to the smallest picture and thirty, then measures a new window afresh" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    frames(&trial, &hold, 210, 3);
    try equal(.minimum, trial.level);
    try equal(full_hd.scale.least, hold.scale);
    try equal(30, hold.asked.frame_rate);
    const old = hold.number;
    var next = full_hd;
    next.width = 1280;
    next.height = 720;
    trial.begin(&hold, next, true);
    try expect(hold.number != old);
    try equal(.standard, trial.level);
    try equal(60, hold.asked.frame_rate);
    frames(&trial, &hold, 34, 27);
    try equal(.minimum, trial.level);
    next.world += 1;
    next.scale.frame_rate = 24;
    next.scale.least = 0.5;
    trial.begin(&hold, next, true);
    frames(&trial, &hold, 300, 3);
    try equal(24, hold.asked.frame_rate);
    try equal(0.5, hold.scale);
}

test "picture quality: light that is on its way makes no level final, and a gate that shuts meanwhile waits for it" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    const takes = struct {
        fn of(quality: *const QualityHold, size: *const ScaleHold, light: f32) f32 {
            const picture: f32 = switch (quality.level) {
                .standard => 30,
                .balanced => 27,
                .low => 20,
                else => 12,
            };
            return picture * size.scale * size.scale + light;
        }
    }.of;
    // Too slow without the light is too slow. Low would do, so the size follows.
    for (0..60) |_| {
        trial.lack(&hold, true);
        frames(&trial, &hold, takes(&trial, &hold, 0), 1);
    }
    try equal(.low, trial.level);
    try expect(!trial.fixed and hold.scale < 0.9);
    // The title ends. What its choice lacks is measured in the game.
    for (0..60) |_| {
        trial.begin(&hold, full_hd, false);
        trial.lack(&hold, true);
        frames(&trial, &hold, takes(&trial, &hold, 0), 1);
    }
    try expect(!trial.fixed and !trial.frozen);
    trial.lack(&hold, false);
    try equal(1, hold.scale);
    for (0..240) |_| {
        trial.begin(&hold, full_hd, false);
        frames(&trial, &hold, takes(&trial, &hold, 5), 1);
    }
    try equal(.low, trial.level);
    try expect(trial.fixed and trial.frozen);
    try expect(takes(&trial, &hold, 5) < 1000.0 / 60.0);
    const chosen = hold.scale;
    for (0..240) |_| {
        trial.begin(&hold, full_hd, false);
        frames(&trial, &hold, 90, 1);
    }
    try equal(chosen, hold.scale);

    // With the gate shut from the start there is nothing to finish.
    trial = .{};
    hold = .{};
    for (0..60) |_| {
        trial.begin(&hold, full_hd, false);
        trial.lack(&hold, true);
        frames(&trial, &hold, 40, 1);
    }
    try expect(trial.frozen and !trial.fixed);
    try equal(.standard, trial.level);
    try equal(1, hold.scale);
}

test "picture quality: a scene whose gate is open for a frame ends no choice that waits for the light" {
    var trial: QualityHold = .{};
    var hold: ScaleHold = .{};
    trial.begin(&hold, full_hd, true);
    trial.lack(&hold, true);
    frames(&trial, &hold, 10, 20);
    // The light is here, and too dear.
    trial.lack(&hold, false);
    frames(&trial, &hold, 30, 9);
    try equal(.balanced, trial.level);
    // The game's scene is drawn once before its script shuts the gate.
    var next = full_hd;
    next.world = 2;
    trial.begin(&hold, next, true);
    for (0..600) |_| {
        trial.begin(&hold, next, false);
        frames(&trial, &hold, 26 * hold.scale * hold.scale, 1);
    }
    try expect(trial.fixed and trial.frozen and trial.level != .standard);
    try expect(26 * hold.scale * hold.scale < 1000.0 / 60.0);

    // The same scene comes when the level is chosen, and its size is not yet.
    trial = .{};
    hold = .{};
    trial.begin(&hold, full_hd, true);
    trial.lack(&hold, true);
    trial.lack(&hold, false);
    while (!trial.fixed) frames(&trial, &hold, if (trial.level == .low) 26 else 60, 1);
    try expect(trial.late and trial.level == .low);
    trial.begin(&hold, next, true);
    for (0..600) |_| {
        trial.begin(&hold, next, false);
        frames(&trial, &hold, 26 * hold.scale * hold.scale, 1);
    }
    try expect(trial.fixed and trial.frozen and trial.level == .low);
    try expect(26 * hold.scale * hold.scale < 1000.0 / 60.0);
}

test "picture quality: a very slow device chosen without the light measures its size with it" {
    // Also when the game's scene is loaded in between, and drawn once before its script shuts the gate.
    for ([_]bool{ false, true }) |loads| {
        var trial: QualityHold = .{};
        var hold: ScaleHold = .{};
        var request = full_hd;
        trial.begin(&hold, request, true);
        trial.lack(&hold, true);
        frames(&trial, &hold, 120, 3);
        try equal(.minimum, trial.level);
        // There is time for the largest picture as long as nothing bounces.
        for (0..30 * 30) |_| {
            trial.lack(&hold, true);
            frames(&trial, &hold, 18 * hold.scale * hold.scale, 1);
        }
        try equal(1, hold.scale);
        if (loads) {
            request.world = 2;
            trial.begin(&hold, request, true);
            trial.lack(&hold, true);
        }
        for (0..30) |_| {
            trial.begin(&hold, request, false);
            try expect(!trial.frozen);
            trial.lack(&hold, true);
            frames(&trial, &hold, 18 * hold.scale * hold.scale, 1);
        }
        trial.lack(&hold, false);
        for (0..240) |_| {
            trial.begin(&hold, request, false);
            frames(&trial, &hold, 18 * hold.scale * hold.scale + 20, 1);
        }
        try expect(trial.fixed and trial.frozen and trial.level == .minimum and hold.scale < 1);
        try expect(18 * hold.scale * hold.scale + 20 < 1000.0 / 30.0);
    }
}

test "picture quality: a level caps the light that bounces and never turns it off" {
    const Quality = @import("../project/rendering_settings.zig").Resolution.Quality;
    const Light = @import("../components/mod.zig").EnvironmentBouncedLight;
    for (std.enums.values(Quality)) |level| {
        const most: Light = switch (level) {
            .project, .auto, .standard => .high,
            .balanced => .medium,
            .low, .minimum => .low,
        };
        for (std.enums.values(Light)) |asked| {
            try equal(if (@backingInt(asked) > @backingInt(most)) most else asked, level.bounces(asked));
        }
    }
}
