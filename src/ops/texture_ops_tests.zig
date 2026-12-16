//! `make_texture` (run 6) on a real project: the PNG decoded and its pixels
//! read — a dot opaque in the middle and clear in the corners, a star bright
//! along its points and clear between them, a ring hollow, a gradient fading
//! down, a puff the same for the same seed — the colour in every pixel, the
//! file credited as made for this game with one checkpoint; a second one
//! beside the first, a made one made again in place, a person's file never
//! replaced, and refusals answered in words with nothing written.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const texture_ops = @import("texture_ops.zig");
const credits_mod = @import("../assets/credits.zig");
const png = @import("../image/png.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "TextureOps", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn make(self: *Fixture, request: api.MakeTextureRequest) !api.MadeTexture {
        return self.session.ops().makeTexture(allocator, request);
    }

    /// The written file, decoded.
    fn image(self: *Fixture, rel: []const u8) !png.Image {
        const bytes = try self.session.project.readFile(allocator, rel, 16 * 1024 * 1024);
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }

    /// The captions of the person's (`edit:`) checkpoints, newest first.
    fn editCaptions(self: *Fixture, arena: std.mem.Allocator) ![]const []const u8 {
        const log = try self.session.ops().history(allocator, .{});
        defer log.deinit();
        var captions: std.ArrayList([]const u8) = .empty;
        for (log.checkpoints) |checkpoint| {
            if (checkpoint.kind != .direct_edit) continue;
            try captions.append(arena, try arena.dupe(u8, checkpoint.caption));
        }
        return captions.items;
    }

    /// The credit's licence and source for `path` (copied into `arena`).
    fn creditOf(self: *Fixture, arena: std.mem.Allocator, path: []const u8) !?struct { license: []const u8, source: []const u8 } {
        var diag = credits_mod.Diag{};
        var credits = try credits_mod.read(allocator, &self.session.project, &diag);
        defer credits.deinit();
        const entry = credits.find(path) orelse return null;
        return .{ .license = try arena.dupe(u8, entry.license), .source = try arena.dupe(u8, entry.source) };
    }
};

/// The pixel at `(x, y)`, rows top to bottom.
fn pixel(picture: png.Image, x: u32, y: u32) [4]u8 {
    const at = (@as(usize, y) * picture.width + x) * 4;
    return picture.rgba[at..][0..4].*;
}

/// The pixel `fraction` of the half-width out from the centre, `degrees`
/// clockwise from straight up.
fn pixelAt(picture: png.Image, degrees: f32, fraction: f32) [4]u8 {
    const half = @as(f32, @floatFromInt(picture.width)) / 2;
    const radians = std.math.degreesToRadians(degrees);
    const x = half + @sin(radians) * fraction * half;
    const y = half - @cos(radians) * fraction * half;
    return pixel(picture, @intFromFloat(@floor(x)), @intFromFloat(@floor(y)));
}

test "make_texture draws a dot opaque in the middle and clear in the corners, its colour in every pixel, credited as made with one checkpoint" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = (try fixture.editCaptions(arena)).len;

    const made = try fixture.make(.{ .shape = "dot", .size = 64, .color = .{ 1, 0.8, 0.2, 1 }, .softness = 0 });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqualStrings("assets/textures/dot.png", made.path);
    try expectEqual(@as(u32, 64), made.width);
    try expect(!made.remade);
    try expect(made.credited);
    // A hard disc fills about pi/4 of its square.
    try expect(made.coverage > 0.74 and made.coverage < 0.8);

    var picture = try fixture.image(made.path);
    defer picture.deinit(allocator);
    try expectEqual(@as(u32, 64), picture.width);
    try expectEqual(@as(u32, 64), picture.height);
    try expectEqual([4]u8{ 255, 204, 51, 255 }, pixel(picture, 32, 32));
    try expectEqual(@as(u8, 0), pixel(picture, 0, 0)[3]);
    try expectEqual(@as(u8, 0), pixel(picture, 63, 63)[3]);
    try expectEqual(@as(u8, 255), pixelAt(picture, 90, 0.9)[3]);
    // The colour is in every pixel, so a filtered edge never darkens.
    try expectEqual([4]u8{ 255, 204, 51, 0 }, pixel(picture, 0, 63));
    try expectEqual(made.bytes, (try fixture.session.project.readFile(arena, made.path, 1 << 20)).len);

    const credit = (try fixture.creditOf(arena, made.path)).?;
    try expectEqualStrings("own", credit.license);
    try expect(std.mem.startsWith(u8, credit.source, "made with zigame's make_texture (dot, 64 px"));

    const captions = try fixture.editCaptions(arena);
    try expectEqual(before + 1, captions.len);
    try expectEqualStrings("Made texture assets/textures/dot.png", captions[0]);

    // A soft dot fades from the middle: still opaque there, half way out half lit.
    const soft = try fixture.make(.{ .shape = "dot", .size = 32, .softness = 1, .path = "assets/fx/glow.png" });
    defer soft.deinit();
    var glow = try fixture.image("assets/fx/glow.png");
    defer glow.deinit(allocator);
    try expect(pixel(glow, 16, 16)[3] > 240);
    const middle = pixelAt(glow, 0, 0.5)[3];
    try expect(middle > 90 and middle < 170);
    try expectEqual([3]u8{ 255, 255, 255 }, pixel(glow, 0, 0)[0..3].*);
}

