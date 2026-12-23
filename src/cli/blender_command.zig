//! **`zigame blender <dir> …`** — the command-line doors of the art pipeline
//! (docs/ASSETS.md → "The art pipeline"). Core tier on purpose,
//! like `lua_command.zig`: `cli/commands.zig` opens the session and hands its
//! `api.Ops` here, so what a person sees on the terminal is tested in the fast
//! `zig build test`.
//!
//! `--json` prints what the MCP tool answers (`ops/blender_json.zig`), so the
//! two doors say one thing. Exit 1 when the op refused, Blender failed, or a
//! check found an error.
const std = @import("std");
const api = @import("../ops/api.zig");
const args = @import("args.zig");
const mcp_tools = @import("../mcp/tools.zig");
const blender_json = @import("../ops/blender_json.zig");

const Writer = std.Io.Writer;

/// Done.
pub const exit_ok: u8 = 0;
/// Refused, failed, or a check not green (the reason is printed).
pub const exit_failure: u8 = 1;

/// What `zigame blender` was asked, from the parsed command line.
pub const BlenderCommand = struct {
    action: args.BlenderAction,
    check: ?args.BlenderCheckKind = null,
    /// The `.blend` (positional for render/export/check; `--file` for run).
    file: ?[]const u8 = null,
    /// The script's text (`run <script.py>`, read by the caller).
    script: ?[]const u8 = null,
    stage: ?[]const u8 = null,
    params: ?[]const u8 = null,
    spawn: ?[]const u8 = null,
    views: ?[]const u8 = null,
    to: ?[]const u8 = null,
    object: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    background: bool = false,
    force: bool = false,
    json: bool = false,
};

fn jsonWriter(out: *Writer) std.json.Stringify {
    return .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
}

fn opFailed(out: *Writer, err: api.Error) !u8 {
    try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
    return exit_failure;
}

/// Run the action and print its answer.
pub fn blender(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    switch (command.action) {
        .status => return status(arena, ops, command, out),
        .setup => return setup(arena, ops, command, out),
        .run => return run(arena, ops, command, out),
        .stage => return stage(arena, ops, command, out),
        .stages => return stages(arena, ops, command, out),
        .render => return render(arena, ops, command, out),
        .@"export" => return exportGltf(arena, ops, command, out),
        .check => return check(arena, ops, command, out),
    }
}

fn status(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    var answer = ops.blenderStatus(arena) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeStatus(&json, &answer);
        try out.writeByte('\n');
        return if (answer.found) exit_ok else exit_failure;
    }
    if (answer.found) {
        try out.print("blender: {s} ({s}) at {s}\n", .{ if (answer.version.len > 0) answer.version else "version unknown", @tagName(answer.source), answer.executable });
        try out.print("  add-on: {s}{s}{s}\n", .{ if (answer.addon_installed) "installed" else "not installed (run `zigame blender <dir> setup`)", if (answer.addon_dir.len > 0) " in " else "", answer.addon_dir });
        try out.print("  window: {s}\n", .{if (answer.connected) "connected (a Blender with the add-on is listening)" else "none (jobs run headless)"});
    } else {
        try out.print("blender: not found. {s}\n", .{answer.problem});
        if (answer.installable) {
            try out.print("  setup would install Blender {s} into {s}\n", .{ answer.pinned_version, answer.install_dir });
        } else {
            try out.writeAll("  this engine pins no Blender for this platform: install it from blender.org and it will be found\n");
        }
    }
    if (answer.art.len == 0) {
        try out.writeAll("art/: no .blend files\n");
    } else {
        try out.print("art/: {d} file{s}\n", .{ answer.art.len, if (answer.art.len == 1) "" else "s" });
        for (answer.art) |file| {
            try out.print("  {s} -> {s}{s}{s}\n", .{ file.path, file.exports_to, if (file.exported) "" else " (not exported yet)", if (file.sidecar) " [sidecar]" else "" });
        }
    }
    return if (answer.found) exit_ok else exit_failure;
}

