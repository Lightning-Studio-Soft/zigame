//! The document sheet's reading half (`document_sheet.zig`): what a file
//! opens as, and the files that never open. The pane half — the links, the
//! clicks, the drawing at 1.0 and 1.75 — is `chat_viewers_tests.zig`.
const std = @import("std");
const document_sheet = @import("document_sheet.zig");
const ops = @import("../ops/ops.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A scratch project with a few files of each kind.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    project: ops.Project,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Sheet", .{ .git = false });
        errdefer project.deinit();
        try project.writeFile("DESIGN.md", "# Fox\n\n| Piece | Source |\n|---|---|\n| Fox | Blender |\n");
        try project.writeFile("scripts/fox.lua", "local speed = 2\n\tif speed then\nend\n");
        try project.writeFile("blob.bin", "MZ\x00\x00binary");
        try project.writeFile("art/photo.jpg", jpegSeed("420-35x27.jpg"));
        try project.writeFile("art/broken.jpg", "\xff\xd8\xff");
        try project.writeFile("art/anim.gif", "GIF89a");
        var rgba: [4 * 3 * 4]u8 = @splat(90);
        const picture = try png.encodeRgba(allocator, 4, 3, &rgba);
        defer allocator.free(picture);
        try project.writeFile("art/fox.png", picture);
        return .{ .tmp = tmp, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        self.tmp.cleanup();
    }
};

test "a Markdown file opens as its source, to be rendered" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "DESIGN.md");
    defer sheet.deinit();
    try expectEqual(document_sheet.Kind.markdown, sheet.kind);
    try expectEqualStrings("DESIGN.md", sheet.title);
    try expect(std.mem.startsWith(u8, sheet.text, "# Fox"));
}

test "a text file opens as numbered lines with its tabs expanded" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "scripts\\fox.lua");
    defer sheet.deinit();
    try expectEqual(document_sheet.Kind.text, sheet.kind);
    try expectEqualStrings("scripts/fox.lua", sheet.path);
    try expectEqual(@as(usize, 3), sheet.lines.len);
    try expectEqual(@as(usize, 3), sheet.line_count);
    try expectEqualStrings("    if speed then", sheet.lines[1]);
}

test "an absolute path inside the project opens; one outside it is refused before reading" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const absolute = try std.fs.path.join(allocator, &.{ fixture.project.root, "DESIGN.md" });
    defer allocator.free(absolute);
    var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, absolute);
    defer sheet.deinit();
    try expectEqualStrings("DESIGN.md", sheet.path);

    try std.testing.expectError(error.PathEscapesProject, document_sheet.Sheet.openFile(allocator, &fixture.project, "../outside.md"));
    try std.testing.expectError(error.PathEscapesProject, document_sheet.Sheet.openFile(allocator, &fixture.project, "scripts/../../outside.md"));
    const sibling = try std.fmt.allocPrint(allocator, "{s}-other{c}DESIGN.md", .{ fixture.project.root, std.fs.path.sep });
    defer allocator.free(sibling);
    try std.testing.expectError(error.PathEscapesProject, document_sheet.Sheet.openFile(allocator, &fixture.project, sibling));
}

/// A JPEG from the fuzz corpus: 35 x 27 (`src/image/jpeg_tests.zig`).
fn jpegSeed(name: []const u8) []const u8 {
    for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    @panic("no such seed");
}

test "a PNG or a JPEG opens as its picture; other pictures and binaries say why they do not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "art/fox.png");
        defer sheet.deinit();
        try expectEqual(document_sheet.Kind.picture, sheet.kind);
        try expectEqual(@as(u32, 4), sheet.picture.?.width);
        try expect(sheet.pictureSource() != null);
    }
    {
        var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "art/photo.jpg");
        defer sheet.deinit();
        try expectEqual(document_sheet.Kind.picture, sheet.kind);
        try expectEqual(@as(u32, 35), sheet.picture.?.width);
    }
    for ([_][2][]const u8{ .{ "art/broken.jpg", "could not be read" }, .{ "art/anim.gif", "Only PNG and JPEG" } }) |row| {
        var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, row[0]);
        defer sheet.deinit();
        try expectEqual(document_sheet.Kind.unreadable, sheet.kind);
        try expect(std.mem.indexOf(u8, sheet.problem, row[1]) != null);
    }
    {
        var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "blob.bin");
        defer sheet.deinit();
        try expectEqual(document_sheet.Kind.unreadable, sheet.kind);
        try expect(std.mem.indexOf(u8, sheet.problem, "binary") != null);
    }
}

test "a file that is not there is a sheet that says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "PLAN.md");
    defer sheet.deinit();
    try expectEqual(document_sheet.Kind.unreadable, sheet.kind);
    try expect(std.mem.indexOf(u8, sheet.problem, "PLAN.md is not there") != null);
}

test "a picture the agent saw opens from its bytes, or from the caller's pixels" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var rgba: [8 * 2 * 4]u8 = @splat(30);
    const bytes = try png.encodeRgba(allocator, 8, 2, &rgba);
    defer allocator.free(bytes);
    {
        var sheet = try document_sheet.Sheet.openPicture(allocator, &fixture.project, .{ .caption = "screenshot", .png = bytes });
        defer sheet.deinit();
        try expectEqual(document_sheet.Kind.picture, sheet.kind);
        try expectEqual(@as(u32, 8), sheet.picture.?.width);
    }
    {
        const ds = @import("dvui_ds");
        var sheet = try document_sheet.Sheet.openPicture(allocator, &fixture.project, .{ .caption = "demo", .png = "not a png", .source = ds.Source.pixels(&rgba, 8, 2) });
        defer sheet.deinit();
        try expectEqual(document_sheet.Kind.picture, sheet.kind);
        try expect(sheet.picture == null);
        try expect(sheet.pictureSource() != null);
    }
}

test "a long text file lists its first lines and counts the rest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    for (0..document_sheet.max_listed_lines + 20) |line| try text.writer.print("line {d}\n", .{line});
    try fixture.project.writeFile("notes.txt", text.written());
    var sheet = try document_sheet.Sheet.openFile(allocator, &fixture.project, "notes.txt");
    defer sheet.deinit();
    try expectEqual(document_sheet.max_listed_lines, sheet.lines.len);
    try expectEqual(document_sheet.max_listed_lines + 20, sheet.line_count);
}
