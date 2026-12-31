//! The recent-projects list: round-trip through a file, move-to-front and the
//! cap, corrupt and missing files, path comparison and the age caption.
const std = @import("std");
const builtin = @import("builtin");
const recent = @import("recent.zig");
const user_paths = @import("user_paths.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

const testing = std.testing;
const is_windows = builtin.os.tag == .windows;

/// A temp directory plus its absolute path (as in `project_tests.zig`).
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn sub(self: *const Sandbox, allocator: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), rel });
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

test "a saved list round-trips through the file, most recent first" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const file = try sandbox.sub(testing.allocator, "cfg/recent.json");
    defer testing.allocator.free(file);

    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    try list.touch(.{ .path = "/games/first", .name = "First", .opened_at = 1000 });
    try list.touch(.{ .path = "/games/second", .name = "Second", .opened_at = 2000 });
    try recent.saveFile(&list, testing.allocator, std.testing.io, file);

    var reloaded = recent.loadFile(testing.allocator, std.testing.io, file);
    defer reloaded.deinit();
    try testing.expectEqual(@as(usize, 2), reloaded.items().len);
    try testing.expectEqualStrings("/games/second", reloaded.items()[0].path);
    try testing.expectEqualStrings("Second", reloaded.items()[0].name);
    try testing.expectEqual(@as(i64, 2000), reloaded.items()[0].opened_at);
    try testing.expectEqualStrings("/games/first", reloaded.items()[1].path);
}

test "saving is atomic: nothing is left beside the list" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const file = try sandbox.sub(testing.allocator, "recent.json");
    defer testing.allocator.free(file);

    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    try list.touch(.{ .path = "/games/one", .name = "One", .opened_at = 5 });
    try recent.saveFile(&list, testing.allocator, std.testing.io, file);
    try recent.saveFile(&list, testing.allocator, std.testing.io, file); // overwrite an existing file

    var folder = try std.Io.Dir.cwd().openDir(std.testing.io, sandbox.path(), .{ .iterate = true });
    defer folder.close(std.testing.io);
    var iterator = folder.iterate();
    var seen: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| : (seen += 1) try testing.expectEqualStrings("recent.json", entry.name);
    try testing.expectEqual(@as(usize, 1), seen);
}

/// A window that opens projects while others do.
const Window = struct {
    file: []const u8,
    index: usize,
    failure: ?anyerror = null,

    const projects = 6;

    fn open(self: *Window) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        for (0..projects) |number| {
            var buffer: [64]u8 = undefined;
            const root = std.fmt.bufPrint(&buffer, "/games/{d}-{d}", .{ self.index, number }) catch unreachable;
            // Its turn comes, however slow the machine is.
            while (true) break recent.noteIn(std.heap.page_allocator, threaded.io(), self.file, root, "One") catch |err| {
                if (err == error.AnotherZigameIsWriting) continue;
                self.failure = err;
            };
        }
    }
};

test "projects that several windows open at the same moment are all in the list" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const file = try sandbox.sub(testing.allocator, "cfg/recent.json");
    defer testing.allocator.free(file);
    var windows: [4]Window = undefined;
    for (&windows, 0..) |*window, index| window.* = .{ .file = file, .index = index };
    var threads: [windows.len]std.Thread = undefined;
    for (&windows, &threads) |*window, *thread| thread.* = try std.Thread.spawn(.{}, Window.open, .{window});
    for (threads) |thread| thread.join();
    for (windows) |window| if (window.failure) |err| return err;
    var list = recent.loadFile(testing.allocator, std.testing.io, file);
    defer list.deinit();
    try testing.expectEqual(@as(usize, windows.len * Window.projects), list.items().len);
}

test "a project opened while another window hangs with the list writes over nothing, and is in the list on a later frame" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const file = try sandbox.sub(testing.allocator, "cfg/recent.json");
    defer testing.allocator.free(file);
    try recent.noteIn(testing.allocator, testing.io, file, "/games/one", "");
    const before = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, testing.allocator, .unlimited);
    defer testing.allocator.free(before);
    {
        var hung: whole_file_testing.Hung = try .begin(testing.io, file);
        defer hung.end(testing.io);
        try testing.expectError(error.AnotherZigameIsWriting, recent.noteIn(testing.allocator, testing.io, file, "/games/two", ""));
        try testing.expectError(error.AnotherZigameIsWriting, recent.change(testing.allocator, testing.io, file, &.{.{ .path = "/games/one" }}));
        for ([_]bool{ false, true }) |last| try testing.expect(!recent.noteOnce(testing.allocator, testing.io, file, "/games/two", "", last));
    }
    const after = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expect(recent.noteOnce(testing.allocator, testing.io, file, "/games/two", "", false));
    var list = recent.loadFile(testing.allocator, testing.io, file);
    defer list.deinit();
    try testing.expectEqual(2, list.items().len);
}

