//! Test support for zigame's own updates (`update_engine*_tests.zig`): a
//! sandbox, a fake network, a key made in the test, installs of every kind and
//! the downloads a release would publish for them. Nothing here touches the
//! network or the machine's own files.
const std = @import("std");
const update = @import("update.zig");
const sign = @import("manifest_sign.zig");
const engine = @import("update_engine.zig");
const publish = @import("update_engine_publish.zig");
const targz = @import("targz.zig");
const publish_zip = @import("publish_zip.zig");
const window = @import("update_engine_window.zig");
const handover = @import("update_engine_handover.zig");
const run_mod = @import("update_engine_run.zig");
const engine_release = @import("engine_release.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Kind = engine.Kind;
const allocator = std.testing.allocator;
const io = std.testing.io;

/// The list's URL in every test.
pub const list_url = "https://example.invalid/releases/latest/download/zigame-update.json";
/// Where the downloads are served from.
pub const base_url = "https://example.invalid/releases/download/v1.2.0";

/// A key made from a fixed seed: the same in every run, and no one's real key.
pub fn testKey(seed_byte: u8) !sign.Ed25519.KeyPair {
    return sign.fromSeed(@splat(seed_byte));
}

/// The public half of `testKey(seed_byte)`, kept by value.
pub fn testPublic(seed_byte: u8) !sign.PublicText {
    return sign.publicText(try testKey(seed_byte));
}

/// A temp folder and its absolute path.
pub const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    pub fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}) };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    pub fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// `<sandbox>/<parts...>`. Caller frees.
    pub fn join(self: *const Sandbox, parts: []const []const u8) ![]u8 {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(allocator);
        try all.append(allocator, self.path());
        try all.appendSlice(allocator, parts);
        return std.fs.path.join(allocator, all.items);
    }

    pub fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

pub fn writeFile(path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
}

/// Write a program file as a download carries it: executable (POSIX).
pub fn writeProgram(path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents, .flags = .{ .permissions = .executable_file } });
}

/// The file's contents, or null when there is none. Caller frees.
pub fn readFile(path: []const u8) ?[]u8 {
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch null;
}

