//! **Connect itch.io, the install: butler from itch.io itself**.
//!
//! When no butler is found (`publish_butler.find`), the `/publish` sheet's
//! **Connect itch.io** — and `zigame publish <dir> connect` — downloads it from
//! itch.io's own distribution server, **broth**, checks it, and keeps it in the
//! engine's per-user tools folder:
//!
//! ```
//! %LOCALAPPDATA%\zigame\tools\butler\            (Windows)
//! $XDG_DATA_HOME/zigame/tools/butler/            (Linux; else ~/.local/share/…)
//! ~/Library/Application Support/zigame/tools/butler/   (macOS)
//! ```
//!
//! **Never onto PATH**: nothing here touches the environment, a shell profile
//! or the registry. `publish_butler.find` looks in this folder after PATH, and
//! the sheet says where butler went; a terminal still has to be told.
//!
//! **What is checked, before anything is kept:**
//!
//!   * **Windows** — the newest build (`broth.itch.zone/butler/windows-amd64/
//!     LATEST`, then that version's `archive/default`, so the archive checked is
//!     the version named). Every executable in it (`.exe`, `.dll`, a script)
//!     must carry an Authenticode signature Windows trusts whose subject is
//!     **itch corp.** (common name and organisation: `authenticode.zig`). A
//!     script cannot carry one, so only itch corp.'s signed programs are ever
//!     installed. All three files of the real archive are signed so.
//!   * **Elsewhere** — broth publishes no plain checksum (only a
//!     brotli-compressed wharf signature), and a checksum fetched from the same
//!     server as the archive proves nothing about the server. So the engine
//!     PINS one: the version this engine was made with and its archive's
//!     SHA-256 (`pinFor`), downloaded by version and compared before a byte is
//!     unpacked. A newer butler is `butler upgrade`, the person's.
//!
//! A refusal keeps nothing: the archive and the unpacked files are staged
//! beside the install folder and deleted, and an existing install is only
//! replaced once the new one is complete.
//!
//! The network is an `update.Fetcher` and the signature check a `Verifier`,
//! so a test hands in a fake broth and a fake Windows (`src/ops/gate14/
//! fixture.zig`) and nothing here reaches either for real.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const authenticode = @import("authenticode.zig");
const log = @import("../util/log.zig").scoped(.publish);
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// itch.io's distribution server for butler.
pub const broth_url = "https://broth.itch.zone/butler";
/// Where to read about butler when the install cannot help.
pub const install_url = "https://itch.io/docs/butler/";
/// The folder under the tools folder butler is kept in.
pub const install_dir_name = "butler";
/// The engine's per-user tools folder, under its data folder.
pub const tools_dir_name = "tools";
/// Largest archive accepted (the real one is about 10 MB).
pub const max_archive_bytes: u64 = 64 << 20;
/// Longest version string broth may answer.
pub const max_version_bytes = 32;
/// Whose signature every executable of the Windows archive carries.
pub const signer_name = "itch corp.";
/// How long the archive's download may take.
pub const download_budget_ms: u32 = 10 * 60 * 1000;

/// A broth channel: butler's build for one platform.
pub const Channel = enum {
    windows_amd64,
    linux_amd64,
    linux_arm64,
    darwin_amd64,
    darwin_arm64,

    /// broth's name for it.
    pub fn key(self: Channel) []const u8 {
        return switch (self) {
            .windows_amd64 => "windows-amd64",
            .linux_amd64 => "linux-amd64",
            .linux_arm64 => "linux-arm64",
            .darwin_amd64 => "darwin-amd64",
            .darwin_arm64 => "darwin-arm64",
        };
    }

    /// How its download is checked.
    pub fn method(self: Channel) Method {
        return if (self == .windows_amd64) .authenticode else .checksum;
    }

    /// The executable's name in the archive.
    pub fn executableName(self: Channel) []const u8 {
        return if (self == .windows_amd64) "butler.exe" else "butler";
    }

    /// This machine's channel; null where broth has none.
    pub fn host() ?Channel {
        return switch (builtin.os.tag) {
            .windows => if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) .windows_amd64 else null,
            .linux => switch (builtin.cpu.arch) {
                .x86_64 => .linux_amd64,
                .aarch64 => .linux_arm64,
                else => null,
            },
            .macos => switch (builtin.cpu.arch) {
                .x86_64 => .darwin_amd64,
                .aarch64 => .darwin_arm64,
                else => null,
            },
            else => null,
        };
    }
};

