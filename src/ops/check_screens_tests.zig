//! **`check` judges the screens even with no scene open** (docs/UI.md,
//! docs/PROJECT_FORMAT.md → "Validation").
//!
//! The screen checks read the `Screens` list from the live world, and the
//! command line's `zigame check` (like `build` and `publish`, which refuse on
//! its errors) opens no scene — so it judged no screen at all. Run 4 of the
//! dogfood game (docs/GAME_QUALITY.md) put a 50-byte sound path on a button's
//! reaction row: the title screen no longer loaded ("Button.value is too long"),
//! and `check` said "ok: 0 errors". With nothing open, the screens are now
//! judged against the start scene as it is on disk.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A platformer whose title's Play button also plays `sound` when clicked.
fn openWithClickSound(tmp: *std.testing.TmpDir, sound: []const u8) !*Session {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var project = try Project.createWithOptions(allocator, buffer[0..length], "platformer", "Check", .{ .git = false });
    defer project.deinit();
    const title = try project.readFile(allocator, "ui/title.json", 1 << 20);
    defer allocator.free(title);
    const anchor = "\"do\": \"hide_screen\",";
    const at = std.mem.indexOf(u8, title, anchor) orelse return error.TemplateChanged;
    // Put a play_sound row before the first row's `do`, as a person would.
    const row_start = std.mem.lastIndexOfScalar(u8, title[0..at], '{') orelse return error.TemplateChanged;
    const added = try std.fmt.allocPrint(allocator, "{s}{{\"on\": \"click\", \"event\": \"\", \"do\": \"play_sound\", \"target\": \"\", \"value\": \"{s}\"}},\n            {s}", .{ title[0..row_start], sound, title[row_start..] });
    defer allocator.free(added);
    try project.writeFile("ui/title.json", added);
    return Session.open(allocator, std.testing.io, buffer[0..length]);
}

fn findsTooLong(result: api.CheckResult) bool {
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity != .err) continue;
        if (std.mem.indexOf(u8, diagnostic.path orelse "", "ui/title.json") == null) continue;
        // …naming the row, not just the field: `SaveSlots.reactions[0].value`.
        if (std.mem.indexOf(u8, diagnostic.message, "too long") != null and std.mem.indexOf(u8, diagnostic.message, ".reactions[0].value") != null) return true;
    }
    return false;
}

test "with no scene open, check still loads every screen the start scene lists and reports one that does not load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 151 bytes, past the 127 a row holds.
    const too_long = "assets/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.ogg";
    const session = try openWithClickSound(&tmp, too_long);
    defer session.deinit();
    // Nothing loaded, as `zigame check` opens it.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const result = try session.ops().check(arena.allocator());
    for (result.diagnostics) |diagnostic| std.debug.print("{s}: {s}\n", .{ diagnostic.path orelse "-", diagnostic.message });
    try expect(findsTooLong(result));
}

test "a clean screen is still clean when checked with no scene open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try openWithClickSound(&tmp, "assets/coin.wav");
    defer session.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const result = try session.ops().check(arena.allocator());
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) {
            std.debug.print("{s}: {s}\n", .{ diagnostic.path orelse "-", diagnostic.message });
            return error.UnexpectedError;
        }
    }
}

test "what a game lacks for its players is information: the check names it and is as fine as before" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try openWithClickSound(&tmp, "assets/coin.wav");
    defer session.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const before = try session.ops().check(arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), countOf(&before, .info));
    try session.project.writeFile("ui/hint.json",
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Screen","parent":null,"components":{"Screen":{},"Text":{"text":"Press Space to jump"}}}]}
    );
    const after = try session.ops().check(arena.allocator());
    try std.testing.expectEqual(before.ok, after.ok);
    try std.testing.expectEqual(countOf(&before, .err), countOf(&after, .err));
    try std.testing.expectEqual(@as(usize, 1), countOf(&after, .info));
    for (after.diagnostics) |diagnostic| {
        if (diagnostic.severity == .info) try expect(std.mem.indexOf(u8, diagnostic.message, "write {action:jump} for it") != null);
    }
}

fn countOf(result: *const api.CheckResult, severity: api.Severity) usize {
    var count: usize = 0;
    for (result.diagnostics) |diagnostic| if (diagnostic.severity == severity) {
        count += 1;
    };
    return count;
}

test "a reaction row holds an asset path as long as an AudioSource's clip" {
    // Kit paths are long: `assets/kenney_interface-sounds/Audio/click_002.ogg`
    // is 50 bytes, and the row held 47. It holds what a clip does now.
    const long = "assets/kenney_interface-sounds/Audio/" ++ "a_rather_long_name_for_one_sound_" ++ "variant_two.ogg";
    comptime std.debug.assert(long.len > 80);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try openWithClickSound(&tmp, long);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.showScreenNamed("title", false);
    try expect(session.screens.isShown("title"));
}