fn setup(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    if (!command.json) try out.writeAll("setting up Blender (finding one, or downloading the pinned LTS from blender.org and checking its SHA-256)...\n");
    try out.flush();
    var answer = ops.setupBlender(arena, .{ .force = command.force }) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeSetup(&json, &answer);
        try out.writeByte('\n');
        return if (answer.installed and answer.refused.len == 0) exit_ok else exit_failure;
    }
    if (!answer.installed) {
        try out.print("zigame: Blender was not installed: {s}\n", .{answer.refused});
        return exit_failure;
    }
    try out.print("blender {s}: {s} ({s}, {d} ms)\n", .{ answer.version, answer.executable, if (answer.already) "already here" else "installed", answer.milliseconds });
    if (answer.proof.len > 0) try out.print("  checked: {s}\n", .{answer.proof});
    if (answer.addon_installed) {
        try out.print("  add-on: enabled in {s}\n", .{answer.addon_dir});
    } else {
        try out.print("  add-on: not installed{s}{s}\n", .{ if (answer.refused.len > 0) ": " else "", answer.refused });
    }
    try out.writeAll("ok\n");
    return if (answer.refused.len == 0) exit_ok else exit_failure;
}

fn run(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    const file = command.file orelse {
        try out.writeAll(if (command.action == .stage) "zigame: `blender stage` needs the stage and art/<name>.blend\n" else "zigame: `blender run` needs --file art/<name>.blend (the file the script runs against)\n");
        return exit_failure;
    };
    var answer = ops.blenderRun(arena, .{
        .file = file,
        .script = command.script orelse "",
        .stage = command.stage orelse "",
        .params_json = command.params orelse "{}",
        .background = command.background,
        .spawn_json = command.spawn orelse "",
    }) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeRun(&json, &answer);
        try out.writeByte('\n');
        return if (answer.ok) exit_ok else exit_failure;
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    if (answer.result_json.len > 0) try out.print("{s}\n", .{answer.result_json});
    if (!answer.ok) {
        try out.print("blender exited with exit {d}\n", .{answer.exit_code});
        if (answer.stderr.len > 0) try out.print("{s}\n", .{answer.stderr});
        return exit_failure;
    }
    try out.print("ok: {s} on {s} ({s}, {d} ms)\n", .{ if (answer.stage.len > 0) answer.stage else "script", answer.file, @tagName(answer.mode), answer.milliseconds });
    if (answer.script_path.len > 0) try out.print("the script is kept as {s}\n", .{answer.script_path});
    if (answer.spawned.len > 0) try out.print("in the scene: {d} of {s}, the first is entity {d}\n", .{ answer.spawned.len, answer.asset_path, answer.spawned[0] });
    if (answer.spawn_note.len > 0) try out.print("{s}\n", .{answer.spawn_note});
    return exit_ok;
}

/// `zigame blender <dir> stage <stage> art/<name>.blend [--params {…}] [--spawn {…}]`:
/// a shipped stage, headless (the `blender_stage` tool's door).
fn stage(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    var forced = command;
    forced.background = true;
    forced.script = null;
    return run(arena, ops, forced, out);
}

/// `zigame blender <dir> stages [stage]`: the stages, or one stage's
/// parameters (the `blender_stages` tool's door).
fn stages(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    var answer = ops.blenderStages(arena, .{ .stage = command.stage orelse "" }) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeStages(&json, &answer);
        try out.writeByte('\n');
        return if (answer.refused.len == 0) exit_ok else exit_failure;
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    for (answer.stages) |entry| {
        try out.print("{s}: {s}\n", .{ entry.name, entry.summary });
        if (entry.runs.len > 0) {
            try out.writeAll("  runs");
            for (entry.runs, 0..) |name, index| try out.print("{s} {s}", .{ if (index == 0) "" else ",", name });
            try out.writeAll(", with one parameter set:\n");
        }
        for (entry.params) |param| {
            try writeParam(out, "  ", param);
            for (param.keys) |key| try writeParam(out, "    ", key);
        }
    }
    return exit_ok;
}

