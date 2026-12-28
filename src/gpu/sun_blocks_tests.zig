//! The blocks of the sun's map without a GPU (`gpu/sun_blocks.zig`): which of
//! them a change of the map reaches, and that five levels made one from the
//! other each know as far as they say.
const std = @import("std");
const sun_blocks = @import("sun_blocks.zig");
const constants = @import("constants.zig");

const block = sun_blocks.block;
const reaches = sun_blocks.reaches;
const SunBlocks = sun_blocks.SunBlocks;
const Region = @import("shadow_keep.zig").Region;

/// Whether what block `at` of a level knows, `reach` texels on both sides of
/// its own, holds a texel of `[from, to)` on a line that goes round after `side`.
fn knows(at: i32, reach: i32, from: i32, to: i32, side: i32) bool {
    var texel = from;
    while (texel < to) : (texel += 1) {
        const beside = @mod(texel - (at * block - reach), side);
        if (beside < block + 2 * reach) return true;
    }
    return false;
}

test "a change of the sun's map is made again in every block that knows of it" {
    const side: i32 = 512;
    var random = std.Random.DefaultPrng.init(7);
    const dice = random.random();
    for (0..400) |_| {
        const from = dice.intRangeAtMost(i32, -1200, 1200);
        const long = dice.intRangeAtMost(i32, 1, if (dice.boolean()) 12 else side);
        for (reaches, 0..) |reach, level| {
            const part = sun_blocks.touched(.{ .x0 = from, .y0 = 0, .x1 = from + long, .y1 = 1 }, level, side / block);
            try std.testing.expect(part.x1 > part.x0 and part.x1 - part.x0 <= side / block);
            var made: [side / block]bool = @splat(false);
            var at = part.x0;
            while (at < part.x1) : (at += 1) made[@intCast(@mod(at, side / block))] = true;
            var needed: usize = 0;
            for (made, 0..) |is, index| {
                const wanted = knows(@intCast(index), reach, from, from + long, side);
                needed += @intFromBool(wanted);
                if (wanted) try std.testing.expect(is);
            }
            // And no more of them than that.
            var count: usize = 0;
            for (made) |is| count += @intFromBool(is);
            try std.testing.expectEqual(needed, count);
        }
    }
}

test "each level of the blocks knows all as far as it says and nothing past it" {
    const side = 512;
    const across = side / block;
    var random = std.Random.DefaultPrng.init(11);
    const dice = random.random();
    for (0..40) |_| {
        // One texel is nearer than all the others.
        const nearest = dice.uintLessThan(usize, side);
        var levels: [reaches.len][across]bool = undefined;
        for (&levels, reaches, 0..) |*level, reach, number| for (level, 0..) |*has, at| {
            const beside = sun_blocks.aparts[number];
            has.* = if (number == 0)
                knows(@intCast(at), reach, @intCast(nearest), @intCast(nearest + 1), side)
            else for (if (number == 1) &[_]i32{ -1, 0, 1 } else &[_]i32{ -1, 1 }) |way| {
                const there = @mod(@as(i32, @intCast(at)) + way * @as(i32, @intCast(beside)), across);
                if (levels[number - 1][@intCast(there)]) break true;
            } else false;
            try std.testing.expectEqual(knows(@intCast(at), reach, @intCast(nearest), @intCast(nearest + 1), side), has.*);
        };
    }
}

