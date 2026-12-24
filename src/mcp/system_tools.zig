//! The MCP tools for the game systems with tools of their own: procedural planets, crowds,
//! networking, fighting frame data, vertex-animation bakes: the handlers `tools.call` dispatches to
//! (`callTool`'s switch), each one op through `ctx.ops` and its answer as the tool result's text.
//! Split out of `tools.zig`, which re-exports the public writers other doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeRefusal = tool_args.writeRefusal;
const writeSentence = tool_args.writeSentence;

// ─── Procedural worlds (docs/PROCGEN.md) ─────────────────────────────────────

/// `planet_stats`: every world's numbers (or one's), as JSON rows.
pub fn planetStats(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const rows = ctx.ops.planetStats(ctx.arena, .{ .entity = try args.optionalEntity("entity") }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginArray();
    for (rows) |row| try writePlanetStats(&json, row);
    try json.endArray();
    try writeTextResult(out, document.written());
}

fn writePlanetStats(json: *Stringify, row: api.PlanetStats) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("entity");
    try json.write(row.entity);
    try json.objectField("name");
    try json.write(row.getName());
    try json.objectField("kind");
    try json.write(@tagName(row.kind));
    try json.objectField("seed");
    try json.write(row.seed);
    try json.objectField("radius");
    try json.write(row.radius);
    try json.objectField("size");
    try json.write(row.size);
    try json.objectField("max_height");
    try json.write(row.max_height);
    try json.objectField("graph");
    try json.write(row.getGraph());
    try json.objectField("edits_path");
    try json.write(row.getEdits());
    inline for (.{ "wanted", "visible", "cached", "pending", "empty", "triangles", "vertices", "chunk_builds", "sample_ms", "mesh_ms", "edits", "last_edit_chunks", "last_edit_ms", "collision_bodies", "scatter_instances", "structures", "structure_pieces" }) |field| {
        try json.objectField(field);
        try json.write(@field(row, field));
    }
    if (row.terrain) |terrain| {
        try json.objectField("terrain");
        try json.write(terrain);
    }
    try json.objectField("per_level");
    try json.write(row.per_level);
    try json.objectField("digest");
    try json.print("\"{x:0>16}\"", .{row.digest});
    try json.objectField("world_digest");
    try json.print("\"{x:0>16}\"", .{row.world_digest});
    try json.endObject();
}

