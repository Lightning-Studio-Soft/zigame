//! **Editing inside a lane's view** (`lane_views_edit.zig`) against a lane
//! played in this process: a second session on its own folder, whose person
//! door (`person_door.Door`) runs the lines when the editor asks what the
//! worker said, exactly as the worker's loop would. A real worker process is
//! `lane_views_edit_e2e_tests.zig`'s.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const components = @import("../components/mod.zig");
const person_door = @import("../lanes/person_door.zig");
const lane_edit = @import("lane_views_edit.zig");
const bench = @import("../harness/bench.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const gizmo_mod = @import("gizmo.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const Session = ops_mod.Session;
const LaneEdit = lane_edit.LaneEdit;

/// A lane played in this process: its session, its door, what it said (also
/// `lane_views_edit_ui_tests.zig`'s).
pub const PretendLane = struct {
    session: *Session,
    door: person_door.Door,
    lines: std.ArrayList(u8) = .empty,
    /// Lines the door took (for a test that counts what went through).
    taken: u32 = 0,
    /// Of those, the calls of `edit_entities`, and of a single entity edit.
    list_calls: u32 = 0,
    single_calls: u32 = 0,

    pub fn workers(self: *PretendLane) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: api.LaneWorkers.VTable = .{
        .start = start,
        .stop = stop,
        .status = status,
        .person = person,
        .said = said,
    };

    fn from(ctx: *anyopaque) *PretendLane {
        return @ptrCast(@alignCast(ctx));
    }
    fn start(_: *anyopaque, _: []const u8, _: []const u8, _: bool) error{ OutOfMemory, SpawnFailed }!void {}
    fn stop(_: *anyopaque, _: []const u8) bool {
        return true;
    }
    fn status(_: *anyopaque, _: Allocator, _: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        return .{ .state = .running };
    }
    fn person(ctx: *anyopaque, _: []const u8, line: []const u8) bool {
        const self = from(ctx);
        const text = std.mem.trimEnd(u8, line, "\n");
        if (!std.mem.startsWith(u8, text, person_door.prefix)) return false;
        self.door.push(text[person_door.prefix.len..]);
        self.taken += 1;
        if (std.mem.indexOf(u8, text, "\"tool\":\"edit_entities\"") != null) self.list_calls += 1;
        for ([_][]const u8{ "\"tool\":\"set_component\"", "\"tool\":\"rename\"" }) |single| {
            if (std.mem.indexOf(u8, text, single) != null) self.single_calls += 1;
        }
        return true;
    }
    /// The worker's loop, run now: every line waiting, then its world's word.
    fn said(ctx: *anyopaque, into: Allocator, _: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
        const self = from(ctx);
        var written: std.Io.Writer.Allocating = .init(allocator);
        defer written.deinit();
        _ = self.door.run(self.session, &written.writer);
        self.door.tellRevision(self.session, &written.writer, false);
        var lines = std.mem.tokenizeScalar(u8, written.written(), '\n');
        while (lines.next()) |text| try out.append(into, try into.dupe(u8, text));
    }

    const Allocator = std.mem.Allocator;
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    main: *Session,
    lane_root: []u8,
    lane: PretendLane,
    edit: *LaneEdit,
    now: f64 = 0,

    fn init(self: *Fixture, git: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.base = try allocator.dupe(u8, buffer[0..length]);
        const main_root = try std.fs.path.join(allocator, &.{ self.base, "main" });
        defer allocator.free(main_root);
        self.lane_root = try std.fs.path.join(allocator, &.{ self.base, "lane" });
        for ([_][]const u8{ main_root, self.lane_root }) |root| {
            var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = git });
            project.deinit();
        }
        self.main = try Session.open(allocator, io, main_root);
        try self.main.loadDefaultScene();
        self.lane = .{ .session = try Session.open(allocator, io, self.lane_root), .door = .{ .allocator = allocator, .io = io } };
        try self.lane.session.loadDefaultScene();
        const scene_file = try std.fs.path.join(allocator, &.{ self.base, "lane-scene.json" });
        defer allocator.free(scene_file);
        self.edit = try LaneEdit.open(allocator, io, self.lane.workers(), "a", self.lane_root, scene_file);
    }

    fn deinit(self: *Fixture) void {
        self.edit.close();
        self.lane.door.deinit();
        self.lane.session.deinit();
        self.main.deinit();
        allocator.free(self.lane_root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// Frames until everything sent is answered and the copy is fresh.
    fn settle(self: *Fixture) !void {
        var frames: u32 = 0;
        while (frames < 200) : (frames += 1) {
            self.now += 0.2;
            self.edit.tick(self.now);
            if (self.edit.settled()) return;
        }
        return error.NeverSettled;
    }

    fn positionIn(session: *Session, entity: api.Entity) [3]f32 {
        const transform = session.world.getComponent(entity, components.Transform).?;
        return .{ transform.position[0], transform.position[1], transform.position[2] };
    }
};

test "lane_views_edit: the copy holds the lane's world; a field set on it is the lane's at once, on the lane's trail, and never the main copy's" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,0.5,0]}}" });
    try fixture.settle();
    const mirror = fixture.edit.session().?;
    try testing.expectEqualStrings("Crate", mirror.world.getName(crate).?);

    // The drawer's commit, as `drawer_field_rows.commit` makes it.
    try mirror.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[3,0.5,0]}" });
    edit_trail_ops.recordPerson(mirror, .{ .key = 5, .entity = crate, .name = "Crate", .component = "Transform", .field = "position", .old = "(1, 0.5, 0)", .new = "(3, 0.5, 0)" });
    fixture.edit.noteEdit("Set Crate's position to (3, 0.5, 0)", 5, fixture.now);
    // The copy shows it this frame, before the lane has run anything.
    try testing.expectEqual(@as(f32, 3), Fixture.positionIn(mirror, crate)[0]);
    try testing.expectEqual(@as(f32, 1), Fixture.positionIn(fixture.lane.session, crate)[0]);
    try fixture.settle();
    try testing.expectEqual(@as(f32, 3), Fixture.positionIn(fixture.lane.session, crate)[0]);

    // On the lane's trail, as one entry with its caption, to tell its agent.
    const trail = &fixture.lane.session.edit_trail;
    try expect(trail.hasUntold());
    const entry = trail.newest().?;
    try testing.expectEqualStrings("Crate", entry.name.get());
    try testing.expectEqualStrings("(3, 0.5, 0)", entry.new.get());
    try testing.expectEqualStrings("Set Crate's position to (3, 0.5, 0)", entry.caption.get());

    // The main copy never moved, and its trail is empty.
    try expect(fixture.main.world.getName(crate) == null or !std.mem.eql(u8, fixture.main.world.getName(crate).?, "Crate"));
    try expect(!fixture.main.edit_trail.hasUntold());
}

