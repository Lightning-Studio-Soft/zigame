//! Read the current entity's coat or the file's own declarations. Only
//! derived reports in the project cache may be written through this op.
const std = @import("std");
const Session = @import("ops.zig").Session;
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const log = @import("../util/log.zig").scoped(.ops);
const check = @import("../creature/check.zig");
const contract = @import("api/creature.zig");

pub fn opCheckCreature(ctx: *anyopaque, allocator: std.mem.Allocator, request: contract.Request) api.Error!contract.Result {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if ((request.model == null) == (request.entity == null)) return fail("Give one model or one entity.");
    if (!std.mem.startsWith(u8, request.out, ".zigame/") or @import("../assets/asset_path.zig").escapesProject(request.out)) return fail("Write the pictures under .zigame/.");
    const storage = try api.newArena(allocator);
    errdefer api.freeArena(storage);
    var input = check.Input{ .model = request.model orelse "", .out = request.out };
    if (request.entity) |entity| {
        if (!session.world.isAlive(entity)) return fail("The entity does not exist.");
        const mesh = session.world.getComponent(entity, components.MeshRenderer) orelse return fail("The entity has no MeshRenderer.");
        input.model = mesh.getMesh();
        input.entity = true;
        input.fur = session.world.getComponent(entity, components.Fur);
    }
    const result = check.run(storage.allocator(), &session.project, input) catch |err| {
        log.err("check_creature: {s} ({s}). Check the model, its .creature.json and the coat maps.", .{ input.model, @errorName(err) });
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
    };
    return .{ .arena = storage, .report = result };
}
fn fail(why: []const u8) api.Error {
    log.err("check_creature: {s}", .{why});
    return error.InvalidField;
}
