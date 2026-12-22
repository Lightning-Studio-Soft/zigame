//! `render_asset`'s pictures on a real device (docs/ASSETS.md → "The engine's own views"): the
//! asymmetric marked model (`asset_render_ops_tests.marked_parts`) drawn from every named view
//! and a turntable, each marker found by its colour where the view's name says that side is —
//! the test CharLab's own harness lacked when it drew `left` mirrored — plus the files and the
//! sheet on disk, and a skinned file drawn whole at its rest pose.
//!
//! Named from `engine.zig`'s test block, not `ops.zig`'s: it needs `gpu/headless.zig`, which the
//! core tier cannot compile. Without a GPU every test here skips.
const std = @import("std");
const api = @import("api.zig");
const headless = @import("../gpu/headless.zig");
const png = @import("../image/png.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const core_tests = @import("asset_render_ops_tests.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const gate23 = @import("gate23/fixture.zig");
const tripo = @import("../tripo/mod.zig");
const tools = @import("../mcp/tools.zig");

const Fixture = core_tests.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const side: u32 = 128;

/// A project with the marked model and a headless renderer on the shared device.
const Studio = struct {
    fixture: Fixture,
    renderer: headless.SessionRenderer,

    /// Fills `self` in place: the session keeps a pointer to the renderer.
    fn init(self: *Studio) !void {
        const device = headless.sharedDevice() catch return error.SkipZigTest;
        self.fixture = try Fixture.init();
        errdefer self.fixture.deinit();
        self.renderer = headless.SessionRenderer.initOn(allocator, device, self.fixture.root) catch |err| {
            std.debug.print("no headless session renderer ({s}); skipping\n", .{@errorName(err)});
            return error.SkipZigTest;
        };
        self.fixture.session.setRenderer(self.renderer.renderer());
        try self.fixture.writeMarked();
    }

    fn deinit(self: *Studio) void {
        self.renderer.deinit();
        self.fixture.deinit();
    }

    /// A PNG the op wrote, decoded.
    fn picture(self: *Studio, rel: []const u8) !png.Image {
        const path = try std.fs.path.join(allocator, &.{ self.fixture.root, rel });
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 << 20));
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }
};

const Marker = enum { red, blue, green };

/// Where a marker's colour sits in a picture: how many pixels, and their
/// middle in -1..1 with +x to the RIGHT of the picture and +y UP.
const Spot = struct { pixels: u32, x: f32, y: f32 };

fn isMarker(pixel: []const u8, marker: Marker) bool {
    const r = pixel[0];
    const g = pixel[1];
    const b = pixel[2];
    return switch (marker) {
        .red => r > 140 and g < 90 and b < 90,
        .blue => b > 140 and r < 90 and g < 90,
        .green => g > 140 and r < 90 and b < 90,
    };
}

fn find(image: png.Image, marker: Marker) Spot {
    var count: u32 = 0;
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const at = (y * image.width + x) * 4;
            if (!isMarker(image.rgba[at .. at + 4], marker)) continue;
            count += 1;
            sum_x += @floatFromInt(x);
            sum_y += @floatFromInt(y);
        }
    }
    if (count == 0) return .{ .pixels = 0, .x = 0, .y = 0 };
    const width: f64 = @floatFromInt(image.width);
    const height: f64 = @floatFromInt(image.height);
    const middle_x = sum_x / @as(f64, @floatFromInt(count));
    const middle_y = sum_y / @as(f64, @floatFromInt(count));
    return .{
        .pixels = count,
        .x = @floatCast((middle_x + 0.5) / width * 2 - 1),
        .y = @floatCast(1 - (middle_y + 0.5) / height * 2),
    };
}

/// Enough of a marker to be sure it is seen (a 128 px picture shows each one
/// at some hundreds of pixels).
const seen: u32 = 40;

fn expectSeen(spot: Spot, name: []const u8) !void {
    if (spot.pixels < seen) {
        std.debug.print("{s}: {d} pixels, wanted at least {d}\n", .{ name, spot.pixels, seen });
        return error.TestUnexpectedResult;
    }
}

