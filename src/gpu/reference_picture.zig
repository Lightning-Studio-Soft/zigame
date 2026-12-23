//! **The recorded pictures** (docs/TESTING.md → "Pictures"): one set for every
//! machine, `tests/ui/` for what the editor and a game's screens draw and
//! `tests/render/` for what the renderer draws.
//!
//! A test renders, then calls `expect` with the picture's name. The comparison
//! is `image/compare.zig`'s at its one measured tolerance, so a picture recorded
//! on any GPU holds on every other: there is no set per GPU, and no test
//! asks which GPU it runs on.
//!
//! - A picture past the tolerance fails, and writes `<name>.actual.png` and
//!   `<name>.diff.png` (what is past it in red) beside the recorded one.
//! - `ZIGAME_UI_FIXTURES=write` records: a picture that is missing or past the
//!   tolerance is written, and one that still holds is left alone, so recording
//!   on another GPU rewrites only what really changed.
//!
//! Test support, not a test file.
const std = @import("std");
const build_ui_paths = @import("ui_paths");
const compare = @import("../image/compare.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;

pub const Picture = compare.Picture;

/// The recorded set a picture belongs to.
pub const Set = enum {
    /// `tests/ui/`: the editor's panes and sheets, and a game's screens.
    ui,
    /// `tests/render/`: the renderer's scenes.
    render,
};

/// `<root>/tests`, from the one path the build hands the test binary
/// (`tests/ui/lint-baseline.json`).
pub const tests_dir = std.fs.path.dirname(std.fs.path.dirname(build_ui_paths.baseline_file) orelse ".") orelse ".";

/// What became of one picture.
pub const Outcome = enum {
    /// It is the recorded picture.
    same,
    /// It is past the tolerance, or another size.
    differs,
    /// Nothing is recorded under its name.
    missing,
    /// Recorded now (`ZIGAME_UI_FIXTURES=write`).
    recorded,

    /// Whether a test may go on.
    pub fn ok(self: Outcome) bool {
        return self == .same or self == .recorded;
    }
};

/// Fail unless `picture` is the one recorded as `name`, whichever GPU drew it.
pub fn expect(set: Set, name: []const u8, picture: Picture) !void {
    return switch (try check(set, name, picture)) {
        .same, .recorded => {},
        .differs => error.PictureDiffers,
        .missing => error.PictureNotRecorded,
    };
}

/// `expect` for a test that looks at several pictures before it fails.
pub fn check(set: Set, name: []const u8, picture: Picture) !Outcome {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ tests_dir, @tagName(set) });
    return checkIn(folder, name, picture, recording());
}

/// Fail unless two pictures one test drew on one GPU are the same: a feature
/// that is off against the feature absent, a culled frame against a whole one.
/// Not byte for byte, because a GPU doesn't promise even itself that
/// (`compare.compareRedraw`).
pub fn expectSame(one: []const u8, other: []const u8) !void {
    try std.testing.expectEqual(one.len, other.len);
    const redraw = compare.compareRedraw(one, other);
    if (redraw.same()) return;
    std.debug.print("\n[pictures] drawn twice on one GPU: {f}\n", .{redraw});
    return error.PicturesDiffer;
}

/// Fail unless two ways of coming to the same draws make the same picture:
/// what is kept against what is collected anew, what is hidden against all of
/// it. Byte for byte on a GPU that repeats itself (`HeadlessDevice.repeats`),
/// where one draw a hair away shows; on an Apple GPU as near as it comes to
/// itself in a small picture (`compare.Redraw.near`).
pub fn expectExact(repeats: bool, one: []const u8, other: []const u8) !void {
    try std.testing.expectEqual(one.len, other.len);
    const redraw = compare.compareRedraw(one, other);
    if (redraw.differing == 0 or (!repeats and redraw.near())) return;
    std.debug.print("\n[pictures] {f}\n", .{redraw});
    return error.PicturesDiffer;
}

