//! The `zigame` subcommands for a game's own systems: screens, crowds, progress, planets,
//! vertex-animation bakes, made sounds and music, fighters, rumble, game variables, networking,
//! sounds. Split out of `commands.zig`, whose `execute` dispatches here; each command opens a
//! `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const planet_command = @import("planet_command.zig");
const copies_command = @import("copies_command.zig");
const host_mode = @import("../audio/host_mode.zig");
const mcp_tools = @import("../mcp/tools.zig");
const net_address = @import("net_address.zig");
const net_live = @import("../net/live.zig");
const net_server = @import("../net/server.zig");
const screen_check_text = @import("screen_check_text.zig");
const sdl_keys = @import("../runtime/sdl_keys.zig");
const standalone = @import("../runtime/standalone.zig");
const haptics = @import("../runtime/haptics.zig");
const pad_ops = @import("../ops/pad_ops.zig");
const Session = @import("../ops/ops.zig").Session;

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openSession = command_session.openSession;
const audibleOptions = command_session.audibleOptions;
const openSessionWith = command_session.openSessionWith;
const openLoaded = command_session.openLoaded;
const openScene = command_session.openScene;
const openSceneWith = command_session.openSceneWith;
const describeOpsError = command_session.describeOpsError;
const parseEntity = command_session.parseEntity;

/// `zigame vars <dir> ls|set|add` — the game's variables (docs/PROJECT_FORMAT.md
/// → "Variables"), read from the default scene or written back into it. A write
/// saves the scene, the same way `scene set` does.
/// `zigame input <dir> ls|set|rm` — the project's input map
/// (docs/PROJECT_FORMAT.md → "Input map"). `ls` shows every action and what is
/// bound to it; `set` rebinds one and `rm` deletes it, both rewriting
/// `project.json`.
/// `zigame screen <dir> ls|layout|check` — what a game can show, one of them
/// measured for a window size, and what is wrong with any of them (docs/UI.md).
pub fn runScreen(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.screen_action.?) {
        .ls => {
            const rows = ops.getScreens(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (rows, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"name\":{f},\"path\":{f},\"shown\":{},\"show_on_start\":{},\"pauses_world\":{},\"captures_input\":{},\"layer\":{f}}}", .{
                        std.json.fmt(row.name, .{}),
                        std.json.fmt(row.path, .{}),
                        row.shown,
                        row.show_on_start,
                        row.pauses_world,
                        row.captures_input,
                        std.json.fmt(row.layer, .{}),
                    });
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            for (rows) |row| {
                try out.print("{s:<12}{s:<22}", .{ row.name, row.path });
                if (row.show_on_start) try out.writeAll("on start  ");
                if (row.pauses_world) try out.writeAll("pauses  ");
                if (row.captures_input) try out.writeAll("captures  ");
                if (!std.mem.eql(u8, row.layer, "screen")) try out.print("layer {s}  ", .{row.layer});
                if (row.shown) try out.writeAll("[shown]");
                try out.writeAll("\n");
            }
            try out.print("{d} screen(s)\n", .{rows.len});
        },
        .layout => {
            // A screen that is not up is loaded and measured cold, so this
            // answers for every screen the game has, not only the live one.
            const name = if (rest.len > 0) rest[0] else "";
            const laid = ops.screenLayout(arena, .{
                .screen = name,
                .width = invocation.width orelse 1280,
                .height = invocation.height orelse 720,
                .detail = invocation.detail,
                .language = invocation.language orelse "",
            }) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{{\"screen\":{f},\"width\":{d},\"height\":{d},\"widgets\":[", .{
                    std.json.fmt(laid.screen, .{}),
                    laid.width,
                    laid.height,
                });
                for (laid.widgets, 0..) |widget, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"entity\":{d},\"kind\":{f},\"name\":{f},\"rect\":[{d},{d},{d},{d}],\"text\":{f},\"fill\":{d},\"focused\":{}", .{
                        widget.entity,
                        std.json.fmt(widget.kind, .{}),
                        std.json.fmt(widget.name, .{}),
                        widget.x,
                        widget.y,
                        widget.w,
                        widget.h,
                        std.json.fmt(widget.text, .{}),
                        widget.fill,
                        widget.focused,
                    });
                    if (widget.value.len > 0) try out.print(",\"value\":{f}", .{std.json.fmt(widget.value, .{})});
                    if (widget.part.len > 0) try out.print(",\"part\":{f}", .{std.json.fmt(widget.part, .{})});
                    if (widget.row > 0) try out.print(",\"row\":{d}", .{widget.row});
                    try out.writeAll("}");
                }
                try out.print("],\"lists\":{f},\"findings\":[", .{std.json.fmt(laid.lists, .{})});
                for (laid.findings, 0..) |finding, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"rule\":{f},\"severity\":{f},\"widget\":{f},\"detail\":{f}}}", .{
                        std.json.fmt(finding.rule, .{}),
                        std.json.fmt(finding.severity, .{}),
                        std.json.fmt(finding.widget, .{}),
                        std.json.fmt(finding.detail, .{}),
                    });
                }
                try out.writeAll("]}\n");
                return if (laid.findings.len == 0) exit_ok else exit_failure;
            }
            try out.print("{s} at {d}x{d}\n", .{ laid.screen, laid.width, laid.height });
            for (laid.widgets) |widget| {
                try out.print("  {s:<10}{s:<16}{d:>6},{d:>6}  {d:>5}x{d:<5}", .{
                    if (widget.part.len > 0) widget.part else widget.kind,
                    widget.name,
                    widget.x,
                    widget.y,
                    widget.w,
                    widget.h,
                });
                if (widget.text.len > 0) try out.print("  \"{s}\"", .{widget.text});
                if (std.mem.eql(u8, widget.kind, "Bar")) try out.print("  fill {d:.2}", .{widget.fill});
                if (widget.value.len > 0) try out.print("  value {s}", .{widget.value});
                if (widget.row > 0) try out.print("  row {d}", .{widget.row});
                if (widget.focused) try out.writeAll("  [focus]");
                try out.writeAll("\n");
            }
            for (laid.lists) |list| try writeList(list, out);
            for (laid.findings) |finding| {
                try out.print("{s}: {s}: {s} {s}\n", .{ laid.screen, finding.severity, finding.rule, finding.detail });
            }
            try out.print("{d} widget(s), {d} finding(s)\n", .{ laid.widgets.len, laid.findings.len });
            return if (laid.findings.len == 0) exit_ok else exit_failure;
        },
        .check => {
            const checked = ops.screenCheck(arena, .{
                .screen = if (rest.len > 0) rest[0] else "",
                .sizes = invocation.sizes[0..invocation.size_count],
                .language = invocation.language orelse "",
            }) catch |err| return describeOpsError(err, out);
            if (invocation.json) try out.print("{f}\n", .{std.json.fmt(checked, .{})}) else try screen_check_text.write(checked, out);
            if (screen_check_text.errorsIn(checked) != 0) return exit_failure;
        },
    }
    return exit_ok;
}

