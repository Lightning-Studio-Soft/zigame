//! Test support for the engine store (`engine_store*_tests.zig`, and the ops,
//! CLI and editor tests over it): releases that never were, signed with a key
//! of the test's own, small programs for them, and a fake network that says
//! what it was asked for. Nothing here reaches the machine's own store.
const std = @import("std");
const builtin = @import("builtin");
const runtimes = @import("runtimes.zig");
const store_mod = @import("engine_store.zig");
const list_mod = @import("engine_store_list.zig");
const pins_mod = @import("engine_store_pins.zig");
const testing = @import("update_engine_testing.zig");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;

pub const Sandbox = testing.Sandbox;
/// The seed of the key the tests sign with.
pub const key_seed: u8 = 0x31;
/// The machine every test store is for, wherever the tests run.
pub const target: runtimes.Target = .linux_x86_64;
/// A clock every test list is good at.
pub const now: i64 = 1_800_000_000;

/// The target of a program this machine can start, for the tests that start one.
pub const own_target: runtimes.Target = switch (builtin.os.tag) {
    .windows => .windows_x86_64,
    .macos => .macos_aarch64,
    else => .linux_x86_64,
};

/// What the fake release `version` publishes for a target: the platform's
/// magic, then words that name it. Caller frees.
pub fn programOf(version: []const u8, for_target: runtimes.Target) ![]u8 {
    const magic: []const u8 = switch (for_target.format()) {
        .pe => "MZ\x90\x00",
        .elf => "\x7fELF",
        .mach_o => "\xcf\xfa\xed\xfe",
        .unknown => unreachable,
    };
    return std.fmt.allocPrint(allocator, "{s} the engine {s}", .{ magic, version });
}

pub fn urlOf(buffer: []u8, version: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "https://example.invalid/v{s}/zigame", .{version}) catch unreachable;
}

/// A release's entry for `bytes`. Strings belong to `arena`.
pub fn entryFor(arena: std.mem.Allocator, version: []const u8, bytes: []const u8) !runtimes.Entry {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{
        .url = try std.fmt.allocPrint(arena, "https://example.invalid/v{s}/zigame", .{version}),
        .size = bytes.len,
        .sha256 = try std.fmt.allocPrint(arena, "{x}", .{digest}),
    };
}

/// A pin as `runtimes/<version>.json` has it, for one program of one target.
pub fn pinFor(arena: std.mem.Allocator, version: []const u8, for_target: runtimes.Target, bytes: []const u8) ![]const u8 {
    const entry = try entryFor(arena, version, bytes);
    return std.fmt.allocPrint(arena, "{{\"zigame_runtimes\":1,\"engine\":\"{s}\",\"targets\":{{\"{s}\":{{\"url\":\"{s}\",\"size\":{d},\"sha256\":\"{s}\"}}}}}}", .{
        version, for_target.key(), entry.url, entry.size, entry.sha256,
    });
}

/// A signed list naming `versions`, each with its fake program. Caller frees.
pub fn listOf(arena: std.mem.Allocator, versions: []const []const u8, seed: u8, expires: i64) ![]u8 {
    const releases = try arena.alloc(list_mod.Release, versions.len);
    for (versions, releases) |version, *release| {
        const bytes = try programOf(version, target);
        defer allocator.free(bytes);
        release.* = .{ .version = version, .targets = .initFill(null) };
        release.targets.set(target, try entryFor(arena, version, bytes));
    }
    return list_mod.render(allocator, releases, expires, try testing.testKey(seed));
}

