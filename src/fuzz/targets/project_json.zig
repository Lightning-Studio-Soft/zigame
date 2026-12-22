//! Fuzz target: `project.json` (`project/manifest.zig`) — the first file every
//! command reads, and every reader of it: the manifest, `zigame check`'s
//! diagnosis (which must agree with it), the input map, the theme and the
//! editor block. What loads is re-encoded and read again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const manifest = @import("../../project/manifest.zig");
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
    .dictionary = &.{ "name", "version", "author", "icon", "start_scene", "physics", "gravity", "collision", "window", "audio", "rendering", "perf", "publish", "input", "theme", "editor", "seed", "fonts", "agent", "width", "height", "fullscreen", "vsync", "budget_ms", "post_process", "textures", "budget_mb", "streaming", "buses", "actions", "keys", "targets", "tag_colors", "snap", "cameras", "web", "touch", "stick", "buttons", "top", "label", "action" },
};

fn runProjectJson(allocator: Allocator, input: []const u8) anyerror!void {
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
}
