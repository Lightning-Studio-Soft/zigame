//! Keep what you tuned while playing: the log a person's
//! play-mode edits land in, and the three ops that settle it —
//! `list_play_changes`, `keep_play_changes`, `discard_play_changes`.
//!
//! The op tests run real `git` in a temporary project, because Keep's whole
//! promise is "one `edit:` checkpoint Undo can revert", and only git can say
//! whether it kept it. They read the answer out of git and out of the world,
//! never out of the op's own return value alone.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const play_changes = @import("play_changes.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = play_changes.Entity;
const PlayEditLog = play_changes.PlayEditLog;
const PlayEdit = play_changes.PlayEdit;
const PlayEditKind = play_changes.PlayEditKind;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

// ─── The log ────────────────────────────────────────────────────────────────

test "play edits coalesce per entity, component and field" {
    var log: PlayEditLog = .{};
    try std.testing.expect(log.isEmpty());

    // A slider dragged: one entry, the last value.
    log.record(3, "RigidBody", "{\"restitution\":0.5}");
    log.record(3, "RigidBody", "{\"restitution\":0.8}");
    try std.testing.expectEqual(@as(usize, 1), log.count());
    try std.testing.expectEqualStrings("{\"restitution\":0.8}", log.slice()[0].json());

    // A different FIELD of the same component is a second entry, not a clobber.
    log.record(3, "RigidBody", "{\"mass\":2}");
    try std.testing.expectEqual(@as(usize, 2), log.count());

    // A different entity, and a different component, likewise.
    log.record(4, "RigidBody", "{\"restitution\":0.1}");
    log.record(3, "Transform", "{\"position\":[1,2,3]}");
    try std.testing.expectEqual(@as(usize, 4), log.count());
    try std.testing.expectEqualStrings("Transform", log.slice()[3].componentName());
    try std.testing.expectEqual(@as(Entity, 3), log.slice()[3].entity);

    log.clear();
    try std.testing.expect(log.isEmpty());
}

test "a component removed while playing is kept as a removal, not as a write" {
    var log: PlayEditLog = .{};

    // The drawer edited a field, then took the whole component off. Keeping
    // both would re-add the component with defaults and then remove it; only
    // the removal describes what the person did.
    log.record(3, "RigidBody", "{\"restitution\":0.8}");
    log.record(3, "Transform", "{\"position\":[1,2,3]}");
    log.recordRemoval(3, "RigidBody");
    try std.testing.expectEqual(@as(usize, 2), log.count());
    try std.testing.expectEqualStrings("Transform", log.slice()[0].componentName());
    try std.testing.expectEqual(PlayEditKind.set, log.slice()[0].kind);
    try std.testing.expectEqualStrings("RigidBody", log.slice()[1].componentName());
    try std.testing.expectEqual(PlayEditKind.remove, log.slice()[1].kind);
    try std.testing.expectEqualStrings("", log.slice()[1].json());

    // A write AFTER the removal (the component was added back) is its own
    // entry: the removal already happened and both have to be replayed.
    log.record(3, "RigidBody", "{\"mass\":2}");
    try std.testing.expectEqual(@as(usize, 3), log.count());
    try std.testing.expectEqual(PlayEditKind.remove, log.slice()[1].kind);
    try std.testing.expectEqual(PlayEditKind.set, log.slice()[2].kind);

    // Removing the same component twice is still one entry.
    log.recordRemoval(3, "RigidBody");
    try std.testing.expectEqual(@as(usize, 2), log.count());
    try std.testing.expectEqual(PlayEditKind.remove, log.slice()[1].kind);

    // Another entity's component of the same name is untouched.
    log.record(4, "RigidBody", "{\"mass\":9}");
    log.recordRemoval(3, "RigidBody");
    try std.testing.expectEqual(@as(usize, 3), log.count());
    try std.testing.expectEqual(@as(Entity, 4), log.slice()[1].entity);
}

test "a play edit too big to keep is dropped, and the log says it overflowed" {
    var log: PlayEditLog = .{};
    // Only the LENGTH matters to `record`, so this need not be valid JSON.
    const huge: [PlayEdit.json_bytes + 8]u8 = @splat('y');
    log.record(1, "Transform", &huge);
    try std.testing.expect(log.isEmpty());

    var entity: Entity = 0;
    while (entity < PlayEditLog.capacity + 3) : (entity += 1) {
        log.record(entity + 1, "Transform", "{\"position\":[0,0,0]}");
    }
    try std.testing.expectEqual(PlayEditLog.capacity, log.count());
    try std.testing.expect(log.overflowed);
}

