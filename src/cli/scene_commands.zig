//! The `zigame` subcommands for the scene and its pictures: `scene`, `prefab`, `scenes`,
//! `screenshot`, `capture`. Split out of `commands.zig`, whose `execute` dispatches here; each
//! command opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const engine_handover = @import("engine_handover.zig");
const headless = @import("../gpu/headless.zig");
const pose_ops = @import("../ops/pose_ops.zig");
const shape_ops = @import("../ops/shape_ops.zig");
const rows_input = @import("rows_input.zig");
const replay_engine = @import("../ops/replay_engine.zig");
const video_capture = @import("../ops/video_capture.zig");
const shell_word = @import("../util/shell_word.zig");

const Session = ops_mod.Session;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openSession = command_session.openSession;
const openLoaded = command_session.openLoaded;
const openScene = command_session.openScene;
const describeOpsError = command_session.describeOpsError;
const parseEntity = command_session.parseEntity;

/// `zigame screenshot`.
pub fn runScreenshot(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();

    var renderer = headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| {
        try out.print("zigame: no GPU for the screenshot ({s})\n", .{@errorName(err)});
        return exit_failure;
    };
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    const path = invocation.out orelse try session.defaultScreenshotPath(arena);
    var seen: api.DebugViewSeen = .{};
    const request = api.ScreenshotRequest{
        .path = path,
        // `--out` is the person's own path: anywhere, any name.
        .allow_outside_project = true,
        .width = invocation.width orelse 1280,
        .height = invocation.height orelse 720,
        .camera = invocation.camera,
        .bookmark = invocation.camera_bookmark,
        // `--debug`: the only debug-draw door a CLI process has — a fresh
        // session has nothing turned on to follow.
        .debug_draw = invocation.debug_draw,
        .view = invocation.debug_view,
        .seen = &seen,
        .path_traced = invocation.path_traced,
    };
    session.ops().screenshot(request) catch |err| switch (err) {
        // A bookmark nobody saved is the person's typo, not a crash: say which
        // views there are (`zigame camera . ls`).
        error.NotFound => {
            try out.print("zigame: no camera bookmark called \"{s}\" (see `zigame camera {f} ls`)\n", .{ invocation.camera_bookmark orelse "", shell_word.of(invocation.dir.?) });
            return exit_failure;
        },
        else => return err,
    };
    const shown = if (std.fs.path.isAbsolute(path)) path else try session.project.resolve(arena, path);
    try out.print("{s}\n", .{shown});
    if (invocation.debug_view != .none) try seen.writeText(out);
    return exit_ok;
}

/// `capture --progress`: one line per picture, so a program that started the
/// capture (the editor's `video_maker.zig`) can say how far it is.
const ProgressPrinter = struct {
    out: *Writer,

    fn progress(self: *ProgressPrinter) api.CaptureProgress {
        return .{ .ctx = @ptrCast(self), .reportFn = report };
    }

    fn report(ctx: *anyopaque, done: u64, total: u64) void {
        const self: *ProgressPrinter = @ptrCast(@alignCast(ctx));
        // Nobody reads it any more: the capture goes on.
        self.out.print(api.CaptureProgress.line_prefix ++ "{d}/{d}\n", .{ done, total }) catch return;
        self.out.flush() catch {};
    }
};

