//! Fuzz target: a saved game (`save/save.zig`) — a player's file, and the one
//! a player downloads to skip a level. It is summarised, applied to a scene
//! through `readWith` (its script states, edit logs and crowds too; a
//! `crowds` blob is restored by the load's ids into the `crowd_state`
//! target's scene and stepped), saved, and the save applied to a fresh copy
//! of the scene: the same bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const crowd_state = @import("crowd_state.zig");
const save = @import("../../save/save.zig");
const serialization = @import("../../scene/serialization.zig");
const world_mod = @import("../../ecs/world.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const World = world_mod.World;

/// The scene a save is applied to: game variables, two `Persist` entities and
/// one that is not saved.
const save_scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Game","parent":null,"components":{"Variables":{"vars":[{"name":"coins","number":0},{"name":"lives","number":3}]}}},
    \\{"id":1,"name":"Player","parent":null,"components":{"Transform":{"position":[0,1,0]},"Health":{},"Persist":{"key":"player"}}},
    \\{"id":2,"name":"Door","parent":null,"components":{"Transform":{},"Door":{},"Persist":{"key":"door"}}},
    \\{"id":3,"name":"Rock","parent":null,"components":{"Transform":{"position":[2,0,0]}}}]}
;

/// A saved game (`save/save.zig`): a player's file, and a file a player
/// downloads to skip a level.
pub const target = Target{
    .name = "save",
    .format = .json,
    .run = runSave,
    .dictionary = &(common.component_dictionary ++ [_][]const u8{ "zigame_save", "engine", "project", "scene", "playtime", "variables", "entities", "key", "script_states", "procgen", "entity", "edits", "crowds", "version" }),
};

fn runSave(allocator: Allocator, input: []const u8) anyerror!void {
    const summary = try save.summarize(allocator, input);
    save.freeSummary(allocator, summary);

    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, save_scene);
    var restored: save.RestoredExtras = .{ .allocator = allocator };
    defer restored.deinit();
    const applied = try save.readWith(allocator, &world, &registry, input, &restored);
    for (restored.mappings) |pair| _ = restored.resolve(pair.saved);
    if (restored.crowds_b64) |encoded| try restoreCrowds(allocator, encoded, &restored);

    // What the engine saves after that load, it loads again to the same save,
    // its script states, edit logs and crowds included.
    const header = save.Header{ .scene = applied.scene(), .playtime = if (std.math.isFinite(applied.playtime)) applied.playtime else 0 };
    const first = try save.writeWith(allocator, &world, &registry, header, extrasOf(&restored));
    defer allocator.free(first);
    var fresh = World.init(allocator);
    defer fresh.deinit();
    try serialization.worldFromJson(allocator, &fresh, &registry, save_scene);
    var again: save.RestoredExtras = .{ .allocator = allocator };
    defer again.deinit();
    _ = save.readWith(allocator, &fresh, &registry, first, &again) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("save: the engine does not load the save it wrote", first, err);
    };
    const second = try save.writeWith(allocator, &fresh, &registry, header, extrasOf(&again));
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("save: saving after loading the save wrote different bytes", first, second);
}

/// What `readWith` handed back, as `writeWith` takes it.
fn extrasOf(restored: *const save.RestoredExtras) save.Extras {
    return .{ .script_states_json = restored.script_states_json, .procgen = restored.procgen, .crowds_b64 = restored.crowds_b64 };
}

/// The save's `crowds`, decoded as `load_game` decodes it and restored into
/// the crowd target's scene by the ids the load gave out (`restoreMapped`).
fn restoreCrowds(allocator: Allocator, encoded: []const u8, restored: *const save.RestoredExtras) !void {
    const length = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return;
    const raw = try allocator.alloc(u8, length);
    defer allocator.free(raw);
    std.base64.standard.Decoder.decode(raw, encoded) catch return;
    var scene = try crowd_state.Scene.init(allocator);
    defer scene.deinit();
    scene.crowds.restoreMapped(raw, restored) catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    try scene.crowds.tick(&scene.world, 1.0 / 30.0);
}
