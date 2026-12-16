//! Fuzz target: scene JSON (`scene/serialization.zig`) — scenes, screens
//! (`ui/*.json`) and snapshots. A scene that loads is saved, loaded and saved
//! again: the same bytes and the same state digest.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const serialization = @import("../../scene/serialization.zig");
const world_mod = @import("../../ecs/world.zig");
const registry_mod = @import("../../ecs/component_registry.zig");
const digest = @import("../../harness/digest.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;

/// Scene JSON (`scene/serialization.zig`): scenes, screens (`ui/*.json`),
/// snapshots — every file `zigame check` and a load read.
pub const target = Target{
    .name = "scene",
    .format = .json,
    .run = runScene,
    .dictionary = &common.scene_dictionary,
};

fn runScene(allocator: Allocator, input: []const u8) anyerror!void {
    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    try serialization.worldFromJsonDiag(allocator, &world, &registry, input, &diag);
    try sceneRoundTrip(allocator, &world, &registry);
}

/// What the engine wrote it reads back: save, load the save, save again —
/// the same bytes, and the same state digest.
pub fn sceneRoundTrip(allocator: Allocator, world: *const World, registry: *const ComponentRegistry) anyerror!void {
    const first = try serialization.worldToJson(allocator, world, registry);
    defer allocator.free(first);
    var again = World.init(allocator);
    defer again.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(allocator, &again, registry, first, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        std.debug.print("\nfuzz oracle: scene: {s}\n", .{diag.message()});
        return common.oracleRefused("scene: the engine does not load the scene it wrote", first, err);
    };
    const second = try serialization.worldToJson(allocator, &again, registry);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("scene: saving the reloaded scene wrote different bytes", first, second);
    if (digest.worldDigest(world, registry) != digest.worldDigest(&again, registry)) {
        return common.oracle("scene: the reloaded world's state digest differs", first, second);
    }
}