/// One line for what a list shows (`zigame screen <dir> layout`).
fn writeList(list: api.ScreenList, out: *Writer) Writer.Error!void {
    try out.print("{s} lists \"{s}\": ", .{ list.name, list.items });
    const rows = list.rows orelse {
        return out.writeAll("no rows yet (a script fills it while the game plays), so its row is measured as it is written\n");
    };
    try out.print("{d} row{s}", .{ rows, if (rows == 1) "" else "s" });
    if (list.shown != rows) try out.print(", {d} after its filter", .{list.shown});
    if (list.first != 0) try out.print(", {d} to {d} in sight", .{ list.first, list.last });
    if (list.chosen != 0) try out.print(", {d} chosen", .{list.chosen});
    if (list.sort.len != 0) try out.print(", sorted by {s}", .{list.sort});
    try out.writeAll("\n");
}

/// `zigame crowd <dir> stats [--json]` — every crowd's units, steps and per-phase
/// milliseconds (the `crowd_stats` op, docs/SCALE.md). Stopped, so the numbers
/// are the starting units' and the field's; the live cost is the editor's or
/// `zigame bench`'s `crowd` row.
pub fn runCrowd(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.crowd_action.?) {
        .stats => {
            const result = session.ops().crowdStats(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                var document: std.Io.Writer.Allocating = .init(arena);
                var json: std.json.Stringify = .{ .writer = &document.writer };
                try mcp_tools.writeCrowdStats(&json, result);
                try out.print("{s}\n", .{document.written()});
                return exit_ok;
            }
            if (result.crowds.len == 0) {
                try out.writeAll("no Crowd in the scene\n");
                return exit_ok;
            }
            try out.print("{d} crowd(s) on {d} thread(s)\n", .{ result.crowds.len, result.threads });
            for (result.crowds) |stat| {
                try out.print("  {d} \"{s}\": {d} of {d} units alive ({d} spawned, {d} died), {d} steps, field {d} cells rebuilt {d}x\n", .{
                    stat.entity, stat.name, stat.alive, stat.capacity, stat.spawned, stat.deaths, stat.ticks, stat.field_cells, stat.field_rebuilds,
                });
                try out.writeAll("    ms per step:");
                for (api.crowd_phase_names, stat.phase_ms) |name, ms| try out.print(" {s} {d:.2}", .{ name, ms });
                try out.print(" (last {d:.2})\n", .{stat.last_tick_ms});
            }
        },
    }
    return exit_ok;
}

/// `zigame cloth <dir> stats [--json]` — every `Cloth` garment's particle count,
/// triangles, contacts, exact penetration telemetry, fold angle, and step time.
pub fn runCloth(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.cloth_action.?) {
        .stats => {
            const result = session.ops().clothStats(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                var document: std.Io.Writer.Allocating = .init(arena);
                var json: std.json.Stringify = .{ .writer = &document.writer };
                try mcp_tools.writeClothStats(&json, result);
                try out.print("{s}\n", .{document.written()});
                return exit_ok;
            }
            if (result.cloths.len == 0) {
                try out.writeAll("no Cloth in the scene\n");
                return exit_ok;
            }
            try out.print("{d} cloth garment(s)\n", .{result.cloths.len});
            for (result.cloths) |stat| {
                try out.print("  {d} \"{s}\" ({s}, layer {d}): {d} particles, {d} tris, {d} substeps, max_pen={d:.4} m, fold={d:.3} rad, last={d:.2} ms\n", .{
                    stat.entity,          stat.name,         stat.preset,   stat.layer,
                    stat.particles,       stat.triangles,    stat.substeps, stat.max_body_penetration,
                    stat.mean_fold_angle, stat.last_tick_ms,
                });
            }
        },
    }
    return exit_ok;
}

/// `zigame limbs <dir> [--seconds N] [--json]` — every `LimbIk` limb with what
/// the last tick measured: reach, gap, contact drift and palm angle
/// (`limb_stats`). With --seconds the start scene plays that long headless
/// first; without, the limbs are listed as the scene has them.
pub fn runLimbs(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    if (invocation.seconds) |seconds| {
        try session.ops().setPlayState(.playing);
        _ = try standalone.runSession(session, .{
            .allocator = init.gpa,
            .io = init.io,
            .project_dir = session.project.root,
            .headless = true,
            .seconds = seconds,
        });
    }
    const result = session.ops().limbStats(arena) catch |err| return describeOpsError(err, out);
    if (invocation.json) {
        var document: std.Io.Writer.Allocating = .init(arena);
        var json: std.json.Stringify = .{ .writer = &document.writer };
        try mcp_tools.writeLimbStats(&json, result, .{ .detail = true });
        try out.print("{s}\n", .{document.written()});
        return exit_ok;
    }
    if (result.limbs.len == 0) {
        try out.writeAll("no LimbIk limb in the scene\n");
        return exit_ok;
    }
    try out.print("{d} limb(s){s}\n", .{ result.limbs.len, if (result.playing) "" else " as the scene has them (--seconds N plays first and measures)" });
    for (result.limbs) |stat| {
        try out.print("  {d} \"{s}\" {s} on {s}: {s}{s}, reach {d:.2}, gap {d:.1} mm, drift {d:.2} mm/frame", .{
            stat.entity,                           stat.name,  stat.limb,       stat.bone,     stat.mode,
            if (stat.planted) ", planted" else "", stat.reach, stat.gap * 1000, stat.drift_mm,
        });
        if (stat.palm) |degrees| try out.print(", palm {d:.1} deg", .{degrees});
        if (stat.surface) |metres| try out.print(", {d:.1} mm off the surface", .{metres * 1000});
        if (stat.missing) try out.writeAll(", MISSING BONE (zigame check names it)");
        try out.writeAll("\n");
    }
    return exit_ok;
}

