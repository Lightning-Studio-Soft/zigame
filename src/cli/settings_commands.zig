//! The `zigame` subcommands for the project's settings: window, physics, rendering, code signing,
//! perf, network, metadata, camera bookmarks, tag colours, environment, art style, snap, audio,
//! theme, strings, the input map. Split out of `commands.zig`, whose `execute` dispatches here;
//! each command opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const editor_settings = @import("../project/editor_settings.zig");
const perf_settings = @import("../project/perf_settings.zig");
const package = @import("../package/package.zig");
const sdl_keys = @import("../runtime/sdl_keys.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openLoaded = command_session.openLoaded;
const openScene = command_session.openScene;
const describeOpsError = command_session.describeOpsError;
const splitList = command_session.splitList;
const writeNames = command_session.writeNames;
const writeJsonNames = command_session.writeJsonNames;

/// `zigame window <dir> ls|set <json-object>` — the next standalone game's window.
pub fn runWindowSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.window_action.?) {
        .ls => {
            const json = session.ops().getWindowSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setWindowSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Window settings saved to project.json; apply on the next run.\n");
        },
    }
    return exit_ok;
}

/// `zigame physics`.
pub fn runPhysicsSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.physics_action.?) {
        .ls => {
            const json = session.ops().getPhysicsSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setPhysicsSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Physics settings saved to project.json; applied to the stopped simulation.\n");
        },
    }
    return exit_ok;
}

/// `zigame rendering`.
pub fn runRenderingSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.rendering_action.?) {
        .ls => {
            const json = session.ops().getRenderingSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setRenderingSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Rendering defaults saved to project.json; camera overrides keep priority.\n");
        },
    }
    return exit_ok;
}

/// `zigame signing ls|set` — code signing on THIS machine. There is no
/// project to open: the setup is the person's own file in the per-user config
/// directory, read and written by the same `package/signing.zig` functions the
/// `get_signing` / `set_signing` ops call.
pub fn runSigning(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const signing = package.signing;
    var environ = try signing.readEnviron(init.gpa);
    defer environ.deinit();
    const path = signing.configPathFrom(init.gpa, &environ) orelse {
        try out.writeAll("zigame: this machine names no config directory (no APPDATA, XDG_CONFIG_HOME or HOME), so there is nowhere to keep a signing setup\n");
        return exit_failure;
    };
    defer init.gpa.free(path);
    if (invocation.signing_action.? == .@"test") return runSigningTest(init, invocation, out, path, &environ);
    if (invocation.signing_action.? == .set) {
        var problem: signing.Problem = .{ .field = "", .message = "" };
        signing.saveAt(init.gpa, init.io, path, invocation.rest()[0], &problem) catch |err| {
            switch (err) {
                error.InvalidSigning => try out.print("zigame: {s}: {s}\n", .{ problem.field, problem.message }),
                error.PasswordInFile, error.NotASigningFile => try out.print("zigame: {s}\n", .{signing.describeLoadError(err)}),
                else => return err,
            }
            return exit_failure;
        };
        try out.print("saved {s} (yours, on this machine; never part of a project)\n", .{path});
    }
    if (invocation.json) {
        const json = try signing.statusJson(init.gpa, init.io, .{ .source = .{ .file = path }, .environ = &environ });
        defer init.gpa.free(json);
        try out.print("{s}\n", .{json});
        return exit_ok;
    }
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const status = try signing.readStatus(arena.allocator(), init.io, .{ .source = .{ .file = path }, .environ = &environ });
    try out.print("signing setup: {s} ({s}){s}{s}\n", .{ path, status.file, if (status.problem.len > 0) ": " else "", status.problem });
    try printPlatformSigning(out, "windows", status.windows);
    try printPlatformSigning(out, "macos", status.macos);
    try out.writeAll("\nwhat players meet:\n");
    for (status.explained) |paragraph| try out.print("  {s}\n    {s}\n", .{ paragraph.title, paragraph.body });
    return exit_ok;
}

