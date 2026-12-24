//! **Runtimes** — the `zigame` launchers for the operating systems this
//! machine is not (docs/PACKAGING.md → "Cross-packaging").
//!
//! A bundle is a launcher plus a game (`bundle.zig`), and packaging used to copy
//! the running executable — so one machine packaged for its own OS only. A
//! runtime is the SAME engine built for another OS: the engine's release
//! workflow (`.github/workflows/release.yml`) builds one per OS on a tag and
//! attaches it to the GitHub Release, and this file pins them:
//!
//! ```
//! src/package/runtimes/<engine version>.json    embedded; one file per engine version
//! {
//!   "zigame_runtimes": 1,
//!   "engine": "1.0.0",
//!   "release": "https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0",
//!   "targets": {
//!     "linux-x86_64": { "url": "https://…/zigame-linux-x86_64", "size": 51234567, "sha256": "…" }
//!   }
//! }
//! ```
//!
//! The rules, each a test in `runtimes_tests.zig`:
//!
//!   * **the target this machine is never downloads anything**: it ships the
//!     running executable, exactly as before;
//!   * another target's runtime is fetched **on demand** into the per-user
//!     cache (`cacheDir`), through the updater's `update.Fetcher` — the same
//!     seam, so no test ever opens a socket — and kept under a folder named by
//!     its digest, so a refreshed manifest can never be answered by stale bytes;
//!   * **bytes that do not match are never run and never shipped**: the size
//!     and SHA-256 are checked on the download, the download is renamed into
//!     the cache only after both pass, and a cached file is re-hashed EVERY
//!     time it is used (a cache is somebody else's to write in);
//!   * a runtime must also BE that OS's executable — PE, ELF or Mach-O, read
//!     from its first bytes — so a manifest that pinned the wrong file for a
//!     target is refused rather than shipped;
//!   * **the browser module** (`zigame.wasm`, the web build `zigame build --web`
//!     ships) is pinned the same way, under a top-level `"web"` entry beside
//!     `"targets"`, cached as `<cache>/web-<digest>/zigame.wasm` and checked to
//!     be WebAssembly (`ensureWeb`) — so a downloaded editor builds for the
//!     browser with no source tree; **the engine archive** (`libzigame-web.a`,
//!     which a project's own Zig is linked with for the browser, D30 (9)) the
//!     same way under `"web_archive"`, cached as
//!     `<cache>/web_archive-<digest>/libzigame-web.a` and checked to be an ar
//!     archive (`ensureWebFile(.archive)`);
//!   * the manifest carries no signature: it is embedded, so it is exactly as
//!     trustworthy as the binary that carries it, and the digests are what bind
//!     the downloads to it. A target it does not pin is `RuntimeNotPinned`.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const engine_version = @import("../project/manifest.zig").engine_version;

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// Value of `zigame_runtimes`; a different one is not this format.
pub const format_version: u32 = 1;

/// The manifest this engine was released with, embedded. A new engine version
/// needs its own file (a compile error names it), even an empty one.
pub const pinned_json = @embedFile("runtimes/" ++ engine_version ++ ".json");

/// Largest runtime a manifest may pin. A ReleaseFast engine is tens of MB; a
/// gigabyte is a mistake or an attack, never a launcher.
pub const max_runtime_bytes: u64 = 1 << 30;

/// Length of a hex SHA-256.
pub const digest_hex_len = 64;

/// Hex characters of the digest in a cache folder's name.
pub const cache_id_len = 16;

/// The runtime's file name inside its cache folder (plus the target's extension).
pub const cached_stem = "zigame";

// ─── Targets ─────────────────────────────────────────────────────────────────

/// An operating system a bundle can be packaged for.
pub const Os = enum { windows, linux, macos };

/// How an executable file announces itself in its first bytes.
pub const Format = enum {
    /// Windows: `MZ`.
    pe,
    /// Linux: `\x7fELF`.
    elf,
    /// macOS: a thin (`feedface`/`feedfacf`, either byte order) or universal
    /// (`cafebabe`) Mach-O.
    mach_o,
    /// None of the above (a script, a truncated file, nothing at all).
    unknown,
};

