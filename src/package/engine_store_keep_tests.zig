//! Tests for an engine kept in the project (`engine_store_keep.zig`): it opens
//! the project with no cache and no network, fetches nothing, and is in no
//! checkpoint and no packaged game.
const std = @import("std");
const keep_mod = @import("engine_store_keep.zig");
const store_mod = @import("engine_store.zig");
const list_mod = @import("engine_store_list.zig");
const start_mod = @import("engine_store_start.zig");
const bundle = @import("bundle.zig");
const testing = @import("engine_store_testing.zig");
const git_process = @import("../util/git_process.zig");
const project_mod = @import("../project/project.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Bench = struct {
    fixture: testing.Fixture = undefined,

    fn init(self: *Bench) !void {
        try self.fixture.init();
    }

    fn path(self: *Bench, parts: []const u8) ![]const u8 {
        return std.fs.path.join(self.fixture.arena.allocator(), &.{ self.fixture.sandbox.path(), parts });
    }

    fn project(self: *Bench, engine: []const u8) ![]const u8 {
        const root = try self.path("game");
        try testing.writeFile(try self.path("game/project.json"), try std.fmt.allocPrint(self.fixture.arena.allocator(), "{{\"name\":\"Game\",\"engine\":\"{s}\"}}", .{engine}));
        return root;
    }

    fn keep(self: *Bench, root: []const u8) !keep_mod.Kept {
        const store = self.fixture.store();
        return keep_mod.keep(&store, self.fixture.arena.allocator(), root);
    }

    /// What a 1.2.0 release on another computer decides: no cache, no list.
    fn decideElsewhere(self: *Bench, root: []const u8) !start_mod.Decision {
        var store = self.fixture.store();
        store.dir = try self.path("another computer/engines");
        return start_mod.decide(self.fixture.arena.allocator(), &store, .{ .dir = root, .ours = "1.2.0", .released = true });
    }
};

test "engine keep: kept, then no cache and no network, the project still opens in its version" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.fixture.deinit();
    const root = try bench.project("1.0.0");
    // Keeping is not a way around asking: nothing is fetched for it.
    const absent = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.not_here, absent.outcome);
    try expect(absent.bytes > 0);
    try expectEqual(0, bench.fixture.net.asked.items.len);
    try expect(!testing.exists(try bench.path("game/.zigame")));

    const fetched = try bench.fixture.fetch("1.0.0");
    const kept = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.kept, kept.outcome);
    try expectEqual(fetched.bytes, kept.bytes);
    try expect(std.mem.startsWith(u8, kept.path, root));
    try expectEqual(keep_mod.Outcome.already, (try bench.keep(root)).outcome);

    bench.fixture.net.offline = true;
    const engine = (try bench.decideElsewhere(root)).start;
    try expectEqualStrings(kept.path, engine.path);
    try expectEqual(store_mod.Where.project, engine.where);
    try expectEqual(1, bench.fixture.net.asked.items.len);

    // A project is something people clone: its engine is checked like any.
    try testing.writeProgram(kept.path, "\x7fELF something else");
    try expect(try bench.decideElsewhere(root) == .damaged);
}

test "engine keep: a version only the signed list names is still proven without the list" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.fixture.deinit();
    const list = try testing.listOf(bench.fixture.arena.allocator(), &.{"1.0.1"}, testing.key_seed, testing.now + 100);
    defer allocator.free(list);
    bench.fixture.net.list = list;
    const root = try bench.project("1.0.1");
    try expectEqual(keep_mod.Outcome.unknown_version, (try bench.keep(root)).outcome);
    try expectEqual(store_mod.Outcome.fetched, (try bench.fixture.fetch("1.0.1")).outcome);
    const kept = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.kept, kept.outcome);
    try expectEqualStrings("1.0.1", (try bench.decideElsewhere(root)).start.version);
    // Without the proof nothing vouches for it.
    const proof = try std.fs.path.join(bench.fixture.arena.allocator(), &.{ std.fs.path.dirname(kept.path).?, list_mod.file_name });
    try std.Io.Dir.cwd().deleteFile(io, proof);
    try expectEqual(start_mod.Reason.never_released, (try bench.decideElsewhere(root)).here.reason);
}

test "engine keep: no checkpoint and no packaged game holds it" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.fixture.deinit();
    const arena = bench.fixture.arena.allocator();
    const root = try bench.path("game");
    {
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{});
        defer project.deinit();
        try project.setManifestKey(allocator, "engine", "\"1.0.0\"");
    }
    // The worst case: a project whose own .gitignore no longer names .zigame/.
    try testing.writeFile(try bench.path("game/.gitignore"), "dist/\n");
    _ = try bench.fixture.fetch("1.0.0");
    const kept = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.kept, kept.outcome);

    const listed = try git_process.run(arena, io, root, &.{ "git", "ls-files", "--others", "--exclude-standard" });
    try expect(std.mem.indexOf(u8, listed.stdout, "engine/") == null);
    // Both the folder and the browser's archive ask this one rule.
    var parts = std.mem.splitScalar(u8, store_mod.project_dir, '/');
    const top = parts.first();
    try expect(bundle.isSkipped(top, 0));
    try expect(bundle.isSkipped(top, 3));
}

test "engine keep: where another version runs the project's own, that one is kept and named" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.fixture.deinit();
    const root = try bench.project("1.0.0");
    // 1.0.0 was kept before 1.0.1 stood in for it.
    _ = try bench.fixture.fetch("1.0.0");
    try expectEqual(keep_mod.Outcome.kept, (try bench.keep(root)).outcome);
    try bench.fixture.standIn();
    const absent = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.not_here, absent.outcome);
    try expectEqualStrings("1.0.1", absent.version);
    try expectEqualStrings("1.0.0", absent.named);

    try expectEqual(store_mod.Outcome.fetched, (try bench.fixture.fetch("1.0.1")).outcome);
    const kept = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.kept, kept.outcome);
    try expectEqualStrings("1.0.1", kept.version);
    try expectEqualStrings("1.0.1", (try bench.decideElsewhere(root)).start.version);
    const again = try bench.keep(root);
    try expectEqual(keep_mod.Outcome.already, again.outcome);
    try expectEqualStrings("1.0.1", again.version);
}

test "engine keep: the project's own version stays kept on a CPU it starts on, and gives way once the other is here" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.fixture.deinit();
    const arena = bench.fixture.arena.allocator();
    const root = try bench.project("1.0.0");
    _ = try bench.fixture.fetch("1.0.0");
    _ = try bench.keep(root);
    try bench.fixture.standIn();
    var store = bench.fixture.store();
    store.cpu = testing.new_cpu;
    const here = try keep_mod.keep(&store, arena, root);
    try expectEqual(keep_mod.Outcome.already, here.outcome);
    try expectEqualStrings("1.0.0", here.version);
    _ = try bench.fixture.fetch("1.0.1");
    const kept = try keep_mod.keep(&store, arena, root);
    try expectEqual(keep_mod.Outcome.kept, kept.outcome);
    try expectEqualStrings("1.0.1", kept.version);
}