/// `regenerate_region`: drop a world's chunks in a region and answer the count.
pub fn regenerateRegion(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const space_text = (try args.optionalString("space")) orelse "world";
    const space = std.meta.stringToEnum(api.PlanetSpace, space_text) orelse return args.fail("argument \"space\" must be world or local", .{});
    const result = ctx.ops.regenerateRegion(.{
        .entity = try args.requiredEntity("entity"),
        .center = try args.optionalVec3("center"),
        .radius = try args.optionalF32("radius", 0),
        .space = space,
        .now = (try args.optionalBool("now")) orelse false,
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("dropped");
    try json.write(result.dropped);
    try json.objectField("rebuilt");
    try json.write(result.rebuilt);
    try json.objectField("ms");
    try json.write(result.ms);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `edit_planet`: one dig, fill or smooth; answers what it remeshed.
pub fn editPlanet(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const op_text = (try args.optionalString("op")) orelse "dig";
    const op = std.meta.stringToEnum(api.PlanetEditOp, op_text) orelse return args.fail("argument \"op\" must be dig, fill or smooth", .{});
    const shape_text = (try args.optionalString("shape")) orelse "sphere";
    const shape = std.meta.stringToEnum(api.PlanetEditShape, shape_text) orelse return args.fail("argument \"shape\" must be sphere or box", .{});
    const space_text = (try args.optionalString("space")) orelse "world";
    const space = std.meta.stringToEnum(api.PlanetSpace, space_text) orelse return args.fail("argument \"space\" must be world or local", .{});
    const center = (try args.optionalVec3("center")) orelse return args.fail("missing required argument \"center\"", .{});
    const result = ctx.ops.editPlanet(.{
        .entity = try args.requiredEntity("entity"),
        .op = op,
        .shape = shape,
        .center = center,
        .radius = try args.optionalF32("radius", 1),
        .half_extents = try args.optionalVec3("half_extents"),
        .space = space,
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("chunks");
    try json.write(result.chunks);
    try json.objectField("ms");
    try json.write(result.ms);
    try json.objectField("edits");
    try json.write(result.edits);
    try json.objectField("saved");
    try json.write(result.saved);
    try json.objectField("edits_path");
    try json.write(result.getEditsPath());
    if (result.getProblem().len > 0) {
        try json.objectField("problem");
        try json.write(result.getProblem());
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

// ─── Crowds (docs/SCALE.md) ────────────────────────────────

/// `crowd_stats`: every crowd's numbers, as the CLI's `zigame crowd stats --json` prints them.
pub fn crowdStats(ctx: Context, out: *Stringify) CallError!void {
    const result = ctx.ops.crowdStats(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeCrowdStats(&json, result);
    try writeTextResult(out, document.written());
}

/// The `crowd_stats` document: `threads` and one object per crowd.
pub fn writeCrowdStats(json: *Stringify, result: api.CrowdStats) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("threads");
    try json.write(result.threads);
    try json.objectField("crowds");
    try json.beginArray();
    for (result.crowds) |stat| {
        try json.beginObject();
        try json.objectField("entity");
        try json.write(stat.entity);
        try json.objectField("name");
        try json.write(stat.name);
        try json.objectField("alive");
        try json.write(stat.alive);
        try json.objectField("capacity");
        try json.write(stat.capacity);
        try json.objectField("spawned");
        try json.write(stat.spawned);
        try json.objectField("deaths");
        try json.write(stat.deaths);
        try json.objectField("ticks");
        try json.write(stat.ticks);
        try json.objectField("field_cells");
        try json.write(stat.field_cells);
        try json.objectField("field_rebuilds");
        try json.write(stat.field_rebuilds);
        try json.objectField("phase_ms");
        try json.beginObject();
        for (api.crowd_phase_names, stat.phase_ms) |name, ms| {
            try json.objectField(name);
            try json.write(ms);
        }
        try json.endObject();
        try json.objectField("last_tick_ms");
        try json.write(stat.last_tick_ms);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

// ─── Cloth (real-time XPBD garments) ───────────────────────────────────────

/// `cloth_stats`: every cloth garment's diagnostics and zero-penetration telemetry.
pub fn clothStats(ctx: Context, out: *Stringify) CallError!void {
    const result = ctx.ops.clothStats(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeClothStats(&json, result);
    try writeTextResult(out, document.written());
}

/// The `cloth_stats` document: one object per active `Cloth` entity.
pub fn writeClothStats(json: *Stringify, result: api.ClothStats) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("cloths");
    try json.beginArray();
    for (result.cloths) |stat| {
        try json.beginObject();
        try json.objectField("entity");
        try json.write(stat.entity);
        try json.objectField("name");
        try json.write(stat.name);
        try json.objectField("preset");
        try json.write(stat.preset);
        try json.objectField("layer");
        try json.write(stat.layer);
        try json.objectField("particles");
        try json.write(stat.particles);
        try json.objectField("triangles");
        try json.write(stat.triangles);
        try json.objectField("substeps");
        try json.write(stat.substeps);
        try json.objectField("body_contacts");
        try json.write(stat.body_contacts);
        try json.objectField("self_contacts");
        try json.write(stat.self_contacts);
        try json.objectField("layer_contacts");
        try json.write(stat.layer_contacts);
        try json.objectField("max_body_penetration");
        try json.write(stat.max_body_penetration);
        try json.objectField("max_chord_penetration");
        try json.write(stat.max_chord_penetration);
        try json.objectField("max_self_penetration");
        try json.write(stat.max_self_penetration);
        try json.objectField("mean_fold_angle");
        try json.write(stat.mean_fold_angle);
        try json.objectField("last_tick_ms");
        try json.write(stat.last_tick_ms);
        try json.objectField("ticks");
        try json.write(stat.ticks);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

// ─── Animation state machines (docs/RENDERING.md → "State machines") ──────

/// `animation_states`: where one character's machine is. The answer is
/// bounded by the component's own capacities (9 layers, 16 parameters, 8
/// transitions), so it stays far under `answer_budget.ceiling`.
pub fn animationStates(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const frames = try args.optionalU32("frames", 120);
    if (frames == 0) return args.fail("frames is at least 1", .{});
    const report = ctx.ops.animationStates(ctx.arena, .{
        .entity = try args.requiredEntity("entity"),
        .frames = frames,
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeAnimationStates(&json, report);
    try writeTextResult(out, document.written());
}

/// The `animation_states` document. A field that says nothing (no fade
/// running, a layer already entered) is left out.
pub fn writeAnimationStates(json: *Stringify, report: api.AnimationStatesReport) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("entity");
    try json.write(report.entity);
    try json.objectField("name");
    try json.write(report.name);
    try json.objectField("machine");
    try json.write(report.machine);
    if (!report.loaded) {
        try json.objectField("note");
        try json.write("the machine file cannot be read: zigame check says why");
    }
    try json.objectField("frame");
    try json.write(report.frame);
    try json.objectField("layers");
    try json.beginArray();
    for (report.rows) |row| {
        try json.beginObject();
        try json.objectField("layer");
        try json.write(row.layer);
        try json.objectField("state");
        try json.write(row.state);
        try json.objectField("clip");
        try json.write(row.clip);
        try json.objectField("time");
        try json.write(row.time);
        if (row.from.len != 0) {
            try json.objectField("from");
            try json.write(row.from);
            try json.objectField("fade");
            try json.write(row.fade);
        }
        if (!row.started) {
            try json.objectField("started");
            try json.write(false);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("parameters");
    try json.beginArray();
    for (report.parameters) |parameter| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(parameter.name);
        try json.objectField("kind");
        try json.write(parameter.kind);
        try json.objectField("value");
        try json.write(parameter.value);
        try json.objectField("set");
        try json.write(parameter.set);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("taken");
    try json.beginArray();
    for (report.taken) |taken| {
        try json.beginObject();
        try json.objectField("frames_ago");
        try json.write(taken.frames_ago);
        try json.objectField("layer");
        try json.write(taken.layer);
        try json.objectField("from");
        try json.write(taken.from);
        try json.objectField("to");
        try json.write(taken.to);
        try json.objectField("when");
        try json.write(taken.when);
        try json.endObject();
    }
    try json.endArray();
    if (report.older != 0) {
        try json.objectField("older");
        try json.write(report.older);
    }
    try json.endObject();
}

/// `animation_graph`: one machine drawn as the editor's state graph shows it,
/// to a PNG (the `animation_graph` op). The answer is the path, the layout's
/// numbers and where each layer is — a few hundred bytes — and the picture
/// itself, inline, as `screenshot` answers.
pub fn animationGraph(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const result = ctx.ops.animationGraph(ctx.arena, .{
        .entity = try args.optionalEntity("entity"),
        .file = try args.optionalString("file"),
        .out = try args.optionalString("out"),
        .scale = try args.optionalF32("scale", 1),
    }) catch |err| return writeOpsError(out, err);
    const png: ?[]u8 = tools.readProjectFile(ctx, result.path) catch null;
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeAnimationGraph(&json, result);
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try tool_args.writeTextBlock(out, document.written());
    if (png) |bytes| {
        const encoder = std.base64.standard.Encoder;
        const encoded = encoder.encode(try ctx.arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
        try out.beginObject();
        try out.objectField("type");
        try out.write("image");
        try out.objectField("data");
        try out.write(encoded);
        try out.objectField("mimeType");
        try out.write("image/png");
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
}

/// The `animation_graph` document. `unshown` only when a transition could not
/// be drawn.
pub fn writeAnimationGraph(json: *Stringify, result: api.AnimationGraphResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("path");
    try json.write(result.path);
    try json.objectField("machine");
    try json.write(result.machine);
    try json.objectField("width");
    try json.write(result.width);
    try json.objectField("height");
    try json.write(result.height);
    try json.objectField("states");
    try json.write(result.states);
    try json.objectField("transitions");
    try json.write(result.transitions);
    try json.objectField("overlaps");
    try json.write(result.overlaps);
    if (result.unshown > 0) {
        try json.objectField("unshown");
        try json.write(result.unshown);
    }
    try json.objectField("where");
    try json.write(result.where);
    try json.endObject();
}

// ─── Limb IK (docs/RENDERING.md -> "Limb IK") ─────────────────────────────

/// `limb_stats`: every `LimbIk` limb with what the last tick measured. A lean
/// answer (`answer_budget`): the rows stop at the budget and `next` says how
/// to read the rest — `filter` (part of the entity's or the limb's name), or
/// `detail` for every row with its target, goal and fingers.
pub fn limbStats(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const filter = (try args.optionalString("filter")) orelse "";
    const detail = (try args.optionalBool("detail")) orelse false;
    const result = ctx.ops.limbStats(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeLimbStats(&json, result, .{ .filter = filter, .detail = detail, .budget = &document });
    try writeTextResult(out, document.written());
}

/// Which rows `writeLimbStats` writes, and how much of each.
pub const LimbStatsView = struct {
    /// Part of the entity's or the limb's name, any case; "" is every limb.
    filter: []const u8 = "",
    /// Every row, and every field of it.
    detail: bool = false,
    /// The document being written, to stop at the budget (null: no budget).
    budget: ?*std.Io.Writer.Allocating = null,
};

/// The `limb_stats` document: `{"playing", "total", "limbs": [...], "more", "next"}`.
pub fn writeLimbStats(json: *Stringify, result: api.LimbStats, view: LimbStatsView) Stringify.Error!void {
    var matched: usize = 0;
    for (result.limbs) |stat| {
        if (limbMatches(stat, view.filter)) matched += 1;
    }
    try json.beginObject();
    try json.objectField("playing");
    try json.write(result.playing);
    try json.objectField("total");
    try json.write(result.limbs.len);
    if (view.filter.len > 0) {
        try json.objectField("matched");
        try json.write(matched);
    }
    try json.objectField("limbs");
    try json.beginArray();
    var shown: usize = 0;
    for (result.limbs) |stat| {
        if (!limbMatches(stat, view.filter)) continue;
        if (view.budget) |document| {
            if (!view.detail and document.written().len >= answer_budget.rows_chars) break;
        }
        try writeLimb(json, stat, view.detail);
        shown += 1;
    }
    try json.endArray();
    if (matched > shown) {
        try json.objectField("more");
        try json.write(matched - shown);
        try json.objectField("next");
        try json.print("\"{d} of {d} shown: filter (part of an entity's or a limb's name) narrows; detail: true answers every row\"", .{ shown, matched });
    }
    try json.endObject();
}

fn limbMatches(stat: api.LimbStat, filter: []const u8) bool {
    return answer_budget.matches(stat.name, filter) or answer_budget.matches(stat.limb, filter);
}

fn writeLimb(json: *Stringify, stat: api.LimbStat, detail: bool) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("entity");
    try json.write(stat.entity);
    try json.objectField("name");
    try json.write(stat.name);
    try json.objectField("limb");
    try json.write(stat.limb);
    try json.objectField("bone");
    try json.write(stat.bone);
    try json.objectField("mode");
    try json.write(stat.mode);
    try json.objectField("planted");
    try json.write(stat.planted);
    try json.objectField("reach");
    try json.print("{d:.3}", .{stat.reach});
    try json.objectField("gap");
    try json.print("{d:.4}", .{stat.gap});
    try json.objectField("drift_mm");
    try json.print("{d:.3}", .{stat.drift_mm});
    try json.objectField("palm");
    if (stat.palm) |degrees| try json.print("{d:.2}", .{degrees}) else try json.write(null);
    try json.objectField("surface");
    if (stat.surface) |metres| try json.print("{d:.4}", .{metres}) else try json.write(null);
    if (stat.missing) {
        try json.objectField("missing");
        try json.write(true);
    }
    if (stat.stepping) {
        try json.objectField("stepping");
        try json.write(true);
    }
    if (detail) {
        try json.objectField("target");
        try json.write(stat.target);
        try json.objectField("goal");
        try json.write(stat.goal);
        try json.objectField("shown");
        try json.write(stat.shown);
        try json.objectField("touching");
        try json.write(stat.touching);
        try json.objectField("found");
        try json.write(stat.found);
    }
    try json.endObject();
}

/// `crowd_spawn`: units into a crowd; answers how many fit.
pub fn crowdSpawn(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const result = ctx.ops.crowdSpawn(.{
        .entity = try args.requiredEntity("entity"),
        .count = try args.optionalU32("count", 1),
        .position = try args.optionalVec3("position"),
        .radius = try args.optionalF32("radius", 0),
    }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "{{\"spawned\":{d},\"alive\":{d}}}", .{ result.spawned, result.alive });
}

/// `crowd_damage`: hurt or kill in a radius; answers the counts.
pub fn crowdDamage(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const position = (try args.optionalVec3("position")) orelse return args.fail("missing required argument \"position\"", .{});
    const result = ctx.ops.crowdDamage(.{
        .entity = try args.requiredEntity("entity"),
        .position = position,
        .radius = try args.optionalF32("radius", 0),
        .amount = try args.optionalF32("amount", 0),
    }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "{{\"affected\":{d},\"killed\":{d},\"alive\":{d}}}", .{ result.affected, result.killed, result.alive });
}

/// `crowd_query`: the units in a radius, the first `max` with their rows.
pub fn crowdQuery(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const position = (try args.optionalVec3("position")) orelse return args.fail("missing required argument \"position\"", .{});
    const max = try args.optionalU32("max", 32);
    if (max > 4096) return args.fail("argument \"max\" is at most 4096", .{});
    const result = ctx.ops.crowdQuery(ctx.arena, .{
        .entity = try args.requiredEntity("entity"),
        .position = position,
        .radius = try args.optionalF32("radius", 0),
        .max = max,
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("count");
    try json.write(result.count);
    try json.objectField("units");
    try json.beginArray();
    for (result.units) |unit| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(unit.id);
        try json.objectField("x");
        try json.write(unit.x);
        try json.objectField("y");
        try json.write(unit.y);
        try json.objectField("z");
        try json.write(unit.z);
        try json.objectField("health");
        try json.write(unit.health);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `net_simulate`: the harness's report, its headline numbers first
/// (docs/NETWORKING.md → "Verifying netcode").
pub fn netSimulate(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.NetSimulateRequest = .{};
    const model_text = (try args.optionalString("model")) orelse "lockstep";
    const model = std.meta.stringToEnum(api.NetModel, model_text) orelse return args.fail("argument \"model\" must be lockstep, rollback or state_sync", .{});
    const players = try args.optionalU32("players", defaults.players);
    if (players > 16) return args.fail("argument \"players\" is 0 to 16", .{});
    const peers = try args.optionalU32("peers", defaults.peers);
    if (peers < 2 or peers > 16) return args.fail("argument \"peers\" is 2 to 16", .{});
    // `net/live.zig`'s `input_players_sentence`, in the tool's words.
    if (model != .state_sync and @max(peers, players) > 8) return args.fail("lockstep and rollback take at most 8 players (their input message speaks of 8 slots); state sync takes up to 16", .{});
    const seconds: f64 = try args.optionalF32("seconds", @floatCast(defaults.seconds));
    const seed = (try args.optionalU64("seed")) orelse defaults.seed;
    const request: api.NetSimulateRequest = .{
        .peers = @intCast(peers),
        .model = model,
        .latency_ms = try args.optionalU32("latency_ms", defaults.latency_ms),
        .jitter_ms = try args.optionalU32("jitter_ms", defaults.jitter_ms),
        .loss_percent = try args.optionalF32("loss_percent", defaults.loss_percent),
        .duplicate_percent = try args.optionalF32("duplicate_percent", defaults.duplicate_percent),
        .reorder_percent = try args.optionalF32("reorder_percent", defaults.reorder_percent),
        .seconds = seconds,
        .seed = seed,
        .players = @intCast(players),
        .host_idle = (try args.optionalBool("host_idle")) orelse false,
        .shots = try args.optionalU32("shots", defaults.shots),
    };
    const result = ctx.ops.netSimulate(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("in_sync");
    try json.write(result.in_sync);
    try json.objectField("ticks");
    try json.write(result.ticks);
    try json.objectField("digests_compared");
    try json.write(result.digests_compared);
    try json.objectField("desync_tick");
    try json.write(result.desync_tick);
    try json.objectField("rollbacks");
    try json.write(result.rollbacks);
    try json.objectField("bytes_per_second");
    try json.write(result.bytes_per_second);
    try json.objectField("refusal");
    try json.write(if (result.refusal.len == 0) null else result.refusal);
    if (model == .state_sync) {
        try json.objectField("corrections");
        try json.write(result.corrections);
        try json.objectField("correction_max_cm");
        try json.write(result.correction_max_cm);
        try json.objectField("correction_mean_cm");
        try json.write(result.correction_mean_cm);
        try json.objectField("client_bytes_per_second");
        try json.write(result.client_bytes_per_second);
        try json.objectField("interpolation_ms");
        try json.write(result.interpolation_ms);
        try json.objectField("stream_mismatches");
        try json.write(result.stream_mismatches);
        try json.objectField("replay_mismatch_tick");
        try json.write(result.replay_mismatch_tick);
        try json.objectField("actions");
        try json.write(result.actions);
        try json.objectField("cues");
        try json.write(result.cues);
        try json.objectField("hits");
        try json.write(result.hits);
    }
    try json.objectField("summary");
    try json.write(std.mem.trimEnd(u8, result.report_text, "\n"));
    try json.objectField("report");
    try json.print("{s}", .{result.report_json});
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `allow_game_network`: the person already said yes before this runs (the
/// approval card, or the CLI's own prompt: the tool asks every time it is not
/// remembered), so this opens the game's waiting request — or answers, as an
/// error result in words, why nothing opened.
pub fn allowGameNetwork(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request = try args.requiredString("request");
    const answer = ctx.ops.allowGameNetwork(ctx.arena, request) catch |err| return writeOpsError(out, err);
    if (answer.opened) return writeTextResult(out, answer.text);
    try tool_args.writeErrorText(out, answer.text);
}

/// `net_status`: the live session's numbers as one object.
pub fn netStatus(ctx: Context, out: *Stringify) CallError!void {
    const result = ctx.ops.netStatus(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    inline for (@typeInfo(api.NetStatus).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "peers")) continue;
        try json.objectField(name);
        try json.write(@field(result, name));
    }
    try json.objectField("peers");
    try json.beginArray();
    for (result.peers) |peer| {
        try json.beginObject();
        try json.objectField("peer");
        try json.write(peer.peer);
        try json.objectField("slot");
        try json.write(peer.slot);
        try json.objectField("address");
        try json.write(peer.address);
        try json.objectField("rtt_ms");
        try json.write(peer.rtt_ms);
        try json.objectField("transport");
        try json.write(peer.transport);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `judged_shots`: how the players' last blows came out on this host, in words.
pub fn judgedShots(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.JudgedShotsRequest = .{};
    const player = try args.optionalU32("player", defaults.player);
    if (player > 16) return args.fail("argument \"player\" is 1 to 16", .{});
    const text = ctx.ops.judgedShots(ctx.arena, .{
        .player = @intCast(player),
        .max = try args.optionalU32("max", defaults.max),
    }) catch |err| return writeRefusal(ctx, out, "judged_shots", err);
    try writeTextResult(out, text);
}

/// `who_is_told`: the host's rules over the world as it is now, in words.
pub fn whoIsTold(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.WhoIsToldRequest = .{};
    const player = try args.optionalU32("player", defaults.player);
    if (player > 16) return args.fail("argument \"player\" is 1 to 16", .{});
    const text = ctx.ops.whoIsTold(ctx.arena, .{
        .player = @intCast(player),
        .entity = try args.optionalEntity("entity"),
        .max = try args.optionalU32("max", defaults.max),
    }) catch |err| return writeRefusal(ctx, out, "who_is_told", err);
    try writeTextResult(out, text);
}

/// The `fighter_frames` tool.
pub fn fighterFrames(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.FighterFramesRequest = .{
        .path = try args.requiredString("path"),
        .move = (try args.optionalString("move")) orelse "",
    };
    const result = ctx.ops.fighterFrames(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("name");
    try json.write(result.name);
    try json.objectField("moves");
    try json.beginArray();
    for (result.moves) |move| {
        try json.beginObject();
        inline for (@typeInfo(api.MoveFrames).@"struct".field_names) |name| {
            try json.objectField(name);
            try json.write(@field(move, name));
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `bake_vat`: the bake's numbers, as `zigame vat --json` prints them.
pub fn bakeVat(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.BakeVatRequest = .{
        .model = try args.requiredString("model"),
        .clips = (try args.optionalString("clips")) orelse "",
        .fps = try args.optionalF32("fps", 30),
    };
    const result = ctx.ops.bakeVat(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.write(result);
    try writeTextResult(out, document.written());
}