/// A network with the fake releases behind it: the list at its URL, and each
/// release's program at its own.
pub const FakeNet = struct {
    /// What the newest release serves as the list; "" is a 404.
    list: []const u8 = "",
    /// What the pre-release channel's release serves as the list.
    channel_list: []const u8 = "",
    /// Fail every request, as a machine with no network does.
    offline: bool = false,
    /// Serve these bytes for every program instead of the release's own.
    instead: ?[]const u8 = null,
    /// Wait before the program's last byte until this is true.
    go_on: ?*std.atomic.Value(bool) = null,
    asked: std.ArrayList([]u8) = .empty,
    /// How long each of `asked` was given.
    limits: std.ArrayList(update.Limits) = .empty,

    const update = @import("update.zig");

    pub fn fetcher(self: *FakeNet) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetch, .fetchWithin = fetchWithin } };
    }

    fn fetch(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        return fetchWithin(context, url, sink, .{});
    }

    fn fetchWithin(context: *anyopaque, url: []const u8, sink: *std.Io.Writer, limits: update.Limits) update.FetchError!void {
        const self: *FakeNet = @ptrCast(@alignCast(context));
        {
            const copy = allocator.dupe(u8, url) catch return error.OutOfMemory;
            errdefer allocator.free(copy);
            self.limits.append(allocator, limits) catch return error.OutOfMemory;
            self.asked.append(allocator, copy) catch return error.OutOfMemory;
        }
        if (self.offline) return error.FetchFailed;
        for (list_mod.places, [_][]const u8{ self.list, self.channel_list }) |place, list| if (std.mem.eql(u8, url, place)) {
            if (list.len == 0) return error.FetchFailed;
            return sink.writeAll(list) catch error.WriteFailed;
        };
        const start = "https://example.invalid/v";
        if (!std.mem.startsWith(u8, url, start) or !std.mem.endsWith(u8, url, "/zigame")) return error.FetchFailed;
        const version = url[start.len .. url.len - "/zigame".len];
        const made = programOf(version, target) catch return error.OutOfMemory;
        defer allocator.free(made);
        const bytes = self.instead orelse made;
        if (self.go_on) |flag| {
            sink.writeAll(bytes[0 .. bytes.len - 1]) catch return error.WriteFailed;
            sink.flush() catch return error.WriteFailed;
            while (!flag.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            return sink.writeAll(bytes[bytes.len - 1 ..]) catch error.WriteFailed;
        }
        sink.writeAll(bytes) catch return error.WriteFailed;
    }

    pub fn deinit(self: *FakeNet) void {
        for (self.asked.items) |url| allocator.free(url);
        self.asked.deinit(allocator);
        self.limits.deinit(allocator);
    }
};

/// 1.0.1 runs 1.0.0's projects on `for_target`, but on a CPU with "fast_math".
pub fn standInOn(comptime for_target: runtimes.Target) []const pins_mod.StandIn {
    return &.{.{ .version = "1.0.0", .target = for_target, .by = "1.0.1", .needs = &.{ "fast_math", "wide" } }};
}
/// What a CPU says of itself, with what `standInOn`'s 1.0.0 needs and without.
pub const new_cpu = "fpu fast_math sse wide";
pub const old_cpu = "fpu sse wider fast_math2 wide";

/// A store in a temp folder that knows 1.0.0 by its pin, and what it fetches from.
pub const Fixture = struct {
    sandbox: Sandbox,
    arena: std.heap.ArenaAllocator,
    public: @import("manifest_sign.zig").PublicText = undefined,
    pins: [1][]const u8 = undefined,
    /// After `standIn`: 1.0.0's pin and 1.0.1's.
    both: ?[2][]const u8 = null,
    dir: []const u8 = undefined,
    net: FakeNet = .{},

    /// Made in place: the store it hands out points into it.
    pub fn init(self: *Fixture) !void {
        self.* = .{ .sandbox = try Sandbox.init(), .arena = .init(allocator) };
        const arena = self.arena.allocator();
        self.public = try testing.testPublic(key_seed);
        const program = try programOf("1.0.0", target);
        defer allocator.free(program);
        self.pins = .{try pinFor(arena, "1.0.0", target, program)};
        self.dir = try std.fs.path.join(arena, &.{ self.sandbox.path(), "cache", store_mod.dir_name });
    }

    pub fn deinit(self: *Fixture) void {
        self.net.deinit();
        self.arena.deinit();
        self.sandbox.deinit();
    }

    /// From here on 1.0.1 is released too, and runs 1.0.0's projects.
    pub fn standIn(self: *Fixture) !void {
        const program = try programOf("1.0.1", target);
        defer allocator.free(program);
        self.both = .{ self.pins[0], try pinFor(self.arena.allocator(), "1.0.1", target, program) };
    }

    /// On a CPU 1.0.0 does not start on, once 1.0.1 stands in for it.
    pub fn store(self: *Fixture) store_mod.Store {
        return .{
            .allocator = allocator,
            .io = io,
            .dir = self.dir,
            .public_key = &self.public,
            .pins = if (self.both) |*both| both else &self.pins,
            .stand_ins = if (self.both == null) &.{} else comptime standInOn(target),
            .target = target,
            .cpu = old_cpu,
        };
    }

    pub fn fetch(self: *Fixture, version: []const u8) !store_mod.Fetched {
        const from = self.store();
        return from.fetch(self.arena.allocator(), .{ .fetcher = self.net.fetcher(), .version = version, .now_seconds = now });
    }
};

pub const writeFile = testing.writeFile;
pub const writeProgram = testing.writeProgram;
pub const exists = testing.exists;
pub const readFile = testing.readFile;

/// SHA-256 over every file's path and bytes under `root`, so a test can say a
/// folder did not change by one byte.
pub fn treeDigest(root: []const u8) ![64]u8 {
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |item| try names.append(allocator, try allocator.dupe(u8, item.path));
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (names.items) |name| {
        hasher.update(name);
        hasher.update(&.{0});
        const bytes = dir.readFileAlloc(io, name, allocator, .limited(64 << 20)) catch continue;
        defer allocator.free(bytes);
        hasher.update(bytes);
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}