pub fn exists(path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A program's bytes for a kind: the right magic, then `label`, so a test can
/// tell versions apart by content.
pub fn programBytes(buffer: []u8, kind: Kind, label: []const u8) []const u8 {
    const magic: []const u8 = switch (kind.target().format()) {
        .pe => "MZ\x90\x00",
        .elf => "\x7fELF",
        .mach_o => "\xcf\xfa\xed\xfe",
        .unknown => unreachable,
    };
    const text = std.fmt.bufPrint(buffer, "{s} zigame {s}", .{ magic, label }) catch unreachable;
    return text;
}

/// Write the entries of a kind's install for `label` into `folder`: the
/// program and both licences, the `.app`, or the AppImage file.
pub fn writeEntries(folder: []const u8, kind: Kind, entry_name: []const u8, label: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const program = programBytes(&buffer, kind, label);
    switch (kind) {
        .macos_app => {
            const exe = try std.fs.path.join(allocator, &.{ folder, entry_name, "Contents", "MacOS", "zigame" });
            defer allocator.free(exe);
            try writeProgram(exe, program);
            const plist = try std.fs.path.join(allocator, &.{ folder, entry_name, "Contents", "Info.plist" });
            defer allocator.free(plist);
            try writeFile(plist, label);
        },
        .linux_appimage => {
            const image = try std.fs.path.join(allocator, &.{ folder, entry_name });
            defer allocator.free(image);
            try writeProgram(image, program);
        },
        .windows_folder, .windows_msi, .linux_folder => {
            const exe = try std.fs.path.join(allocator, &.{ folder, kind.programName() });
            defer allocator.free(exe);
            try writeProgram(exe, program);
            for (engine.licence_names) |name| {
                const path = try std.fs.path.join(allocator, &.{ folder, name });
                defer allocator.free(path);
                try writeFile(path, label);
            }
            if (kind == .windows_msi) {
                const marker = try std.fs.path.join(allocator, &.{ folder, engine.install_marker_name });
                defer allocator.free(marker);
                try writeFile(marker, engine.install_marker_json);
            }
        },
    }
}

/// What a program in `folder` says it is ("" when there is none). Caller frees.
pub fn labelOf(install: *const engine.Install, folder: []const u8) ![]u8 {
    const program = try install.programIn(allocator, folder);
    defer allocator.free(program);
    const bytes = readFile(program) orelse return allocator.dupe(u8, "");
    defer allocator.free(bytes);
    const marker = " zigame ";
    const at = std.mem.indexOf(u8, bytes, marker) orelse return allocator.dupe(u8, "");
    return allocator.dupe(u8, bytes[at + marker.len ..]);
}

/// An installed zigame of `kind`, labelled `label`, in the sandbox, found by
/// `engine.detect` the way the running program finds itself.
pub fn installed(sandbox: *const Sandbox, kind: Kind, label: []const u8) !engine.Install {
    const exe_path, const env = switch (kind) {
        .macos_app => blk: {
            const apps = try sandbox.join(&.{"Applications"});
            defer allocator.free(apps);
            try writeEntries(apps, kind, "zigame.app", label);
            break :blk .{ try sandbox.join(&.{ "Applications", "zigame.app", "Contents", "MacOS", "zigame" }), engine.Env{} };
        },
        .linux_appimage => blk: {
            const apps = try sandbox.join(&.{"apps"});
            defer allocator.free(apps);
            try writeEntries(apps, kind, "zigame-linux-x86_64.AppImage", label);
            break :blk .{ try sandbox.join(&.{ "mount", "usr", "bin", "zigame" }), engine.Env{} };
        },
        .windows_folder, .windows_msi, .linux_folder => blk: {
            const folder = try sandbox.join(&.{"zigame"});
            defer allocator.free(folder);
            try writeEntries(folder, kind, kind.programName(), label);
            break :blk .{ try std.fs.path.join(allocator, &.{ folder, kind.programName() }), engine.Env{} };
        },
    };
    defer allocator.free(exe_path);
    var env_owned = env;
    const image = try sandbox.join(&.{ "apps", "zigame-linux-x86_64.AppImage" });
    defer allocator.free(image);
    const mount = try sandbox.join(&.{"mount"});
    defer allocator.free(mount);
    const local = try sandbox.join(&.{"local"});
    defer allocator.free(local);
    const home = try sandbox.join(&.{"home"});
    defer allocator.free(home);
    env_owned = .{ .local_app_data = local, .home = home };
    if (kind == .linux_appimage) {
        env_owned.appimage = image;
        env_owned.appdir = mount;
    }
    var found = try engine.detect(allocator, io, kind.target().os(), exe_path, env_owned);
    switch (found) {
        .install => |install| {
            if (install.kind != kind) {
                found.deinit(allocator);
                return error.TestUnexpectedResult;
            }
            return install;
        },
        .none => return error.TestUnexpectedResult,
    }
}

/// The download a release publishes for `kind`, holding version `label`.
/// Caller frees.
pub fn downloadFor(sandbox: *const Sandbox, kind: Kind, label: []const u8) ![]u8 {
    const work = try sandbox.join(&.{ "release", label });
    defer allocator.free(work);
    try Dir.cwd().createDirPath(io, work);
    const out = try std.fs.path.join(allocator, &.{ work, kind.assetName() });
    defer allocator.free(out);
    var buffer: [128]u8 = undefined;
    switch (kind) {
        .linux_appimage => try writeFile(out, programBytes(&buffer, kind, label)),
        .windows_msi => {
            var bytes: [64]u8 = @splat(0);
            @memcpy(bytes[0..8], &engine.ole_magic);
            const text = try std.fmt.bufPrint(bytes[8..], " zigame {s}", .{label});
            try writeFile(out, bytes[0 .. 8 + text.len]);
        },
        .macos_app => {
            const root = try std.fs.path.join(allocator, &.{ work, "tree" });
            defer allocator.free(root);
            try writeEntries(root, kind, "zigame.app", label);
            _ = try targz.write(allocator, io, root, out, .{});
        },
        .linux_folder, .windows_folder => {
            const root = try std.fs.path.join(allocator, &.{ work, "tree", "zigame" });
            defer allocator.free(root);
            try writeEntries(root, kind, kind.programName(), label);
            if (kind == .linux_folder) {
                _ = try targz.write(allocator, io, root, out, .{ .prefix = "zigame", .executable_name = "zigame" });
            } else {
                _ = try publish_zip.write(allocator, io, root, out, .{ .prefix = "zigame" });
            }
        },
    }
    return readFile(out) orelse error.FileNotFound;
}

/// A fake network: the list at `list_url`, one download at its URL.
pub const FakeNet = struct {
    /// Where the list is served: a channel's own URL, for a test that follows
    /// one.
    list_at: []const u8 = list_url,
    list: []const u8 = "",
    download_url: []const u8 = "",
    download: []const u8 = "",
    /// Fail every request, as a machine with no network does.
    offline: bool = false,
    /// Write this many bytes of the download, then fail as a full disk does.
    fail_write_after: ?usize = null,
    /// Write this many bytes of the download, then cancel `watch` (the
    /// person's Cancel half way), then write the rest.
    cancel_after: ?usize = null,
    watch: ?*update.Watch = null,
    /// Write this many bytes of the download, say so in `paused`, then wait
    /// until `go_on` is true before writing the rest: a download half way,
    /// for a test that looks at it.
    pause_after: ?usize = null,
    paused: std.atomic.Value(bool) = .init(false),
    go_on: std.atomic.Value(bool) = .init(false),
    /// While it holds true, every request waits (a slow network).
    hold: ?*std.atomic.Value(bool) = null,
    /// Every URL asked for, in order.
    asked: std.ArrayList([]u8) = .empty,

    pub fn fetcher(self: *FakeNet) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeNet = @ptrCast(@alignCast(context));
        if (self.hold) |flag| while (flag.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        const copy = allocator.dupe(u8, url) catch return error.OutOfMemory;
        self.asked.append(allocator, copy) catch {
            allocator.free(copy);
            return error.OutOfMemory;
        };
        if (self.offline) return error.FetchFailed;
        if (std.mem.eql(u8, url, self.list_at)) {
            sink.writeAll(self.list) catch return error.WriteFailed;
            return;
        }
        if (self.download_url.len > 0 and std.mem.eql(u8, url, self.download_url)) {
            if (self.fail_write_after) |count| {
                sink.writeAll(self.download[0..@min(count, self.download.len)]) catch return error.WriteFailed;
                return error.WriteFailed;
            }
            if (self.pause_after) |count| {
                const part = @min(count, self.download.len);
                sink.writeAll(self.download[0..part]) catch return error.WriteFailed;
                sink.flush() catch return error.WriteFailed;
                self.paused.store(true, .release);
                while (!self.go_on.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
                sink.writeAll(self.download[part..]) catch return error.WriteFailed;
                sink.flush() catch return error.WriteFailed;
                return;
            }
            if (self.cancel_after) |count| {
                const half = @min(count, self.download.len);
                sink.writeAll(self.download[0..half]) catch return error.WriteFailed;
                sink.flush() catch return error.WriteFailed;
                if (self.watch) |watch| watch.cancel();
                sink.writeAll(self.download[half..]) catch return error.WriteFailed;
                sink.flush() catch return error.WriteFailed;
                return;
            }
            sink.writeAll(self.download) catch return error.WriteFailed;
            return;
        }
        return error.FetchFailed;
    }

    pub fn askedFor(self: *const FakeNet, url: []const u8) bool {
        for (self.asked.items) |item| if (std.mem.eql(u8, item, url)) return true;
        return false;
    }

    pub fn deinit(self: *FakeNet) void {
        for (self.asked.items) |item| allocator.free(item);
        self.asked.deinit(allocator);
        if (self.list.len > 0) allocator.free(self.list);
        if (self.download.len > 0) allocator.free(self.download);
        if (self.download_url.len > 0) allocator.free(self.download_url);
    }
};

/// How a test's release list differs from a good one.
pub const ListOptions = struct {
    version: []const u8 = "1.2.0",
    key_seed: u8 = 7,
    /// Say this size instead of the download's.
    size: ?u64 = null,
    /// Say this digest instead of the download's.
    sha256: ?[]const u8 = null,
    url: ?[]const u8 = null,
    /// When the list stops being believed (Unix seconds).
    expires: i64 = far_future,
};

/// 2100-01-01: a list that never expires within any test.
pub const far_future: i64 = 4_102_444_800;

/// Serve a release of `kind` holding `label`, with a list signed by
/// `testKey(options.key_seed)`.
pub fn serveRelease(net: *FakeNet, sandbox: *const Sandbox, kind: Kind, label: []const u8, options: ListOptions) !void {
    const download = try downloadFor(sandbox, kind, label);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(download, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_url, kind.assetName() });
    const list = try publish.renderList(allocator, options.version, "", &.{.{
        .kind = kind,
        .url = options.url orelse url,
        .size = options.size orelse download.len,
        .sha256 = options.sha256 orelse &hex,
    }}, try testKey(options.key_seed), options.expires);
    net.list = list;
    net.download = download;
    net.download_url = url;
}

/// Serve `bytes` (copied) as the release's download of `kind`, under a good
/// signed list: a test that builds its own hostile archive.
pub fn serveBytes(net: *FakeNet, kind: Kind, bytes: []const u8, options: ListOptions) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_url, kind.assetName() });
    errdefer allocator.free(url);
    const list = try publish.renderList(allocator, options.version, "", &.{.{
        .kind = kind,
        .url = url,
        .size = bytes.len,
        .sha256 = &hex,
    }}, try testKey(options.key_seed), options.expires);
    errdefer allocator.free(list);
    net.download = try allocator.dupe(u8, bytes);
    net.list = list;
    net.download_url = url;
}