/// Fail unless two pictures one test drew are the same at the recorded
/// pictures' tolerance: for two WAYS of drawing one thing, where a GPU may
/// round every edge differently (a model's triangles in another order).
pub fn expectClose(one: Picture, other: Picture) !void {
    const difference = compare.compare(one, other, compare.standard);
    if (difference.ok) return;
    std.debug.print("\n[pictures] drawn two ways: {f}\n", .{difference});
    return error.PicturesDiffer;
}

/// Fail unless two pictures one test drew differ by more than drawing one of
/// them again would.
pub fn expectNotSame(one: []const u8, other: []const u8) !void {
    try std.testing.expectEqual(one.len, other.len);
    const redraw = compare.compareRedraw(one, other);
    if (!redraw.same()) return;
    std.debug.print("\n[pictures] the two should differ: {f}\n", .{redraw});
    return error.PicturesAreTheSame;
}

/// Whether this run records pictures instead of holding them.
pub fn recording() bool {
    const value = std.c.getenv("ZIGAME_UI_FIXTURES") orelse return false;
    return std.mem.eql(u8, std.mem.span(value), "write");
}

/// `check` against the pictures in `folder`.
pub fn checkIn(folder: []const u8, name: []const u8, picture: Picture, record: bool) !Outcome {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{ folder, name });
    const outcome = try measure(folder, name, path, picture, record);
    if (outcome == .same or outcome == .recorded) {
        removeBeside(folder, name, "actual");
        removeBeside(folder, name, "diff");
    }
    return outcome;
}

fn measure(folder: []const u8, name: []const u8, path: []const u8, picture: Picture, record: bool) !Outcome {
    const bytes = std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), path, allocator, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            if (record) return write(path, picture);
            std.debug.print("\n[pictures] {s} is not recorded: look at the picture, then ZIGAME_UI_FIXTURES=write records it\n", .{path});
            return .missing;
        },
        else => return err,
    };
    defer allocator.free(bytes);
    var recorded = try png.decode(allocator, bytes);
    defer recorded.deinit(allocator);
    const wanted: Picture = .{ .pixels = recorded.rgba, .width = recorded.width, .height = recorded.height };
    const difference = compare.compare(wanted, picture, compare.standard);
    if (difference.ok) return .same;
    if (record) return write(path, picture);

    var actual_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const actual = try beside(&actual_buffer, folder, name, "actual");
    try save(actual, picture);
    if (difference.size_mismatch) {
        std.debug.print("\n[pictures] {s}: recorded {d}x{d}, drawn {d}x{d}; drawn: {s}\n", .{ name, wanted.width, wanted.height, picture.width, picture.height, actual });
        return .differs;
    }
    const painted = try compare.paint(allocator, wanted, picture, compare.standard);
    defer allocator.free(painted);
    var diff_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const diff = try beside(&diff_buffer, folder, name, "diff");
    try save(diff, .{ .pixels = painted, .width = picture.width, .height = picture.height });
    std.debug.print("\n[pictures] {s}: {f}; drawn: {s}, what is past it: {s}\n", .{ name, difference, actual, diff });
    return .differs;
}

fn write(path: []const u8, picture: Picture) !Outcome {
    try save(path, picture);
    std.debug.print("\n[pictures] recorded {s}\n", .{path});
    return .recorded;
}

fn save(path: []const u8, picture: Picture) !void {
    const encoded = try png.encodeRgba(allocator, picture.width, picture.height, picture.pixels);
    defer allocator.free(encoded);
    if (std.fs.path.dirname(path)) |folder| try std.Io.Dir.cwd().createDirPath(blocking_io.io(), folder);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded });
}

/// `<folder>/<name>.<kind>.png`: what a failure writes beside the recorded one.
fn beside(buffer: []u8, folder: []const u8, name: []const u8, kind: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}.{s}.png", .{ folder, name, kind });
}

/// A failure's pictures go once the picture holds again.
fn removeBeside(folder: []const u8, name: []const u8, kind: []const u8) void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = beside(&buffer, folder, name, kind) catch return;
    std.Io.Dir.cwd().deleteFile(blocking_io.io(), path) catch {};
}

test {
    _ = @import("reference_picture_tests.zig");
}
