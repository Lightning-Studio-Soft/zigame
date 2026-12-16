//! **Installing Blender for this user** (docs/ASSETS.md → "The
//! art pipeline" → "Setting up"): the official portable build from
//! blender.org, into zigame's per-user tools folder, never onto PATH, no
//! administrator rights.
//!
//! ```
//! %LOCALAPPDATA%\zigame\tools\blender\            (Windows)
//! $XDG_DATA_HOME/zigame/tools/blender/            (Linux; else ~/.local/share/…)
//! ```
//!
//! **What is checked, before anything is kept.** The engine PINS one release
//! per platform (`pinFor`): the current LTS, its download URL and the SHA-256
//! blender.org publishes for that file (`blender-<version>.sha256` beside the
//! archive; the values in the table were read from it by hand and are what a
//! checksum-checked install compares against). A download whose digest is not
//! the pin's is refused with nothing kept — the archive is held in memory and
//! never written. A checksum fetched from the same server as the archive
//! would prove nothing about the server, which is why the pin lives here.
//!
//! **What is not pinned.** macOS ships only a `.dmg`, which needs `hdiutil`;
//! this engine does not attach disk images, so a Mac is told where to get
//! Blender and `find` picks up `/Applications/Blender.app`.
//!
//! A refusal keeps nothing: the archive and the unpacked files are staged
//! beside the install folder and deleted, and an existing install is only
//! replaced once the new one is complete and answers `--version`.
//!
//! The network is an `update.Fetcher`, so a test hands in a fake blender.org
//! (`src/ops/gate23/fixture.zig`) and nothing here reaches it for real.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("../package/update.zig");
const discover = @import("discover.zig");
const log = @import("../util/log.zig").scoped(.blender);

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where to read about Blender when the install cannot help.
pub const download_page = "https://www.blender.org/download/lts/";
/// The release this engine installs (the current LTS on 2026-09-28).
pub const pinned_version = "5.2.2";
/// Largest archive accepted (the real ones are about 400 MB).
pub const max_archive_bytes: u64 = 1024 << 20;
/// How long the download may take.
pub const download_budget_ms: u32 = 30 * 60 * 1000;

/// How a release archive is packed.
pub const Layout = enum { zip, tar_xz };

/// One pinned release for one platform.
pub const Pin = struct {
    version: []const u8,
    url: []const u8,
    /// Lower-case hex, as `blender-<version>.sha256` lists it.
    sha256: []const u8,
    layout: Layout,
    /// The folder at the top of the archive (`blender-5.2.2-windows-x64`).
    top_folder: []const u8,
    /// The executable inside it.
    executable: []const u8,
    /// The archive's size in bytes as blender.org lists it (0: not checked).
    size: u64 = 0,
};

