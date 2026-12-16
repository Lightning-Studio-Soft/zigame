//! The scene tools end to end on a real session: `load_scene` with a
//! mode, `list_scenes`, the file tools, and `delete_scene` staying the
//! person's. The HTTP framing around `tools.call` is `server_tests.zig`'s;
//! this is the argument mapping and the reply.
const std = @import("std");
const tools = @import("tools.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const resources = @import("resources.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "reading zigame://scene leaves the open scene where it was, so the next save still reaches its file" {
    // The resource used to `save_scene` into `.zigame/scene.json`, and a save
    // REMEMBERS its path: every later checkpoint wrote the git-ignored cache and
    // the real scene never changed again.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const before = try arena.dupe(u8, fixture.session.scene_path orelse return error.NoScene);
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = fixture.session.ops(), .project_dir = fixture.root };
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try resources.read(ctx, "zigame://scene", &out, &problem);
    try expect(std.mem.indexOf(u8, document.written(), "zigame_scene") != null);
    try expectEqualStrings(before, fixture.session.scene_path orelse return error.NoScene);

    _ = try fixture.session.ops().spawn(.{ .name = "Added after the read" });
    try fixture.session.ops().saveScene(fixture.session.scene_path.?);
    const path = try std.fs.path.join(arena, &.{ fixture.root, before });
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(1 << 20));
    try expect(std.mem.indexOf(u8, saved, "Added after the read") != null);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        try project.writeFile("scenes/level1.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Ground\",\"parent\":null,\"components\":{}}]}\n");
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .arena_state = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Call `name` with `arguments` and answer the reply's text, or the
    /// error text of an `isError` reply prefixed with `ERROR: `.
    fn call(self: *Fixture, name: []const u8, arguments: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = self.session.ops(), .project_dir = self.root };
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, arguments, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(ctx, name, parsed.value.object, &out, &problem);
        const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
        const text = reply.value.object.get("content").?.array.items[0].object.get("text").?.string;
        if (reply.value.object.get("isError") != null) return std.fmt.allocPrint(arena, "ERROR: {s}", .{text});
        return text;
    }
};

test "scene guard: the agent is told which file was not saved and what is wrong in it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const path = fixture.session.project.defaultScenePath();
    try fixture.session.project.writeFile(path, "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"A\",\"parent\":null,\"components\":{\"Transform\":{\"positoin\":[0,0,0]}}}]}");
    const arguments = try std.fmt.allocPrint(fixture.arena_state.allocator(), "{{\"path\":\"{s}\"}}", .{path});
    // A test build prints an op's error line and does not keep it, so the line
    // a real build keeps is put there from the same words.
    var refusal = @import("../ops/scene_guard.zig").Refusal{};
    try expect(try @import("../ops/scene_guard.zig").refuses(fixture.session, path, &refusal));
    const line = try std.fmt.allocPrint(fixture.arena_state.allocator(), "save_scene: {s}", .{refusal.text()});
    try expect(line.len <= @import("../ops/log_buffer.zig").max_line_len);
    @import("../ops/log_buffer.zig").push(.err, line);
    const said = try fixture.call("save_scene", arguments);
    try expect(std.mem.startsWith(u8, said, "ERROR: "));
    try expect(std.mem.indexOf(u8, said, path) != null);
    try expect(std.mem.indexOf(u8, said, "positoin") != null);
}

test "load_scene takes a mode, and list_scenes says what is loaded" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const loaded = try fixture.call("load_scene", "{\"path\":\"scenes/level1.json\",\"mode\":\"additive\"}");
    try expect(std.mem.indexOf(u8, loaded, "under the scenes already loaded") != null);
    const listed = try fixture.call("list_scenes", "{}");
    const rows = try std.json.parseFromSlice(std.json.Value, fixture.arena_state.allocator(), listed, .{});
    var level_loaded = false;
    for (rows.value.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("path").?.string, "scenes/level1.json")) {
            level_loaded = row.object.get("loaded").?.bool;
            try expectEqual(@as(i64, 1), row.object.get("entities").?.integer);
        }
    }
    try expect(level_loaded);
    // `get_entity` names the file a level's entity is saved in, and its id there.
    const ground = fixture.session.world.entityCount() - 1;
    const arguments = try std.fmt.allocPrint(fixture.arena_state.allocator(), "{{\"entity\":{d}}}", .{ground});
    const detail = try fixture.call("get_entity", arguments);
    try expect(std.mem.indexOf(u8, detail, "\"scene\":\"scenes/level1.json\"") != null);
    try expect(std.mem.indexOf(u8, detail, "\"file_id\":0") != null);
    const unloaded = try fixture.call("load_scene", "{\"path\":\"scenes/level1.json\",\"mode\":\"unload\"}");
    try expect(std.mem.indexOf(u8, unloaded, "unloaded") != null);
    // A mode that is not one of the three is a parameter error, not a load.
    var problem: []const u8 = "";
    const arena = fixture.arena_state.allocator();
    const bad = try std.json.parseFromSlice(std.json.Value, arena, "{\"path\":\"scenes/level1.json\",\"mode\":\"sideways\"}", .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = fixture.session.ops(), .project_dir = fixture.root };
    try std.testing.expectError(error.InvalidParams, tools.call(ctx, "load_scene", bad.value.object, &out, &problem));
    try expect(std.mem.indexOf(u8, problem, "replace, additive or unload") != null);
}

test "the file tools create, copy, rename, set the start and the edit target" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.call("create_scene", "{\"path\":\"scenes/level2.json\"}");
    try expect(fixture.session.project.exists("scenes/level2.json"));
    _ = try fixture.call("duplicate_scene", "{\"from\":\"scenes/level1.json\",\"to\":\"scenes/level3.json\"}");
    try expect(fixture.session.project.exists("scenes/level3.json"));
    const renamed = try fixture.call("rename_scene", "{\"from\":\"scenes/level3.json\",\"to\":\"scenes/cave.json\"}");
    const result = try std.json.parseFromSlice(std.json.Value, fixture.arena_state.allocator(), renamed, .{});
    try expectEqualStrings("scenes/cave.json", result.value.object.get("to").?.string);
    try expect(fixture.session.project.exists("scenes/cave.json"));
    _ = try fixture.call("set_start_scene", "{\"path\":\"scenes/cave.json\"}");
    try expectEqualStrings("scenes/cave.json", fixture.session.project.defaultScenePath());
    const refused = try fixture.call("set_active_scene", "{\"path\":\"scenes/cave.json\"}");
    try expect(std.mem.startsWith(u8, refused, "ERROR: NotFound"));
    _ = try fixture.call("load_scene", "{\"path\":\"scenes/cave.json\",\"mode\":\"additive\"}");
    _ = try fixture.call("set_active_scene", "{\"path\":\"scenes/cave.json\"}");
}

test "delete_scene is not a tool: a scene is the person's to throw away" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectError(error.UnknownTool, fixture.call("delete_scene", "{\"path\":\"scenes/level1.json\"}"));
    var listed = false;
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "delete_scene")) listed = true;
    }
    try expect(!listed);
    // Renaming is a project edit the turn's checkpoint keeps: no card.
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "rename_scene")) try expect(!tool.requires_user_interaction);
    }
}