/// `zigame progress <dir> ls [--json] | reset` — the game's levels with what
/// the player earned in each, and their options (the `get_progress` and
/// `reset_progress` ops, docs/PROJECT_FORMAT.md -> "Levels and progression").
pub fn runProgress(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.progress_action.?) {
        .reset => {
            session.ops().resetProgress() catch |err| return describeOpsError(err, out);
            try out.writeAll("progress forgotten: only the first level is open, and the mix is the project's again\n");
        },
        .ls => {
            const json = session.ops().getProgress(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{s}\n", .{json});
                return exit_ok;
            }
            try writeProgressText(arena, json, out);
        },
    }
    return exit_ok;
}

/// The `get_progress` document as lines a person reads.
fn writeProgressText(arena: std.mem.Allocator, json: []const u8, out: *Writer) !void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
        try out.print("{s}\n", .{json});
        return;
    };
    const root = parsed.object;
    const levels = root.get("levels").?.array.items;
    if (levels.len == 0) {
        try out.writeAll("no Levels list in the start scene\n");
    } else {
        try out.print("{d} level(s):\n", .{levels.len});
        for (levels) |level| {
            const fields = level.object;
            const completed = fields.get("completed").?.bool;
            const unlocked = fields.get("unlocked").?.bool;
            const state: []const u8 = if (completed) "completed" else if (unlocked) "open" else "locked";
            try out.print("  {d}. {s} ({s}) {s}", .{ fields.get("number").?.integer, fields.get("name").?.string, fields.get("scene").?.string, state });
            switch (fields.get("best_time").?) {
                .float => |seconds| try out.print(", best time {d:.2} s", .{seconds}),
                .integer => |seconds| try out.print(", best time {d} s", .{seconds}),
                else => {},
            }
            switch (fields.get("best_score").?) {
                .float => |score| try out.print(", best score {d}", .{score}),
                .integer => |score| try out.print(", best score {d}", .{score}),
                else => {},
            }
            try out.writeAll("\n");
        }
    }
    const volume = root.get("volume").?.object;
    if (volume.count() == 0) {
        try out.writeAll("volumes: as the project mixes them\n");
    } else {
        try out.writeAll("volumes:");
        var iterator = volume.iterator();
        while (iterator.next()) |entry| {
            const share: f64 = switch (entry.value_ptr.*) {
                .float => |value| value,
                .integer => |value| @floatFromInt(value),
                else => 1,
            };
            try out.print(" {s} {d:.0}%", .{ entry.key_ptr.*, share * 100 });
        }
        try out.writeAll("\n");
    }
    switch (root.get("fullscreen").?) {
        .bool => |on| try out.print("full screen: {s}\n", .{if (on) "on" else "off"}),
        else => try out.writeAll("full screen: as the project's window says\n"),
    }
    switch (root.get("render_scale").?) {
        .float => |scale| try out.print("render scale: {d:.0}%\n", .{scale * 100}),
        .integer => |scale| try out.print("render scale: {d}%\n", .{scale * 100}),
        else => try out.writeAll("render scale: as the project's rendering says\n"),
    }
    switch (root.get("frame_rate").?) {
        .float => |rate| try out.print("frame rate to hold: {d}\n", .{rate}),
        .integer => |rate| if (rate == 0) try out.writeAll("frame rate to hold: none\n") else try out.print("frame rate to hold: {d}\n", .{rate}),
        else => try out.writeAll("frame rate to hold: as the project's rendering says\n"),
    }
}

