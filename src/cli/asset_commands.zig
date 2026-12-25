//! The `zigame` subcommands for `zigame asset add|fetch|credit|ls|rm|render|borrow`: bringing files and
//! kits in, credits, the asset list, a model drawn by the engine from named views, and one that plays
//! another's clips. Split out of
//! `commands.zig`, whose `execute` dispatches here; each
//! command opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const asset_path = @import("../assets/asset_path.zig");
const ops_mod = @import("../ops/ops.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const headless = @import("../gpu/headless.zig");
const asset_render_ops = @import("../ops/asset_render_ops.zig");
const clip_ops = @import("../ops/clip_ops.zig");
const shell_word = @import("../util/shell_word.zig");

const Session = ops_mod.Session;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openSession = command_session.openSession;
const openLoaded = command_session.openLoaded;
const describeOpsError = command_session.describeOpsError;

/// `zigame asset`.
pub fn runAsset(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    return switch (invocation.asset_action.?) {
        .add => runAssetAdd(init, invocation, out),
        .ls => runAssetList(init, invocation, out),
        .rm => runAssetRemove(init, invocation, out),
        .fetch => runAssetFetch(init, invocation, out),
        .credit => runAssetCredit(init, invocation, out),
        .render => runAssetRender(init, invocation, out),
        .borrow => runAssetBorrow(init, invocation, out),
    };
}

/// `zigame asset <dir> borrow <model> [<from>]`: one model plays another's
/// clips (docs/RENDERING.md → "Clips from another model").
fn runAssetBorrow(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const rest = invocation.rest();
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    var report = session.ops().borrowClips(init.gpa, .{
        .model = rest[0],
        .from = if (rest.len > 1) rest[1] else "",
        .clips_json = invocation.clips orelse "",
        .bones_json = invocation.bones orelse "",
        .turns_json = invocation.turns orelse "",
        .stride = invocation.stride,
        .feet = invocation.feet,
        .hands = invocation.hands,
        .remove = invocation.remove,
        .detail = invocation.detail,
    }) catch |err| return describeOpsError(err, out);
    defer report.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try clip_ops.writeJson(&json, &report);
        try out.writeByte('\n');
    } else if (!report.ok) try out.print("zigame: {s}\n", .{report.refused}) else try clip_ops.writeText(out, &report, invocation.detail);
    return if (report.ok) exit_ok else exit_failure;
}

/// The credit flags (`--license`, `--author`, `--source`, `--title`,
/// `--attribution`) as the ops' credit.
fn creditOf(invocation: Invocation) api.AssetCredit {
    return .{
        .title = invocation.title orelse "",
        .author = invocation.author orelse "",
        .source = invocation.source orelse "",
        .license = invocation.license orelse "",
        .attribution = invocation.attribution orelse "",
    };
}

/// Whether `asset add` is a kit import: several sources, a folder, a `.zip`,
/// or a kit's own flag.
fn isKitImport(invocation: Invocation) bool {
    const sources = invocation.rest();
    if (sources.len != 1) return true;
    if (invocation.into != null or invocation.kinds != null or invocation.within != null) return true;
    if (std.ascii.endsWithIgnoreCase(sources[0], ".zip")) return true;
    var dir = std.Io.Dir.cwd().openDir(@import("../util/blocking_io.zig").io(), sources[0], .{}) catch return false;
    dir.close(@import("../util/blocking_io.zig").io());
    return true;
}

