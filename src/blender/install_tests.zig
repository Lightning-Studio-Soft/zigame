//! Installing Blender (`install.zig`) against a fake blender.org
//! (`src/ops/gate23/fixture.zig`): the pin is checked before a byte is kept,
//! the release lands in the tools folder with its top folder flattened, and
//! the pins themselves are versions and SHA-256s.
const std = @import("std");
const builtin = @import("builtin");
const install = @import("install.zig");
const discover = @import("discover.zig");
const fixture = @import("../ops/gate23/fixture.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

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

fn expectRefused(outcome: install.Outcome, words: []const u8) !void {
    switch (outcome) {
        .refused => |refused| try expectContains(refused.message(), words),
        .installed => |installed| {
            std.debug.print("installed {s}, expected a refusal saying \"{s}\"\n", .{ installed.path, words });
            allocator.free(installed.path);
            return error.InstalledAnyway;
        },
    }
}

test "the pinned release installs into the tools folder, flattened to <tools>/blender/, and answers its version" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeArchive(allocator, sandbox.root, .{});
    defer allocator.free(archive);
    var hex: [64]u8 = undefined;
    var top: [128]u8 = undefined;
    const pin = try fixture.pinOf(archive, fixture.default_version, fixture.fake_url, &hex, &top);
    var blender_org = fixture.FakeBlenderOrg{ .archive = archive };
    var stages: std.ArrayList(u8) = .empty;
    defer stages.deinit(allocator);
    const Progress = struct {
        fn say(context: ?*anyopaque, stage: []const u8) void {
            const list: *std.ArrayList(u8) = @ptrCast(@alignCast(context.?));
            list.appendSlice(allocator, stage) catch {};
            list.append(allocator, ' ') catch {};
        }
    };
    const outcome = try install.install(.{
        .allocator = allocator,
        .io = io,
        .fetcher = blender_org.fetcher(),
        .tools_dir = sandbox.tools,
        .pin = pin,
        .progress = .{ .context = &stages, .call = Progress.say },
    });
    const installed = switch (outcome) {
        .installed => |done| done,
        .refused => |words| {
            std.debug.print("refused: {s}\n", .{words.message()});
            return error.Refused;
        },
    };
    defer allocator.free(installed.path);
    try expectEqual(@as(usize, 1), blender_org.calls);
    var text: [32]u8 = undefined;
    try expectEqualStrings(fixture.default_version, installed.version.text(&text));
    try expectContains(installed.proof.message(), "SHA-256");
    try expectContains(installed.proof.message(), "--version");
    try expectEqualStrings("downloading checking unpacking verifying ", stages.items);
    // Flattened: <tools>/blender/<executable>, no top folder in between.
    const expected = try std.fs.path.join(allocator, &.{ sandbox.tools, "blender", fixture.fake_blender_name });
    defer allocator.free(expected);
    try expectEqualStrings(expected, installed.path);
    try expect(sandbox.exists("blender" ++ [_]u8{std.fs.path.sep} ++ fixture.glb_file));
    try expect(!sandbox.exists("blender.new"));
    try expect(!sandbox.exists("blender.download.zip"));
    // Found there afterwards.
    var found = (try discover.find(allocator, io, .{ .tools_dir = sandbox.tools })) orelse return error.NotFound;
    defer found.deinit(allocator);
    try expectEqualStrings(installed.path, found.path);
}