test "the blocks lie behind the clusters, a layer after the other" {
    var blocks = SunBlocks.init(null, null);
    try std.testing.expectEqual(@as(u64, 0), blocks.bytes());
    try std.testing.expectEqual(@as(f32, 0), blocks.firstOf(0));
    blocks.used = @splat(true);
    try std.testing.expect(blocks.resize(2048, 3, false));
    try std.testing.expect(!blocks.resize(2048, 3, false));
    try std.testing.expectEqual(@as(u64, 256 * 256 * 5 * 8 * 3), blocks.bytes());
    // Nobody asks yet.
    try std.testing.expectEqual(@as(f32, 0), blocks.firstOf(0));
    blocks.asked = true;
    try std.testing.expectEqual(@as(f32, constants.TOTAL_CLUSTERS), blocks.firstOf(0));
    try std.testing.expectEqual(@as(f32, constants.TOTAL_CLUSTERS + 2 * 5 * 256 * 256), blocks.firstOf(2));
    try std.testing.expectEqual(@as(f32, 0), blocks.firstOf(3));
    // Bounds are three numbers where depths are two.
    try std.testing.expect(blocks.resize(2048, 3, true));
    try std.testing.expectEqual(@as(u64, 256 * 256 * 5 * 12 * 3), blocks.bytes());
    try std.testing.expectEqual(@as(f32, constants.TOTAL_CLUSTERS + 3 * 5 * 256 * 256), blocks.firstOf(2));
    // The largest there is: 60 MB, its numbers are whole as floats, and a browser
    // binds it with the clusters in front.
    try std.testing.expect(blocks.resize(4096, 4, true));
    try std.testing.expect(blocks.firstOf(3) + 5 * 512 * 512 * 3 / 2 < 1 << 24);
    try std.testing.expectEqual(@as(u64, 60 << 20), blocks.bytes());
    try std.testing.expect(constants.TOTAL_CLUSTERS * 8 + blocks.bytes() <= 128 << 20);
    // No soft sun, no room.
    try std.testing.expect(blocks.resize(0, 3, true));
    try std.testing.expectEqual(@as(u64, 0), blocks.bytes());
}

test "the clusters' numbers end where a bind group may begin" {
    // The blocks are bound from there on, and WebGPU binds from whole 256 bytes.
    try std.testing.expectEqual(@as(u32, 0), constants.TOTAL_CLUSTERS * 8 % 256);
}

test "picture quality: the sun's blocker tap wraps at most once, including the last corner" {
    const pbr = @embedFile("../shaders/pbr.wgsl");
    try std.testing.expect(std.mem.indexOf(u8, pbr, "select(wrapped, wrapped - side, wrapped >= vec2<i32>(side))") != null);
    for ([_]u32{ 1, 27, 1024, 2048, 4096 }) |side| {
        // All possible sums of a clamped tap and a corner in [0, side).
        for (0..2 * side - 1) |sum| {
            const wrapped = if (sum >= side) sum - side else sum;
            try std.testing.expectEqual(sum % side, wrapped);
        }
    }
}

test "the lit shader picks the levels by the reaches they have" {
    const pbr = @embedFile("../shaders/pbr.wgsl");
    for ([_][]const u8{ pbr, @embedFile("../shaders/sun_meets.wgsl") }, [_][]const u8{ "reach", "far" }) |shader, name| {
        var buffer: [128]u8 = undefined;
        const picked = try std.fmt.bufPrint(&buffer, "i32({0s} > {1d}.0) + i32({0s} > {2d}.0) + i32({0s} > {3d}.0) + i32({0s} > {4d}.0)", .{ name, reaches[0], reaches[1], reaches[2], reaches[3] });
        try std.testing.expect(std.mem.indexOf(u8, shader, picked) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, pbr, std.fmt.comptimePrint("const SUN_BLOCK: i32 = {d};", .{block})) != null);
    // The widest search, and the texel a read beside it takes, are known.
    try std.testing.expect(std.mem.indexOf(u8, pbr, "const PCSS_MAX_TEXELS: f32 = 64.0;") != null);
    try std.testing.expect(reaches[4] >= 64 + 1);
}

const none: [constants.MAX_SUN_CASCADES]Region = @splat(.none);

/// Blocks a whole layer has.
fn wholeLayer(side: u64) u64 {
    return side / block * (side / block) * reaches.len;
}

/// The blocks of a map without a card: a frame plans them, and what it says is made.
const Frames = struct {
    blocks: SunBlocks,
    /// Blocks made in the last frame, and in all.
    made: u64 = 0,
    sum: u64 = 0,

    fn init(side: u32, layers: u32, worth: u64) !Frames {
        var out = Frames{ .blocks = .init(null, null) };
        try std.testing.expect(out.blocks.resize(side, layers, false));
        out.blocks.asked = true;
        out.blocks.worth = worth;
        return out;
    }

    fn next(self: *Frames, drawn: ?*const [constants.MAX_SUN_CASCADES]Region, pixels: u64) void {
        self.blocks.plan(drawn, pixels);
        self.made = 0;
        for (self.blocks.used, &self.blocks.work, &self.blocks.stale) |used, *work, *stale| {
            if (used) stale.* = false;
            self.made += blocksOf(work, self.blocks.side);
        }
        self.sum += self.made;
    }

    fn having(self: *const Frames) usize {
        return std.mem.count(bool, &self.blocks.used, &.{true});
    }
};

