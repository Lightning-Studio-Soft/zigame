//! **`connect_itch`**: Connect itch.io
//! installs butler from a fake broth into the sandbox's tools folder when none
//! is found, and logs it in with the fake butler's `login`; it is the person's
//! — never an MCP tool, never proxied to another thread. The sheet drives the
//! same pieces from its frame (`publish_sheet_tests.zig`); these call the op.
//! Core tier: no socket, no browser, and no home but the sandbox's.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const publish_ops = @import("publish_ops.zig");
const mailbox_mod = @import("mailbox.zig");
const fixture = @import("gate14/fixture.zig");
const butler = @import("../package/publish_butler.zig");
const butler_install = @import("../package/butler_install.zig");
const blocking_io = @import("../util/blocking_io.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// A project whose machine has no butler anywhere: an empty PATH, a home and
/// a tools folder in the sandbox, a fake broth serving the fake butler for
/// this machine's channel, and a fake Windows that says itch corp. signed it.
const Machine = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    bin: []u8,
    home: []u8,
    tools: []u8,
    session: *Session,
    archive: []u8,
    pin_hex: [64]u8 = undefined,
    broth: fixture.FakeBroth = undefined,
    windows: fixture.FakeWindows = .{},

    fn init() !*Machine {
        const self = try allocator.create(Machine);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(sandbox);
        const root = try std.fs.path.join(allocator, &.{ sandbox, "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Connect", .{ .git = false });
        project.deinit();
        const bin = try std.fs.path.join(allocator, &.{ sandbox, "bin" });
        errdefer allocator.free(bin);
        try Dir.cwd().createDirPath(io, bin);
        const home = try std.fs.path.join(allocator, &.{ sandbox, "home" });
        errdefer allocator.free(home);
        try Dir.cwd().createDirPath(io, home);
        const tools = try std.fs.path.join(allocator, &.{ sandbox, "LocalAppData", "zigame", "tools" });
        errdefer allocator.free(tools);
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        const channel = butler_install.Channel.host() orelse return error.SkipZigTest;
        const archive = try fixture.fakeButlerArchive(allocator, sandbox, channel);
        self.* = .{ .tmp = tmp, .sandbox = sandbox, .root = root, .bin = bin, .home = home, .tools = tools, .session = session, .archive = archive };
        self.broth = .{ .channel = channel.key(), .version = "15.31.0", .archive = archive };
        session.publish_host = .{
            .env = fixture.envWithTools(bin, home, tools),
            .customize_windows_executable = false,
            .tools_env = .{},
            .fetch_runtimes = false,
            .broth = self.broth.fetcher(),
            .authenticode = self.windows.verifier(),
            .butler_pin = fixture.pinOf(archive, "15.31.0", &self.pin_hex),
        };
        return self;
    }

    fn deinit(self: *Machine) void {
        self.session.deinit();
        allocator.free(self.archive);
        allocator.free(self.tools);
        allocator.free(self.home);
        allocator.free(self.bin);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn installed(self: *const Machine) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.tools, butler_install.install_dir_name });
    }
};

test "connect_itch installs butler from itch.io when none is found, into the tools folder, then its login writes the key where butler is told" {
    const machine = try Machine.init();
    defer machine.deinit();

    // Install only: butler found nowhere, so it comes from broth.
    var first = try machine.session.ops().connectItch(allocator, .{ .login = false });
    defer first.deinit();
    if (first.problem.len > 0) std.debug.print("connect: {s}\n", .{first.problem});
    try expectEqualStrings("", first.problem);
    try expect(first.installed);
    try expectEqualStrings("15.31.0", first.version);
    try expect(first.proof.len > 0);
    const folder = try machine.installed();
    defer allocator.free(folder);
    try expect(std.mem.startsWith(u8, first.butler_path, folder));
    try expect(!first.logged_in);
    try expectEqual(@as(usize, 1), machine.broth.archive_calls);

    // The person finishes in the browser (the fake waits for this file).
    try fixture.finishLogin(allocator, folder);
    var second = try machine.session.ops().connectItch(allocator, .{});
    defer second.deinit();
    if (second.problem.len > 0) std.debug.print("connect: {s}\n", .{second.problem});
    try expect(second.ok());
    // Nothing downloaded again: the installed butler was found.
    try expect(!second.installed);
    try expectEqual(@as(usize, 1), machine.broth.archive_calls);
    try expectEqualStrings(fixture.fake_login_link, second.login_link);

    // The key is in the SANDBOX's home, where `--identity` pointed butler.
    const credentials = (try butler.credentialsPath(allocator, machine.session.publish_host.env.?)).?;
    defer allocator.free(credentials);
    try expect(butler.hasKey(io, credentials));
    const calls = try fixture.butlerCalls(allocator, folder);
    defer allocator.free(calls);
    const expected = try std.fmt.allocPrint(allocator, "login --identity {s}\n", .{credentials});
    defer allocator.free(expected);
    try expectEqualStrings(expected, calls);

    // Logged in now: a third Connect starts nothing.
    var third = try machine.session.ops().connectItch(allocator, .{});
    defer third.deinit();
    try expect(third.ok());
    const again = try fixture.butlerCalls(allocator, folder);
    defer allocator.free(again);
    try expectEqualStrings(expected, again);
}