fn expectHidden(spot: Spot, name: []const u8) !void {
    if (spot.pixels > 4) {
        std.debug.print("{s}: {d} pixels, wanted it hidden\n", .{ name, spot.pixels });
        return error.TestUnexpectedResult;
    }
}

fn expectAt(spot: Spot, name: []const u8, comptime check: fn (Spot) bool) !void {
    if (!check(spot)) {
        std.debug.print("{s}: {d} pixels at x {d:.2} y {d:.2} (+x right, +y up)\n", .{ name, spot.pixels, spot.x, spot.y });
        return error.TestUnexpectedResult;
    }
}

fn centred(spot: Spot) bool {
    return @abs(spot.x) < 0.25;
}
fn onTheRight(spot: Spot) bool {
    return spot.x > 0.3;
}
fn onTheLeft(spot: Spot) bool {
    return spot.x < -0.3;
}
fn atTheBottom(spot: Spot) bool {
    return spot.y < -0.3;
}

test "render_asset in pixels: each view shows the marked side where its name says, the asset's own left included" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();

    var result = try studio.fixture.session.ops().renderAsset(allocator, .{
        .file = "assets/marked.glb",
        .views = &.{ "front", "back", "left", "right", "top", "three_quarter", "turntable" },
        .turntable_frames = 4,
        .width = side,
        .height = side,
    });
    defer result.deinit();
    if (!result.ok) std.debug.print("refused: {s}\n", .{result.refused});
    try expect(result.ok);
    try expectEqual(@as(usize, 10), result.paths.len);
    try std.testing.expectEqualStrings(".zigame/captures/views/marked/front.png", result.paths[0]);
    try std.testing.expectEqualStrings(".zigame/captures/views/marked/turntable_01.png", result.paths[7]);

    var pictures: [10]png.Image = undefined;
    var decoded: usize = 0;
    defer for (pictures[0..decoded]) |*image| image.deinit(allocator);
    for (result.paths, 0..) |path, index| {
        pictures[index] = try studio.picture(path);
        decoded += 1;
        try expectEqual(side, pictures[index].width);
        try expectEqual(side, pictures[index].height);
    }

    // front: the face (blue) in the middle, the asset's own left (red) on the
    // picture's right — a mirrored front would put it on the left.
    const front = pictures[0];
    try expectSeen(find(front, .blue), "front blue");
    try expectAt(find(front, .blue), "front blue", centred);
    try expectAt(find(front, .red), "front red", onTheRight);
    try expect(find(front, .green).y > find(front, .blue).y);
    // back: the left marker on the picture's left, the face hidden.
    const back = pictures[1];
    try expectAt(find(back, .red), "back red", onTheLeft);
    try expectHidden(find(back, .blue), "back blue");
    // left: the camera stands at the asset's own left (+X), so the red marker
    // faces it square on and the face points to the picture's left.
    const left = pictures[2];
    try expectSeen(find(left, .red), "left red");
    try expectAt(find(left, .red), "left red", centred);
    try expectAt(find(left, .blue), "left blue", onTheLeft);
    // right: the face points to the picture's right, the left marker hidden.
    const right = pictures[3];
    try expectAt(find(right, .blue), "right blue", onTheRight);
    try expectHidden(find(right, .red), "right red");
    // top: looking down, the top marker in the middle, the face at the bottom
    // and the asset's own left on the right.
    const top = pictures[4];
    try expectSeen(find(top, .green), "top green");
    try expectAt(find(top, .green), "top green", centred);
    try expectAt(find(top, .blue), "top blue", atTheBottom);
    try expectAt(find(top, .red), "top red", onTheRight);
    // three_quarter: from the front and the asset's own left, the left marker
    // to the right of the face.
    const three_quarter = pictures[5];
    try expectSeen(find(three_quarter, .red), "three_quarter red");
    try expectSeen(find(three_quarter, .blue), "three_quarter blue");
    try expect(find(three_quarter, .red).x > find(three_quarter, .blue).x);
    // The turntable turns toward the asset's left: frame 0 is the front,
    // frame 1 of 4 the left side.
    try expectAt(find(pictures[6], .blue), "turntable_00 blue", centred);
    try expectAt(find(pictures[7], .red), "turntable_01 red", centred);

    // The backdrop is the neutral grey in every corner of every picture.
    for (pictures) |image| {
        const corner = image.rgba[0..4];
        try expect(corner[0] == corner[1] and corner[1] == corner[2]);
        try expect(corner[0] > 40 and corner[0] < 200);
    }

    // The sheet: ten pictures, four columns, three rows.
    try expectEqual(@as(u32, 4), result.sheet_columns);
    var sheet = try studio.picture(result.sheet);
    defer sheet.deinit(allocator);
    try expectEqual(4 * side + 5 * asset_render_ops.sheet_gutter, sheet.width);
    try expectEqual(3 * side + 4 * asset_render_ops.sheet_gutter, sheet.height);
}