/// `zigame signing test` — the `test_signing` op's implementation
/// (`package/signing_check.zig`) on the person's own setup, with the scratch
/// program beside `signing.json` (there is no project) and deleted after.
/// Exit 0 only when the platform's check accepted the signature.
fn runSigningTest(init: std.process.Init, invocation: Invocation, out: *Writer, path: []const u8, environ: *const std.process.Environ.Map) !u8 {
    const check = package.signing_check;
    const scratch = try std.fs.path.join(init.gpa, &.{ std.fs.path.dirname(path) orelse ".", "signing-test" });
    defer init.gpa.free(scratch);
    const setup: package.signing.Setup = .{ .source = .{ .file = path }, .environ = environ };
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const result = try check.run(arena.allocator(), init.io, setup, scratch, .{});
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try json.write(result);
        try out.writeAll("\n");
    } else {
        try out.print("signing test ({s}): {s}\n  {s}\n", .{ result.platform, @tagName(result.outcome), result.summary });
        if (result.verified_with.len > 0) try out.print("  checked with: {s}\n", .{result.verified_with});
        if (result.detail.len > 0 and result.outcome != .passed) {
            var lines = std.mem.splitScalar(u8, result.detail, '\n');
            while (lines.next()) |line| try out.print("  | {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
        }
    }
    return if (result.outcome == .passed) exit_ok else exit_failure;
}

fn printPlatformSigning(out: *Writer, label: []const u8, platform: package.signing.PlatformStatus) !void {
    if (!platform.configured) {
        try out.print("  {s}: not set up\n", .{label});
        return;
    }
    try out.print("  {s}: {s} {s}", .{ label, platform.method, platform.certificate });
    if (platform.password_env.len > 0) try out.print(", password in ${s} ({s})", .{ platform.password_env, if (platform.password_set) "set" else "NOT set" });
    if (platform.notarize) try out.writeAll(", notarised");
    if (platform.timestamp_url.len > 0) try out.print(", timestamped by {s}", .{platform.timestamp_url});
    try out.print("\n     tool: {s}; {s}{s}\n", .{
        if (platform.tool.len > 0) platform.tool else "(not found)",
        if (platform.ready) "a build signs now" else "a build would NOT sign now: ",
        platform.problem,
    });
}

/// `zigame perf <dir> ls|set` — the budgets (`get_perf_settings`,
/// `set_perf_settings`).
pub fn runPerfSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.perf_action.?) {
        .ls => {
            const json = session.ops().getPerfSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setPerfSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            const saved: perf_settings.Settings = session.project.manifest().perf orelse .{};
            try out.writeAll("Budgets saved to project.json: ");
            try saved.writeText(out);
            try out.writeAll(".\n");
        },
    }
    return exit_ok;
}

/// `zigame network <dir> ls|set` — the lockstep tick rate (`get_net_settings`,
/// `set_net_settings`).
pub fn runNetworkSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.network_action.?) {
        .ls => {
            const json = session.ops().getNetSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setNetSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            const json = session.ops().getNetSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("Network settings saved to project.json:\n{s}\n", .{json});
        },
    }
    return exit_ok;
}

/// `zigame metadata`.
pub fn runMetadataSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.metadata_action.?) {
        .ls => {
            const json = session.ops().getMetadataSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setMetadataSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Game metadata saved to project.json; used by the next game launch and package.\n");
        },
    }
    return exit_ok;
}