/// `zigame capture <dir> ...` (docs/RENDERING.md → "Capture"): the `capture`
/// op with a headless renderer — a still, or `--replay` as a sequence and,
/// with ffmpeg on PATH, a video. Exit 1 when the replay diverged.
pub fn runCapture(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();

    var renderer = headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| {
        try out.print("zigame: no GPU for the capture ({s})\n", .{@errorName(err)});
        return exit_failure;
    };
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    const now_ms = std.Io.Clock.now(.real, init.io).toMilliseconds();
    const default_out = if (invocation.replay != null)
        try std.fmt.allocPrint(arena, ".zigame/captures/{d}", .{now_ms})
    else
        try std.fmt.allocPrint(arena, ".zigame/captures/{d}.png", .{now_ms});
    // One video file is watched, not printed: a size and a rate it plays at.
    const is_video = invocation.replay != null and video_capture.isVideoPath(invocation.out orelse "");
    var printer: ProgressPrinter = .{ .out = out };
    const request = api.CaptureRequest{
        .out = invocation.out orelse default_out,
        // `--out` and `--replay` are the person's own paths: anywhere.
        .allow_outside_project = true,
        .width = invocation.width orelse if (is_video) 1280 else 3840,
        .height = invocation.height orelse if (is_video) 720 else 2160,
        .camera = invocation.camera,
        .bookmark = invocation.camera_bookmark,
        .replay = invocation.replay,
        .fps = invocation.fps orelse if (is_video) 30 else 60,
        .until = invocation.until,
        .video = !invocation.no_video,
        .progress = if (invocation.progress) printer.progress() else null,
    };
    // Before the pictures: the last line is the answer.
    if (invocation.replay) |path| {
        const note = try replay_engine.drawnHere(session, arena, invocation.dir.?, path, engine_handover.asksForThisEngine(invocation, init.environ_map));
        if (note.len > 0) try out.print("note: {s}\n", .{note});
    }
    const result = session.ops().capture(arena, request) catch |err| switch (err) {
        error.NotFound => {
            if (invocation.replay) |path| {
                try out.print("zigame: no replay at {s} (a relative path is resolved against the project)\n", .{path});
            } else {
                try out.print("zigame: no camera bookmark called \"{s}\" (see `zigame camera {f} ls`)\n", .{ invocation.camera_bookmark orelse "", shell_word.of(invocation.dir.?) });
            }
            return exit_failure;
        },
        error.InvalidJson => {
            try out.print("zigame: {s} is not a replay this engine reads (see the log above)\n", .{invocation.replay orelse ""});
            return exit_failure;
        },
        else => return describeOpsError(err, out),
    };
    defer Session.freeCaptureResult(arena, result);
    if (invocation.replay == null) {
        try out.print("{s}\n", .{result.path});
        return exit_ok;
    }
    try out.print("{d} frames of {d}x{d} in {s}\n", .{ result.frames, request.width, request.height, result.path });
    if (is_video and !invocation.no_video and std.ascii.endsWithIgnoreCase(request.out, video_capture.mp4_extension) and !std.ascii.endsWithIgnoreCase(result.path, video_capture.mp4_extension)) {
        try out.writeAll("no .mp4 (ffmpeg is not on PATH, or it failed: see the log above); the .avi plays as it is\n");
    }
    switch (result.video) {
        .written => try out.print("video: {s}\n", .{result.video_path}),
        .no_ffmpeg => try out.writeAll("no ffmpeg on PATH: the frames are kept, no video\n"),
        .failed => try out.writeAll("ffmpeg failed (see the log above); the frames are kept\n"),
        .not_asked => {},
    }
    if (result.diverged_frame) |where| {
        try out.print("DIVERGED at frame {d}: the recording says {x:0>16}\n", .{ where, result.expected_digest orelse 0 });
        return exit_failure;
    }
    return exit_ok;
}

