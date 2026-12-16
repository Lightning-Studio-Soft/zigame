//! `get_art_style` / `set_art_style` (docs/RENDERING.md → "Art styles"):
//! one op that dresses the whole project in a style as ONE `edit:`
//! checkpoint Undo reverts, that another style replaces exactly, that `none`
//! takes back byte for byte, that reaches the levels on disk and the prefab
//! files, and that new things follow. These run real `git` in a temporary
//! project, as `undo_redo_tests.zig` does.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const art_style_ops = @import("art_style_ops.zig");
const art_styles = @import("../project/art_styles.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// A project made from `template` (git on), its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = true });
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

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// A project file's bytes right now. Caller frees.
    fn file(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 4 << 20);
    }

    /// Apply a style; the answer, parsed. Caller deinits.
    fn apply(self: *Fixture, style: []const u8) !std.json.Parsed(std.json.Value) {
        const answer = try self.ops().setArtStyle(allocator, .{ .style = style });
        defer allocator.free(answer);
        return std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
    }

    /// Let the watcher see what git rewrote, and the session apply it (an
    /// undo's project.json and prefabs come back through hot reload).
    fn settle(self: *Fixture) void {
        const watcher = self.session.watcher orelse return;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }

    /// Every file the style may write, read now: the scenes, the manifest.
    fn snapshot(self: *Fixture, rels: []const []const u8) ![][]u8 {
        const copies = try allocator.alloc([]u8, rels.len);
        var filled: usize = 0;
        errdefer {
            for (copies[0..filled]) |bytes| allocator.free(bytes);
            allocator.free(copies);
        }
        for (rels, copies) |rel, *slot| {
            slot.* = try self.file(rel);
            filled += 1;
        }
        return copies;
    }
};

fn freeSnapshot(copies: [][]u8) void {
    for (copies) |bytes| allocator.free(bytes);
    allocator.free(copies);
}

fn expectSameFiles(rels: []const []const u8, want: [][]u8, got: [][]u8) !void {
    for (rels, want, got) |rel, expected, actual| {
        if (!std.mem.eql(u8, expected, actual)) {
            std.debug.print("{s} differs:\n--- expected\n{s}\n--- got\n{s}\n", .{ rel, expected, actual });
            return error.TestUnexpectedResult;
        }
    }
}

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// The newest commit's subject in the project at `root`. Caller frees.
fn lastSubject(root: []const u8) ![]u8 {
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "-C", root, "log", "-1", "--format=%s" } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
}

const finished_game_files = [_][]const u8{ "project.json", "scenes/main.json", "scenes/level1.json", "scenes/level2.json", "scenes/level3.json" };

test "set_art_style dresses every level and project.json as ONE edit: checkpoint, and undo takes it all back" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("platformer_game");
    defer fixture.deinit();
    const before = try fixture.snapshot(&finished_game_files);
    defer freeSnapshot(before);

    var answer = try fixture.apply("toon");
    defer answer.deinit();
    const root = answer.value.object;
    try expectEqualStrings("toon", root.get("style").?.string);
    try expect(root.get("changed").?.bool);
    try expect(root.get("checkpoint").? == .object);
    try expect(root.get("project_json").?.bool);
    // The levels the start scene does not hold were written on disk; level 1
    // is loaded under it (its SubScenes), so it took the style in memory and
    // the checkpoint saved it.
    const others = root.get("other_scenes").?.array.items;
    try expectEqual(@as(usize, 2), others.len);
    try expectEqualStrings("scenes/level2.json", others[0].string);
    try expectEqualStrings("scenes/level3.json", others[1].string);
    try expectEqualStrings("rounded", root.get("hints").?.object.get("ui_theme").?.string);

    // One commit, `edit: Art style: Toon`.
    const subject = try lastSubject(fixture.root);
    defer allocator.free(subject);
    try expectEqualStrings("edit: Art style: Toon", subject);

    // project.json names it and carries its post stages.
    try expectEqual(art_styles.Style.toon, art_style_ops.current(fixture.session).?);
    const settings = fixture.session.project.manifest().rendering.?.post_process.?;
    try expectEqual(@as(f32, 1.1), settings.saturation);
    // A level on disk wears it: toon surfaces and outlines.
    for ([_][]const u8{ "scenes/level1.json", "scenes/level2.json" }) |rel| {
        const level = try fixture.file(rel);
        defer allocator.free(level);
        try expect(std.mem.indexOf(u8, level, "\"model\": \"toon\"") != null);
        try expect(std.mem.indexOf(u8, level, "\"Outline\"") != null);
        try expect(std.mem.indexOf(u8, level, "\"PostProcess\"") != null);
    }
    const level = try fixture.file("scenes/level3.json");
    defer allocator.free(level);
    try expect(std.mem.indexOf(u8, level, "\"model\": \"toon\"") != null);
    try expect(std.mem.indexOf(u8, level, "\"Outline\"") != null);
    try expect(std.mem.indexOf(u8, level, "\"PostProcess\"") != null);

    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    fixture.settle();
    const after_undo = try fixture.snapshot(&finished_game_files);
    defer freeSnapshot(after_undo);
    try expectSameFiles(&finished_game_files, before, after_undo);
    try expect(art_style_ops.current(fixture.session) == null);
}