/// How a download is checked.
pub const Method = enum {
    /// Every executable signed by itch corp. (Windows).
    authenticode,
    /// The archive's SHA-256 equals the engine's pin.
    checksum,
};

/// A butler version and its archive's SHA-256, as this engine pins them.
pub const Pin = struct {
    version: []const u8,
    /// Lower-case hex.
    sha256: []const u8,
};

/// The pinned archive for a checksum-checked channel (measured 2026-09-27
/// from broth's 15.31.0, the LATEST of that day); null where the engine pins
/// none (the install then says where to get butler).
pub fn pinFor(channel: Channel) ?Pin {
    return switch (channel) {
        .linux_amd64 => .{ .version = "15.31.0", .sha256 = "4f2a3f22b12f870923504d4b6935535cad377b45859f5fe9419e3adc0611a48c" },
        .darwin_arm64 => .{ .version = "15.31.0", .sha256 = "5a5fcd3dc83de480748223388d9b5d6eab8df786bedb5d6730ffe59df87b2c5b" },
        .windows_amd64, .linux_arm64, .darwin_amd64 => null,
    };
}

/// Who signed a file: Windows' answer (`authenticode.verify`), or a test's.
pub const Verifier = struct {
    context: ?*anyopaque = null,
    vtable: *const VTable,

    pub const VTable = struct {
        verify: *const fn (context: ?*anyopaque, allocator: Allocator, path: []const u8) authenticode.Error!authenticode.Verdict,
    };

    pub fn verify(self: Verifier, allocator: Allocator, path: []const u8) authenticode.Error!authenticode.Verdict {
        return self.vtable.verify(self.context, allocator, path);
    }
};

/// Windows itself.
pub const windows_verifier: Verifier = .{ .vtable = &.{ .verify = verifyWithWindows } };

fn verifyWithWindows(context: ?*anyopaque, allocator: Allocator, path: []const u8) authenticode.Error!authenticode.Verdict {
    _ = context;
    return authenticode.verify(allocator, path);
}

/// What locates the per-user tools folder. Null fields are unset.
pub const ToolsEnv = struct {
    /// `LOCALAPPDATA` (Windows).
    local_app_data: ?[]const u8 = null,
    /// `XDG_DATA_HOME` (Linux).
    xdg_data_home: ?[]const u8 = null,
    /// `USERPROFILE` / `HOME`.
    home: ?[]const u8 = null,
};

/// The engine's per-user tools folder (see the file comment); null when the
/// environment names no home. Caller frees.
pub fn toolsDirWith(allocator: Allocator, env: ToolsEnv) error{OutOfMemory}!?[]u8 {
    switch (builtin.os.tag) {
        .windows => {
            if (nonEmpty(env.local_app_data)) |local| return try std.fs.path.join(allocator, &.{ local, "zigame", tools_dir_name });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "AppData", "Local", "zigame", tools_dir_name });
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "zigame", tools_dir_name });
        },
        else => {
            if (nonEmpty(env.xdg_data_home)) |xdg| return try std.fs.path.join(allocator, &.{ xdg, "zigame", tools_dir_name });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, ".local", "share", "zigame", tools_dir_name });
        },
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// `<tools>/butler`. Caller frees.
pub fn installDir(allocator: Allocator, tools_dir: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.join(allocator, &.{ tools_dir, install_dir_name });
}

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// broth: the network, or a test's fake.
    fetcher: update.Fetcher,
    /// The per-user tools folder (`toolsDirWith`).
    tools_dir: []const u8,
    /// Which build; null is this machine's.
    channel: ?Channel = null,
    /// Who signed a file (Windows); null is Windows itself.
    verifier: ?Verifier = null,
    /// The archive a checksum-checked channel must be; null is `pinFor`.
    pin: ?Pin = null,
};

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
            // Never end inside a UTF-8 sequence: the sheet draws these bytes.
            while (length > 0 and self.buffer[length - 1] & 0xC0 == 0x80) length -= 1;
            if (length > 0 and self.buffer[length - 1] & 0x80 != 0) length -= 1;
            @memcpy(self.buffer[length..][0..ellipsis.len], ellipsis);
            length += ellipsis.len;
        }
        self.len = length;
    }

    /// A sentence made from `format`.
    pub fn of(comptime format: []const u8, args: anytype) Words {
        var words = Words{};
        words.set(format, args);
        return words;
    }
};