test "lane_views_edit: opening a lane's view leaves the fonts the main window draws with alone, and adds the lane's own" {
    const fonts = @import("../project/fonts.zig");
    fonts.reset();
    defer fonts.reset();
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    // The main project's own font, as `import_asset` registers it.
    try fonts.add("Pixel", "main's face");
    const held = fonts.get("Pixel").?;
    const resets = fonts.resetCount();
    // The lane's agent brought another.
    try fixture.lane.session.project.writeFile("assets/fonts/Round.ttf", "the lane's face");
    try fixture.lane.session.project.setFont(allocator, "Round", "assets/fonts/Round.ttf");

    const scene_file = try std.fs.path.join(allocator, &.{ fixture.base, "lane-scene-2.json" });
    defer allocator.free(scene_file);
    const again = try LaneEdit.open(allocator, io, fixture.lane.workers(), "a", fixture.lane_root, scene_file);
    defer again.close();
    try testing.expectEqual(resets, fonts.resetCount());
    try testing.expectEqual(held.ptr, fonts.get("Pixel").?.ptr);
    try testing.expectEqualStrings("the lane's face", fonts.get("Round").?);
}

test "lane_views_edit: a list of edits on the copy is the lane's as one edit_entities call, and a refused list is not sent" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,0.5,0]}}" });
    try fixture.settle();
    const mirror = fixture.edit.session().?;

    var rows_buffer: [256]u8 = undefined;
    const rows = try std.fmt.bufPrint(&rows_buffer, "[{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[3,0.5,0]}}}},{{\"do\":\"rename\",\"entity\":{d},\"name\":\"Box\"}}]", .{ crate, crate });
    const edited = try mirror.ops().editEntities(allocator, .{ .edits_json = rows });
    defer edited.deinit();
    try testing.expectEqualStrings("", edited.refused);
    // The copy shows both this frame, before the lane has run anything.
    try testing.expectEqual(@as(f32, 3), Fixture.positionIn(mirror, crate)[0]);
    try testing.expectEqualStrings("Box", mirror.world.getName(crate).?);
    try testing.expectEqualStrings("Crate", fixture.lane.session.world.getName(crate).?);
    try fixture.settle();
    // The lane made both, from one call of the list, never two singles.
    try testing.expectEqual(@as(f32, 3), Fixture.positionIn(fixture.lane.session, crate)[0]);
    try testing.expectEqualStrings("Box", fixture.lane.session.world.getName(crate).?);
    try testing.expectEqual(@as(u32, 1), fixture.lane.list_calls);
    try testing.expectEqual(@as(u32, 0), fixture.lane.single_calls);

    // A refused list changed nothing on the copy, and nothing goes to the lane.
    const bad = try std.fmt.bufPrint(&rows_buffer, "[{{\"do\":\"rename\",\"entity\":{d},\"name\":\"Lid\"}},{{\"entity\":{d},\"component\":\"Transfrom\",\"fields\":{{}}}}]", .{ crate, crate });
    const refused = try mirror.ops().editEntities(allocator, .{ .edits_json = bad });
    defer refused.deinit();
    try expect(std.mem.startsWith(u8, refused.refused, "edits[1]"));
    try testing.expectEqualStrings("Box", mirror.world.getName(crate).?);
    try fixture.settle();
    try testing.expectEqual(@as(u32, 1), fixture.lane.list_calls);
    try testing.expectEqualStrings("Box", fixture.lane.session.world.getName(crate).?);
}