/// A platform `zigame build` can package for. The keys are the updater's
/// (`update.targetKey`), so a runtime and an update name a platform the same way.
pub const Target = enum {
    windows_x86_64,
    linux_x86_64,
    macos_aarch64,

    /// `windows-x86_64`, `linux-x86_64`, `macos-aarch64`.
    pub fn key(self: Target) []const u8 {
        return switch (self) {
            .windows_x86_64 => "windows-x86_64",
            .linux_x86_64 => "linux-x86_64",
            .macos_aarch64 => "macos-aarch64",
        };
    }

    /// The target a key names, or null.
    pub fn parse(text: []const u8) ?Target {
        for (std.enums.values(Target)) |candidate| {
            if (std.mem.eql(u8, candidate.key(), text)) return candidate;
        }
        return null;
    }

    /// The target this build of the engine runs on, or null on a platform
    /// nothing is packaged for.
    pub fn host() ?Target {
        return comptime switch (builtin.os.tag) {
            .windows => if (builtin.cpu.arch == .x86_64) Target.windows_x86_64 else null,
            .linux => if (builtin.cpu.arch == .x86_64) Target.linux_x86_64 else null,
            .macos => if (builtin.cpu.arch == .aarch64) Target.macos_aarch64 else null,
            else => null,
        };
    }

    pub fn os(self: Target) Os {
        return switch (self) {
            .windows_x86_64 => .windows,
            .linux_x86_64 => .linux,
            .macos_aarch64 => .macos,
        };
    }

    /// `x86_64` or `aarch64`, as the artefact names spell it.
    pub fn arch(self: Target) []const u8 {
        return switch (self) {
            .windows_x86_64, .linux_x86_64 => "x86_64",
            .macos_aarch64 => "aarch64",
        };
    }

    /// What an executable for this target is called after its name: `.exe` or nothing.
    pub fn extension(self: Target) []const u8 {
        return switch (self.os()) {
            .windows => ".exe",
            .linux, .macos => "",
        };
    }

    /// The executable format this target runs.
    pub fn format(self: Target) Format {
        return switch (self.os()) {
            .windows => .pe,
            .linux => .elf,
            .macos => .mach_o,
        };
    }
};

/// The executable format `head` (the first bytes of a file) announces.
pub fn formatOfBytes(head: []const u8) Format {
    if (head.len >= 2 and head[0] == 'M' and head[1] == 'Z') return .pe;
    if (head.len >= 4 and std.mem.eql(u8, head[0..4], "\x7fELF")) return .elf;
    if (head.len >= 4) {
        const magic = head[0..4];
        const mach_o = [_][4]u8{
            .{ 0xcf, 0xfa, 0xed, 0xfe }, // 64-bit, little-endian (every Mac today)
            .{ 0xce, 0xfa, 0xed, 0xfe }, // 32-bit, little-endian
            .{ 0xfe, 0xed, 0xfa, 0xcf }, // 64-bit, big-endian
            .{ 0xfe, 0xed, 0xfa, 0xce }, // 32-bit, big-endian
            .{ 0xca, 0xfe, 0xba, 0xbe }, // universal ("fat")
        };
        for (mach_o) |candidate| {
            if (std.mem.eql(u8, magic, &candidate)) return .mach_o;
        }
    }
    return .unknown;
}

/// The executable format of the file at `path`.
pub fn formatOfFile(io: std.Io, path: []const u8) !Format {
    var file = try Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var head: [4]u8 = undefined;
    const length = try file.readPositionalAll(io, &head, 0);
    return formatOfBytes(head[0..length]);
}

// ─── The manifest ────────────────────────────────────────────────────────────

/// One pinned runtime.
pub const Entry = struct {
    /// `https://` URL of the executable itself (not an archive).
    url: []const u8,
    /// Its exact size in bytes.
    size: u64,
    /// Its SHA-256, lower-case hex.
    sha256: []const u8,
};

/// The file as JSON spells it; unknown members are refused (it is ours).
const Document = struct {
    zigame_runtimes: u32,
    engine: []const u8,
    release: []const u8 = "",
    targets: std.json.ArrayHashMap(Entry),
    /// The browser module (`zigame.wasm`); absent in a pin made before the
    /// release carried it.
    web: ?Entry = null,
    /// The engine archive (`libzigame-web.a`) a project's own Zig is linked
    /// with for the browser; absent in a pin made before the release carried it.
    web_archive: ?Entry = null,
};

/// The files the browser build takes from a release, each pinned beside the
/// runtimes under its own top-level key.
pub const WebFile = enum {
    /// `zigame.wasm`, the page's module (`"web"`).
    module,
    /// `libzigame-web.a`, the engine a project's own Zig is linked with for
    /// the browser (`"web_archive"`, D30 (9)).
    archive,

    /// Its key in the manifest, and its cache folder's prefix.
    pub fn key(self: WebFile) []const u8 {
        return switch (self) {
            .module => web_key,
            .archive => web_archive_key,
        };
    }

    /// The file it is kept and shipped as.
    pub fn fileName(self: WebFile) []const u8 {
        return switch (self) {
            .module => web_module_file,
            .archive => web_archive_file,
        };
    }

    /// What a person reads: "browser module", "engine archive".
    pub fn noun(self: WebFile) []const u8 {
        return switch (self) {
            .module => "browser module",
            .archive => "engine archive",
        };
    }
};

