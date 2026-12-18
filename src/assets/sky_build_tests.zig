//! The sky's CPU half (`assets/sky_build.zig`) in the fast tier: one build
//! function whatever thread calls it; an HDRI read through the `Reader` seam;
//! a background build the caller never waits on, handed back equal to the
//! inline one; an abandoned build thrown away; and what the frame draws while
//! an HDRI is on its way (docs/ASSETS.md → "Loading in the background",
//! docs/RENDERING.md → "Environment"). No GPU.
const std = @import("std");
const sky_build = @import("sky_build.zig");
const decode = @import("decode.zig");
const loader_mod = @import("loader.zig");
const hdr = @import("../image/hdr.zig");
const ibl = @import("../environment/ibl.zig");
const sky = @import("../environment/sky.zig");
const uniforms = @import("../environment/uniforms.zig");
const components = @import("../components/mod.zig");
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const Environment = components.Environment;
const Key = sky_build.Key;

/// A disk whose every read waits until `open`, however long the test takes
/// to get there: no deadline, so a busy machine never lets through a read the
/// test means to hold (every test opens it on every path before its worker
/// goes), and counts what it was asked. `slow` makes a disk whose every read
/// takes a while and then goes.
const SlowDisk = struct {
    opened: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    delay_ms: u32 = 0,

    /// Open from the start, every read `ms` long.
    fn slow(ms: u32) SlowDisk {
        return .{ .opened = .init(true), .delay_ms = ms };
    }

    fn reader(self: *SlowDisk) decode.Reader {
        return .{ .ctx = self, .readFn = read };
    }

    fn open(self: *SlowDisk) void {
        self.opened.store(true, .release);
    }

    fn read(ctx: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        const self: *SlowDisk = @ptrCast(@alignCast(ctx.?));
        _ = self.started.fetchAdd(1, .acq_rel);
        if (self.delay_ms > 0) std.Io.sleep(io, .fromMilliseconds(self.delay_ms), .awake) catch {};
        var patience: Patience = .start(io, "the test to open the slow disk");
        while (!self.opened.load(.acquire)) {
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        defer _ = self.completed.fetchAdd(1, .acq_rel);
        return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
    }
};

/// A temp folder holding `sky.hdr`: a 32 x 16 panorama, red ahead (-Z),
/// blue behind, a bright band on the horizon.
const SkyFolder = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init() !SkyFolder {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const width = 32;
        const height = 16;
        var rgb: [width * height * 3]f32 = undefined;
        for (0..height) |row| {
            for (0..width) |column| {
                const u = (@as(f32, @floatFromInt(column)) + 0.5) / width;
                var color: [3]f32 = if (u >= 0.25 and u < 0.75) .{ 0.9, 0.05, 0.05 } else .{ 0.05, 0.05, 0.9 };
                if (row == height / 2) color = .{ 3, 3, 2 };
                @memcpy(rgb[(row * width + column) * 3 ..][0..3], &color);
            }
        }
        const bytes = try hdr.encode(allocator, width, height, &rgb, .rle);
        defer allocator.free(bytes);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sky.hdr", .data = bytes });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const path = try std.fs.path.join(allocator, &.{ buffer[0..length], "sky.hdr" });
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *SkyFolder) void {
        allocator.free(self.path);
        self.tmp.cleanup();
    }
};

const signpost = sky.Gradient{ .zenith = .{ 0.1, 0.2, 0.9 }, .horizon = .{ 0.5, 0.5, 0.5 }, .ground = .{ 0.1, 0.6, 0.1 } };

fn gradientRequest() sky_build.Request {
    return .{ .gradient = signpost, .max_background_width = 2048 };
}

fn hdriRequest(folder: *const SkyFolder) sky_build.Request {
    return .{ .gradient = signpost, .hdri_absolute = folder.path, .hdri_key = "assets/sky.hdr", .max_background_width = 2048 };
}

fn source(reader: decode.Reader) decode.Source {
    return .{ .io = std.testing.io, .reader = reader, .allocator = allocator };
}

fn expectSameMaps(expected: *const ibl.Maps, actual: *const ibl.Maps) !void {
    for (&expected.levels, &actual.levels) |*want, *got| {
        try std.testing.expectEqual(want.width, got.width);
        try std.testing.expectEqual(want.height, got.height);
        try std.testing.expectEqualSlices(f32, want.rgb, got.rgb);
    }
    try std.testing.expectEqual(expected.sh, actual.sh);
}