/// A finished install.
pub const Installed = struct {
    /// butler's absolute path; the caller's allocator owns it.
    path: []u8,
    version_buffer: [max_version_bytes]u8 = undefined,
    version_len: usize = 0,
    /// How it was checked ("every executable signed by itch corp.").
    proof: Words = .{},

    pub fn version(self: *const Installed) []const u8 {
        return self.version_buffer[0..self.version_len];
    }
};

/// What an install did.
pub const Outcome = union(enum) {
    installed: Installed,
    /// Nothing was kept; why, in a person's words.
    refused: Words,
};

/// Download, check and unpack butler into `<tools_dir>/butler` (see the file
/// comment). A refusal leaves the tools folder as it was.
pub fn install(options: Options) error{OutOfMemory}!Outcome {
    const allocator = options.allocator;
    const io = options.io;
    const channel = options.channel orelse Channel.host() orelse
        return .{ .refused = Words.of("itch.io publishes no butler for this platform: see {s}", .{install_url}) };

    // The version: the newest (Windows, checked by signature) or the pinned
    // one (checked by checksum).
    var version_buffer: [max_version_bytes]u8 = undefined;
    var pin: ?Pin = null;
    const version: []const u8 = switch (channel.method()) {
        .checksum => blk: {
            const pinned = options.pin orelse pinFor(channel) orelse
                return .{ .refused = Words.of("this engine pins no butler for {s}, so it cannot check a download: install butler from {s}", .{ channel.key(), install_url }) };
            pin = pinned;
            break :blk pinned.version;
        },
        .authenticode => switch (try latestVersion(allocator, options.fetcher, channel, &version_buffer)) {
            .version => |named| named,
            .refused => |words| return .{ .refused = words },
        },
    };

    const url = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/archive/default", .{ broth_url, channel.key(), version });
    defer allocator.free(url);
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    {
        var guard_buffer: [64 * 1024]u8 = undefined;
        var guarded = update.Guarded.init(&body.writer, max_archive_bytes, &guard_buffer);
        options.fetcher.fetch(url, &guarded.writer) catch |err| return .{ .refused = fetchWords(err, url) };
        guarded.writer.flush() catch return .{ .refused = Words.of("butler's archive from {s} is larger than {d} MB: not kept", .{ url, max_archive_bytes >> 20 }) };
    }
    const archive = body.written();
    if (archive.len == 0) return .{ .refused = Words.of("broth answered an empty archive for {s}", .{url}) };

    var proof = Words{};
    if (pin) |pinned| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(&hex, pinned.sha256)) {
            log.warn("butler install: {s} has SHA-256 {s}, not the pinned {s}", .{ url, &hex, pinned.sha256 });
            return .{ .refused = Words.of("the butler {s} download's SHA-256 is {s}, not the {s} this engine pins: nothing was kept", .{ version, hex[0..16], pinned.sha256[0..@min(16, pinned.sha256.len)] }) };
        }
        proof.set("its SHA-256 is the one this engine pins ({s}…)", .{hex[0..16]});
    }

    // Stage beside the install folder, so the swap is a rename on one volume.
    Dir.cwd().createDirPath(io, options.tools_dir) catch |err|
        return .{ .refused = Words.of("the tools folder {s} could not be made ({s})", .{ options.tools_dir, @errorName(err) }) };
    const staging = try std.fs.path.join(allocator, &.{ options.tools_dir, install_dir_name ++ ".new" });
    defer allocator.free(staging);
    const archive_path = try std.fs.path.join(allocator, &.{ options.tools_dir, install_dir_name ++ ".download.zip" });
    defer allocator.free(archive_path);
    Dir.cwd().deleteTree(io, staging) catch {};
    defer Dir.cwd().deleteTree(io, staging) catch {};
    defer Dir.cwd().deleteFile(io, archive_path) catch {};
    Dir.cwd().writeFile(io, .{ .sub_path = archive_path, .data = archive }) catch |err|
        return .{ .refused = Words.of("butler's archive could not be written to {s} ({s})", .{ archive_path, @errorName(err) }) };
    if (unpack(io, archive_path, staging)) |problem| return .{ .refused = problem };

    const staged_executable = try std.fs.path.join(allocator, &.{ staging, channel.executableName() });
    defer allocator.free(staged_executable);
    if (channel.method() == .authenticode) {
        switch (try verifyAll(allocator, io, options.verifier orelse windows_verifier, staging, channel)) {
            .ok => |count| proof.set("every executable in it ({d}) is signed by {s}, and Windows trusts the signature", .{ count, signer_name }),
            .refused => |words| return .{ .refused = words },
        }
    } else {
        if (!isFile(io, staged_executable)) return .{ .refused = Words.of("butler's archive for {s} holds no {s}", .{ channel.key(), channel.executableName() }) };
        makeExecutable(io, staging, channel.executableName());
    }

    // Swap: the old install aside, the new one in, the old one gone.
    const target = try installDir(allocator, options.tools_dir);
    defer allocator.free(target);
    const aside = try std.fs.path.join(allocator, &.{ options.tools_dir, install_dir_name ++ ".old" });
    defer allocator.free(aside);
    Dir.cwd().deleteTree(io, aside) catch {};
    const had_one = if (Dir.cwd().access(io, target, .{})) |_| true else |_| false;
    if (had_one) {
        Dir.cwd().rename(target, Dir.cwd(), aside, io) catch |err|
            return .{ .refused = Words.of("the butler already in {s} could not be replaced ({s}): is it running?", .{ target, @errorName(err) }) };
    }
    Dir.cwd().rename(staging, Dir.cwd(), target, io) catch |err| {
        if (had_one) Dir.cwd().rename(aside, Dir.cwd(), target, io) catch {};
        return .{ .refused = Words.of("butler could not be moved into {s} ({s})", .{ target, @errorName(err) }) };
    };
    if (had_one) Dir.cwd().deleteTree(io, aside) catch {};

    const path = try std.fs.path.join(allocator, &.{ target, installedExecutable(io, target, channel) });
    var installed = Installed{ .path = path, .proof = proof };
    installed.version_len = @min(version.len, installed.version_buffer.len);
    @memcpy(installed.version_buffer[0..installed.version_len], version[0..installed.version_len]);
    log.info("butler {s} installed into {s} ({s})", .{ installed.version(), target, proof.text() });
    return .{ .installed = installed };
}