test "render_asset in pixels: a skinned file stands whole at its rest pose, framed" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const walker = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(walker);
    try studio.fixture.write("assets/walker.glb", walker);

    var result = try studio.fixture.session.ops().renderAsset(allocator, .{
        .file = "assets/walker.glb",
        // Two triangles facing +Z: seen square on and from three-quarter
        // (edge on from the side, they would draw nothing).
        .views = &.{ "front", "three_quarter" },
        .width = side,
        .height = side,
        .out_dir = ".zigame/walker-views",
    });
    defer result.deinit();
    if (!result.ok) std.debug.print("refused: {s}\n", .{result.refused});
    try expect(result.ok);
    try expectEqual(@as(usize, 1), result.skins.len);
    try std.testing.expectEqualStrings(".zigame/walker-views/front.png", result.paths[0]);

    for (result.paths) |path| try expectFramed(&studio, path);
}

/// The picture at `path` (project-relative) shows the model, framed: what is
/// not the backdrop reaches across at least half the picture one way, and
/// touches no edge.
fn expectFramed(studio: *Studio, path: []const u8) !void {
    var image = try studio.picture(path);
    defer image.deinit(allocator);
    try expectFramedImage(image, path);
}

/// `expectFramed` on a decoded picture (`tripo_clean`'s views use it too).
pub fn expectFramedImage(image: png.Image, name: []const u8) !void {
    const backdrop = image.rgba[0..3].*;
    var low_x: usize = image.width;
    var high_x: usize = 0;
    var low_y: usize = image.height;
    var high_y: usize = 0;
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const at = (y * image.width + x) * 4;
            var differs = false;
            for (0..3) |channel| {
                if (@abs(@as(i16, image.rgba[at + channel]) - @as(i16, backdrop[channel])) > 12) differs = true;
            }
            if (!differs) continue;
            low_x = @min(low_x, x);
            high_x = @max(high_x, x);
            low_y = @min(low_y, y);
            high_y = @max(high_y, y);
        }
    }
    if (high_x < low_x) {
        std.debug.print("{s}: nothing drawn\n", .{name});
        return error.TestUnexpectedResult;
    }
    const reach = @max(high_x - low_x, high_y - low_y);
    if (reach * 2 < image.width or low_x == 0 or low_y == 0 or high_x == image.width - 1 or high_y == image.height - 1) {
        std.debug.print("{s}: drawn over x {d}..{d}, y {d}..{d} of {d}\n", .{ name, low_x, high_x, low_y, high_y, image.width });
        return error.TestUnexpectedResult;
    }
}

test "render_asset in pixels: a Tripo job's own model is drawn where it is, before it is imported" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const bytes = try core_tests.markedGlb(&core_tests.marked_parts);
    defer allocator.free(bytes);
    try studio.fixture.write("art/tripo/hero/clean/hero.glb", bytes);

    var result = try studio.fixture.session.ops().renderAsset(allocator, .{
        .file = "art/tripo/hero/clean/hero.glb",
        .views = &.{ "front", "left" },
        .width = side,
        .height = side,
        .out_dir = ".zigame/tripo-views",
    });
    defer result.deinit();
    if (!result.ok) std.debug.print("refused: {s}\n", .{result.refused});
    try expect(result.ok);
    for (result.paths) |path| try expectFramed(&studio, path);
    // The marked sides where the views say they are: the file the renderer
    // read is this one, not a namesake under assets/.
    var front = try studio.picture(result.paths[0]);
    defer front.deinit(allocator);
    try expectSeen(find(front, .blue), "front: Front marker");
    var left = try studio.picture(result.paths[1]);
    defer left.deinit(allocator);
    try expectSeen(find(left, .red), "left: Left marker");
    // Nothing was written under assets/.
    try expect(!studio.fixture.session.project.exists("assets/art"));
}

