//! A bundled font comes into the project that names it (docs/ASSETS.md →
//! "Bundled fonts"): through `set_theme`, its `fonts`, and a hand edit of the
//! theme; never by opening a project; never over a person's own file.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const bundled = @import("../project/bundled_fonts.zig");
const project_fonts = @import("../project/fonts.zig");
const credits_mod = @import("../assets/credits.zig");
const bundled_font_ops = @import("bundled_font_ops.zig");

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

    /// A fresh project; with `theme`, its `project.json` carries that theme
    /// before the project is opened (what a person's file says).
    fn init(theme: ?[]const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var created = try Project.createWithOptions(allocator, root, "empty", "Fonts", .{ .git = false });
        if (theme) |json| try created.setManifestKey(allocator, "theme", json);
        created.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        project_fonts.reset();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn project(self: *Fixture) *Project {
        return &self.session.project;
    }

    fn read(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    /// Write a file as a person's editor does: staged, then renamed over it.
    fn writeByHand(self: *Fixture, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        const staged = try std.fs.path.join(allocator, &.{ self.root, ".zigame-test-save" });
        defer allocator.free(staged);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = staged, .data = data });
        try std.Io.Dir.cwd().rename(staged, std.Io.Dir.cwd(), path, std.testing.io);
    }

    /// Two watcher scans and the frame's `pump`, as every host runs them.
    fn sync(self: *Fixture) void {
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }
};

/// The project holds `font`'s copy exactly as `project/bundled_fonts.zig` says.
fn expectCopied(fixture: *Fixture, font: *const bundled.Font) !void {
    var buffer: [bundled.max_path_len]u8 = undefined;
    const file_rel = bundled.filePath(&buffer, font);
    try expectEqualStrings(file_rel, fixture.project().manifest().fontPath(font.name) orelse return error.NoFontsEntry);
    const bytes = try fixture.project().readFile(allocator, file_rel, 4 << 20);
    defer allocator.free(bytes);
    try expect(std.mem.eql(u8, bytes, font.ttf));
    var license_buffer: [bundled.max_path_len]u8 = undefined;
    const license = try fixture.read(bundled.licensePath(&license_buffer, font));
    defer allocator.free(license);
    try expectEqualStrings(font.license, license);
    // Drawable at once: the process registry has it.
    try expect(project_fonts.get(font.name) != null);
}

test "set_theme naming a bundled font copies the file, its licence and a credit into the project" {
    var fixture = try Fixture.init(null);
    defer fixture.deinit();
    try fixture.ops().setTheme(.{ .json = "{\"styles\":{\"neon\":{\"font\":\"Monoton\",\"glow\":20}},\"font\":\"Lilita One\"}" });

    try expectCopied(&fixture, bundled.find("Monoton").?);
    try expectCopied(&fixture, bundled.find("Lilita One").?);
    try expectEqualStrings("Monoton", fixture.session.theme.style("neon").?.getFont());
    // Nothing else came in.
    try expect(!fixture.project().exists("assets/fonts/Bungee"));

    // One folder record each: the file and its OFL.txt, under the OFL.
    var diag = credits_mod.Diag{};
    var credits = try credits_mod.read(allocator, fixture.project(), &diag);
    defer credits.deinit();
    const record = credits.covering("assets/fonts/Monoton/Monoton-Regular.ttf") orelse return error.NoCredit;
    try expectEqualStrings("assets/fonts/Monoton/", record.path);
    try expectEqualStrings("OFL-1.1", record.license);
    try expectEqualStrings("Vernon Adams", record.author);
    try expect(std.mem.startsWith(u8, record.source, "https://github.com/google/fonts/tree/"));
    try expect(credits.covering("assets/fonts/Monoton/OFL.txt") != null);
    try expect(fixture.project().exists("CREDITS.md"));

    // Naming it again copies nothing twice and keeps the one record.
    try fixture.ops().setTheme(.{ .json = "{\"font\":\"Monoton\"}" });
    var again = try credits_mod.read(allocator, fixture.project(), &diag);
    defer again.deinit();
    try expectEqual(credits.entries.items.len, again.entries.items.len);
}

test "a project's own font of the same name wins: nothing is copied over it" {
    var fixture = try Fixture.init(null);
    defer fixture.deinit();
    try fixture.project().writeFile("assets/fonts/mine.ttf", "\x00\x01\x00\x00mine");
    try fixture.project().setFont(allocator, "Bungee", "assets/fonts/mine.ttf");
    try fixture.ops().setTheme(.{ .json = "{\"font\":\"Bungee\"}" });
    try expectEqualStrings("assets/fonts/mine.ttf", fixture.project().manifest().fontPath("Bungee").?);
    try expect(!fixture.project().exists("assets/fonts/Bungee"));
    // Listed as the project's own, not as zigame's copy.
    const rows = try fixture.ops().listFonts(allocator);
    defer bundled_font_ops.freeFonts(allocator, rows);
    for (rows) |row| {
        if (std.mem.eql(u8, row.name, "Bungee")) try expectEqual(api.FontEntry.Kind.project, row.kind);
    }
}