test "a row that is removed or found again leaves what another window opened meanwhile" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const file = try sandbox.sub(testing.allocator, "cfg/recent.json");
    defer testing.allocator.free(file);
    for ([_][]const u8{ "/games/old", "/games/moved" }) |root| try recent.noteIn(testing.allocator, std.testing.io, file, root, "");
    // Read by this window's sheet; then another window opens one.
    try recent.noteIn(testing.allocator, std.testing.io, file, "/games/new", "");
    try recent.change(testing.allocator, std.testing.io, file, &.{ .{ .path = "/games/old" }, .{ .path = "/games/moved", .to = "/games/here" } });
    var list = recent.loadFile(testing.allocator, std.testing.io, file);
    defer list.deinit();
    try testing.expectEqual(@as(usize, 2), list.items().len);
    try testing.expectEqualStrings("/games/new", list.items()[0].path);
    try testing.expectEqualStrings("/games/here", list.items()[1].path);
}

test "opening a project again moves it to the front instead of duplicating it" {
    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    try list.touch(.{ .path = "/games/a", .name = "A", .opened_at = 1 });
    try list.touch(.{ .path = "/games/b", .name = "B", .opened_at = 2 });
    try list.touch(.{ .path = "/games/a", .name = "A renamed", .opened_at = 3 });

    try testing.expectEqual(@as(usize, 2), list.items().len);
    try testing.expectEqualStrings("/games/a", list.items()[0].path);
    try testing.expectEqualStrings("A renamed", list.items()[0].name);
    try testing.expectEqual(@as(i64, 3), list.items()[0].opened_at);
    try testing.expectEqualStrings("/games/b", list.items()[1].path);
}

test "the list is capped at max_entries, dropping the oldest" {
    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    var index: usize = 0;
    while (index < recent.max_entries + 5) : (index += 1) {
        var buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/games/p{d}", .{index});
        try list.touch(.{ .path = path, .name = "P", .opened_at = @intCast(index) });
    }
    try testing.expectEqual(recent.max_entries, list.items().len);
    var newest_buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&newest_buffer, "/games/p{d}", .{recent.max_entries + 4}), list.items()[0].path);
    try testing.expectEqualStrings("/games/p5", list.items()[recent.max_entries - 1].path);
}

test "thirty projects opened one after another all stay in the list" {
    // Ten was the cap, and a week of trying templates pushed real projects out.
    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    for (0..30) |index| {
        var buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/games/p{d}", .{index});
        try list.touch(.{ .path = path, .name = "P", .opened_at = @intCast(index + 1) });
    }
    try testing.expectEqual(@as(usize, 30), list.items().len);
    try testing.expectEqualStrings("/games/p0", list.items()[29].path);
}

test "remove forgets one entry and leaves the others in order" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    try list.touch(.{ .path = "/games/a", .name = "A", .opened_at = 1 });
    try list.touch(.{ .path = sandbox.path(), .name = "Here", .opened_at = 2 });
    try list.touch(.{ .path = "/games/c", .name = "C", .opened_at = 3 });

    try testing.expect(list.remove(sandbox.path()));
    try testing.expect(!list.remove("/games/nowhere"));
    try testing.expectEqual(@as(usize, 2), list.items().len);
    try testing.expectEqualStrings("/games/c", list.items()[0].path);
    try testing.expectEqualStrings("/games/a", list.items()[1].path);
    // The list forgets; the folder stays.
    try std.Io.Dir.cwd().access(std.testing.io, sandbox.path(), .{});
}