/// `zigame planet <dir> stats | regenerate <id> | dig|fill|smooth <id>` — the
/// procedural worlds (docs/PROCGEN.md). A CLI process has no camera moving
/// through the scene, so `stats` and `regenerate` build everything the
/// scene's camera wants first and then read the numbers.
pub fn runPlanet(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.planet_action.?) {
        .stats => {
            session.flushProcgen(null);
            const rows = ops.planetStats(arena, .{}) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (rows, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"entity\":{d},\"name\":{f},\"kind\":\"{s}\",\"seed\":{d},\"radius\":{d},\"wanted\":{d},\"visible\":{d},\"cached\":{d},\"pending\":{d},\"triangles\":{d},\"chunk_builds\":{d},\"sample_ms\":{d:.2},\"mesh_ms\":{d:.2},\"edits\":{d},\"collision_bodies\":{d},\"scatter_instances\":{d},\"structures\":{d},\"structure_pieces\":{d},\"digest\":\"{x:0>16}\",\"world_digest\":\"{x:0>16}\",\"graph\":{f},\"edits_path\":{f}", .{
                        row.entity,                        std.json.fmt(row.getName(), .{}), @tagName(row.kind),
                        row.seed,                          row.radius,                       row.wanted,
                        row.visible,                       row.cached,                       row.pending,
                        row.triangles,                     row.chunk_builds,                 row.sample_ms,
                        row.mesh_ms,                       row.edits,                        row.collision_bodies,
                        row.scatter_instances,             row.structures,                   row.structure_pieces,
                        row.digest,                        row.world_digest,                 std.json.fmt(row.getGraph(), .{}),
                        std.json.fmt(row.getEdits(), .{}),
                    });
                    if (row.terrain) |terrain| try out.print(",\"terrain\":{d}", .{terrain});
                    try out.writeAll("}");
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            if (rows.len == 0) {
                try out.print("no Planet or TerrainVolume in {s}\n", .{session.scene_path orelse "the scene"});
                return exit_ok;
            }
            for (rows) |row| {
                try out.print("{d} \"{s}\" ({s}, seed {d}): {d} chunk(s) visible of {d} wanted, {d} cached, {d} pending; {d} triangles; {d} build(s) in {d:.1} ms sampling + {d:.1} ms meshing; {d} edit(s); {d} collision bod{s}; digest {x:0>16}\n", .{
                    row.entity,    row.getName(),        @tagName(row.kind),                            row.seed,
                    row.visible,   row.wanted,           row.cached,                                    row.pending,
                    row.triangles, row.chunk_builds,     row.sample_ms,                                 row.mesh_ms,
                    row.edits,     row.collision_bodies, if (row.collision_bodies == 1) "y" else "ies", row.digest,
                });
                try out.print("  levels:", .{});
                for (row.per_level, 0..) |count, level| {
                    if (count > 0) try out.print(" L{d}={d}", .{ level, count });
                }
                try out.print("  graph: {s}  edits: {s}\n", .{ if (row.getGraph().len == 0) "(default)" else row.getGraph(), if (row.getEdits().len == 0) "(none)" else row.getEdits() });
                if (row.scatter_instances > 0 or row.structures > 0) {
                    try out.print("  {d} scatter instance(s); {d} structure(s) of {d} piece(s); world digest {x:0>16}\n", .{ row.scatter_instances, row.structures, row.structure_pieces, row.world_digest });
                }
                if (row.terrain) |terrain| try out.print("  set into the ground of entity {d}\n", .{terrain});
            }
        },
        .regenerate => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            session.flushProcgen(null);
            const result = ops.regenerateRegion(.{
                .entity = entity,
                .center = invocation.at_position,
                .radius = invocation.radius orelse 0,
                .now = true,
            }) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{{\"dropped\":{d},\"rebuilt\":{d},\"ms\":{d:.2}}}\n", .{ result.dropped, result.rebuilt, result.ms });
            } else {
                try out.print("regenerated {d}: {d} chunk(s) dropped, {d} rebuilt in {d:.1} ms\n", .{ entity, result.dropped, result.rebuilt, result.ms });
            }
        },
        .dig, .fill, .smooth => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            const center = invocation.at_position orelse {
                try out.print("a {s} needs --at x,y,z (world space)\n", .{@tagName(invocation.planet_action.?)});
                return exit_usage;
            };
            session.flushProcgen(null);
            const op: api.PlanetEditOp = switch (invocation.planet_action.?) {
                .dig => .dig,
                .fill => .fill,
                .smooth => .smooth,
                else => unreachable,
            };
            return planet_command.edit(ops, .{
                .entity = entity,
                .op = op,
                .center = center,
                .radius = invocation.radius orelse 1,
            }, invocation.json, out) catch |err| switch (err) {
                error.WriteFailed => |gone| return gone,
                else => |refused| return describeOpsError(refused, out),
            };
        },
    }
    return exit_ok;
}

/// `zigame copies <dir> ls|place|remove <id>`: the copies of a `ModelScatter`.
pub fn runCopies(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const entity = (try parseEntity(invocation.rest()[0], out)) orelse return exit_usage;
    const arena = init.arena.allocator();
    const request = (try copies_command.requestOf(arena, &invocation, entity, out)) orelse return exit_usage;
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return copies_command.run(session.ops(), arena, request, invocation.json, out) catch |err| switch (err) {
        error.WriteFailed => |gone| return gone,
        else => |refused| return describeOpsError(refused, out),
    };
}

/// `zigame rumble <dir>`: the `rumble` op with hands on it, like `zigame sound`
/// is `play_sound` with ears. It opens this machine's controllers itself (a
/// one-shot process has no editor or game to borrow them from), sends one
/// rumble through the op — so the project's `input.haptics` switch applies and
/// the request is judged by the same rule — and waits it out, because closing
/// a controller stops its motors. Exit 1 when no controller took it.
/// `zigame vat <dir> <model> [--clips A,B] [--fps N] [--json]`: the `bake_vat`
/// op — the model's clips baked to vertex animation as a crowd draws them,
/// and the bake's numbers (docs/SCALE.md -> "Vertex animation"). Writes nothing.
pub fn runVat(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const rest = invocation.positionals[invocation.rest_start..invocation.positional_count];
    const result = session.ops().bakeVat(arena, .{
        .model = rest[0],
        .clips = invocation.clips orelse "",
        .fps = if (invocation.fps) |fps| @floatFromInt(fps) else 30,
    }) catch |err| return describeOpsError(err, out);
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.write(result);
        try out.writeByte('\n');
        return exit_ok;
    }
    try out.print("{s}: {d} vertices, {d} triangles, {d} frames at {d} fps, {d:.1} MB of frames, baked in {d:.1} ms\n", .{ rest[0], result.vertices, result.triangles, result.frames, result.fps, @as(f64, @floatFromInt(result.bytes)) / 1e6, result.ms });
    for (result.clips) |clip| try out.print("  {s:<24} {d:>4} frames from {d:>4}  ({d:.2} s)\n", .{ clip.name, clip.frames, clip.first, clip.duration });
    try out.print("  box ({d:.2}, {d:.2}, {d:.2}) to ({d:.2}, {d:.2}, {d:.2})\n", .{ result.bounds_min[0], result.bounds_min[1], result.bounds_min[2], result.bounds_max[0], result.bounds_max[1], result.bounds_max[2] });
    return exit_ok;
}

/// `zigame sfx <dir> [preset] [--seed N] [--params JSON] [--out P] [--from P]`:
/// the `make_sound` op (docs/AUDIO.md → "Making sounds and music") — a sound
/// effect from the engine's synthesiser, its recipe and its credit, one
/// checkpoint. `zigame sound <dir> <file>` plays it. Exit 1 when refused.
pub fn runSfx(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const rest = invocation.positionals[invocation.rest_start..invocation.positional_count];
    const seed = cliSeed(invocation) catch {
        try out.print("--seed: {d} is larger than {d}\n", .{ invocation.seed.?, std.math.maxInt(u32) });
        return exit_failure;
    };
    var result = session.ops().makeSound(arena, .{
        .preset = if (rest.len > 0) rest[0] else "",
        .seed = seed,
        .params = invocation.params orelse "",
        .path = invocation.out orelse "",
        .from = invocation.from orelse "",
    }) catch |err| return describeOpsError(err, out);
    defer result.deinit();
    return printMadeAudio(out, invocation, &result, .sound);
}