/// One file of `storedZip`.
pub const ZipEntry = struct { name: []const u8, data: []const u8 };

/// A zip that stores `entries` as they are (no compression), names and all:
/// what a hostile release could attach. Caller frees.
pub fn storedZip(entries: []const ZipEntry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    var offsets: std.ArrayList(u32) = .empty;
    defer offsets.deinit(allocator);
    for (entries) |entry| {
        try offsets.append(allocator, @intCast(out.written().len));
        const crc = std.hash.Crc32.hash(entry.data);
        try writer.writeInt(u32, 0x04034b50, .little);
        try writer.writeInt(u16, 20, .little); // version needed
        try writer.writeInt(u16, 0, .little); // flags
        try writer.writeInt(u16, 0, .little); // stored
        try writer.writeInt(u16, 0, .little); // time
        try writer.writeInt(u16, 0x21, .little); // date
        try writer.writeInt(u32, crc, .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u16, @intCast(entry.name.len), .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeAll(entry.name);
        try writer.writeAll(entry.data);
    }
    const directory_start: u32 = @intCast(out.written().len);
    for (entries, offsets.items) |entry, offset| {
        const crc = std.hash.Crc32.hash(entry.data);
        try writer.writeInt(u32, 0x02014b50, .little);
        try writer.writeInt(u16, 20, .little); // made by
        try writer.writeInt(u16, 20, .little); // needed
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0, .little);
        try writer.writeInt(u16, 0x21, .little);
        try writer.writeInt(u32, crc, .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u32, @intCast(entry.data.len), .little);
        try writer.writeInt(u16, @intCast(entry.name.len), .little);
        try writer.writeInt(u16, 0, .little); // extra
        try writer.writeInt(u16, 0, .little); // comment
        try writer.writeInt(u16, 0, .little); // disk
        try writer.writeInt(u16, 0, .little); // internal attributes
        try writer.writeInt(u32, 0, .little); // external attributes
        try writer.writeInt(u32, offset, .little);
        try writer.writeAll(entry.name);
    }
    const directory_size: u32 = @intCast(out.written().len - directory_start);
    try writer.writeInt(u32, 0x06054b50, .little);
    try writer.writeInt(u16, 0, .little);
    try writer.writeInt(u16, 0, .little);
    try writer.writeInt(u16, @intCast(entries.len), .little);
    try writer.writeInt(u16, @intCast(entries.len), .little);
    try writer.writeInt(u32, directory_size, .little);
    try writer.writeInt(u32, directory_start, .little);
    try writer.writeInt(u16, 0, .little);
    return out.toOwnedSlice();
}

