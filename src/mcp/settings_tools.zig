//! The MCP tools for the project's settings: theme, window, physics, rendering, metadata, snap,
//! environment, art style, camera bookmarks, tag colours, audio, perf, network, code signing, the
//! debug draw: the handlers `tools.call` dispatches to (`callTool`'s switch), each one op through
//! `ctx.ops` and its answer as the tool result's text. Split out of `tools.zig`, which re-exports
//! the public writers other doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const signing = @import("../package/signing.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeSentence = tool_args.writeSentence;
const writeErrorText = tool_args.writeErrorText;
const layer_names = tool_args.layer_names;
const describeOpsError = tools.describeOpsError;

/// The `get_theme` tool.
pub fn getTheme(ctx: Context, out: *Stringify) CallError!void {
    const theme = ctx.ops.getTheme(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, theme);
}

/// The `get_window_settings` tool.
pub fn getWindowSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getWindowSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `get_physics_settings` tool.
pub fn getPhysicsSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getPhysicsSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `get_rendering_settings` tool.
pub fn getRenderingSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getRenderingSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `set_rendering_settings` tool.
pub fn setRenderingSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_rendering_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setRenderingSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Rendering defaults saved; camera overrides keep priority.", .{});
}

/// The `get_metadata_settings` tool.
pub fn getMetadataSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getMetadataSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `set_metadata_settings` tool.
pub fn setMetadataSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_metadata_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setMetadataSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Game metadata saved for the next launch and package.", .{});
}

/// The `get_snap_settings` tool.
pub fn getSnapSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getSnapSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `set_snap_settings` tool.
pub fn setSnapSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_snap_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setSnapSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Snapping steps saved to project.json; the editor's gizmo uses them now.", .{});
}

