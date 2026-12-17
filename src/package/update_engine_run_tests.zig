//! Tests for the edges of an editor session and the command line's doors
//! (`update_engine_run.zig`): `zigame update apply` and `rollback`, an
//! editor's start putting a waiting update in place, and a second editor of
//! the same install holding the swap off. Every install is a temp folder,
//! the network is a fake, and nothing starts a program.
const std = @import("std");
const engine = @import("update_engine.zig");
const run = @import("update_engine_run.zig");
const testing_support = @import("update_engine_testing.zig");
const sign = @import("manifest_sign.zig");

const Kind = engine.Kind;
const Sandbox = testing_support.Sandbox;
const FakeNet = testing_support.FakeNet;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// An install of `kind` running 1.1.0, a release of 1.2.0 served by a fake
/// network, and what a command printed.
const World = struct {
    sandbox: Sandbox,
    found: engine.Found,
    net: FakeNet = .{},
    app_check: testing_support.FakeAppCheck = .{},
    public: sign.PublicText = undefined,
    words: std.Io.Writer.Allocating,

    fn init(kind: Kind, list: testing_support.ListOptions) !*World {
        const world = try allocator.create(World);
        errdefer allocator.destroy(world);
        world.* = .{
            .sandbox = try Sandbox.init(),
            .found = undefined,
            .words = .init(allocator),
        };
        errdefer world.sandbox.deinit();
        world.found = .{ .install = try testing_support.installed(&world.sandbox, kind, "1.1.0") };
        try testing_support.serveRelease(&world.net, &world.sandbox, kind, "1.2.0", list);
        world.public = try testing_support.testPublic(7);
        return world;
    }

    fn install(self: *World) *const engine.Install {
        return &self.found.install;
    }

    fn options(self: *World) run.CommandOptions {
        return .{
            .allocator = allocator,
            .io = io,
            .found = &self.found,
            .fetcher = self.net.fetcher(),
            .public_key = &self.public,
            .manifest_url = testing_support.list_url,
            .current_version = "1.1.0",
            .app_check = self.app_check.check(),
        };
    }

    fn apply(self: *World) !bool {
        return run.applyCommand(self.options(), &self.words.writer);
    }

    fn rollback(self: *World) !bool {
        return run.rollbackCommand(self.options(), &self.words.writer);
    }

    fn said(self: *World) []const u8 {
        return self.words.written();
    }

    /// What the program in place says it is.
    fn live(self: *World) ![]u8 {
        return testing_support.labelOf(self.install(), self.install().parent);
    }

    fn expectLive(self: *World, expected: []const u8) !void {
        const label = try self.live();
        defer allocator.free(label);
        try expectEqualStrings(expected, label);
    }

    /// The program in place can be started: its executable bit came through
    /// the download, the unpacking and the swap (POSIX; Windows has none, and
    /// a Windows install's zip carries none, so a POSIX run of its case skips).
    fn expectRunnable(self: *World) !void {
        if (!std.Io.File.Permissions.has_executable_bit) return;
        switch (self.install().kind) {
            .windows_folder, .windows_msi => return,
            else => {},
        }
        const program = try self.install().programIn(allocator, self.install().parent);
        defer allocator.free(program);
        const stat = try std.Io.Dir.cwd().statFile(io, program, .{});
        try expect(stat.permissions.toMode() & 0o100 != 0);
    }

    fn has(self: *World, name: []const u8) bool {
        const path = self.install().workPath(allocator, name) catch return false;
        defer allocator.free(path);
        return testing_support.exists(path);
    }

    fn deinit(self: *World) void {
        self.words.deinit();
        self.net.deinit();
        self.found.deinit(allocator);
        self.sandbox.deinit();
        allocator.destroy(self);
    }
};

test "update apply puts a checked download in place when no editor is open, and rollback puts the old one back" {
    for ([_]Kind{ .windows_folder, .linux_folder, .linux_appimage, .macos_app }) |kind| {
        const world = try World.init(kind, .{});
        defer world.deinit();
        try expect(try world.apply());
        try expect(contains(world.said(), "zigame 1.2.0 is in place"));
        try world.expectLive("1.2.0");
        try world.expectRunnable();
        try expect(!world.has(engine.pending_name));

        try expect(try world.rollback());
        try expect(contains(world.said(), "Going back to zigame 1.1.0"));
        try world.expectLive("1.1.0");
        try world.expectRunnable();
    }
}

test "update apply with an editor of the install open stages it, and that editor's next start puts it in place" {
    const world = try World.init(.windows_folder, .{});
    defer world.deinit();
    // An editor of the install holds the in-use lock shared.
    var editor_lock = (try engine.takeLock(allocator, io, world.install().work, engine.in_use_lock_name, .shared)).?;
    try expect(try world.apply());
    try expect(contains(world.said(), "goes in when the editor starts next"));
    try world.expectLive("1.1.0");
    try expect(world.has(engine.pending_name));
    editor_lock.close(io);

    // The next editor start: alone, it swaps and asks to be started again.
    // (The edge borrows the world's install: no `edge.deinit`.)
    var edge: run.Edge = .{ .allocator = allocator, .io = io, .found = world.found, .current_version = "1.1.0", .public_key = &world.public };
    try expectEqual(run.Before.relaunch, edge.begin());
    try world.expectLive("1.2.0");
    edge.close();
}

test "update apply refuses a list another key signed, and changes nothing" {
    const world = try World.init(.windows_folder, .{ .key_seed = 9 });
    defer world.deinit();
    try expect(!try world.apply());
    try expect(contains(world.said(), "was not updated"));
    try world.expectLive("1.1.0");
    try expect(!world.has(engine.pending_name));
    // The download was never asked for.
    try expectEqual(@as(usize, 1), world.net.asked.items.len);
}

test "update apply on a copy that is no download says so and asks the network nothing" {
    var net: FakeNet = .{};
    defer net.deinit();
    const found: engine.Found = .{ .none = .other_layout };
    var words: std.Io.Writer.Allocating = .init(allocator);
    defer words.deinit();
    try expect(!try run.applyCommand(.{ .allocator = allocator, .io = io, .found = &found, .fetcher = net.fetcher() }, &words.writer));
    try expect(contains(words.written(), "updates by hand"));
    try expectEqual(@as(usize, 0), net.asked.items.len);
}

test "update rollback with no earlier version kept says so" {
    const world = try World.init(.linux_folder, .{});
    defer world.deinit();
    try expect(!try world.rollback());
    try expect(contains(world.said(), "No earlier zigame is kept"));
    try world.expectLive("1.1.0");
}

test "an editor start with nothing waiting opens, and a second editor of the install holds the swap off" {
    const world = try World.init(.linux_folder, .{});
    defer world.deinit();
    var first: run.Edge = .{ .allocator = allocator, .io = io, .found = world.found };
    try expectEqual(run.Before.run, first.begin());
    try expect(first.lock != null);
    try expect(!first.othersOpen());

    var second: run.Edge = .{ .allocator = allocator, .io = io, .found = world.found };
    try expectEqual(run.Before.run, second.begin());
    try expect(first.othersOpen());
    // While both are open, a command stages but does not swap.
    try expect(try world.apply());
    try world.expectLive("1.1.0");

    second.close();
    try expect(!first.othersOpen());
    first.close();
}