fn hdriEnvironment(path: []const u8) Environment {
    var value = Environment{ .sky = .hdri, .zenith_color = .{ 0.1, 0.2, 0.9, 1 } };
    value.setHdri(path);
    return value;
}

test "a gradient sky's build is exactly the image-based lighting of that gradient, and reads nothing" {
    var disk = SlowDisk{};
    disk.open();
    var built = try sky_build.build(source(disk.reader()), gradientRequest());
    defer built.deinit(allocator);
    var expected = try ibl.build(allocator, .{ .gradient = signpost }, .{});
    defer expected.deinit(allocator);
    try expectSameMaps(&expected, &built.maps);
    try std.testing.expect(built.image == null);
    try std.testing.expectEqual(@as(u32, 0), disk.started.load(.acquire));
}

test "an HDRI is read through the reader, decoded, and lights the maps" {
    var folder = try SkyFolder.init();
    defer folder.deinit();
    var disk = SlowDisk{};
    disk.open();
    var built = try sky_build.build(source(disk.reader()), hdriRequest(&folder));
    defer built.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), disk.completed.load(.acquire));
    const image = built.image orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 32), image.width);
    try std.testing.expectEqual(@as(u32, 16), image.height);

    // The same lighting `ibl.build` makes from the decoded panorama.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, folder.path, allocator, .limited(hdr.max_file_bytes));
    defer allocator.free(bytes);
    var decoded = try hdr.decode(allocator, bytes, .{ .max_output_width = 2048 });
    defer decoded.deinit(allocator);
    var panorama = sky.Panorama.fromHdr(&decoded);
    var expected = try ibl.build(allocator, .{ .panorama = &panorama }, .{});
    defer expected.deinit(allocator);
    try expectSameMaps(&expected, &built.maps);
}

test "an HDRI that cannot be read builds the gradient's maps and no panorama" {
    var folder = try SkyFolder.init();
    defer folder.deinit();
    var request = hdriRequest(&folder);
    const missing = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(folder.path).?, "gone.hdr" });
    defer allocator.free(missing);
    request.hdri_absolute = missing;
    var built = try sky_build.build(source(.disk), request);
    defer built.deinit(allocator);
    try std.testing.expect(built.image == null);
    var expected = try ibl.build(allocator, .{ .gradient = signpost }, .{});
    defer expected.deinit(allocator);
    try expectSameMaps(&expected, &built.maps);
}

test "a background build never makes the caller wait on the file, and lands equal to the inline build" {
    if (!loader_mod.available) return error.SkipZigTest;
    var folder = try SkyFolder.init();
    defer folder.deinit();
    var disk = SlowDisk{};
    var background = sky_build.Background.init(allocator);
    defer background.deinit();
    // Opened before the worker stops, on every path: `deinit` waits for the
    // build it is running.
    defer disk.open();
    const value = hdriEnvironment("assets/sky.hdr");
    const key = Key.of(&value, 0);

    // Queued and back while the disk holds every read: the caller did not
    // read (a caller that did would never come back, the disk opens after).
    try std.testing.expect(background.submit(key, hdriRequest(&folder), disk.reader()));
    for (0..20) |_| try std.testing.expect(background.takeFinished() == null);
    try std.testing.expectEqual(@as(u32, 0), disk.completed.load(.acquire));
    try std.testing.expect(background.pendingKey().?.eql(key));

    disk.open();
    var patience: Patience = .start(std.testing.io, "the background build to finish");
    const finished = while (true) {
        if (background.takeFinished()) |done| break done;
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
    };
    var built = finished.built orelse return error.TestExpectedEqual;
    defer built.deinit(allocator);
    try std.testing.expect(finished.key.eql(key));
    try std.testing.expect(background.pendingKey() == null);
    try std.testing.expectEqual(@as(u32, 1), background.landed);

    var inline_built = try sky_build.build(source(.disk), hdriRequest(&folder));
    defer inline_built.deinit(allocator);
    try expectSameMaps(&inline_built.maps, &built.maps);
    try std.testing.expectEqualSlices(f32, inline_built.image.?.pixels, built.image.?.pixels);
}

