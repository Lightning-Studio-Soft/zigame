//! **What this computer has** of what a feature needs (`features.Need`): git,
//! Blender, a Tripo key, a certificate, itch.io's uploader with a login, ffmpeg.
//! `how_to`, `/help` and `zigame features` say it beside the feature, so nobody
//! follows five steps to learn at the sixth that something is missing.
//!
//! Each is a look for a file, the one the tool that needs it makes, and made
//! only when an answer is about to say it (never every frame). Of a key or a
//! certificate it says that one is set, never which. `has` starts no program; an
//! answer (`look`) starts one, ffmpeg, which can be there and not run.
const std = @import("std");
const builtin = @import("builtin");
const about = @import("../knowhow/about.zig");
const butler = @import("../package/publish_butler.zig");
const child_run = @import("../util/child_run.zig");
const discover = @import("../blender/discover.zig");
const features = @import("../project/features.zig");
const program_path = @import("../util/program_path.zig");
const signing = @import("../package/signing.zig");
const tripo_key = @import("../tripo/key.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const Look = features.Need.Look;
const ThisComputer = @This();

allocator: Allocator,
io: std.Io,
/// Where each is looked for. Null is this computer's own place, which a test
/// build never looks at.
blender: ?discover.Env = null,
itch: ?butler.Env = null,
/// The file with the person's Tripo key.
tripo_file: ?[]const u8 = null,
/// The file with their signing setup.
signing_file: ?[]const u8 = null,
/// The folders git and ffmpeg are looked for in, as `PATH` has them.
program_folders: ?[]const u8 = null,

/// How long ffmpeg may take to say its version; one that hangs makes no video.
const ffmpeg_seconds = 3;

/// The computer as `session`'s own tools look at it.
pub fn of(session: *const Session) ThisComputer {
    return .{
        .allocator = session.allocator,
        .io = session.io,
        .blender = session.blender_host.env,
        .itch = session.publish_host.env,
        .tripo_file = session.tripo_host.key_file,
        .signing_file = session.signing_config,
    };
}

/// Whether `need` is there; null when nothing here can tell.
pub fn has(self: *const ThisComputer, need: features.Need) ?bool {
    // A page in a browser sees no computer.
    if (comptime builtin.target.cpu.arch.isWasm()) return null;
    return switch (need) {
        .agent, .claude_code, .web_space => null,
        .git => self.hasGit(),
        .blender => self.hasBlender(),
        .tripo => self.hasTripoKey(),
        .certificate => self.hasCertificate(),
        .itch => self.hasItch(),
        .ffmpeg => self.hasFfmpeg(),
    } catch null;
}

/// `has`, and which one it is, in `arena`'s words, as an answer says it.
pub fn look(self: *const ThisComputer, arena: Allocator, need: features.Need) ?Look {
    if (comptime builtin.target.cpu.arch.isWasm()) return null;
    var found: Look = .{ .is_here = self.has(need) orelse return null };
    if (found.is_here) switch (need) {
        .blender => found.which = self.blenderSeries(arena) catch "",
        .certificate => found.which = self.signsFor() catch "",
        .ffmpeg => found.is_here = self.ffmpegStarts() catch false,
        else => {},
    };
    return found;
}

/// `look`, as an answer asks for it. `self` must outlive it.
pub fn here(self: *const ThisComputer) about.Here {
    return .{ .context = @constCast(self), .look = lookOf };
}

fn lookOf(context: ?*anyopaque, arena: Allocator, need: features.Need) ?Look {
    const self: *const ThisComputer = @ptrCast(@alignCast(context.?));
    return self.look(arena, need);
}

/// Where a program is, the caller's to free; null without one. A test that names no
/// folders gets `error.NotLooked`.
fn program(self: *const ThisComputer, name: []const u8) !?[]u8 {
    if (self.program_folders) |folders| return try program_path.findIn(self.allocator, self.io, name, folders, null);
    if (builtin.is_test) return error.NotLooked;
    return try program_path.find(self.allocator, self.io, name);
}

fn hasGit(self: *const ThisComputer) !?bool {
    const path = (try self.program("git")) orelse return false;
    defer self.allocator.free(path);
    if (builtin.os.tag != .macos) return true;
    return try worksOnMac(self.allocator, self.io, path, "");
}

/// Where a Mac has the git that its /usr/bin/git only stands in for: with Apple's
/// developer tools, wherever those are.
const mac_git = [_][]const u8{
    "/Library/Developer/CommandLineTools/usr/bin/git",
    "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    "/var/db/xcode_select_link/usr/bin/git",
};

/// Whether the git at `path` is one. Every Mac has a /usr/bin/git: without the
/// developer tools it only opens a window that asks to install them, so it is never
/// started to find out. `root` is where a test keeps the Mac's folders.
pub fn worksOnMac(allocator: Allocator, io: std.Io, path: []const u8, root: []const u8) !bool {
    if (!std.mem.startsWith(u8, path, root) or !std.mem.eql(u8, path[root.len..], "/usr/bin/git")) return true;
    for (mac_git) |place| {
        const real = try std.mem.concat(allocator, u8, &.{ root, place });
        defer allocator.free(real);
        if (discover.isFile(io, real)) return true;
    }
    return false;
}

/// Where Blender is, as `program` answers.
fn blenderPath(self: *const ThisComputer) !?[]u8 {
    var process: ?discover.ProcessEnv = null;
    defer if (process) |*own| own.deinit();
    const env = self.blender orelse blk: {
        if (builtin.is_test) return error.NotLooked;
        process = try discover.ProcessEnv.init(self.allocator);
        break :blk process.?.env();
    };
    const found = (try discover.find(self.allocator, self.io, env)) orelse return null;
    return found.path;
}

fn hasBlender(self: *const ThisComputer) !?bool {
    self.allocator.free((try self.blenderPath()) orelse return false);
    return true;
}

/// "4.5", off its folders: `blender --version` takes seconds. Empty for one that
/// keeps them out of sight.
fn blenderSeries(self: *const ThisComputer, arena: Allocator) ![]const u8 {
    const path = (try self.blenderPath()) orelse return "";
    defer self.allocator.free(path);
    const version = (try discover.seriesOf(self.allocator, self.io, path)) orelse return "";
    return std.fmt.allocPrint(arena, "{d}.{d}", .{ version.major, version.minor });
}

fn hasTripoKey(self: *const ThisComputer) !?bool {
    if (self.tripo_file) |path| return try tripo_key.state(self.allocator, self.io, path) == .set;
    if (builtin.is_test) return null;
    const path = tripo_key.defaultPath(self.allocator) orelse return null;
    defer self.allocator.free(path);
    return try tripo_key.state(self.allocator, self.io, path) == .set;
}

/// The person's signing setup, the caller's to free; null without one.
fn signingSetup(self: *const ThisComputer) !?std.json.Parsed(signing.Config) {
    var owned: ?[]u8 = null;
    defer if (owned) |path| self.allocator.free(path);
    const path = self.signing_file orelse blk: {
        if (builtin.is_test) return error.NotLooked;
        var environ = try signing.readEnviron(self.allocator);
        defer environ.deinit();
        owned = signing.configPathFrom(self.allocator, &environ);
        break :blk owned orelse return error.NotLooked;
    };
    return try signing.load(self.allocator, self.io, path);
}

fn hasCertificate(self: *const ThisComputer) !?bool {
    return (try self.signsFor()).len != 0;
}

/// The systems the setup has a certificate for, to follow "chosen"; empty for none. A
/// system in the file names its certificate, or the file is refused.
fn signsFor(self: *const ThisComputer) ![]const u8 {
    const config = (try self.signingSetup()) orelse return "";
    defer config.deinit();
    const windows = config.value.windows != null;
    const mac = config.value.macos != null;
    if (windows and mac) return "for Windows and for a Mac";
    return if (windows) "for Windows" else if (mac) "for a Mac" else "";
}

fn hasItch(self: *const ThisComputer) !?bool {
    var process: ?butler.ProcessEnv = null;
    defer if (process) |*own| own.deinit();
    const env = self.itch orelse blk: {
        if (builtin.is_test) return null;
        process = try butler.ProcessEnv.init(self.allocator);
        break :blk process.?.env();
    };
    const path = (try butler.find(self.allocator, self.io, env, null)) orelse return false;
    self.allocator.free(path);
    return try butler.loggedIn(self.allocator, self.io, env);
}

fn hasFfmpeg(self: *const ThisComputer) !?bool {
    self.allocator.free((try self.program("ffmpeg")) orelse return false);
    return true;
}

/// Whether ffmpeg runs: an update can take away the libraries of one that is there.
fn ffmpegStarts(self: *const ThisComputer) !bool {
    const path = (try self.program("ffmpeg")) orelse return false;
    defer self.allocator.free(path);
    var environ = try program_path.childEnviron(self.allocator);
    defer if (environ) |*map| map.deinit();
    const ran = child_run.run(self.allocator, self.io, .{
        .argv = &.{ path, "-version" },
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = true,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(ffmpeg_seconds), .clock = .awake } },
    }) catch return false;
    defer self.allocator.free(ran.stdout);
    defer self.allocator.free(ran.stderr);
    return ran.term == .exited and ran.term.exited == 0;
}

test {
    _ = @import("this_computer_tests.zig");
}
