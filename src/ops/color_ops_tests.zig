//! `check_colorblind` on a real project: what looks alike in a picture there, the
//! picture as somebody sees it, and what it refuses to read or to write.
const std = @import("std");
const api = @import("api.zig");
const color_vision = @import("../runtime/color_vision.zig");
const ops_mod = @import("ops.zig");
const picture = @import("../image/picture.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const grass: [3]u8 = .{ 92, 130, 40 };
const berry: [3]u8 = .{ 170, 90, 40 };
const sky: [3]u8 = .{ 120, 170, 230 };
const width = 120;
const height = 80;

/// **A picture of red berries on green grass** under a blue sky, as a PNG:
/// two of its colours look alike to many people. The caller frees it.
pub fn berries() ![]u8 {
    const pixels = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(pixels);
    for (0..height) |row| for (0..width) |column| {
        const is_berry = row >= 50 and row < 70 and column >= 80 and column < 100;
        const color = if (row < 30) sky else if (is_berry) berry else grass;
        pixels[(row * width + column) * 4 ..][0..4].* = .{ color[0], color[1], color[2], 255 };
    };
    return png.encodeRgba(allocator, width, height, pixels);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops_mod.Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Berries", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        const bytes = try berries();
        defer allocator.free(bytes);
        try session.project.writeFile("shot.png", bytes);
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn ask(self: *Fixture, request: api.ColorblindRequest) !api.ColorblindReport {
        return self.session.ops().checkColorblind(allocator, request);
    }

    /// What it says to a request it does not do.
    fn refused(self: *Fixture, request: api.ColorblindRequest, words: []const u8) !void {
        const answer = try self.ask(request);
        defer answer.deinit();
        errdefer std.debug.print("refused: \"{s}\", written: \"{s}\"\n", .{ answer.refused, answer.written });
        try expect(std.mem.indexOf(u8, answer.refused, words) != null);
        try expectEqual(@as(usize, 0), answer.written.len);
    }

    /// How far apart the grass and a berry are in a picture of the project.
    fn apart(self: *Fixture, path: []const u8) !f32 {
        const bytes = try self.session.project.readFile(allocator, path, 1 << 20);
        defer allocator.free(bytes);
        var image = try picture.decode(allocator, bytes);
        defer image.deinit(allocator);
        try expectEqual(@as(u32, width), image.width);
        try expectEqual(@as(u32, height), image.height);
        const pixelOf = struct {
            fn of(pixels: []const u8, column: usize, row: usize) [3]u8 {
                return pixels[(row * width + column) * 4 ..][0..3].*;
            }
        }.of;
        return color_vision.difference(pixelOf(image.rgba, 10, 60), pixelOf(image.rgba, 90, 60));
    }
};

test "color_ops: red berries on grass are named as alike to those who see less red or green, with where they are" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const answer = try fixture.ask(.{ .picture = "shot.png" });
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    try expectEqual(@as(u32, width), answer.width);
    try expectEqual(@as(usize, 3), answer.colors);
    try expect(answer.alike.len >= 1);
    for (answer.alike) |*pair| {
        errdefer std.debug.print("{t}: {any} and {any}\n", .{ pair.kind, pair.first, pair.second });
        try expect(pair.kind != .tritan);
        try expectEqual(grass, pair.first.color);
        try expectEqual(berry, pair.second.color);
        try expect(pair.others > pair.helped and pair.helped > pair.theirs);
        try std.testing.expectApproxEqAbs(@as(f32, 0.75), pair.second.at[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 0.75), pair.second.at[1], 0.01);
    }
    // Nothing is written unless it is asked for.
    try expectEqual(@as(usize, 0), answer.written.len);
    try std.testing.expectError(error.FileNotFound, fixture.session.project.readFile(allocator, ".zigame/screenshots/shot.deutan.png", 1 << 20));
}

test "color_ops: the picture as they see it has the two alike, and their own option parts them again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = try fixture.apart("shot.png");
    const seen = try fixture.ask(.{ .picture = "shot.png", .seen_by = .deutan });
    defer seen.deinit();
    try expectEqualStrings("", seen.refused);
    try expect(std.mem.endsWith(u8, seen.written, "shot.deutan.png"));
    const helped = try fixture.ask(.{ .picture = "shot.png", .seen_by = .deutan, .helped = true, .out = "docs/helped.png" });
    defer helped.deinit();
    try expectEqualStrings("", helped.refused);
    const alike = try fixture.apart(".zigame/screenshots/shot.deutan.png");
    const parted = try fixture.apart("docs/helped.png");
    errdefer std.debug.print("apart: {d} to others, {d} to them, {d} with their option\n", .{ before, alike, parted });
    try expect(alike < 10 and parted > alike + 5 and before > 22);
    // The answer says the same of the picture it looked at as the pictures do.
    for (seen.alike) |*pair| if (pair.kind == .deutan) {
        try std.testing.expectApproxEqAbs(alike, pair.theirs, 1.5);
        try std.testing.expectApproxEqAbs(parted, pair.helped, 1.5);
    };
    // What it looked at is as it was.
    try expectEqual(before, try fixture.apart("shot.png"));
}

test "color_ops: it says why a picture is not read, and writes none outside the project or over the one it looks at" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile("notes.txt", "no picture at all");
    try fixture.refused(.{ .picture = "" }, "name a picture");
    try fixture.refused(.{ .picture = "gone.png" }, "gone.png is not in the project");
    try fixture.refused(.{ .picture = "../shot.png" }, "outside the project");
    try fixture.refused(.{ .picture = "notes.txt" }, "not a PNG or JPEG");
    try fixture.refused(.{ .picture = "shot.png", .seen_by = .protan, .out = "seen.txt" }, "ends in .png");
    try fixture.refused(.{ .picture = "shot.png", .seen_by = .protan, .out = "../seen.png" }, "no place in the project");
    try fixture.refused(.{ .picture = "shot.png", .seen_by = .protan, .out = ".git/hooks/seen.png" }, "no place in the project");
    try fixture.refused(.{ .picture = "shot.png", .seen_by = .protan, .out = "./shot.png" }, "a name of its own");
    try expect(try fixture.apart("shot.png") > 22);
}