/// `zigame camera <dir> ls|set|rm` — the saved camera views
/// (`list_camera_bookmarks`, `set_camera_bookmark`, `delete_camera_bookmark`).
pub fn runCameraBookmarks(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.camera_action.?) {
        .ls => {
            const json = session.ops().listCameraBookmarks(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{s}\n", .{json});
                return exit_ok;
            }
            const list = std.json.parseFromSliceLeaky([]editor_settings.Bookmark, arena, json, .{}) catch |err| return describeOpsError(switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidJson,
            }, out);
            if (list.len == 0) {
                try out.writeAll("No saved camera views. In the editor Ctrl+Shift+1..9 saves one; `zigame camera . set` does too.\n");
                return exit_ok;
            }
            for (list) |bookmark| {
                try out.print("{d}  {s}  at ({d:.2}, {d:.2}, {d:.2})  yaw {d:.1}  pitch {d:.1}  {s}", .{
                    bookmark.slot,
                    bookmark.name,
                    bookmark.position[0],
                    bookmark.position[1],
                    bookmark.position[2],
                    bookmark.yaw,
                    bookmark.pitch,
                    @tagName(bookmark.projection),
                });
                if (bookmark.projection == .orthographic) try out.print(" {d:.2}", .{bookmark.ortho_size});
                try out.writeAll("\n");
            }
        },
        .set => {
            session.ops().setCameraBookmark(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Camera view saved to project.json.\n");
        },
        .rm => {
            session.ops().deleteCameraBookmark(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.print("Camera view {s} removed.\n", .{invocation.rest()[0]});
        },
    }
    return exit_ok;
}

/// `zigame tags <dir> ls|set` — the `list_tag_colors` / `set_tag_color` ops
/// (docs/PROJECT_FORMAT.md → "editor").
/// `ls` is the default scene's tags plus every saved one.
pub fn runTagColors(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.tags_action.?) {
        .ls => {
            const rows = session.ops().listTagColors(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try std.json.Stringify.value(rows, .{ .whitespace = .indent_2 }, out);
                try out.writeAll("\n");
                return exit_ok;
            }
            if (rows.len == 0) {
                try out.writeAll("No tags. A Tag component gives an entity one; `zigame tags . set enemy red` colours one.\n");
                return exit_ok;
            }
            for (rows) |row| {
                try out.print("{s}  {s}  {s}  {s}  {d} entit{s}\n", .{
                    row.tag,
                    row.color,
                    row.hex,
                    if (row.saved) "saved" else "automatic",
                    row.entities,
                    if (row.entities == 1) "y" else "ies",
                });
            }
        },
        .set => {
            const tag = invocation.rest()[0];
            const color = invocation.rest()[1];
            session.ops().setTagColor(.{ .tag = tag, .color = color }) catch |err| return describeOpsError(err, out);
            if (@import("../project/tag_colors.zig").meansAutomatic(color)) {
                try out.print("Tag \"{s}\" is back to its automatic colour.\n", .{tag});
            } else {
                try out.print("Tag \"{s}\" is {s} (project.json editor.tag_colors).\n", .{ tag, color });
            }
        },
    }
    return exit_ok;
}

