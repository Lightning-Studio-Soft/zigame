//! `assets/texture_cook.zig`: which pictures become blocks, which stay, and that
//! both answers are kept.
const std = @import("std");
const block_encode = @import("../image/block_encode.zig");
const cooked = @import("cooked.zig");
const mip_chain = @import("mip_chain.zig");
const texture_cook = @import("texture_cook.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

const Look = enum { wood, noise, normals, backwards };

fn picture(look: Look, width: u32, height: u32) !mip_chain.Chain {
    const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
    var random = std.Random.DefaultPrng.init(1);
    for (0..height) |y| {
        for (0..width) |x| {
            const pixel = rgba[(y * width + x) * 4 ..][0..4];
            const u = @as(f32, @floatFromInt(x)) * 0.05;
            const v = @as(f32, @floatFromInt(y)) * 0.05;
            pixel.* = switch (look) {
                .wood => .{ level(150 + 40 * @sin(u + @sin(v * 0.3) * 3)), level(100 + 30 * @sin(u + @sin(v * 0.3) * 3)), level(60 + 10 * @sin(v)), 255 },
                .noise => .{ random.random().int(u8), random.random().int(u8), random.random().int(u8), 255 },
                .normals, .backwards => blk: {
                    const slope = [2]f32{ 0.4 * @sin(u), 0.4 * @cos(v) };
                    const z = @sqrt(1 - slope[0] * slope[0] - slope[1] * slope[1]);
                    break :blk .{ level((slope[0] + 1) * 127.5), level((slope[1] + 1) * 127.5), level(((if (look == .normals) z else -z) + 1) * 127.5), 255 };
                },
            };
        }
    }
    return mip_chain.build(allocator, rgba, width, height, if (look == .wood or look == .noise) .srgb else .linear, true);
}

fn level(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 255)));
}

const Place = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn init() !Place {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", allocator) };
    }

    fn deinit(self: *Place) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn work(self: *const Place, buffer: []u8, encoded: []const u8, role: texture_cook.Role) !texture_cook.Work {
        const absolute = try std.fmt.bufPrint(buffer, "{s}/assets/a.png", .{self.root});
        const store = cooked.Store.of(.{ .io = io, .allocator = allocator }, "assets/a.png", absolute).?;
        return .of(store, encoded, role, role.encoding(), true);
    }
};

test "texture_cook: a picture becomes a quarter of its size, kept and read back; noise and what is no normal map stay" {
    var place = try Place.init();
    defer place.deinit();
    var buffer: [512]u8 = undefined;
    const Case = struct { look: Look, role: texture_cook.Role, coding: ?mip_chain.Coding };
    for ([_]Case{
        .{ .look = .wood, .role = .color, .coding = .bc7 },
        .{ .look = .wood, .role = .numbers, .coding = .bc7 },
        .{ .look = .noise, .role = .color, .coding = null },
        .{ .look = .normals, .role = .normal, .coding = .bc5 },
        .{ .look = .backwards, .role = .normal, .coding = null },
    }) |case| {
        const work = try place.work(&buffer, @tagName(case.look), case.role);
        try std.testing.expect(work.fetch(allocator) == null);
        var chain = try picture(case.look, 256, 128);
        defer chain.deinit(allocator);
        var made = try work.make(allocator, &chain, null);
        defer if (made) |*blocks| blocks.deinit(allocator);
        try std.testing.expectEqual(case.coding, if (made) |blocks| blocks.coding else null);
        var kept = work.fetch(allocator).?;
        switch (kept) {
            .exact => try std.testing.expectEqual(null, case.coding),
            .chain => |*read| {
                defer read.deinit(allocator);
                const blocks = made.?;
                try std.testing.expectEqual(chain.built, read.built);
                try std.testing.expectEqual(@as(usize, 256 * 128), read.levels()[0].rgba.len);
                for (blocks.levels(), read.levels()) |a, b| try std.testing.expectEqualSlices(u8, a.rgba, b.rgba);
            },
        }
    }
    // The same picture worn as something else is something else.
    const first = try place.work(&buffer, "wood", .color);
    const other = try place.work(&buffer, "wood", .normal);
    try std.testing.expect(!std.mem.eql(u8, &first.key, &other.key));
}