/// `zigame scene`.
pub fn runScene(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const scene_path = session.project.defaultScenePath();
    const rest = invocation.rest();

    switch (invocation.scene_action.?) {
        .ls => {
            const list = try ops.listEntities(arena);
            for (list) |summary| {
                try out.print("{d:>4}  {s}", .{ summary.id, summary.name });
                if (summary.components.len > 0) {
                    try out.writeAll("  [");
                    for (summary.components, 0..) |name, index| {
                        if (index > 0) try out.writeAll(", ");
                        try out.writeAll(name);
                    }
                    try out.writeByte(']');
                }
                try out.writeByte('\n');
            }
            try out.print("{d} entities in {s}\n", .{ list.len, scene_path });
        },
        .get => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            const detail = ops.getEntity(arena, entity) catch |err| return describeOpsError(err, out);
            try out.print("{d}  {s}\n", .{ detail.id, detail.name });
            if (detail.parent) |parent| try out.print("parent: {d}\n", .{parent});
            if (detail.children.len > 0) {
                try out.writeAll("children:");
                for (detail.children) |child| try out.print(" {d}", .{child});
                try out.writeByte('\n');
            }
            try out.print("{s}\n", .{detail.components_json});
            if (detail.prefab_json.len > 0) try out.print("prefab: {s}\n", .{detail.prefab_json});
        },
        .spawn => {
            const entity = ops.spawn(.{
                .name = rest[0],
                .components_json = if (rest.len > 1) rest[1] else "{}",
            }) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("spawned {d} \"{s}\" (saved {s})\n", .{ entity, rest[0], scene_path });
        },
        .set => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            ops.setComponent(.{ .entity = entity, .component = rest[1], .fields_json = rest[2] }) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("set {s} on {d} (saved {s})\n", .{ rest[1], entity, scene_path });
        },
        .rename => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            ops.rename(entity, rest[1]) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("renamed {d} to \"{s}\" (saved {s})\n", .{ entity, rest[1], scene_path });
        },
        .rm => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            ops.destroy(entity) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("destroyed {d} (saved {s})\n", .{ entity, scene_path });
        },
        .save => {
            const path = if (rest.len > 0) rest[0] else scene_path;
            ops.saveScene(path) catch |err| return describeOpsError(err, out);
            try out.print("saved {s} ({d} entities)\n", .{ path, session.world.entityCount() });
        },
        .ragdoll => {
            const root = ops.makeRagdoll(.{
                .position = invocation.at_position,
                .parent = invocation.parent,
                .name = invocation.name,
            }) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("made a ragdoll {d} \"{s}\" — 11 bodies, 10 joints (saved {s})\n", .{ root, invocation.name orelse "Ragdoll", scene_path });
        },
        .@"break" => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            const pieces = ops.breakNow(entity) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("broke {d} into {d} piece(s) (saved {s})\n", .{ entity, pieces, scene_path });
        },
        // `unpack <id>`: a Spawner's burst made as ordinary entities.
        .unpack => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            const unpacked = ops.unpackSpawner(entity) catch |err| return describeOpsError(err, out);
            if (unpacked.refused.len > 0) {
                try out.print("zigame: nothing was unpacked: {s}\n", .{unpacked.refused});
                return exit_failure;
            }
            try ops.saveScene(scene_path);
            try out.print("unpacked spawner {d} into {d} entities from {d} (saved {s})\n", .{ entity, unpacked.copies, unpacked.first, scene_path });
        },
        .pose => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            ops.ragdollPose(.{
                .entity = entity,
                .strength = invocation.strength,
                .balance = invocation.balance,
                .limp = if (invocation.limp) true else if (invocation.recover) false else null,
                .pose_json = if (rest.len > 1) rest[1] else null,
            }) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("posed {d} (saved {s})\n", .{ entity, scene_path });
            // The dials are saved fields; the pose is a running game's, and
            // this process runs none — say so rather than let it look kept.
            if (rest.len > 1) try out.writeAll("the pose was checked, not kept: it is live state that lasts while a game runs (ragdoll_pose in the editor, zigame.ragdoll.set_pose in a script)\n");
        },
        // `bones <id> [bones-json]`: with the id alone it only reads.
        .bones => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            var report = ops.poseBones(init.gpa, .{
                .entity = entity,
                .bones_json = if (rest.len > 1) rest[1] else "",
                .release_all = invocation.release,
                .ease = invocation.ease,
                .limb = invocation.limb orelse "",
                .to = std.meta.stringToEnum(api.LimbTo, invocation.to orelse "fk") orelse {
                    try out.writeAll("zigame: --to is fk (its bones turned by hand) or ik (its end held where it is)\n");
                    return exit_usage;
                },
                .save_as = invocation.save_as orelse "",
                .detail = invocation.detail,
            }) catch |err| return describeOpsError(err, out);
            defer report.deinit();
            if (invocation.json) {
                var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
                try pose_ops.writeJson(&json, &report);
                try out.writeByte('\n');
            } else if (!report.ok) try out.print("zigame: {s}\n", .{report.refused}) else try pose_ops.writeText(out, &report, invocation.detail);
            if (!report.ok) return exit_failure;
            if (!report.changed) return exit_ok;
            try ops.saveScene(scene_path);
            if (!invocation.json) try out.print("saved {s}\n", .{scene_path});
        },
        // `shapes <id> [shapes-json]`: with the id alone it only reads.
        .shapes => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            var report = ops.blendShapes(init.gpa, .{
                .entity = entity,
                .shapes_json = if (rest.len > 1) rest[1] else "",
                .only = invocation.only,
                .replace = invocation.instead,
                .filter = invocation.filter orelse "",
                .detail = invocation.detail,
            }) catch |err| return describeOpsError(err, out);
            defer report.deinit();
            if (invocation.json) {
                var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
                try shape_ops.writeJson(&json, &report);
                try out.writeByte('\n');
            } else if (!report.ok) try out.print("zigame: {s}\n", .{report.refused}) else try shape_ops.writeText(out, &report, invocation.detail);
            if (!report.ok) return exit_failure;
            if (!report.changed) return exit_ok;
            try ops.saveScene(scene_path);
            if (!invocation.json) try out.print("saved {s}\n", .{scene_path});
        },
        .reparent => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            // "none" and "root" both mean "no parent": a person typing this
            // should not have to guess which word the CLI wants.
            const to_root = std.mem.eql(u8, rest[1], "none") or std.mem.eql(u8, rest[1], "root");
            const parent: ?api.Entity = if (to_root) null else (try parseEntity(rest[1], out)) orelse return exit_usage;
            ops.reparent(.{
                .entity = entity,
                .parent = parent,
                .keep_world = !invocation.local,
                .index = invocation.index,
            }) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            // Say where it landed, so a script can check an `--index` took.
            const position = session.world.siblingIndex(entity) orelse 0;
            if (parent) |value| {
                try out.print("{d} is now child {d} of {d} (saved {s})\n", .{ entity, position, value, scene_path });
            } else {
                try out.print("{d} is now root {d} (saved {s})\n", .{ entity, position, scene_path });
            }
        },
        .duplicate => {
            var wanted: std.ArrayList(api.Entity) = .empty;
            for (rest) |text| {
                const entity = (try parseEntity(text, out)) orelse return exit_usage;
                try wanted.append(arena, entity);
            }
            const made = ops.duplicate(arena, wanted.items) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.writeAll("duplicated:");
            for (made) |entity| {
                const detail = ops.getEntity(arena, entity) catch continue;
                try out.print(" {d} \"{s}\"", .{ entity, detail.name });
            }
            try out.print(" (saved {s})\n", .{scene_path});
        },
        .move, .rotate, .scale => {
            const wanted = (try parseEntityList(arena, rest[0], out)) orelse return exit_usage;
            var values: [3]f32 = undefined;
            for (rest[1..4], &values) |text, *lane| {
                lane.* = std.fmt.parseFloat(f32, text) catch {
                    try out.print("zigame: \"{s}\" is not a number\n", .{text});
                    return exit_usage;
                };
            }
            const action = invocation.scene_action.?;
            var request: api.TransformRequest = .{
                .entities = wanted,
                .mode = if (invocation.absolute) .absolute else .delta,
                .space = invocation.space,
            };
            switch (action) {
                .move => request.position = values,
                .rotate => request.rotation = values,
                .scale => request.scale = values,
                else => unreachable,
            }
            ops.transform(request) catch |err| return describeOpsError(err, out);
            try ops.saveScene(scene_path);
            try out.print("{s} {d} entit{s} by {d} {d} {d} ({s}, {s} space; saved {s})\n", .{
                @tagName(action),
                wanted.len,
                if (wanted.len == 1) "y" else "ies",
                values[0],
                values[1],
                values[2],
                if (invocation.absolute) "absolute" else "delta",
                @tagName(invocation.space),
                scene_path,
            });
        },
        .aim => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            var request: api.AimRequest = .{ .entity = entity, .flat = invocation.flat };
            switch (rest.len) {
                2 => request.target = (try parseEntity(rest[1], out)) orelse return exit_usage,
                4 => {
                    var point: [3]f32 = undefined;
                    for (rest[1..4], &point) |text, *lane| {
                        lane.* = std.fmt.parseFloat(f32, text) catch {
                            try out.print("zigame: \"{s}\" is not a number\n", .{text});
                            return exit_usage;
                        };
                    }
                    request.at = point;
                },
                else => {
                    try out.writeAll("zigame: aim takes <id> <x> <y> <z> or <id> <target-id>\n");
                    return exit_usage;
                },
            }
            const aimed = ops.aim(request) catch |err| switch (err) {
                error.InvalidField => {
                    try out.writeAll("zigame: there is no way to look: the point is where the entity stands (or straight above or below it with --flat), or the target is the entity itself\n");
                    return exit_failure;
                },
                else => return describeOpsError(err, out),
            };
            try ops.saveScene(scene_path);
            try out.print("aimed {d}: yaw {d:.1}, pitch {d:.1} degrees (saved {s})\n", .{ entity, aimed.yaw, aimed.pitch, scene_path });
        },
        .place => {
            const placed = ops.place(arena, .{
                .scene = invocation.scene orelse "",
                .group = invocation.group orelse "",
                .clear = invocation.clear,
                .entities_json = rest[0],
            }) catch |err| return describeOpsError(err, out);
            defer placed.deinit();
            if (placed.refused.len > 0) {
                try out.print("zigame: nothing was placed: {s}\n", .{placed.refused});
                return exit_failure;
            }
            try out.print("placed {d} row(s), {d} entities, in {s}", .{ placed.rows, placed.entities, placed.scene });
            if (placed.removed > 0) try out.print(" ({d} removed first)", .{placed.removed});
            if (placed.commit.len > 0) try out.print("; checkpoint {s}", .{placed.commit[0..@min(placed.commit.len, 8)]});
            try out.writeAll("\n");
        },
        // `edit <rows>`: the rows checked whole, applied in order, saved once.
        .edit => {
            const rows = (try rows_input.readRows(init.io, arena, rest[0], out)) orelse return exit_usage;
            const edited = ops.editEntities(arena, .{ .edits_json = rows }) catch |err| return describeOpsError(err, out);
            defer edited.deinit();
            if (edited.refused.len > 0) {
                try out.print("zigame: nothing was changed: {s}\n", .{edited.refused});
                return exit_failure;
            }
            try ops.saveScene(scene_path);
            try out.print("{s} (saved {s})\n", .{ try edited.summary(arena), scene_path });
        },
        // `read [<id[,id...]>]`: many entities with every field, one line of
        // JSON each.
        .read => {
            const ids: []const api.Entity = if (rest.len > 0) (try parseEntityList(arena, rest[0], out)) orelse return exit_usage else &.{};
            var only: std.ArrayList([]const u8) = .empty;
            if (invocation.components) |list| {
                var names = std.mem.splitScalar(u8, list, ',');
                while (names.next()) |name| {
                    const trimmed = std.mem.trim(u8, name, " ");
                    if (trimmed.len > 0) try only.append(arena, trimmed);
                }
            }
            const read = ops.getEntities(arena, .{
                .entities = ids,
                .filter = invocation.filter orelse "",
                .component = invocation.component orelse "",
                .components = only.items,
                .all_fields = true,
            }) catch |err| return describeOpsError(err, out);
            defer read.deinit();
            for (read.rows) |row| {
                try out.print("{d:>4}  {s}", .{ row.id, row.name });
                if (row.parent) |parent| try out.print("  (parent {d})", .{parent});
                try out.print("\n      {s}\n", .{row.components_json});
            }
            if (read.missing.len > 0) {
                try out.writeAll("not alive:");
                for (read.missing) |entity| try out.print(" {d}", .{entity});
                try out.writeByte('\n');
            }
            try out.print("{d} of {d} entities in {s}\n", .{ read.rows.len, read.total, scene_path });
        },
    }
    return exit_ok;
}