test "finishNow hands back the build on its way at once: never a fallback in a picture" {
    if (!loader_mod.available) return error.SkipZigTest;
    var folder = try SkyFolder.init();
    defer folder.deinit();
    // Every read is slow (30 ms) but finishes.
    var disk = SlowDisk.slow(30);
    var background = sky_build.Background.init(allocator);
    defer background.deinit();
    const value = hdriEnvironment("assets/sky.hdr");
    try std.testing.expect(background.submit(Key.of(&value, 0), hdriRequest(&folder), disk.reader()));
    const finished = background.finishNow(std.testing.io) orelse return error.TestExpectedEqual;
    var built = finished.built orelse return error.TestExpectedEqual;
    defer built.deinit(allocator);
    try std.testing.expect(built.image != null);
    try std.testing.expectEqual(@as(u32, 1), disk.completed.load(.acquire));
    try std.testing.expect(background.pendingKey() == null);
    try std.testing.expect(background.finishNow(std.testing.io) == null);
}

test "an abandoned build is thrown away when it comes back, never handed over" {
    if (!loader_mod.available) return error.SkipZigTest;
    var folder = try SkyFolder.init();
    defer folder.deinit();
    var disk = SlowDisk{};
    var background = sky_build.Background.init(allocator);
    defer background.deinit();
    // Opened before the worker stops, on every path (see above).
    defer disk.open();
    const value = hdriEnvironment("assets/sky.hdr");
    try std.testing.expect(background.submit(Key.of(&value, 0), hdriRequest(&folder), disk.reader()));
    // Wait until the worker holds it (reading), so it cannot be cancelled.
    var reading: Patience = .start(std.testing.io, "the worker to start reading");
    while (disk.started.load(.acquire) == 0) {
        _ = reading.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    background.abandon();
    try std.testing.expect(background.pendingKey() == null);
    disk.open();
    // Until the worker has finished it and it has been taken off the done
    // list: it is never handed over (and the testing allocator proves it was
    // freed).
    var landing: Patience = .start(std.testing.io, "the abandoned build to come back");
    while (true) {
        try std.testing.expect(background.takeFinished() == null);
        if (background.loader.?.outstanding() == 0) break;
        _ = landing.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 0), background.landed);
}

test "while an HDRI loads: a hot reload keeps the sky on screen, anything else shows the gradient" {
    const value = hdriEnvironment("assets/sky.hdr");
    const fallback = Key.gradientOf(&value);
    const wanted = Key.of(&value, 1);

    // Nothing on screen yet: the gradient.
    try std.testing.expect(sky_build.whileLoading(null, wanted, &value).?.eql(fallback));
    // The same file, one revision older (the watcher saw it change): keep it.
    try std.testing.expect(sky_build.whileLoading(Key.of(&value, 0), wanted, &value) == null);
    // Another file's sky: not this one's, so the gradient.
    const other = hdriEnvironment("assets/other.hdr");
    try std.testing.expect(sky_build.whileLoading(Key.of(&other, 0), wanted, &value).?.eql(fallback));
    // A different gradient on screen: this sky's gradient.
    const green = Environment{ .sky = .gradient, .zenith_color = .{ 0, 1, 0, 1 } };
    try std.testing.expect(sky_build.whileLoading(Key.of(&green, 0), wanted, &value).?.eql(fallback));
    // The fallback already on screen: nothing to build.
    try std.testing.expect(sky_build.whileLoading(fallback, wanted, &value) == null);
}

test "a key is the sky's description: intensity, rotation and fog are not in it; an HDRI's colours are not either" {
    var dim = Environment{ .sky = .gradient };
    var bright = dim;
    bright.sky_intensity = 3;
    bright.fog = .exponential;
    try std.testing.expect(Key.of(&dim, 0).eql(Key.of(&bright, 0)));
    dim.horizon_color = .{ 1, 0, 0, 1 };
    try std.testing.expect(!Key.of(&dim, 0).eql(Key.of(&bright, 0)));
    try std.testing.expectEqual(uniforms.gradientOf(&dim), Key.of(&dim, 0).gradient);

    var turned = hdriEnvironment("assets/sky.hdr");
    const plain = turned;
    turned.hdri_rotation = 90;
    turned.zenith_color = .{ 1, 1, 0, 1 };
    try std.testing.expect(Key.of(&plain, 4).eql(Key.of(&turned, 4)));
    // A new revision of the file is a new key, but the same file.
    try std.testing.expect(!Key.of(&plain, 4).eql(Key.of(&plain, 5)));
    try std.testing.expect(Key.of(&plain, 4).sameFile(Key.of(&plain, 5)));
    try std.testing.expect(!Key.gradientOf(&plain).sameFile(Key.of(&plain, 5)));
}
