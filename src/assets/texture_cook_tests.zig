//! `assets/texture_cook.zig`: which pictures become blocks, which keep their
//! texels, that each level of either is kept, and that a picture seen before is
//! found without reading it.
const std = @import("std");
const block_encode = @import("../image/block_encode.zig");
const png = @import("../image/png.zig");
const cooked = @import("cooked.zig");
const decode = @import("decode.zig");
const import_settings = @import("import_settings.zig");
const level_file = @import("level_file.zig");
const mip_chain = @import("mip_chain.zig");
const texture_cook = @import("texture_cook.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

const Look = enum { wood, grain, noise, normals, backwards };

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
                .grain => @as([3]u8, @splat(random.random().intRangeAtMost(u8, 80, 176))) ++ [1]u8{255},
                .noise => .{ random.random().int(u8), random.random().int(u8), random.random().int(u8), 255 },
                .normals, .backwards => blk: {
                    const slope = [2]f32{ 0.4 * @sin(u), 0.4 * @cos(v) };
                    const z = @sqrt(1 - slope[0] * slope[0] - slope[1] * slope[1]);
                    break :blk .{ level((slope[0] + 1) * 127.5), level((slope[1] + 1) * 127.5), level(((if (look == .normals) z else -z) + 1) * 127.5), 255 };
                },
            };
        }
    }
    return mip_chain.build(allocator, rgba, width, height, if (look == .normals or look == .backwards) .linear else .srgb, true);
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
        return .of(store, encoded, role, .{ .encoding = role.encoding(), .mips = true });
    }
};

test "texture_cook: a picture becomes a quarter of its size, kept and read back; noise and what is no normal map keep their texels" {
    var place = try Place.init();
    defer place.deinit();
    var buffer: [512]u8 = undefined;
    const Case = struct { look: Look, role: texture_cook.Role, coding: ?mip_chain.Coding };
    for ([_]Case{
        .{ .look = .wood, .role = .color, .coding = .bc7 },
        .{ .look = .wood, .role = .numbers, .coding = .bc7 },
        .{ .look = .wood, .role = .single, .coding = .bc4 },
        // Too fine for the eight steps of a block that has one number.
        .{ .look = .grain, .role = .single, .coding = .bc7 },
        .{ .look = .noise, .role = .single, .coding = null },
        .{ .look = .noise, .role = .color, .coding = null },
        .{ .look = .normals, .role = .normal, .coding = .bc5 },
        .{ .look = .backwards, .role = .normal, .coding = null },
    }) |case| {
        const work = try place.work(&buffer, @tagName(case.look), case.role);
        try std.testing.expect(work.fetch(allocator, texture_cook.everything) == null);
        var chain = try picture(case.look, 256, 128);
        defer chain.deinit(allocator);
        var made = try work.make(allocator, &chain, true, null);
        defer if (made.blocks) |*blocks| blocks.deinit(allocator);
        try std.testing.expectEqual(case.coding, if (made.blocks) |blocks| blocks.coding else null);
        const shown = if (made.blocks) |*blocks| blocks else &chain;
        var read = work.fetch(allocator, texture_cook.everything).?;
        defer read.deinit(allocator);
        try std.testing.expectEqual(chain.built, read.built);
        const texel_bytes: usize = if (case.coding) |coding| coding.blockBytes() else 64;
        try std.testing.expectEqual(256 * 128 / 16 * texel_bytes, read.levels()[0].rgba.len);
        for (shown.levels(), read.levels()) |a, b| try std.testing.expectEqualSlices(u8, a.rgba, b.rgba);
        try std.testing.expectEqual(made.rest, read.rest);
    }
    // The same picture worn as something else is something else.
    const first = try place.work(&buffer, "wood", .color);
    const other = try place.work(&buffer, "wood", .normal);
    try std.testing.expect(!std.mem.eql(u8, &first.key, &other.key));
}

