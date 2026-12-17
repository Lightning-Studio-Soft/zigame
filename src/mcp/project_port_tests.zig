//! **A launch leaves the project as it found it** (`project_port.launch`;
//! docs/PROJECT_FORMAT.md -> "The MCP port"). Finding F17 of the first-hour
//! walk (2026-12-05): the editor's and `zigame mcp`'s rewrite of `.mcp.json`,
//! `AGENTS.md` and `.claude/CLAUDE.md` on launch landed in the next turn's
//! checkpoint. Each test opens a committed project and asks `git status`.
const std = @import("std");
const project_port = @import("project_port.zig");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");
const project_mod = @import("../project/project.zig");
const agent_files = @import("../project/agent_files.zig");
const git_process = @import("../util/git_process.zig");
const port_owner = @import("port_owner.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const Server = server_mod.Server;

fn hasGit() bool {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A committed project whose `.mcp.json` names `port`, and ops behind it
/// that nothing calls.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    project: project_mod.Project,
    stub: *stub_ops.StubOps,

    fn init(port: u16) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Ports", .{ .git = true, .mcp_port = port });
        errdefer project.deinit();
        const stub = try stub_ops.StubOps.create(allocator, io);
        return .{ .tmp = tmp, .root = root, .project = project, .stub = stub };
    }

    fn deinit(self: *Fixture) void {
        self.stub.destroy();
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn launch(self: *Fixture, client: project_port.Client, port: u16) !project_port.Launched {
        return project_port.launch(allocator, &self.project, .{ .port = port, .io = io, .project_dir = self.root }, self.stub.ops(), client);
    }

    /// `git status --porcelain`: empty when the launch changed nothing.
    fn status(self: *Fixture) ![]u8 {
        const result = try git_process.run(allocator, io, self.root, &.{ "git", "status", "--porcelain" });
        defer allocator.free(result.stderr);
        return result.stdout;
    }

    /// The port `.mcp.json` names: where a terminal `claude` goes.
    fn mcpJsonPort(self: *Fixture) !?u16 {
        const bytes = try self.project.readFile(allocator, ".mcp.json", 16 * 1024);
        defer allocator.free(bytes);
        return agent_files.parseMcpPort(allocator, bytes);
    }
};

/// A port nothing listens on, below every system's ephemeral range (Linux
/// hands out 32768 and up, Windows and macOS 49152 and up). A port a server
/// just let go of from port 0 is NOT one: under the full suite another
/// test's bind to port 0 took it back before the launch did (verify --core,
/// 2026-12-05: "expected 48733, found 40133").
///
/// **The probe is a bare listen that never takes a connection.** It was a
/// `Server.start` and `stop`, and `stop` wakes its listener by connecting to
/// it: when the listener's end of that connection closed first (a loaded
/// machine runs the listener before the waker's close), that end held the
/// port in TIME-WAIT for a minute, and the launch's bind, without
/// SO_REUSEADDR, was refused (round lanes3, 2026-12-10: "expected 30488,
/// found 57721"; `ss` on such a port: `TIME-WAIT 127.0.0.1:24656
/// 127.0.0.1:47770`). A socket that only listened leaves nothing behind.
///
/// **Each call starts past the last port it handed out, from a random place
/// per process.** Shards of the test binary run at once with the same seed
/// (docs/TESTING.md -> "Shards"): a start taken from the seed alone gave them
/// all the same port, so one shard's launch found it held by another's.
fn freePort() !u16 {
    const first: u32 = 20000;
    const span: u32 = 12000;
    // 61 and 12000 share no factor, so the places walk through every port.
    var place: u32 = next_port_place orelse random: {
        var bytes: [4]u8 = undefined;
        io.random(&bytes);
        break :random std.mem.readInt(u32, &bytes, .little) % span;
    };
    defer next_port_place = place;
    var tried: u32 = 0;
    while (tried < 200) : (tried += 1) {
        const port: u16 = @intCast(first + (place * 61) % span);
        place = (place + 1) % span;
        // Windows lets a second bind share a listened port (`port_owner.zig`).
        if (port_owner.listening(.{ 127, 0, 0, 1 }, port)) continue;
        const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        var probe = address.listen(io, .{}) catch continue;
        probe.deinit(io);
        return port;
    }
    return error.NoFreePort;
}

/// Where `freePort` looks next; null until its first call picks a random place.
var next_port_place: ?u32 = null;

/// Threads that keep every core busy, as a full suite does (four streams'
/// suites on one machine, 2026-12-10).
const Load = struct {
    stop: std.atomic.Value(bool) = .init(false),
    threads: [32]?std.Thread = @splat(null),

    fn spin(self: *Load) void {
        var sum: u64 = 0;
        while (!self.stop.load(.acquire)) sum +%= 1;
        std.mem.doNotOptimizeAway(sum);
    }

    fn start(self: *Load) void {
        const cores = std.Thread.getCpuCount() catch 4;
        for (self.threads[0..@min(self.threads.len, cores + 4)]) |*slot| slot.* = std.Thread.spawn(.{}, spin, .{self}) catch null;
    }

    fn end(self: *Load) void {
        self.stop.store(true, .release);
        for (&self.threads) |*slot| if (slot.*) |thread| {
            thread.join();
            slot.* = null;
        };
    }
};

test "a port freePort hands out can be listened on at once, every time, with every core busy" {
    var load: Load = .{};
    load.start();
    defer load.end();
    // The old probe failed 1 to 4 of these 2,000 (TIME-WAIT on the port).
    const rounds = 2000;
    var taken: u32 = 0;
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        const port = try freePort();
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        var listener = address.listen(io, .{}) catch {
            taken += 1;
            continue;
        };
        listener.deinit(io);
    }
    if (taken > 0) std.debug.print("freePort: {d} of {d} ports could not be listened on at once\n", .{ taken, rounds });
    try testing.expectEqual(@as(u32, 0), taken);
}