/// `zigame texture <dir> <shape> [size] [--params JSON] [--seed N] [--out P]`:
/// the `make_texture` op (docs/ASSETS.md → "Made assets") — a small PNG drawn
/// by the engine, credited as made, one checkpoint. Exit 1 when refused.
pub fn runTexture(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    const rest = invocation.positionals[invocation.rest_start..invocation.positional_count];
    var request: api.MakeTextureRequest = .{ .shape = rest[0], .path = invocation.out orelse "" };
    if (rest.len > 1) request.size = std.fmt.parseInt(u32, rest[1], 10) catch {
        try out.print("size: \"{s}\" is not a number of pixels\n", .{rest[1]});
        return exit_failure;
    };
    if (invocation.params) |text| {
        if (try @import("../ops/texture_ops.zig").applyParams(arena, text, &request)) |problem| {
            try out.print("{s}\n", .{problem});
            return exit_failure;
        }
    }
    if (invocation.seed) |seed| request.seed = std.math.cast(u32, seed) orelse {
        try out.print("--seed: {d} is larger than {d}\n", .{ seed, std.math.maxInt(u32) });
        return exit_failure;
    };
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const made = session.ops().makeTexture(arena, request) catch |err| return describeOpsError(err, out);
    defer made.deinit();
    if (made.refused.len > 0) {
        try out.print("nothing was made: {s}\n", .{made.refused});
        return exit_failure;
    }
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.beginObject();
        inline for (.{ "path", "width", "height", "bytes", "coverage", "remade", "credited" }) |field| {
            try json.objectField(field);
            try json.write(@field(made, field));
        }
        try json.endObject();
        try out.writeByte('\n');
        return exit_ok;
    }
    try out.print("{s} {s}: {d}x{d} px, the shape covers {d:.0}%, {d} bytes\n", .{ if (made.remade) "made again" else "made", made.path, made.width, made.height, made.coverage * 100, made.bytes });
    if (made.credited) try out.print("  credited in credits.json as made for this game\n", .{});
    return exit_ok;
}

/// `zigame music <dir> [mood] [--key K] [--tempo N] [--bars N] …`: the
/// `make_music` op — a looping track, its recipe, its loop point and its
/// credit, one checkpoint. Exit 1 when refused.
pub fn runMusic(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const rest = invocation.positionals[invocation.rest_start..invocation.positional_count];
    const seed = cliSeed(invocation) catch {
        try out.print("--seed: {d} is larger than {d}\n", .{ invocation.seed.?, std.math.maxInt(u32) });
        return exit_failure;
    };
    var result = session.ops().makeMusic(arena, .{
        .mood = if (rest.len > 0) rest[0] else "",
        .key = invocation.music_key orelse "",
        .tempo = invocation.tempo,
        .bars = invocation.bars,
        .intro_bars = invocation.intro_bars,
        .seed = seed,
        .instruments = invocation.instruments orelse "",
        .lead = invocation.lead orelse "",
        .volume = invocation.volume,
        .params = invocation.params orelse "",
        .path = invocation.out orelse "",
        .from = invocation.from orelse "",
    }) catch |err| return describeOpsError(err, out);
    defer result.deinit();
    return printMadeAudio(out, invocation, &result, .music);
}

/// `--seed N` as a u32, null when not given.
fn cliSeed(invocation: Invocation) error{SeedTooLarge}!?u32 {
    const seed = invocation.seed orelse return null;
    if (seed > std.math.maxInt(u32)) return error.SeedTooLarge;
    return @intCast(seed);
}

fn printMadeAudio(out: *Writer, invocation: Invocation, result: *const api.MadeAudio, comptime kind: enum { sound, music }) !u8 {
    if (result.refused.len > 0) {
        try out.print("nothing was made: {s}\n", .{result.refused});
        return exit_failure;
    }
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.beginObject();
        inline for (.{ "path", "recipe", "import_settings", "preset", "seed", "seconds", "peak", "rms", "bytes", "remade", "credited" }) |field| {
            try json.objectField(field);
            try json.write(@field(result, field));
        }
        switch (kind) {
            .sound => inline for (.{ "start_hz", "end_hz" }) |field| {
                try json.objectField(field);
                try json.write(@field(result, field));
            },
            .music => inline for (.{ "key", "tempo", "bars", "intro_bars", "loop_start", "chords" }) |field| {
                try json.objectField(field);
                try json.write(@field(result, field));
            },
        }
        try json.objectField("params");
        try json.beginWriteRaw();
        try json.writer.writeAll(result.params);
        json.endWriteRaw();
        try json.objectField("warnings");
        try json.write(result.warnings);
        try json.endObject();
        try out.writeByte('\n');
        return exit_ok;
    }
    switch (kind) {
        .sound => {
            try out.print("{s} {s}: {s} seed {d}, {d:.2} s heard, peak {d:.2}, rms {d:.3}", .{ if (result.remade) "made again" else "made", result.path, result.preset, result.seed, result.seconds, result.peak, result.rms });
            if (result.start_hz > 0 or result.end_hz > 0) {
                try out.print(", {d:.0} Hz to {d:.0} Hz\n", .{ result.start_hz, result.end_hz });
            } else {
                try out.print(", noise\n", .{});
            }
        },
        .music => {
            try out.print("{s} {s}: {s}, {s}, {d:.1} bpm, {d} bars after {d} of intro (loops from {d:.3} s), {d:.1} s, peak {d:.2}, rms {d:.3}\n", .{ if (result.remade) "made again" else "made", result.path, result.preset, result.key, result.tempo, result.bars, result.intro_bars, result.loop_start, result.seconds, result.peak, result.rms });
            try out.print("  chords: {s}\n", .{result.chords});
        },
    }
    if (result.recipe.len > 0) try out.print("  recipe: {s}\n", .{result.recipe});
    if (result.import_settings.len > 0) try out.print("  loop point: {s}\n", .{result.import_settings});
    if (result.credited) try out.print("  credited in credits.json as made for this game\n", .{});
    for (result.warnings) |line| try out.print("  warning: {s}\n", .{line});
    return exit_ok;
}

