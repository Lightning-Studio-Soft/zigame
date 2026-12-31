const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const settings = @import("settings.zig");
const engine_release = @import("../package/engine_release.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

test "settings round-trip through JSON" {
    const original = settings.Settings{ .split_ratio = 0.55 };
    const json = try settings.encode(std.testing.allocator, original);
    defer std.testing.allocator.free(json);
    const back = try settings.parse(std.testing.allocator, json);
    try expect(back.split_ratio == original.split_ratio);
}

test "settings ignore unknown fields and clamp the split" {
    const back = try settings.parse(std.testing.allocator, "{\"split_ratio\": 3.0, \"future\": true}");
    try expect(back.split_ratio == 0.9);
}

test "settings reject malformed JSON" {
    try std.testing.expectError(error.SyntaxError, settings.parse(std.testing.allocator, "{nope"));
}

test "the drawer's dragged width round-trips, and an old file or a nonsense one follows the picture" {
    const original = settings.Settings{ .drawer_width = 440 };
    const json = try settings.encode(std.testing.allocator, original);
    defer std.testing.allocator.free(json);
    const back = try settings.parse(std.testing.allocator, json);
    try expect(back.drawer_width.? == 440);
    // A file written before the drawer could be dragged has no such field.
    try expect((try settings.parse(std.testing.allocator, "{\"split_ratio\": 0.4}")).drawer_width == null);
    try expect((try settings.parse(std.testing.allocator, "{\"drawer_width\": null}")).drawer_width == null);
    try expect((try settings.parse(std.testing.allocator, "{\"drawer_width\": -3}")).drawer_width == null);
}

test "ZIGAME_EDITOR_SETTINGS names another file; empty or unset, a test has none, and never the person's own" {
    const named = (try settings.filePath(std.testing.allocator, "C:/scratch/editor.json")).?;
    defer std.testing.allocator.free(named);
    try std.testing.expectEqualStrings("C:/scratch/editor.json", named);
    for ([_]?[]const u8{ "", null }) |nothing| {
        const own = (try settings.filePath(std.testing.allocator, nothing)) orelse continue;
        defer std.testing.allocator.free(own);
        return error.APersonsOwnFile;
    }
}

test "the agent's compaction window round-trips, Auto (null) included, and an old file gets 300k" {
    const allocator = std.testing.allocator;
    for ([_]?u32{ 200_000, 300_000, 400_000, null }) |window| {
        const json = try settings.encode(allocator, .{ .agent_compact_tokens = window });
        defer allocator.free(json);
        const back = try settings.parse(allocator, json);
        try std.testing.expectEqual(window, back.agent_compact_tokens);
    }
    // Auto is written as an explicit null, so it survives a re-read as Auto.
    const auto_json = try settings.encode(allocator, .{ .agent_compact_tokens = null });
    defer allocator.free(auto_json);
    try expect(std.mem.indexOf(u8, auto_json, "\"agent_compact_tokens\": null") != null);
    // A file written before the setting existed: the default.
    try std.testing.expectEqual(@as(?u32, 300_000), (try settings.parse(allocator, "{\"split_ratio\": 0.4}")).agent_compact_tokens);
    try std.testing.expectEqual(@as(?u32, settings.default_agent_compact_tokens), (try settings.parse(allocator, "{}")).agent_compact_tokens);
}

test "a hand-edited compaction window is clamped into the 100k-1M Claude Code accepts" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?u32, 100_000), (try settings.parse(allocator, "{\"agent_compact_tokens\": 5}")).agent_compact_tokens);
    try std.testing.expectEqual(@as(?u32, 1_000_000), (try settings.parse(allocator, "{\"agent_compact_tokens\": 5000000}")).agent_compact_tokens);
    // The choices the sheet offers, in its order: 200k, 300k, 400k, Auto.
    try std.testing.expectEqual(@as(usize, 4), settings.agent_compact_choices.len);
    try std.testing.expectEqual(@as(?u32, null), settings.agent_compact_choices[3]);
}

test "two editors that are open together each keep what the other one changed" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], settings.file_name });
    defer allocator.free(file);
    {
        var first = settings.Store.loadPath(allocator, file);
        defer first.deinit();
        var second = settings.Store.loadPath(allocator, file);
        defer second.deinit();
        first.current.ui_scale_percent = 150;
        first.current.update_check.auto_install = true;
        first.save();
        // Read before that, and it changes something else.
        second.current.drawer_width = 420;
        try expect(engine_release.setChannel(&second.current.update_check, .pre_release));
        second.save();
        // Neither takes over the other's while it is open.
        try std.testing.expectEqual(@as(u16, 100), second.current.ui_scale_percent);
        // And a setting that is put back to what it was is a change too.
        first.current.ui_scale_percent = 100;
    }
    const both = settings.Store.loadPath(allocator, file);
    defer allocator.free(both.path.?);
    try std.testing.expectEqual(@as(?f32, 420), both.current.drawer_width);
    try std.testing.expectEqual(@as(u16, 100), both.current.ui_scale_percent);
    try expect(both.current.update_check.auto_install);
    try std.testing.expectEqual(engine_release.Channel.pre_release, both.current.update_check.channel);
}