test "lane_views_edit: a list's spawned entities, selected on the copy, follow the ids the lane gave them" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    _ = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{}}" });
    try fixture.settle();
    const mirror = fixture.edit.session().?;
    // The lane's agent makes one the copy has not seen yet: the lane numbers
    // the list's spawns one further on than the copy does.
    const ghost = try fixture.lane.session.ops().spawn(.{ .name = "Ghost", .components_json = "{\"Transform\":{}}" });
    const edited = try mirror.ops().editEntities(allocator, .{ .edits_json = "[{\"do\":\"spawn\",\"name\":\"Lamp\"},{\"do\":\"spawn\",\"name\":\"Post\"}]" });
    defer edited.deinit();
    try testing.expectEqualStrings("", edited.refused);
    try testing.expectEqual(ghost, edited.spawned[0]);
    fixture.edit.selection.set(edited.spawned[0]);
    fixture.edit.selection.add(edited.spawned[1]);
    try fixture.settle();
    // The copy is the lane's again, and the selection is still the Lamp and the Post.
    try testing.expectEqualStrings("Ghost", mirror.world.getName(ghost).?);
    try testing.expectEqual(@as(usize, 2), fixture.edit.selection.count());
    for (fixture.edit.selection.slice(), [_][]const u8{ "Lamp", "Post" }) |entity, name| {
        try testing.expectEqualStrings(name, mirror.world.getName(entity).?);
    }
}
test "lane_views_edit: what the lane's agent changes reaches the copy once the worker says its world moved" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.settle();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Barrel", .components_json = "{\"Transform\":{\"position\":[0,0,7]}}" });
    try fixture.settle();
    try testing.expectEqualStrings("Barrel", fixture.edit.session().?.world.getName(crate).?);
    try testing.expectEqual(@as(f32, 7), Fixture.positionIn(fixture.edit.session().?, crate)[2]);
}