/// The pin for this machine; null where the engine has none (macOS).
pub fn pinFor(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?Pin {
    return switch (os) {
        .windows => switch (arch) {
            .x86_64 => .{
                .version = pinned_version,
                .url = "https://download.blender.org/release/Blender5.2/blender-5.2.2-windows-x64.zip",
                .sha256 = "3849d17a682cba006075aaa3f3597ecb5c9c30ec31035b2e092c53e40679b535",
                .layout = .zip,
                .top_folder = "blender-5.2.2-windows-x64",
                .executable = "blender.exe",
                .size = 404453484,
            },
            .aarch64 => .{
                .version = pinned_version,
                .url = "https://download.blender.org/release/Blender5.2/blender-5.2.2-windows-arm64.zip",
                .sha256 = "2e90b53c9443cc56d2be75a61550a38e4aba942c8cded046ceff98ed58ebc67b",
                .layout = .zip,
                .top_folder = "blender-5.2.2-windows-arm64",
                .executable = "blender.exe",
                .size = 274036892,
            },
            else => null,
        },
        .linux => switch (arch) {
            .x86_64 => .{
                .version = pinned_version,
                .url = "https://download.blender.org/release/Blender5.2/blender-5.2.2-linux-x64.tar.xz",
                .sha256 = "84098912789dc450e95697c4184fb8a90acbe5111c2ba4aede3fecb57806a168",
                .layout = .tar_xz,
                .top_folder = "blender-5.2.2-linux-x64",
                .executable = "blender",
                .size = 383295504,
            },
            else => null,
        },
        else => null,
    };
}

/// The pin for the machine this engine runs on.
pub fn hostPin() ?Pin {
    return pinFor(builtin.os.tag, builtin.cpu.arch);
}

/// Room for an answer's words.
pub const max_words = 640;

/// A sentence, in fixed storage (nothing to free).
pub const Words = struct {
    buffer: [max_words]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Words) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Words that do not fit are cut on a whole character, with "...".
    pub fn set(self: *Words, comptime format: []const u8, args: anytype) void {
        const ellipsis = "...";
        var writer: std.Io.Writer = .fixed(self.buffer[0 .. self.buffer.len - ellipsis.len]);
        const cut = if (writer.print(format, args)) |_| false else |_| true;
        var length = writer.buffered().len;
        if (cut) {
            while (length > 0 and self.buffer[length - 1] & 0xC0 == 0x80) length -= 1;
            if (length > 0 and self.buffer[length - 1] & 0x80 != 0) length -= 1;
            @memcpy(self.buffer[length..][0..ellipsis.len], ellipsis);
            length += ellipsis.len;
        }
        self.len = length;
    }

    pub fn of(comptime format: []const u8, args: anytype) Words {
        var words = Words{};
        words.set(format, args);
        return words;
    }
};

/// A finished install.
pub const Installed = struct {
    /// Blender's absolute path; the caller's allocator owns it.
    path: []u8,
    version: discover.Version,
    /// How it was checked.
    proof: Words = .{},
};

/// What an install did.
pub const Outcome = union(enum) {
    installed: Installed,
    /// Nothing was kept; why, in a person's words.
    refused: Words,
};

/// What a download reports as it goes (the console card, the CLI).
pub const Progress = struct {
    context: ?*anyopaque = null,
    call: *const fn (context: ?*anyopaque, stage: []const u8) void,

    pub fn say(self: Progress, stage: []const u8) void {
        self.call(self.context, stage);
    }
};

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// blender.org: the network, or a test's fake.
    fetcher: update.Fetcher,
    /// The per-user tools folder (`butler_install.toolsDirWith`).
    tools_dir: []const u8,
    /// The release to install; null is this machine's pin.
    pin: ?Pin = null,
    /// Told each stage as it starts; null tells nobody.
    progress: ?Progress = null,
};

/// `<tools>/blender`. Caller frees.
pub const installDir = discover.installDir;

