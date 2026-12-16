//! The physics tools on a real session: `make_ragdoll` writes the humanoid
//! (docs/PHYSICS.md → "Ragdolls") and answers its root, and a height it cannot
//! build is the tool's error rather than a broken figure.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;

fn call(ctx: tools.Context, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, name, arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

test "make_ragdoll answers the root of eleven jointed bodies, and refuses a height it cannot build" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const made = try call(ctx, arena, "make_ragdoll", "{\"position\":[1,0,2],\"height\":2.0,\"name\":\"Dummy\"}");
    try std.testing.expect(made.get("isError") == null);
    const answer = try std.json.parseFromSlice(std.json.Value, arena, text(made), .{});
    const doll: u32 = @intCast(answer.value.object.get("entity").?.integer);
    try std.testing.expectEqualStrings("Dummy", session.world.getName(doll).?);
    var joints: usize = 0;
    var iter = session.world.entityIterator();
    while (iter.next()) |entity| {
        if (session.world.getParent(entity) != doll) continue;
        if (session.world.getComponent(entity, components.Joint) != null) joints += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), joints);

    const refused = try call(ctx, arena, "make_ragdoll", "{\"height\":50}");
    try std.testing.expectEqual(true, refused.get("isError").?.bool);
}

test "ragdoll_pose sets the dials and pose on a ragdoll's root, and break_now shatters a Breakable into its pieces" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    // The fractured box the Breakable swaps in.
    const fixtures = @import("../assets/fixtures.zig");
    const wall = try fixtures.fracturedBoxGlb(allocator, .{ 0.15, 1, 1 }, 6, 7);
    defer allocator.free(wall);
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/wall.glb", .data = wall });
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const made = try call(ctx, arena, "make_ragdoll", "{\"name\":\"Worker\"}");
    const doll: u32 = @intCast((try std.json.parseFromSlice(std.json.Value, arena, text(made), .{})).value.object.get("entity").?.integer);
    var pose_json: [128]u8 = undefined;
    const posed = try call(ctx, arena, "ragdoll_pose", try std.fmt.bufPrint(&pose_json, "{{\"entity\":{d},\"strength\":0.8,\"limp\":false,\"pose\":{{\"ForearmLeft\":90}}}}", .{doll}));
    try std.testing.expect(posed.get("isError") == null);
    const active = session.world.getComponent(doll, components.ActiveRagdoll).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), active.strength, 1e-6);
    try std.testing.expect(active.pose[5].set);
    // A dial out of range and a part it does not have are the tool's errors.
    var bad_json: [64]u8 = undefined;
    const bad = try call(ctx, arena, "ragdoll_pose", try std.fmt.bufPrint(&bad_json, "{{\"entity\":{d},\"balance\":9}}", .{doll}));
    try std.testing.expectEqual(true, bad.get("isError").?.bool);
    // The refusal says what was wrong in the tool's own words, not a
    // registry error about component names (the live check's finding).
    try std.testing.expect(std.mem.indexOf(u8, text(bad), "0 to 2") != null);
    const tail = try call(ctx, arena, "ragdoll_pose", try std.fmt.bufPrint(&bad_json, "{{\"entity\":{d},\"pose\":{{\"Tail\":1}}}}", .{doll}));
    try std.testing.expect(std.mem.indexOf(u8, text(tail), "part") != null);

    const spawned = try call(ctx, arena, "spawn", "{\"name\":\"Wall\",\"components\":{\"Transform\":{\"position\":[0,1,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[0.15,1,1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Breakable\":{\"pieces\":\"assets/wall.glb\"}}}");
    const wall_entity: u32 = @intCast((try std.json.parseFromSlice(std.json.Value, arena, text(spawned), .{})).value.object.get("entity").?.integer);
    var break_json: [64]u8 = undefined;
    const broken = try call(ctx, arena, "break_now", try std.fmt.bufPrint(&break_json, "{{\"entity\":{d}}}", .{wall_entity}));
    try std.testing.expect(broken.get("isError") == null);
    const pieces = (try std.json.parseFromSlice(std.json.Value, arena, text(broken), .{})).value.object.get("pieces").?.integer;
    try std.testing.expectEqual(@as(i64, 6), pieces);
    // Not a Breakable: refused.
    const not_breakable = try call(ctx, arena, "break_now", try std.fmt.bufPrint(&break_json, "{{\"entity\":{d}}}", .{doll}));
    try std.testing.expectEqual(true, not_breakable.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text(not_breakable), "no Breakable") != null);
    // The wall is rubble now (break_now while stopped): not a Breakable either.
    const again = try call(ctx, arena, "break_now", try std.fmt.bufPrint(&break_json, "{{\"entity\":{d}}}", .{wall_entity}));
    try std.testing.expect(std.mem.indexOf(u8, text(again), "no Breakable") != null);
}