/// The name the installed executable has: the channel's own, or — only ever
/// in a test, whose fake Windows approves a script — the first of butler's
/// other names that is there.
fn installedExecutable(io: std.Io, dir: []const u8, channel: Channel) []const u8 {
    const names: []const []const u8 = if (channel == .windows_amd64) &.{ "butler.exe", "butler.cmd", "butler.bat" } else &.{"butler"};
    for (names) |name| {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const candidate = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ dir, std.fs.path.sep, name }) catch continue;
        if (isFile(io, candidate)) return name;
    }
    return channel.executableName();
}

const Latest = union(enum) {
    version: []const u8,
    refused: Words,
};

/// `<broth>/<channel>/LATEST`: the newest version's name, checked to be one.
fn latestVersion(allocator: Allocator, fetcher: update.Fetcher, channel: Channel, buffer: *[max_version_bytes]u8) error{OutOfMemory}!Latest {
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}/LATEST", .{ broth_url, channel.key() });
    defer allocator.free(url);
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    var guard_buffer: [256]u8 = undefined;
    var guarded = update.Guarded.init(&body.writer, 256, &guard_buffer);
    fetcher.fetch(url, &guarded.writer) catch |err| return .{ .refused = fetchWords(err, url) };
    guarded.writer.flush() catch return .{ .refused = Words.of("broth's answer for the newest butler ({s}) is not a version", .{url}) };
    const named = std.mem.trim(u8, body.written(), " \t\r\n");
    if (!validVersion(named)) return .{ .refused = Words.of("broth's answer for the newest butler ({s}) is not a version", .{url}) };
    @memcpy(buffer[0..named.len], named);
    return .{ .version = buffer[0..named.len] };
}