test "a scene key names a path, and no path is no scene" {
    try expectEqual(@as(u64, 0), play_changes.sceneKey(null));
    try expect(play_changes.sceneKey("scenes/main.json") != 0);
    try expectEqual(play_changes.sceneKey("scenes/main.json"), play_changes.sceneKey("scenes/main.json"));
    try expect(play_changes.sceneKey("scenes/main.json") != play_changes.sceneKey("scenes/level2.json"));
}

// ─── The ops ────────────────────────────────────────────────────────────────

/// True when this machine has a usable `git`. A test that cannot run git is
/// skipped, not failed (the rule `undo_redo_tests.zig` set).
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A project with its default scene loaded and one lamp in it — committed when
/// the project has git, so every later checkpoint is measured against a clean
/// tree.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    lamp: Entity,

    fn init(with_git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = with_git });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const lamp = try session.ops().spawn(.{
            .name = "Lamp",
            .components_json = "{\"Transform\":{\"position\":[1,2,3]},\"Light\":{\"intensity\":1},\"Spinner\":{}}",
        });
        var fixture: Fixture = .{ .tmp = tmp, .root = root, .session = session, .lamp = lamp };
        if (with_git) {
            const placed = try session.ops().checkpoint(allocator, .{ .summary = "placed the lamp", .kind = .direct_edit });
            Session.freeCheckpointResult(allocator, placed);
            try expect(try fixture.treeIsClean());
        }
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn intensity(self: *Fixture, entity: Entity) f32 {
        const light = self.session.world.getComponent(entity, components.LightComponent) orelse return -1;
        return light.intensity;
    }

    /// Exactly what the drawer does with a committed field while the scene is
    /// playing: write it through the op, then write it down for Keep
    /// (`inspect_drawer.recordPlayEdit`).
    fn tuneWhilePlaying(self: *Fixture, entity: Entity, component: []const u8, fields_json: []const u8) !void {
        try expect(self.session.play_state != .stopped);
        try self.ops().setComponent(.{ .entity = entity, .component = component, .fields_json = fields_json });
        self.session.play_changes.record(entity, component, fields_json);
    }

    /// `git <args…>` in the project, stdout. The caller frees.
    fn git(self: *Fixture, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "git");
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        try expect(result.term.success());
        return result.stdout;
    }

    /// HEAD's subject, trimmed. The caller frees.
    fn headSubject(self: *Fixture) ![]u8 {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        return allocator.dupe(u8, std.mem.trim(u8, raw, " \r\n"));
    }

    fn commitCount(self: *Fixture) !usize {
        const raw = try self.git(&.{ "rev-list", "--count", "HEAD" });
        defer allocator.free(raw);
        return std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \r\n"), 10);
    }

    fn treeIsClean(self: *Fixture) !bool {
        const status = try self.git(&.{ "status", "--porcelain" });
        defer allocator.free(status);
        return std.mem.trim(u8, status, " \r\n").len == 0;
    }
};

test "a play-mode change is listed, and Keep re-applies it after Stop as ONE edit: checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const ops = fixture.ops();

    try ops.setPlayState(.playing);
    try fixture.tuneWhilePlaying(fixture.lamp, "Light", "{\"intensity\":7}");

    // Listed while it is still being written, with the entity's own name.
    {
        const list = try ops.listPlayChanges(allocator);
        defer Session.freePlayChanges(allocator, list);
        try expect(list.playing);
        try expectEqual(@as(usize, 1), list.changes.len);
        const change = list.changes[0];
        try expectEqual(fixture.lamp, change.entity);
        try expectEqualStrings("Lamp", change.name);
        try expectEqualStrings("Light", change.component);
        try expectEqual(api.PlayChangeKind.set, change.kind);
        try expectEqualStrings("{\"intensity\":7}", change.fields_json);
    }
    // Keep refuses while playing: the world it would write into is the one
    // Stop is about to throw away.
    try expectError(error.PlayInProgress, ops.keepPlayChanges(allocator));

    // Stop restores the world as it always has…
    try ops.setPlayState(.stopped);
    try expectEqual(@as(f32, 1), fixture.intensity(fixture.lamp));
    // …and the list survives it: that is the whole point of it.
    {
        const list = try ops.listPlayChanges(allocator);
        defer Session.freePlayChanges(allocator, list);
        try expect(!list.playing);
        try expectEqual(@as(usize, 1), list.changes.len);
    }

    const before = try fixture.commitCount();
    const kept = try ops.keepPlayChanges(allocator);
    defer Session.freeKeptPlayChanges(allocator, kept);
    try expectEqual(@as(u32, 1), kept.kept);
    try expectEqual(@as(u32, 0), kept.skipped);
    try expectEqualStrings("Kept 1 play-mode change", kept.summary);
    try expect(kept.checkpoint_error == null);
    try expectEqual(@as(usize, 40), kept.commit.len);

    // The world has the tuned value, and git has exactly ONE new commit, the
    // person's (`edit:`), carrying it — nothing left dirty behind it.
    try expectEqual(@as(f32, 7), fixture.intensity(fixture.lamp));
    try expectEqual(before + 1, try fixture.commitCount());
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Kept 1 play-mode change", subject);
    try expect(try fixture.treeIsClean());
    {
        const patch = try fixture.git(&.{ "show", "--format=", "-U0", "HEAD" });
        defer allocator.free(patch);
        try expect(std.mem.indexOf(u8, patch, "\"intensity\": 7") != null);
    }

    // Kept is kept: the list is empty, and a second Keep commits nothing.
    {
        const list = try ops.listPlayChanges(allocator);
        defer Session.freePlayChanges(allocator, list);
        try expectEqual(@as(usize, 0), list.changes.len);
    }
    const again = try ops.keepPlayChanges(allocator);
    defer Session.freeKeptPlayChanges(allocator, again);
    try expectEqual(@as(u32, 0), again.kept);
    try expectEqualStrings("", again.commit);
    try expectEqual(before + 1, try fixture.commitCount());
}