test "lane_views_edit: a caption is the lane's edit: checkpoint once quiet, and Undo in the view takes it back in the lane" {
    var fixture: Fixture = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    var lane_git: git_mod.Runner = .{ .io = io, .root = fixture.lane_root };
    if (!(lane_git.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) return error.SkipZigTest;
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,0,0]}}" });
    Session.freeCheckpointResult(allocator, try fixture.lane.session.ops().checkpoint(allocator, .{ .summary = "a crate" }));
    try fixture.settle();
    const mirror = fixture.edit.session().?;
    try mirror.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[4,0,0]}" });
    fixture.edit.noteEdit("Moved Crate", 0, fixture.now);
    try fixture.settle();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const subject = try lane_git.output(arena_state.allocator(), &.{ "log", "-1", "--format=%s" });
    try testing.expectEqualStrings("edit: Moved Crate", std.mem.trim(u8, subject, " \r\n"));

    fixture.edit.history(false);
    try fixture.settle();
    try testing.expectEqual(@as(f32, 1), Fixture.positionIn(fixture.lane.session, crate)[0]);
    try testing.expectEqual(@as(f32, 1), Fixture.positionIn(fixture.edit.session().?, crate)[0]);
    try testing.expectEqualStrings("a: Undid Moved Crate", fixture.edit.takeNotice() orelse "");
}

test "lane_views_edit: a snapshot asked before an edit is not taken over it" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,0,0]}}" });
    try fixture.settle();
    // The lane's agent moves something: the copy asks for the world…
    try fixture.lane.session.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[2,0,0]}" });
    fixture.now += 1;
    fixture.edit.tick(fixture.now); // hears the revision, and asks
    try expect(fixture.edit.scene_asked != 0);
    // …and the person edits in the copy before the answer is read.
    try fixture.edit.session().?.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[9,0,0]}" });
    fixture.now += 1;
    fixture.edit.tick(fixture.now);
    try testing.expectEqual(@as(f32, 9), Fixture.positionIn(fixture.edit.session().?, crate)[0]);
    try fixture.settle();
    try testing.expectEqual(@as(f32, 9), Fixture.positionIn(fixture.edit.session().?, crate)[0]);
    try testing.expectEqual(@as(f32, 9), Fixture.positionIn(fixture.lane.session, crate)[0]);
}

/// A view looking at the origin from in front and above, as a lane's picture.
fn frontView() gizmo_mod.View {
    return lane_edit.viewOf(.{ .position = .{ 0, 4, 9 }, .forward = .{ 0, -0.4, -0.92 }, .up = .{ 0, 1, 0 } }, 800, 600, 1);
}

/// A pixel the editor's own hit test says is that arrow (as
/// `gizmo_follow_tests.arrowPoint`).
fn arrowPixel(edit: *LaneEdit, view: gizmo_mod.View, axis: gizmo_mod.Axis) ![2]f32 {
    const frame = edit.gizmoFrame(view) orelse return error.NoGizmo;
    const direction = frame.axisDir(axis);
    var along: f32 = gizmo_mod.handle_start_px + 4;
    while (along <= gizmo_mod.handle_length_px) : (along += 3) {
        const point = frame.origin + direction * math.splat3(frame.px(along));
        const projected = view.project(point) orelse continue;
        const hit = gizmo_mod.hitTest(.translate, frame, view, projected.x, projected.y) orelse continue;
        if (hit.eql(.{ .axis = axis })) return .{ projected.x, projected.y };
    }
    return error.ArrowNotFound;
}

