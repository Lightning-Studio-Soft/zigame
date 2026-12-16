//! `reference_picture`: what recording, holding and failing do to the files, and
//! what the tolerance still sees in the recorded pictures themselves.
const std = @import("std");
const compare = @import("../image/compare.zig");
const png = @import("../image/png.zig");
const reference_picture = @import("reference_picture.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Outcome = reference_picture.Outcome;

/// A picture a test draws by hand: a light panel with a dark bar in it.
const Drawn = struct {
    const width = 128;
    const height = 64;
    pixels: [width * height * 4]u8,

    fn init(bar_x: usize, panel: u8) Drawn {
        var self: Drawn = undefined;
        for (0..height) |y| {
            for (0..width) |x| {
                const ink = x >= bar_x and x < bar_x + 6 and y >= 8 and y < 56;
                const value: u8 = if (ink) 20 else panel;
                self.pixels[(y * width + x) * 4 ..][0..4].* = .{ value, value, value, 255 };
            }
        }
        return self;
    }

    fn picture(self: *const Drawn) compare.Picture {
        return .{ .pixels = &self.pixels, .width = width, .height = height };
    }
};

fn has(dir: std.Io.Dir, name: []const u8) bool {
    dir.access(io, name, .{}) catch return false;
    return true;
}

test "a picture is recorded once, holds for another GPU's rounding, and fails with its two pictures beside it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = buffer[0..try tmp.dir.realPath(io, &buffer)];

    const drawn: Drawn = .init(40, 200);
    // Nothing recorded: the test fails, and writes no picture of its own accord.
    try expectEqual(Outcome.missing, try reference_picture.checkIn(folder, "panel", drawn.picture(), false));
    try expect(!has(tmp.dir, "panel.png"));
    try expectEqual(Outcome.recorded, try reference_picture.checkIn(folder, "panel", drawn.picture(), true));
    try expectEqual(Outcome.same, try reference_picture.checkIn(folder, "panel", drawn.picture(), false));

    // Another GPU's rounding holds, and recording there leaves the file alone.
    const recorded = try tmp.dir.readFileAlloc(io, "panel.png", allocator, .limited(1 << 20));
    defer allocator.free(recorded);
    const rounded: Drawn = .init(40, 203);
    try expectEqual(Outcome.same, try reference_picture.checkIn(folder, "panel", rounded.picture(), false));
    try expectEqual(Outcome.same, try reference_picture.checkIn(folder, "panel", rounded.picture(), true));
    const still = try tmp.dir.readFileAlloc(io, "panel.png", allocator, .limited(1 << 20));
    defer allocator.free(still);
    try std.testing.expectEqualSlices(u8, recorded, still);

    // A bar one pixel over is another picture: what was drawn and where it
    // differs are left beside the recorded one.
    const moved: Drawn = .init(41, 200);
    try expectEqual(Outcome.differs, try reference_picture.checkIn(folder, "panel", moved.picture(), false));
    try expect(has(tmp.dir, "panel.actual.png"));
    try expect(has(tmp.dir, "panel.diff.png"));

    // Recording it takes both away, and it is the picture from now on.
    try expectEqual(Outcome.recorded, try reference_picture.checkIn(folder, "panel", moved.picture(), true));
    try expect(!has(tmp.dir, "panel.actual.png"));
    try expect(!has(tmp.dir, "panel.diff.png"));
    try expectEqual(Outcome.same, try reference_picture.checkIn(folder, "panel", moved.picture(), false));
    try expectEqual(Outcome.differs, try reference_picture.checkIn(folder, "panel", drawn.picture(), false));

    // Another size is never the same picture.
    const shorter: compare.Picture = .{ .pixels = moved.pixels[0 .. Drawn.width * 4 * 32], .width = Drawn.width, .height = 32 };
    try expectEqual(Outcome.differs, try reference_picture.checkIn(folder, "panel", shorter, false));
}

// ─── What the tolerance sees in real pictures ────────────────────────────────

/// The recorded pictures the next tests change: a whole sheet, a panel of rows
/// and a strip at scale 1.
const samples = [_][]const u8{ "settings_rendering@1.75", "drawer@1.75", "drawer@1.00" };

/// A picture under `tests/`, by its folder and name.
fn load(folder: []const u8, name: []const u8) !png.Image {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}/{s}/{s}.png", .{ reference_picture.tests_dir, folder, name });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 << 20));
    defer allocator.free(bytes);
    return png.decode(allocator, bytes);
}

/// A block of a recorded picture, the size of a word or a small button.
const Block = struct {
    const width = 64;
    const height = 20;
    x: usize,
    y: usize,

    /// How many pixels differ from their right-hand neighbour by more than a
    /// person would overlook: 0 in a flat block, hundreds in a line of text.
    fn ink(self: Block, image: compare.Picture) usize {
        var count: usize = 0;
        for (self.y..self.y + height) |y| {
            for (self.x..self.x + width - 1) |x| {
                const here = (y * image.width + x) * 4;
                if (@abs(@as(i32, image.pixels[here]) - image.pixels[here + 4]) > 40) count += 1;
            }
        }
        return count;
    }
};

