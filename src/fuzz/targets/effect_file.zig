//! Fuzz target: an effect file (`effects/<name>.effect.json`,
//! `effects/format.zig`) — a project asset every game that plays it reads, and
//! `zigame check` too. What parses is written and read again and must give the
//! same bytes; then it is played the way a game plays it: compiled, its
//! settings set as far as they go, thrown about for a while, and every one of
//! its parts asked what it looks like. No particle may end up nowhere.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const effects = @import("../../effects/effects.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const format = effects.format;
const parts = effects.parts;

/// An effect file (`effects/format.zig`).
pub const target = Target{
    .name = "effect_file",
    .format = .json,
    .run = runEffect,
    .dictionary = &.{
        "length",  "loop",      "warm",        "settings",   "emitters",
        "beams",   "ribbons",   "fluids",      "lights",     "decals",
        "sounds",  "shakes",    "screens",     "name",       "number",
        "color",   "drives",    "least",       "most",       "burst",
        "rate",    "per_metre", "life",        "speed",      "spread",
        "shape",   "kind",      "radius",      "mesh",       "skeleton",
        "forces",  "vortex",    "pull",        "noise",      "wind",
        "parent",  "emitter",   "on",          "death",      "birth",
        "hit",     "alive",     "count",       "sheet",      "columns",
        "rows",    "sprite",    "size",        "trail",      "pours",
        "at",      "lasts",     "burst_every", "gravity",    "collide",
        "stick",   "bounce",    "screen",      "strength",   "a.rate",
        "a.color", "#ff8800",   "additive",    "target",     "where",
        "facing",  "front",     "stretch",     "importance", "plays",
        "effect",  "fire",      "by_speed",
    },
};

/// Steps of the game it is played for.
const steps = 24;

fn runEffect(allocator: Allocator, input: []const u8) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var why: format.Diag = .{};
    const definition = try format.parse(arena, input, &why);
    const first = try format.stringify(arena, definition);
    const again = format.parse(arena, first, &why) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("effect_file: the engine does not read the effect it wrote", first, err);
    };
    const second = try format.stringify(arena, again);
    if (!std.mem.eql(u8, first, second)) return common.oracle("effect_file: written again it gave different bytes", first, second);
    try play(allocator, input, definition);
}

fn play(allocator: Allocator, input: []const u8, definition: *const effects.Definition) !void {
    var system = effects.System.init(allocator, "");
    defer system.deinit();
    var why: format.Diag = .{};
    _ = system.library.put("stranger", input, &why) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("effect_file: the library refuses what the parser takes", input, err);
    };
    var named: [effects.definition.max_settings]effects.settings.Named = undefined;
    for (definition.settings, 0..) |*setting, index| {
        named[index] = .{
            .name = setting.name.slice(),
            .value = if (setting.color != null) .{ .color = .{ 0.2, 0.9, 0.1, 1 } } else .{ .number = if (index % 2 == 0) setting.most else setting.least },
        };
    }
    const handle = system.play(&.{
        .name = "stranger",
        .seed = 7,
        .target = .{ .place = .{ 3, 1, -2 } },
        .set = named[0..definition.settings.len],
    }) orelse return;
    for (0..steps) |step| {
        const along = @as(f32, @floatFromInt(step)) / effects.params.steps_per_second;
        _ = system.move(handle, .{ .position = .{ 4 * along, 1, @sin(9 * along) } });
        system.tick(&.{}, 1.0 / 60.0);
    }
    const instance = system.find(handle) orelse return;
    system.catchUp(instance, &.{});
    for (instance.emitters[0..definition.emitters.len]) |*emitter| {
        for (emitter.particles) |*particle| {
            if (!particle.isAlive()) continue;
            for (particle.position) |lane| if (!std.math.isFinite(lane)) return common.oracleRefused("effect_file: a particle is nowhere", input, error.NotFinite);
        }
    }
    look(instance);
}

/// Ask every part what it looks like, as what draws it does.
fn look(instance: *const effects.instance.Instance) void {
    const definition = instance.definition();
    const moment = parts.Moment.of(instance, 0.004);
    const eye: [3]f32 = .{ 0, 2, 6 };
    for (definition.lights, 0..) |*part, index| {
        var turns = moment.turns(part.at, part.lasts);
        while (turns.next()) |turn| std.mem.doNotOptimizeAway(parts.light(&moment, index, turn, 0.5));
    }
    for (definition.screens, 0..) |*part, index| {
        var turns = moment.turns(part.at, part.lasts);
        while (turns.next()) |turn| std.mem.doNotOptimizeAway(parts.veil(&moment, index, turn, eye));
    }
    var points: [parts.most_line_points]parts.LinePoint = undefined;
    for (definition.beams, 0..) |*part, index| {
        var turns = moment.turns(part.at, part.lasts);
        const turn = turns.next() orelse continue;
        for (0..part.strands) |strand| for (0..@as(usize, part.branches) + 1) |branch| {
            std.mem.doNotOptimizeAway(parts.beam(&moment, index, turn, @intCast(strand), @intCast(branch), &points));
        };
    }
    var band: [parts.most_band_points]parts.BandPoint = undefined;
    for (0..definition.ribbons.len) |index| {
        var turns = parts.ribbonTurns(&moment, index);
        const turn = turns.next() orelse continue;
        std.mem.doNotOptimizeAway(parts.ribbon(&moment, index, turn, &band));
    }
    for (0..effects.instance.most_marks) |number| std.mem.doNotOptimizeAway(parts.mark(&moment, number));
    var shaken: parts.Shaken = .{};
    parts.shake(&moment, eye, &shaken);
    std.mem.doNotOptimizeAway(shaken);
    var lights: [parts.most_particle_lights]parts.LitPlace = undefined;
    var line: [parts.most_trail_points]parts.LinePoint = undefined;
    for (0..definition.emitters.len) |index| {
        std.mem.doNotOptimizeAway(parts.particleLights(&moment, index, &lights, 0.5));
        for (0..@min(instance.emitters[index].particles.len, 8)) |number| {
            std.mem.doNotOptimizeAway(parts.piece(&moment, index, number));
            std.mem.doNotOptimizeAway(parts.trail(&moment, index, number, &line));
        }
    }
}