fn runAssetAdd(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    if (invocation.kind != null and invocation.asset_kind == null) {
        try out.print("zigame: --kind must be texture, model, sound, font or hdri (got \"{s}\")\n", .{invocation.kind.?});
        return exit_usage;
    }
    if (isKitImport(invocation)) {
        if (invocation.at_position != null or invocation.onto != null or invocation.kind != null) {
            try out.writeAll("zigame: --at, --onto and --kind are for one file; a kit (several files, a folder or a .zip) is only copied in\n");
            return exit_usage;
        }
        const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
        defer session.deinit();
        var result = session.ops().importAssets(init.arena.allocator(), .{
            .sources = invocation.rest(),
            .into = invocation.into orelse "",
            .kinds = invocation.kinds orelse "",
            .within = invocation.within orelse "",
            .fit_height = invocation.fit_height,
            .credit = creditOf(invocation),
        }) catch |err| return describeOpsError(err, out);
        defer result.deinit();
        return printImportAssets(&result, invocation.json, out);
    }
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const result = session.ops().importAsset(arena, .{
        .source_path = invocation.rest()[0],
        .kind = invocation.asset_kind orelse .auto,
        .place = invocation.at_position,
        .target = invocation.onto,
        .fit_height = invocation.fit_height,
        .credit = creditOf(invocation),
    }) catch |err| return describeOpsError(err, out);
    defer Session.freeImportResult(arena, result);

    if (invocation.json) {
        try out.print("{{\"path\":{f},\"kind\":\"{s}\",\"deduplicated\":{},", .{
            std.json.fmt(result.asset_path, .{}),
            @tagName(result.kind),
            result.deduplicated,
        });
        if (result.entity) |entity| {
            try out.print("\"entity\":{d},\"name\":{f},", .{ entity, std.json.fmt(result.entity_name, .{}) });
        }
        try out.writeAll("\"warnings\":[");
        for (result.warnings, 0..) |line, index| {
            if (index > 0) try out.writeByte(',');
            try out.print("{f}", .{std.json.fmt(line, .{})});
        }
        try out.writeAll("]}\n");
        return exit_ok;
    }
    if (result.deduplicated) {
        try out.print("{s} (already in the project; nothing copied)\n", .{result.asset_path});
    } else {
        try out.print("{s}\n", .{result.asset_path});
    }
    if (result.entity) |entity| try out.print("  {s} (entity {d})\n", .{ result.entity_name, entity });
    if (result.size) |size| try out.print("  {d:.2} x {d:.2} x {d:.2} m as it loads\n", .{ size[0], size[1], size[2] });
    for (result.warnings) |line| try out.print("  note: {s}\n", .{line});
    return exit_ok;
}

/// `zigame asset <dir> fetch <url>`: the person's own command, so nothing
/// asks — typing it is the yes (docs/PRIVACY.md).
fn runAssetFetch(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    if (invocation.at_position != null or invocation.onto != null) {
        try out.writeAll("zigame: --at and --onto are `asset add`'s; a fetch only copies in\n");
        return exit_usage;
    }
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    var result = session.ops().fetchAsset(init.arena.allocator(), .{
        .url = invocation.rest()[0],
        .into = invocation.into orelse "",
        .kinds = invocation.kinds orelse "",
        .within = invocation.within orelse "",
        .fit_height = invocation.fit_height,
        .credit = creditOf(invocation),
    }) catch |err| return describeOpsError(err, out);
    defer result.deinit();
    return printImportAssets(&result, invocation.json, out);
}

/// What a kit import or a fetch did: a line per file, then what was left
/// behind and why, then the notes; `--json` prints the tool's answer.
fn printImportAssets(result: *const api.ImportAssetsResult, json: bool, out: *Writer) !u8 {
    if (result.refused.len > 0) {
        if (json) {
            try out.print("{{\"refused\":{f}}}\n", .{std.json.fmt(result.refused, .{})});
        } else {
            try out.print("zigame: nothing was imported: {s}\n", .{result.refused});
        }
        return exit_failure;
    }
    if (json) {
        try out.print("{f}\n", .{std.json.fmt(.{
            .url = result.url,
            .downloaded = result.downloaded,
            .folders = result.folders,
            .files = result.files,
            .skipped = result.skipped,
            .credited = result.credited,
            .warnings = result.warnings,
        }, .{})});
        return exit_ok;
    }
    if (result.url.len > 0) try out.print("downloaded {s} ({d} bytes)\n", .{ result.url, result.downloaded });
    var written: usize = 0;
    for (result.files) |file| {
        if (!file.deduplicated) written += 1;
        try out.print("  {s:<8} {d:>9}  {s}", .{ @tagName(file.kind), file.bytes, file.path });
        if (file.size) |size| try out.print("  {d:.2} x {d:.2} x {d:.2} m", .{ size[0], size[1], size[2] });
        if (file.deduplicated) try out.writeAll("  (already in the project)");
        if (file.dependency) try out.writeAll("  (a model's own file)");
        try out.writeByte('\n');
    }
    for (result.skipped) |item| try out.print("  skipped {s}: {s}\n", .{ item.name, item.reason });
    for (result.warnings) |line| try out.print("  note: {s}\n", .{line});
    for (result.credited) |path| try out.print("  credited {s} in credits.json\n", .{path});
    try out.print("{d} file(s) written, {d} already in the project, {d} skipped\n", .{ written, result.files.len - written, result.skipped.len });
    return exit_ok;
}

