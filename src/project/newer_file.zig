//! **A file a newer zigame wrote is never written over** (docs/PROJECT_FORMAT.md
//! -> "Every file's number"). It was refused when it was read, so what this
//! zigame would put in its place knows nothing of what it holds: the levels a
//! player finished, a scene, what was spent. Whoever is about to write a file
//! of a format with a number asks here first: `Project.writeFile` for every
//! file of the project, and the few writers that have a way of their own.
//!
//! Whoever opens one is told both numbers (`refused`, `inText`), and `zigame
//! check` names it (`checkProject`).
const std = @import("std");
const formats = @import("formats.zig");
const old_ways = @import("old_ways.zig");
const Project = @import("project.zig").Project;
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.project);

const Allocator = std.mem.Allocator;

/// Room for the sentence `why` writes.
pub const max_words = 256;
/// The longest key read on the way to the number.
const max_key = 4096;

/// Whether the file at `path`, of format `which`, is to be left as it is. Then
/// the log's last line says so for `what` was to be done, with the reason, and
/// calls the file `name`.
pub fn leaves(gpa: Allocator, io: std.Io, comptime what: []const u8, which: formats.Which, path: []const u8, name: []const u8) bool {
    var words: [max_words]u8 = undefined;
    log.err(what ++ ": {s} is left as it is: {s}", .{ name, why(gpa, io, which, path, &words) orelse return false });
    return true;
}

/// What an op answers that was given a newer zigame's file, by its `text`: the
/// log's last line says for `what`, with the reason, and calls the file `name`.
pub fn refused(gpa: Allocator, comptime what: []const u8, which: formats.Which, name: []const u8, text: []const u8) error{NewerFile} {
    var words: [max_words]u8 = undefined;
    log.err(what ++ ": {s}: {s}", .{ name, inText(gpa, which, text, &words) orelse "a newer zigame wrote it" });
    return error.NewerFile;
}

/// Why a list has a file whose `text` was not read, owned: both numbers where
/// a newer zigame wrote it, else `otherwise`.
pub fn reason(gpa: Allocator, which: formats.Which, text: []const u8, otherwise: []const u8) error{OutOfMemory}![]u8 {
    var words: [max_words]u8 = undefined;
    return gpa.dupe(u8, inText(gpa, which, text, &words) orelse otherwise);
}

/// The sentence `why` has of a file, by its `text`. Null when no newer zigame
/// wrote it.
pub fn inText(gpa: Allocator, which: formats.Which, text: []const u8, buffer: *[max_words]u8) ?[]const u8 {
    var reader: std.Io.Reader = .fixed(text);
    const newer = numberIn(gpa, which, &reader) orelse return null;
    return formats.newer(buffer, newer.which, newer.number);
}

/// **What `zigame check` says of every file of the project that a newer zigame
/// wrote** and nothing said it of yet: an error for one the game needs, a
/// warning for one of a player's or a tool's.
pub fn checkProject(gpa: Allocator, collector: anytype, project: *const Project) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (try old_ways.paths(arena, project.root, isListed)) |path| {
        const which = formats.whichAt(path).?;
        var words: [max_words]u8 = undefined;
        const newer = why(gpa, blocking_io.io(), which, try std.fs.path.join(arena, &.{ project.root, path }), &words) orelse continue;
        if (!collector.says(path, newer)) try collector.add(if (isPlayed(which)) .err else .warn, path, null, "{s}", .{newer});
    }
}

fn isListed(path: []const u8) bool {
    return formats.whichAt(path) != null;
}

/// Whether the game itself is made of such files.
fn isPlayed(which: formats.Which) bool {
    return switch (which) {
        .project, .scene, .strings, .credits, .material, .machine, .moves, .generator, .tiles, .edits, .import_settings, .package, .effect => true,
        .snapshot, .save, .progress, .replay, .baseline, .prompts, .recipe, .art_export, .tripo_job, .tripo_budget => false,
    };
}

/// Why the file at `path`, of format `which`, is to be left as it is, in
/// `buffer`. Null when it may be written over: one of today's or an older one,
/// one that is no JSON object, and none at all.
pub fn why(gpa: Allocator, io: std.Io, which: formats.Which, path: []const u8, buffer: *[max_words]u8) ?[]const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var room: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &room);
    const newer = numberIn(gpa, which, &reader.interface) orelse return null;
    return formats.newer(buffer, newer.which, newer.number);
}

/// A number above the one this zigame writes.
pub const Newer = struct { which: formats.Which, number: u32 };

/// The number of the file `reader` holds when it is a newer one. Reads as far
/// as the number, which every zigame writes first.
pub fn numberIn(gpa: Allocator, which: formats.Which, reader: *std.Io.Reader) ?Newer {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var json: std.json.Reader = .init(arena.allocator(), reader);
    return find(arena.allocator(), &json, which) catch null;
}

fn find(arena: Allocator, json: *std.json.Reader, which: formats.Which) !?Newer {
    if (try json.next() != .object_begin) return null;
    const inside = json.stackHeight();
    var own = false;
    // The world in a snapshot is a scene, with a number of its own.
    var world = which != .snapshot;
    while (!own or !world) {
        const key = switch (try json.nextAllocMax(arena, .alloc_if_needed, max_key)) {
            .string, .allocated_string => |text| text,
            else => return null,
        };
        if (std.mem.eql(u8, key, formats.formatOf(which).member)) {
            const digits = switch (try json.nextAllocMax(arena, .alloc_if_needed, max_key)) {
                .number, .allocated_number => |text| text,
                else => return null,
            };
            const number = formats.numberOf(.{ .number_string = digits }) catch return null;
            if (number > formats.number(which)) return .{ .which = which, .number = number };
            own = true;
        } else if (!world and std.mem.eql(u8, key, "world") and try json.peekNextTokenType() == .object_begin) {
            if (try find(arena, json, .scene)) |newer| return newer;
            world = true;
            if (!own and json.stackHeight() > inside) try json.skipUntilStackHeight(inside);
        } else try json.skipValue();
    }
    return null;
}

test {
    _ = @import("newer_file_tests.zig");
}