pub const ParseError = error{
    /// Not JSON, not `"zigame_runtimes": 1`, an unknown member or target key, or
    /// an entry that is not an https URL with a size and a 64-hex digest.
    NotARuntimeManifest,
    OutOfMemory,
};

/// A parsed, validated runtime manifest.
pub const Manifest = struct {
    parsed: std.json.Parsed(Document),
    entries: std.EnumArray(Target, ?Entry),

    /// The engine version the runtimes were built from.
    pub fn engine(self: *const Manifest) []const u8 {
        return self.parsed.value.engine;
    }

    /// The release page they were published on ("" when not named).
    pub fn release(self: *const Manifest) []const u8 {
        return self.parsed.value.release;
    }

    /// The runtime pinned for `target`, or null.
    pub fn entry(self: *const Manifest, target: Target) ?Entry {
        return self.entries.get(target);
    }

    /// The browser module pinned for `zigame build --web`, or null.
    pub fn web(self: *const Manifest) ?Entry {
        return self.parsed.value.web;
    }

    /// `file` as pinned, or null.
    pub fn webFile(self: *const Manifest, file: WebFile) ?Entry {
        return switch (file) {
            .module => self.parsed.value.web,
            .archive => self.parsed.value.web_archive,
        };
    }

    /// How many targets have a runtime.
    pub fn pinnedCount(self: *const Manifest) usize {
        var count: usize = 0;
        for (std.enums.values(Target)) |target| {
            if (self.entry(target) != null) count += 1;
        }
        return count;
    }

    pub fn deinit(self: *Manifest) void {
        self.parsed.deinit();
        self.* = undefined;
    }
};

/// Parse and validate a runtime manifest. Every string belongs to the result.
pub fn parse(allocator: Allocator, bytes: []const u8) ParseError!Manifest {
    // `.alloc_always`: the strings belong to the result, so a caller may free
    // the bytes it read the moment this returns. Unknown members are refused:
    // the file is generated, so an unknown one is a typo or a wrong file.
    var parsed = std.json.parseFromSlice(Document, allocator, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotARuntimeManifest,
    };
    errdefer parsed.deinit();
    if (parsed.value.zigame_runtimes != format_version) return error.NotARuntimeManifest;

    var entries = std.EnumArray(Target, ?Entry).initFill(null);
    var iterator = parsed.value.targets.map.iterator();
    while (iterator.next()) |pair| {
        const target = Target.parse(pair.key_ptr.*) orelse return error.NotARuntimeManifest;
        const entry = pair.value_ptr.*;
        if (!validEntry(entry)) return error.NotARuntimeManifest;
        entries.set(target, entry);
    }
    if (parsed.value.web_archive) |archive_entry| {
        if (!validEntry(archive_entry)) return error.NotARuntimeManifest;
    }
    if (parsed.value.web) |web_entry| {
        if (!validEntry(web_entry)) return error.NotARuntimeManifest;
    }
    return .{ .parsed = parsed, .entries = entries };
}

/// https, a plausible size, and a lower-case 64-hex digest (one spelling, so a
/// digest compares as bytes and names a cache folder the same way everywhere).
pub fn validEntry(entry: Entry) bool {
    if (!update.isSecureUrl(entry.url)) return false;
    if (entry.size == 0 or entry.size > max_runtime_bytes) return false;
    if (entry.sha256.len != digest_hex_len) return false;
    for (entry.sha256) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// The manifest this engine was released with (`pinned_json`).
pub fn pinned(allocator: Allocator) ParseError!Manifest {
    return parse(allocator, pinned_json);
}

// ─── The cache ───────────────────────────────────────────────────────────────

/// The environment the cache directory is read from. `null` fields are unset.
pub const CacheEnv = struct {
    /// `LOCALAPPDATA` (Windows).
    local_app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (POSIX).
    home: ?[]const u8 = null,
    /// `XDG_CACHE_HOME` (Linux).
    xdg_cache_home: ?[]const u8 = null,
};

/// `%LOCALAPPDATA%\zigame\runtimes` / `~/Library/Caches/zigame/runtimes` /
/// `$XDG_CACHE_HOME/zigame/runtimes`, else `~/.cache/zigame/runtimes`; null when
/// nothing says where. Caller frees.
pub fn cacheDirWith(allocator: Allocator, env: CacheEnv) ?[]u8 {
    const parts: []const []const u8 = switch (builtin.os.tag) {
        .windows => if (nonEmpty(env.local_app_data)) |local|
            &.{ local, app_dir_name, runtimes_dir_name }
        else if (nonEmpty(env.home)) |home|
            &.{ home, "AppData", "Local", app_dir_name, runtimes_dir_name }
        else
            return null,
        .macos => if (nonEmpty(env.home)) |home|
            &.{ home, "Library", "Caches", app_dir_name, runtimes_dir_name }
        else
            return null,
        else => if (nonEmpty(env.xdg_cache_home)) |xdg|
            &.{ xdg, app_dir_name, runtimes_dir_name }
        else if (nonEmpty(env.home)) |home|
            &.{ home, ".cache", app_dir_name, runtimes_dir_name }
        else
            return null,
    };
    return std.fs.path.join(allocator, parts) catch null;
}

const app_dir_name = "zigame";
const runtimes_dir_name = "runtimes";

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// `cacheDirWith` for the running process. Caller frees.
pub fn cacheDir(allocator: Allocator) ?[]u8 {
    var map = processEnviron().createMap(allocator) catch return null;
    defer map.deinit();
    return cacheDirWith(allocator, .{
        .local_app_data = map.get("LOCALAPPDATA"),
        .home = map.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME"),
        .xdg_cache_home = map.get("XDG_CACHE_HOME"),
    });
}

/// The process environment as library code can reach it: the PEB on Windows,
/// libc's `environ` when linked, otherwise empty (Zig master keeps the real one
/// in `std.process.Init`, which only the binary holds).
pub fn processEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    if (builtin.link_libc) {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        return .{ .block = .{ .slice = slice } };
    }
    return .empty;
}