/// **A disk that is full** from one write on, and stays so: files are still made, and
/// nothing goes into them.
pub const FullDisk = struct {
    vtable: std.Io.VTable = undefined,

    /// Writes that still fit.
    var left: usize = 0;
    /// Whether one did not.
    pub var was_full = false;

    pub fn set(self: *FullDisk, after: usize) std.Io {
        left = after;
        was_full = false;
        self.vtable = io.vtable.*;
        self.vtable.operate = operate;
        self.vtable.fileWritePositional = writePositional;
        self.vtable.fileWriteFileStreaming = writeFileStreaming;
        self.vtable.fileWriteFilePositional = writeFilePositional;
        return .{ .userdata = io.userdata, .vtable = &self.vtable };
    }

    fn fits() bool {
        if (left == 0) was_full = true;
        left -|= 1;
        return !was_full;
    }

    fn operate(context: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation == .file_write_streaming and !fits()) return .{ .file_write_streaming = error.NoSpaceLeft };
        return io.vtable.operate(context, operation);
    }

    fn writePositional(context: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
        return if (fits()) io.vtable.fileWritePositional(context, file, header, data, splat, offset) else error.NoSpaceLeft;
    }

    fn writeFileStreaming(context: ?*anyopaque, file: std.Io.File, header: []const u8, from: *std.Io.File.Reader, limit: std.Io.Limit) std.Io.File.Writer.WriteFileError!usize {
        return if (fits()) io.vtable.fileWriteFileStreaming(context, file, header, from, limit) else error.NoSpaceLeft;
    }

    fn writeFilePositional(context: ?*anyopaque, file: std.Io.File, header: []const u8, from: *std.Io.File.Reader, limit: std.Io.Limit, offset: u64) std.Io.File.WriteFilePositionalError!usize {
        return if (fits()) io.vtable.fileWriteFilePositional(context, file, header, from, limit, offset) else error.NoSpaceLeft;
    }
};