test "a star is bright along its points and clear between them; a ring is hollow; a gradient fades down" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const four = try fixture.make(.{ .shape = "star", .size = 128, .points = 4, .softness = 0 });
    defer four.deinit();
    var star = try fixture.image(four.path);
    defer star.deinit(allocator);
    for ([_]f32{ 0, 90, 180, 270 }) |tip| try expectEqual(@as(u8, 255), pixelAt(star, tip, 0.8)[3]);
    for ([_]f32{ 45, 135, 225, 315 }) |between| try expectEqual(@as(u8, 0), pixelAt(star, between, 0.8)[3]);

    const five = try fixture.make(.{ .shape = "star", .size = 128, .points = 5, .softness = 0 });
    defer five.deinit();
    try expectEqualStrings("assets/textures/star_2.png", five.path);
    var pointy = try fixture.image(five.path);
    defer pointy.deinit(allocator);
    try expectEqual(@as(u8, 255), pixelAt(pointy, 72, 0.8)[3]);
    try expectEqual(@as(u8, 0), pixelAt(pointy, 36, 0.8)[3]);
    try expect(five.coverage < four.coverage + 0.1);

    const ring_made = try fixture.make(.{ .shape = "ring", .size = 64, .softness = 0 });
    defer ring_made.deinit();
    var ring = try fixture.image(ring_made.path);
    defer ring.deinit(allocator);
    try expectEqual(@as(u8, 0), pixel(ring, 32, 32)[3]);
    try expectEqual(@as(u8, 255), pixelAt(ring, 30, 0.7)[3]);
    try expectEqual(@as(u8, 0), pixel(ring, 0, 0)[3]);

    const fade_made = try fixture.make(.{ .shape = "gradient", .size = 16 });
    defer fade_made.deinit();
    var fade = try fixture.image(fade_made.path);
    defer fade.deinit(allocator);
    try expect(pixel(fade, 8, 0)[3] > 240);
    try expect(pixel(fade, 8, 15)[3] < 15);
    try expect(pixel(fade, 0, 4)[3] == pixel(fade, 15, 4)[3]);
    try expect(pixel(fade, 8, 4)[3] > pixel(fade, 8, 10)[3]);
}

test "a puff is the same for the same seed and different for another" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = try texture_ops.draw(allocator, .{ .shape = .puff, .size = 48, .seed = 3 });
    defer allocator.free(first);
    const again = try texture_ops.draw(allocator, .{ .shape = .puff, .size = 48, .seed = 3 });
    defer allocator.free(again);
    const other = try texture_ops.draw(allocator, .{ .shape = .puff, .size = 48, .seed = 4 });
    defer allocator.free(other);
    try std.testing.expectEqualSlices(u8, first, again);
    try expect(!std.mem.eql(u8, first, other));

    const made = try fixture.make(.{ .shape = "puff", .size = 48, .seed = 3 });
    defer made.deinit();
    var puff = try fixture.image(made.path);
    defer puff.deinit(allocator);
    try std.testing.expectEqualSlices(u8, first, puff.rgba);
    try expect(made.coverage > 0.3 and made.coverage < 0.95);
}