/// Run `change` on a copy of every block of `name` that `wanted` picks, one at
/// a time, and fail unless the comparison sees each. Returns how many it tried.
fn everyBlockIsSeen(
    name: []const u8,
    comptime wanted: fn (usize) bool,
    comptime change: fn (pixels: []u8, image_width: usize, block: Block) void,
) !usize {
    var image = try load("ui", name);
    defer image.deinit(allocator);
    const recorded: compare.Picture = .{ .pixels = image.rgba, .width = image.width, .height = image.height };
    const copy = try allocator.dupe(u8, image.rgba);
    defer allocator.free(copy);
    var tried: usize = 0;
    var y: usize = 1;
    while (y + Block.height + 1 < image.height) : (y += Block.height) {
        var x: usize = 1;
        while (x + Block.width + 1 < image.width) : (x += Block.width) {
            const block: Block = .{ .x = x, .y = y };
            if (!wanted(block.ink(recorded))) continue;
            change(copy, image.width, block);
            // Only the rows round the block: the rest is the same bytes.
            const top = y - 1;
            const rows = Block.height + 2;
            const from = top * image.width * 4;
            const to = from + rows * image.width * 4;
            const seen = compare.compare(
                .{ .pixels = image.rgba[from..to], .width = image.width, .height = rows },
                .{ .pixels = copy[from..to], .width = image.width, .height = rows },
                compare.standard,
            );
            @memcpy(copy[from..to], image.rgba[from..to]);
            // The budget of stray and of line pixels is the whole picture's.
            if (seen.within(compare.standard, recorded.pixels.len / 4)) {
                std.debug.print("{s}: a change at {d},{d} is not seen: {f}\n", .{ name, x, y, seen });
                return error.ChangeNotSeen;
            }
            tried += 1;
        }
    }
    return tried;
}

fn isText(ink: usize) bool {
    return ink > 120;
}

fn isFlat(ink: usize) bool {
    return ink == 0;
}

/// The block's contents one pixel to the right.
fn moveRight(pixels: []u8, image_width: usize, block: Block) void {
    for (block.y..block.y + Block.height) |y| {
        const row = (y * image_width + block.x) * 4;
        std.mem.copyBackwards(u8, pixels[row + 4 ..][0 .. (Block.width - 1) * 4], pixels[row..][0 .. (Block.width - 1) * 4]);
    }
}

/// The block's contents one pixel down.
fn moveDown(pixels: []u8, image_width: usize, block: Block) void {
    var y = block.y + Block.height;
    while (y > block.y + 1) {
        y -= 1;
        const to = (y * image_width + block.x) * 4;
        const from = to - image_width * 4;
        @memcpy(pixels[to..][0 .. Block.width * 4], pixels[from..][0 .. Block.width * 4]);
    }
}

/// A button's fill a little too red: twelve steps of 255.
fn recolour(pixels: []u8, image_width: usize, block: Block) void {
    for (block.y..block.y + Block.height) |y| {
        for (block.x..block.x + Block.width) |x| {
            const red = &pixels[(y * image_width + x) * 4];
            red.* = if (red.* > 200) red.* - 12 else red.* + 12;
        }
    }
}

/// The words gone, the panel behind them left.
fn erase(pixels: []u8, image_width: usize, block: Block) void {
    const behind = pixels[(block.y * image_width + block.x) * 4 ..][0..4].*;
    for (block.y..block.y + Block.height) |y| {
        for (block.x..block.x + Block.width) |x| pixels[(y * image_width + x) * 4 ..][0..4].* = behind;
    }
}

test "in the recorded pictures, any word one pixel over or missing and any patch of the wrong colour is seen" {
    var words: usize = 0;
    var patches: usize = 0;
    for (samples) |name| {
        words += try everyBlockIsSeen(name, isText, moveRight);
        _ = try everyBlockIsSeen(name, isText, moveDown);
        _ = try everyBlockIsSeen(name, isText, erase);
        patches += try everyBlockIsSeen(name, isFlat, recolour);
    }
    // A run that tried nothing proves nothing.
    try expect(words > 30);
    try expect(patches > 200);
}

/// The left or the right half of a picture, as a picture of its own.
fn half(image: png.Image, right: bool) ![]u8 {
    const width = image.width / 2;
    const out = try allocator.alloc(u8, @as(usize, width) * image.height * 4);
    for (0..image.height) |y| {
        const from = (y * image.width + if (right) width else 0) * 4;
        @memcpy(out[y * width * 4 ..][0 .. width * 4], image.rgba[from..][0 .. width * 4]);
    }
    return out;
}

// `tests/two_gpus/`: the same pixels drawn by two GPUs, one half each. `glass`
// (the edge of a blurred panel), `card` (text and icons) and `mesh` (textured
// meshes) are an RTX 4080 SUPER and a Radeon 8060S on one commit (2026-12-13).
// `rim` is an Apple M5 (2026-12-11) and the Radeon: the one-pixel rim of a glass
// panel, where the Mac's blur comes out up to 50 steps brighter.
test "what two GPUs really drew differently passes, and one number for every pixel did not" {
    for ([_][]const u8{ "glass", "card", "mesh", "rim" }) |name| {
        var image = try load("two_gpus", name);
        defer image.deinit(allocator);
        const left = try half(image, false);
        defer allocator.free(left);
        const right = try half(image, true);
        defer allocator.free(right);
        const one: compare.Picture = .{ .pixels = left, .width = image.width / 2, .height = image.height };
        const other: compare.Picture = .{ .pixels = right, .width = image.width / 2, .height = image.height };
        const seen = compare.compare(one, other, compare.standard);
        if (!seen.ok) {
            std.debug.print("{s}: {f}\n", .{ name, seen });
            return error.AnotherGpuFails;
        }
        // The old comparison: eight steps, the same for every pixel, and no strays.
        const flat = compare.compare(one, other, .{ .channel = 8, .edge_percent = 0, .line_percent = 0, .pixels = 0 });
        try expect(flat.past > 20);
    }
}