/// Download, check and unpack Blender into `<tools_dir>/blender` (see the
/// file comment). A refusal leaves the tools folder as it was.
pub fn install(options: Options) error{OutOfMemory}!Outcome {
    const allocator = options.allocator;
    const io = options.io;
    const pin = options.pin orelse hostPin() orelse
        return .{ .refused = Words.of("this engine pins no Blender for this platform, so it cannot check a download: install Blender from {s} and it will be found", .{download_page}) };

    // ─── Download, into memory: nothing is written before it is checked ────
    say(options.progress, "downloading");
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    {
        var guard_buffer: [64 * 1024]u8 = undefined;
        var guarded = update.Guarded.init(&body.writer, max_archive_bytes, &guard_buffer);
        options.fetcher.fetch(pin.url, &guarded.writer) catch |err| return .{ .refused = fetchWords(err, pin.url) };
        guarded.writer.flush() catch return .{ .refused = Words.of("Blender's archive from {s} is larger than {d} MB: not kept", .{ pin.url, max_archive_bytes >> 20 }) };
    }
    const archive = body.written();
    if (archive.len == 0) return .{ .refused = Words.of("blender.org answered an empty archive for {s}", .{pin.url}) };
    if (pin.size != 0 and archive.len != pin.size) {
        return .{ .refused = Words.of("the Blender {s} download is {d} bytes, not the {d} blender.org lists: nothing was kept", .{ pin.version, archive.len, pin.size }) };
    }

    // ─── The checksum, against the pin ─────────────────────────────────────
    say(options.progress, "checking");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.ascii.eqlIgnoreCase(&hex, pin.sha256)) {
        log.warn("blender install: {s} has SHA-256 {s}, not the pinned {s}", .{ pin.url, &hex, pin.sha256 });
        return .{ .refused = Words.of("the Blender {s} download's SHA-256 is {s}, not the {s} blender.org publishes and this engine pins: nothing was kept", .{ pin.version, hex[0..16], pin.sha256[0..@min(16, pin.sha256.len)] }) };
    }
    var proof = Words.of("its SHA-256 is the one blender.org publishes and this engine pins ({s}…)", .{hex[0..16]});

    // ─── Stage beside the install folder, so the swap is a rename ──────────
    say(options.progress, "unpacking");
    Dir.cwd().createDirPath(io, options.tools_dir) catch |err|
        return .{ .refused = Words.of("the tools folder {s} could not be made ({s})", .{ options.tools_dir, @errorName(err) }) };
    const staging = try std.fs.path.join(allocator, &.{ options.tools_dir, discover.install_dir_name ++ ".new" });
    defer allocator.free(staging);
    const archive_name = switch (pin.layout) {
        .zip => discover.install_dir_name ++ ".download.zip",
        .tar_xz => discover.install_dir_name ++ ".download.tar.xz",
    };
    const archive_path = try std.fs.path.join(allocator, &.{ options.tools_dir, archive_name });
    defer allocator.free(archive_path);
    Dir.cwd().deleteTree(io, staging) catch {};
    defer Dir.cwd().deleteTree(io, staging) catch {};
    defer Dir.cwd().deleteFile(io, archive_path) catch {};
    Dir.cwd().writeFile(io, .{ .sub_path = archive_path, .data = archive }) catch |err|
        return .{ .refused = Words.of("Blender's archive could not be written to {s} ({s})", .{ archive_path, @errorName(err) }) };
    if (unpack(allocator, io, pin.layout, archive_path, staging)) |problem| return .{ .refused = problem };

    // The archive's top folder becomes the install folder itself, so the
    // executable is `<tools>/blender/blender.exe`.
    const unpacked_root = try std.fs.path.join(allocator, &.{ staging, pin.top_folder });
    defer allocator.free(unpacked_root);
    const staged_executable = try std.fs.path.join(allocator, &.{ unpacked_root, pin.executable });
    defer allocator.free(staged_executable);
    if (!discover.isFile(io, staged_executable)) return .{ .refused = Words.of("Blender's archive holds no {s}/{s}: nothing was kept", .{ pin.top_folder, pin.executable }) };
    makeExecutable(io, unpacked_root, pin.executable);

    // ─── It runs, and it is the version pinned ─────────────────────────────
    say(options.progress, "verifying");
    const version = discover.readVersion(allocator, io, staged_executable) orelse
        return .{ .refused = Words.of("the unpacked Blender did not answer --version: nothing was kept", .{}) };
    var version_buffer: [32]u8 = undefined;
    const version_text = version.text(&version_buffer);
    if (!std.mem.eql(u8, version_text, pin.version)) {
        return .{ .refused = Words.of("the unpacked Blender says it is {s}, not the pinned {s}: nothing was kept", .{ version_text, pin.version }) };
    }

    // ─── Swap: the old install aside, the new one in, the old one gone ─────
    const target = try installDir(allocator, options.tools_dir);
    defer allocator.free(target);
    const aside = try std.fs.path.join(allocator, &.{ options.tools_dir, discover.install_dir_name ++ ".old" });
    defer allocator.free(aside);
    Dir.cwd().deleteTree(io, aside) catch {};
    const had_one = if (Dir.cwd().access(io, target, .{})) |_| true else |_| false;
    if (had_one) {
        Dir.cwd().rename(target, Dir.cwd(), aside, io) catch |err|
            return .{ .refused = Words.of("the Blender already in {s} could not be replaced ({s}): is it running?", .{ target, @errorName(err) }) };
    }
    Dir.cwd().rename(unpacked_root, Dir.cwd(), target, io) catch |err| {
        if (had_one) Dir.cwd().rename(aside, Dir.cwd(), target, io) catch {};
        return .{ .refused = Words.of("Blender could not be moved into {s} ({s})", .{ target, @errorName(err) }) };
    };
    if (had_one) Dir.cwd().deleteTree(io, aside) catch {};

    const path = try std.fs.path.join(allocator, &.{ target, pin.executable });
    // Into a fresh `Words`: a `set` reading its own buffer would alias.
    const whole_proof = Words.of("{s}; it answers --version {s}", .{ proof.text(), version_text });
    log.info("Blender {s} installed into {s} ({s})", .{ version_text, target, whole_proof.text() });
    return .{ .installed = .{ .path = path, .version = version, .proof = whole_proof } };
}