/// `zigame fighter <dir> frames <moveset> [--move NAME] [--json]`: the
/// `fighter_frames` op — each move's frame data from the file and measured by
/// playing it. Exit 1 when a measurement disagrees with the file.
pub fn runFighter(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const rest = invocation.positionals[invocation.rest_start..invocation.positional_count];
    const result = session.ops().fighterFrames(arena, .{ .path = rest[0], .move = invocation.move orelse "" }) catch |err| return describeOpsError(err, out);
    var disagreeing: usize = 0;
    for (result.moves) |move| disagreeing += @intFromBool(!move.agrees);
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.beginObject();
        try json.objectField("name");
        try json.write(result.name);
        try json.objectField("moves");
        try json.write(result.moves);
        try json.endObject();
        try out.writeByte('\n');
    } else {
        try out.print("{s} ({s})\n", .{ result.name, rest[0] });
        try out.print("{s:<16} {s:<8} {s:>7} {s:>6} {s:>8} {s:>6} {s:>7} {s:>8}  {s}\n", .{ "move", "command", "startup", "active", "recovery", "total", "on hit", "on block", "measured" });
        for (result.moves) |move| {
            var hit_buffer: [8]u8 = undefined;
            var block_buffer: [8]u8 = undefined;
            const on_hit = std.fmt.bufPrint(&hit_buffer, "{s}{d}", .{ if (move.on_hit > 0) "+" else "", move.on_hit }) catch "?";
            const on_block = std.fmt.bufPrint(&block_buffer, "{s}{d}", .{ if (move.on_block > 0) "+" else "", move.on_block }) catch "?";
            try out.print("{s:<16} {s:<8} {d:>7} {d:>6} {d:>8} {d:>6} {s:>7} {s:>8}  ", .{ move.name, move.command, move.startup, move.active, move.recovery, move.total, on_hit, on_block });
            if (move.agrees) {
                try out.print("agrees\n", .{});
            } else {
                try out.print("DIFFERS: startup {d}, active {d}, recovery {d}, total {d}\n", .{ move.measured_startup, move.measured_active, move.measured_recovery, move.measured_total });
            }
        }
    }
    return if (disagreeing == 0) exit_ok else exit_failure;
}

/// `zigame rumble`.
pub fn runRumble(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const defaults: api.RumbleRequest = .{};
    const request = api.RumbleRequest{
        .low = invocation.low orelse defaults.low,
        .high = invocation.high orelse defaults.high,
        .seconds = if (invocation.seconds) |seconds| @floatCast(@min(seconds, 10)) else defaults.seconds,
        .pad = invocation.pad,
        .player = invocation.player,
        .left = invocation.left orelse defaults.left,
        .right = invocation.right orelse defaults.right,
        .pattern = invocation.pattern orelse "",
        .strength = invocation.strength orelse defaults.strength,
    };
    var asked = haptics.Rumble{ .low = request.low, .high = request.high, .seconds = request.seconds, .strength = request.strength, .pattern = haptics.patternNamed(request.pattern) orelse .{} };
    // A name nobody has is the op's to refuse, below.
    _ = pad_ops.beatsOf(session, &asked);
    _ = sdl_keys.discoverGamepads(init.io, 400);
    session.setHaptics(sdl_keys.hapticsDevice());
    defer {
        session.setHaptics(null);
        sdl_keys.closeGamepads();
    }
    const result = session.ops().rumble(request) catch |err| return describeOpsError(err, out);
    if (invocation.json) {
        try out.print("{{\"connected\":{d},\"delivered\":{d},\"muted\":{},\"low\":{d},\"high\":{d},\"seconds\":{d}", .{
            result.connected, result.delivered, result.muted, asked.low, asked.high, asked.seconds,
        });
        if (asked.pattern.len != 0) try out.print(",\"pattern\":\"{s}\"", .{asked.pattern.slice()});
        try out.writeAll("}\n");
    } else if (result.muted) {
        try out.print("rumble is off for this project (project.json input.haptics); the request was recorded and nothing moved\n", .{});
    } else if (result.connected == 0) {
        try out.print("no controller is connected; the request was recorded and nothing moved\n", .{});
    } else {
        var name_buffer: [64]u8 = undefined;
        const first = sdl_keys.hapticsDevice().name(if (request.pad) |pad| pad - 1 else 0, &name_buffer);
        try out.print("rumbled {d} of {d} controller(s) ({s}): {s}{s}low {d}, high {d} for {d} s\n", .{
            result.delivered, result.connected, first, asked.pattern.slice(), if (asked.pattern.len == 0) "" else ", ", asked.low, asked.high, asked.seconds,
        });
    }
    if (result.delivered == 0) return if (result.muted) exit_ok else exit_failure;
    try out.flush();
    // No game runs here, so a pattern's beats follow each other by this clock.
    var left = asked.seconds;
    while (left > 0) : (left -= Session.fixed_dt) {
        std.Io.sleep(init.io, .fromMicroseconds(@intFromFloat(Session.fixed_dt * 1e6)), .awake) catch {};
        pad_ops.tick(session);
    }
    return exit_ok;
}