// ─── The tool's answer ──────────────────────────────────────────────────────

test "the render_asset tool answers its contact sheet as an image, shrunk when it is large, so looking takes no second call" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = studio.fixture.session.ops(), .project_dir = studio.fixture.root };
    const file = "assets/marked.glb";
    const cases = [_]struct { args: []const u8, blocks: usize }{
        .{ .args = "\"views\":[\"front\",\"left\"],\"width\":128,\"height\":128", .blocks = 2 },
        // Eight pictures of 512 are a sheet over 1,500 pixels wide.
        .{ .args = "\"views\":[\"turntable\"]", .blocks = 2 },
        .{ .args = "\"views\":[\"none\"]", .blocks = 1 },
    };
    for (cases) |case| {
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, "{{\"file\":\"{s}\",{s}}}", .{ file, case.args }), .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(ctx, "render_asset", arguments.object, &out, &problem);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        const content = parsed.object.get("content").?.array.items;
        try expectEqual(case.blocks, content.len);
        if (content.len < 2) continue;
        const data = content[1].object.get("data").?.string;
        const decoder = std.base64.standard.Decoder;
        const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(data));
        try decoder.decode(bytes, data);
        const shown = try png.decode(arena, bytes);
        try expect(shown.width > 256 and @max(shown.width, shown.height) <= 1280);
    }
}

// ─── tripo_clean's views ────────────────────────────────────────────────────

test "tripo_clean in pixels: the cleaned model's three_quarter and front pictures show it, before it is imported" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const session = studio.fixture.session;
    // The fake Blender (it copies its textured cube to `--out`), alone on the
    // PATH it is looked for on, with a home of its own.
    const base = std.fs.path.dirname(studio.fixture.root).?;
    const bin = try std.fs.path.join(allocator, &.{ base, "bin" });
    defer allocator.free(bin);
    const home = try std.fs.path.join(allocator, &.{ base, "home" });
    defer allocator.free(home);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, home);
    allocator.free(try gate23.writeFakeBlender(allocator, bin, .{}));
    session.blender_host = .{
        .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = home },
        .synchronous_exports = true,
    };
    // A job `tripo_download` left: its model and job.json.
    try studio.fixture.write("art/tripo/hero/hero.fbx", "Kaydara FBX Binary  \x00\x1a\x00 a stand-in");
    const record: tripo.job.Job = .{
        .name = "hero",
        .preset = "character",
        .endpoint = tripo.presets.views_endpoint,
        .options = tripo.presets.find("character").?.options,
        .task_id = "task_1",
        .status = "downloaded",
        .model = "art/tripo/hero/hero.fbx",
    };
    const text = try tripo.job.render(allocator, record);
    defer allocator.free(text);
    try studio.fixture.write("art/tripo/hero/job.json", text);

    var cleaned = try session.ops().tripoClean(allocator, .{ .job = "hero" });
    defer cleaned.deinit();
    try std.testing.expectEqualStrings("", cleaned.refused);
    const views = cleaned.views orelse return error.TestExpectedViews;
    if (views.refused.len > 0) std.debug.print("no views: {s}\n", .{views.refused});
    try std.testing.expectEqualStrings("", views.refused);
    for ([_][]const u8{ "three_quarter", "front" }) |wanted| {
        const at = for (views.views, 0..) |name, index| {
            if (std.mem.eql(u8, name, wanted)) break index;
        } else {
            std.debug.print("no {s} view among {d}\n", .{ wanted, views.views.len });
            return error.TestExpectedView;
        };
        var image = try studio.picture(views.paths[at]);
        defer image.deinit(allocator);
        try expectFramedImage(image, views.paths[at]);
    }
    // The sheet the answer names is there and is what it carries, and the
    // model was drawn from art/, nothing written under assets/.
    try expect(session.project.exists(views.sheet));
    try expect(std.mem.startsWith(u8, cleaned.views_png, "\x89PNG"));
    try expect(!session.project.exists("assets/art"));
}