/// A version broth may name: `15.31.0`, `15.31.0-rc.1`. Nothing that could
/// climb out of a URL path.
pub fn validVersion(text: []const u8) bool {
    if (text.len == 0 or text.len > max_version_bytes) return false;
    if (!std.ascii.isDigit(text[0])) return false;
    for (text) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '+')) return false;
    }
    return std.mem.indexOf(u8, text, "..") == null;
}

fn fetchWords(err: update.FetchError, url: []const u8) Words {
    return switch (err) {
        error.Timeout => Words.of("itch.io did not answer in time ({s}): try again", .{url}),
        error.WriteFailed => Words.of("butler's archive from {s} is larger than {d} MB: not kept", .{ url, max_archive_bytes >> 20 }),
        error.OutOfMemory => Words.of("out of memory while downloading {s}", .{url}),
        error.BadUrl, error.FetchFailed => Words.of("butler could not be downloaded from {s}: check the connection and try again", .{url}),
    };
}

const max_archive_entries: usize = 64;
const max_unpacked_bytes: u64 = 256 * 1024 * 1024;

/// Unpack the zip at `archive_path` into `dest` (made fresh); null when every
/// entry came out, else why not.
fn unpack(io: std.Io, archive_path: []const u8, dest: []const u8) ?Words {
    {
        const check_file = Dir.cwd().openFile(io, archive_path, .{}) catch |err| return Words.of("the downloaded archive could not be read ({s})", .{@errorName(err)});
        defer check_file.close(io);
        var check_buffer: [16 * 1024]u8 = undefined;
        var check_reader = check_file.reader(io, &check_buffer);
        var iter = std.zip.Iterator.init(&check_reader) catch |err|
            return Words.of("butler's archive could not be unpacked ({s}): nothing was kept", .{@errorName(err)});
        var entries: usize = 0;
        var total_uncompressed: u64 = 0;
        while (iter.next() catch |err| return Words.of("butler's archive could not be unpacked ({s}): nothing was kept", .{@errorName(err)})) |entry| {
            entries += 1;
            if (entries > max_archive_entries) return Words.of("butler's archive holds more than {d} files: nothing was kept", .{max_archive_entries});
            total_uncompressed = std.math.add(u64, total_uncompressed, entry.uncompressed_size) catch return Words.of("butler's archive unpacked past {d} MB: nothing was kept", .{max_unpacked_bytes >> 20});
            if (total_uncompressed > max_unpacked_bytes) return Words.of("butler's archive unpacks past {d} MB: nothing was kept", .{max_unpacked_bytes >> 20});
        }
    }
    Dir.cwd().createDirPath(io, dest) catch |err| return Words.of("{s} could not be made ({s})", .{ dest, @errorName(err) });
    var out = Dir.cwd().openDir(io, dest, .{}) catch |err| return Words.of("{s} could not be opened ({s})", .{ dest, @errorName(err) });
    defer out.close(io);
    const file = Dir.cwd().openFile(io, archive_path, .{}) catch |err| return Words.of("the downloaded archive could not be read ({s})", .{@errorName(err)});
    defer file.close(io);
    var read_buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    // Entry names are checked by `std.zip` (no absolute path, no `..`).
    std.zip.extract(out, &reader, .{ .allow_backslashes = true }) catch |err|
        return Words.of("butler's archive could not be unpacked ({s}): nothing was kept", .{@errorName(err)});
    return null;
}

const Checked = union(enum) {
    /// How many executables were checked.
    ok: usize,
    refused: Words,
};

