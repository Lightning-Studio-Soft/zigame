//! **`zigame check` over the words of a project's sounds** (`subtitles.json`,
//! docs/AUDIO.md → "Subtitles"): what the file has wrong, and a sound it names
//! that is not there. Which voices have no words is `access_check.zig`'s.
const std = @import("std");
const effects_check = @import("effects_check.zig");
const file = @import("subtitles.zig");
const letters = @import("../util/letters.zig");
const Project = @import("project.zig").Project;

/// Everything wrong with the file, on `collector` (`validate.zig`'s). A
/// project without one has nothing to say.
pub fn checkProject(allocator: std.mem.Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    const path = file.file_name;
    const bytes = project.readFile(allocator, path, file.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return,
        error.StreamTooLong => return collector.add(.err, path, null, "larger than {d} bytes, so no sound has words", .{file.max_bytes}),
        else => return collector.add(.err, path, null, "not read ({s}), so no sound has words", .{@errorName(err)}),
    };
    defer allocator.free(bytes);
    var problems: std.ArrayList(file.Problem) = .empty;
    defer file.freeProblems(allocator, &problems);
    var book = file.read(allocator, bytes, &problems) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => return collector.add(.err, path, mistakeLine(allocator, bytes), "not a JSON object of \"sounds\" and \"speakers\", so no sound has words", .{}),
    };
    defer book.deinit();
    for (problems.items) |problem| try collector.add(if (problem.severe) .err else .warn, path, null, "{s}", .{problem.text});
    for (book.sounds) |*sound| {
        if (project.exists(sound.clip) or effects_check.isMadeSound(sound.clip)) continue;
        try collector.add(.warn, path, null, "\"{s}\" has words, and the project has no such sound", .{letters.whole(sound.clip, 160)});
    }
}

/// Where the file stops being JSON; null when it is, and no object.
fn mistakeLine(allocator: std.mem.Allocator, bytes: []const u8) ?u32 {
    var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    while (scanner.next()) |token| {
        if (token == .end_of_document) return null;
    } else |_| {}
    return @intCast(std.math.clamp(diagnostics.getLine(), 1, std.math.maxInt(u32)));
}

test {
    _ = @import("subtitle_check_tests.zig");
}