test "relocate points a moved project at its new folder, in the same place, listed once" {
    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    try list.touch(.{ .path = "/games/new-home", .name = "Stale", .opened_at = 1 });
    try list.touch(.{ .path = "/games/old-home", .name = "Moved", .opened_at = 2 });
    try list.touch(.{ .path = "/games/other", .name = "Other", .opened_at = 3 });

    try testing.expect(try list.relocate("/games/old-home", "/games/new-home"));
    try testing.expect(!(try list.relocate("/games/never", "/games/x")));
    try testing.expectEqual(@as(usize, 2), list.items().len);
    try testing.expectEqualStrings("/games/other", list.items()[0].path);
    try testing.expectEqualStrings("/games/new-home", list.items()[1].path);
    try testing.expectEqualStrings("Moved", list.items()[1].name);
    try testing.expectEqual(@as(i64, 2), list.items()[1].opened_at);
}

test "sortNewestFirst puts the newest first and an unknown time last" {
    var list = recent.decode(testing.allocator,
        \\{ "version": 1, "projects": [
        \\  { "path": "/games/old", "opened_at": 100 },
        \\  { "path": "/games/unknown" },
        \\  { "path": "/games/new", "opened_at": 300 },
        \\  { "path": "/games/middle", "opened_at": 200 } ] }
    );
    defer list.deinit();
    list.sortNewestFirst();
    const expected = [_][]const u8{ "/games/new", "/games/middle", "/games/old", "/games/unknown" };
    for (expected, list.items()) |path, entry| try testing.expectEqualStrings(path, entry.path);
}

test "shortPath writes the home folder as ~, and only at a separator" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("~/zigame/sky-climb", recent.shortPath(&buffer, "/users/player/zigame/sky-climb", "/users/player"));
    try testing.expectEqualStrings("~/zigame/sky-climb", recent.shortPath(&buffer, "/users/player/zigame/sky-climb", "/users/player/"));
    // Another folder that merely starts with the same letters.
    try testing.expectEqualStrings("/users/player2/game", recent.shortPath(&buffer, "/users/player2/game", "/users/player"));
    try testing.expectEqualStrings("/games/x", recent.shortPath(&buffer, "/games/x", ""));
    try testing.expectEqualStrings("/users/player", recent.shortPath(&buffer, "/users/player", "/users/player"));
    if (is_windows) {
        try testing.expectEqualStrings("~\\Games\\Pong", recent.shortPath(&buffer, "C:\\Users\\Player\\Games\\Pong", "c:\\users\\player"));
    }
}

test "a search matches every word in the name or the path, whatever the case" {
    const entry: recent.Entry = .{ .path = "/games/zigame/sky-climb", .name = "Sky Climb" };
    try testing.expect(recent.matches(entry, ""));
    try testing.expect(recent.matches(entry, "sky"));
    try testing.expect(recent.matches(entry, "CLIMB zigame"));
    try testing.expect(!recent.matches(entry, "sky pong"));
}

test "a corrupt or absent file reads as an empty list, never an error" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const missing = try sandbox.sub(testing.allocator, "nothing-here.json");
    defer testing.allocator.free(missing);
    var absent = recent.loadFile(testing.allocator, std.testing.io, missing);
    defer absent.deinit();
    try testing.expectEqual(@as(usize, 0), absent.items().len);

    for ([_][]const u8{
        "{ this is not json",
        "[]",
        "{\"projects\": 3}",
        "",
    }) |bytes| {
        var list = recent.decode(testing.allocator, bytes);
        defer list.deinit();
        try testing.expectEqual(@as(usize, 0), list.items().len);
    }
}

test "unknown keys survive a read and entries without a path are skipped" {
    var list = recent.decode(testing.allocator,
        \\{"version":9,"projects":[
        \\  {"path":"/games/keep","name":"Keep","opened_at":7,"colour":"blue"},
        \\  {"path":"","name":"Nameless"}
        \\],"future":true}
    );
    defer list.deinit();
    try testing.expectEqual(@as(usize, 1), list.items().len);
    try testing.expectEqualStrings("/games/keep", list.items()[0].path);
}

test "encode writes the current version and a trailing newline" {
    var list = recent.List.init(testing.allocator);
    defer list.deinit();
    try list.touch(.{ .path = "/games/x", .name = "X", .opened_at = 42 });
    const json = try list.encode(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"version\": 1") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"opened_at\": 42") != null);
    try testing.expect(std.mem.endsWith(u8, json, "\n"));
}