fn writeParam(out: *Writer, indent: []const u8, param: api.BlenderStageParam) Writer.Error!void {
    try out.print("{s}{s} ({s}", .{ indent, param.name, param.kind });
    if (param.default.len > 0) try out.print(", default {s}", .{param.default});
    try out.print("): {s}\n", .{param.about});
}

fn render(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    var views: std.ArrayList([]const u8) = .empty;
    if (command.views) |list| {
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len > 0) try views.append(arena, trimmed);
        }
    }
    var answer = ops.blenderRender(arena, .{
        .file = command.file orelse "",
        .views = views.items,
        .width = command.width orelse 512,
        .height = command.height orelse 512,
        .object = command.object orelse "",
    }) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeRender(&json, &answer);
        try out.writeByte('\n');
        return if (answer.ok) exit_ok else exit_failure;
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    for (answer.paths) |path| try out.print("{s}\n", .{path});
    if (!answer.ok) {
        try out.print("blender exited with exit {d}\n{s}\n", .{ answer.exit_code, answer.stderr });
        return exit_failure;
    }
    try out.print("ok: {d} picture{s} in {d} ms\n", .{ answer.paths.len, if (answer.paths.len == 1) "" else "s", answer.milliseconds });
    return exit_ok;
}

fn exportGltf(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    var answer = ops.blenderExport(arena, .{
        .file = command.file orelse "",
        .to = command.to orelse "",
        .object = command.object orelse "",
    }) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeExport(&json, &answer);
        try out.writeByte('\n');
        return if (answer.ok) exit_ok else exit_failure;
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        if (answer.stderr.len > 0) try out.print("{s}\n", .{answer.stderr});
        return exit_failure;
    }
    try out.print("{s}: {d} bytes, {d} primitive{s}, {d} skin{s}, {d} clip{s}, {d} morph target{s} ({d} ms)\n", .{
        answer.asset_path,    answer.bytes,
        answer.primitives,    if (answer.primitives == 1) "" else "s",
        answer.skins,         if (answer.skins == 1) "" else "s",
        answer.animations,    if (answer.animations == 1) "" else "s",
        answer.morph_targets, if (answer.morph_targets == 1) "" else "s",
        answer.milliseconds,
    });
    for (answer.warnings) |warning| try out.print("  warning: {s}\n", .{warning});
    try out.writeAll("ok\n");
    return exit_ok;
}

fn check(arena: std.mem.Allocator, ops: api.Ops, command: BlenderCommand, out: *Writer) !u8 {
    const kind: api.ArtCheckKind = switch (command.check orelse .mesh) {
        .mesh => .mesh,
        .rig => .rig,
        .animation => .animation,
    };
    var answer = ops.artCheck(arena, kind, .{
        .file = command.file orelse "",
        .object = command.object orelse "",
        .params_json = command.params orelse "{}",
    }) catch |err| return opFailed(out, err);
    defer answer.deinit();
    if (command.json) {
        var json = jsonWriter(out);
        try blender_json.writeCheck(&json, &answer);
        try out.writeByte('\n');
        return if (answer.ok) exit_ok else exit_failure;
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    if (answer.report_json.len > 0) try out.print("{s}\n", .{answer.report_json});
    for (answer.findings) |finding| {
        try out.print("{s}: {s}: {s}\n", .{ finding.path orelse "", @tagName(finding.severity), finding.message });
    }
    for (answer.renders) |path| try out.print("  rendered {s}\n", .{path});
    try out.print("{s} check: {s} ({d} ms)\n", .{ @tagName(kind), if (answer.ok) "ok" else "not ok", answer.milliseconds });
    return if (answer.ok) exit_ok else exit_failure;
}

test {
    _ = @import("blender_command_tests.zig");
}