test "lane_views_edit: a click in the lane's view selects there, and a drag of its handles is one edit in the lane, previewed once a frame" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[0,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    try fixture.settle();
    const edit = fixture.edit;
    const view = frontView();

    // A click on the crate's pixel selects it in this copy.
    const at = view.project(math.vec3(0, 0.5, 0)).?;
    edit.click(view, at.x, at.y, .none, fixture.now);
    try testing.expectEqual(@as(?api.Entity, crate), edit.selection.primary());
    // A click on empty sky clears it, and a second click brings it back.
    edit.click(view, 5, 5, .none, fixture.now + 1);
    try expect(edit.selection.isEmpty());
    edit.click(view, at.x, at.y, .none, fixture.now + 2);

    // Press on the X arrow, move over three frames, release.
    const arrow = try arrowPixel(edit, view, .x);
    try expect(edit.press(view, arrow[0], arrow[1]));
    const before = fixture.lane.taken;
    for (1..4) |step| {
        // Two moves in one frame: one preview for the frame.
        edit.dragTo(view, arrow[0] + @as(f32, @floatFromInt(step)) * 20 - 6, arrow[1], false);
        edit.dragTo(view, arrow[0] + @as(f32, @floatFromInt(step)) * 20, arrow[1], false);
        fixture.now += 0.016;
        edit.tick(fixture.now);
    }
    try testing.expectEqual(@as(u32, 3), fixture.lane.taken - before);
    // The lane runs the last frame's preview as the next frame begins.
    fixture.now += 0.016;
    edit.tick(fixture.now);
    const moved_to = Fixture.positionIn(edit.mirror, crate)[0];
    try expect(moved_to > 0.2);
    // The lane follows the previews while the drag lasts; nothing is on its trail yet.
    try testing.expectEqual(moved_to, Fixture.positionIn(fixture.lane.session, crate)[0]);
    try expect(!fixture.lane.session.edit_trail.hasUntold());

    edit.release(fixture.now);
    try fixture.settle();
    try testing.expectEqual(moved_to, Fixture.positionIn(fixture.lane.session, crate)[0]);
    const entry = fixture.lane.session.edit_trail.newest().?;
    try testing.expectEqualStrings("position", entry.field.get());
    try testing.expectEqualStrings("Crate", entry.name.get());
    try expect(std.mem.startsWith(u8, entry.caption.get(), "Moved Crate"));
    try expect(!fixture.main.edit_trail.hasUntold());
}

test "lane_views_edit: Esc during a drag puts the entity back in the copy and in the lane" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[0,0.5,0]}}" });
    try fixture.settle();
    const edit = fixture.edit;
    const view = frontView();
    edit.selection.set(crate);
    const arrow = try arrowPixel(edit, view, .x);
    try expect(edit.press(view, arrow[0], arrow[1]));
    edit.dragTo(view, arrow[0] + 60, arrow[1], false);
    fixture.now += 0.016;
    edit.tick(fixture.now);
    fixture.now += 0.016;
    edit.tick(fixture.now);
    try expect(Fixture.positionIn(fixture.lane.session, crate)[0] > 0.2);
    edit.cancel();
    try fixture.settle();
    try testing.expectEqual(@as(f32, 0), Fixture.positionIn(edit.mirror, crate)[0]);
    try testing.expectEqual(@as(f32, 0), Fixture.positionIn(fixture.lane.session, crate)[0]);
    try expect(!fixture.lane.session.edit_trail.hasUntold());
}