/// `zigame asset <dir> credit <path> [--license …] | --remove | --refresh`.
fn runAssetCredit(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const rest = invocation.rest();
    if (rest.len == 0 and !invocation.refresh) {
        try out.writeAll("zigame: `asset credit` needs a path (or --refresh to write CREDITS.md again)\n");
        return exit_usage;
    }
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const path = if (rest.len > 0) rest[0] else "";
    session.ops().creditAsset(.{
        .path = path,
        .credit = creditOf(invocation),
        .remove = invocation.remove,
        .refresh = invocation.refresh,
    }) catch |err| return describeOpsError(err, out);
    if (invocation.refresh) {
        try out.writeAll("wrote CREDITS.md from credits.json\n");
    } else if (invocation.remove) {
        try out.print("forgot the credit for {s}\n", .{path});
    } else {
        try out.print("credited {s} (credits.json, CREDITS.md)\n", .{path});
    }
    return exit_ok;
}

fn runAssetList(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const list = session.ops().listAssets(arena) catch |err| return describeOpsError(err, out);
    defer Session.freeAssetSummaries(arena, list);

    if (invocation.json) {
        try out.writeAll("[");
        for (list, 0..) |summary, index| {
            if (index > 0) try out.writeByte(',');
            try out.print("{{\"path\":{f},\"kind\":\"{s}\",\"bytes\":{d},\"used_by\":{d},\"may_be_used\":{},\"used_in\":{f},\"settings\":{},\"made\":{},\"license\":{f},\"author\":{f},\"source\":{f}}}", .{
                std.json.fmt(summary.path, .{}),
                @tagName(summary.kind),
                summary.bytes,
                summary.used_by,
                summary.may_be_used,
                std.json.fmt(summary.used_in, .{}),
                summary.has_settings,
                summary.made,
                std.json.fmt(summary.license, .{}),
                std.json.fmt(summary.author, .{}),
                std.json.fmt(summary.source, .{}),
            });
        }
        try out.writeAll("]\n");
        return exit_ok;
    }
    if (list.len == 0) {
        try out.print("no assets in {s}/assets yet (`zigame asset {f} add <file>` brings one in)\n", .{ invocation.dir.?, shell_word.of(invocation.dir.?) });
        return exit_ok;
    }
    var unused: u32 = 0;
    var perhaps: u32 = 0;
    for (list) |summary| {
        if (summary.used_by == 0) unused += 1;
        if (summary.may_be_used) perhaps += 1;
        try out.print("  {s:<8} {d:>9}  ", .{ @tagName(summary.kind), summary.bytes });
        if (summary.may_be_used) try out.writeAll("may be used") else try out.print("used by {d}", .{summary.used_by});
        try out.print("{s}{s}  {s}{s}{s}{s}{s}\n", .{
            if (summary.has_settings) " +settings" else "",
            if (summary.made) " +made" else "",
            summary.path,
            if (summary.license.len > 0) "  " else "",
            summary.license,
            if (summary.used_in.len > 0) "  in " else "",
            summary.used_in,
        });
    }
    try out.print("{d} asset(s), {d} unused\n", .{ list.len, unused });
    if (perhaps > 0) try out.print("{d} may be used: a name that is put together fits them, or a text has theirs\n", .{perhaps});
    return exit_ok;
}

fn runAssetRemove(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const path = invocation.rest()[0];
    const arena = init.arena.allocator();
    session.ops().removeAsset(.{ .path = path, .force = invocation.force }) catch |err| switch (err) {
        // The one refusal worth a sentence rather than an error name: it is
        // the whole reason the command has a `--force`.
        error.InvalidField => {
            var buffer: [asset_path.max_path_len]u8 = undefined;
            const canonical = asset_path.normalize(&buffer, path) orelse return describeOpsError(err, out);
            const list = session.ops().listAssets(arena) catch |list_err| return describeOpsError(list_err, out);
            for (list) |summary| if (std.mem.eql(u8, summary.path, canonical)) {
                try out.print("zigame: {s} {s} used (see {s}); pass --force to delete it anyway\n", .{ path, if (summary.may_be_used) "may be" else "is still", summary.used_in });
                return exit_failure;
            };
            return describeOpsError(err, out);
        },
        else => return describeOpsError(err, out),
    };
    try out.print("deleted {s}\n", .{path});
    return exit_ok;
}

