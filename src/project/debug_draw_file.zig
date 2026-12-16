//! **The debug-draw layers a project was left with**:
//! `.zigame/debug_draw.json`, git-ignored with the rest of `.zigame/`.
//! A person debugging colliders in this project comes back to colliders; a
//! fresh project, and every other one, opens with nothing on.
//!
//! Until 2026-10-10 the editor kept ONE set per person in `editor.json` and put
//! it into every project it opened: in the baseline run (docs/GAME_QUALITY.md,
//! shortfall 6) every screenshot zigame's agent took of a fresh platformer came
//! back with `debug: motors,ropes` — two layers a live drive of the physics kit
//! had left on in another project, weeks before. A screenshot that names no
//! layers draws the session's, so the lines were on every picture the agent
//! judged its game by.
const std = @import("std");
const Toggles = @import("../debug_draw/toggles.zig").Toggles;
const Project = @import("project.zig").Project;

/// Where the layers are kept, project-relative.
pub const path = ".zigame/debug_draw.json";

/// Largest file read back (thirteen booleans fit in a few hundred bytes).
const max_bytes: usize = 4096;

/// The layers this project was left with — none when it never had any, or
/// when the file cannot be read: a damaged view preference is not worth more
/// than a log line, and the editor opens with nothing drawn.
pub fn read(project: *const Project, allocator: std.mem.Allocator) Toggles {
    const bytes = project.readFile(allocator, path, max_bytes) catch return .{};
    defer allocator.free(bytes);
    return parse(allocator, bytes) catch .{};
}

/// `{"colliders": true, …}`; a name this engine does not know is skipped, a
/// layer the file does not name is off.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Toggles {
    const parsed = try std.json.parseFromSlice(Toggles, allocator, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return parsed.value;
}

/// Keep `toggles` for the next time this project opens. A project opened
/// without side files (a shipped game) refuses with `error.ReadOnlyProject`.
pub fn write(project: *const Project, allocator: std.mem.Allocator, toggles: Toggles) !void {
    const json = try std.json.Stringify.valueAlloc(allocator, toggles, .{ .whitespace = .indent_2 });
    defer allocator.free(json);
    try project.writeFile(path, json);
}

test {
    _ = @import("debug_draw_file_tests.zig");
}