test "samePath ignores a trailing separator, and case only on Windows" {
    try testing.expect(recent.samePath("/games/a", "/games/a/"));
    try testing.expect(!recent.samePath("/games/a", "/games/b"));
    try testing.expectEqual(is_windows, recent.samePath("D:\\Games\\A", "d:\\games\\a"));
    try testing.expectEqual(is_windows, recent.samePath("D:/Games/A", "D:\\Games\\A"));
}

test "describeAge reads as a human would say it" {
    var buffer: [48]u8 = undefined;
    const now: i64 = 1_800_000_000;
    try testing.expectEqualStrings("", recent.describeAge(&buffer, 0, now));
    try testing.expectEqualStrings("just now", recent.describeAge(&buffer, now - 30, now));
    try testing.expectEqualStrings("1 minute ago", recent.describeAge(&buffer, now - 60, now));
    try testing.expectEqualStrings("12 minutes ago", recent.describeAge(&buffer, now - 12 * 60, now));
    try testing.expectEqualStrings("3 hours ago", recent.describeAge(&buffer, now - 3 * 3600, now));
    try testing.expectEqualStrings("yesterday", recent.describeAge(&buffer, now - 26 * 3600, now));
    try testing.expectEqualStrings("5 days ago", recent.describeAge(&buffer, now - 5 * 24 * 3600, now));
    // Older than a month: the date it was opened (2016-01-01 here).
    try testing.expectEqualStrings("2016-01-01", recent.describeAge(&buffer, 1_451_606_400, now));
}

test "the config path is per platform and needs no home to fail softly" {
    if (is_windows) {
        const app_data = user_paths.configDirWith(testing.allocator, .{ .app_data = "C:\\Users\\x\\AppData\\Roaming" }).?;
        defer testing.allocator.free(app_data);
        try testing.expectEqualStrings("C:\\Users\\x\\AppData\\Roaming\\zigame", app_data);
        // No APPDATA: the profile's own Roaming folder.
        const from_home = user_paths.configDirWith(testing.allocator, .{ .home = "C:\\Users\\x" }).?;
        defer testing.allocator.free(from_home);
        try testing.expectEqualStrings("C:\\Users\\x\\AppData\\Roaming\\zigame", from_home);
    } else {
        const home = user_paths.configDirWith(testing.allocator, .{ .home = "/home/x" }).?;
        defer testing.allocator.free(home);
        try testing.expectEqualStrings("/home/x/.config/zigame", home);
        const xdg = user_paths.configDirWith(testing.allocator, .{ .home = "/home/x", .xdg_config_home = "/cfg" }).?;
        defer testing.allocator.free(xdg);
        try testing.expectEqualStrings("/cfg/zigame", xdg);
        // APPDATA means nothing off Windows.
        try testing.expectEqual(@as(?[]u8, null), user_paths.configDirWith(testing.allocator, .{ .app_data = "/roaming" }));
    }
    // An environment that says nothing is not an error: no list is kept.
    try testing.expectEqual(@as(?[]u8, null), user_paths.configDirWith(testing.allocator, .{}));
    try testing.expectEqual(@as(?[]u8, null), user_paths.projectsDirWith(testing.allocator, .{}));

    const projects = user_paths.projectsDirWith(testing.allocator, .{ .home = if (is_windows) "C:\\Users\\x" else "/home/x" }).?;
    defer testing.allocator.free(projects);
    try testing.expect(std.mem.endsWith(u8, projects, "zigame"));
}

test "ZIGAME_RECENT_PROJECTS names the list, and a test build never touches the person's own" {
    // A driven run (`zigame editor --driver`) keeps its opens in a scratch
    // list, as ZIGAME_TRUSTED_PROJECTS keeps its trust (run 6 wrote the
    // person's own list).
    var environ = std.process.Environ.Map.init(testing.allocator);
    defer environ.deinit();
    try environ.put(if (is_windows) "USERPROFILE" else "HOME", if (is_windows) "C:\\Users\\x" else "/home/x");
    try environ.put(recent.override_variable, "/scratch/recent.json");
    const named = recent.filePathFrom(testing.allocator, &environ) orelse return error.NoFile;
    defer testing.allocator.free(named);
    try testing.expectEqualStrings("/scratch/recent.json", named);

    // Without it a test build has no list: no test that opens a project can
    // change the real file.
    _ = environ.swapRemove(recent.override_variable);
    try testing.expectEqual(@as(?[]u8, null), recent.filePathFrom(testing.allocator, &environ));
}
