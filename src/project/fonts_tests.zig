//! `project/fonts.zig`: the registry a project's fonts land in, and the
//! `project.json` reader that fills it.
//!
//! The registry is process state, so every test resets it first and last —
//! otherwise the order tests happen to run in decides what they see.
const std = @import("std");
const fonts = @import("fonts.zig");
const project_mod = @import("project.zig");

const allocator = std.testing.allocator;

/// A TrueType magic followed by nothing — the importer's validation is
/// elsewhere; the registry only ever moves bytes.
const face_bytes: []const u8 = &([_]u8{ 0x00, 0x01, 0x00, 0x00 } ++ "not a real font".*);
const other_bytes: []const u8 = &([_]u8{ 0x00, 0x01, 0x00, 0x00 } ++ "a different one".*);

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    project: project_mod.Project,

    fn init() !Sandbox {
        var host: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .project = undefined };
        errdefer host.tmp.cleanup();
        const length = try host.tmp.dir.realPath(std.testing.io, &host.buffer);
        host.project = try project_mod.Project.createWithOptions(allocator, host.buffer[0..length], "empty", "FontTest", .{ .git = false });
        return host;
    }

    fn deinit(self: *Sandbox) void {
        self.project.deinit();
        self.tmp.cleanup();
    }
};

test "add, replace, find and reset" {
    fonts.reset();
    defer fonts.reset();

    const before = fonts.generation();
    try fonts.add("Pixel", face_bytes);
    try std.testing.expectEqual(@as(usize, 1), fonts.all().len);
    try std.testing.expect(fonts.generation() != before);
    try std.testing.expectEqualSlices(u8, face_bytes, fonts.get("Pixel").?);
    try std.testing.expect(fonts.get("Nothing") == null);

    // Registering the same name again REPLACES it rather than adding a second
    // face nothing can reach.
    try fonts.add("Pixel", other_bytes);
    try std.testing.expectEqual(@as(usize, 1), fonts.all().len);
    try std.testing.expectEqualSlices(u8, other_bytes, fonts.get("Pixel").?);

    // An empty name is not a font.
    try fonts.add("", face_bytes);
    try std.testing.expectEqual(@as(usize, 1), fonts.all().len);

    fonts.reset();
    try std.testing.expectEqual(@as(usize, 0), fonts.all().len);
    try std.testing.expect(fonts.get("Pixel") == null);
}

test "the registry is bounded, and says so instead of growing" {
    fonts.reset();
    defer fonts.reset();
    for (0..fonts.max_faces) |index| {
        var name: [16]u8 = undefined;
        try fonts.add(try std.fmt.bufPrint(&name, "face{d}", .{index}), face_bytes);
    }
    try std.testing.expectEqual(fonts.max_faces, fonts.all().len);
    try std.testing.expectError(error.TooManyFonts, fonts.add("one-too-many", face_bytes));
}

test "loadProject reads what project.json names and skips what it cannot" {
    fonts.reset();
    defer fonts.reset();
    var host = try Sandbox.init();
    defer host.deinit();

    try host.project.writeFile("assets/fonts/Pixel.ttf", face_bytes);
    try host.project.setFont(allocator, "Pixel", "assets/fonts/Pixel.ttf");
    // A name whose file is not there: one logged line, no entry.
    try host.project.setFont(allocator, "Ghost", "assets/fonts/Ghost.ttf");

    fonts.loadProject(allocator, &host.project);
    try std.testing.expectEqual(@as(usize, 1), fonts.all().len);
    try std.testing.expectEqualSlices(u8, face_bytes, fonts.get("Pixel").?);
    try std.testing.expect(fonts.get("Ghost") == null);

    // Loading again replaces rather than accumulating.
    fonts.loadProject(allocator, &host.project);
    try std.testing.expectEqual(@as(usize, 1), fonts.all().len);
}

test "a project with no fonts leaves the registry empty" {
    fonts.reset();
    defer fonts.reset();
    var host = try Sandbox.init();
    defer host.deinit();
    fonts.loadProject(allocator, &host.project);
    try std.testing.expectEqual(@as(usize, 0), fonts.all().len);
}

test "setFont keeps project.json's other keys and refuses the engine's own names" {
    var host = try Sandbox.init();
    defer host.deinit();

    try host.project.writeFile("assets/fonts/Pixel.ttf", face_bytes);
    try host.project.setFont(allocator, "Pixel", "assets/fonts/Pixel.ttf");
    try std.testing.expectEqualStrings("assets/fonts/Pixel.ttf", host.project.manifest().fontPath("Pixel").?);
    // The manifest is edited as JSON, so everything else survives.
    try std.testing.expectEqualStrings("FontTest", host.project.manifest().name);
    try std.testing.expectEqualStrings("scenes/main.json", host.project.manifest().default_scene);

    // A second font joins the first rather than replacing the map.
    try host.project.writeFile("assets/fonts/Title.otf", other_bytes);
    try host.project.setFont(allocator, "Title", "assets/fonts/Title.otf");
    try std.testing.expectEqual(@as(usize, 2), host.project.manifest().fontCount());
    try std.testing.expectEqualStrings("assets/fonts/Pixel.ttf", host.project.manifest().fontPath("Pixel").?);

    // `sans` and `mono` are the engine's own faces and may not be taken.
    try std.testing.expectError(error.ReservedFontName, host.project.setFont(allocator, "sans", "assets/fonts/Pixel.ttf"));
    try std.testing.expectError(error.ReservedFontName, host.project.setFont(allocator, "mono", "assets/fonts/Pixel.ttf"));
    try std.testing.expectError(error.InvalidFontName, host.project.setFont(allocator, "", "assets/fonts/Pixel.ttf"));
}

test "a face's bytes stay where they are: the same file added again, the registry emptied, another font under its name" {
    // dvui holds a face by the POINTER to its bytes and reads them when it rasterises a new
    // size: bytes freed under a live window are a crash in a fast build (2026-12-12, the
    // editor died drawing a HUD after a lane's view opened the lane's project).
    fonts.reset();
    defer fonts.reset();
    try fonts.add("Pixel", face_bytes);
    const held = fonts.get("Pixel").?;

    try fonts.add("Pixel", face_bytes);
    try std.testing.expectEqual(held.ptr, fonts.get("Pixel").?.ptr);
    fonts.reset();
    try fonts.add("Pixel", other_bytes);
    try std.testing.expectEqualSlices(u8, face_bytes, held);

    // Opening the same project again keeps no second copy of its fonts.
    fonts.reset();
    try fonts.add("Title", face_bytes);
    try std.testing.expectEqual(held.ptr, fonts.get("Title").?.ptr);
}