test "another style replaces the first exactly, and none gives the project back byte for byte" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("platformer_game");
    defer fixture.deinit();
    const original = try fixture.snapshot(&finished_game_files);
    defer freeSnapshot(original);

    var toon = try fixture.apply("toon");
    toon.deinit();
    const toon_files = try fixture.snapshot(&finished_game_files);
    defer freeSnapshot(toon_files);

    for ([_][]const u8{ "pixel", "anime", "realistic", "retro", "comic", "painterly", "low_poly" }) |other| {
        var replaced = try fixture.apply(other);
        replaced.deinit();
        var again = try fixture.apply("toon");
        again.deinit();
        const back = try fixture.snapshot(&finished_game_files);
        defer freeSnapshot(back);
        try expectSameFiles(&finished_game_files, toon_files, back);
    }

    var cleared = try fixture.apply("none");
    defer cleared.deinit();
    try expectEqualStrings("toon", cleared.value.object.get("previous").?.string);
    const plain = try fixture.snapshot(&finished_game_files);
    defer freeSnapshot(plain);
    try expectSameFiles(&finished_game_files, original, plain);
    try expect(art_style_ops.current(fixture.session) == null);
}

test "check stays clean under every style" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const baseline = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, baseline);
    for (art_styles.choice_names) |name| {
        var answer = try fixture.apply(name);
        answer.deinit();
        const result = try fixture.ops().check(allocator);
        defer Session.freeCheckResult(allocator, result);
        if (result.diagnostics.len != baseline.diagnostics.len) {
            for (result.diagnostics) |diagnostic| std.debug.print("{s}: {s}: {s}\n", .{ name, diagnostic.path orelse "-", diagnostic.message });
            return error.TestUnexpectedResult;
        }
        try expectEqual(baseline.ok, result.ok);
    }
}

test "check warns about an art_style this engine does not draw, and the project still opens" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const manifest = try fixture.file("project.json");
    defer allocator.free(manifest);
    const edited = try std.mem.replaceOwned(u8, allocator, manifest, "\"name\"", "\"art_style\": {\"style\": \"watercolour\"},\n  \"name\"");
    defer allocator.free(edited);
    try fixture.session.project.replaceManifest(edited);
    try expect(art_style_ops.current(fixture.session) == null);
    const result = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var warned = false;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity == .warn and std.mem.indexOf(u8, diagnostic.message, "art_style") != null) warned = true;
    }
    try expect(warned);
}

test "a style is refused while playing, and an unknown name is refused before anything changes" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const before = try fixture.file("project.json");
    defer allocator.free(before);
    try expectError(error.InvalidField, fixture.ops().setArtStyle(allocator, .{ .style = "watercolour" }));
    try expectError(error.InvalidField, fixture.ops().setArtStyle(allocator, .{ .style = "Toon" }));
    try fixture.ops().setPlayState(.playing);
    try expectError(error.PlayInProgress, fixture.ops().setArtStyle(allocator, .{ .style = "toon" }));
    try fixture.ops().setPlayState(.stopped);
    const after = try fixture.file("project.json");
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