test "texture_cook: the small levels of a kept picture are read alone, and any others after them" {
    var place = try Place.init();
    defer place.deinit();
    var buffer: [512]u8 = undefined;
    const work = try place.work(&buffer, "large", .color);
    var chain = try picture(.wood, 1024, 512);
    defer chain.deinit(allocator);
    var made = (try work.make(allocator, &chain, true, null)).blocks.?;
    defer made.deinit(allocator);

    var tail = work.fetch(allocator, 0).?;
    defer tail.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 3), tail.skipped);
    try std.testing.expectEqual(@as(u32, 128), tail.width());
    try std.testing.expectEqual(level_file.Table.Size{ .width = 1024, .height = 512 }, tail.largest());
    for (made.levels()[3..], tail.levels()) |a, b| try std.testing.expectEqualSlices(u8, a.rgba, b.rgba);

    const rest = tail.rest.?;
    var more = texture_cook.readLevels(work.store, allocator, &rest, 1, 3, &.{}).?;
    defer more.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), more.skipped);
    for (made.levels()[1..3], more.levels()) |a, b| try std.testing.expectEqualSlices(u8, a.rgba, b.rgba);

    // One of them spoiled is not read, and says nothing of the others.
    const path = work.store.pathFor(allocator, rest.key).?;
    defer allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(bytes);
    try std.testing.expectEqual(rest.table.fileBytes(), bytes.len);
    bytes[@intCast(rest.table.offsetOf(1) + 5)] ^= 4;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    try std.testing.expect(texture_cook.readLevels(work.store, allocator, &rest, 1, 2, &.{}) == null);
    var other = texture_cook.readLevels(work.store, allocator, &rest, 2, 3, &.{}).?;
    other.deinit(allocator);
    // Cut short, the levels before the cut are still there.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes[0..@intCast(rest.table.offsetOf(1))] });
    try std.testing.expect(texture_cook.readLevels(work.store, allocator, &rest, 0, 1, &.{}) == null);
    var short = work.fetch(allocator, 0).?;
    short.deinit(allocator);
    try std.testing.expect(work.fetch(allocator, texture_cook.everything) == null);
}

/// A disk that says which pictures were read whole.
const CountingDisk = struct {
    pictures: usize = 0,

    fn reader(self: *CountingDisk) decode.Reader {
        return .{ .ctx = self, .readFn = read, .rangeFn = decode.Reader.disk.rangeFn };
    }

    fn read(ctx: ?*anyopaque, with: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        const self: *CountingDisk = @ptrCast(@alignCast(ctx.?));
        if (std.mem.endsWith(u8, path, ".png")) self.pictures += 1;
        return decode.Reader.disk.read(with, alloc, path, limit);
    }
};

fn writePicture(dir: std.Io.Dir, name: []const u8, look: Look, aged: bool) !void {
    var chain = try picture(look, 256, 256);
    defer chain.deinit(allocator);
    const bytes = try png.encodeRgba(allocator, 256, 256, chain.levels()[0].rgba);
    defer allocator.free(bytes);
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    if (aged) try age(dir, name, 60);
}

/// As if it had been written that long ago.
fn age(dir: std.Io.Dir, name: []const u8, seconds: i96) !void {
    const file = try dir.openFile(io, name, .{ .mode = .read_write });
    defer file.close(io);
    const then = std.Io.Timestamp.now(io, .real).nanoseconds - seconds * std.time.ns_per_s;
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(then) } });
}

