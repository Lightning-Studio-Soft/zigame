//! The ops behind the scene tree's tags and layers (docs/PROJECT_FORMAT.md → "`editor`"): `list_tag_colors` /
//! `set_tag_color` over `project.json` → `editor.tag_colors`, and the
//! `select` op's `filter`, which is how the agent says "select every enemy".
//! Every door — the tree's chip and row menu, `zigame tags` and the MCP tools —
//! is one of these calls, so this is where their rules are pinned.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const tag_colors = @import("../project/tag_colors.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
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

    fn file(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, "project.json", 1 << 20);
    }

    fn spawnTagged(self: *Fixture, name: []const u8, tag: []const u8) !Entity {
        const json = try std.fmt.allocPrint(allocator, "{{\"Tag\":{{\"value\":\"{s}\"}}}}", .{tag});
        defer allocator.free(json);
        return self.ops().spawn(.{ .name = name, .components_json = json });
    }

    /// The row for `tag`, copied out of a fresh `list_tag_colors`.
    fn row(self: *Fixture, tag: []const u8) !RowCopy {
        const list = try self.ops().listTagColors(allocator);
        defer Session.freeTagColors(allocator, list);
        for (list) |entry| {
            if (!std.mem.eql(u8, entry.tag, tag)) continue;
            var out: RowCopy = .{ .color_len = entry.color.len, .saved = entry.saved, .entities = entry.entities };
            @memcpy(out.color[0..entry.color.len], entry.color);
            @memcpy(&out.hex, entry.hex[0..7]);
            return out;
        }
        std.debug.print("no row for tag \"{s}\"\n", .{tag});
        return error.NoSuchTag;
    }
};

/// One `list_tag_colors` row, owned by the test.
const RowCopy = struct {
    color: [16]u8 = @splat(0),
    color_len: usize,
    hex: [7]u8 = @splat(0),
    saved: bool,
    entities: u32,

    fn colorText(self: *const RowCopy) []const u8 {
        return self.color[0..self.color_len];
    }
};

test "list_tag_colors answers every tag of the open scene, sorted, with counts and an automatic colour" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    _ = try fixture.spawnTagged("Goblin", "enemy");
    _ = try fixture.spawnTagged("Orc", "enemy");
    _ = try fixture.spawnTagged("Hero", "player");
    _ = try fixture.ops().spawn(.{ .name = "Untagged" });

    const list = try fixture.ops().listTagColors(allocator);
    defer Session.freeTagColors(allocator, list);
    try expectEqual(@as(usize, 2), list.len);
    try expectEqualStrings("enemy", list[0].tag);
    try expectEqual(@as(u32, 2), list[0].entities);
    try expect(!list[0].saved);
    try expectEqualStrings(tag_colors.automatic("enemy").name, list[0].color);
    var hex: [7]u8 = undefined;
    try expectEqualStrings(tag_colors.automatic("enemy").rgb.hex(&hex), list[0].hex);
    try expectEqualStrings("player", list[1].tag);
    try expectEqual(@as(u32, 1), list[1].entities);
}

test "set_tag_color lands in project.json, the live manifest and a reopened project, and keeps the rest of editor" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.session.project.setManifestKey(allocator, "editor", "{\"snap\":{\"grid\":0.25},\"future\":{\"keep\":true}}");
    _ = try fixture.spawnTagged("Goblin", "enemy");

    try fixture.ops().setTagColor(.{ .tag = "enemy", .color = "Red" });
    try fixture.ops().setTagColor(.{ .tag = "loot", .color = "#C0C0C0" });

    const saved = try fixture.file();
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"enemy\": \"red\"") != null);
    try expect(std.mem.indexOf(u8, saved, "\"loot\": \"#c0c0c0\"") != null);
    try expect(std.mem.indexOf(u8, saved, "\"future\"") != null);
    try expect(std.mem.indexOf(u8, saved, "\"grid\": 0.25") != null);
    // The LIVE manifest: what the tree reads every frame.
    try expect(tag_colors.resolve(fixture.session.project.manifest().editor, "enemy").saved);

    // A saved tag nothing in the scene carries is still listed: the file says
    // something about it.
    const loot = try fixture.row("loot");
    try expect(loot.saved);
    try expectEqual(@as(u32, 0), loot.entities);
    try expectEqualStrings("#c0c0c0", &loot.hex);
    const enemy = try fixture.row("enemy");
    try expectEqualStrings("red", enemy.colorText());

    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    try expectEqualStrings("red", tag_colors.resolve(reopened.manifest().editor, "enemy").color);
}