/// `zigame snap <dir> ls|set` — the `get_snap_settings` / `set_snap_settings`
/// ops (docs/PROJECT_FORMAT.md → "editor").
/// `zigame environment <dir> ls|set <json-object>|preset <name>` — the
/// `get_environment` / `set_environment` ops (docs/PROJECT_FORMAT.md →
/// "Environment"). A change is saved into the default scene, like `vars`.
pub fn runEnvironment(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openScene(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const request = switch (invocation.environment_action.?) {
        .ls => {
            const json = session.ops().getEnvironment(arena) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
            return exit_ok;
        },
        .set => try std.fmt.allocPrint(arena, "{{\"environment\":{s}}}", .{invocation.rest()[0]}),
        .preset => try std.fmt.allocPrint(arena, "{{\"preset\":{f}}}", .{std.json.fmt(invocation.rest()[0], .{})}),
    };
    session.ops().setEnvironment(request) catch |err| return describeOpsError(err, out);
    const scene_path = session.project.defaultScenePath();
    session.ops().saveScene(scene_path) catch |err| return describeOpsError(err, out);
    try out.print("Environment updated (saved {s}).\n", .{scene_path});
    return exit_ok;
}

/// `zigame style <dir> ls|set <name>` — the `get_art_style` /
/// `set_art_style` ops (docs/RENDERING.md → "Art styles"): the styles with
/// the one the project wears marked, or the whole game dressed in one as ONE
/// `edit:` checkpoint (`zigame undo` takes it back).
pub fn runStyle(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.style_action.?) {
        .ls => {
            const json = session.ops().getArtStyle(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{s}\n", .{json});
                return exit_ok;
            }
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
                try out.print("{s}\n", .{json});
                return exit_ok;
            };
            const wearing = parsed.object.get("style").?;
            const current_name: []const u8 = if (wearing == .string) wearing.string else "none";
            for (parsed.object.get("styles").?.array.items) |entry| {
                const name = entry.object.get("name").?.string;
                const marker: []const u8 = if (std.mem.eql(u8, name, current_name)) "*" else " ";
                try out.print("{s} {s:<10} {s}: {s}\n", .{ marker, name, entry.object.get("label").?.string, entry.object.get("summary").?.string });
            }
            if (wearing != .string) try out.writeAll("no art style yet (`zigame style . set toon`)\n");
        },
        .set => {
            const json = session.ops().setArtStyle(arena, .{ .style = invocation.rest()[0] }) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{s}\n", .{json});
                return exit_ok;
            }
            try writeStyleText(arena, json, out);
        },
    }
    return exit_ok;
}

/// A `set_art_style` answer as lines a person reads.
fn writeStyleText(arena: std.mem.Allocator, json: []const u8, out: *Writer) !void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
        try out.print("{s}\n", .{json});
        return;
    };
    const root = parsed.object;
    const previous = root.get("previous").?;
    try out.print("Art style: {s} (was {s}).\n", .{ root.get("label").?.string, if (previous == .string) previous.string else "none" });
    inline for (.{ "surfaces", "outlines", "cameras" }) |what| {
        const counts = root.get(what).?.object;
        try out.print("  {s}: {d} set, {d} added, {d} removed\n", .{ what, counts.get("set").?.integer, counts.get("added").?.integer, counts.get("removed").?.integer });
    }
    inline for (.{ "prefabs", "other_scenes", "material_files" }) |what| {
        const written = root.get(what).?.array.items;
        if (written.len > 0) {
            try out.print("  {s}:", .{what});
            for (written) |path| try out.print(" {s}", .{path.string});
            try out.writeAll("\n");
        }
    }
    if (root.get("checkpoint")) |checkpoint| {
        if (checkpoint == .object) try out.print("  checkpoint {s} ({d} files); `zigame undo` takes it back\n", .{ checkpoint.object.get("commit").?.string, checkpoint.object.get("files").?.integer });
    }
    const hints = root.get("hints").?.object;
    const environment = hints.get("environment").?.string;
    if (environment.len > 0) {
        try out.print("  sky: {s}\n  palette: {s}\n  UI theme: {s}\n  assets: {s}\n", .{ environment, hints.get("palette").?.string, hints.get("ui_theme").?.string, hints.get("assets").?.string });
    }
}

/// `zigame snap`.
pub fn runSnapSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.snap_action.?) {
        .ls => {
            const json = session.ops().getSnapSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setSnapSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Snapping steps saved to project.json.\n");
        },
    }
    return exit_ok;
}

/// `zigame audio`.
pub fn runAudioSettings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    switch (invocation.audio_action.?) {
        .ls => {
            const json = session.ops().getAudioSettings(init.arena.allocator()) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
        },
        .set => {
            session.ops().setAudioSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Audio settings saved to project.json; applied to the stopped mixer.\n");
        },
    }
    return exit_ok;
}