/// Extensions that run code on Windows: each file with one must carry itch
/// corp.'s signature. Anything else in the archive must be plain text notice data.
const runnable_extensions = [_][]const u8{ ".exe", ".dll", ".cmd", ".bat", ".com", ".ps1", ".msi", ".scr", ".vbs", ".js", ".cpl", ".sys", ".ocx" };
const allowed_data_extensions = [_][]const u8{ ".txt", ".md", ".json" };

fn runnable(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    for (runnable_extensions) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

fn allowedDataFile(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    if (extension.len == 0) {
        return std.ascii.eqlIgnoreCase(name, "LICENSE") or std.ascii.eqlIgnoreCase(name, "NOTICE") or std.ascii.eqlIgnoreCase(name, "README");
    }
    for (allowed_data_extensions) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

/// Every runnable file under `staging` is signed by itch corp. and trusted,
/// and butler's own executable is one of them.
fn verifyAll(allocator: Allocator, io: std.Io, verifier: Verifier, staging: []const u8, channel: Channel) error{OutOfMemory}!Checked {
    var dir = Dir.cwd().openDir(io, staging, .{ .iterate = true }) catch |err|
        return .{ .refused = Words.of("the unpacked archive could not be read ({s})", .{@errorName(err)}) };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var checked: usize = 0;
    var has_executable = false;
    while (walker.next(io) catch |err| return .{ .refused = Words.of("the unpacked archive could not be read ({s})", .{@errorName(err)}) }) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return .{ .refused = Words.of("{s} in butler's archive is not a plain file: nothing was kept", .{entry.path}) };
        if (!runnable(entry.basename)) {
            if (!allowedDataFile(entry.basename)) {
                return .{ .refused = Words.of("{s} in butler's archive is an unexpected file type: nothing was kept", .{entry.path}) };
            }
            continue;
        }
        const path = try std.fs.path.join(allocator, &.{ staging, entry.path });
        defer allocator.free(path);
        const verdict = verifier.verify(allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotSupported, error.BadPath => return .{ .refused = Words.of("{s} could not be checked for a signature ({s}): nothing was kept", .{ entry.path, @errorName(err) }) },
        };
        switch (verdict) {
            .unsigned => return .{ .refused = Words.of("{s} in butler's archive is not signed, so it cannot be shown to be itch corp.'s: nothing was kept", .{entry.path}) },
            .untrusted => |code| return .{ .refused = Words.of("{s} in butler's archive is not trusted by Windows: {s} (0x{X:0>8}); nothing was kept", .{ entry.path, authenticode.describe(code), code }) },
            .trusted => |signer| {
                if (!std.mem.eql(u8, signer.commonName(), signer_name) or !std.mem.eql(u8, signer.organization(), signer_name)) {
                    return .{ .refused = Words.of("{s} in butler's archive is signed by \"{s}\" ({s}), not {s}: nothing was kept", .{ entry.path, signer.commonName(), signer.organization(), signer_name }) };
                }
            },
        }
        checked += 1;
        if (isButler(entry.path, channel)) has_executable = true;
    }
    if (!has_executable) return .{ .refused = Words.of("butler's archive for {s} holds no signed {s}: nothing was kept", .{ channel.key(), channel.executableName() }) };
    return .{ .ok = checked };
}

/// The archive's butler: `butler.exe` at its root (or, in a test whose fake
/// Windows approves a script, `butler.cmd` / `butler.bat`).
fn isButler(relative: []const u8, channel: Channel) bool {
    if (channel != .windows_amd64) return std.mem.eql(u8, relative, "butler");
    for ([_][]const u8{ "butler.exe", "butler.cmd", "butler.bat" }) |name| {
        if (std.ascii.eqlIgnoreCase(relative, name)) return true;
    }
    return false;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// `chmod 0755` on POSIX (a zip made on Windows carries no mode, and
/// `std.zip` sets none); nothing on Windows.
fn makeExecutable(io: std.Io, dir_path: []const u8, name: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var dir = Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{}) catch |err|
        log.warn("butler install: could not make {s} executable ({s})", .{ name, @errorName(err) });
}

test {
    _ = @import("butler_install_tests.zig");
}
