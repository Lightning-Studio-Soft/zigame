//! `zigame colorblind <dir> <picture.png>` on a real project.
const std = @import("std");
const args = @import("args.zig");
const berries = @import("../ops/color_ops_tests.zig").berries;
const color_commands = @import("color_commands.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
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
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Berries", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        const bytes = try berries();
        defer allocator.free(bytes);
        try session.project.writeFile("shot.png", bytes);
        return .{ .tmp = tmp, .session = session, .arena = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.arena.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// Run `zigame colorblind . <words>`: the exit code, and what it printed.
    fn run(self: *Fixture, words: []const []const u8) !u8 {
        self.output.clearRetainingCapacity();
        const arena = self.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "colorblind", "." }, words });
        return color_commands.run(arena, self.session, try args.parse(argv), &self.output.writer);
    }

    fn said(self: *Fixture, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.output.written(), text) != null) return;
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ text, self.output.written() });
        return error.NotSaid;
    }
};

test "zigame colorblind names the pairs, whose eyes they are for, and where the picture as they see it is" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{"shot.png"}));
    try fixture.said("shot.png: 120 x 80, 3 colour(s)\n");
    try fixture.said("alike to somebody who sees less green (deutan):\n  #5c8228 (");
    try fixture.said(" and #aa5a28 (4.2 %, around 90,60): ");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "shot.png", "see=deutan", "helped", "out=seen.png" }));
    try fixture.said("as they see it: ");
    try fixture.said("seen.png\n");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "shot.png", "--json" }));
    try fixture.said("\"alike\":[{\"to\":\"");
}

test "zigame colorblind says what a line that cannot be done needs" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 1), try fixture.run(&.{"gone.png"}));
    try fixture.said("gone.png is not in the project");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "shot.png", "see=cats" }));
    try fixture.said("see= is protan (less red), deutan (less green) or tritan (less blue)");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "shot.png", "helped" }));
    try fixture.said("say whose eyes with see=");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "shot.png", "other.png" }));
    try fixture.said("one word too many");
    try std.testing.expectError(error.MissingArgument, args.parse(&.{ "colorblind", "." }));
}
