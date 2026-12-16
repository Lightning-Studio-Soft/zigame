//! The MCP server's tool gate: while
//! the hosted agent runs a read-only turn (Explain), every tool that changes
//! something is refused at the engine's own door — whatever the CLI's
//! permissions say — and every tool that reads still answers.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;

const Gate = struct {
    closed: bool = true,

    fn refuses(ctx: *anyopaque, name: []const u8) bool {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        if (!self.closed) return false;
        return tools.mutates(name);
    }
};

fn call(ctx: tools.Context, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, name, arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

test "a read-only turn's gate refuses set_component with the reason, lets get_entity through, and changes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var project = try ops_mod.Project.createWithOptions(allocator, buffer[0..length], "platformer", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, buffer[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();
    const ground = session.findEntityByName("Ground").?;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gate: Gate = .{};
    const ctx: tools.Context = .{
        .arena = arena,
        .io = std.testing.io,
        .ops = session.ops(),
        .project_dir = buffer[0..length],
        .gate = .{ .ctx = &gate, .refuses = Gate.refuses },
    };

    const before = session.stateDigest();
    var line: [128]u8 = undefined;
    const set = try call(ctx, arena, "set_component", try std.fmt.bufPrint(&line, "{{\"entity\":{d},\"component\":\"MeshRenderer\",\"fields\":{{\"material\":\"red\"}}}}", .{ground}));
    try std.testing.expectEqual(true, set.get("isError").?.bool);
    const said = set.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, said, "read-only") != null);
    try std.testing.expectEqual(before, session.stateDigest());

    const read = try call(ctx, arena, "get_entity", try std.fmt.bufPrint(&line, "{{\"entity\":{d}}}", .{ground}));
    try std.testing.expect(read.get("isError") == null);

    // The gate open again: the same call goes through.
    gate.closed = false;
    const later = try call(ctx, arena, "set_component", try std.fmt.bufPrint(&line, "{{\"entity\":{d},\"component\":\"MeshRenderer\",\"fields\":{{\"material\":\"red\"}}}}", .{ground}));
    try std.testing.expect(later.get("isError") == null);
    try std.testing.expect(before != session.stateDigest());
}

test "D49: a tool the person always denies is refused at the engine's door in any turn, with the reason, and the person's own calls are not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var project = try ops_mod.Project.createWithOptions(allocator, buffer[0..length], "platformer", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, buffer[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();
    const ground = session.findEntityByName("Ground").?;

    const Denies = struct {
        fn denied(_: *anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "set_component") or std.mem.eql(u8, name, "project_spawn_wave");
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gate: Gate = .{ .closed = false };
    const ctx: tools.Context = .{
        .arena = arena,
        .io = std.testing.io,
        .ops = session.ops(),
        .project_dir = buffer[0..length],
        .gate = .{ .ctx = &gate, .refuses = Gate.refuses, .denied = Denies.denied },
    };
    const before = session.stateDigest();
    var line: [128]u8 = undefined;
    const arguments = try std.fmt.bufPrint(&line, "{{\"entity\":{d},\"component\":\"MeshRenderer\",\"fields\":{{\"material\":\"red\"}}}}", .{ground});
    const set = try call(ctx, arena, "set_component", arguments);
    try std.testing.expectEqual(true, set.get("isError").?.bool);
    const said = set.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, said, "always denies set_component") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "/permissions") != null);
    try std.testing.expectEqual(before, session.stateDigest());
    // A project's own tool is refused by name too, before it is looked up.
    const wave = try call(ctx, arena, "project_spawn_wave", "{}");
    try std.testing.expectEqual(true, wave.get("isError").?.bool);
    // Reads still answer.
    var read_line: [64]u8 = undefined;
    const read = try call(ctx, arena, "get_entity", try std.fmt.bufPrint(&read_line, "{{\"entity\":{d}}}", .{ground}));
    try std.testing.expect(read.get("isError") == null or read.get("isError").?.bool == false);
    // The person's own call (the driver, a slash command's card) is theirs.
    var person = ctx;
    person.person = true;
    const own = try call(person, arena, "set_component", arguments);
    try std.testing.expect(own.get("isError") == null or own.get("isError").?.bool == false);
}