/// `zigame vars`.
pub fn runVars(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.vars_action.?) {
        .ls => {
            const rows = ops.getVariables(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (rows, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"name\":{f},\"kind\":\"{s}\",\"number\":{d},\"text\":{f},\"flag\":{},\"description\":{f}}}", .{
                        std.json.fmt(row.name, .{}),
                        row.kind,
                        row.number,
                        std.json.fmt(row.text, .{}),
                        row.flag,
                        std.json.fmt(row.description, .{}),
                    });
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            for (rows) |row| {
                try out.print("{s:<16}", .{row.name});
                if (std.mem.eql(u8, row.kind, "text")) {
                    try out.print("\"{s}\"", .{row.text});
                } else if (std.mem.eql(u8, row.kind, "flag")) {
                    try out.print("{}", .{row.flag});
                } else {
                    try out.print("{d}", .{row.number});
                }
                if (row.description.len > 0) try out.print("   {s}", .{row.description});
                try out.writeAll("\n");
            }
            try out.print("{d} variable(s) in {s}\n", .{ rows.len, session.project.defaultScenePath() });
        },
        .set, .add => {
            const adding = invocation.vars_action.? == .add;
            var request = api.SetVariableRequest{ .name = rest[0], .add = adding };
            if (std.fmt.parseFloat(f64, rest[1])) |number| {
                request.number = number;
            } else |_| {
                if (adding) {
                    try out.print("zigame: `vars add` needs a number, got \"{s}\"\n", .{rest[1]});
                    return exit_usage;
                }
                if (std.mem.eql(u8, rest[1], "true") or std.mem.eql(u8, rest[1], "false")) {
                    request.flag = rest[1][0] == 't';
                } else {
                    request.text = rest[1];
                }
            }
            ops.setVariable(request) catch |err| return describeOpsError(err, out);
            const scene_path = session.project.defaultScenePath();
            ops.saveScene(scene_path) catch |err| return describeOpsError(err, out);
            try out.print("{s} = {s} (saved {s})\n", .{ rest[0], rest[1], scene_path });
        },
    }
    return exit_ok;
}

/// `zigame trust ls | add <dir> | rm <dir>`: this user's trusted folders — the
/// list the editor's trust card and Settings > Privacy keep, and the one
/// `openSessionWith` asks against (`trust_open.zig`).
/// The port `zigame net host` binds when none is named.
pub const default_net_port: u16 = 4242;

/// `zigame net simulate|host|join <dir>` (docs/NETWORKING.md): the harness
/// over the simulated network (exit 1 on a desync), or a live match over UDP
/// — hosted here, or joined — in a window or headless, through the standalone
/// host with the session's live driver running the ticks.
pub fn runNet(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    switch (invocation.net_action.?) {
        .simulate => {
            const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
            defer session.deinit();
            const defaults: api.NetSimulateRequest = .{};
            const request = api.NetSimulateRequest{
                .peers = invocation.peers orelse defaults.peers,
                .model = invocation.net_model orelse defaults.model,
                .players = invocation.players orelse defaults.players,
                .host_idle = invocation.host_idle,
                .latency_ms = invocation.latency_ms orelse defaults.latency_ms,
                .jitter_ms = invocation.jitter_ms orelse defaults.jitter_ms,
                .loss_percent = invocation.loss_percent orelse defaults.loss_percent,
                .seconds = invocation.seconds orelse defaults.seconds,
                .seed = invocation.seed orelse defaults.seed,
                .shots = invocation.shots orelse defaults.shots,
            };
            try out.flush();
            const result = session.ops().netSimulate(arena, request) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{s}\n", .{result.report_json});
            } else {
                try out.writeAll(result.report_text);
            }
            return if (result.in_sync) exit_ok else exit_failure;
        },
        .told => {
            const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
            defer session.deinit();
            if (invocation.seconds) |seconds| {
                try session.ops().setPlayState(.playing);
                _ = try standalone.runSession(session, .{
                    .allocator = init.gpa,
                    .io = init.io,
                    .project_dir = session.project.root,
                    .headless = true,
                    .seconds = seconds,
                });
            }
            const defaults: api.WhoIsToldRequest = .{};
            const text = session.ops().whoIsTold(arena, .{
                .player = invocation.player orelse defaults.player,
                .entity = invocation.entity,
                .max = invocation.max orelse defaults.max,
            }) catch |err| return describeOpsError(err, out);
            try out.writeAll(text);
            return exit_ok;
        },
        .host, .join => {
            const session = (try openSceneWith(init, invocation.dir.?, out, audibleOptions(invocation))) orelse return exit_failure;
            defer session.deinit();
            // A host plays --model (lockstep unless told); a joiner without
            // it plays the host's, which the host's welcome names.
            const named: ?net_live.Model = if (invocation.net_model) |model| switch (model) {
                .lockstep => .lockstep,
                .rollback => .rollback,
                .state_sync => .state_sync,
            } else null;
            const options = net_live.Options{
                .model = if (invocation.net_action.? == .host) named orelse .lockstep else named,
                .expected_players = invocation.players orelse 2,
                .input_delay = invocation.delay,
                .ws_port = invocation.ws_port,
                .bot_seed = if (invocation.bot) invocation.seed orelse 1 else null,
            };
            if (invocation.net_action.? == .host) {
                session.netHost(invocation.port orelse default_net_port, options) catch |err| return describeOpsError(err, out);
            } else {
                session.netJoin(invocation.rest()[0], options) catch |err| return describeOpsError(err, out);
            }
            const status = session.ops().netStatus(arena) catch |err| return describeOpsError(err, out);
            if (invocation.net_action.? == .host) {
                if (session.net_live.?.wsAddress()) |ws_address| {
                    try out.print("hosting {s} on {s} and ws://{f} ({s}); waiting for {d} players\n", .{ session.project.manifest().name, status.address, ws_address, status.model, status.expected_players });
                } else {
                    try out.print("hosting {s} on {s} ({s}); waiting for {d} players\n", .{ session.project.manifest().name, status.address, status.model, status.expected_players });
                }
                try net_address.writeHowOthersJoin(out, status.address, std.mem.cutPrefix(u8, status.ws_address, "ws://") orelse "");
            } else {
                try out.print("joining {s} from {s} ({s})\n", .{ invocation.rest()[0], status.address, if (status.model.len == 0) "the host's model" else status.model });
            }
            try session.ops().setPlayState(.playing);
            try out.flush();
            const summary = standalone.runSession(session, .{
                .allocator = init.gpa,
                .io = init.io,
                .project_dir = session.project.root,
                .headless = invocation.headless,
                .seconds = invocation.seconds,
                .width = invocation.width,
                .height = invocation.height,
            }) catch |err| switch (err) {
                error.WindowCreate, error.DeviceCreate => {
                    try out.print("zigame: no window for {s} ({s}); run it with --headless\n", .{ invocation.dir.?, @errorName(err) });
                    return exit_failure;
                },
                else => return err,
            };
            const after = session.ops().netStatus(arena) catch |err| return describeOpsError(err, out);
            try out.print("net {s}: {d} ticks, {d} rollbacks, {d} stalls, rtt {d:.0} ms, {d} bytes sent, digest {x:0>16} at frame {d}{s}\n", .{
                after.role,
                after.tick,
                after.rollbacks,
                after.stalls,
                after.rtt_ms,
                after.bytes_sent,
                session.stateDigest(),
                session.frame,
                if (after.desync_tick) |_| " (DESYNC)" else "",
            });
            if (after.desync_tick) |tick| try out.print("  the peers disagreed at tick {d}\n", .{tick});
            if (std.mem.eql(u8, after.model, "state_sync") and std.mem.eql(u8, after.role, "client")) {
                try out.print("state sync: {d} corrections, max {d:.2} cm, mean {d:.2} cm, {d} snapshots, {d:.0} bytes/s received{s}\n", .{ after.corrections, after.correction_max_cm, after.correction_mean_cm, after.snapshots, after.received_per_second, if (after.desync_tick) |_| " (DESYNC)" else "" });
            }
            _ = summary;
            return if (after.desync_tick == null) exit_ok else exit_failure;
        },
        .serve => return runServe(init, invocation, out),
    }
}