/// How many blocks a frame's work is, over all levels.
fn blocksOf(work: *const Region, side: u32) u64 {
    var sum: u64 = 0;
    for (work.slice()) |rect| for (0..reaches.len) |level| {
        sum += sun_blocks.touched(rect, level, @intCast(side / block)).area();
    };
    return sum;
}

test "a map whose blocks cost more than the picture saves does without, and has them all once it stands" {
    const layer = wholeLayer(2048);
    var frames = try Frames.init(2048, 3, 1);
    // Every map is drawn whole in every frame, and the picture is worth two of the three.
    for (0..10) |_| {
        frames.next(null, layer * 2);
        try std.testing.expectEqual(0, frames.having());
        try std.testing.expectEqual(0, frames.made);
    }
    for (0..3) |index| try std.testing.expectEqual(@as(f32, 0), frames.blocks.firstOf(index));

    // Nothing is drawn any more, and before long all three are made, in one frame.
    var waited: u32 = 0;
    while (frames.having() == 0) : (waited += 1) {
        try std.testing.expect(waited < 10);
        frames.next(&none, layer * 2);
    }
    try std.testing.expectEqual(3, frames.having());
    try std.testing.expect(frames.blocks.firstOf(0) > 0 and frames.blocks.firstOf(2) > 0);
    try std.testing.expectEqual(layer * 3, frames.made);
    // What is there costs nothing more, however small the picture gets.
    frames.next(&none, 1);
    try std.testing.expectEqual(3, frames.having());
    try std.testing.expectEqual(0, frames.made);
    // Something small moves in one: that much is made, and the others are left alone.
    var drawn = none;
    drawn[1].add(.{ .x0 = 100, .y0 = 100, .x1 = 140, .y1 = 140 });
    frames.next(&drawn, layer);
    try std.testing.expectEqual(3, frames.having());
    try std.testing.expectEqual(@as(u64, 40 * 40), frames.blocks.work[1].area());
    try std.testing.expect(frames.blocks.work[0].isEmpty() and frames.blocks.work[2].isEmpty());
}

test "under a sun that turns all layers have their blocks, or none is made" {
    const side = 4096;
    // Every how many frames each layer is drawn, and from which on: in a furnished room, and in a wide field of
    // cubes. The far ones are drawn less often, and in the room next to no pixel lies in them.
    const Turns = struct { every: [4]usize, from: [4]usize };
    const room = Turns{ .every = .{ 1, 1, 2, 3 }, .from = .{ 0, 0, 0, 0 } };
    const field = Turns{ .every = .{ 2, 3, 4, 8 }, .from = .{ 0, 2, 3, 5 } };
    for ([_]struct { turns: *const Turns, pixels: u64, having: usize }{
        .{ .turns = &room, .pixels = 640 * 360, .having = 0 },
        .{ .turns = &room, .pixels = 1280 * 720, .having = 0 },
        .{ .turns = &room, .pixels = 1920 * 1080, .having = 4 },
        .{ .turns = &field, .pixels = 640 * 360, .having = 0 },
        .{ .turns = &field, .pixels = 1280 * 720, .having = 4 },
        .{ .turns = &field, .pixels = 1920 * 1080, .having = 4 },
    }, 0..) |case, index| {
        var frames = try Frames.init(side, 4, sun_blocks.blocks_a_pixel);
        for (0..1200) |frame| {
            var drawn = none;
            for (case.turns.every, case.turns.from, drawn[0..4]) |every, from, *region| {
                if (frame == 0 or frame % every == from) region.add(.{ .x0 = 0, .y0 = 0, .x1 = side, .y1 = side });
            }
            frames.next(&drawn, case.pixels);
            // Not once in a while either: that would be a jerk every few seconds.
            if (frame < 60 and case.having > 0) continue;
            std.testing.expectEqual(case.having, frames.having()) catch |err| {
                std.debug.print("[sun blocks] case {d}, frame {d}: blocks in {any}, {d} made\n", .{ index, frame, frames.blocks.used, frames.made });
                return err;
            };
            if (case.having == 0) try std.testing.expectEqual(0, frames.made);
        }
    }
}