test "prefab files take the style, so their instances carry no override and a level loads them dressed" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const crate = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"#b07a45\"}}" });
    const made = try ops.makePrefab(allocator, .{ .entity = crate, .path = "prefabs/crate.json" });
    defer Session.freeMadePrefab(allocator, made);
    // A level elsewhere uses it too.
    try fixture.session.project.writeFile("scenes/level.json",
        \\{"zigame_scene": 1, "entities": [{"id": 1, "name": "Crate", "parent": null, "prefab": "prefabs/crate.json", "components": {}}]}
    );
    const checkpoint = try ops.checkpoint(allocator, .{ .summary = "a crate prefab" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    // Opened again, as a person finds it: the live instance is expanded from
    // the prefab's text as it was (`Session.prefabs` keeps it for the save's diff).
    try ops.loadScene("scenes/main.json");
    try expect(fixture.session.world.isAlive(crate));

    var answer = try fixture.apply("comic");
    defer answer.deinit();
    const root = answer.value.object;
    try expectEqual(@as(usize, 1), root.get("prefabs").?.array.items.len);
    try expectEqualStrings("prefabs/crate.json", root.get("prefabs").?.array.items[0].string);

    // The file is dressed…
    const prefab_text = try fixture.file("prefabs/crate.json");
    defer allocator.free(prefab_text);
    try expect(std.mem.indexOf(u8, prefab_text, "\"model\": \"toon\"") != null);
    try expect(std.mem.indexOf(u8, prefab_text, "\"Outline\"") != null);
    // …the live instance follows it…
    const live = fixture.session.world.getComponent(crate, components.MaterialComponent) orelse return error.NotDressed;
    try expect(live.keep_base);
    try expect(fixture.session.world.hasComponent(crate, components.Outline));
    // …and neither scene writes the style as an override of the prefab.
    for ([_][]const u8{ "scenes/main.json", "scenes/level.json" }) |rel| {
        const text = try fixture.file(rel);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "\"Material\"") != null or std.mem.indexOf(u8, text, "\"Outline\"") != null) {
            std.debug.print("{s} carries the style as an override:\n{s}\n", .{ rel, text });
            return error.TestUnexpectedResult;
        }
    }
}