/// `<cache>/<target key>-<first 16 hex of the digest>/zigame[.exe]`. Caller frees.
pub fn cachedPath(allocator: Allocator, cache_dir: []const u8, target: Target, entry: Entry) ![]u8 {
    const folder = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ target.key(), entry.sha256[0..@min(entry.sha256.len, cache_id_len)] });
    defer allocator.free(folder);
    const file_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ cached_stem, target.extension() });
    defer allocator.free(file_name);
    return std.fs.path.join(allocator, &.{ cache_dir, folder, file_name });
}

/// The browser module's key: its cache folder's prefix and its log name.
pub const web_key = "web";

/// The file the browser module is kept as (and shipped as, `web.module_file`).
pub const web_module_file = "zigame.wasm";

/// The engine archive's key: its cache folder's prefix and its log name.
pub const web_archive_key = "web_archive";

/// The file the engine archive is kept as (`native/web_link.zig`'s
/// `archive_file`: `zig build web` installs it beside the module).
pub const web_archive_file = "libzigame-web.a";

/// `<cache>/web-<first 16 hex of the digest>/zigame.wasm`. Caller frees.
pub fn cachedWebPath(allocator: Allocator, cache_dir: []const u8, entry: Entry) ![]u8 {
    return cachedWebFilePath(allocator, cache_dir, .module, entry);
}

/// `<cache>/<key>-<first 16 hex of the digest>/<file name>`. Caller frees.
pub fn cachedWebFilePath(allocator: Allocator, cache_dir: []const u8, file: WebFile, entry: Entry) ![]u8 {
    const folder = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ file.key(), entry.sha256[0..@min(entry.sha256.len, cache_id_len)] });
    defer allocator.free(folder);
    return std.fs.path.join(allocator, &.{ cache_dir, folder, file.fileName() });
}

/// Whether `head` (a file's first bytes) starts a WebAssembly binary: `\0asm`
/// and version 1.
pub fn isWasm(head: []const u8) bool {
    return head.len >= 8 and std.mem.eql(u8, head[0..8], "\x00asm\x01\x00\x00\x00");
}

/// Whether `head` starts an ar archive (a static library): `!<arch>\n`.
pub fn isArchive(head: []const u8) bool {
    return head.len >= 8 and std.mem.eql(u8, head[0..8], "!<arch>\n");
}

// ─── Resolving a launcher ────────────────────────────────────────────────────

pub const Error = error{
    /// The manifest names no runtime for this target: none was published for
    /// this engine version (yet).
    RuntimeNotPinned,
    /// No fetcher was given (offline) and the runtime is not in the cache.
    RuntimeNotCached,
    /// The download failed: no network, a non-200, a body longer than pinned.
    RuntimeFetchFailed,
    /// What arrived is not the pinned size.
    RuntimeSizeMismatch,
    /// What arrived does not hash to the pinned SHA-256.
    RuntimeDigestMismatch,
    /// The pinned bytes are not that OS's executable (PE / ELF / Mach-O).
    RuntimeWrongFormat,
    /// The manifest pins no browser module (a release made before it carried one).
    WebModuleNotPinned,
    /// The pinned browser module is not WebAssembly.
    WebModuleWrongFormat,
    /// The manifest pins no engine archive (a release made before it carried one).
    WebArchiveNotPinned,
    /// The pinned engine archive is not an ar archive.
    WebArchiveWrongFormat,
    /// The OS does not let a process learn its own path (pass `host_executable`).
    ExePathUnavailable,
    /// This machine names no per-user cache directory (no `%LOCALAPPDATA%`,
    /// no `$XDG_CACHE_HOME`, no home).
    NoCacheDirectory,
};

