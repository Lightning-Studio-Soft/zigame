//! Fuzz target: the old names in a scene (`scene/old_names.zig`), which
//! `zigame upgrade` rewrites in a project's files. The renames are made up
//! (`ecs/renamed_fixture.zig`). What it finds is in the text, one after the
//! other; the text it makes says no old name any more, but for one it told to
//! stay; and that text is the same scene.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const renamed_fixture = @import("../../ecs/renamed_fixture.zig");
const registry_mod = @import("../../ecs/component_registry.zig");
const world_mod = @import("../../ecs/world.zig");
const old_names = @import("../../scene/old_names.zig");
const serialization = @import("../../scene/serialization.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;

/// Old names in a scene (`scene/old_names.zig`): what an upgrade rewrites.
pub const target = Target{
    .name = "old_names",
    .format = .json,
    .run = runOldNames,
    .dictionary = &(common.scene_keys ++ [_][]const u8{
        "Clasp",      "Grip",          "range",            "distance",            "reach",     "digits",    "fingers", "width",
        "size",       "cube",          "box",              "ball",                "shape",     "note",      "shows",   "Clasp.range",
        "Clasp.note", "Grip.distance", "Hero/Clasp.shape", " Clasp , Grip.range", "reactions", "do",        "target",  "value",
        "set_field",  "Transform",     "position",         "Pin",                 "Fastening", "Pin.shows",
    }),
};

fn runOldNames(allocator: Allocator, input: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    try renamed_fixture.register(&registry);
    try registry.register(renamed_fixture.fastening);

    const found = try old_names.find(arena, &registry, .entities, input);
    try common.placesInOrder("old_names", input, found);
    const today = try old_names.rewrite(arena, input, found);
    for (try old_names.find(arena, &registry, .entities, today)) |again| {
        if (again.left.len == 0) return common.oracle("old_names: a scene rewritten in today's names says an old one", input, today);
    }

    const first = saved(allocator, &registry, input) catch |err| {
        if (err == error.OutOfMemory) return err;
        const text = saved(allocator, &registry, today) catch return err;
        defer allocator.free(text);
        return common.oracle("old_names: a scene that does not load does once its names are rewritten", input, today);
    };
    defer allocator.free(first);
    const second = saved(allocator, &registry, today) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("old_names: a scene that loads does not once its names are rewritten", today, err);
    };
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("old_names: the scene is another one once its names are rewritten", first, second);
}

/// `text` loaded and saved again, in today's names: a text that names a
/// component is kept as it was written, and understood where it is used.
/// Caller frees.
fn saved(allocator: Allocator, registry: *const ComponentRegistry, text: []const u8) anyerror![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    try serialization.worldFromJsonDiag(allocator, &world, registry, text, &diag);
    const written = try serialization.worldToJson(allocator, &world, registry);
    defer allocator.free(written);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    return allocator.dupe(u8, try old_names.current(arena_state.allocator(), registry, .entities, written));
}