test "Keep replays a removal as a removal, and skips a change whose entity is gone" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const ops = fixture.ops();
    const crate = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Light\":{}}" });

    try ops.setPlayState(.playing);
    // The drawer's `×` while playing: the component comes off, and it is the
    // removal that is written down (`PlayEditLog.recordRemoval`).
    try ops.removeComponent(fixture.lamp, "Spinner");
    fixture.session.play_changes.recordRemoval(fixture.lamp, "Spinner");
    try fixture.tuneWhilePlaying(crate, "Light", "{\"intensity\":4}");
    try ops.setPlayState(.stopped);
    try expect(fixture.session.world.getComponent(fixture.lamp, components.Spinner) != null);

    // The crate is deleted before anyone presses Keep.
    try ops.destroy(crate);

    const kept = try ops.keepPlayChanges(allocator);
    defer Session.freeKeptPlayChanges(allocator, kept);
    try expectEqual(@as(u32, 1), kept.kept);
    try expectEqual(@as(u32, 1), kept.skipped);
    try expect(fixture.session.world.getComponent(fixture.lamp, components.Spinner) == null);
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Kept 1 play-mode change", subject);
}

test "Discard forgets the list and leaves the world Stop restored" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const ops = fixture.ops();

    try ops.setPlayState(.playing);
    try fixture.tuneWhilePlaying(fixture.lamp, "Light", "{\"intensity\":9}");
    try fixture.tuneWhilePlaying(fixture.lamp, "Transform", "{\"position\":[4,5,6]}");
    try ops.setPlayState(.stopped);

    try expectEqual(@as(u32, 2), try ops.discardPlayChanges());
    const list = try ops.listPlayChanges(allocator);
    defer Session.freePlayChanges(allocator, list);
    try expectEqual(@as(usize, 0), list.changes.len);
    try expectEqual(@as(f32, 1), fixture.intensity(fixture.lamp));
    // Nothing to keep now, and Keep says so rather than committing nothing.
    const kept = try ops.keepPlayChanges(allocator);
    defer Session.freeKeptPlayChanges(allocator, kept);
    try expectEqual(@as(u32, 0), kept.kept);
    try expectEqual(@as(u32, 0), kept.skipped);
}

test "a fresh Play empties the list, and a load of ANOTHER scene forgets it" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const ops = fixture.ops();
    // A second scene on disk, made before anything is played. Loading
    // main.json back drops the fixture's (unsaved) lamp, so this test tunes a
    // ball of its own, spawned in edit mode so Stop keeps it.
    try ops.saveScene("scenes/other.json");
    try ops.loadScene("scenes/main.json");
    const ball = try ops.spawn(.{ .name = "Ball", .components_json = "{\"Light\":{}}" });

    // Play, tune, Stop: one change pending. Play AGAIN and it is gone — last
    // session's list is not this session's.
    try ops.setPlayState(.playing);
    try fixture.tuneWhilePlaying(ball, "Light", "{\"intensity\":3}");
    try ops.setPlayState(.stopped);
    try expectEqual(@as(usize, 1), fixture.session.play_changes.count());
    try ops.setPlayState(.playing);
    try expectEqual(@as(usize, 0), fixture.session.play_changes.count());

    // Reloading the SAME scene keeps a pending list: its ids still mean the
    // same entities (a hot reload, an undo).
    try fixture.tuneWhilePlaying(ball, "Light", "{\"intensity\":5}");
    try ops.setPlayState(.stopped);
    try ops.loadScene("scenes/main.json");
    try expectEqual(@as(usize, 1), fixture.session.play_changes.count());

    // Loading ANOTHER one forgets it: level one's entity ids mean nothing in
    // level two, and Keep must never write them there.
    try ops.loadScene("scenes/other.json");
    try expectEqual(@as(usize, 0), fixture.session.play_changes.count());
}