/// `3` or `3,7,11` — the ids a `scene move|rotate|scale` takes as one argument,
/// so the three numbers after them stay in fixed places.
fn parseEntityList(arena: std.mem.Allocator, text: []const u8, out: *Writer) !?[]api.Entity {
    var wanted: std.ArrayList(api.Entity) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " ");
        if (trimmed.len == 0) continue;
        const entity = (try parseEntity(trimmed, out)) orelse return null;
        try wanted.append(arena, entity);
    }
    if (wanted.items.len == 0) {
        try out.writeAll("zigame: no entity ids\n");
        return null;
    }
    return wanted.items;
}

/// `zigame prefab <dir> ls|make|instantiate|apply|revert` — the five prefab
/// ops over the default scene (docs/PROJECT_FORMAT.md → "Prefabs"). Every
/// edit is the person's: one `edit:` checkpoint, and the scene saved.
pub fn runPrefab(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const scene_path = session.project.defaultScenePath();
    const rest = invocation.rest();
    switch (invocation.prefab_action.?) {
        .ls => {
            const list = ops.listPrefabs(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (list, 0..) |summary, index| {
                    if (index > 0) try out.writeByte(',');
                    try out.print("{{\"path\":{f},\"name\":{f},\"entities\":{d},\"used_by\":{d},\"in_scene\":{d},\"problem\":{f}}}", .{
                        std.json.fmt(summary.path, .{}),
                        std.json.fmt(summary.name, .{}),
                        summary.entities,
                        summary.used_by,
                        summary.in_scene,
                        std.json.fmt(summary.problem, .{}),
                    });
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            if (list.len == 0) {
                try out.print("no prefabs in {s}/prefabs yet (`zigame prefab {f} make <id>` saves one)\n", .{ invocation.dir.?, shell_word.of(invocation.dir.?) });
                return exit_ok;
            }
            for (list) |summary| {
                if (summary.problem.len > 0) {
                    try out.print("  {s}  does not load: {s}\n", .{ summary.path, summary.problem });
                    continue;
                }
                try out.print("  {s}  \"{s}\"  {d} entit{s}, used by {d}, {d} in this scene\n", .{
                    summary.path,
                    summary.name,
                    summary.entities,
                    if (summary.entities == 1) "y" else "ies",
                    summary.used_by,
                    summary.in_scene,
                });
            }
            try out.print("{d} prefab(s)\n", .{list.len});
        },
        .make => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            const made = ops.makePrefab(arena, .{ .entity = entity, .path = invocation.out, .checkpoint = true }) catch |err| return describeOpsError(err, out);
            ops.saveScene(scene_path) catch |err| return describeOpsError(err, out);
            try out.print("{s} (entity {d} is now its instance; saved {s})\n", .{ made.path, made.entity, scene_path });
            if (made.cleared > 0) try out.print("  note: {d} reference(s) pointed outside it; the prefab clears them and this instance keeps them\n", .{made.cleared});
        },
        .instantiate => {
            const entity = ops.instantiate(.{
                .path = rest[0],
                .position = invocation.at_position,
                .parent = invocation.parent,
                .name = invocation.name,
                .standing = invocation.standing,
                .checkpoint = true,
            }) catch |err| return describeOpsError(err, out);
            ops.saveScene(scene_path) catch |err| return describeOpsError(err, out);
            try out.print("instanced {s} as {d} (saved {s})\n", .{ rest[0], entity, scene_path });
        },
        .apply => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            const applied = ops.applyPrefab(arena, .{ .entity = entity, .checkpoint = true }) catch |err| return describeOpsError(err, out);
            ops.saveScene(scene_path) catch |err| return describeOpsError(err, out);
            try out.print("applied to {s}; {d} other instance(s) in {s} follow it\n", .{ applied.path, applied.instances, scene_path });
        },
        .revert => {
            const entity = (try parseEntity(rest[0], out)) orelse return exit_usage;
            if (invocation.field != null and invocation.component == null and !std.mem.eql(u8, invocation.field.?, "name")) {
                try out.writeAll("zigame: --field needs --component (only --field name stands alone)\n");
                return exit_usage;
            }
            ops.revertOverrides(.{
                .entity = entity,
                .component = invocation.component,
                .field = invocation.field,
                .checkpoint = true,
            }) catch |err| return describeOpsError(err, out);
            ops.saveScene(scene_path) catch |err| return describeOpsError(err, out);
            try out.print("reverted to the prefab (saved {s})\n", .{scene_path});
        },
    }
    return exit_ok;
}