test "a made texture is made again in place, a person's file is never replaced, and refusals write nothing" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const first = try fixture.make(.{ .shape = "dot", .path = "assets/fx/spark.png" });
    defer first.deinit();
    const again = try fixture.make(.{ .shape = "star", .size = 32, .path = "assets/fx/spark.png" });
    defer again.deinit();
    try expectEqualStrings("", again.refused);
    try expect(again.remade);
    var spark = try fixture.image("assets/fx/spark.png");
    defer spark.deinit(allocator);
    try expectEqual(@as(u32, 32), spark.width);
    try expect(std.mem.indexOf(u8, (try fixture.creditOf(arena, "assets/fx/spark.png")).?.source, "star, 4 points, 32 px") != null);
    try expectEqualStrings("Made assets/fx/spark.png again", (try fixture.editCaptions(arena))[0]);
    // A path without assets/ goes under it, as an import puts it.
    const bolt = try fixture.make(.{ .shape = "ring", .size = 16, .path = "fx/bolt.png" });
    defer bolt.deinit();
    try expectEqualStrings("assets/fx/bolt.png", bolt.path);

    try fixture.session.project.writeFile("assets/textures/photo.png", "a person's own picture");
    const checkpoints = (try fixture.editCaptions(arena)).len;
    const Case = struct { request: api.MakeTextureRequest, says: []const u8 };
    const cases = [_]Case{
        .{ .request = .{ .shape = "hexagon" }, .says = "shape: \"hexagon\" is not one of dot, star, ring, gradient, puff" },
        .{ .request = .{ .shape = "dot", .size = 4 }, .says = "size: 4 is outside 8-512 pixels" },
        .{ .request = .{ .shape = "dot", .size = 4096 }, .says = "size: 4096 is outside 8-512 pixels" },
        .{ .request = .{ .shape = "dot", .color = .{ 2, 0, 0, 1 } }, .says = "color: each of r, g, b, a is 0-1 ([1, 0.8, 0.2, 1])" },
        .{ .request = .{ .shape = "dot", .softness = -1 }, .says = "softness: 0 is a hard edge, 1 a fade from the centre; nothing outside 0-1" },
        .{ .request = .{ .shape = "star", .points = 1 }, .says = "points: a star has 2-12, not 1" },
        .{ .request = .{ .shape = "dot", .path = "/tmp/dot.png" }, .says = "path: \"/tmp/dot.png\" is not a .png under assets/ (assets/textures/spark.png)" },
        .{ .request = .{ .shape = "dot", .path = "assets/../dot.png" }, .says = "path: \"assets/../dot.png\" is not a .png under assets/ (assets/textures/spark.png)" },
        .{ .request = .{ .shape = "dot", .path = "assets/dot.jpg" }, .says = "path: \"assets/dot.jpg\" is not a .png under assets/ (assets/textures/spark.png)" },
        .{ .request = .{ .shape = "dot", .path = "assets/textures/photo.png" }, .says = "assets/textures/photo.png is already there and was not made by make_texture: pick another path" },
    };
    for (cases) |case| {
        const refused = try fixture.make(case.request);
        defer refused.deinit();
        try expectEqualStrings(case.says, refused.refused);
        try expectEqualStrings("", refused.path);
    }
    try expect(!fixture.session.project.exists("assets/textures/dot.png"));
    const photo = try fixture.session.project.readFile(arena, "assets/textures/photo.png", 1024);
    try expectEqualStrings("a person's own picture", photo);
    try expectEqual(checkpoints, (try fixture.editCaptions(arena)).len);
}

test "--params sets size, color, softness, points and seed, and names what is wrong" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request: api.MakeTextureRequest = .{ .shape = "star" };
    try expectEqual(@as(?[]const u8, null), try texture_ops.applyParams(arena, "{\"size\":32,\"color\":[1,0.5,0],\"softness\":0,\"points\":5,\"seed\":9}", &request));
    try expectEqual(@as(u32, 32), request.size);
    try expectEqual([4]f32{ 1, 0.5, 0, 1 }, request.color);
    try expectEqual(@as(f32, 0), request.softness);
    try expectEqual(@as(u32, 5), request.points);
    try expectEqual(@as(u32, 9), request.seed);
    try expectEqualStrings("params: \"colour\" is not one of size, color, softness, points, seed", (try texture_ops.applyParams(arena, "{\"colour\":[1,1,1]}", &request)).?);
    try expectEqualStrings("params.color: [r, g, b] or [r, g, b, a]", (try texture_ops.applyParams(arena, "{\"color\":[1,1]}", &request)).?);
    try expectEqualStrings("params.size: a whole number", (try texture_ops.applyParams(arena, "{\"size\":-3}", &request)).?);
}