test "connect_itch reports a refused install in words and keeps nothing; a login that ends without a key says so" {
    const machine = try Machine.init();
    defer machine.deinit();
    const channel = butler_install.Channel.host().?;
    if (channel.method() == .authenticode) {
        machine.windows.verdict = .unsigned;
    } else {
        machine.session.publish_host.butler_pin = .{ .version = "15.31.0", .sha256 = "00000000000000000000000000000000000000000000000000000000deadbeef" };
    }
    var refused = try machine.session.ops().connectItch(allocator, .{});
    defer refused.deinit();
    try expect(!refused.ok());
    try expect(!refused.installed);
    try expectEqualStrings("", refused.butler_path);
    try expect(std.mem.indexOf(u8, refused.problem, "nothing was kept") != null);
    const folder = try machine.installed();
    defer allocator.free(folder);
    try expect(if (Dir.cwd().access(io, folder, .{})) |_| false else |_| true);

    // Downloading switched off and no fake broth: said, nothing fetched.
    machine.session.publish_host.broth = null;
    machine.session.publish_host.fetch_butler = false;
    var off = try machine.session.ops().connectItch(allocator, .{});
    defer off.deinit();
    try expect(std.mem.indexOf(u8, off.problem, "switched off") != null);
}

test "connect_itch is the person's: never an MCP tool, never proxied, and it has a / door" {
    var forbidden = false;
    for (api.forbidden_tool_names) |name| {
        if (std.mem.eql(u8, name, "connect_itch")) forbidden = true;
    }
    try expect(forbidden);
    for (api.tools) |tool| try expect(!std.mem.eql(u8, tool.name, "connect_itch"));

    const machine = try Machine.init();
    defer machine.deinit();
    // The mailbox is how the MCP listener reaches the Session: its proxy
    // table has no connectItch, so it answers NotSupported without queueing.
    var mailbox = mailbox_mod.Mailbox.init(io, machine.session.ops());
    try expectError(error.NotSupported, mailbox.ops().connectItch(allocator, .{}));
    try expectError(error.NotSupported, mailbox.ops().uploadRelease(allocator, .{}));
    try expectEqual(@as(usize, 0), machine.broth.calls);
}

test "a login butler refuses ends with butler's own words, and no key" {
    // What butler 15.x does on Linux/macOS when its stdin is not a terminal.
    const machine = try Machine.init();
    defer machine.deinit();
    const refusing = if (builtin.os.tag == .windows)
        "@echo off\r\necho bailing out: No credentials and stdin is not a terminal - terminating. 1>&2\r\nexit /b 1\r\n"
    else
        "#!/bin/sh\necho 'bailing out: No credentials and stdin is not a terminal - terminating.' >&2\nexit 1\n";
    const name = fixture.fake_butler_name;
    const path = try std.fs.path.join(allocator, &.{ machine.bin, name });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = refusing });
    if (builtin.os.tag != .windows) {
        var directory = try Dir.cwd().openDir(io, machine.bin, .{});
        defer directory.close(io);
        try directory.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
    }

    const started = try publish_ops.startLogin(machine.session, allocator);
    const watch = switch (started) {
        .started => |running| running,
        else => return error.LoginNotStarted,
    };
    defer watch.destroy();
    waitWhileWaiting(watch, "the refusing butler to end");
    try expectEqual(publish_ops.LoginWatch.State.ended, watch.poll());
    var words_buffer: [256]u8 = undefined;
    try expect(std.mem.startsWith(u8, watch.words(&words_buffer), "No credentials and stdin is not a terminal"));

    // The op says the same, and that it is not connected.
    var report = try machine.session.ops().connectItch(allocator, .{});
    defer report.deinit();
    try expect(!report.ok());
    try expect(std.mem.indexOf(u8, report.problem, "stdin is not a terminal") != null);
}

test "a watched login shows butler's link while it waits, and ends when the key is written" {
    const machine = try Machine.init();
    defer machine.deinit();
    var first = try machine.session.ops().connectItch(allocator, .{ .login = false });
    defer first.deinit();
    try expect(first.installed);
    const folder = try machine.installed();
    defer allocator.free(folder);

    const started = try publish_ops.startLogin(machine.session, allocator);
    const watch = switch (started) {
        .started => |running| running,
        else => return error.LoginNotStarted,
    };
    defer watch.destroy();
    var link_buffer: [butler.max_link_bytes]u8 = undefined;
    var patience: Patience = .start(io, "the fake butler's link");
    while (watch.link(&link_buffer).len == 0) {
        _ = patience.due();
        try std.testing.expectEqual(publish_ops.LoginWatch.State.waiting, watch.poll());
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    try expectEqualStrings(fixture.fake_login_link, watch.link(&link_buffer));
    try expectEqual(publish_ops.LoginWatch.State.waiting, watch.poll());

    try fixture.finishLogin(allocator, folder);
    waitWhileWaiting(watch, "the fake butler to see the key");
    try expectEqual(publish_ops.LoginWatch.State.logged_in, watch.poll());
    try expect(try butler.loggedIn(allocator, io, machine.session.publish_host.env.?));
}

/// Waits, with no deadline, until the login child leaves `waiting`: the fake
/// butler is a process, and a busy machine starts it seconds late.
fn waitWhileWaiting(watch: *publish_ops.LoginWatch, what: []const u8) void {
    var patience: Patience = .start(io, what);
    while (watch.poll() == .waiting) {
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
}
