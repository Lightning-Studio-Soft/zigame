//! `aim`, `place` and `make_texture` through the agent's door, on a real
//! session (run 6's authoring doors, docs/GAME_QUALITY.md): the
//! answers are short and say what changed; a refusal is an error result in words.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

fn call(ctx: tools.Context, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(ctx, name, arguments.value.object, &out, &problem) catch |err| {
        std.debug.print("\n{s}: {s}\n", .{ @errorName(err), problem });
        return err;
    };
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture, git: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = git });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.arena_state = .init(allocator);
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ctx(self: *Fixture) tools.Context {
        return .{ .arena = self.arena_state.allocator(), .io = std.testing.io, .ops = self.session.ops(), .project_dir = self.root };
    }
};

test "aim through MCP answers the yaw and pitch in one line, and a point it stands on is refused in words" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const camera = try fixture.session.ops().spawn(.{ .name = "Camera", .components_json = "{\"Transform\":{\"position\":[0,5,8]},\"Camera\":{}}" });
    const sign = try fixture.session.ops().spawn(.{ .name = "Sign", .components_json = "{\"Transform\":{\"position\":[8,0,8]}}" });

    const at = try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"at\":[0,0,0]}}", .{camera});
    const aimed = try call(fixture.ctx(), arena, "aim", at);
    try expect(aimed.get("isError") == null);
    try expect(std.mem.indexOf(u8, text(aimed), "yaw 0.0, pitch -32.0 degrees") != null);
    try expect(text(aimed).len < 200);

    const flat = try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"target\":{d},\"flat\":true}}", .{ sign, camera });
    try expect(std.mem.indexOf(u8, text(try call(fixture.ctx(), arena, "aim", flat)), "yaw 90.0, pitch 0.0") != null);

    const nowhere = try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"at\":[0,5,8]}}", .{camera});
    const refused = try call(fixture.ctx(), arena, "aim", nowhere);
    try expect(refused.get("isError").?.bool);
    try expect(std.mem.indexOf(u8, text(refused), "the point is where the entity stands") != null);
}

test "place through MCP answers in one short line however many rows, and a bad row is an error result naming it" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var rows: std.Io.Writer.Allocating = .init(arena);
    try rows.writer.writeAll("{\"group\":\"Coin\",\"entities\":[");
    for (0..60) |index| try rows.writer.print("{s}{{\"position\":[{d},1,0],\"components\":{{\"Mover\":{{}}}}}}", .{ if (index == 0) "" else ",", index });
    try rows.writer.writeAll("]}");
    const placed = try call(fixture.ctx(), arena, "place", rows.written());
    try expect(placed.get("isError") == null);
    const answer = text(placed);
    try expect(std.mem.startsWith(u8, answer, "Placed 60 row(s), 60 entities, in scenes/main.json (loaded; saved). Ids: "));
    try expect(std.mem.indexOf(u8, answer, " … ") != null);
    try expect(answer.len < 200);

    const bad = try call(fixture.ctx(), arena, "place", "{\"entities\":[{\"name\":\"A\"},{\"name\":\"B\",\"components\":{\"Helth\":{}}}]}");
    try expect(bad.get("isError").?.bool);
    try std.testing.expectEqualStrings("Nothing was placed: row 2: unknown component \"Helth\" (get_schema lists them)", text(bad));
}

test "make_texture through MCP answers the path, size and coverage in one line, and a bad shape is an error result naming the shapes" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const made = try call(fixture.ctx(), arena, "make_texture", "{\"shape\":\"star\",\"size\":32,\"points\":5,\"color\":[1,0.9,0.3]}");
    try expect(made.get("isError") == null);
    const answer = text(made);
    try expect(std.mem.startsWith(u8, answer, "Made assets/textures/star.png (32x32 px, the shape covers "));
    try expect(std.mem.endsWith(u8, answer, ", credited as made for this game."));
    try expect(answer.len < 160);
    try expect(fixture.session.project.exists("assets/textures/star.png"));

    const again = try call(fixture.ctx(), arena, "make_texture", "{\"shape\":\"dot\",\"path\":\"assets/textures/star.png\"}");
    try expect(std.mem.startsWith(u8, text(again), "Made again: assets/textures/star.png (64x64 px"));

    const bad = try call(fixture.ctx(), arena, "make_texture", "{\"shape\":\"hexagon\"}");
    try expect(bad.get("isError").?.bool);
    try std.testing.expectEqualStrings("Nothing was made: shape: \"hexagon\" is not one of dot, star, ring, gradient, puff", text(bad));
}