test "set_theme's fonts brings a face the theme does not name, and refuses one zigame does not bundle" {
    var fixture = try Fixture.init(null);
    defer fixture.deinit();
    const before = try fixture.read("project.json");
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "\"theme\"") == null);

    try fixture.ops().setTheme(.{ .fonts = &.{ "Creepster", "Press Start 2P" } });
    try expectCopied(&fixture, bundled.find("Creepster").?);
    try expectCopied(&fixture, bundled.find("Press Start 2P").?);
    // Only fonts were asked for: a project with no theme still has none.
    const after = try fixture.read("project.json");
    defer allocator.free(after);
    try expect(std.mem.indexOf(u8, after, "\"theme\"") == null);

    try std.testing.expectError(error.InvalidField, fixture.ops().setTheme(.{ .fonts = &.{"Comic Sans"} }));
    try std.testing.expectError(error.InvalidField, fixture.ops().setTheme(.{ .fonts = &.{"press start 2p"} }));
    try std.testing.expectError(error.InvalidField, fixture.ops().setTheme(.{ .fonts = &.{"sans"} }));
    try expect(fixture.project().manifest().fontPath("Comic Sans") == null);
}

test "a file at the copy's path that is not zigame's is never overwritten" {
    var fixture = try Fixture.init(null);
    defer fixture.deinit();
    try fixture.project().writeFile("assets/fonts/Monoton/Monoton-Regular.ttf", "a person's own file");
    try std.testing.expectError(error.InvalidField, fixture.ops().setTheme(.{ .json = "{\"font\":\"Monoton\"}" }));
    const held = try fixture.read("assets/fonts/Monoton/Monoton-Regular.ttf");
    defer allocator.free(held);
    try expectEqualStrings("a person's own file", held);
    try expect(fixture.project().manifest().fontPath("Monoton") == null);
}

test "a hand edit of the theme naming a bundled font brings it in, as the engine's own write" {
    var fixture = try Fixture.init(null);
    defer fixture.deinit();
    const bytes = try fixture.read("project.json");
    defer allocator.free(bytes);
    // The person's editor adds a theme naming Cinzel, and nothing else.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    const theme = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"styles\":{\"title\":{\"font\":\"Cinzel\"}}}", .{});
    try parsed.object.put(arena.allocator(), "theme", theme);
    var edited: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(parsed, .{ .whitespace = .indent_2 }, &edited.writer);
    try fixture.writeByHand("project.json", edited.written());
    fixture.sync();

    try expectEqual(@as(u32, 1), fixture.session.hot_reload.manifest_reloads);
    try expectEqualStrings("Cinzel", fixture.session.theme.style("title").?.getFont());
    try expectCopied(&fixture, bundled.find("Cinzel").?);
    // The engine's write of project.json is not read back as a second edit.
    fixture.sync();
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.manifest_reloads);
    try expectEqual(@as(u32, 0), fixture.session.hot_reload.manifest_failures);
}

test "opening a project never writes: a bundled name nothing copied stays a name" {
    var fixture = try Fixture.init("{\"font\":\"Bungee\"}");
    defer fixture.deinit();
    try expectEqualStrings("Bungee", fixture.session.theme.getFont());
    try expect(fixture.project().manifest().fontPath("Bungee") == null);
    try expect(!fixture.project().exists("assets/fonts/Bungee"));
    try expect(project_fonts.get("Bungee") == null);
}

test "list_fonts answers the engine's two, the project's own, then every bundled face not yet copied, each once" {
    var fixture = try Fixture.init(null);
    defer fixture.deinit();
    {
        const rows = try fixture.ops().listFonts(allocator);
        defer bundled_font_ops.freeFonts(allocator, rows);
        try expectEqual(2 + bundled.all.len, rows.len);
        try expectEqualStrings("sans", rows[0].name);
        try expectEqual(api.FontEntry.Kind.engine, rows[0].kind);
        try expectEqualStrings("mono", rows[1].name);
        for (rows[2..], bundled.all) |row, font| {
            try expectEqualStrings(font.name, row.name);
            try expectEqualStrings(font.look, row.look);
            try expectEqualStrings("", row.path);
            try expectEqual(api.FontEntry.Kind.bundled, row.kind);
        }
    }
    try fixture.project().writeFile("assets/fonts/Pixel.ttf", "\x00\x01\x00\x00pixel");
    try fixture.project().setFont(allocator, "Pixel", "assets/fonts/Pixel.ttf");
    try fixture.ops().setTheme(.{ .fonts = &.{"Orbitron"} });
    const rows = try fixture.ops().listFonts(allocator);
    defer bundled_font_ops.freeFonts(allocator, rows);
    try expectEqual(2 + 1 + bundled.all.len, rows.len);
    // The project's own, in name order: the copied Orbitron, then Pixel.
    try expectEqualStrings("Orbitron", rows[2].name);
    try expectEqualStrings("assets/fonts/Orbitron/Orbitron-VariableFont_wght.ttf", rows[2].path);
    try expectEqual(api.FontEntry.Kind.bundled, rows[2].kind);
    try expectEqualStrings("Pixel", rows[3].name);
    try expectEqual(api.FontEntry.Kind.project, rows[3].kind);
    for (rows[4..]) |row| try expect(!std.mem.eql(u8, row.name, "Orbitron"));
}

test "set_theme's description names every bundled font, so the agent can pick one without asking" {
    const description = for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "set_theme")) break tool.description;
    } else return error.NoSetThemeTool;
    for (bundled.all) |font| {
        if (std.mem.indexOf(u8, description, font.name) == null) {
            std.debug.print("set_theme's description does not name {s}\n", .{font.name});
            return error.TestUnexpectedResult;
        }
    }
}