test "texture_cook: a picture seen before is found without reading it, until its file changes" {
    var place = try Place.init();
    defer place.deinit();
    try place.tmp.dir.createDirPath(io, "assets");
    var disk = CountingDisk{};
    var source = decode.Source{ .io = io, .reader = disk.reader(), .allocator = allocator, .prepare = .{ .textures = .cook, .at_once = 0 } };
    const absolute = try std.fs.path.join(allocator, &.{ place.root, "assets/wall.png" });
    defer allocator.free(absolute);
    const load = struct {
        fn load(from: decode.Source, path: []const u8) !level_file.Rest {
            var decoded = decode.decodeMap(from, "assets/wall.png", path, import_settings.default, .color).?;
            defer decoded.deinit(allocator);
            try std.testing.expectEqual(mip_chain.Coding.bc7, decoded.chain.coding);
            return decoded.chain.rest.?;
        }
    }.load;

    // Written this moment, it may be written again within the same tick: read.
    try writePicture(place.tmp.dir, "assets/wall.png", .wood, false);
    const first = try load(source, absolute);
    _ = try load(source, absolute);
    try std.testing.expectEqual(@as(usize, 2), disk.pictures);

    try age(place.tmp.dir, "assets/wall.png", 60);
    try std.testing.expectEqual(first, try load(source, absolute));
    try std.testing.expectEqual(@as(usize, 3), disk.pictures);
    try std.testing.expectEqual(first, try load(source, absolute));
    try std.testing.expectEqual(@as(usize, 3), disk.pictures);

    // Another picture of the same size, given the same time: its file changed
    // all the same. The disk's clock may stand still for 16 ms, so it is written
    // until the clock has gone on.
    const before = try place.tmp.dir.statFile(io, "assets/wall.png", .{});
    const bytes = try place.tmp.dir.readFileAlloc(io, "assets/wall.png", allocator, .unlimited);
    defer allocator.free(bytes);
    for (0..1000) |_| {
        try place.tmp.dir.writeFile(io, .{ .sub_path = "assets/wall.png", .data = bytes });
        {
            const file = try place.tmp.dir.openFile(io, "assets/wall.png", .{ .mode = .read_write });
            defer file.close(io);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
        }
        const now = try place.tmp.dir.statFile(io, "assets/wall.png", .{});
        if (now.ctime.nanoseconds != before.ctime.nanoseconds) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    _ = try load(source, absolute);
    try std.testing.expectEqual(@as(usize, 4), disk.pictures);

    // Worn as something else, it is another picture.
    var numbers = decode.decodeMap(source, "assets/wall.png", absolute, import_settings.default, .numbers).?;
    numbers.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), disk.pictures);

    // A packaged game's files have the times they were unpacked at.
    try age(place.tmp.dir, "assets/wall.png", 5);
    source.prepare.read_only = true;
    source.prepare.textures = .kept;
    try std.testing.expectEqual(first, try load(source, absolute));
    try std.testing.expectEqual(@as(usize, 5), disk.pictures);
    // One of the same size that ends differently is another.
    bytes[bytes.len - 20] ^= 1;
    try place.tmp.dir.writeFile(io, .{ .sub_path = "assets/wall.png", .data = bytes });
    try std.testing.expect(decode.decodeMap(source, "assets/wall.png", absolute, import_settings.default, .color) == null or disk.pictures == 6);
    try std.testing.expectEqual(@as(usize, 6), disk.pictures);
}

test "texture_cook: a picture longer than a texture may be is kept as the half it is drawn from" {
    var place = try Place.init();
    defer place.deinit();
    try place.tmp.dir.createDirPath(io, "assets");
    const absolute = try std.fs.path.join(allocator, &.{ place.root, "assets/long.png" });
    defer allocator.free(absolute);
    var half = try picture(.wood, 4352, 16);
    defer half.deinit(allocator);
    {
        const rgba = try allocator.alloc(u8, 8704 * 32 * 4);
        defer allocator.free(rgba);
        for (0..32) |y| for (0..8704) |x| {
            rgba[(y * 8704 + x) * 4 ..][0..4].* = half.levels()[0].rgba[(y / 2 * 4352 + x / 2) * 4 ..][0..4].*;
        };
        const bytes = try png.encodeRgba(allocator, 8704, 32, rgba);
        defer allocator.free(bytes);
        try place.tmp.dir.writeFile(io, .{ .sub_path = "assets/long.png", .data = bytes });
        try age(place.tmp.dir, "assets/long.png", 60);
    }

    var disk = CountingDisk{};
    const source = decode.Source{ .io = io, .reader = disk.reader(), .allocator = allocator, .prepare = .{ .textures = .cook, .at_once = 64 } };
    // The second time it comes from what was kept, and the picture is not read.
    for ([_]?[2]u32{ .{ 8704, 32 }, null }) |whole| {
        var decoded = decode.decodeMap(source, "assets/long.png", absolute, import_settings.default, .color).?;
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(mip_chain.Coding.bc7, decoded.chain.coding);
        try std.testing.expect(!decoded.uncooked);
        try std.testing.expectEqual(level_file.Table.Size{ .width = 4352, .height = 16 }, decoded.chain.largest());
        // The last of its levels that is whole blocks, 1088 x 4: 544 x 2 is none.
        try std.testing.expectEqual(@as(u32, 1088), decoded.chain.width());
        try std.testing.expectEqual(whole, decoded.chain.whole);
        try std.testing.expectEqual(@as(usize, 1), disk.pictures);
    }
}