/// Where a resolved launcher came from.
pub const Source = enum {
    /// This machine's own executable (the target this machine is).
    host,
    /// Already in the cache, and re-verified just now.
    cached,
    /// Downloaded just now, verified, and put in the cache.
    downloaded,
};

/// A launcher a bundle may ship. `path` is owned by `allocator`.
pub const Resolved = struct {
    allocator: Allocator,
    path: []u8,
    source: Source,
    bytes: u64,

    pub fn deinit(self: *Resolved) void {
        self.allocator.free(self.path);
        self.* = undefined;
    }
};

pub const EnsureOptions = struct {
    allocator: Allocator,
    io: std.Io,
    manifest: *const Manifest,
    target: Target,
    /// Where runtimes are kept (`cacheDir()`; a temp folder in tests).
    cache_dir: []const u8,
    /// How a missing runtime is downloaded. Null is offline: a runtime that is
    /// not cached is `error.RuntimeNotCached`.
    fetcher: ?update.Fetcher = null,
    /// The target this machine is, whose launcher is `host_executable`.
    host: ?Target = Target.host(),
    /// What the host target ships; null is the running executable.
    host_executable: ?[]const u8 = null,
};

/// The launcher for `options.target`: this machine's own executable for the
/// host target, else the pinned runtime — from the cache when what is there
/// still hashes right, downloaded and verified otherwise.
pub fn ensure(options: EnsureOptions) !Resolved {
    const allocator = options.allocator;
    if (options.host == options.target) return resolveHost(options);

    const entry = options.manifest.entry(options.target) orelse return Error.RuntimeNotPinned;
    const path = try cachedPath(allocator, options.cache_dir, options.target, entry);
    return ensureEntry(allocator, options.io, .{ .runtime = options.target }, entry, path, options.fetcher);
}

/// What a pinned download must be: a platform's executable, the browser
/// module or the engine archive.
const Kind = union(enum) {
    runtime: Target,
    web: WebFile,

    fn key(self: Kind) []const u8 {
        return switch (self) {
            .runtime => |target| target.key(),
            .web => |file| file.key(),
        };
    }

    /// Whether `path` starts the way this kind must: PE, ELF or Mach-O for
    /// its platform, WebAssembly for the browser module, `!<arch>` for the
    /// engine archive.
    fn matches(self: Kind, io: std.Io, path: []const u8) !bool {
        var file = try Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var head: [8]u8 = undefined;
        const length = try file.readPositionalAll(io, &head, 0);
        return switch (self) {
            .runtime => |target| formatOfBytes(head[0..length]) == target.format(),
            .web => |web_file| switch (web_file) {
                .module => isWasm(head[0..length]),
                .archive => isArchive(head[0..length]),
            },
        };
    }

    fn wrongFormat(self: Kind) Error {
        return switch (self) {
            .runtime => Error.RuntimeWrongFormat,
            .web => |file| switch (file) {
                .module => Error.WebModuleWrongFormat,
                .archive => Error.WebArchiveWrongFormat,
            },
        };
    }

    fn what(self: Kind) []const u8 {
        return switch (self) {
            .runtime => |target| @tagName(target.os()),
            .web => |file| switch (file) {
                .module => "WebAssembly",
                .archive => "ar",
            },
        };
    }

    /// The log's word for it.
    fn noun(self: Kind) []const u8 {
        return switch (self) {
            .runtime => "runtime",
            .web => |file| switch (file) {
                .module => "module",
                .archive => "archive",
            },
        };
    }
};

/// `entry` at `path` in the cache: re-verified there, else downloaded and
/// verified (with a fetcher), else `RuntimeNotCached`. Takes `path` over.
fn ensureEntry(allocator: Allocator, io: std.Io, kind: Kind, entry: Entry, path: []u8, fetcher_option: ?update.Fetcher) !Resolved {
    errdefer allocator.free(path);
    // The cache is re-checked on every use: a file that no longer hashes to
    // the pin is somebody else's bytes, and is replaced rather than shipped.
    if (treeExists(io, path)) {
        if (verify(allocator, io, path, kind, entry)) |_| {
            return .{ .allocator = allocator, .path = path, .source = .cached, .bytes = entry.size };
        } else |err| {
            log.warn("{s}: {s}; fetching it again", .{ path, describe(err) });
            Dir.cwd().deleteFile(io, path) catch {};
        }
    }

    const fetcher = fetcher_option orelse return Error.RuntimeNotCached;
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try download(allocator, io, fetcher, kind, entry, path);
    log.info("{s} {s}: {d} bytes from {s}, sha256 verified", .{ kind.key(), kind.noun(), entry.size, entry.url });
    return .{ .allocator = allocator, .path = path, .source = .downloaded, .bytes = entry.size };
}