test "spawn, instantiate and a placed import in a styled project wear the style; what spawn names wins" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    var answer = try fixture.apply("anime");
    answer.deinit();
    const ink = art_styles.look(.{ .style = .anime }).ink.?;

    const ball = try ops.spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"orange\"}}" });
    const surface = fixture.session.world.getComponent(ball, components.MaterialComponent) orelse return error.NotDressed;
    try expectEqual(components.MaterialModel.toon, surface.model);
    try expect(surface.keep_base);
    try expect(art_styles.sameValue(components.Outline, fixture.session.world.getComponent(ball, components.Outline).?, &ink));

    // A request that names a Material and an Outline keeps them.
    const glass = try ops.spawn(.{ .name = "Glass", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Material\":{\"model\":\"pbr\",\"roughness\":0.1},\"Outline\":{\"width\":7}}" });
    const glass_surface = fixture.session.world.getComponent(glass, components.MaterialComponent).?;
    try expectEqual(components.MaterialModel.pbr, glass_surface.model);
    try expectEqual(@as(f32, 0.1), glass_surface.roughness);
    try expectEqual(@as(f32, 7), fixture.session.world.getComponent(glass, components.Outline).?.width);

    // The ground (a plane) takes the surface and no line; a light takes nothing.
    const floor = try ops.spawn(.{ .name = "Floor", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\"}}" });
    try expect(fixture.session.world.hasComponent(floor, components.MaterialComponent));
    try expect(!fixture.session.world.hasComponent(floor, components.Outline));
    const lamp = try ops.spawn(.{ .name = "Lamp", .components_json = "{\"Transform\":{},\"Light\":{}}" });
    try expect(!fixture.session.world.hasComponent(lamp, components.MaterialComponent));

    // An instance of a prefab made before the style is dressed as it lands.
    try fixture.session.project.writeFile("prefabs/rock.json",
        \\{"zigame_scene": 1, "entities": [{"id": 1, "name": "Rock", "parent": null, "components": {"Transform": {}, "MeshRenderer": {"mesh": "cone", "material": "ground"}}}]}
    );
    const rock = try ops.instantiate(.{ .path = "prefabs/rock.json", .position = .{ 2, 0, 0 } });
    try expect(fixture.session.world.hasComponent(rock, components.Outline));
    try expectEqual(components.MaterialModel.toon, fixture.session.world.getComponent(rock, components.MaterialComponent).?.model);

    // `none` again: new things are plain.
    var cleared = try fixture.apply("none");
    cleared.deinit();
    const plain = try ops.spawn(.{ .name = "Plain", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    try expect(!fixture.session.world.hasComponent(plain, components.MaterialComponent));
    try expect(!fixture.session.world.hasComponent(plain, components.Outline));
}

test "get_art_style lists every style with its values and hints, and the one the project wears" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const plain = try fixture.ops().getArtStyle(allocator);
    defer allocator.free(plain);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, plain, .{});
    defer parsed.deinit();
    try expect(parsed.value.object.get("style").? == .null);
    const styles = parsed.value.object.get("styles").?.array.items;
    try expectEqual(art_styles.looks.len, styles.len);
    for (styles, art_styles.looks) |entry, look| {
        try expectEqualStrings(@tagName(look.style.?), entry.object.get("name").?.string);
        try expect(entry.object.get("hints").?.object.get("assets").?.string.len > 20);
    }
    // Pixel art's post: the block size, the palette, the dither.
    const pixel = styles[@backingInt(art_styles.Style.pixel)].object.get("post_process").?.object;
    try expectEqual(@as(i64, 6), pixel.get("pixelate").?.integer);
    try expectEqual(@as(i64, 10), pixel.get("posterize").?.integer);

    var answer = try fixture.apply("pixel");
    answer.deinit();
    const styled = try fixture.ops().getArtStyle(allocator);
    defer allocator.free(styled);
    try expect(std.mem.indexOf(u8, styled, "\"style\": \"pixel\"") != null);
}

test "the set_art_style tool offers exactly the names the op accepts" {
    const tool = for (api.tools) |entry| {
        if (std.mem.eql(u8, entry.name, "set_art_style")) break entry;
    } else return error.NoTool;
    var schema = try std.json.parseFromSlice(std.json.Value, allocator, tool.input_schema, .{});
    defer schema.deinit();
    const offered = schema.value.object.get("properties").?.object.get("style").?.object.get("enum").?.array.items;
    try expectEqual(art_styles.choice_names.len, offered.len);
    for (offered, art_styles.choice_names) |value, name| try expectEqualStrings(name, value.string);
    try expect(tool.mutates and !tool.requires_user_interaction);
}

test "none's project.json patch takes out only what a style wrote" {
    // Nothing but a style's fallback: the whole rendering block goes.
    const style_only =
        \\{"name":"x","art_style":{"style":"toon"},"rendering":{"post_process":{"bloom":0.1,"saturation":1.1,"fxaa":true}}}
    ;
    const cleared = try art_style_ops.projectPatch(allocator, style_only, .none);
    defer allocator.free(cleared);
    try expectEqualStrings("{\"art_style\":null,\"rendering\":null}", cleared);
    // The person's exposure stays; the style's fields go.
    const mixed =
        \\{"name":"x","rendering":{"post_process":{"exposure":1.5,"bloom":0.1}}}
    ;
    const kept = try art_style_ops.projectPatch(allocator, mixed, .none);
    defer allocator.free(kept);
    try expectEqualStrings("{\"art_style\":null,\"rendering\":{\"post_process\":{\"bloom\":null}}}", kept);
    // No fallback at all: only the key.
    const bare = try art_style_ops.projectPatch(allocator, "{\"name\":\"x\"}", .none);
    defer allocator.free(bare);
    try expectEqualStrings("{\"art_style\":null}", bare);
}