test "the settings are replaced whole: who has the old file open still reads all of it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], settings.file_name });
    defer allocator.free(file);
    var store = settings.Store.loadPath(allocator, file);
    defer store.deinit();
    store.current.ui_scale_percent = 150;
    store.save();
    var opened = try std.Io.Dir.cwd().openFile(io, file, .{});
    defer opened.close(io);
    store.current.ui_scale_percent = 175;
    store.save();
    var read_buffer: [4096]u8 = undefined;
    var reader = opened.reader(io, &read_buffer);
    const old = try reader.interface.allocRemaining(allocator, .limited(64 * 1024));
    defer allocator.free(old);
    try std.testing.expectEqual(@as(u16, 150), (try settings.parse(allocator, old)).ui_scale_percent);
}

test "settings that nobody may write are not asked for on every frame: again once something else changes, and at the end" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Such a mode stops everybody but root.
    if (builtin.os.tag == .linux and std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..length], settings.file_name });
    defer allocator.free(path);
    const File = struct {
        fn makeReadOnly(folder: std.Io.Dir) !void {
            const windows = builtin.os.tag == .windows;
            const file = try folder.openFile(io, settings.file_name, .{ .mode = if (windows) .read_write else .read_only });
            defer file.close(io);
            try file.setPermissions(io, if (windows) @fromBackingInt(@bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true })) else .fromMode(0o444));
        }

        /// The same words in a new file, which has no such mark.
        fn makeWritable(folder: std.Io.Dir) !void {
            const text = try folder.readFileAlloc(io, settings.file_name, allocator, .limited(64 * 1024));
            defer allocator.free(text);
            try folder.deleteFile(io, settings.file_name);
            try folder.writeFile(io, .{ .sub_path = settings.file_name, .data = text });
        }

        fn scale(folder: std.Io.Dir) !u16 {
            const text = try folder.readFileAlloc(io, settings.file_name, allocator, .limited(64 * 1024));
            defer allocator.free(text);
            return (try settings.parse(allocator, text)).ui_scale_percent;
        }
    };
    try tmp.dir.writeFile(io, .{ .sub_path = settings.file_name, .data = "{\"ui_scale_percent\": 100}" });
    try File.makeReadOnly(tmp.dir);
    {
        var store = settings.Store.loadPath(allocator, path);
        defer store.deinit();
        store.current.ui_scale_percent = 150;
        store.save();
        try std.testing.expectEqual(@as(u16, 100), try File.scale(tmp.dir));

        // Whoever asks for the file again would get it now.
        try File.makeWritable(tmp.dir);
        for (0..3) |_| store.save();
        try std.testing.expectEqual(@as(u16, 100), try File.scale(tmp.dir));
        store.current.split_ratio = 0.4;
        store.save();
        try std.testing.expectEqual(@as(u16, 150), try File.scale(tmp.dir));

        try File.makeReadOnly(tmp.dir);
        store.current.ui_scale_percent = 175;
        store.save();
        try File.makeWritable(tmp.dir);
    }
    try std.testing.expectEqual(@as(u16, 175), try File.scale(tmp.dir));
}

test "the update channel survives a restart, and a word a later zigame writes reads as stable" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], settings.file_name });
    defer allocator.free(file);
    {
        var store = settings.Store.loadPath(allocator, file);
        defer store.deinit();
        try std.testing.expectEqual(engine_release.Channel.stable, store.current.update_check.channel);
        try expect(engine_release.setChannel(&store.current.update_check, .pre_release));
        store.save();
    }
    {
        // The next start reads it back.
        var store = settings.Store.loadPath(allocator, file);
        defer store.deinit();
        try std.testing.expectEqual(engine_release.Channel.pre_release, store.current.update_check.channel);
    }
    const json = try settings.encode(allocator, .{ .update_check = .{ .channel = .pre_release } });
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"channel\": \"pre-release\"") != null);
    // A word this zigame does not know: stable, and the rest of the file still reads.
    const later = try settings.parse(allocator, "{\"split_ratio\": 0.5, \"update_check\": {\"choice\": \"on\", \"channel\": \"nightly\"}}");
    try std.testing.expectEqual(engine_release.Channel.stable, later.update_check.channel);
    try std.testing.expectEqual(engine_release.Choice.on, later.update_check.choice);
    try expect(later.split_ratio == 0.5);
}