test "freePort never hands out the same port twice in a row, whatever the seed every shard shares" {
    // Shards of the test binary run at once with the same seed: a start taken
    // from the seed alone gave every shard, and every call, the same port.
    const first = try freePort();
    const second = try freePort();
    try testing.expect(first != second);
}

fn expectClean(fixture: *Fixture, what: []const u8) !void {
    const status = try fixture.status();
    defer allocator.free(status);
    if (status.len != 0) {
        std.debug.print("{s} left the project changed:\n{s}", .{ what, status });
        return error.TreeChanged;
    }
}

test "the editor's launch binds the port .mcp.json names and leaves git status clean" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(try freePort());
    defer fixture.deinit();
    const named = (try fixture.mcpJsonPort()).?;

    const launched = try fixture.launch(.editor, 0);
    defer launched.server.stop();
    try testing.expectEqual(named, launched.server.port());
    try testing.expect(!launched.elsewhere);
    try expectClean(&fixture, "the editor's launch");
}

test "an editor whose port another program holds listens on a free one and still leaves git status clean" {
    // F17: the second editor moved to 4155 and rewrote three committed files.
    if (!hasGit()) return error.SkipZigTest;
    const other = try stub_ops.StubOps.create(allocator, io);
    defer other.destroy();
    const holder = try Server.start(allocator, .{ .port = 0, .io = io }, other.ops());
    defer holder.stop();
    var fixture = try Fixture.init(holder.port());
    defer fixture.deinit();

    const launched = try fixture.launch(.editor, 0);
    defer launched.server.stop();
    try testing.expect(launched.server.port() != holder.port());
    try testing.expect(launched.elsewhere);
    try testing.expectEqual(holder.port(), launched.files_port);
    try testing.expectEqual(holder.port(), (try fixture.mcpJsonPort()).?);
    try expectClean(&fixture, "an editor that had to move");
}

test "`zigame mcp` binds the port .mcp.json names, so a terminal `claude` finds it and git status stays clean" {
    // It listened on a random port and rewrote three committed files each start.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(try freePort());
    defer fixture.deinit();
    const named = (try fixture.mcpJsonPort()).?;

    const launched = try fixture.launch(.terminal, 0);
    defer launched.server.stop();
    try testing.expectEqual(named, launched.server.port());
    try testing.expectEqual(named, (try fixture.mcpJsonPort()).?);
    try expectClean(&fixture, "`zigame mcp`");
}

test "`zigame mcp` whose port another program holds writes the port it moved to, so the terminal still finds it" {
    if (!hasGit()) return error.SkipZigTest;
    const other = try stub_ops.StubOps.create(allocator, io);
    defer other.destroy();
    const holder = try Server.start(allocator, .{ .port = 0, .io = io }, other.ops());
    defer holder.stop();
    var fixture = try Fixture.init(holder.port());
    defer fixture.deinit();

    const launched = try fixture.launch(.terminal, 0);
    defer launched.server.stop();
    try testing.expect(launched.server.port() != holder.port());
    try testing.expect(!launched.elsewhere);
    try testing.expectEqual(launched.server.port(), (try fixture.mcpJsonPort()).?);
}
