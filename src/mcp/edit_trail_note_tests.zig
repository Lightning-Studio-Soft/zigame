//! **The agent hears what the person changed**:
//! an agent call made after the person edited the copy
//! answers with one more text block saying what changed since its last call,
//! once. `edit_trail` answers the whole trail and counts as told; a person's
//! own `/` call neither hears nor tells; the agent's own edits are never on
//! the trail; the answer stays inside the lean budget however long the trail.
const std = @import("std");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const ops_mod = @import("../ops/ops.zig");
const edit_trail = @import("../ops/edit_trail.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const api = @import("../ops/api.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const marker = edit_trail.EditTrail.marker;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    ground: api.Entity = 0,

    fn init() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .session = undefined, .arena_state = .init(allocator) };
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "platformer", "Trail", .{ .git = false });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.ground = self.session.findEntityByName("Ground") orelse return error.NoGround;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One call, the agent's unless `person`; answers the reply's text
    /// blocks joined by newlines.
    fn callAs(self: *Fixture, person: bool, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const context: tools.Context = .{
            .arena = arena,
            .io = std.testing.io,
            .ops = self.session.ops(),
            .project_dir = self.root,
            .edit_trail = &self.session.edit_trail,
            .person = person,
        };
        try tools.call(context, name, arguments.object, &out, &problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        var text: std.Io.Writer.Allocating = .init(arena);
        for (reply.object.get("content").?.array.items) |block| {
            if (block.object.get("text")) |said| try text.writer.print("{s}\n", .{said.string});
        }
        return text.written();
    }

    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
        return self.callAs(false, name, arguments_json);
    }

    /// The person drags the ground in the preview (`preview_gizmo`).
    fn personMovesGround(self: *Fixture) void {
        edit_trail_ops.recordPerson(self.session, .{ .key = 7, .entity = self.ground, .name = "Ground", .component = "Transform", .field = "position", .old = "(0, 0, 0)", .new = "(3, 0, 1)" });
        edit_trail_ops.recordPerson(self.session, .{ .caption = "Moved Ground", .key = 7 });
    }
};

test "edit trail note: the agent's next answer after the person's edit says what changed, once, and its own edits are never on the trail" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const quiet = try fixture.call("list_scenes", "{}");
    try expect(!contains(quiet, marker));

    fixture.personMovesGround();
    var line: [96]u8 = undefined;
    const renamed = try fixture.call("rename", try std.fmt.bufPrint(&line, "{{\"entity\":{d},\"name\":\"Floor\"}}", .{fixture.ground}));
    try expect(contains(renamed, marker));
    try expect(contains(renamed, "moved Ground to (3, 0, 1) (was (0, 0, 0))"));
    // Told once.
    const again = try fixture.call("list_scenes", "{}");
    try expect(!contains(again, marker));
    // The agent's rename is not the person's.
    const trail = try fixture.call("edit_trail", "{}");
    try expect(contains(trail, "moved Ground"));
    try expect(!contains(trail, "Floor"));
}

test "edit trail note: edit_trail counts as told, and a person's own call neither hears nor tells" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.personMovesGround();
    const person = try fixture.callAs(true, "list_scenes", "{}");
    try expect(!contains(person, marker));
    try expect(fixture.session.edit_trail.hasUntold());

    const trail = try fixture.call("edit_trail", "{}");
    try expect(!contains(trail, marker));
    try expect(contains(trail, "\"by\":\"person\""));
    try expect(contains(trail, "\"what\":\"moved Ground to (3, 0, 1) (was (0, 0, 0))\""));
    try expect(!fixture.session.edit_trail.hasUntold());
    const next = try fixture.call("list_scenes", "{}");
    try expect(!contains(next, marker));
}

test "edit trail note: a full trail answers inside the lean budget, and the note on top stays under its own" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var caption: [96]u8 = undefined;
    for (0..edit_trail.EditTrail.capacity + 20) |index| {
        edit_trail_ops.recordPerson(fixture.session, .{ .caption = try std.fmt.bufPrint(&caption, "Renamed the crate in the far corner of the level to Crate {d}", .{index}) });
    }
    const listed = try fixture.call("list_scenes", "{}");
    const at = std.mem.indexOf(u8, listed, marker) orelse return error.NoNote;
    try expect(listed.len - at <= edit_trail.EditTrail.note_max + 1);
    try expect(contains(listed, "edit_trail"));

    const trail = try fixture.call("edit_trail", "{}");
    try expect(trail.len <= answer_budget.ceiling);
    // Oldest first after `since`: the first kept entry (20 were dropped), and the rest is a next page.
    try expect(contains(trail, "Crate 20\""));
    try expect(contains(trail, "\"more\":"));
    try expect(contains(trail, "for the next page"));
}