/// Two windows of the editor that were both open before anything was set, over one
/// file.
const TwoWindows = struct {
    tmp: std.testing.TmpDir,
    file: []u8,
    here: settings.Store,
    there: settings.Store,

    fn open() !TwoWindows {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const file = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], settings.file_name });
        errdefer std.testing.allocator.free(file);
        // Somebody who had the last version.
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = settings.file_name, .data = "{\"news_seen\": \"1.0\"}" });
        return .{ .tmp = tmp, .file = file, .here = .loadPath(std.testing.allocator, file), .there = .loadPath(std.testing.allocator, file) };
    }

    fn close(self: *TwoWindows) void {
        // Both save as they go: nothing is written after the folder is gone.
        self.here.deinit();
        self.there.deinit();
        std.testing.allocator.free(self.file);
        self.tmp.cleanup();
    }

    /// What the next start reads.
    fn next(self: *const TwoWindows) !settings.Settings {
        var store: settings.Store = .loadPath(std.testing.allocator, self.file);
        defer store.deinit();
        return store.current;
    }
};

test "what is said once to a person stays said, whatever another window saves" {
    var windows = try TwoWindows.open();
    defer windows.close();
    windows.here.current.tips.on = false;
    windows.here.current.tips.seen.add("tripo");
    windows.here.current.news_seen = .of("1.1");
    windows.here.current.tour_done = true;
    windows.here.current.git_offered = true;
    windows.here.current.accounts_that_answer.add("codex-2");
    windows.here.save();
    // The line between the panes, dragged in the other window.
    windows.there.current.split_ratio = 0.5;
    windows.there.save();
    const after = try windows.next();
    try std.testing.expectEqual(@as(f32, 0.5), after.split_ratio);
    try expect(!after.tips.on);
    try expect(after.tips.seen.has("tripo"));
    try std.testing.expectEqualStrings("1.1", after.news_seen.slice());
    try expect(after.tour_done and after.git_offered);
    try expect(after.accounts_that_answer.has("codex-2") and !after.accounts_that_answer.has("codex"));
    // And that window knows it now.
    try expect(!windows.there.current.tips.on and windows.there.current.tour_done and windows.there.current.git_offered);

    // Another tip there: both are had.
    windows.there.current.tips.seen.add("record");
    windows.there.save();
    windows.here.current.split_ratio = 0.6;
    windows.here.save();
    const last = try windows.next();
    try expect(last.tips.seen.has("tripo") and last.tips.seen.has("record"));
}

test "settings that another window is writing are not written over it, and go in on a later frame or at the end" {
    var windows = try TwoWindows.open();
    defer windows.close();
    for ([_]f32{ 0.5, 0.6 }) |ratio| {
        windows.here.current.split_ratio = ratio;
        var hung: whole_file_testing.Hung = try .begin(std.testing.io, windows.file);
        windows.here.save();
        const meanwhile = windows.next();
        hung.end(std.testing.io);
        try expect((try meanwhile).split_ratio != ratio);
        if (ratio == 0.5) windows.here.save() else windows.here.deinit();
        try std.testing.expectEqual(ratio, (try windows.next()).split_ratio);
    }
}

test "the switch of the tips set in this window holds against what another one wrote before" {
    var windows = try TwoWindows.open();
    defer windows.close();
    // Off there, which this window hears as it saves, and on again here.
    windows.there.current.tips.on = false;
    windows.there.save();
    windows.here.current.split_ratio = 0.5;
    windows.here.save();
    try expect(!windows.here.current.tips.on);
    windows.here.current.tips.on = true;
    windows.here.save();
    try expect((try windows.next()).tips.on);
    windows.there.current.split_ratio = 0.45;
    windows.there.save();
    try expect(windows.there.current.tips.on);
    // Off here, while the other one has it on and saves something else.
    windows.here.current.tips.on = false;
    windows.here.save();
    windows.there.current.split_ratio = 0.4;
    windows.there.save();
    try expect(!(try windows.next()).tips.on);
}

test "a file an older zigame wrote, which knows nothing of the tips, changes nothing about them here" {
    var windows = try TwoWindows.open();
    defer windows.close();
    windows.here.current.tips.on = false;
    windows.here.current.tips.seen.add("tripo");
    windows.here.current.news_seen = .of("1.1");
    windows.here.current.tour_done = true;
    windows.here.current.git_offered = true;
    windows.here.current.accounts_that_answer.add("codex-2");
    windows.here.save();
    try windows.tmp.dir.writeFile(std.testing.io, .{ .sub_path = settings.file_name, .data = "{\"split_ratio\": 0.4}" });
    windows.here.current.split_ratio = 0.5;
    windows.here.save();
    const after = try windows.next();
    try expect(!after.tips.on);
    try expect(after.tips.seen.has("tripo"));
    try std.testing.expectEqualStrings("1.1", after.news_seen.slice());
    try expect(after.tour_done and after.git_offered);
    try expect(after.accounts_that_answer.has("codex-2") and !after.accounts_that_answer.has("codex"));
}