test "blocks made under a sun that turns are not thrown away again by its next turn" {
    // Which layers a sun draws, over and over, that goes round in 3.9 minutes, 30 frames a second: 2 whole layers a
    // frame, where 1600x900 is worth 3.3. What it takes to make all four must not fall into step with it.
    const side = 4096;
    const beat = [_][4]bool{
        .{ true, false, false, false },
        .{ true, true, true, true },
        .{ true, false, false, false },
        .{ true, true, false, false },
        .{ true, false, true, false },
        .{ true, true, false, false },
    };
    for (0..beat.len) |start| {
        var frames = try Frames.init(side, 4, sun_blocks.blocks_a_pixel);
        var had: usize = 0;
        var bought: u32 = 0;
        for (0..1200) |frame| {
            var drawn = none;
            for (beat[(start + frame) % beat.len], drawn[0..4]) |is, *region| {
                if (is) region.add(.{ .x0 = 0, .y0 = 0, .x1 = side, .y1 = side });
            }
            frames.next(&drawn, 1600 * 900);
            if (frames.having() > had) bought += 1;
            had = frames.having();
            if (frame >= 60) try std.testing.expectEqual(4, had);
        }
        std.testing.expectEqual(1, bought) catch |err| {
            std.debug.print("[sun blocks] from frame {d} of the beat on: made anew {d} times\n", .{ start, bought });
            return err;
        };
    }
}

test "what stands still in the sun's map keeps its blocks, whatever moves near the camera" {
    const side = 4096;
    for ([_]u64{ 640 * 360, 1280 * 720, 1920 * 1080 }) |pixels| {
        // The sun stands, a camera walks and a few things move beside it. Each layer pays for its own.
        var frames = try Frames.init(side, 4, sun_blocks.blocks_a_pixel);
        for (0..240) |frame| {
            var drawn = none;
            const at: i32 = @intCast(frame * 8 % 3000);
            drawn[0].add(.{ .x0 = at, .y0 = 0, .x1 = at + 8, .y1 = side });
            for ([_]i32{ 500, 1500, 2500 }) |down| drawn[0].add(.{ .x0 = at, .y0 = down, .x1 = at + 200, .y1 = down + 300 });
            if (frame % 4 == 0) drawn[1].add(.{ .x0 = 0, .y0 = at, .x1 = side, .y1 = at + 8 });
            frames.next(&drawn, pixels);
            if (frame < 45) continue;
            try std.testing.expectEqual(4, frames.having());
            // Only what was drawn, and nothing of the far ones.
            try std.testing.expectEqual(blocksOf(&drawn[0], side) + blocksOf(&drawn[1], side), frames.made);
        }

        // More moves near the camera than its share of a small picture is worth: that layer does without, and the
        // others go on having theirs, also after a cut.
        for (0..240) |frame| {
            var drawn = none;
            for ([_]i32{ 0, 2000 }) |at| drawn[0].add(.{ .x0 = at, .y0 = at, .x1 = at + 1800, .y1 = at + 1800 });
            for (drawn[1..4]) |*region| region.add(.{ .x0 = 0, .y0 = 64, .x1 = side, .y1 = 72 });
            if (frame == 100 or frame == 101) drawn = @splat(.of(.square(side)));
            frames.next(&drawn, pixels);
            if (frame < 45 or frame >= 100 and frame < 145) continue;
            try std.testing.expectEqualSlices(bool, &.{ true, true, true }, frames.blocks.used[1..4]);
            try std.testing.expectEqual(pixels > 640 * 360, frames.blocks.used[0]);
            var made: u64 = 0;
            for (frames.blocks.used, &drawn) |used, *region| made += if (used) blocksOf(region, side) else 0;
            try std.testing.expectEqual(made, frames.made);
        }

        // All that is near changes in every frame, as under a sun that turns: the others keep theirs.
        var drawn = none;
        drawn[0].add(.{ .x0 = 0, .y0 = 0, .x1 = side, .y1 = side });
        for (0..240) |frame| {
            frames.next(&drawn, pixels);
            try std.testing.expectEqualSlices(bool, &.{ true, true, true }, frames.blocks.used[1..4]);
            if (frame > 0) try std.testing.expectEqual(if (frames.blocks.used[0]) wholeLayer(side) else 0, frames.made);
        }
        try std.testing.expectEqual(pixels > 640 * 360, frames.blocks.used[0]);
    }
}