test "texture_cook: the pictures of one array go into blocks together, or not at all" {
    var place = try Place.init();
    defer place.deinit();
    var buffer: [512]u8 = undefined;
    const store = (try place.work(&buffer, "", .numbers)).store;
    const roles = [_]texture_cook.Role{ .numbers, .whole_normal };
    const Case = struct { second: Look, coding: mip_chain.Coding };
    for ([_]Case{ .{ .second = .normals, .coding = .bc7 }, .{ .second = .noise, .coding = .rgba8 } }) |case| {
        for ([_]struct { mode: texture_cook.Mode, done: bool }{
            .{ .mode = .exact, .done = false },
            .{ .mode = .kept, .done = false },
            .{ .mode = .cook, .done = true },
            .{ .mode = .kept, .done = true },
        }, 0..) |step, index| {
            var chains = [_]mip_chain.Chain{ try picture(.normals, 256, 128), try picture(case.second, 256, 128) };
            defer for (&chains) |*chain| chain.deinit(allocator);
            var uncooked = false;
            const array = texture_cook.ArrayWork{ .store = store, .mode = step.mode, .mips = true, .uncooked = &uncooked };
            try array.settle(allocator, &chains, &roles);
            for (chains) |chain| try std.testing.expectEqual(if (step.done) case.coding else .rgba8, chain.coding);
            // The second case finds the first picture's blocks made already,
            // and still has its own to ask for.
            try std.testing.expectEqual(index == 1, uncooked);
        }
    }
}

test "texture_cook: what is too small, or no whole number of blocks, stays as it is" {
    try std.testing.expect(texture_cook.fits(128, 128));
    try std.testing.expect(texture_cook.fits(1024, 64));
    try std.testing.expect(!texture_cook.fits(64, 128));
    try std.testing.expect(!texture_cook.fits(1022, 512));
    try std.testing.expect(!texture_cook.fits(512, 1022));
}

test "texture_cook: a kept file cut short, too long or of another size is refused" {
    var chain = try picture(.wood, 128, 128);
    defer chain.deinit(allocator);
    var quality = texture_cook.Quality{};
    var blocks = try texture_cook.compress(allocator, &chain, .color, &quality, null);
    defer blocks.deinit(allocator);
    try std.testing.expect(quality.good(.color));
    const bytes = try texture_cook.pack(allocator, &blocks);
    defer allocator.free(bytes);
    var whole = texture_cook.unpack(allocator, bytes, .bc7).?;
    whole.chain.deinit(allocator);
    for ([_]usize{ 1, 4, 11, 12, 100, 12 + 128 * 128, bytes.len - 1 }) |length| {
        try std.testing.expectEqual(null, texture_cook.unpack(allocator, bytes[0..length], .bc7));
    }
    const long = try std.mem.concat(allocator, u8, &.{ bytes, "x" });
    defer allocator.free(long);
    try std.testing.expectEqual(null, texture_cook.unpack(allocator, long, .bc7));
    for ([_]struct { at: usize, value: u32 }{ .{ .at = 0, .value = 130 }, .{ .at = 0, .value = 1 << 30 }, .{ .at = 4, .value = 0 }, .{ .at = 8, .value = 0 }, .{ .at = 8, .value = 2 } }) |wrong| {
        const spoiled = try allocator.dupe(u8, bytes);
        defer allocator.free(spoiled);
        std.mem.writeInt(u32, spoiled[wrong.at..][0..4], wrong.value, .little);
        try std.testing.expectEqual(null, texture_cook.unpack(allocator, spoiled, .bc7));
    }
}

test "texture_cook: told to stop, it stops" {
    var chain = try picture(.wood, 128, 128);
    defer chain.deinit(allocator);
    var quality = texture_cook.Quality{};
    const stop = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Stopped, texture_cook.compress(allocator, &chain, .color, &quality, &stop));
}