test "set_tag_color refuses a bad tag or colour and leaves the file byte for byte" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.ops().setTagColor(.{ .tag = "enemy", .color = "red" });
    const before = try fixture.file();
    defer allocator.free(before);
    for ([_]api.TagColorRequest{
        .{ .tag = "enemy", .color = "chartreuse" },
        .{ .tag = "enemy", .color = "#fff" },
        .{ .tag = "", .color = "red" },
        .{ .tag = "a-tag-that-is-far-too-long-to-fit", .color = "red" },
        .{ .tag = "bad\x01tag", .color = "red" },
    }) |bad| try expectError(error.InvalidField, fixture.ops().setTagColor(bad));
    const after = try fixture.file();
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

test "auto or null puts a tag back to its automatic colour, and the last one takes tag_colors with it" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.ops().setTagColor(.{ .tag = "enemy", .color = "red" });
    try fixture.ops().setTagColor(.{ .tag = "loot", .color = "blue" });
    try fixture.ops().setTagColor(.{ .tag = "enemy", .color = "auto" });
    {
        const saved = try fixture.file();
        defer allocator.free(saved);
        try expect(std.mem.indexOf(u8, saved, "\"enemy\"") == null);
        try expect(std.mem.indexOf(u8, saved, "\"loot\": \"blue\"") != null);
    }
    try fixture.ops().setTagColor(.{ .tag = "loot" });
    const saved = try fixture.file();
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "tag_colors") == null);
}

test "a tag colour is editor data: it may be set while the game plays, and play does not undo it" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);
    try fixture.ops().setTagColor(.{ .tag = "static", .color = "teal" });
    try fixture.ops().setPlayState(.stopped);
    try expectEqualStrings("teal", tag_colors.resolve(fixture.session.project.manifest().editor, "static").color);
}

test "a tag colour set from another thread goes through the owner's mailbox" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        listed: usize = 0,

        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            ops.setTagColor(.{ .tag = "enemy", .color = "pink" }) catch |err| {
                self.failed = err;
                return;
            };
            const list = ops.listTagColors(allocator) catch |err| {
                self.failed = err;
                return;
            };
            defer Session.freeTagColors(allocator, list);
            self.listed = list.len;
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(worker.failed == null);
    try expectEqual(@as(usize, 1), worker.listed);
    try expectEqualStrings("pink", tag_colors.resolve(fixture.session.project.manifest().editor, "enemy").color);
}

// ─── select with a filter ──────────────────────────────────────────────────

test "select with a filter takes every entity the tree's filter matches, in id order, and the selection says so" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const goblin = try fixture.spawnTagged("Goblin", "enemy");
    _ = try fixture.spawnTagged("Coin", "coin");
    const orc = try fixture.spawnTagged("Orc", "Enemy");

    try fixture.ops().select(.{ .entities = &.{}, .filter = "@enemy" });
    const selection = try fixture.ops().getSelection(allocator);
    defer Session.freeSelection(allocator, selection);
    try std.testing.expectEqualSlices(Entity, &.{ goblin, orc }, selection.entities);
    try expectEqual(@as(?Entity, goblin), selection.primary);

    // A primary from among the matches is honoured; one outside them is not.
    try fixture.ops().select(.{ .entities = &.{}, .filter = "@enemy", .primary = orc });
    const again = try fixture.ops().getSelection(allocator);
    defer Session.freeSelection(allocator, again);
    try expectEqual(@as(?Entity, orc), again.primary);
}

test "select by collision layer: %player finds the colliders and character bodies on it" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const hero = try fixture.ops().spawn(.{ .name = "Hero", .components_json = "{\"CharacterBody\":{\"layer\":\"player\"}}" });
    const shield = try fixture.ops().spawn(.{ .name = "Shield", .components_json = "{\"Collider\":{\"shape\":\"sphere\",\"layer\":\"player\"}}" });
    _ = try fixture.ops().spawn(.{ .name = "Wall", .components_json = "{\"Collider\":{\"shape\":\"box\"}}" });
    try fixture.ops().select(.{ .entities = &.{}, .filter = "%player" });
    const selection = try fixture.ops().getSelection(allocator);
    defer Session.freeSelection(allocator, selection);
    try std.testing.expectEqualSlices(Entity, &.{ hero, shield }, selection.entities);
}

test "select refuses a filter with entities, or a filter that names nothing to match" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const goblin = try fixture.spawnTagged("Goblin", "enemy");
    try expectError(error.InvalidField, fixture.ops().select(.{ .entities = &.{goblin}, .filter = "@enemy" }));
    try expectError(error.InvalidField, fixture.ops().select(.{ .entities = &.{}, .filter = "" }));
    try expectError(error.InvalidField, fixture.ops().select(.{ .entities = &.{}, .filter = "@" }));
    // A filter nothing matches is an answer, not an error: nothing selected.
    try fixture.ops().select(.{ .entities = &.{}, .filter = "@dragon" });
    const selection = try fixture.ops().getSelection(allocator);
    defer Session.freeSelection(allocator, selection);
    try expectEqual(@as(usize, 0), selection.entities.len);
}
