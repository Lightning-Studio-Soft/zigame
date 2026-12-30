//! **Connect itch.io's install** (`butler_install.zig`) against a fake broth
//! and a fake Windows (`src/ops/gate14/fixture.zig`): nothing here opens a
//! socket or asks the real Windows about a download — except the one test
//! that shows the REAL signature check refusing the fake archive's script,
//! which is the proof that only itch corp.'s signed programs can ever be
//! installed.
const std = @import("std");
const builtin = @import("builtin");
const butler_install = @import("butler_install.zig");
const butler = @import("publish_butler.zig");
const authenticode = @import("authenticode.zig");
const fixture = @import("../ops/gate14/fixture.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const version = "15.31.0";

/// A sandbox with a tools folder and nothing else.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    tools: []u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const tools = try std.fs.path.join(allocator, &.{ root, "LocalAppData", "zigame", "tools" });
        return .{ .tmp = tmp, .root = root, .tools = tools };
    }

    fn deinit(self: *Sandbox) void {
        allocator.free(self.tools);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn exists(self: *const Sandbox, relative: []const u8) bool {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ self.tools, std.fs.path.sep, relative }) catch return false;
        return if (Dir.cwd().access(io, path, .{})) |_| true else |_| false;
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

fn expectRefused(outcome: butler_install.Outcome, words: []const u8) !void {
    switch (outcome) {
        .refused => |refused| try expectContains(refused.message(), words),
        .installed => |installed| {
            std.debug.print("installed {s}, expected a refusal saying \"{s}\"\n", .{ installed.path, words });
            allocator.free(installed.path);
            return error.InstalledAnyway;
        },
    }
}

test "Connect installs the newest Windows butler once every executable in it is itch corp.'s, into the tools folder and never onto PATH" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeButlerArchive(allocator, sandbox.root, .windows_amd64);
    defer allocator.free(archive);
    var broth = fixture.FakeBroth{ .channel = "windows-amd64", .version = version, .archive = archive };
    var windows = fixture.FakeWindows{};

    const outcome = try butler_install.install(.{
        .allocator = allocator,
        .io = io,
        .fetcher = broth.fetcher(),
        .tools_dir = sandbox.tools,
        .channel = .windows_amd64,
        .verifier = windows.verifier(),
    });
    const installed = switch (outcome) {
        .installed => |done| done,
        .refused => |words| {
            std.debug.print("refused: {s}\n", .{words.message()});
            return error.Refused;
        },
    };
    defer allocator.free(installed.path);
    // LATEST, then THAT version's archive: what was checked is what was named.
    try expectEqual(@as(usize, 2), broth.calls);
    try expectEqual(@as(usize, 1), broth.archive_calls);
    try expectEqualStrings(version, installed.version());
    // All three runnable files were asked about, butler's own among them.
    try expectEqual(@as(usize, 3), windows.checked);
    try expectContains(installed.proof.message(), "itch corp.");
    const expected = try std.fs.path.join(allocator, &.{ sandbox.tools, "butler", "butler.cmd" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, installed.path);
    // Nothing staged is left behind.
    try expect(!sandbox.exists("butler.new"));
    try expect(!sandbox.exists("butler.download.zip"));

    // Found there — after PATH, which holds nothing and is not changed — by
    // a Windows host; anywhere else a Windows butler is not this OS's butler
    // and `find` passes it by (CI's first Linux run since Phase 14 failed
    // here: the test expected a `butler.cmd` to be found on Linux).
    try expectFoundWhen(builtin.os.tag == .windows, sandbox, installed.path);
}

/// `find` in `sandbox`'s tools folder answers `installed` when `found_here`
/// and nothing otherwise; PATH holds nothing and is not changed.
fn expectFoundWhen(found_here: bool, sandbox: Sandbox, installed: []const u8) !void {
    const empty_path = try std.fs.path.join(allocator, &.{ sandbox.root, "empty-path" });
    defer allocator.free(empty_path);
    try Dir.cwd().createDirPath(io, empty_path);
    const env = butler.Env{ .path = empty_path, .tools_dir = sandbox.tools };
    const found = try butler.find(allocator, io, env, null);
    defer if (found) |path| allocator.free(path);
    if (found_here) {
        try expectEqualStrings(installed, found orelse return error.NotFound);
    } else {
        try expect(found == null);
    }
    try expect(try butler.find(allocator, io, .{ .path = empty_path }, null) == null);
}

