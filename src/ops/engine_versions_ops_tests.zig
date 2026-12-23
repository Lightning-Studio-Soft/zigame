//! Tests for the engine versions' ops and what their doors answer: a store in
//! a temp folder, a network that writes down what it was asked.
const std = @import("std");
const ops_mod = @import("ops.zig");
const engine_versions_ops = @import("engine_versions_ops.zig");
const permissions = @import("../project/permissions.zig");
const engine_store = @import("../package/engine_store.zig");
const testing = @import("../package/engine_store_testing.zig");
const api = @import("api.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectSays(text: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, wanted) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, text });
    return error.NotSaid;
}

/// A session on a small project, with the fixture's store behind its ops and
/// this zigame calling itself 1.2.0.
const Bench = struct {
    fixture: testing.Fixture = undefined,
    session: *ops_mod.Session = undefined,

    fn init(self: *Bench) !void {
        try self.fixture.init();
        errdefer self.fixture.deinit();
        const root = try self.fixture.sandbox.join(&.{"proj"});
        defer allocator.free(root);
        {
            var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Old", .{ .git = false });
            defer project.deinit();
            try project.setManifestKey(allocator, "engine", "\"1.0.0\"");
        }
        self.session = try ops_mod.Session.open(allocator, io, root);
        self.session.engine_versions_host = .{
            .store = self.fixture.store(),
            .fetcher = self.fixture.net.fetcher(),
            .now_seconds = testing.now,
            .ours = "1.2.0",
        };
    }

    fn deinit(self: *Bench) void {
        self.session.deinit();
        self.fixture.deinit();
    }

    fn waitForFetch(self: *Bench) engine_store.Outcome {
        while (true) {
            if (self.session.engine_versions_host.job.?.outcome()) |outcome| return outcome;
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
    }
};

test "engine versions: listing names the project's version, what is here, and asks nobody" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const ops = bench.session.ops();
    const before = try ops.listEngines(allocator);
    defer allocator.free(before);
    try expectSays(before, "\"running\":\"1.2.0\"");
    try expectSays(before, "\"project\":\"1.0.0\"");
    try expectSays(before, "{\"version\":\"1.0.0\",\"state\":\"not_here\"");
    try expectSays(before, "{\"version\":\"1.2.0\",\"state\":\"running\"");
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine versions: the tool's fetch runs off the frame, says so, and the engine is then here" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const ops = bench.session.ops();
    var go_on: std.atomic.Value(bool) = .init(false);
    bench.fixture.net.go_on = &go_on;
    const started = try ops.fetchEngine(allocator, "1.0.0");
    defer allocator.free(started);
    try expectSays(started, "\"started\":true");
    const during = try ops.listEngines(allocator);
    defer allocator.free(during);
    try expectSays(during, "\"state\":\"downloading\"");
    // A second one waits its turn.
    const second = try ops.fetchEngine(allocator, "1.0.0");
    defer allocator.free(second);
    try expectSays(second, "still downloading");
    go_on.store(true, .release);
    try expectEqual(engine_store.Outcome.fetched, bench.waitForFetch());
    const after = try ops.listEngines(allocator);
    defer allocator.free(after);
    try expectSays(after, "{\"version\":\"1.0.0\",\"state\":\"kept\"");
    try expectSays(after, "\"state\":\"fetched\"");
    const again = try ops.fetchEngine(allocator, "1.0.0");
    defer allocator.free(again);
    try expectSays(again, "\"started\":false");
    try expectSays(again, "already on this machine");
    try expectEqual(1, bench.fixture.net.asked.items.len);
}

test "engine versions: a download under way ends with its session, and a version nobody released says so" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const ops = bench.session.ops();
    const nobody = try ops.fetchEngine(allocator, "1.0.9");
    defer allocator.free(nobody);
    const list = try testing.listOf(bench.fixture.arena.allocator(), &.{"1.0.1"}, testing.key_seed, testing.now + 100);
    defer allocator.free(list);
    _ = bench.waitForFetch();
    bench.fixture.net.list = list;
    const again = try ops.fetchEngine(allocator, "1.0.9");
    defer allocator.free(again);
    try expectEqual(engine_store.Outcome.unknown_version, bench.waitForFetch());
    const running = try ops.fetchEngine(allocator, "1.2.0");
    defer allocator.free(running);
    try expectSays(running, "running now");
    // The list came with the question, so the fix is offered now.
    const listed = try ops.listEngines(allocator);
    defer allocator.free(listed);
    try expectSays(listed, "\"patch\":\"1.0.1\"");
    const left = try ops.fetchEngine(allocator, "1.0.0");
    defer allocator.free(left);
}

test "engine versions: the agent's fetch asks on the card every time, and listing never does" {
    var asks = false;
    var lists = false;
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "fetch_engine")) asks = tool.requires_user_interaction and tool.mutates;
        if (std.mem.eql(u8, tool.name, "list_engines")) lists = !tool.requires_user_interaction and !tool.mutates;
    }
    try expect(asks);
    try expect(lists);
    try expect(!permissions.isRememberable(.{ .tool = "fetch_engine" }));
}