test "lane_views_edit: the copy's work in a frame stays small with 300 entities in the lane" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var name_buffer: [32]u8 = undefined;
    for (0..300) |index| {
        const name = try std.fmt.bufPrint(&name_buffer, "Crate {d}", .{index});
        _ = try fixture.lane.session.ops().spawn(.{ .name = name, .components_json = "{\"Transform\":{\"position\":[1,0,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    }
    try fixture.settle();
    // A frame with nothing new costs reading what the worker said; a frame
    // that takes the lane's whole world is `adopt_us`.
    const snapshots = fixture.edit.snapshots;
    const started = std.Io.Timestamp.now(io, .awake);
    for (0..100) |_| {
        fixture.now += 0.016;
        fixture.edit.tick(fixture.now);
    }
    const idle_us = @divFloor(started.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds(), 100 * 1000);
    const view = frontView();
    const pick_started = std.Io.Timestamp.now(io, .awake);
    _ = fixture.edit.pickAt(view, 400, 300);
    const pick_us = @divFloor(pick_started.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds(), 1000);
    if (std.testing.environ.getAlloc(allocator, "ZIGAME_LANES_VERBOSE")) |flag| {
        allocator.free(flag);
        std.debug.print("lane edit, 300 entities: idle frame {d} us, taking the world {d} us, a pick {d} us\n", .{ idle_us, fixture.edit.adopt_us_last, pick_us });
    } else |_| {}
    // A frame with nothing new takes no copy of the lane's world: a count, on
    // every machine.
    try testing.expectEqual(snapshots, fixture.edit.snapshots);
    // Debug-build budgets, loose on purpose: a frame is 16 ms. Judged only on
    // a clock that can be trusted (`bench.clockVerdict`: not in CI, not beside
    // another build).
    const clock = bench.clockVerdict();
    if (!clock.trusted) return;
    try expect(idle_us < 4_000);
    try expect(fixture.edit.adopt_us_last < 250_000);
}

/// The lane's agent's call, as its worker's MCP server runs it: its answer's text.
fn agentCall(arena: std.mem.Allocator, session: *Session, name: []const u8, arguments_json: []const u8) ![]const u8 {
    const tools = @import("../mcp/tools.zig");
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(.{
        .arena = arena,
        .io = io,
        .ops = session.agentOps(),
        .project_dir = session.project.root,
        .edit_trail = &session.edit_trail,
    }, name, arguments.object, &out, &problem);
    return document.written();
}

test "lane_views_edit: the person's edit made while the lane's agent is mid-call on the same entity lands after it, wins, and the agent is told" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const crate = try fixture.lane.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,0.5,0]}}" });
    try fixture.settle();
    const mirror = fixture.edit.session().?;

    // The person sets x to 7 in the lane's drawer; the worker is busy with its
    // agent's call, which moves the same crate to 4: the person's line waits
    // for the call (the worker runs its door between calls).
    try mirror.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[7,0.5,0]}" });
    edit_trail_ops.recordPerson(mirror, .{ .key = 9, .entity = crate, .name = "Crate", .component = "Transform", .field = "position", .old = "(1, 0.5, 0)", .new = "(7, 0.5, 0)" });
    fixture.edit.noteEdit("Set Crate's position to (7, 0.5, 0)", 9, fixture.now);
    const moved = try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[4,0.5,0]}}}}", .{crate});
    _ = try agentCall(arena, fixture.lane.session, "set_component", moved);
    try fixture.settle();

    // The person's edit came last: it is what the lane and the copy hold.
    try testing.expectEqual(@as(f32, 7), Fixture.positionIn(fixture.lane.session, crate)[0]);
    try testing.expectEqual(@as(f32, 7), Fixture.positionIn(mirror, crate)[0]);
    // The agent's next call says so, once.
    const read = try std.fmt.allocPrint(arena, "{{\"entity\":{d}}}", .{crate});
    const told = try agentCall(arena, fixture.lane.session, "get_entity", read);
    try expect(std.mem.indexOf(u8, told, "zigame edit trail:") != null);
    try expect(std.mem.indexOf(u8, told, "moved Crate to (7, 0.5, 0)") != null);
    const again = try agentCall(arena, fixture.lane.session, "get_entity", read);
    try expect(std.mem.indexOf(u8, again, "zigame edit trail:") == null);
}