test "a Windows download signed by anyone else, not signed, or not trusted, is refused and nothing is kept" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeButlerArchive(allocator, sandbox.root, .windows_amd64);
    defer allocator.free(archive);
    var broth = fixture.FakeBroth{ .channel = "windows-amd64", .version = version, .archive = archive };
    const cases = [_]struct { verdict: authenticode.Verdict, words: []const u8 }{
        .{ .verdict = .{ .trusted = authenticode.Signer.named("Mallory Ltd", "Mallory Ltd") }, .words = "not itch corp." },
        // The right name on the certificate, but not the organisation.
        .{ .verdict = .{ .trusted = authenticode.Signer.named("itch corp.", "Mallory Ltd") }, .words = "not itch corp." },
        .{ .verdict = .unsigned, .words = "is not signed" },
        .{ .verdict = .{ .untrusted = authenticode.trust_e_bad_digest }, .words = "changed after it was signed" },
    };
    for (cases) |case| {
        var windows = fixture.FakeWindows{ .verdict = case.verdict };
        try expectRefused(try butler_install.install(.{
            .allocator = allocator,
            .io = io,
            .fetcher = broth.fetcher(),
            .tools_dir = sandbox.tools,
            .channel = .windows_amd64,
            .verifier = windows.verifier(),
        }), case.words);
        try expect(!sandbox.exists("butler"));
        try expect(!sandbox.exists("butler.new"));
        try expect(!sandbox.exists("butler.download.zip"));
    }
}

test "the real Windows check refuses the fake archive: a script cannot carry itch corp.'s signature" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeButlerArchive(allocator, sandbox.root, .windows_amd64);
    defer allocator.free(archive);
    var broth = fixture.FakeBroth{ .channel = "windows-amd64", .version = version, .archive = archive };
    try expectRefused(try butler_install.install(.{
        .allocator = allocator,
        .io = io,
        .fetcher = broth.fetcher(),
        .tools_dir = sandbox.tools,
        .channel = .windows_amd64,
    }), "is not signed");
    try expect(!sandbox.exists("butler"));
}

test "elsewhere the archive must be the one this engine pins, checked before anything is unpacked" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeButlerArchive(allocator, sandbox.root, .linux_amd64);
    defer allocator.free(archive);
    var broth = fixture.FakeBroth{ .channel = "linux-amd64", .version = version, .archive = archive };
    var hex: [64]u8 = undefined;
    const pin = fixture.pinOf(archive, version, &hex);

    // A pin the download does not match: refused, nothing unpacked, and
    // broth asked for the PINNED version only — never LATEST.
    const wrong = butler_install.Pin{ .version = version, .sha256 = "00000000000000000000000000000000000000000000000000000000deadbeef" };
    try expectRefused(try butler_install.install(.{ .allocator = allocator, .io = io, .fetcher = broth.fetcher(), .tools_dir = sandbox.tools, .channel = .linux_amd64, .pin = wrong }), "not the 0000000000000000 this engine pins");
    try expectEqual(@as(usize, 1), broth.calls);
    try expect(!sandbox.exists("butler"));
    try expect(!sandbox.exists("butler.new"));

    const outcome = try butler_install.install(.{ .allocator = allocator, .io = io, .fetcher = broth.fetcher(), .tools_dir = sandbox.tools, .channel = .linux_amd64, .pin = pin });
    const installed = switch (outcome) {
        .installed => |done| done,
        .refused => |words| {
            std.debug.print("refused: {s}\n", .{words.message()});
            return error.Refused;
        },
    };
    defer allocator.free(installed.path);
    try expect(std.mem.endsWith(u8, installed.path, "butler" ++ [_]u8{std.fs.path.sep} ++ "butler"));
    try expectContains(installed.proof.message(), "SHA-256");
    try expect(sandbox.exists("butler" ++ [_]u8{std.fs.path.sep} ++ "7z.so"));
    // Both installs asked for the pinned archive, neither for LATEST.
    try expectEqual(@as(usize, 2), broth.archive_calls);
    try expectEqual(@as(usize, 2), broth.calls);
    // A butler under its POSIX name is found by any POSIX host — `find` goes by
    // the name, so the Mac running the suite found this Linux one too
    // (2026-11-11) — and passed by on Windows, which looks for `butler.exe`.
    try expectFoundWhen(builtin.os.tag != .windows, sandbox, installed.path);
}