test "a download whose SHA-256 or size is not the pin's is refused before anything is written, and a version that does not match is refused after" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeArchive(allocator, sandbox.root, .{});
    defer allocator.free(archive);
    var hex: [64]u8 = undefined;
    var top: [128]u8 = undefined;
    const pin = try fixture.pinOf(archive, fixture.default_version, fixture.fake_url, &hex, &top);
    var blender_org = fixture.FakeBlenderOrg{ .archive = archive };

    var wrong_hash = pin;
    wrong_hash.sha256 = "00000000000000000000000000000000000000000000000000000000deadbeef";
    try expectRefused(try install.install(.{ .allocator = allocator, .io = io, .fetcher = blender_org.fetcher(), .tools_dir = sandbox.tools, .pin = wrong_hash }), "SHA-256");
    try expect(!sandbox.exists("blender"));
    try expect(!sandbox.exists("blender.download.zip"));
    try expect(if (Dir.cwd().access(io, sandbox.tools, .{})) |_| false else |_| true);

    var wrong_size = pin;
    wrong_size.size = archive.len + 1;
    try expectRefused(try install.install(.{ .allocator = allocator, .io = io, .fetcher = blender_org.fetcher(), .tools_dir = sandbox.tools, .pin = wrong_size }), "bytes");
    try expect(!sandbox.exists("blender"));

    // The archive is fine, but its Blender says another version.
    var wrong_version = pin;
    wrong_version.version = "5.3.0";
    try expectRefused(try install.install(.{ .allocator = allocator, .io = io, .fetcher = blender_org.fetcher(), .tools_dir = sandbox.tools, .pin = wrong_version }), "not the pinned 5.3.0");
    try expect(!sandbox.exists("blender"));
    try expect(!sandbox.exists("blender.new"));

    // blender.org unreachable: said so.
    var nowhere = fixture.FakeBlenderOrg{ .archive = archive, .url = "https://download.blender.org/elsewhere.zip" };
    try expectRefused(try install.install(.{ .allocator = allocator, .io = io, .fetcher = nowhere.fetcher(), .tools_dir = sandbox.tools, .pin = pin }), "could not be downloaded");
}

test "a second install replaces the first whole" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const archive = try fixture.fakeArchive(allocator, sandbox.root, .{});
    defer allocator.free(archive);
    var hex: [64]u8 = undefined;
    var top: [128]u8 = undefined;
    const pin = try fixture.pinOf(archive, fixture.default_version, fixture.fake_url, &hex, &top);
    var blender_org = fixture.FakeBlenderOrg{ .archive = archive };
    const old = try std.fs.path.join(allocator, &.{ sandbox.tools, "blender", "old-file.dll" });
    defer allocator.free(old);
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(old).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = old, .data = "old" });
    switch (try install.install(.{ .allocator = allocator, .io = io, .fetcher = blender_org.fetcher(), .tools_dir = sandbox.tools, .pin = pin })) {
        .installed => |installed| allocator.free(installed.path),
        .refused => |words| {
            std.debug.print("refused: {s}\n", .{words.message()});
            return error.Refused;
        },
    }
    try expect(!sandbox.exists("blender" ++ [_]u8{std.fs.path.sep} ++ "old-file.dll"));
    try expect(!sandbox.exists("blender.old"));
    try expect(sandbox.exists("blender" ++ [_]u8{std.fs.path.sep} ++ fixture.fake_blender_name));
}

test "every pin is a version, a blender.org URL, a lower-case SHA-256 and a size; this machine has one unless it is a Mac" {
    for ([_]std.Target.Os.Tag{ .windows, .linux, .macos }) |os| {
        for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
            const pin = install.pinFor(os, arch) orelse continue;
            try expectEqualStrings(install.pinned_version, pin.version);
            try expect(std.mem.startsWith(u8, pin.url, "https://download.blender.org/release/"));
            try expect(std.mem.indexOf(u8, pin.url, pin.version) != null);
            try expectEqual(@as(usize, 64), pin.sha256.len);
            for (pin.sha256) |digit| try expect(std.ascii.isHex(digit) and !std.ascii.isUpper(digit));
            try expect(pin.size > 100 << 20);
            try expect(std.mem.startsWith(u8, pin.top_folder, "blender-"));
            try expectEqual(pin.layout == .tar_xz, os == .linux);
        }
    }
    try expect(install.pinFor(.macos, .aarch64) == null);
    try expect(install.pinFor(.linux, .x86_64) != null);
    try expect(install.pinFor(.windows, .x86_64) != null);
    if (builtin.os.tag != .macos) try expect(install.hostPin() != null);
    try expect(discover.parseVersion(install.pinned_version) != null);
}