test "a frame that ends before it is drawn leaves the blocks as good as none" {
    var blocks = SunBlocks.init(null, null);
    try std.testing.expect(blocks.resize(1024, 1, false));
    blocks.asked = true;
    blocks.stale = @splat(false);
    var drawn = none;
    drawn[0].add(.{ .x0 = 0, .y0 = 0, .x1 = 8, .y1 = 8 });
    blocks.plan(&drawn, 1 << 20);
    // No pass was recorded after it, so the next frame makes the whole layer.
    blocks.plan(&none, 1 << 20);
    try std.testing.expectEqual(@as(u64, 1024 * 1024), blocks.work[0].area());
}

test "the blocks never cost more than the picture saves by them, whatever is drawn and how often" {
    const side = 4096;
    for ([_]u32{ 1, 3, 4 }) |layers| for ([_]u64{ 640 * 360, 800 * 600, 1280 * 720, 1920 * 1080 }) |pixels| {
        const worth = pixels * sun_blocks.blocks_a_pixel / layers * layers;
        // How wide a square of each layer is drawn, in the first `frames` of every `of`: a small thing that moves, a
        // strip in every second frame, as by a camera that runs in a picture faster than the game's steps, and all of it.
        for ([_]i32{ 900, 1600, 2400, side }) |wide| for ([_]struct { frames: usize, of: usize }{
            .{ .frames = 1, .of = 1 },
            .{ .frames = 1, .of = 2 },
            .{ .frames = 1, .of = 3 },
            .{ .frames = 2, .of = 4 },
            .{ .frames = 1, .of = 10 },
            .{ .frames = 10, .of = 20 },
        }) |beat| {
            var frames = try Frames.init(side, layers, sun_blocks.blocks_a_pixel);
            var drawn = none;
            for (drawn[0..layers]) |*region| region.add(.{ .x0 = 0, .y0 = 0, .x1 = wide, .y1 = wide });
            // What the frames in which every pixel had them saved, and an eighth for the others: made for a rest
            // that turned out short.
            var paid: u64 = 0;
            for (0..1200) |frame| {
                frames.next(if (frame % beat.of < beat.frames) &drawn else &none, pixels);
                paid += if (frames.having() == layers) worth else worth / 8;
                // The sun turns where whole layers are drawn. Else each pays its own from its share.
                const most = if (wide == side) paid else worth * (frame + 1);
                std.testing.expect(frames.sum <= most) catch |err| {
                    std.debug.print("[sun blocks] {d} layers, {d} pixels, {d} texels wide, {d} of {d} frames: {d} blocks by frame {d}, {d} paid for\n", .{ layers, pixels, wide, beat.frames, beat.of, frames.sum, frame, most });
                    return err;
                };
            }
            // It stops, and all of them have theirs before long.
            for (0..45) |_| frames.next(&none, pixels);
            try std.testing.expectEqual(layers, frames.having());
        };
    };
}

test "parts of a layer that lie across each other cost no more than all of it" {
    // Four large things that move, each along a side of the map and a little less than half of it.
    const side = 4096;
    const wide = 1900;
    var drawn = none;
    drawn[0].add(.{ .x0 = 0, .y0 = 0, .x1 = wide, .y1 = side });
    drawn[0].add(.{ .x0 = side - wide, .y0 = 0, .x1 = side, .y1 = side });
    drawn[0].add(.{ .x0 = 0, .y0 = 0, .x1 = side, .y1 = wide });
    drawn[0].add(.{ .x0 = 0, .y0 = side - wide, .x1 = side, .y1 = side });
    try std.testing.expectEqual(@as(u8, 4), drawn[0].count);
    try std.testing.expect(blocksOf(&drawn[0], side) > wholeLayer(side) * 3 / 2);
    var frames = try Frames.init(side, 1, sun_blocks.blocks_a_pixel);
    for (0..4) |_| {
        frames.next(&drawn, 800 * 600);
        try std.testing.expectEqual(1, frames.having());
        try std.testing.expectEqual(wholeLayer(side), frames.made);
    }
}

test "a sun that has stood for long pays for its whole map once and not for every turn after it" {
    // Half of what it costs a frame to follow a sun that turns.
    const pixels = wholeLayer(2048) / 2;
    var frames = try Frames.init(2048, 1, 1);
    for (0..1000) |_| frames.next(&none, pixels);
    try std.testing.expectEqual(1, frames.having());
    // One it had saved, and the two halves it saves meanwhile.
    for (0..20) |turn| {
        frames.next(null, pixels);
        try std.testing.expectEqual(@intFromBool(turn < 2), frames.having());
    }
}