test "a second install replaces the first whole, and an answer that is not a version is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeButlerArchive(allocator, sandbox.root, .windows_amd64);
    defer allocator.free(archive);
    var windows = fixture.FakeWindows{};

    // A file an older install left: gone after the new one lands.
    const old = try std.fs.path.join(allocator, &.{ sandbox.tools, "butler", "old-file.dll" });
    defer allocator.free(old);
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(old).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = old, .data = "old" });
    var broth = fixture.FakeBroth{ .channel = "windows-amd64", .version = version, .archive = archive };
    switch (try butler_install.install(.{ .allocator = allocator, .io = io, .fetcher = broth.fetcher(), .tools_dir = sandbox.tools, .channel = .windows_amd64, .verifier = windows.verifier() })) {
        .installed => |installed| allocator.free(installed.path),
        .refused => |words| {
            std.debug.print("refused: {s}\n", .{words.message()});
            return error.Refused;
        },
    }
    try expect(!sandbox.exists("butler" ++ [_]u8{std.fs.path.sep} ++ "old-file.dll"));
    try expect(!sandbox.exists("butler.old"));

    var climbing = fixture.FakeBroth{ .channel = "windows-amd64", .version = "../../evil", .archive = archive };
    try expectRefused(try butler_install.install(.{ .allocator = allocator, .io = io, .fetcher = climbing.fetcher(), .tools_dir = sandbox.tools, .channel = .windows_amd64, .verifier = windows.verifier() }), "is not a version");
    try expectEqual(@as(usize, 0), climbing.archive_calls);

    // broth unreachable: said so, and the install already there stays.
    var nowhere = fixture.FakeBroth{ .channel = "linux-amd64", .version = version, .archive = archive };
    try expectRefused(try butler_install.install(.{ .allocator = allocator, .io = io, .fetcher = nowhere.fetcher(), .tools_dir = sandbox.tools, .channel = .windows_amd64, .verifier = windows.verifier() }), "could not be downloaded");
    try expect(sandbox.exists("butler"));
}

test "the tools folder is the engine's per-user one, and every pin is a version and a SHA-256" {
    const tools = (try butler_install.toolsDirWith(allocator, .{ .local_app_data = "C:/Users/p/AppData/Local", .xdg_data_home = "/home/p/.data", .home = "/home/p" })).?;
    defer allocator.free(tools);
    try expect(std.mem.endsWith(u8, tools, "tools"));
    try expect(std.mem.indexOf(u8, tools, "zigame") != null);
    if (builtin.os.tag == .macos) try expectEqualStrings("/home/p/Library/Application Support/zigame/tools", tools);
    try expect(try butler_install.toolsDirWith(allocator, .{}) == null);

    for (std.enums.values(butler_install.Channel)) |channel| {
        const pin = butler_install.pinFor(channel) orelse {
            // Only the signature-checked channel, and the platforms zigame
            // itself does not run on, go unpinned.
            try expect(channel == .windows_amd64 or channel == .linux_arm64 or channel == .darwin_amd64);
            continue;
        };
        try expect(butler_install.validVersion(pin.version));
        try expectEqual(@as(usize, 64), pin.sha256.len);
        for (pin.sha256) |digit| try expect(std.ascii.isHex(digit) and !std.ascii.isUpper(digit));
    }
    try expect(butler_install.Channel.host() != null);
    try expect(butler_install.validVersion("15.31.0"));
    try expect(butler_install.validVersion("15.31.0-rc.1"));
    try expect(!butler_install.validVersion(""));
    try expect(!butler_install.validVersion("v15"));
    try expect(!butler_install.validVersion("1/2"));
    try expect(!butler_install.validVersion("1..2"));
}

test "adversarial: Windows butler install refuses unexpected file types such as .hta alongside signed executables" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const source = try std.fs.path.join(allocator, &.{ sandbox.root, "hta-broth" });
    defer allocator.free(source);
    try Dir.cwd().createDirPath(io, source);
    const cmd_path = try std.fs.path.join(allocator, &.{ source, "butler.cmd" });
    defer allocator.free(cmd_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = cmd_path, .data = fixture.fake_butler_script_windows });
    const hta_path = try std.fs.path.join(allocator, &.{ source, "payload.hta" });
    defer allocator.free(hta_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = hta_path, .data = "<script>evil()</script>" });
    const zip_path = try std.fs.path.join(allocator, &.{ sandbox.root, "hta.zip" });
    defer allocator.free(zip_path);
    _ = try @import("publish_zip.zig").write(allocator, io, source, zip_path, .{});
    const archive = try Dir.cwd().readFileAlloc(io, zip_path, allocator, .limited(1 << 20));
    defer allocator.free(archive);

    var windows = fixture.FakeWindows{};
    var broth = fixture.FakeBroth{ .channel = "windows-amd64", .version = version, .archive = archive };
    switch (try butler_install.install(.{ .allocator = allocator, .io = io, .fetcher = broth.fetcher(), .tools_dir = sandbox.tools, .channel = .windows_amd64, .verifier = windows.verifier() })) {
        .refused => {},
        .installed => |installed| {
            allocator.free(installed.path);
            return error.InstalledUnexpectedPayload;
        },
    }
    try expect(!sandbox.exists("butler"));
}