// ─── `zigame scenes`: the scene files ─────────────────────────────────

/// `zigame scenes <dir> ls|new|duplicate|rename|start|rm`. Each is the op the
/// `/scenes` sheet and the agent's tool call. `ls` opens the project the way
/// a game does (the start scene and its `SubScenes`), so "loaded" means what
/// the game starts with.
pub fn runScenes(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const action = invocation.scenes_action.?;
    const session = (try if (action == .ls) openLoaded(init, invocation.dir.?, out) else openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const rest = invocation.rest();
    const ops = session.ops();
    switch (action) {
        .ls => {
            const list = ops.listScenes(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (list, 0..) |row, index| {
                    if (index > 0) try out.writeByte(',');
                    try out.print("{{\"path\":{f},\"loaded\":{},\"base\":{},\"active\":{},\"start\":{},\"entities\":{d}}}", .{
                        std.json.fmt(row.path, .{}), row.loaded, row.base, row.active, row.start, row.entities,
                    });
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            for (list) |row| {
                const role: []const u8 = if (row.base) "base" else if (row.loaded) "loaded" else "-";
                try out.print("  {s:<6} {s:<5} {s}", .{ role, if (row.start) "start" else "", row.path });
                if (row.loaded) try out.print("  ({d} entities)", .{row.entities});
                try out.writeByte('\n');
            }
            try out.print("{d} scene(s)\n", .{list.len});
        },
        .new => {
            ops.createScene(rest[0]) catch |err| return describeOpsError(err, out);
            try out.print("created {s} (empty)\n", .{rest[0]});
        },
        .duplicate => {
            ops.duplicateScene(.{ .from = rest[0], .to = rest[1] }) catch |err| return describeOpsError(err, out);
            try out.print("copied {s} to {s}\n", .{ rest[0], rest[1] });
        },
        .rename => {
            const result = ops.renameScene(arena, .{ .from = rest[0], .to = rest[1] }) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{{\"from\":{f},\"to\":{f},\"references\":{d},\"files\":[", .{ std.json.fmt(rest[0], .{}), std.json.fmt(rest[1], .{}), result.references });
                for (result.files, 0..) |file, index| {
                    if (index > 0) try out.writeByte(',');
                    try out.print("{f}", .{std.json.fmt(file, .{})});
                }
                try out.writeAll("],\"mentions_not_changed\":[");
                for (result.mentions, 0..) |file, index| {
                    if (index > 0) try out.writeByte(',');
                    try out.print("{f}", .{std.json.fmt(file, .{})});
                }
                try out.writeAll("]}\n");
                return exit_ok;
            }
            try out.print("renamed {s} to {s}: {d} reference(s) in {d} file(s)\n", .{ rest[0], rest[1], result.references, result.files.len });
            for (result.files) |file| try out.print("  rewrote {s}\n", .{file});
            for (result.mentions) |file| try out.print("  note: {s} mentions {s}; scripts and tests are not changed\n", .{ file, rest[0] });
        },
        .start => {
            ops.setStartScene(rest[0]) catch |err| return describeOpsError(err, out);
            try out.print("the game now opens with {s}\n", .{rest[0]});
        },
        .rm => {
            ops.deleteScene(.{ .path = rest[0], .force = invocation.force }) catch |err| switch (err) {
                error.InvalidField => {
                    try out.print("zigame: {s} is loaded, the start scene, or named by another file (see the log above); --force deletes a named one anyway\n", .{rest[0]});
                    return exit_failure;
                },
                else => return describeOpsError(err, out),
            };
            try out.print("deleted {s}\n", .{rest[0]});
        },
    }
    return exit_ok;
}