/// `zigame theme <dir> ls|set <preset or {json}>` — the one sheet a game's UI reads.
/// A `set` argument that starts with `{` is a theme object, laid over the
/// current one key by key (`set_theme`'s `theme`).
pub fn runTheme(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.theme_action.?) {
        .ls => {
            const theme = ops.getTheme(arena) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{theme});
        },
        .set => {
            const object = rest[0].len > 0 and rest[0][0] == '{';
            ops.setTheme(if (object) .{ .json = rest[0] } else .{ .preset = rest[0] }) catch |err| return describeOpsError(err, out);
            if (object) {
                try out.writeAll("theme updated (saved project.json)\n");
            } else {
                try out.print("theme set to {s} (saved project.json)\n", .{rest[0]});
            }
        },
        // `fonts` lists; `fonts add <name>...` copies bundled faces in
        // (`set_theme`'s `fonts`; docs/ASSETS.md -> "Bundled fonts").
        .fonts => {
            if (rest.len > 0) {
                if (!std.mem.eql(u8, rest[0], "add") or rest.len < 2) {
                    try out.writeAll("usage: zigame theme <dir> fonts [--json] | fonts add <name>...\n");
                    return exit_failure;
                }
                ops.setTheme(.{ .fonts = rest[1..] }) catch |err| return describeOpsError(err, out);
            }
            const rows = ops.listFonts(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (rows, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"name\":{f},\"kind\":\"{s}\",\"path\":{f},\"look\":{f}}}", .{ std.json.fmt(row.name, .{}), @tagName(row.kind), std.json.fmt(row.path, .{}), std.json.fmt(row.look, .{}) });
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            if (rest.len > 0) {
                for (rest[1..]) |name| {
                    for (rows) |row| {
                        if (std.mem.eql(u8, row.name, name)) try out.print("{s}: {s} (saved project.json, credits.json)\n", .{ name, row.path });
                    }
                }
                return exit_ok;
            }
            for (rows) |row| {
                const where = switch (row.kind) {
                    .engine => "engine",
                    .project => row.path,
                    .bundled => if (row.path.len > 0) row.path else "bundled, copied in when named",
                };
                try out.print("{s:<16}{s}", .{ row.name, where });
                if (row.look.len > 0) try out.print("  -- {s}", .{row.look});
                try out.writeAll("\n");
            }
        },
    }
    return exit_ok;
}

/// `zigame strings <dir> ls|set|rm` — the table a game is translated by.
pub fn runStrings(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.strings_action.?) {
        .ls => {
            const rows = ops.getStrings(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("{");
                for (rows, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{f}:{f}", .{ std.json.fmt(row.key, .{}), std.json.fmt(row.value, .{}) });
                }
                try out.writeAll("}\n");
                return exit_ok;
            }
            for (rows) |row| try out.print("{s:<24}{s}\n", .{ row.key, row.value });
            try out.print("{d} line(s) in strings.json\n", .{rows.len});
        },
        .set => {
            ops.setString(.{ .key = rest[0], .value = rest[1] }) catch |err| return describeOpsError(err, out);
            try out.print("{s} = {s} (saved strings.json)\n", .{ rest[0], rest[1] });
        },
        .rm => {
            ops.setString(.{ .key = rest[0], .remove = true }) catch |err| return describeOpsError(err, out);
            try out.print("{s} removed (saved strings.json)\n", .{rest[0]});
        },
    }
    return exit_ok;
}

