//! `zigame player <dir> ls|set|bind|clear|once|reset` on a real project: what
//! a line changes is what the file beside the saves says and what `ls` prints,
//! and a line that cannot be done says why and changes nothing.
const std = @import("std");
const args = @import("args.zig");
const player_commands = @import("player_commands.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops_mod.Session,
    arena: std.heap.ArenaAllocator,
    output: std.Io.Writer.Allocating,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try ops_mod.Project.createWithOptions(allocator, buffer[0..length], "empty", "Buttons", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, buffer[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session, .arena = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.arena.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// Run `zigame player . <words>`: the exit code, and what it printed.
    fn run(self: *Fixture, words: []const []const u8) !u8 {
        self.output.clearRetainingCapacity();
        const arena = self.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "player", "." }, words });
        return player_commands.run(arena, self.session, try args.parse(argv), &self.output.writer);
    }

    fn said(self: *Fixture, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.output.written(), text) != null) return;
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ text, self.output.written() });
        return error.NotSaid;
    }

    /// The player's file as it is on the disk; "" when there is none.
    fn file(self: *Fixture) []const u8 {
        return self.session.project.readFile(self.arena.allocator(), "saves/player settings.json", 1 << 20) catch "";
    }
};

test "a control and an option from the command line are the player's own file, and ls marks them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try fixture.said("  Jump                  ");
    try fixture.said("Space");
    try fixture.said("text.size");
    try expect(std.mem.indexOf(u8, fixture.output.written(), " * ") == null);
    try std.testing.expectEqualStrings("", fixture.file());

    try expectEqual(@as(u8, 0), try fixture.run(&.{ "bind", "Jump", "K" }));
    try fixture.said("* K");
    try fixture.said("player settings.json");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "bind", "jump", "Right Shift", "slot=2" }));
    try fixture.said("K, Right Shift");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "text.size", "1.5" }));
    try fixture.said("text.size: 1.5");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "once", "jump", "on" }));
    try fixture.said("(pressed once)");
    const text = fixture.file();
    try expect(std.mem.indexOf(u8, text, "\"K\"") != null and std.mem.indexOf(u8, text, "\"text.size\"") != null);
    // Never the project's.
    const manifest = try fixture.session.project.readFile(fixture.arena.allocator(), "project.json", 1 << 20);
    try expect(std.mem.indexOf(u8, manifest, "\"K\"") == null);

    try expectEqual(@as(u8, 0), try fixture.run(&.{ "clear", "jump", "pad" }));
    try fixture.said("/ nothing");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "reset", "jump" }));
    try expect(std.mem.indexOf(u8, fixture.output.written(), "Jump                  *") == null);
    try fixture.said("text.size             1.5       *");
    try expectEqual(@as(u8, 0), try fixture.run(&.{"reset"}));
    try expect(std.mem.indexOf(u8, fixture.output.written(), "1.5       *") == null);
}

test "a key another control has asks for the way, and a line nobody can do changes nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The standard map has Space on jump and Left Ctrl on fire.
    try expect(try fixture.run(&.{ "bind", "fire", "Space" }) != 0);
    try fixture.said("Space is \"Jump\"'s already");
    try std.testing.expectEqualStrings("", fixture.file());
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "bind", "fire", "Space", "swap" }));
    try fixture.said("Space");
    const text = fixture.file();
    for ([_]struct { words: []const []const u8, why: []const u8 }{
        .{ .words = &.{ "bind", "jump", "Escape" }, .why = "opens the menu" },
        .{ .words = &.{ "bind", "fly", "F" }, .why = "no control called \"fly\"" },
        .{ .words = &.{ "set", "text.size", "huge" }, .why = "a number from 1 to 2" },
        .{ .words = &.{ "set", "text.colour", "1" }, .why = "no option called \"text.colour\"" },
    }) |line| {
        try expect(try fixture.run(line.words) != 0);
        try fixture.said(line.why);
    }
    try std.testing.expectEqualStrings(text, fixture.file());
    // A line of the wrong shape says what the action takes.
    try std.testing.expectError(error.MissingArgument, fixture.run(&.{ "bind", "jump" }));
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "bind", "jump", "K", "perhaps" }));
    try fixture.said("player bind takes");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "clear", "jump", "mouse" }));
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "once", "jump", "maybe" }));
}

test "a change that cannot be written is said, and the command has failed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A file where the folder of the saves would be: nothing can be put in it.
    try fixture.session.project.writeFile("saves", "in the way");
    for ([_][]const []const u8{ &.{ "bind", "Jump", "K" }, &.{ "set", "text.size", "1.5" }, &.{ "once", "jump", "on" }, &.{"reset"} }) |words| {
        try expectEqual(@as(u8, 1), try fixture.run(words));
        try fixture.said("player settings.json was not written (");
        try expect(std.mem.indexOf(u8, fixture.output.written(), "kept in") == null);
    }
    const json = try std.mem.concat(fixture.arena.allocator(), []const u8, &.{ &.{ "bind", "Jump", "K" }, &.{"--json"} });
    try expectEqual(@as(u8, 1), try fixture.run(json));
    try fixture.said("\"not_kept\":\"player settings.json was not written (");
    // Nothing was asked for: a look is no failure.
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));

    // Once it can be, what was changed before is in it too.
    try fixture.tmp.dir.deleteFile(std.testing.io, "saves");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "bind", "Jump", "K" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "text.size", "1.5" }));
    try fixture.said("kept in ");
    try expect(std.mem.indexOf(u8, fixture.file(), "\"K\"") != null);
}

test "two players' own settings are two rows of one file, and --json is the whole answer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "bind", "jump", "north", "player=2", "take" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "ls", "player=2", "--json" }));
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena.allocator(), fixture.output.written(), .{});
    try expectEqual(@as(i64, 2), answer.object.get("player").?.integer);
    var found = false;
    for (answer.object.get("controls").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("name").?.string, "Jump")) continue;
        found = true;
        try std.testing.expectEqualStrings("north", row.object.get("pad").?.array.items[0].string);
        try expect(row.object.get("changed").?.bool);
    }
    try expect(found);
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try expect(std.mem.indexOf(u8, fixture.output.written(), "Jump                  *") == null);
}
