//! Fuzz target: `project.json` (`project/manifest.zig`) — the first file every
//! command reads, and every reader of it: the manifest, `zigame check`'s
//! diagnosis (which must agree with it), the input map, the theme and the
//! editor block. What loads is re-encoded and read again. Keys it had by
//! another name (`project/old_keys.zig`; made up, nothing real is renamed) are
//! rewritten once and for all, and turning one behaviour (`behaviour.zig`)
//! moves no other.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const manifest = @import("../../project/manifest.zig");
const behaviour = @import("../../project/behaviour.zig");
const old_keys = @import("../../project/old_keys.zig");
const json_rewrite = @import("../../util/json_rewrite.zig");
const action_map = @import("../../runtime/action_map.zig");
const theme = @import("../../ui/theme.zig");
const editor_settings = @import("../../project/editor_settings.zig");
const tag_colors = @import("../../project/tag_colors.zig");
const touch_layout = @import("../../project/touch_layout.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `project.json` (`project/manifest.zig`): the first file every command reads.
pub const target = Target{
    .name = "project_json",
    .format = .json,
    .run = runProjectJson,
    .dictionary = &.{ "name", "version", "author", "icon", "start_scene", "physics", "gravity", "collision", "window", "audio", "rendering", "perf", "publish", "input", "theme", "editor", "seed", "fonts", "agent", "width", "height", "fullscreen", "vsync", "budget_ms", "post_process", "buses", "actions", "keys", "targets", "tag_colors", "snap", "cameras", "web", "touch", "stick", "buttons", "top", "label", "action", "engine", "behaviour", "as", "strict_save_keys", "keep_new_variables", "1.0.0", "1.1.0-rc.1", "default_scene", "first_scene", "opening_scene", "screen", "breadth", "wide", "projection", "kind" },
};

/// Names its keys never had: two before the same one, a block's and a key's in
/// it, and a key's of each entry of a list.
const renames = [_]old_keys.OldKey{
    .{ .path = "first_scene", .now = "default_scene", .since = "1.2.0" },
    .{ .path = "opening_scene", .now = "default_scene", .since = "1.1.0" },
    .{ .path = "screen", .now = "window", .since = "1.2.0" },
    .{ .path = "window.breadth", .now = "width", .since = "1.2.0" },
    .{ .path = "window.wide", .now = "width", .since = "1.1.0" },
    .{ .path = "editor.cameras[].kind", .now = "projection", .since = "1.2.0" },
};

fn runProjectJson(allocator: Allocator, input: []const u8) anyerror!void {
    const before = manifest.pretend_renamed;
    manifest.pretend_renamed = &renames;
    defer manifest.pretend_renamed = before;
    try oldKeys(allocator, input);
    // The other readers of the same file: the input map, the theme, and the
    // page's touch controls over that input map (saying what they skip).
    var map = action_map.fromManifestJson(allocator, input) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => action_map.builtin(),
    };
    defer map.deinit();
    var touch_problems: std.ArrayList([]u8) = .empty;
    defer {
        for (touch_problems.items) |line| allocator.free(line);
        touch_problems.deinit(allocator);
    }
    _ = try touch_layout.fromManifestJson(allocator, input, &map, &touch_problems);
    _ = theme.fromManifestJson(allocator, input) catch |err| if (err == error.OutOfMemory) return err;
    const problem = try manifest.diagnose(allocator, input);
    defer if (problem) |found| allocator.free(found.message);
    const parsed = manifest.parse(allocator, input) catch |err| {
        if (err == error.OutOfMemory) return err;
        // `zigame check` must name the reason a project will not open.
        if (problem == null) return common.oracleRefused("project.json: parse refused it but diagnose found nothing", input, err);
        return err;
    };
    defer parsed.deinit();
    if (problem) |found| {
        std.debug.print("\nfuzz oracle: project.json: diagnose says {s}\n", .{found.message});
        return common.oracleRefused("project.json: diagnose refused a manifest parse accepts", input, error.Accepted);
    }
    // The editor block is read leniently, field by field.
    _ = editor_settings.snapOf(parsed.value.editor);
    _ = editor_settings.bookmarksOf(parsed.value.editor);
    var problems: [16]tag_colors.Problem = undefined;
    _ = tag_colors.problems(parsed.value.editor, &problems);
    _ = tag_colors.resolve(parsed.value.editor, "enemy");
    // What the engine writes back (every settings op re-encodes the file).
    const first = try manifest.encode(allocator, parsed.value);
    defer allocator.free(first);
    const again = manifest.parse(allocator, first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("project.json: the engine does not read the manifest it wrote", first, err);
    };
    defer again.deinit();
    const second = try manifest.encode(allocator, again.value);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("project.json: re-encoding the re-read manifest wrote different bytes", first, second);
    try behaviours(allocator, &parsed.value);
}

/// Its old keys rewritten: still JSON when it was, and no old key left.
fn oldKeys(allocator: Allocator, input: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try old_keys.find(arena, &renames, input);
    try common.placesInOrder("project.json", input, found);
    const today = try old_keys.rewrite(arena, &renames, input);
    if ((try old_keys.find(arena, &renames, today)).len != 0) return common.oracle("project.json: rewritten in today's keys it says an old one", input, today);
    _ = common.parseJson(arena, input) catch |err| return if (err == error.OutOfMemory) err else {};
    _ = common.parseJson(arena, today) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("project.json: rewritten in today's keys it does not parse", today, err);
    };
}

/// Whose behaviour the project has: each change turned on and off alone, and
/// the project moved to other versions, written and read again.
fn behaviours(allocator: Allocator, project: *const manifest.Manifest) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const said: behaviour.Said = .in(project);
    _ = behaviour.of(project);
    _ = try said.problems(arena);
    for (behaviour.rows()) |turned| for ([_]bool{ true, false }) |on| {
        var other = project.*;
        other.behaviour = try said.turned(arena, turned.name, on);
        const now = try writtenAndRead(arena, &other);
        for (behaviour.rows()) |change| {
            const wanted = if (std.mem.eql(u8, change.name, turned.name)) on else said.isOn(change);
            if (now.isOn(change) != wanted) return behaviourOracle(arena, "project.json: turning one behaviour did not, or moved another", project, &other);
        }
    };
    for ([_][]const u8{ "1.0.0", "1.1.0-rc.1", "1.1.0", "2.0.0" }) |engine| {
        var other = project.*;
        other.engine = engine;
        other.behaviour = try said.moved(arena, engine);
        const now = try writtenAndRead(arena, &other);
        for (behaviour.rows()) |change| {
            if (now.isOn(change) != said.isOn(change)) return behaviourOracle(arena, "project.json: a project moved to another zigame does something else", project, &other);
        }
    }
}

fn writtenAndRead(arena: Allocator, project: *const manifest.Manifest) anyerror!behaviour.Said {
    const text = try manifest.encode(arena, project.*);
    const again = manifest.parse(arena, text) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("project.json: with its behaviour turned it does not load", text, err);
    };
    return .in(&again.value);
}

fn behaviourOracle(arena: Allocator, comptime what: []const u8, project: *const manifest.Manifest, other: *const manifest.Manifest) anyerror {
    return common.oracle(what, try json_rewrite.encode(arena, project.behaviour orelse .null), try json_rewrite.encode(arena, other.behaviour orelse .null));
}