/// The `get_environment` tool.
pub fn getEnvironment(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getEnvironment(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The tool's arguments ARE the request (`preset`, `environment`, `weather`), handed to
/// the op as one object; the op refuses an empty one.
pub fn setEnvironment(ctx: Context, args: Args, out: *Stringify) CallError!void {
    if (args.get("preset") == null and args.get("environment") == null and args.get("weather") == null) {
        return args.fail("set_environment needs a preset (noon, sunset, night), an environment object and/or a weather object", .{});
    }
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.beginObject() catch return error.OutOfMemory;
    if (args.get("preset")) |preset| {
        json.objectField("preset") catch return error.OutOfMemory;
        json.write(preset) catch return error.OutOfMemory;
    }
    if (args.get("environment")) |fields| {
        json.objectField("environment") catch return error.OutOfMemory;
        json.write(fields) catch return error.OutOfMemory;
    }
    if (args.get("weather")) |weather| {
        json.objectField("weather") catch return error.OutOfMemory;
        json.write(weather) catch return error.OutOfMemory;
    }
    json.endObject() catch return error.OutOfMemory;
    ctx.ops.setEnvironment(writer.written()) catch |err| return writeOpsError(out, err);
    if (args.get("weather") != null) {
        const told = ctx.ops.getEnvironment(ctx.arena) catch |err| return writeOpsError(out, err);
        const scene = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, told, .{}) catch return error.OutOfMemory;
        if (scene.object.get("environment").? == .null) {
            return writeSentence(ctx, out, "The weather is set, but the scene has no Environment, and nothing of it is drawn without one: set_environment with a preset (noon) gives the scene a sky.", .{});
        }
    }
    try writeSentence(ctx, out, "Environment updated; take a screenshot to see it, and checkpoint to keep it.", .{});
}

/// What a lean `get_art_style` says reads the rest.
pub const art_style_detail_line = "detail: true answers what each style writes (Material, Outline, PostProcess, Sprite) and its hints: sky, palette, UI theme, assets. set_art_style applies one and answers its hints.";

/// `get_art_style`: a lean answer (fox run 5 read 10,322 characters of every style's settings to name three
/// looks) — the style the project wears and every style's `name`, `label` and
/// one-line `summary`. `detail: true` answers the op's whole description: the
/// values each style writes and its hints.
pub fn getArtStyle(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const detail = (try args.optionalBool("detail")) orelse false;
    const whole = ctx.ops.getArtStyle(ctx.arena) catch |err| return writeOpsError(out, err);
    if (detail) return writeTextResult(out, whole);
    // The op's own description, read back: one source for both answers.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, whole, .{}) catch return writeTextResult(out, whole);
    if (parsed != .object) return writeTextResult(out, whole);
    const styles = parsed.object.get("styles") orelse return writeTextResult(out, whole);
    if (styles != .array) return writeTextResult(out, whole);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("style");
    try json.write(parsed.object.get("style") orelse std.json.Value.null);
    try json.objectField("styles");
    try json.beginArray();
    for (styles.array.items) |entry| {
        if (entry != .object) continue;
        try json.beginObject();
        inline for (.{ "name", "label", "summary" }) |key| {
            try json.objectField(key);
            try json.write(entry.object.get(key) orelse std.json.Value.null);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("next");
    try json.write(art_style_detail_line);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `set_art_style`: the whole game in one style, one checkpoint; the answer
/// is what changed, as the op writes it.
pub fn setArtStyle(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const style = try args.requiredString("style");
    const json = ctx.ops.setArtStyle(ctx.arena, .{ .style = style }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `list_camera_bookmarks` tool.
pub fn listCameraBookmarks(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.listCameraBookmarks(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The tool's arguments ARE the bookmark (`slot`, `name`, `position`, …), so
/// they are handed to the op as one object.
pub fn setCameraBookmark(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const map = args.map orelse return args.fail("set_camera_bookmark needs at least a slot", .{});
    if (map.get("slot") == null) return args.fail("missing required argument \"slot\"", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(std.json.Value{ .object = map }) catch return error.OutOfMemory;
    ctx.ops.setCameraBookmark(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Camera view saved to project.json; Ctrl+<slot> in the editor recalls it.", .{});
}

/// The `delete_camera_bookmark` tool.
pub fn deleteCameraBookmark(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const key = try args.requiredString("bookmark");
    ctx.ops.deleteCameraBookmark(key) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Camera view {s} removed.", .{key});
}

/// `[{"tag":"coin","color":"yellow","hex":"#e8c86d","saved":true,"entities":10}, …]`
pub fn listTagColors(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.listTagColors(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.write(rows) catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `set_tag_color` tool.
pub fn setTagColor(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const tag = try args.requiredString("tag");
    const color = try args.optionalString("color");
    ctx.ops.setTagColor(.{ .tag = tag, .color = color }) catch |err| return writeOpsError(out, err);
    const automatic = color == null or @import("../project/tag_colors.zig").meansAutomatic(color.?);
    if (automatic) return writeSentence(ctx, out, "Tag \"{s}\" is back to its automatic colour.", .{tag});
    try writeSentence(ctx, out, "Tag \"{s}\" is {s} in the scene tree (project.json editor.tag_colors).", .{ tag, color.? });
}

/// The `get_audio_settings` tool.
pub fn getAudioSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getAudioSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `set_window_settings` tool.
pub fn setWindowSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("window") orelse return args.fail("set_window_settings needs a window object", .{});
    if (value != .object) return args.fail("argument \"window\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setWindowSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Window settings saved; apply on the next run.", .{});
}

/// The `set_physics_settings` tool.
pub fn setPhysicsSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_physics_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setPhysicsSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Physics settings saved and applied to the stopped preview.", .{});
}

/// The `set_audio_settings` tool.
pub fn setAudioSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_audio_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setAudioSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Audio settings saved and applied to the stopped preview.", .{});
}

/// The `set_theme` tool.
pub fn setTheme(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const preset = try args.optionalString("preset");
    // The overrides arrive as an object; the op takes them as the bytes of one,
    // so they are re-serialised here rather than modelled field by field.
    var overrides: ?[]const u8 = null;
    if (args.get("theme")) |value| {
        switch (value) {
            .object => {
                var text: std.Io.Writer.Allocating = .init(ctx.arena);
                var json: Stringify = .{ .writer = &text.writer, .options = .{} };
                json.write(value) catch return error.OutOfMemory;
                overrides = text.written();
            },
            .null => {},
            else => return args.fail("argument \"theme\" must be an object", .{}),
        }
    }
    const fonts = (try args.optionalStringArray("fonts")) orelse &.{};
    if (preset == null and overrides == null and fonts.len == 0) {
        return args.fail("set_theme needs a preset, a theme object, fonts, or several", .{});
    }
    // Which bundled faces were not in the project before, to say which came in.
    const before = ctx.ops.listFonts(ctx.arena) catch |err| return writeOpsError(out, err);
    ctx.ops.setTheme(.{ .preset = preset, .json = overrides, .fonts = fonts }) catch |err| return writeOpsError(out, err);
    const after = ctx.ops.listFonts(ctx.arena) catch |err| return writeOpsError(out, err);
    var copied: std.Io.Writer.Allocating = .init(ctx.arena);
    for (after) |row| {
        if (row.kind != .bundled or row.path.len == 0) continue;
        const was_missing = for (before) |old| {
            if (std.mem.eql(u8, old.name, row.name)) break old.path.len == 0;
        } else true;
        if (!was_missing) continue;
        copied.writer.print(" {s} came into the project ({s}, with its OFL.txt and a credit).", .{ row.name, row.path }) catch return error.OutOfMemory;
    }
    const what = if (preset == null and overrides == null) "The fonts are in." else "The theme is written.";
    try writeSentence(ctx, out, "{s}{s}", .{ what, copied.written() });
}

/// The `list_fonts` tool: every face a theme, a style, a Text or a Label can
/// name, with what each looks like and whether the project has its file.
pub fn listFonts(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.listFonts(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("fonts") catch return error.OutOfMemory;
    json.beginArray() catch return error.OutOfMemory;
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("name") catch return error.OutOfMemory;
        json.write(row.name) catch return error.OutOfMemory;
        json.objectField("kind") catch return error.OutOfMemory;
        json.write(@tagName(row.kind)) catch return error.OutOfMemory;
        if (row.path.len > 0) {
            json.objectField("path") catch return error.OutOfMemory;
            json.write(row.path) catch return error.OutOfMemory;
        }
        if (row.look.len > 0) {
            json.objectField("look") catch return error.OutOfMemory;
            json.write(row.look) catch return error.OutOfMemory;
        }
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    json.objectField("note") catch return error.OutOfMemory;
    json.write("Name any of these as a theme's or a style's font, or a Text's or Label's. A bundled face with no path comes into the project when set_theme names it (or set_theme {\"fonts\":[name]}).") catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `get_perf_settings` tool.
pub fn getPerfSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getPerfSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `get_net_settings` tool.
pub fn getNetSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getNetSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `set_net_settings` tool.
pub fn setNetSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_net_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setNetSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Network settings saved to project.json; the next match plays them.", .{});
}

/// The `set_perf_settings` tool.
pub fn setPerfSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_perf_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &writer.writer };
    json.write(value) catch return error.OutOfMemory;
    ctx.ops.setPerfSettings(writer.written()) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Budgets saved to project.json; the performance panel uses them at once.", .{});
}

/// `get_signing`: whether signing is set up on this machine (read-only;
/// `set_signing` writes it).
pub fn getSigning(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getSigning(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `set_signing`: the agent's door to the person's own signing setup (D27 as
/// a person amended it on 2026-09-27). The tool has
/// `requires_user_interaction`, so every call reaches the person as a card
/// showing this patch before it runs; and over MCP it never names a program
/// for signing to run (`signing.agentProblem`) — only a `/set_signing` the
/// person typed may. The answer is the new status, so the agent reads back
/// what a build would do.
pub fn setSigning(ctx: Context, args: Args, out: *Stringify) CallError!void {
    if (args.map) |map| {
        var keys = map.iterator();
        while (keys.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.eql(u8, key, "windows") and !std.mem.eql(u8, key, "macos")) return args.fail("set_signing takes windows and macos objects, not \"{s}\"", .{key});
        }
    }
    var patch: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &patch.writer };
    try json.beginObject();
    var named: usize = 0;
    for ([_][]const u8{ "windows", "macos" }) |platform| {
        const value = args.get(platform) orelse continue;
        if (value != .object and value != .null) return args.fail("argument \"{s}\" must be an object (null removes that platform's signing)", .{platform});
        try json.objectField(platform);
        try json.write(value);
        named += 1;
    }
    try json.endObject();
    if (named == 0) return args.fail("set_signing needs a windows and/or macos object", .{});
    if (!ctx.person) {
        if (try signing.agentProblem(ctx.arena, patch.written())) |problem| {
            try writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "Refused: {s}: {s}.", .{ problem.field, problem.message }));
            return;
        }
    }
    ctx.ops.setSigning(patch.written()) catch |err| {
        const why: []const u8 = switch (err) {
            error.InvalidField => "InvalidField: the setup breaks a signing rule -- a thumbprint is 40 hex digits; a .pfx is an absolute path outside every project, with the NAME of the environment variable that holds its password; a macOS identity is required; a password is never accepted. The last `set_signing:` line in logs names the field.",
            error.InvalidJson => "InvalidJson: windows and macos must be objects of string fields (null resets a field or removes a platform)",
            else => describeOpsError(err),
        };
        try writeErrorText(out, why);
        return;
    };
    const status = ctx.ops.getSigning(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Saved to this machine's signing setup (the person's own file, never the project, so there is nothing to checkpoint). test_signing signs a scratch program with it next. Now:\n{s}", .{status});
}

/// `test_signing`: a scratch program signed with the person's setup and
/// verified (`package/signing_check.zig`); asks the person first.
pub fn testSigning(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.testSigning(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `check_engine_update`: the editor's version check, as the person set it
/// (read-only; it fetches only when the daily check is on and due).
pub fn checkEngineUpdate(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.checkEngineUpdate(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `apply_engine_update`: Update and restart, after the person's yes on the
/// card (`requires_user_interaction`).
pub fn applyEngineUpdate(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.applyEngineUpdate(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `rollback_engine_update`: Go back, after the person's yes on the card.
pub fn rollbackEngineUpdate(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.rollbackEngineUpdate(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `set_update_channel`: which releases are offered, after the person's yes
/// on the card (`requires_user_interaction`, every time).
pub fn setUpdateChannel(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const json = ctx.ops.setUpdateChannel(ctx.arena, try args.requiredString("channel")) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `list_engines`: the zigame versions on this machine and the one the
/// project names (read-only; it asks nobody).
pub fn listEngines(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.listEngines(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `fetch_engine`: a zigame version's download, after the person's yes on the
/// card (`requires_user_interaction`, every time).
pub fn fetchEngine(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const json = ctx.ops.fetchEngine(ctx.arena, try args.requiredString("version")) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `keep_engine`: the project's engine copied into the project, after the
/// person's yes on the card (it takes the engine's whole size).
pub fn keepEngine(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.keepEngine(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `upgrade_project`: an upgrade tried on a copy, played again, taken or
/// left, after the person's yes on the card. Answers at once.
pub fn upgradeProject(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const word = try args.optionalString("action") orelse "start";
    const action = std.meta.stringToEnum(api.UpgradeAction, word) orelse return args.fail("action must be start, again, take or leave, not {s}", .{word});
    if (action == .report) return args.fail("upgrade_report says what the try found", .{});
    const json = ctx.ops.upgradeProject(ctx.arena, .{ .action = action, .to = try args.optionalString("to") }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `upgrade_report`: what the try found, or how far it is (read-only).
pub fn upgradeReport(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const detail = try args.optionalBool("detail") orelse false;
    const json = ctx.ops.upgradeProject(ctx.arena, .{ .action = .report, .detail = detail }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `get_behaviour`: where zigame does something else than an older one did, and
/// which way the project has it (read-only).
pub fn getBehaviour(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.behaviour(ctx.arena, .{}) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `set_behaviour`: one of them, or all, turned on or off for the project.
pub fn setBehaviour(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const on = try args.optionalBool("on") orelse true;
    const json = ctx.ops.behaviour(ctx.arena, .{ .turn = name, .on = on }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `{"on":["colliders"],"view":"none","layers":[{"name":"colliders","label":"Colliders","on":true,"draws":"…"}, …],"views":["overdraw", …]}`
pub fn getDebugDraw(ctx: Context, out: *Stringify) CallError!void {
    const current = ctx.ops.getDebugDraw() catch |err| return writeOpsError(out, err);
    const view = ctx.ops.debugView(null) catch |err| return writeOpsError(out, err);
    try writeDebugDraw(ctx, out, current, view);
}

/// All on one line: every layer says what it draws, and with a line for each
/// key the answer passes what a lean one may take (`answer_budget.ceiling`).
fn writeDebugDraw(ctx: Context, out: *Stringify, current: api.DebugDraw, view: api.DebugView) CallError!void {
    const toggles = @import("../debug_draw/toggles.zig");
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer };
    try json.beginObject();
    try json.objectField("on");
    try json.beginArray();
    for (std.meta.tags(toggles.Layer)) |layer| {
        if (current.get(layer)) try json.write(@tagName(layer));
    }
    try json.endArray();
    try json.objectField("view");
    try json.write(@tagName(view));
    try json.objectField("layers");
    try json.beginArray();
    for (std.meta.tags(toggles.Layer)) |layer| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(@tagName(layer));
        try json.objectField("label");
        try json.write(layer.label());
        try json.objectField("on");
        try json.write(current.get(layer));
        try json.objectField("draws");
        try json.write(layer.description());
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("views");
    try json.beginArray();
    // Their names alone: the tools' own words say what each shows.
    for (api.DebugView.all) |each| try json.write(@tagName(each));
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, text.written());
}

/// The `view` argument: a view's name, or null when there is none.
pub fn viewNamed(args: Args) CallError!?api.DebugView {
    const name = try args.optionalString("view") orelse return null;
    return api.DebugView.parse(name) orelse args.fail("unknown view \"{s}\": use " ++ @import("../debug_draw/views.zig").names, .{name});
}

/// `show`, `hide` and `only` are lists of layer names (`all` is every one);
/// `view` is one view's name, or `none`.
pub fn setDebugDraw(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var request: api.DebugDrawRequest = .{};
    if (try args.optionalStringArray("only")) |names| request.only = try layerList(args, "only", names);
    if (try args.optionalStringArray("show")) |names| request.show = try layerList(args, "show", names);
    if (try args.optionalStringArray("hide")) |names| request.hide = try layerList(args, "hide", names);
    const change = try viewNamed(args);
    const now = ctx.ops.setDebugDraw(request) catch |err| return writeOpsError(out, err);
    const view = ctx.ops.debugView(change) catch |err| return writeOpsError(out, err);
    try writeDebugDraw(ctx, out, now, view);
}

fn layerList(args: Args, key: []const u8, names: []const []const u8) CallError!api.DebugDraw {
    var result: api.DebugDraw = .{};
    for (names) |name| {
        var bad: []const u8 = "";
        const one = api.DebugDraw.parse(name, &bad) catch
            return args.fail("{s}: unknown debug-draw layer \"{s}\" (" ++ layer_names ++ " or all)", .{ key, bad });
        result = result.with(one);
    }
    return result;
}

/// The `set_agent_model` tool: the person said yes before this runs (the
/// approval card). Answers the choice as it stands, in one sentence.
pub fn setAgentModel(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.AgentModelRequest = .{
        .provider = try args.optionalString("provider"),
        .model = try args.optionalString("model"),
        .effort = try args.optionalString("effort"),
    };
    const choice = ctx.ops.setAgentModel(ctx.arena, request) catch |err| switch (err) {
        error.InvalidField => return writeErrorText(out, "Not a model or effort a CLI takes: letters, digits and . _ - : / [ ] only, not starting with -; effort is one lowercase word."),
        else => return writeOpsError(out, err),
    };
    try writeSentence(ctx, out, "{s} starts with model {s}, effort {s}.", .{
        choice.provider,
        choice.model orelse "default (the CLI's own)",
        choice.effort orelse "default (the CLI's own)",
    });
}