/// `zigame serve <dir>`: a dedicated server (docs/NETWORKING.md -> "A
/// dedicated server"), headless, until `--seconds` or Ctrl+C, with a status
/// line every ten seconds and one at the end.
fn runServe(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const bind = invocation.bind orelse "0.0.0.0";
    const max_players = invocation.max_players orelse net_live.max_players;
    session.netServe(bind, invocation.port orelse default_net_port, invocation.ws_port, max_players) catch |err| return describeOpsError(err, out);
    const status = session.ops().netStatus(arena) catch |err| return describeOpsError(err, out);
    const ws_address: ?[]const u8 = if (std.mem.startsWith(u8, status.ws_address, "ws://")) status.ws_address["ws://".len..] else null;
    try net_server.writeServing(out, session.project.manifest().name, bind, status.address, ws_address, max_players);
    try session.ops().setPlayState(.playing);
    try out.flush();
    var line = ServerLine{ .out = out, .allocator = init.gpa };
    _ = standalone.runSession(session, .{
        .allocator = init.gpa,
        .io = init.io,
        .project_dir = session.project.root,
        .headless = true,
        .seconds = invocation.seconds,
        .periodic = .{ .ctx = &line, .call = ServerLine.call },
    }) catch |err| return err;
    line.print(session, "server done", 0);
    return exit_ok;
}

/// `zigame serve`'s status line: who is in, the bytes, the tick time.
const ServerLine = struct {
    out: *Writer,
    allocator: std.mem.Allocator,

    fn call(ctx: *anyopaque, session: *Session, seconds: f64) void {
        const self: *ServerLine = @ptrCast(@alignCast(ctx));
        self.print(session, "server", seconds);
    }

    fn print(self: *ServerLine, session: *Session, label: []const u8, seconds: f64) void {
        const status = session.ops().netStatus(self.allocator) catch return;
        defer Session.freeNetStatus(self.allocator, status);
        self.out.print("{s}: {d:.0} s, {d} of {d} players, tick {d}, sent {d:.0} B/s, received {d:.0} B/s, tick p50 {d} us p99 {d} us max {d} us\n", .{
            label,
            if (seconds > 0) seconds else @as(f64, @floatFromInt(status.tick)) / 60.0,
            status.players,
            status.max_players,
            status.tick,
            status.sent_per_second,
            status.received_per_second,
            status.tick_p50_us,
            status.tick_p99_us,
            status.tick_max_us,
        }) catch return;
        self.out.flush() catch {};
    }
};

/// How long `zigame sound` waits for the clip when a device is open. Long
/// enough for a pickup blip; `--seconds N` is there for anything longer.
pub const sound_seconds: f64 = 2;

/// `zigame sound <dir> <clip>`: the `play_sound` op with ears on it. No scene
/// is loaded — a one-shot needs no world. It is a command a person hears, so
/// its session opens the platform's sound device (`Invocation.audible`,
/// docs/AUDIO.md → "Devices"); with one, the process has to stay alive for
/// the clip to be heard, so it waits. Without one — `ZIGAME_AUDIO=none`, or a
/// machine whose device would not open — the sound is still started (the
/// clip, the bus and the numbers are all checked, and the mix is really
/// running) and the notice says why the room is quiet.
pub fn runSound(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSessionWith(init, invocation.dir.?, out, audibleOptions(invocation))) orelse return exit_failure;
    defer session.deinit();
    const defaults: api.PlaySoundRequest = .{ .clip = invocation.rest()[0] };
    const request = api.PlaySoundRequest{
        .clip = defaults.clip,
        .volume = invocation.volume orelse defaults.volume,
        .pitch = invocation.pitch orelse defaults.pitch,
        .bus = invocation.bus orelse defaults.bus,
    };
    session.ops().playSound(request) catch |err| return describeOpsError(err, out);
    // `playSound` answers NotSupported without an engine, so there is one here.
    const engine = session.audio.?;

    if (engine.mode == .no_device) {
        try out.print("sound started: {s} ({s} bus, volume {d}, pitch {d})\n", .{ request.clip, request.bus, request.volume, request.pitch });
        try out.writeAll(if (host_mode.parseOverride(host_mode.environment()) == .none)
            "ZIGAME_AUDIO=none muted this run, so nothing is audible\n"
        else
            "no sound device opened (the log above says why), so nothing is audible\n");
        return exit_ok;
    }
    const seconds = invocation.seconds orelse sound_seconds;
    try out.print("sound started: {s} ({s} bus, volume {d}, pitch {d}) on {s}, backend {s}; waiting {d:.2} s\n", .{
        request.clip,
        request.bus,
        request.volume,
        request.pitch,
        @tagName(engine.mode),
        engine.backendName(),
        seconds,
    });
    try out.flush();
    const milliseconds: i64 = @intFromFloat(@max(0, seconds * 1000));
    std.Io.sleep(init.io, .fromMilliseconds(milliseconds), .awake) catch {};
    return exit_ok;
}