test "texture_cook: a link in a stranger's project that names a file outside the folder is not followed" {
    var place = try Place.init();
    defer place.deinit();
    try place.tmp.dir.createDirPath(io, "assets");
    try place.tmp.dir.createDirPath(io, "game");
    const absolute = try std.fs.path.join(allocator, &.{ place.root, "assets/wall.png" });
    defer allocator.free(absolute);
    const game = try std.fs.path.join(allocator, &.{ place.root, "game/" });
    defer allocator.free(game);
    var disk = CountingDisk{};
    var source = decode.Source{ .io = io, .reader = disk.reader(), .allocator = allocator, .prepare = .{ .textures = .cook, .at_once = 0 } };
    try writePicture(place.tmp.dir, "assets/wall.png", .wood, true);
    var first = decode.decodeMap(source, "assets/wall.png", absolute, import_settings.default, .color).?;
    const kept = first.chain.rest.?.key;
    first.deinit(allocator);

    // What it became lies beside the folder now, not read for two days, and the
    // link leads there.
    const outside: cooked.Key = "../.././././././././././outsider".*;
    var name: [128]u8 = undefined;
    try place.tmp.dir.rename(try std.fmt.bufPrint(&name, ".zigame/cooked/{s}", .{&kept}), place.tmp.dir, "outsider", io);
    try age(place.tmp.dir, "outsider", 2 * std.time.s_per_day);
    const store = cooked.Store.of(source, "assets/wall.png", absolute).?;
    var folder = try place.tmp.dir.openDir(io, ".zigame/cooked", .{ .iterate = true });
    defer folder.close(io);
    var files = folder.iterate();
    const link: cooked.Key = (try files.next(io)).?.name[0..32].*;
    const body = store.read(allocator, link).?;
    defer allocator.free(body);
    @memcpy(body[body.len - outside.len ..], &outside);
    store.keep(allocator, link, body);

    const before = try place.tmp.dir.statFile(io, "outsider", .{});
    source.carry = game;
    var again = decode.decodeMap(source, "assets/wall.png", absolute, import_settings.default, .color).?;
    defer again.deinit(allocator);
    // The picture was read again, and the file outside is as it was, here and
    // in the game that is packaged.
    try std.testing.expectEqualStrings(&kept, &again.chain.rest.?.key);
    try std.testing.expectEqual(@as(usize, 2), disk.pictures);
    try std.testing.expectEqual(before.mtime, (try place.tmp.dir.statFile(io, "outsider", .{})).mtime);
    try std.testing.expectError(error.FileNotFound, place.tmp.dir.statFile(io, "game/outsider", .{}));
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

/// Two normal maps for one array; without `mips`, their first level alone.
fn pair(width: u32, mips: bool) ![2]mip_chain.Chain {
    var chains = [_]mip_chain.Chain{ try picture(.normals, width, 128), try picture(.normals, width, 128) };
    if (!mips) for (&chains) |*chain| {
        for (chain.slots[1..]) |slot| allocator.free(slot.rgba);
        chain.slots = try allocator.realloc(chain.slots, 1);
        chain.wanted = 1;
        chain.built = 1;
    };
    return chains;
}

test "texture_cook: a file kept for an array's picture is taken only in the array's own size" {
    var place = try Place.init();
    defer place.deinit();
    var buffer: [512]u8 = undefined;
    const store = (try place.work(&buffer, "", .numbers)).store;
    const roles = [_]texture_cook.Role{ .numbers, .whole_normal };
    var uncooked = false;
    var array = texture_cook.ArrayWork{ .store = store, .mode = .cook, .mips = true, .uncooked = &uncooked };
    // The files of three arrays: one, one twice as wide, one of a single level.
    var names: [3][32]u8 = undefined;
    for ([_]u32{ 256, 512, 256 }, [_]bool{ true, true, false }, &names) |width, mips, *name| {
        array.mips = mips;
        // Made, and then found, which tells its name.
        for (0..2) |_| {
            var chains = try pair(width, mips);
            defer for (&chains) |*chain| chain.deinit(allocator);
            try array.settle(allocator, &chains, &roles);
            if (chains[1].rest) |rest| name.* = rest.key;
        }
    }
    array.mips = true;
    // A stranger's project can hold any file under any name.
    var cache = try place.tmp.dir.openDir(io, cooked.folder, .{});
    defer cache.close(io);
    for (names[1..]) |other| {
        try cache.copyFile(&other, cache, &names[0], io, .{});
        for ([_]texture_cook.Mode{ .kept, .cook, .kept }, 0..) |mode, step| {
            var chains = try pair(256, true);
            defer for (&chains) |*chain| chain.deinit(allocator);
            array.mode = mode;
            uncooked = false;
            try array.settle(allocator, &chains, &roles);
            for (chains) |chain| {
                try std.testing.expectEqual(@as(u32, 256), chain.width());
                try std.testing.expectEqual(@as(u32, 9), chain.built);
                // Made again in its place, and found there.
                try std.testing.expectEqual(if (step == 0) .rgba8 else mip_chain.Coding.bc7, chain.coding);
            }
            try std.testing.expectEqual(step == 0, uncooked);
        }
    }
}

test "texture_cook: what is too small, or no whole number of blocks, is not made into any" {
    try std.testing.expect(texture_cook.fits(128, 128));
    try std.testing.expect(texture_cook.fits(1024, 64));
    try std.testing.expect(!texture_cook.fits(64, 128));
    try std.testing.expect(!texture_cook.fits(1022, 512));
    try std.testing.expect(!texture_cook.fits(512, 1022));
    // Their levels are kept all the same, as texels.
    try std.testing.expect(texture_cook.worthKeeping(1022, 512));
    try std.testing.expect(!texture_cook.worthKeeping(64, 128));
    var place = try Place.init();
    defer place.deinit();
    var buffer: [512]u8 = undefined;
    const work = try place.work(&buffer, "odd", .color);
    var chain = try picture(.wood, 510, 300);
    defer chain.deinit(allocator);
    const made = try work.make(allocator, &chain, true, null);
    try std.testing.expect(made.blocks == null);
    var tail = work.fetch(allocator, 0).?;
    defer tail.deinit(allocator);
    try std.testing.expectEqual(mip_chain.Coding.rgba8, tail.coding);
    try std.testing.expectEqual(@as(u32, 127), tail.width());
}

test "texture_cook: told to stop, it stops" {
    var chain = try picture(.wood, 128, 128);
    defer chain.deinit(allocator);
    var quality = texture_cook.Quality{};
    const stop = std.atomic.Value(bool).init(true);
    for ([_]usize{ 1, 4 }) |threads| {
        try std.testing.expectError(error.Stopped, texture_cook.compress(allocator, &chain, .color, .bc7, &quality, threads, &stop));
    }
}

test "texture_cook: several threads make the blocks one makes, and find the same fault" {
    for ([_]struct { look: Look, role: texture_cook.Role }{ .{ .look = .noise, .role = .color }, .{ .look = .normals, .role = .normal }, .{ .look = .grain, .role = .single } }) |case| {
        const coding = case.role.codings()[0];
        var chain = try picture(case.look, 192, 256);
        defer chain.deinit(allocator);
        var qualities: [2]texture_cook.Quality = undefined;
        var one = try texture_cook.compress(allocator, &chain, case.role, coding, &qualities[0], 1, null);
        defer one.deinit(allocator);
        var several = try texture_cook.compress(allocator, &chain, case.role, coding, &qualities[1], 5, null);
        defer several.deinit(allocator);
        try std.testing.expectEqual(qualities[0], qualities[1]);
        for (one.levels(), several.levels()) |left, right| try std.testing.expectEqualSlices(u8, left.rgba, right.rgba);
    }
    var wrong = try picture(.backwards, 192, 256);
    defer wrong.deinit(allocator);
    var quality = texture_cook.Quality{};
    try std.testing.expectError(error.NotNormals, texture_cook.compress(allocator, &wrong, .normal, .bc5, &quality, 5, null));
}
