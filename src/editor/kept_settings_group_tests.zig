//! Settings → Project details → "Kept from an older zigame"
//! (`kept_settings_group.zig`): which project has it, what a press does, and
//! where a press is refused. That its words are whole at every size is
//! `settings_pages_tests.zig`'s to say.
const std = @import("std");
const dvui = @import("dvui");
const behaviour = @import("../project/behaviour.zig");
const kept_group = @import("kept_settings_group.zig");
const Setting = @import("settings_catalog.zig").Setting;
const blur = @import("sheet_blur_tests.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The editor with Project details up.
const Bench = struct {
    editor: *blur.Editor,

    /// Over a new game whose `project.json` has `block` for its `behaviour`.
    fn open(block: ?[]const u8) !Bench {
        const self: Bench = .{ .editor = try blur.Editor.create("empty", 1280, 720, 1) };
        errdefer self.deinit();
        try self.write(block);
        try self.openSettings();
        return self;
    }

    fn deinit(self: Bench) void {
        self.editor.destroy();
    }

    fn write(self: Bench, block: ?[]const u8) !void {
        try self.editor.session.project.setManifestKey(allocator, behaviour.key, block);
    }

    fn openSettings(self: Bench) !void {
        const preview = &self.editor.scene.preview;
        preview.openSettings();
        preview.settings_sheet.go(.metadata, self.editor.session, allocator);
        try self.editor.frames(6);
    }

    fn hasSwitch(self: Bench, index: usize) bool {
        return self.editor.harness.window().tags.get(kept_group.switch_tags[index]) != null;
    }

    /// A press on the switch of the change at `index`.
    fn press(self: Bench, index: usize) !void {
        // From the top: the wheel looks for it further down.
        self.editor.scene.preview.settings_sheet.metadata_page.scroll.viewport.y = 0;
        try self.editor.frames(1);
        self.editor.scene.pass = .only;
        try self.editor.harness.wheelIntoView(&self.editor.scene, "metadata.viewport", kept_group.switch_tags[index], 0);
        try self.editor.click(kept_group.switch_tags[index]);
        try self.editor.frames(2);
    }

    /// Whether a text of the editor's says `words`.
    fn says(self: Bench, words: []const u8) !bool {
        self.editor.scene.pass = .only;
        var lint = try self.editor.harness.lintUi(&self.editor.scene, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        for (lint.dump.frame.widgets) |*widget| {
            if (std.mem.indexOf(u8, widget.text, words) != null) return true;
        }
        return false;
    }

    fn expectSays(self: Bench, words: []const u8) !void {
        if (try self.says(words)) return;
        std.debug.print("nothing says \"{s}\"\n", .{words});
        return error.NotSaid;
    }

    /// The names of the changes that are on.
    fn expectOn(self: Bench, names: []const []const u8) !void {
        const said: behaviour.Said = .in(self.editor.session.project.manifest());
        for (behaviour.rows()) |change| {
            errdefer std.debug.print("{s} is {s}\n", .{ change.name, if (said.isOn(change)) "on" else "off" });
            const wanted = for (names) |name| {
                if (std.mem.eql(u8, name, change.name)) break true;
            } else false;
            try expectEqual(wanted, said.isOn(change));
        }
    }

    fn strip(self: Bench) []const u8 {
        const preview = &self.editor.scene.preview;
        return preview.notice[0..preview.notice_len];
    }
};

test "kept_settings: a game of an older zigame's has a switch for each change since, saying what both ways do, and one of this version's has none" {
    const bench: Bench = try .open(null);
    defer bench.deinit();
    try expect(!bench.hasSwitch(0));
    try expect(!try bench.says(Setting.kept_behaviour.info().name));

    // The sheet follows the file: an upgrade was taken while it was open.
    try bench.write("{\"as\":\"1.0.0\"}");
    try bench.editor.frames(4);
    try bench.expectSays("This game was made with zigame 1.0.0. Where zigame does something else now, it stays as it was until you turn it on.");
    for (behaviour.table, 0..) |change, index| {
        try expect(bench.hasSwitch(index));
        try bench.expectSays(change.title);
        var buffer: [1024]u8 = undefined;
        const both = try std.fmt.bufPrint(&buffer, "On: {s}.\nOff, as before: {s}.", .{ change.now, change.before });
        // A dump keeps no more than the start of what a widget says.
        try bench.expectSays(both[0..@min(both.len, dvui.Debug.label_capture_max - 3)]);
    }
}

test "kept_settings: the rows are the table's, whatever joins it, and a change the game was made after has none" {
    const made_up = [_]behaviour.Change{
        .{ .name = "soft_landing", .title = "A soft landing", .since = "1.0.1", .now = "a fall ends softly", .before = "a fall ends hard" },
        .{ .name = "slow_doors", .title = "Slow doors", .since = "1.1.0", .now = "a door takes a second", .before = "a door opens at once" },
        .{ .name = "loud_rain", .title = "Rain indoors", .since = "1.1.0", .now = "rain is heard indoors", .before = "rain is heard outside" },
    };
    behaviour.pretended = &made_up;
    defer behaviour.pretended = &.{};
    const bench: Bench = try .open("{\"as\":\"1.0.1\"}");
    defer bench.deinit();
    try expect(!bench.hasSwitch(0) and bench.hasSwitch(1) and bench.hasSwitch(2));
    try expect(!try bench.says("A soft landing"));
    try bench.expectSays("Rain indoors");
    try bench.expectSays("On: rain is heard indoors.\nOff, as before: rain is heard outside.");
}

test "kept_settings: a press turns one change in project.json, as one edit in the op's words, and the last one stays to be turned back" {
    const bench: Bench = try .open("{\"as\":\"1.0.0\"}");
    defer bench.deinit();
    const edits = &bench.editor.scene.preview.direct_edits;
    try bench.expectOn(&.{});
    try bench.press(2);
    try bench.expectOn(&.{"online_menus"});
    try expectEqualStrings("Behaviour: online_menus is on", bench.strip());
    try expectEqual(1, edits.count());
    try bench.press(2);
    try bench.expectOn(&.{});
    try expectEqualStrings("Behaviour: online_menus is off", bench.strip());

    // All on: the file has nothing left to say, and the sheet still has them.
    for (0..behaviour.table.len) |index| try bench.press(index);
    try expect(bench.editor.session.project.manifest().behaviour == null);
    try bench.expectSays("This game was made with zigame 1.0.0.");
    try bench.press(0);
    try expect(!behaviour.of(bench.editor.session.project.manifest()).strict_save_keys);
    try bench.press(0);
    // The next time there is nothing to offer.
    try bench.openSettings();
    try expect(!bench.hasSwitch(0));
}

test "kept_settings: a press while the game plays changes nothing and says why, until the game stops" {
    const bench: Bench = try .open("{\"as\":\"1.0.0\"}");
    defer bench.deinit();
    try bench.editor.session.ops().setPlayState(.playing);
    try bench.press(0);
    try bench.expectOn(&.{});
    try expectEqual(0, bench.editor.scene.preview.direct_edits.count());
    try bench.expectSays("The game is playing; stop it first (a run keeps the behaviour it started with).");
    try bench.editor.session.ops().setPlayState(.stopped);
    try bench.editor.frames(2);
    try expect(!try bench.says(kept_group.while_playing));
    try bench.press(0);
    try bench.expectOn(&.{"strict_save_keys"});
}