/// The worker half of the mailbox test: list, then discard, from a thread that
/// is not the owner thread.
const Worker = struct {
    listed: usize = 0,
    playing: bool = true,
    discarded: u32 = 0,
    failed: bool = false,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *Worker, ops: api.Ops) void {
        defer self.finished.store(true, .release);
        const list = ops.listPlayChanges(allocator) catch {
            self.failed = true;
            return;
        };
        defer Session.freePlayChanges(allocator, list);
        self.listed = list.changes.len;
        self.playing = list.playing;
        self.discarded = ops.discardPlayChanges() catch {
            self.failed = true;
            return;
        };
    }
};

test "the play-change ops cross the mailbox from the MCP thread" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try fixture.tuneWhilePlaying(fixture.lamp, "Light", "{\"intensity\":6}");
    try ops.setPlayState(.stopped);

    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        try std.Thread.yield();
    }
    thread.join();

    try expect(!worker.failed);
    try expectEqual(@as(usize, 1), worker.listed);
    try expect(!worker.playing);
    try expectEqual(@as(u32, 1), worker.discarded);
    try expect(fixture.session.play_changes.isEmpty());
}

/// Call one MCP tool against the REAL session (the door the agent uses) and
/// answer the result object's JSON. `mcp/tools.zig` is pure, so the core tier
/// can drive it without a server.
fn callTool(arena: std.mem.Allocator, session: *Session, name: []const u8) !std.json.Value {
    const tools = @import("../mcp/tools.zig");
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(.{ .arena = arena, .io = std.testing.io, .ops = session.ops() }, name, null, &out, &problem);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
}

fn resultText(result: std.json.Value) []const u8 {
    return result.object.get("content").?.array.items[0].object.get("text").?.string;
}

test "the MCP tools answer from the session's own list, and say when the checkpoint failed" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // No git: Keep still puts the values back, and has to SAY the commit is
    // missing rather than pretend it was made.
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try fixture.tuneWhilePlaying(fixture.lamp, "Light", "{\"intensity\":8}");
    try ops.removeComponent(fixture.lamp, "Spinner");
    fixture.session.play_changes.recordRemoval(fixture.lamp, "Spinner");
    try ops.setPlayState(.stopped);

    const listed = try callTool(arena, fixture.session, "list_play_changes");
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, resultText(listed), .{});
    const changes = document.object.get("changes").?.array.items;
    try expectEqual(@as(usize, 2), changes.len);
    try expectEqualStrings("Lamp", changes[0].object.get("name").?.string);
    try expectEqualStrings("set", changes[0].object.get("kind").?.string);
    // `fields` is the partial update itself, as an object — not a string.
    try expectEqual(@as(i64, 8), changes[0].object.get("fields").?.object.get("intensity").?.integer);
    try expectEqualStrings("remove", changes[1].object.get("kind").?.string);
    try expect(changes[1].object.get("fields").? == .null);

    const kept = try callTool(arena, fixture.session, "keep_play_changes");
    try expect(kept.object.get("isError") == null);
    const said = resultText(kept);
    try expect(std.mem.startsWith(u8, said, "Kept 2 play-mode changes to the scene, but the checkpoint failed: GitFailed"));
    try expectEqual(@as(f32, 8), fixture.intensity(fixture.lamp));
    try expect(fixture.session.world.getComponent(fixture.lamp, components.Spinner) == null);
}

test "Keep is a tool the agent may call; Discard never is" {
    var listed = false;
    var kept = false;
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "list_play_changes")) {
            listed = true;
            try expect(!tool.mutates);
        }
        if (std.mem.eql(u8, tool.name, "keep_play_changes")) {
            kept = true;
            try expect(tool.mutates);
        }
        try expect(!std.mem.eql(u8, tool.name, "discard_play_changes"));
    }
    try expect(listed and kept);
    var forbidden = false;
    for (api.forbidden_tool_names) |name| {
        if (std.mem.eql(u8, name, "discard_play_changes")) forbidden = true;
    }
    try expect(forbidden);
}