/// `zigame remove-file <dir> <path>` (docs/PROJECT_FORMAT.md → "Removing a
/// file"): exit 1 with its users when something names it, one `edit:` checkpoint
/// when it is gone.
pub fn runRemoveFile(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    var removed = session.ops().removeFile(arena, .{ .path = invocation.rest()[0] }) catch |err| return describeOpsError(err, out);
    defer removed.deinit();
    const gone = removed.refused.len == 0;
    const commit = if (!gone) "" else if (session.ops().checkpoint(arena, .{
        .summary = try std.fmt.allocPrint(arena, "Removed {s}", .{removed.path}),
        .kind = .direct_edit,
    })) |done| done.commit else |err| return describeOpsError(err, out);
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.write(.{ .removed = gone, .path = removed.path, .refused = removed.refused, .users = removed.users, .with = removed.with, .bytes = removed.bytes, .commit = commit });
    } else try removed.say(out);
    try out.writeByte('\n');
    return if (gone) exit_ok else exit_failure;
}

/// `zigame asset <dir> render assets/x.glb[#Node]` (docs/ASSETS.md → "The
/// engine's own views"): the `render_asset` op with a headless renderer, the
/// one `zigame screenshot` uses. With no GPU the op still answers the file's
/// numbers and says nothing was drawn (exit 1).
fn runAssetRender(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    var views: std.ArrayList([]const u8) = .empty;
    if (invocation.views) |list| {
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len > 0) try views.append(arena, trimmed);
        }
    }
    const inspect_only = views.items.len == 1 and std.mem.eql(u8, views.items[0], asset_render_ops.no_view);
    var renderer: ?headless.SessionRenderer = if (inspect_only) null else headless.SessionRenderer.init(init.gpa, session.project.root) catch null;
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| session.setRenderer(live.renderer());

    var answer = session.ops().renderAsset(arena, .{
        .file = invocation.rest()[0],
        .views = views.items,
        .turntable_frames = invocation.frames orelse 8,
        .width = invocation.width orelse 512,
        .height = invocation.height orelse 512,
        .out_dir = invocation.out orelse "",
        .body = invocation.with_body,
        .clip = invocation.clip orelse "",
    }) catch |err| return describeOpsError(err, out);
    defer answer.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try asset_render_ops.writeJson(&json, &answer, .every);
        try out.writeByte('\n');
        return if (answer.ok) exit_ok else exit_failure;
    }
    try out.print("{s}: {d:.3} x {d:.3} x {d:.3} m, {d} triangles, {d} vertices, {d} material{s}", .{
        answer.file,      answer.size[0],  answer.size[1],       answer.size[2],
        answer.triangles, answer.vertices, answer.materials.len, if (answer.materials.len == 1) "" else "s",
    });
    if (answer.skins.len > 0) try out.print(", {d} skin{s} ({d} joints)", .{ answer.skins.len, if (answer.skins.len == 1) "" else "s", answer.skins[0].joints });
    if (answer.morphs.len > 0) try out.print(", morph targets on {d} primitive{s}", .{ answer.morphs.len, if (answer.morphs.len == 1) "" else "s" });
    try out.writeByte('\n');
    if (answer.nodes.len > 0) {
        try out.writeAll("nodes: ");
        for (answer.nodes, 0..) |node, index| {
            if (index > 0) try out.writeAll(", ");
            try out.writeAll(node);
        }
        try out.writeByte('\n');
    }
    if (answer.animations.len > 0) {
        try out.writeAll("clips: ");
        for (answer.animations, 0..) |clip, index| {
            if (index > 0) try out.writeAll(", ");
            try out.writeAll(clip);
        }
        try out.writeByte('\n');
    }
    if (answer.variants.len > 0) {
        try out.writeAll("variants: ");
        for (answer.variants, 0..) |variant, index| {
            if (index > 0) try out.writeAll(", ");
            try out.writeAll(variant);
        }
        try out.writeByte('\n');
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    if (answer.clip) |*clip| try clip.writeText(out);
    for (answer.paths) |path| try out.print("{s}\n", .{path});
    if (answer.sheet.len > 0) {
        try out.print("sheet: {s} ({d} pictures, {d} ms)\n", .{ answer.sheet, answer.paths.len, answer.milliseconds });
    }
    return exit_ok;
}