test "engine versions: the words say the size, the command and the fix, and what it takes to use it" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const store = fixture.store();
    const list = try testing.listOf(arena, &.{ "1.0.1", "1.1.0" }, testing.key_seed, testing.now + 100);
    defer allocator.free(list);
    fixture.net.list = list;
    _ = try store.refreshList(arena, .{ .fetcher = fixture.net.fetcher(), .version = "", .now_seconds = testing.now });
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try engine_versions_ops.writeReport(&out.writer, try engine_versions_ops.report(arena, &store, "1.2.0", .{ .root = fixture.sandbox.path(), .engine = "1.0.0" }));
    try expectSays(out.written(), "this project runs on zigame 1.0.0");
    try expectSays(out.written(), "1.0.0  not here (zigame engine fetch 1.0.0: 1 MB)");
    try expectSays(out.written(), "1.2.0  this zigame");
    try expectSays(out.written(), "zigame 1.0.1 fixes 1.0.0. Nothing takes it by itself");
    try expectEqual(219, engine_versions_ops.megabytes(219_324_992));
}

test "engine versions: a project another version runs says so, and is not offered the one that does not start" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.standIn();
    const store = fixture.store();
    const found = try engine_versions_ops.report(arena, &store, "1.2.0", .{ .root = fixture.sandbox.path(), .engine = "1.0.0" });
    try expectEqualStrings("1.0.0", found.project.?);
    try expectEqualStrings("1.0.1", found.stand_in.?);
    try expect(found.patch == null);
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try engine_versions_ops.writeReport(&out.writer, found);
    try expectSays(out.written(), "this project names zigame 1.0.0 and runs on 1.0.1 here");
    try expectSays(out.written(), "1.0.1  not here (zigame engine fetch 1.0.1: 1 MB)");
    try expect(std.mem.indexOf(u8, out.written(), "engine fetch 1.0.0") == null);
    try expect(std.mem.indexOf(u8, out.written(), "until 1.0.1 is here") == null);
    // A 1.0.0 that is here already still opens it, where it starts.
    const own = try testing.programOf("1.0.0", testing.target);
    defer allocator.free(own);
    try testing.writeProgram(try engine_store.programPath(arena, fixture.dir, "1.0.0", try testing.entryFor(arena, "1.0.0", own), testing.target), own);
    out.clearRetainingCapacity();
    try engine_versions_ops.writeReport(&out.writer, try engine_versions_ops.report(arena, &store, "1.2.0", .{ .root = fixture.sandbox.path(), .engine = "1.0.0" }));
    try expectSays(out.written(), "until 1.0.1 is here, the 1.0.0 on this machine opens it if this computer can start it");
}

test "engine versions: where another version runs the project's own, the agent's fetch and keep name the one they bring, and say why" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    try bench.fixture.standIn();
    bench.session.engine_versions_host.store = bench.fixture.store();
    const ops = bench.session.ops();
    const absent = try ops.keepEngine(allocator);
    defer allocator.free(absent);
    try expectSays(absent, "\"kept\":false,\"version\":\"1.0.1\"");
    try expectSays(absent, "This project names zigame 1.0.0");

    const started = try ops.fetchEngine(allocator, "1.0.0");
    defer allocator.free(started);
    try expectSays(started, "\"started\":true,\"version\":\"1.0.1\"");
    try expectSays(started, "This project names zigame 1.0.0");
    try expectEqual(engine_store.Outcome.fetched, bench.waitForFetch());
    const listed = try ops.listEngines(allocator);
    defer allocator.free(listed);
    try expectSays(listed, "\"stand_in\":\"1.0.1\"");
    try expectSays(listed, "{\"version\":\"1.0.1\",\"state\":\"kept\"");
    try expectSays(listed, "\"fetching\":{\"version\":\"1.0.1\",\"state\":\"fetched\"");

    const again = try ops.fetchEngine(allocator, "1.0.0");
    defer allocator.free(again);
    try expectSays(again, "\"started\":false,\"version\":\"1.0.1\"");
    try expectSays(again, "already on this machine");
    const kept = try ops.keepEngine(allocator);
    defer allocator.free(kept);
    try expectSays(kept, "\"kept\":true,\"version\":\"1.0.1\"");
}

test "engine versions: the editor says why an older project opened here" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const host = &bench.session.engine_versions_host;
    var buffer: [256]u8 = undefined;
    // This program is no release.
    try expectSays(engine_versions_ops.openingNote(bench.session, &buffer).?, "a development build of 1.2.0");
    host.released = true;
    try expectSays(engine_versions_ops.openingNote(bench.session, &buffer).?, "opened in zigame 1.2.0 this time: this project runs on zigame 1.0.0");
    host.store.?.pins = &.{};
    try expectSays(engine_versions_ops.openingNote(bench.session, &buffer).?, "knows no release of");
    // Its own version, and one from the future: nothing to say here.
    for ([_][]const u8{ "1.0.0", "0.9.0" }) |ours| {
        host.ours = ours;
        try expectEqual(null, engine_versions_ops.openingNote(bench.session, &buffer));
    }
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine versions: keep_engine asks for a version that is here, and says what it takes" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const ops = bench.session.ops();
    const absent = try ops.keepEngine(allocator);
    defer allocator.free(absent);
    try expectSays(absent, "\"kept\":false");
    try expectSays(absent, "fetch it first");
    try expectEqual(0, bench.fixture.net.asked.items.len);

    const bytes = (try bench.fixture.fetch("1.0.0")).bytes;
    const kept = try ops.keepEngine(allocator);
    defer allocator.free(kept);
    try expectSays(kept, "\"kept\":true");
    var size: [40]u8 = undefined;
    try expectSays(kept, try std.fmt.bufPrint(&size, "\"bytes\":{d}", .{bytes}));
    const listed = try ops.listEngines(allocator);
    defer allocator.free(listed);
    try expectSays(listed, "\"in_project\":true");
}