/// `zigame input`.
pub fn runInput(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.input_action.?) {
        .ls => {
            const rows = ops.getInputMap(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (rows, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"action\":{f},\"kind\":\"{s}\",", .{ std.json.fmt(row.name, .{}), @tagName(row.kind) });
                    try writeJsonNames(out, "keys", row.keys);
                    try writeJsonNames(out, "negative_keys", row.negative_keys);
                    try writeJsonNames(out, "mouse", row.mouse);
                    try writeJsonNames(out, "buttons", row.buttons);
                    try writeJsonNames(out, "negative_buttons", row.negative_buttons);
                    try writeJsonNames(out, "axes", row.axes);
                    try out.print("\"dead_zone\":{d},\"invert\":{},\"scale\":{d},\"description\":{f}}}", .{
                        row.dead_zone,
                        row.invert,
                        row.scale,
                        std.json.fmt(row.description, .{}),
                    });
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            for (rows) |row| {
                try out.print("{s:<14}{s:<8}", .{ row.name, @tagName(row.kind) });
                try writeNames(out, "", row.keys);
                try writeNames(out, "-", row.negative_keys);
                try writeNames(out, "mouse:", row.mouse);
                try writeNames(out, "pad:", row.buttons);
                try writeNames(out, "pad:-", row.negative_buttons);
                try writeNames(out, "axis:", row.axes);
                if (row.description.len > 0) try out.print("  ({s})", .{row.description});
                try out.writeAll("\n");
            }
            try out.print("{d} action(s) in project.json\n", .{rows.len});
            try out.print("rumble {s}\n", .{if (session.input_map.haptics) "on" else "off (input.haptics)"});
        },
        .set => {
            var request = api.SetInputMapRequest{ .action = rest[0] };
            request.kind = invocation.input_kind;
            request.keys = try splitList(arena, invocation.keys);
            request.negative_keys = try splitList(arena, invocation.negative_keys);
            request.mouse = try splitList(arena, invocation.mouse_buttons);
            request.buttons = try splitList(arena, invocation.pad_buttons);
            request.negative_buttons = try splitList(arena, invocation.negative_pad_buttons);
            request.axes = try splitList(arena, invocation.pad_axes);
            request.dead_zone = invocation.dead_zone;
            if (invocation.invert) request.invert = true;
            if (invocation.scale_given) request.scale = invocation.scale;
            ops.setInputMap(request) catch |err| return describeOpsError(err, out);
            try out.print("{s} rebound (saved project.json)\n", .{rest[0]});
        },
        .rm => {
            ops.setInputMap(.{ .action = rest[0], .remove = true }) catch |err| return describeOpsError(err, out);
            try out.print("{s} removed (saved project.json)\n", .{rest[0]});
        },
        .haptics => {
            const word = rest[0];
            const on = if (std.ascii.eqlIgnoreCase(word, "on") or std.ascii.eqlIgnoreCase(word, "true"))
                true
            else if (std.ascii.eqlIgnoreCase(word, "off") or std.ascii.eqlIgnoreCase(word, "false"))
                false
            else {
                try out.print("zigame: input haptics takes on or off (got \"{s}\")\n", .{word});
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .haptics = on }) catch |err| return describeOpsError(err, out);
            try out.print("rumble is {s} for this project (saved project.json)\n", .{if (on) "on" else "off"});
        },
        .players => {
            const players = std.fmt.parseInt(u8, rest[0], 10) catch {
                try out.print("zigame: input players takes a number from 1 to 8 (got \"{s}\")\n", .{rest[0]});
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .local_players = players }) catch |err| return describeOpsError(err, out);
            try out.print("{d} {s} at this machine (saved project.json)\n", .{ players, if (players == 1) "person plays" else "people play" });
        },
        .join => {
            const word = rest[0];
            var request = api.SetInputMapRequest{ .action = "" };
            if (std.ascii.eqlIgnoreCase(word, "on") or std.ascii.eqlIgnoreCase(word, "true")) {
                request.join_screen = true;
            } else if (std.ascii.eqlIgnoreCase(word, "off") or std.ascii.eqlIgnoreCase(word, "false")) {
                request.join_screen = false;
            } else {
                const seats = std.fmt.parseInt(u8, word, 10) catch 0;
                if (seats < 1 or seats > 8) {
                    try out.print("zigame: input join takes on, off or how many seats it waits for, 1 to 8 (got \"{s}\")\n", .{word});
                    return exit_usage;
                }
                request.join_screen = true;
                request.join_minimum = seats;
            }
            ops.setInputMap(request) catch |err| return describeOpsError(err, out);
            if (request.join_screen.?) {
                try out.print("the join screen is on, waiting for {d} seat(s) before Start plays (saved project.json)\n", .{request.join_minimum orelse session.input_map.join_minimum});
            } else {
                try out.writeAll("the join screen is off: the controllers are dealt (saved project.json)\n");
            }
        },
        .hands => {
            const off = rest.len == 1 and std.ascii.eqlIgnoreCase(rest[0], "off");
            var prefixes: [4][]const u8 = undefined;
            var labels: [4][]const u8 = undefined;
            var labelled: usize = 0;
            const count = if (off) 0 else rest.len;
            for (rest[0..count], 0..) |word, index| {
                const split = std.mem.indexOfScalar(u8, word, '=');
                prefixes[index] = if (split) |at| word[0..at] else word;
                labels[index] = if (split) |at| word[at + 1 ..] else "";
                if (split != null) labelled = index + 1;
            }
            ops.setInputMap(.{ .action = "", .keyboard_hands = prefixes[0..count], .hand_names = labels[0..labelled] }) catch |err| return describeOpsError(err, out);
            if (off) {
                try out.writeAll("the keyboard is whole: one person's (saved project.json)\n");
            } else {
                try out.print("the keyboard is {d} hands, each taking its own seat on the join screen (saved project.json)\n", .{count});
                for (0..session.input_map.hand_count) |hand| {
                    const key = session.input_map.handJoinKey(hand) orelse "no key: name a join action it binds (input join_actions)";
                    try out.print("  {s:<8}{s:<14}joins with {s}\n", .{ session.input_map.handPrefix(hand), session.input_map.handName(hand), key });
                }
            }
        },
        .join_actions => {
            const reset = rest.len == 1 and std.ascii.eqlIgnoreCase(rest[0], "default");
            ops.setInputMap(.{ .action = "", .join_actions = if (reset) &.{} else rest }) catch |err| return describeOpsError(err, out);
            try out.writeAll("these take a seat on the join screen:");
            for (0..session.input_map.joinActionCount()) |index| try out.print(" {s}", .{session.input_map.joinAction(index)});
            try out.writeAll(" (saved project.json)\n");
        },
        .controllers => {
            _ = sdl_keys.discoverGamepads(init.io, 400);
            session.setHaptics(sdl_keys.hapticsDevice());
            defer {
                session.setHaptics(null);
                sdl_keys.closeGamepads();
            }
            const result = ops.controllers(arena, .{}) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{f}\n", .{std.json.fmt(result, .{})});
                return exit_ok;
            }
            if (result.keyboard == 1) {
                try out.print("{d} local player(s); the keyboard and mouse are player 1\n", .{result.local_players});
            } else if (result.keyboard == 0) {
                try out.print("{d} local player(s); the keyboard drives nobody, the mouse player 1\n", .{result.local_players});
            } else {
                try out.print("{d} local player(s); the keyboard is player {d}, the mouse player 1\n", .{ result.local_players, result.keyboard });
            }
            if (result.local_players >= 2) {
                try out.print("join screen: {s}, waiting for {d} seat(s)\n", .{ if (result.join_screen) "on" else "off", result.join_minimum });
            }
            for (result.controllers) |row| {
                try out.print("{d}  {s:<32}", .{ row.number, row.name });
                if (row.player == 0) try out.writeAll("nobody\n") else try out.print("player {d}\n", .{row.player});
            }
            if (result.controllers.len == 0) try out.writeAll("no controllers are plugged in\n");
            for (result.hands) |hand| {
                try out.print("{s:<3}{s:<32}", .{ hand.prefix, hand.name });
                if (hand.player == 0) try out.writeAll("no seat yet\n") else try out.print("player {d}\n", .{hand.player});
            }
        },
    }
    return exit_ok;
}
