//! **A `.hdr` panorama is a first-class asset** (docs/ASSETS.md → "Where
//! files land", docs/RENDERING.md → "Environment"): `import_asset` copies it
//! to `assets/skies/`, proves it is a Radiance file, and — with a place or a
//! target, which is what a drop on the picture passes — makes it the scene's
//! sky, creating the `Environment` when the scene has none, as ONE `edit:`
//! checkpoint. `list_assets` calls it an `hdri` and counts the sky as a user.
//!
//! Written against the importer that did not know `.hdr`: every test here
//! failed with `InvalidField` ("not a file type this engine knows") or read
//! the kind as `other`. Kinds are compared by NAME so that run compiled.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const hdr = @import("../image/hdr.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A git-backed project and a folder OUTSIDE it holding the files to import.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    outside: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads" });
        errdefer allocator.free(outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = hasGit() });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .outside = outside, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.outside);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn drop(self: *Fixture, name: []const u8, bytes: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.outside, name });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
        return path;
    }

    fn headSubject(self: *Fixture) ![]u8 {
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = &.{ "git", "--git-dir=.git", "--work-tree=.", "log", "-1", "--format=%s" },
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(result.stderr);
        defer allocator.free(result.stdout);
        return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }
};

/// A small, valid 2:1 panorama: a blue top half over a dark bottom.
fn panorama(width: u32) ![]u8 {
    const height = width / 2;
    const rgb = try allocator.alloc(f32, @as(usize, width) * height * 3);
    defer allocator.free(rgb);
    for (0..height) |row| {
        const color: [3]f32 = if (row < height / 2) .{ 0.1, 0.3, 0.9 } else .{ 0.05, 0.04, 0.03 };
        for (0..width) |column| @memcpy(rgb[(row * width + column) * 3 ..][0..3], &color);
    }
    return hdr.encode(allocator, width, height, rgb, .rle);
}

test "a dropped .hdr becomes the sky: copied to assets/skies, the Environment made, one edit checkpoint" {
    // The platformer has no Environment: the drop has to make one.
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    try expectEqual(@as(usize, 0), components.environment_mod.count(&fixture.session.world));
    const bytes = try panorama(64);
    defer allocator.free(bytes);
    const source = try fixture.drop("Dusk Sky.hdr", bytes);
    defer allocator.free(source);

    // What `PreviewPane.dropFiles` sends for a drop on open ground.
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 1, 0, -2 } });
    defer Session.freeImportResult(allocator, result);

    try expectEqualStrings("assets/skies/Dusk_Sky.hdr", result.asset_path);
    try expectEqualStrings("hdri", @tagName(result.kind));
    try expect(fixture.session.project.exists(result.asset_path));
    // The entity it names is the scene's (new) Environment, wearing the file.
    try expectEqual(@as(usize, 1), components.environment_mod.count(&fixture.session.world));
    const sky = components.environment_mod.owner(&fixture.session.world).?;
    try expectEqual(sky, result.entity.?);
    const environment = components.environment_mod.active(&fixture.session.world).?;
    try expectEqual(components.EnvironmentSky.hdri, environment.sky);
    try expectEqualStrings("assets/skies/Dusk_Sky.hdr", environment.getHdri());

    if (hasGit()) {
        const subject = try fixture.headSubject();
        defer allocator.free(subject);
        try expectEqualStrings("edit: Set the sky to Dusk_Sky.hdr", subject);
        // The committed scene carries the sky, so Undo takes file and sky back.
        const committed = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 22);
        defer allocator.free(committed);
        try expect(std.mem.indexOf(u8, committed, "\"hdri\": \"assets/skies/Dusk_Sky.hdr\"") != null);
    }
    // …and `check` reads the file back clean.
    const report = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) std.debug.print("check: {s}\n", .{diagnostic.message});
    }
    try expect(report.ok);
}

test "on a scene that has an Environment, the drop changes its sky and nothing else" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const sky = components.environment_mod.owner(&fixture.session.world).?;
    const before = components.environment_mod.active(&fixture.session.world).?.*;
    const bytes = try panorama(32);
    defer allocator.free(bytes);
    const source = try fixture.drop("sky.hdr", bytes);
    defer allocator.free(source);
    // A drop ON an entity passes it as the target; a sky is the scene's, so
    // the Environment is still the one that changes.
    const cube = fixture.session.findEntityByName("Cube").?;
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .target = cube, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);

    try expectEqual(@as(usize, 1), components.environment_mod.count(&fixture.session.world));
    try expectEqual(sky, result.entity.?);
    const after = components.environment_mod.active(&fixture.session.world).?;
    try expectEqual(components.EnvironmentSky.hdri, after.sky);
    try expectEqualStrings("assets/skies/sky.hdr", after.getHdri());
    // The fog, the intensities and the shadow quality are the person's.
    try expectEqual(before.fog, after.fog);
    try expectEqual(before.sky_intensity, after.sky_intensity);
    try expectEqual(before.shadow_quality, after.shadow_quality);
    // The cube it was dropped on is untouched.
    try expect(fixture.session.world.getComponent(cube, components.MaterialComponent) == null);
}

test "without a place, a .hdr is only copied, and the warning says how to wear it" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const bytes = try panorama(32);
    defer allocator.free(bytes);
    const source = try fixture.drop("sky.hdr", bytes);
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expectEqualStrings("hdri", @tagName(result.kind));
    try expect(result.entity == null);
    try expectEqual(@as(usize, 0), components.environment_mod.count(&fixture.session.world));
    var said = false;
    for (result.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "set_environment") != null) said = true;
    }
    try expect(said);
}

test "a .hdr that is not a Radiance file is refused, and nothing is copied" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const source = try fixture.drop("fake.hdr", "P6\n2 2\n255\n not a sky");
    defer allocator.free(source);
    try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false }));
    try expect(!fixture.session.project.exists("assets/skies/fake.hdr"));
    try expectEqual(@as(usize, 0), components.environment_mod.count(&fixture.session.world));
}

test "a panorama that is not 2:1 is imported with a warning" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    var square: [8 * 8 * 3]f32 = @splat(0.5);
    const bytes = try hdr.encode(allocator, 8, 8, &square, .flat);
    defer allocator.free(bytes);
    const source = try fixture.drop("square.hdr", bytes);
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    var said = false;
    for (result.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "twice as wide as it is tall") != null) said = true;
    }
    try expect(said);
}

test "list_assets calls it an hdri and counts the sky as its user" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const bytes = try panorama(32);
    defer allocator.free(bytes);
    const source = try fixture.drop("sky.hdr", bytes);
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try fixture.ops().saveScene("scenes/main.json");

    const list = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, list);
    var found = false;
    for (list) |summary| {
        if (!std.mem.eql(u8, summary.path, "assets/skies/sky.hdr")) continue;
        found = true;
        try expectEqualStrings("hdri", @tagName(summary.kind));
        try expectEqual(@as(u32, 1), summary.used_by);
    }
    try expect(found);
}