fn say(progress: ?Progress, stage: []const u8) void {
    if (progress) |told| told.say(stage);
}

fn fetchWords(err: update.FetchError, url: []const u8) Words {
    return switch (err) {
        error.Timeout => Words.of("blender.org did not answer in time ({s}): try again", .{url}),
        error.WriteFailed => Words.of("Blender's archive from {s} is larger than {d} MB: not kept", .{ url, max_archive_bytes >> 20 }),
        error.OutOfMemory => Words.of("out of memory while downloading {s}", .{url}),
        error.BadUrl, error.FetchFailed => Words.of("Blender could not be downloaded from {s}: check the connection and try again", .{url}),
    };
}

/// Unpack the archive at `archive_path` into `dest` (made fresh); null when
/// every entry came out, else why not. Entry names are checked by `std.zip`
/// / `std.tar` (no absolute path, no `..`).
fn unpack(allocator: Allocator, io: std.Io, layout: Layout, archive_path: []const u8, dest: []const u8) ?Words {
    Dir.cwd().createDirPath(io, dest) catch |err| return Words.of("{s} could not be made ({s})", .{ dest, @errorName(err) });
    var out = Dir.cwd().openDir(io, dest, .{}) catch |err| return Words.of("{s} could not be opened ({s})", .{ dest, @errorName(err) });
    defer out.close(io);
    const file = Dir.cwd().openFile(io, archive_path, .{}) catch |err| return Words.of("the downloaded archive could not be read ({s})", .{@errorName(err)});
    defer file.close(io);
    const read_buffer = allocator.alloc(u8, 256 * 1024) catch return Words.of("out of memory while unpacking", .{});
    defer allocator.free(read_buffer);
    var reader = file.reader(io, read_buffer);
    switch (layout) {
        .zip => std.zip.extract(out, &reader, .{ .allow_backslashes = true }) catch |err|
            return Words.of("Blender's archive could not be unpacked ({s}): nothing was kept", .{@errorName(err)}),
        .tar_xz => {
            const xz_buffer = allocator.alloc(u8, 256 * 1024) catch return Words.of("out of memory while unpacking", .{});
            defer allocator.free(xz_buffer);
            var decompress = std.compress.xz.Decompress.init(&reader.interface, allocator, xz_buffer) catch |err|
                return Words.of("Blender's archive is not an xz stream ({s}): nothing was kept", .{@errorName(err)});
            defer decompress.deinit();
            std.tar.pipeToFileSystem(io, out, &decompress.reader, .{ .mode_mode = .executable_bit_only }) catch |err|
                return Words.of("Blender's archive could not be unpacked ({s}): nothing was kept", .{@errorName(err)});
        },
    }
    return null;
}

/// `chmod 0755` on POSIX (a zip made on Windows carries no mode); nothing on Windows.
fn makeExecutable(io: std.Io, dir_path: []const u8, name: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var dir = Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{}) catch |err|
        log.warn("blender install: could not make {s} executable ({s})", .{ name, @errorName(err) });
}

test {
    _ = @import("install_tests.zig");
}