fn resolveHost(options: EnsureOptions) !Resolved {
    const allocator = options.allocator;
    const path = if (options.host_executable) |given| try allocator.dupe(u8, given) else blk: {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = std.process.executablePath(options.io, &buffer) catch return Error.ExePathUnavailable;
        break :blk try allocator.dupe(u8, buffer[0..length]);
    };
    errdefer allocator.free(path);
    const bytes: u64 = if (Dir.cwd().statFile(options.io, path, .{})) |stat| stat.size else |_| 0;
    return .{ .allocator = allocator, .path = path, .source = .host, .bytes = bytes };
}

/// Download `entry` next to `path` under a private name, check the size, the
/// digest and the format, and only then rename it into place — so a refused or
/// interrupted download never sits where `ensure` looks.
fn download(allocator: Allocator, io: std.Io, fetcher: update.Fetcher, kind: Kind, entry: Entry, path: []const u8) !void {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const partial = try std.fmt.allocPrint(allocator, "{s}.partial-{x}", .{ path, nonce });
    defer allocator.free(partial);
    errdefer Dir.cwd().deleteFile(io, partial) catch {};

    const digest = update.download(allocator, io, fetcher, .{
        .key = kind.key(),
        .url = entry.url,
        .size = entry.size,
        .sha256 = entry.sha256,
    }, partial) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("{s}: {s}", .{ entry.url, @errorName(err) });
            return Error.RuntimeFetchFailed;
        },
    };
    const stat = try Dir.cwd().statFile(io, partial, .{});
    if (stat.size != entry.size) {
        log.warn("{s}: {d} bytes, this engine pins {d}", .{ entry.url, stat.size, entry.size });
        return Error.RuntimeSizeMismatch;
    }
    if (!std.mem.eql(u8, &digest, entry.sha256)) {
        log.warn("{s}: sha256 {s}, this engine pins {s}", .{ entry.url, digest, entry.sha256 });
        return Error.RuntimeDigestMismatch;
    }
    if (!try kind.matches(io, partial)) {
        log.warn("{s}: not a {s} {s}", .{ entry.url, kind.what(), if (kind == .web) kind.noun() else "executable" });
        return kind.wrongFormat();
    }
    try Dir.cwd().rename(partial, Dir.cwd(), path, io);
}

/// Size, digest and format of a file already in the cache.
fn verify(allocator: Allocator, io: std.Io, path: []const u8, kind: Kind, entry: Entry) !void {
    const stat = try Dir.cwd().statFile(io, path, .{});
    if (stat.size != entry.size) return Error.RuntimeSizeMismatch;
    const digest = try update.hashFile(allocator, io, path);
    if (!std.mem.eql(u8, &digest, entry.sha256)) return Error.RuntimeDigestMismatch;
    if (!try kind.matches(io, path)) return kind.wrongFormat();
}