/// A fake `codesign` and Gatekeeper: accepts, or refuses with `refuse`.
pub const FakeAppCheck = struct {
    refuse: ?engine.AppCheckError = null,
    calls: usize = 0,

    pub fn check(self: *FakeAppCheck) engine.AppCheck {
        return .{ .context = self, .run = run };
    }

    fn run(context: ?*anyopaque, _: Allocator, _: std.Io, staged_app: []const u8, _: []const u8) engine.AppCheckError!void {
        const self: *FakeAppCheck = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (!std.mem.endsWith(u8, staged_app, ".app")) return error.SignatureInvalid;
        if (self.refuse) |err| return err;
    }
};

/// **A fake updater window** (`update_engine_window.Door`): it shows nothing,
/// writes one line for every call into `log`, answers each failure from
/// `answers` (then Close), and plays each program the window starts as
/// `plays` says: a stand-in editor of the same install that takes the ticket
/// and shows a frame, ends at start, or never gets that far. The window's
/// wait is the real one (`handover.verdict` on the ticket) on a clock that
/// jumps past `handover.wait_seconds` instead of waiting.
pub const FakeDoor = struct {
    log: std.ArrayList(u8) = .empty,
    /// No display: `open` answers false and nothing else is asked.
    no_display: bool = false,
    answers: []const window.Choice = &.{},
    answered: usize = 0,
    /// What each program started does, in order (then `.shows`).
    plays: []const EditorPlay = &.{},
    played: usize = 0,
    /// The install the program started runs from.
    found: ?*const engine.Found = null,
    key: ?[]const u8 = null,

    pub const EditorPlay = enum { shows, ends_at_start, never_starts };

    pub fn door(self: *FakeDoor) window.Door {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: window.Door.VTable = .{
        .open = open,
        .run = runWork,
        .step = step,
        .fail = fail,
        .hand_over = handOver,
        .close = close,
    };

    /// The lines so far.
    pub fn said(self: *const FakeDoor) []const u8 {
        return self.log.items;
    }

    fn line(self: *FakeDoor, comptime format: []const u8, arguments: anytype) void {
        self.log.print(allocator, format ++ "\n", arguments) catch {};
    }

    fn of(context: *anyopaque) *FakeDoor {
        return @ptrCast(@alignCast(context));
    }

    fn open(context: *anyopaque, opening: window.Opening) bool {
        const self = of(context);
        if (self.no_display) return false;
        self.line("open {s} {s} -> {s}", .{ @tagName(opening.job), opening.from.slice(), opening.to.slice() });
        return true;
    }

    fn runWork(context: *anyopaque, work: window.Work) void {
        work.run_fn(work.context, io, .{ .context = context, .tell_fn = told });
    }

    fn told(context: *anyopaque, reached: window.Step) void {
        of(context).line("step {s}", .{@tagName(reached)});
    }

    fn step(context: *anyopaque, reached: window.Step) void {
        told(context, reached);
    }

    fn fail(context: *anyopaque, failure: window.Failure, kept: engine_release.Version) window.Choice {
        const self = of(context);
        switch (failure) {
            .swap => |outcome| self.line("fail swap {s} (kept {s})", .{ @tagName(outcome), kept.slice() }),
            else => self.line("fail {s} (kept {s})", .{ @tagName(failure), kept.slice() }),
        }
        const choice = if (self.answered < self.answers.len) self.answers[self.answered] else .close;
        self.answered += 1;
        self.line("chose {s}", .{@tagName(choice)});
        return choice;
    }

    fn handOver(context: *anyopaque, ticket: *const handover.Ticket, kept: engine_release.Version) window.Handed {
        const self = of(context);
        self.playEditor(ticket);
        // The window's wait: now, and again once the wait is over.
        for ([_]i64{ 0, handover.wait_seconds }) |elapsed| {
            switch (handover.verdict(ticket.check(allocator, io), elapsed)) {
                .keep_waiting => continue,
                .shown => {
                    self.line("shown", .{});
                    return .shown;
                },
                .exited => return .{ .chose = fail(context, .exited, kept) },
                .too_long => return .{ .chose = fail(context, .too_long, kept) },
            }
        }
        unreachable;
    }

    /// The program started: an editor of the same install, the version in
    /// place, handed the ticket.
    fn playEditor(self: *FakeDoor, ticket: *const handover.Ticket) void {
        const play: EditorPlay = if (self.played < self.plays.len) self.plays[self.played] else .shows;
        self.played += 1;
        if (play == .never_starts) return;
        const found = self.found orelse return;
        const install = switch (found.*) {
            .install => |*value| value,
            .none => return,
        };
        const live = labelOf(install, install.parent) catch return;
        defer allocator.free(live);
        var edge: run_mod.Edge = .{
            .allocator = allocator,
            .io = io,
            .found = found.*,
            .current_version = live,
            .launch_counted = true,
            .shown_token = ticket.token,
        };
        if (self.key) |key| edge.public_key = key;
        if (edge.begin() != .run) return;
        if (play == .shows) edge.noteShown();
        // Shown or not, this stand-in ends here (a crash lets go the same way).
        edge.close();
    }

    fn close(context: *anyopaque) void {
        of(context).line("close", .{});
    }

    pub fn deinit(self: *FakeDoor) void {
        self.log.deinit(allocator);
    }
};