fn treeExists(io: std.Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// How long one request may take (milliseconds): never a build that hangs
/// forever on a stalled connection. The tens of MB of a runtime have as long as
/// they keep coming (`update.download_stall_ms`).
pub const download_budget_ms: u32 = 10 * 60 * 1000;

/// `ensure` with this engine's pinned manifest, the per-user cache and the
/// real network (`update.HttpFetcher`): what `zigame build --target`, the
/// platform artefacts (`platform_tools.zig`) and the publish sheet call.
pub fn ensurePinned(allocator: Allocator, io: std.Io, target: Target) !Resolved {
    var manifest = try pinned(allocator);
    defer manifest.deinit();
    const cache = cacheDir(allocator) orelse return Error.NoCacheDirectory;
    defer allocator.free(cache);
    var http = update.HttpFetcher{ .allocator = allocator, .io = io, .budget_ms = download_budget_ms };
    return ensure(.{
        .allocator = allocator,
        .io = io,
        .manifest = &manifest,
        .target = target,
        .cache_dir = cache,
        .fetcher = http.fetcher(),
    });
}

pub const WebOptions = struct {
    allocator: Allocator,
    io: std.Io,
    manifest: *const Manifest,
    /// The per-user runtime cache (`cacheDir`), or a test's sandbox.
    cache_dir: []const u8,
    /// How a missing module is downloaded; null means offline.
    fetcher: ?update.Fetcher = null,
};

/// The browser module this engine pins (`zigame build --web` when no module
/// is named or sits beside zigame): from the cache when it still hashes right,
/// else downloaded and checked — size, SHA-256, WebAssembly — exactly like a
/// runtime.
pub fn ensureWeb(options: WebOptions) !Resolved {
    return ensureWebFile(options, .module);
}

/// `ensureWeb` for either browser file: the engine archive (`zigame build --web`
/// of a project with its own Zig, when no archive sits beside the module) is
/// checked the same way, its format an ar archive.
pub fn ensureWebFile(options: WebOptions, file: WebFile) !Resolved {
    const entry = options.manifest.webFile(file) orelse return switch (file) {
        .module => Error.WebModuleNotPinned,
        .archive => Error.WebArchiveNotPinned,
    };
    const path = try cachedWebFilePath(options.allocator, options.cache_dir, file, entry);
    return ensureEntry(options.allocator, options.io, .{ .web = file }, entry, path, options.fetcher);
}

/// `ensureWeb` with this engine's pin, the per-user cache and the network.
pub fn ensurePinnedWeb(allocator: Allocator, io: std.Io) !Resolved {
    return ensurePinnedWebFile(allocator, io, .module);
}

/// `ensureWebFile` with this engine's pin, the per-user cache and the network.
pub fn ensurePinnedWebFile(allocator: Allocator, io: std.Io, file: WebFile) !Resolved {
    var manifest = try pinned(allocator);
    defer manifest.deinit();
    const cache = cacheDir(allocator) orelse return Error.NoCacheDirectory;
    defer allocator.free(cache);
    var http = update.HttpFetcher{ .allocator = allocator, .io = io, .budget_ms = download_budget_ms };
    return ensureWebFile(.{ .allocator = allocator, .io = io, .manifest = &manifest, .cache_dir = cache, .fetcher = http.fetcher() }, file);
}

/// `status` for the browser module: `cached`, `missing` or `not_pinned`.
pub fn webStatus(io: std.Io, allocator: Allocator, manifest: *const Manifest, cache_dir: []const u8) Status {
    return webFileStatus(io, allocator, manifest, cache_dir, .module);
}

/// `status` for either browser file.
pub fn webFileStatus(io: std.Io, allocator: Allocator, manifest: *const Manifest, cache_dir: []const u8, file: WebFile) Status {
    const entry = manifest.webFile(file) orelse return .not_pinned;
    const path = cachedWebFilePath(allocator, cache_dir, file, entry) catch return .missing;
    defer allocator.free(path);
    const stat = Dir.cwd().statFile(io, path, .{}) catch return .missing;
    return if (stat.size == entry.size) .cached else .missing;
}

/// What `status` found without hashing or fetching anything.
pub const Status = enum {
    /// The target this machine is: its own executable.
    host,
    /// A file of the pinned size is in the cache (`ensure` still re-hashes it).
    cached,
    /// Pinned, not downloaded yet.
    missing,
    /// This engine version pins no runtime for the target.
    not_pinned,

    pub fn text(self: Status) []const u8 {
        return switch (self) {
            .host => "this machine",
            .cached => "cached",
            .missing => "not downloaded",
            .not_pinned => "not published for this engine",
        };
    }
};

/// Cheap: a stat, never a hash or a request. For a list a person reads.
pub fn status(io: std.Io, allocator: Allocator, manifest: *const Manifest, target: Target, cache_dir: []const u8, host: ?Target) Status {
    if (host == target) return .host;
    const entry = manifest.entry(target) orelse return .not_pinned;
    const path = cachedPath(allocator, cache_dir, target, entry) catch return .missing;
    defer allocator.free(path);
    const stat = Dir.cwd().statFile(io, path, .{}) catch return .missing;
    return if (stat.size == entry.size) .cached else .missing;
}

// ─── Pinning a release (the maintainer's side) ───────────────────────────────

/// The engine's repository: where the release workflow attaches runtimes.
pub const release_repository = "https://github.com/Lightning-Studio-Soft/zigame";

/// The release manifest the workflow attaches beside the runtimes.
pub const release_manifest_name = "runtimes.json";

/// Largest release manifest read: three entries of a few hundred bytes.
pub const max_release_manifest_bytes: usize = 64 * 1024;

/// `https://github.com/Lightning-Studio-Soft/zigame/releases/download/<tag>/runtimes.json`
/// for a tag; an `https://` URL is returned as given. Borrows `buffer`.
pub fn releaseManifestUrl(buffer: []u8, tag_or_url: []const u8) ![]const u8 {
    if (update.isSecureUrl(tag_or_url)) return tag_or_url;
    return std.fmt.bufPrint(buffer, "{s}/releases/download/{s}/{s}", .{ release_repository, tag_or_url, release_manifest_name });
}

/// The pin as it is committed: 2-space indent, targets sorted by key, a
/// trailing newline. Caller frees.
pub fn render(allocator: Allocator, manifest: *const Manifest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("zigame_runtimes");
    try json.write(format_version);
    try json.objectField("engine");
    try json.write(manifest.engine());
    try json.objectField("release");
    try json.write(manifest.release());
    try json.objectField("targets");
    try json.beginObject();
    var keys: [std.enums.values(Target).len]Target = undefined;
    var count: usize = 0;
    for (std.enums.values(Target)) |target| {
        if (manifest.entry(target) == null) continue;
        keys[count] = target;
        count += 1;
    }
    std.mem.sort(Target, keys[0..count], {}, lessThanKey);
    for (keys[0..count]) |target| {
        const entry = manifest.entry(target).?;
        try json.objectField(target.key());
        try json.beginObject();
        try json.objectField("url");
        try json.write(entry.url);
        try json.objectField("size");
        try json.write(entry.size);
        try json.objectField("sha256");
        try json.write(entry.sha256);
        try json.endObject();
    }
    try json.endObject();
    // The browser module, then the engine archive: the order release.yml writes.
    for (std.enums.values(WebFile)) |file| {
        const entry = manifest.webFile(file) orelse continue;
        try json.objectField(file.key());
        try json.beginObject();
        try json.objectField("url");
        try json.write(entry.url);
        try json.objectField("size");
        try json.write(entry.size);
        try json.objectField("sha256");
        try json.write(entry.sha256);
        try json.endObject();
    }
    try json.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn lessThanKey(_: void, left: Target, right: Target) bool {
    return std.mem.lessThan(u8, left.key(), right.key());
}

pub const PinOptions = struct {
    allocator: Allocator,
    io: std.Io,
    fetcher: update.Fetcher,
    /// The release's `runtimes.json` (`releaseManifestUrl`).
    url: []const u8,
    /// Where the runtimes are downloaded to be checked (a temporary folder).
    work_dir: []const u8,
};

/// Read a release's `runtimes.json`, download EVERY runtime it names (this
/// machine's too: the pin is for every machine) and check each exactly as a
/// build would — size, SHA-256, executable format — then render the pin to
/// commit as `src/package/runtimes/<engine>.json`. Caller frees.
pub fn pinFromRelease(options: PinOptions) ![]u8 {
    const allocator = options.allocator;
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    const guard_buffer = try allocator.alloc(u8, 4096);
    defer allocator.free(guard_buffer);
    var guard = update.Guarded.init(&body.writer, max_release_manifest_bytes, guard_buffer);
    options.fetcher.fetch(options.url, &guard.writer) catch |err| {
        log.warn("{s}: {s}", .{ options.url, @errorName(err) });
        return Error.RuntimeFetchFailed;
    };
    guard.writer.flush() catch return Error.RuntimeFetchFailed;

    var manifest = try parse(allocator, body.written());
    defer manifest.deinit();
    for (std.enums.values(Target)) |target| {
        if (manifest.entry(target) == null) continue;
        var resolved = try ensure(.{
            .allocator = allocator,
            .io = options.io,
            .manifest = &manifest,
            .target = target,
            .cache_dir = options.work_dir,
            .fetcher = options.fetcher,
            // No host: every runtime is downloaded and checked, this machine's too.
            .host = null,
        });
        resolved.deinit();
    }
    for (std.enums.values(WebFile)) |file| {
        if (manifest.webFile(file) == null) continue;
        var resolved = try ensureWebFile(.{
            .allocator = allocator,
            .io = options.io,
            .manifest = &manifest,
            .cache_dir = options.work_dir,
            .fetcher = options.fetcher,
        }, file);
        resolved.deinit();
    }
    return render(allocator, &manifest);
}

/// One sentence for a person, for each `Error` (the CLI and the publish sheet).
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.RuntimeNotPinned => "no runtime for that platform is published for this engine version yet; build on that platform, or use the GitHub workflow (zigame publish-workflow)",
        error.RuntimeNotCached => "the runtime is not downloaded and this build is offline",
        error.RuntimeFetchFailed => "the runtime could not be downloaded (no network, or the release is gone)",
        error.RuntimeSizeMismatch => "the downloaded runtime is not the size this engine pins; it was deleted",
        error.RuntimeDigestMismatch => "the downloaded runtime does not hash to what this engine pins; it was deleted",
        error.RuntimeWrongFormat => "the pinned runtime is not an executable for that platform; it was not used",
        error.WebModuleNotPinned => "this engine pins no browser module (zigame.wasm): build it with `zig build web` and name it with --wasm or ZIGAME_WEB_WASM",
        error.WebModuleWrongFormat => "the pinned browser module is not WebAssembly; it was not used",
        error.WebArchiveNotPinned => "this engine pins no engine archive (libzigame-web.a) to link a project's own Zig with for the browser: build it with `zig build web` (it lands beside zig-out/web/zigame.wasm) and name that module with --wasm or ZIGAME_WEB_WASM",
        error.WebArchiveWrongFormat => "the pinned engine archive is not an ar archive; it was not used",
        error.ExePathUnavailable => "this system does not let a program find its own path",
        error.NoCacheDirectory => "this machine names no per-user cache directory to keep runtimes in",
        error.NotARuntimeManifest => "this engine's pinned runtime manifest does not parse (a broken build)",
        else => @errorName(err),
    };
}
