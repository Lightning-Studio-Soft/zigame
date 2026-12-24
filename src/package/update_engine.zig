//! **zigame updates itself** (docs/PACKAGING.md → "zigame updates itself").
//!
//! The editor's own update, built on the games' updater (`update.zig`): the
//! same signed manifest format, the same `update.check` (the signature is
//! verified before anything in the list is believed), the same streamed,
//! size-capped, hashed download. What differs is what gets replaced: not a
//! game's bundle but the copy of zigame a person installed, one of `Kind`.
//!
//! - **The list** is `zigame-update.json`, attached to every release beside
//!   `runtimes.json`. It names the download for each kind of install with its
//!   size and SHA-256, and is signed with the key whose public half is built
//!   in (`update_release_key.zig`). A build with no key never updates itself.
//!   It is not `runtimes.json`: that file is the pin embedded in the binary,
//!   so it cannot name the downloads the binary ships in. The person's
//!   channel (`engine_release.Channel`, `manifestUrl`) picks whose list:
//!   GitHub's latest release, or the fixed `channel-pre` release's copy of
//!   the newest one, full or pre-release.
//! - **The work folder** is the person's own: `<data>/zigame/update/<id>`
//!   (`%LOCALAPPDATA%`, `~/Library/Application Support`, `$XDG_STATE_HOME` or
//!   `~/.local/state`; `<id>` names the install), made `0700` and refused when
//!   it is a link or another user's. It holds the markers, the locks and the
//!   staged download with the signed list it came with. Nothing is written
//!   beside the install until a swap starts.
//! - **Staging** (`stage`) refuses a list past its signed `expires` time,
//!   downloads the one file this install needs into
//!   `<work>/staged/<version>/`, checks its size and digest against the
//!   verified list, keeps both, checks the program inside (its format, and on
//!   macOS the app's signature with `codesign` and Gatekeeper's `spctl`) and
//!   writes `<work>/pending.json`. Anything short of that deletes what it wrote:
//!   the installed copy is never touched while it runs.
//! - **The swap** (`update_engine_swap.zig`) happens only when no editor of
//!   this install is open: at an editor's start, or right after the editor
//!   closed for **Update and restart**. It checks the kept list's signature and
//!   the download's digest again, unpacks it afresh beside the install
//!   (`<parent>/.zigame-update/`, on the same volume) and keeps the version it
//!   replaces there, so **Go back** needs no network.
//!
//! Every path here is absolute and comes from where the running program is,
//! never from the downloaded list.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const window = @import("update_engine_window.zig");
const runtimes = @import("runtimes.zig");
const engine_release = @import("engine_release.zig");
const release_key = @import("update_release_key.zig");
const sign = @import("manifest_sign.zig");
const archive = @import("archive.zig");
const child_run = @import("../util/child_run.zig");
const copy_file = @import("../util/copy_file.zig");
const shared_file = @import("../util/shared_file.zig");
const whole_file = @import("../util/whole_file.zig");
const version_mod = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.update);
const folder_walk = @import("../util/folder_walk.zig");

/// The signed list every release carries.
pub const manifest_name = "zigame-update.json";
/// Where the newest release's list is (GitHub's "latest" skips pre-releases).
pub const latest_manifest_url = runtimes.release_repository ++ "/releases/latest/download/" ++ manifest_name;
/// The pre-release channel's list: the fixed `channel-pre` release's copy of
/// the newest release's, full or pre-release (`engine_release.Channel`),
/// signed with the same key and believed by the same rules.
pub const pre_release_manifest_url = runtimes.release_repository ++ "/releases/download/" ++ engine_release.pre_release_tag ++ "/" ++ manifest_name;

/// The list `channel` reads.
pub fn manifestUrl(channel: engine_release.Channel) []const u8 {
    return switch (channel) {
        .stable => latest_manifest_url,
        .pre_release => pre_release_manifest_url,
    };
}
/// The built-in public key; empty in a build without one.
pub const public_key: []const u8 = release_key.public_key;
/// The folder beside the swapped entries (`Install.side`), made only when a
/// swap starts: the unpacked new version, the outgoing one, the kept one.
pub const work_dir_name = ".zigame-update";
/// The file an MSI install carries beside the program: `{"zigame_install":1,"kind":"msi"}`.
pub const install_marker_name = "zigame-install.json";
/// Both licences every download carries beside the program.
pub const licence_names = [_][]const u8{ "LICENSE", "THIRD_PARTY_NOTICES.md" };
/// The requests' only `user-agent`: no version, no id.
pub const user_agent = "zigame-update/1";
/// How long a list may take. A version, 220 MB at most, has as long as its
/// bytes keep coming (`update.download_stall_ms`).
pub const budget_ms: u32 = 30 * 60 * 1000;
/// Markers in the work folder.
pub const pending_name = "pending.json";
pub const previous_name = "previous.json";
pub const trial_name = "trial.json";
pub const went_back_name = "went_back.json";
pub const stage_lock_name = "stage.lock";
pub const in_use_lock_name = "in-use.lock";
/// Held, exclusively and briefly, by whoever changes what holds the in-use
/// lock or swaps: an editor's start never finds the in-use lock between two
/// owners.
pub const gate_lock_name = "gate.lock";
/// Folder in the work folder: one `<random>.lock` per open editor, held by it
/// exclusively, so another can tell it is open without touching the in-use
/// lock.
pub const editors_dir_name = "editors";
/// Folders in the work folder.
pub const staged_dir_name = "staged";
/// The kept version (in the side folder; an MSI's `.msi` in the work folder).
pub const previous_dir_name = "previous";
/// The new version, unpacked afresh for the swap (in the side folder).
pub const incoming_dir_name = "incoming";
/// The signed list a staged download came with, kept beside it.
pub const kept_list_name = "list.json";
/// Set for a program a swap started: the version whose start it counted
/// already (`update_engine_swap.countLaunch`).
pub const launch_env = "ZIGAME_UPDATE_LAUNCH";
/// Largest kept list read back.
const max_list_bytes = 1024 * 1024;
/// Format marker of every file this module writes.
pub const format_version: u32 = 1;
/// Largest marker read back.
const max_marker_bytes = 16 * 1024;

pub const Version = engine_release.Version;

// ─── Kinds of install ────────────────────────────────────────────────────────

/// How this copy of zigame was installed, which decides what an update
/// downloads and what it replaces.
pub const Kind = enum {
    /// `zigame/zigame.exe` from the zip, anywhere the person put it.
    windows_folder,
    /// The per-user MSI, in `%LOCALAPPDATA%\Programs\zigame` (its folder holds
    /// `zigame-install.json`).
    windows_msi,
    /// `zigame.app`, wherever the person dragged it.
    macos_app,
    /// The AppImage file (`$APPIMAGE`).
    linux_appimage,
    /// `zigame/zigame` from the tarball.
    linux_folder,

    /// The key of this kind's download in `zigame-update.json`.
    pub fn targetKey(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder => "windows-x86_64-zip",
            .windows_msi => "windows-x86_64-msi",
            .macos_app => "macos-aarch64-app",
            .linux_appimage => "linux-x86_64-appimage",
            .linux_folder => "linux-x86_64-tar",
        };
    }

    /// The release asset that key names.
    pub fn assetName(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder => "zigame-windows-x86_64.zip",
            .windows_msi => "zigame-windows-x86_64.msi",
            .macos_app => "zigame-macos-aarch64.app.tar.gz",
            .linux_appimage => "zigame-linux-x86_64.AppImage",
            .linux_folder => "zigame-linux-x86_64.tar.gz",
        };
    }

    /// The machine a kind's download runs on.
    pub fn target(self: Kind) runtimes.Target {
        return switch (self) {
            .windows_folder, .windows_msi => .windows_x86_64,
            .macos_app => .macos_aarch64,
            .linux_appimage, .linux_folder => .linux_x86_64,
        };
    }

    /// The program's file name inside the download.
    pub fn programName(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder, .windows_msi => "zigame.exe",
            .macos_app, .linux_appimage, .linux_folder => "zigame",
        };
    }

    /// The words a person reads for it.
    pub fn noun(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder => "the zigame folder",
            .windows_msi => "the installed zigame (MSI)",
            .macos_app => "zigame.app",
            .linux_appimage => "the AppImage",
            .linux_folder => "the zigame folder",
        };
    }

    /// Every kind's key, for the release side.
    pub const all = [_]Kind{ .windows_folder, .windows_msi, .macos_app, .linux_appimage, .linux_folder };
};

/// Why this copy does not update itself; it shows the newer version's page
/// instead.
pub const NotHere = enum {
    /// Not one of the layouts a download makes: a build from source, a bare
    /// runtime, a package manager's copy.
    other_layout,
    /// The layout is a download's, but for another machine than the one
    /// running it.
    other_machine,
    /// The folder the swap writes in is not this person's to write.
    not_writable,
    /// This build carries no update key.
    no_key,
    /// No folder of the person's own to keep the update in (no `HOME` or
    /// `LOCALAPPDATA`).
    no_data_folder,

    pub fn describe(self: NotHere) []const u8 {
        return switch (self) {
            .other_layout => "this copy of zigame was not installed from a zigame download, so it updates by hand",
            .other_machine => "this copy of zigame is not a download for this machine",
            .not_writable => "the folder this copy of zigame is in cannot be written by you, so it updates by hand",
            .no_key => "this build of zigame has no update key, so it updates by hand",
            .no_data_folder => "zigame found no folder of your own to keep an update in, so it updates by hand",
        };
    }
};

/// One installed copy of zigame. Every path is absolute and owned.
pub const Install = struct {
    kind: Kind,
    /// The folder the swapped entries are in: the install folder, or the
    /// folder holding the `.app` or the AppImage.
    parent: []u8,
    /// What a swap exchanges inside `parent`, in order (the program last).
    /// Borrowed names (`licence_names`, the program's name) or `entry_name`.
    entries: [3][]const u8,
    entry_count: u8,
    /// The `.app`'s or the AppImage's own file name (a person may rename it).
    entry_name: []u8,
    /// The person's own folder for this install (`0700`): the markers, the
    /// locks, the staged download and its signed list; an MSI's packages.
    work: []u8,
    /// `<parent>/.zigame-update`, on the install's volume: made only when a
    /// swap starts; the swap's incoming and outgoing entries, the kept version.
    side: []u8,
    /// What starts this copy again.
    launch: []u8,

    pub fn names(self: *const Install) []const []const u8 {
        return self.entries[0..self.entry_count];
    }

    /// The program inside a set of entries (`<set>/<entry>/Contents/MacOS/zigame`
    /// for an app). Caller frees.
    pub fn programIn(self: *const Install, allocator: Allocator, set: []const u8) ![]u8 {
        return switch (self.kind) {
            .macos_app => std.fs.path.join(allocator, &.{ set, self.entry_name, "Contents", "MacOS", "zigame" }),
            .linux_appimage => std.fs.path.join(allocator, &.{ set, self.entry_name }),
            .windows_folder, .windows_msi, .linux_folder => std.fs.path.join(allocator, &.{ set, self.kind.programName() }),
        };
    }

    /// What a staged set is checked by: the program, or for an MSI install the
    /// `.msi` itself (it is installed by Windows Installer, not swapped).
    pub fn stagedProgram(self: *const Install, allocator: Allocator, set: []const u8) ![]u8 {
        if (self.kind == .windows_msi) return std.fs.path.join(allocator, &.{ set, Kind.windows_msi.assetName() });
        return self.programIn(allocator, set);
    }

    /// `<work>/<name>`. Caller frees.
    pub fn workPath(self: *const Install, allocator: Allocator, name: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.work, name });
    }

    /// `<side>/<name>`. Caller frees.
    pub fn sidePath(self: *const Install, allocator: Allocator, name: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.side, name });
    }

    /// `<work>/staged/<version>/<name>`. Caller frees.
    pub fn stagedPath(self: *const Install, allocator: Allocator, version: []const u8, name: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.work, staged_dir_name, version, name });
    }

    /// The work folder, made (`0700`) when missing and refused when it is not
    /// the person's alone.
    pub fn ensureWork(self: *const Install, io: std.Io) PrivateError!void {
        try ensurePrivate(io, self.work);
    }

    /// A copy that owns its own paths (a worker thread's).
    pub fn clone(self: *const Install, allocator: Allocator) !Install {
        var copy = self.*;
        copy.parent = try allocator.dupe(u8, self.parent);
        errdefer allocator.free(copy.parent);
        copy.entry_name = try allocator.dupe(u8, self.entry_name);
        errdefer allocator.free(copy.entry_name);
        copy.work = try allocator.dupe(u8, self.work);
        errdefer allocator.free(copy.work);
        copy.side = try allocator.dupe(u8, self.side);
        errdefer allocator.free(copy.side);
        copy.launch = try allocator.dupe(u8, self.launch);
        for (copy.entries[0..copy.entry_count], self.entries[0..self.entry_count]) |*entry, original| {
            if (original.ptr == self.entry_name.ptr) entry.* = copy.entry_name;
        }
        return copy;
    }

    pub fn deinit(self: *Install, allocator: Allocator) void {
        allocator.free(self.parent);
        allocator.free(self.entry_name);
        allocator.free(self.work);
        allocator.free(self.side);
        allocator.free(self.launch);
        self.* = undefined;
    }
};

/// What `detect` found.
pub const Found = union(enum) {
    install: Install,
    none: NotHere,

    pub fn deinit(self: *Found, allocator: Allocator) void {
        switch (self.*) {
            .install => |*install| install.deinit(allocator),
            .none => {},
        }
    }
};

/// The environment `detect` reads.
pub const Env = struct {
    /// `$APPIMAGE`: the AppImage file the runtime mounted.
    appimage: ?[]const u8 = null,
    /// `$APPDIR`: where it is mounted.
    appdir: ?[]const u8 = null,
    /// `%LOCALAPPDATA%`: the work folder's base on Windows.
    local_app_data: ?[]const u8 = null,
    /// `$HOME`: under it the work folder's base on macOS and Linux.
    home: ?[]const u8 = null,
    /// `$XDG_STATE_HOME`: Linux's base for state, when set (and absolute).
    xdg_state_home: ?[]const u8 = null,

    /// This process's.
    pub fn ofProcess(map: *const std.process.Environ.Map) Env {
        return .{
            .appimage = map.get("APPIMAGE"),
            .appdir = map.get("APPDIR"),
            .local_app_data = map.get("LOCALAPPDATA"),
            .home = map.get("HOME"),
            .xdg_state_home = map.get("XDG_STATE_HOME"),
        };
    }
};

/// Which install `exe_path` (absolute, the running program) belongs to, on
/// `os`. Reads the folder around it and writes nothing anywhere.
pub fn detect(allocator: Allocator, io: std.Io, os: runtimes.Os, exe_path: []const u8, env: Env) !Found {
    if (!std.fs.path.isAbsolute(exe_path)) return .{ .none = .other_layout };
    const place: ?Place = switch (os) {
        .macos => detectApp(exe_path),
        .linux => detectAppImage(io, exe_path, env) orelse detectFolder(allocator, io, .linux_folder, exe_path),
        .windows => detectFolder(allocator, io, .windows_folder, exe_path),
    };
    const found = place orelse return .{ .none = .other_layout };
    if (found.kind.target().os() != os) return .{ .none = .other_machine };
    // A folder this person cannot write is updated by hand. On Windows the
    // access check ignores the folder's ACL: `stage` tries a file there
    // before it downloads anything.
    if (builtin.os.tag != .windows and found.kind != .windows_msi) {
        Dir.cwd().access(io, found.parent, .{ .write = true }) catch return .{ .none = .not_writable };
    }
    const work = (try workFolder(allocator, os, env, found)) orelse return .{ .none = .no_data_folder };
    return .{ .install = try makeInstall(allocator, found, work) };
}

/// `detect` for the running process, with its key: null `public_key` is the
/// built-in one.
pub fn detectSelf(allocator: Allocator, io: std.Io, env: Env) !Found {
    if (public_key.len == 0) return .{ .none = .no_key };
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch return .{ .none = .other_layout };
    const os: runtimes.Os = switch (builtin.os.tag) {
        .windows => .windows,
        .macos => .macos,
        .linux => .linux,
        else => return .{ .none = .other_machine },
    };
    // The download is for one architecture per system.
    const machine_ok = switch (builtin.os.tag) {
        .macos => builtin.cpu.arch == .aarch64,
        else => builtin.cpu.arch == .x86_64,
    };
    if (!machine_ok) return .{ .none = .other_machine };
    return detect(allocator, io, os, buffer[0..length], env);
}

/// What `detect` read from the program's path: every slice borrows it.
const Place = struct {
    kind: Kind,
    parent: []const u8,
    /// The `.app`'s or the AppImage's file name; the program's for a folder.
    entry: []const u8,
    launch: []const u8,
};

/// `<data>/zigame/update/<id>`: the person's own folder for this install,
/// `<id>` the first 16 hex digits of the SHA-256 of its path. Null when the
/// system names no such base. Caller frees.
fn workFolder(allocator: Allocator, os: runtimes.Os, env: Env, place: Place) !?[]u8 {
    var owned: ?[]u8 = null;
    defer if (owned) |path| allocator.free(path);
    const base: []const u8 = switch (os) {
        .windows => nonEmpty(env.local_app_data) orelse return null,
        .macos => blk: {
            owned = try std.fs.path.join(allocator, &.{ nonEmpty(env.home) orelse return null, "Library", "Application Support" });
            break :blk owned.?;
        },
        // The XDG rule: a relative `XDG_STATE_HOME` is ignored.
        .linux => absolute(env.xdg_state_home) orelse blk: {
            owned = try std.fs.path.join(allocator, &.{ nonEmpty(env.home) orelse return null, ".local", "state" });
            break :blk owned.?;
        },
    };
    if (!std.fs.path.isAbsolute(base)) return null;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hash.update(place.parent);
    hash.update(&.{0});
    hash.update(place.entry);
    const digest = hash.finalResult();
    const id = std.fmt.bytesToHex(digest[0..8].*, .lower);
    return try std.fs.path.join(allocator, &.{ base, "zigame", "update", &id });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn absolute(value: ?[]const u8) ?[]const u8 {
    const text = nonEmpty(value) orelse return null;
    return if (std.fs.path.isAbsolute(text)) text else null;
}

/// `<anything>.app/Contents/MacOS/<program>`.
fn detectApp(exe_path: []const u8) ?Place {
    const macos_dir = std.fs.path.dirname(exe_path) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(macos_dir), "MacOS")) return null;
    const contents = std.fs.path.dirname(macos_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(contents), "Contents")) return null;
    const app = std.fs.path.dirname(contents) orelse return null;
    if (!std.mem.endsWith(u8, app, ".app")) return null;
    const parent = std.fs.path.dirname(app) orelse return null;
    return .{ .kind = .macos_app, .parent = parent, .entry = std.fs.path.basename(app), .launch = exe_path };
}

/// The AppImage runtime's `$APPIMAGE`, when this program runs from its mount.
fn detectAppImage(io: std.Io, exe_path: []const u8, env: Env) ?Place {
    const image = env.appimage orelse return null;
    const mount = env.appdir orelse return null;
    if (!std.fs.path.isAbsolute(image) or mount.len == 0) return null;
    if (!std.mem.startsWith(u8, exe_path, mount) or exe_path.len <= mount.len or !std.fs.path.isSep(exe_path[mount.len])) return null;
    const stat = Dir.cwd().statFile(io, image, .{}) catch return null;
    if (stat.kind != .file) return null;
    const parent = std.fs.path.dirname(image) orelse return null;
    return .{ .kind = .linux_appimage, .parent = parent, .entry = std.fs.path.basename(image), .launch = image };
}

/// `zigame[.exe]` with both licences beside it: the zip's or the tarball's
/// folder, or the MSI's when the marker says so.
fn detectFolder(allocator: Allocator, io: std.Io, kind: Kind, exe_path: []const u8) ?Place {
    if (!std.mem.eql(u8, std.fs.path.basename(exe_path), kind.programName())) return null;
    const folder = std.fs.path.dirname(exe_path) orelse return null;
    for (licence_names) |licence| {
        const path = std.fs.path.join(allocator, &.{ folder, licence }) catch return null;
        defer allocator.free(path);
        Dir.cwd().access(io, path, .{}) catch return null;
    }
    const effective: Kind = if (kind == .windows_folder and isMsiFolder(allocator, io, folder)) .windows_msi else kind;
    return .{ .kind = effective, .parent = folder, .entry = effective.programName(), .launch = exe_path };
}

fn makeInstall(allocator: Allocator, place: Place, work: []u8) !Install {
    errdefer allocator.free(work);
    const parent = try allocator.dupe(u8, place.parent);
    errdefer allocator.free(parent);
    const entry_name = try allocator.dupe(u8, place.entry);
    errdefer allocator.free(entry_name);
    // An MSI's files are Windows Installer's to replace: nothing goes beside them.
    const side = if (place.kind == .windows_msi) try allocator.dupe(u8, work) else try std.fs.path.join(allocator, &.{ place.parent, work_dir_name });
    errdefer allocator.free(side);
    const launch = try allocator.dupe(u8, place.launch);
    var install: Install = .{
        .kind = place.kind,
        .parent = parent,
        .entries = undefined,
        .entry_count = 1,
        .entry_name = entry_name,
        .work = work,
        .side = side,
        .launch = launch,
    };
    switch (place.kind) {
        .macos_app, .linux_appimage => install.entries[0] = install.entry_name,
        .windows_folder, .windows_msi, .linux_folder => {
            install.entries = .{ licence_names[0], licence_names[1], install.entry_name };
            install.entry_count = 3;
        },
    }
    return install;
}

// ─── Folders of the person's own ─────────────────────────────────────────────

pub const PrivateError = error{
    /// The folder is a link, not a folder, or another user's (POSIX: its
    /// mode cannot be set to `0700`, or others may still use it).
    NotPrivate,
    /// It could not be made.
    CannotCreate,
};

/// Make `path` (and its parents) when missing, and check that it is a real
/// folder this user alone may use: never a link someone planted, never
/// another user's. POSIX: `0700`, set when it was made laxer (only the user it
/// belongs to may). Windows: not a link or junction; it lives under the person's own
/// `%LOCALAPPDATA%` or beside an install they can write.
pub fn ensurePrivate(io: std.Io, path: []const u8) PrivateError!void {
    const parent = std.fs.path.dirname(path) orelse return error.CannotCreate;
    Dir.cwd().createDirPath(io, parent) catch return error.CannotCreate;
    const private: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
    Dir.cwd().createDir(io, path, private) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.CannotCreate,
    };
    const before = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.NotPrivate;
    if (before.kind != .directory) return error.NotPrivate;
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        if (before.permissions.toMode() & 0o077 != 0) {
            // Only its owner (or root) may change a folder's mode.
            Dir.cwd().setFilePermissions(io, path, private, .{}) catch return error.NotPrivate;
        }
        const after = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.NotPrivate;
        if (after.kind != .directory or after.inode != before.inode or after.permissions.toMode() & 0o077 != 0) return error.NotPrivate;
    }
}

/// Whether this process may create files in `folder`, tried with a fresh,
/// unguessable name created exclusively (never following a link someone
/// planted under a known name) and deleted at once.
pub fn canCreateIn(allocator: Allocator, io: std.Io, folder: []const u8) bool {
    var random: [8]u8 = undefined;
    io.random(&random);
    const name = std.fmt.allocPrint(allocator, ".zigame-probe-{s}", .{std.fmt.bytesToHex(random, .lower)}) catch return false;
    defer allocator.free(name);
    const path = std.fs.path.join(allocator, &.{ folder, name }) catch return false;
    defer allocator.free(path);
    var file = Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch return false;
    file.close(io);
    Dir.cwd().deleteFile(io, path) catch {};
    return true;
}

/// The folder holds `zigame-install.json` saying `"kind": "msi"`.
fn isMsiFolder(allocator: Allocator, io: std.Io, folder: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ folder, install_marker_name }) catch return false;
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_marker_bytes)) catch return false;
    defer allocator.free(bytes);
    const Marker = struct { zigame_install: u32 = 0, kind: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Marker, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    return parsed.value.zigame_install == format_version and std.mem.eql(u8, parsed.value.kind, "msi");
}

/// What the MSI marker file says, as the release writes it.
pub const install_marker_json = "{\"zigame_install\":1,\"kind\":\"msi\"}\n";

// ─── Checking a staged app (macOS) ───────────────────────────────────────────

/// What a staged `zigame.app` must pass before it is ever swapped in: its
/// signature intact (`codesign --verify --strict --deep`), Gatekeeper's
/// approval (`spctl --assess --type execute`), and the same team as the
/// running app when that one is signed. A test hands in its own.
pub const AppCheck = struct {
    context: ?*anyopaque = null,
    run: *const fn (context: ?*anyopaque, allocator: Allocator, io: std.Io, staged_app: []const u8, current_app: []const u8) AppCheckError!void,

    /// The real tools, by their absolute paths.
    pub const system: AppCheck = .{ .run = systemCheck };
};

pub const AppCheckError = error{
    /// `codesign` refused the staged app's signature.
    SignatureInvalid,
    /// Gatekeeper would not open it.
    GatekeeperRefused,
    /// Signed by another team than the running app.
    OtherTeam,
    /// The tools could not run (not a Mac).
    ToolsMissing,
    OutOfMemory,
};

const codesign_path = "/usr/bin/codesign";
const spctl_path = "/usr/sbin/spctl";

fn systemCheck(_: ?*anyopaque, allocator: Allocator, io: std.Io, staged_app: []const u8, current_app: []const u8) AppCheckError!void {
    if (builtin.os.tag != .macos) return error.ToolsMissing;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verified = runTool(arena, io, &.{ codesign_path, "--verify", "--strict", "--deep", staged_app }) catch return error.ToolsMissing;
    if (!verified.ok) {
        log.warn("{s}: codesign refused it: {s}", .{ staged_app, verified.output });
        return error.SignatureInvalid;
    }
    const assessed = runTool(arena, io, &.{ spctl_path, "--assess", "--type", "execute", staged_app }) catch return error.ToolsMissing;
    if (!assessed.ok) {
        log.warn("{s}: Gatekeeper refused it: {s}", .{ staged_app, assessed.output });
        return error.GatekeeperRefused;
    }
    teamVerdict(codesignShow(arena, io, current_app), codesignShow(arena, io, staged_app)) catch |err| {
        log.warn("{s}: its team is not the running app's ({s})", .{ staged_app, @errorName(err) });
        return err;
    };
}

/// What `codesign -dv` said about an app, and whether it succeeded.
pub const ToolSaid = struct { ran: bool, output: []const u8 };

/// **The team rule**: an app signed by a team takes only an app signed by
/// the same team. The running app may be a development copy with nothing to
/// compare (unsigned, or signed ad hoc); `codesign` failing for any other
/// reason on it (a modified bundle) proves nothing and refuses.
pub fn teamVerdict(current: ToolSaid, staged: ToolSaid) AppCheckError!void {
    if (!current.ran) {
        if (std.mem.indexOf(u8, current.output, "code object is not signed at all") != null) return;
        return error.SignatureInvalid;
    }
    const current_team = teamIdentifier(current.output);
    if (current_team.len == 0) return;
    const staged_team = if (staged.ran) teamIdentifier(staged.output) else "";
    if (!std.mem.eql(u8, current_team, staged_team)) return error.OtherTeam;
}

fn codesignShow(arena: Allocator, io: std.Io, app: []const u8) ToolSaid {
    const shown = runTool(arena, io, &.{ codesign_path, "-dv", "--verbose=2", app }) catch return .{ .ran = false, .output = "" };
    return .{ .ran = shown.ok, .output = shown.output };
}

/// The team in `codesign -dv`'s words: "" when it says "not set" or nothing.
pub fn teamIdentifier(output: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        const prefix = "TeamIdentifier=";
        if (!std.mem.startsWith(u8, trimmed, prefix)) continue;
        const team = trimmed[prefix.len..];
        if (std.mem.eql(u8, team, "not set")) return "";
        return team;
    }
    return "";
}

const Ran = struct { ok: bool, output: []const u8 };

fn runTool(arena: Allocator, io: std.Io, argv: []const []const u8) !Ran {
    const result = try child_run.runUnheld(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    const output = try std.mem.concat(arena, u8, &.{ result.stdout, result.stderr });
    return .{ .ok = ok, .output = std.mem.trim(u8, output, " \r\n") };
}

// ─── The release list ────────────────────────────────────────────────────────

/// What `stage` concluded. Only `staged` changed anything on disk.
pub const Outcome = enum {
    /// A newer version is downloaded, checked and waiting for the swap.
    staged,
    /// The newest release is this version (or older).
    up_to_date,
    /// The newest release is the version that went back by itself.
    skipped,
    /// This build has no update key.
    no_key,
    /// The list could not be fetched (offline, a timeout, no such file).
    unreachable_list,
    /// The list carries no signature.
    unsigned,
    /// The list's signature does not match the built-in key.
    bad_signature,
    /// The list is not one this zigame reads.
    malformed,
    /// The list names no download for this kind of install.
    no_download,
    /// A URL in the list is not `https://`.
    insecure_url,
    /// Another zigame is staging into the same folder right now.
    busy,
    /// The download stopped early or could not be fetched.
    download_failed,
    /// The download could not be written (a full disk, or more bytes than the list says).
    write_failed,
    /// The download's size is not the list's.
    size_mismatch,
    /// The download's SHA-256 is not the list's.
    digest_mismatch,
    /// What arrived does not hold this kind's program.
    not_a_program,
    /// macOS: the staged app's signature or Gatekeeper refused it.
    app_refused,
    /// The list's signed `expires` time has passed, or it names none: an old
    /// list served again is not believed.
    expired,
    /// The folder the install is in cannot be written by this person.
    not_writable,
    /// The work folder is a link, or another user's.
    not_private,
    /// The person cancelled the download (`StageOptions.watch`).
    cancelled,

    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .staged => "downloaded and checked; it is installed when zigame next starts",
            .up_to_date => "this is the newest zigame",
            .skipped => "the newest zigame is the version this install went back from, so it is not installed by itself: Update and restart installs it",
            .no_key => NotHere.no_key.describe(),
            .unreachable_list => "couldn't reach GitHub for the release's update list",
            .unsigned => "the release's update list is not signed, so nothing was downloaded",
            .bad_signature => "the release's update list is not signed with zigame's key, so nothing was downloaded",
            .malformed => "the release's update list could not be read",
            .no_download => "the release has no download for this kind of install",
            .insecure_url => "the release's update list names a download that is not https",
            .busy => "another zigame is downloading this update right now",
            .download_failed => "the download stopped before it finished",
            .write_failed => "the download could not be saved: the disk may be full",
            .size_mismatch => "the download's size is not the one the signed list gives, so it was deleted",
            .digest_mismatch => "the download's SHA-256 is not the one the signed list gives, so it was deleted",
            .not_a_program => "the download does not hold zigame for this install",
            .app_refused => "the downloaded zigame.app's signature was refused, so it was deleted",
            .expired => "the release's update list is past its expiry date, so nothing was downloaded (an old list may have been served again)",
            .not_writable => NotHere.not_writable.describe(),
            .not_private => "zigame's update folder is not yours alone (a link, or another user's), so nothing was downloaded",
            .cancelled => "the download was cancelled, and what had arrived was deleted",
        };
    }
};

/// What `stage` did: the outcome and the version it is about.
pub const Staged = struct {
    outcome: Outcome,
    /// The release's version ("" before the list was read).
    version: Version = .{},
};

pub const StageOptions = struct {
    allocator: Allocator,
    io: std.Io,
    fetcher: update.Fetcher,
    install: *const Install,
    public_key: []const u8 = public_key,
    current_version: []const u8 = version_mod.engine,
    manifest_url: []const u8 = latest_manifest_url,
    /// A version not to install: the one that went back (the automatic
    /// download's; a click installs it).
    skip: []const u8 = "",
    /// macOS: what a staged app must pass; null is `AppCheck.system`.
    app_check: ?AppCheck = null,
    /// Tests: the clock the list's `expires` is read against (Unix seconds);
    /// null is the real one.
    now_seconds: ?i64 = null,
    /// The editor's update line: how much of the download has arrived, and
    /// its Cancel. Null for none.
    watch: ?*update.Watch = null,
};

/// **Download, check and stage** the newest release for this install. The
/// list is verified against the built-in key before anything in it is read,
/// and refused past its signed `expires` time; the download is checked against
/// the list's size and digest, the program inside is checked, and the download
/// is kept with the list it came with before the marker is written. Never an
/// error: whatever fails is an `Outcome` and leaves nothing behind.
pub fn stage(options: StageOptions) Staged {
    const allocator = options.allocator;
    if (options.public_key.len == 0) return .{ .outcome = .no_key };
    var checked = update.check(.{
        .allocator = allocator,
        .fetcher = options.fetcher,
        .url = options.manifest_url,
        .public_key = options.public_key,
        .current_version = options.current_version,
        .target_key = options.install.kind.targetKey(),
    });
    defer checked.deinit();
    // Nothing in a list is believed before its signature is: not even the
    // version a report names.
    const verified = checked.signature == .verified;
    if (verified and !isEditorList(&checked.manifest.?)) return .{ .outcome = .malformed };
    const release_version: Version = if (verified) .of(checked.version()) else .{};
    if (verified) {
        const now = options.now_seconds orelse std.Io.Timestamp.now(options.io, .real).toSeconds();
        const expires = expiryOf(&checked.manifest.?) orelse return .{ .outcome = .expired, .version = release_version };
        if (now > expires) return .{ .outcome = .expired, .version = release_version };
    }
    const outcome: Outcome = switch (checked.outcome) {
        .available => .staged,
        .up_to_date => .up_to_date,
        .no_public_key, .disabled => .no_key,
        .unreachable_manifest => .unreachable_list,
        .unsigned => .unsigned,
        .bad_signature => .bad_signature,
        .malformed => .malformed,
        .no_target => .no_download,
        .insecure_url => .insecure_url,
        .busy => .busy,
        .not_staged => .download_failed,
    };
    if (outcome != .staged) return .{ .outcome = outcome, .version = release_version };
    // A version that is not one this module keeps is not installed.
    if (!engine_release.validVersion(checked.version())) return .{ .outcome = .malformed };
    if (options.skip.len > 0 and std.mem.eql(u8, checked.version(), options.skip)) return .{ .outcome = .skipped, .version = release_version };
    // Windows' access check ignores a folder's ACL: a file is tried there
    // before anything downloads. An MSI's folder is Windows Installer's.
    if (options.install.kind != .windows_msi and !canCreateIn(allocator, options.io, options.install.parent)) {
        return .{ .outcome = .not_writable, .version = release_version };
    }
    const target = checked.target.?;
    const done = stageTarget(options, &checked.manifest.?, target, checked.version()) catch |err| {
        log.warn("update {s} not staged: {s}", .{ checked.version(), @errorName(err) });
        return .{ .outcome = outcomeOf(err), .version = release_version };
    };
    return .{ .outcome = done, .version = release_version };
}

/// The signed member that makes a list zigame's own: a game's `latest.json`
/// has the same shape, and a list made for one never installs as the other.
pub const product_member = "product";
pub const product_name = "zigame";
/// The signed member saying until when a list is believed (Unix seconds).
pub const expires_member = "expires";

fn isEditorList(manifest: *const update.Manifest) bool {
    const root = switch (manifest.parsed.value) {
        .object => |map| map,
        else => return false,
    };
    const value = root.get(product_member) orelse return false;
    return switch (value) {
        .string => |text| std.mem.eql(u8, text, product_name),
        else => false,
    };
}

/// The list's `expires`, or null when it names none.
fn expiryOf(manifest: *const update.Manifest) ?i64 {
    const root = switch (manifest.parsed.value) {
        .object => |map| map,
        else => return null,
    };
    return switch (root.get(expires_member) orelse return null) {
        .integer => |seconds| seconds,
        else => null,
    };
}

fn outcomeOf(err: anyerror) Outcome {
    return switch (err) {
        error.Busy => .busy,
        error.Cancelled => .cancelled,
        error.FetchFailed, error.Timeout, error.BadUrl => .download_failed,
        error.WriteFailed, error.NoSpaceLeft, error.DiskQuota => .write_failed,
        error.SizeMismatch => .size_mismatch,
        error.DigestMismatch => .digest_mismatch,
        error.SignatureInvalid, error.GatekeeperRefused, error.OtherTeam, error.ToolsMissing => .app_refused,
        error.InsecureUrl => .insecure_url,
        error.NotPrivate, error.CannotCreate => .not_private,
        else => .not_a_program,
    };
}

const StageError = error{ Busy, SizeMismatch, DigestMismatch, NotAProgram, InsecureUrl, Cancelled };

fn stageTarget(options: StageOptions, manifest: *const update.Manifest, target: update.Target, release: []const u8) !Outcome {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    if (target.size == 0 or target.size > update.max_artefact_bytes) return error.SizeMismatch;
    if (!update.isSecureUrl(target.url)) return error.InsecureUrl;

    try install.ensureWork(io);
    var lock = (try takeLock(allocator, io, install.work, stage_lock_name, .exclusive)) orelse return error.Busy;
    defer lock.close(io);

    const staged_root = try install.workPath(allocator, staged_dir_name);
    defer allocator.free(staged_root);
    // One staged version at a time: an older one is out of date now.
    try Dir.cwd().deleteTree(io, staged_root);
    const version_dir = try std.fs.path.join(allocator, &.{ staged_root, release });
    defer allocator.free(version_dir);
    try Dir.cwd().createDirPath(io, version_dir);
    errdefer Dir.cwd().deleteTree(io, staged_root) catch {};
    // A marker left by an older staging names what was just deleted.
    clearMarker(allocator, io, install, pending_name);

    const download_path = try std.fs.path.join(allocator, &.{ version_dir, install.kind.assetName() });
    defer allocator.free(download_path);
    var received: u64 = 0;
    const digest = update.downloadCounting(allocator, io, options.fetcher, target, download_path, &received, options.watch) catch |err| {
        // The person's Cancel stops the download with a failed write.
        if (options.watch) |watch| if (watch.cancelled()) return error.Cancelled;
        // The size guard stops a download past the list's size with a failed
        // write: a download longer than the list says, not a full disk.
        if (received > target.size) return error.SizeMismatch;
        return err;
    };
    // A Cancel that came as the last bytes did still keeps nothing.
    if (options.watch) |watch| if (watch.cancelled()) return error.Cancelled;
    const stat = try Dir.cwd().statFile(io, download_path, .{});
    if (stat.size != target.size) {
        log.warn("{s}: {d} bytes, the signed list says {d}", .{ target.url, stat.size, target.size });
        return error.SizeMismatch;
    }
    if (!std.ascii.eqlIgnoreCase(&digest, target.sha256)) {
        log.warn("{s}: sha256 {s}, the signed list says {s}", .{ target.url, digest, target.sha256 });
        return error.DigestMismatch;
    }
    // The list, as signed, stays beside the download: the swap believes the
    // download again only through it.
    try writeKeptList(allocator, io, version_dir, manifest);

    switch (install.kind) {
        // Their own program: checked where it is.
        .windows_msi, .linux_appimage => try checkProgram(io, install.kind, download_path),
        else => {
            // A copy unpacked only to check what the download holds; the swap
            // unpacks its own from the download, checked again.
            const scratch = try std.fs.path.join(allocator, &.{ version_dir, "unpacked" });
            defer allocator.free(scratch);
            const set = try std.fs.path.join(allocator, &.{ version_dir, "check" });
            defer allocator.free(set);
            defer Dir.cwd().deleteTree(io, set) catch {};
            try unpackChecked(allocator, io, install, download_path, scratch, set, options.app_check, null);
        },
    }

    try writeMarker(allocator, io, install, pending_name, Pending{
        .zigame_engine_update = format_version,
        .version = release,
        .kind = @tagName(install.kind),
    });
    log.info("zigame {s} staged in {s}", .{ release, version_dir });
    return .staged;
}

/// `<work>/staged/<version>/list.json`: the signed list a download came with,
/// as it was signed.
pub const KeptList = struct {
    zigame_engine_list: u32 = 0,
    /// The bytes the signature covers (`update.Manifest.canonical`).
    canonical: []const u8 = "",
    signature: []const u8 = "",
};

fn writeKeptList(allocator: Allocator, io: std.Io, version_dir: []const u8, manifest: *const update.Manifest) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, KeptList{
        .zigame_engine_list = format_version,
        .canonical = manifest.canonical,
        .signature = manifest.signature orelse "",
    }, .{});
    defer allocator.free(bytes);
    const path = try std.fs.path.join(allocator, &.{ version_dir, kept_list_name });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

pub const VerifyError = error{ Refused, OutOfMemory };

/// **Believe a staged download again**, as the swap and the MSI helper do:
/// its kept list's signature against `key`, the list is zigame's and names
/// `version`, and the download's size and SHA-256 are the ones it gives for
/// this kind. Anything else is `error.Refused`: whoever could write the work
/// folder after the download changes nothing that is put in place.
pub fn verifyStaged(allocator: Allocator, io: std.Io, install: *const Install, version: []const u8, key: []const u8) VerifyError!void {
    if (key.len == 0) return error.Refused;
    const list_path = try install.stagedPath(allocator, version, kept_list_name);
    defer allocator.free(list_path);
    const bytes = Dir.cwd().readFileAlloc(io, list_path, allocator, .limited(max_list_bytes)) catch return error.Refused;
    defer allocator.free(bytes);
    const kept = std.json.parseFromSlice(KeptList, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return error.Refused;
    defer kept.deinit();
    if (kept.value.zigame_engine_list != format_version) return error.Refused;
    sign.verify(kept.value.canonical, kept.value.signature, key) catch return error.Refused;
    var manifest = update.parseManifest(allocator, kept.value.canonical) catch return error.Refused;
    defer manifest.deinit();
    if (!isEditorList(&manifest) or !std.mem.eql(u8, manifest.version, version)) return error.Refused;
    manifest.readTargets() catch return error.Refused;
    const target = manifest.target(install.kind.targetKey()) orelse return error.Refused;
    const download = try install.stagedPath(allocator, version, install.kind.assetName());
    defer allocator.free(download);
    const stat = Dir.cwd().statFile(io, download, .{}) catch return error.Refused;
    if (stat.size != target.size) return error.Refused;
    const digest = update.hashFile(allocator, io, download) catch return error.Refused;
    if (!std.ascii.eqlIgnoreCase(&digest, target.sha256)) return error.Refused;
}

/// Unpack the download at `archive_path` into `set` (the entries a swap puts
/// in place; `scratch` is used and deleted) and check the program in it: its
/// format and, on macOS, the whole app's signature, Gatekeeper and team.
/// `progress` is told `.unpack`, then `.check` (the updater window).
pub fn unpackChecked(allocator: Allocator, io: std.Io, install: *const Install, archive_path: []const u8, scratch: []const u8, set: []const u8, app_check: ?AppCheck, progress: ?window.Progress) !void {
    window.tell(progress, .unpack);
    try unpackSet(allocator, io, install, archive_path, scratch, set);
    const program = try install.programIn(allocator, set);
    defer allocator.free(program);
    window.tell(progress, .check);
    try checkProgram(io, install.kind, program);
    if (install.kind == .macos_app) {
        const app = try std.fs.path.join(allocator, &.{ set, install.entry_name });
        defer allocator.free(app);
        try checkApp(allocator, io, install, app, app_check);
    }
}

/// macOS: `app` passes what any app swapped in must pass, against the
/// installed one (`AppCheck`).
pub fn checkApp(allocator: Allocator, io: std.Io, install: *const Install, app: []const u8, app_check: ?AppCheck) AppCheckError!void {
    const current_app = try std.fs.path.join(allocator, &.{ install.parent, install.entry_name });
    defer allocator.free(current_app);
    const check = app_check orelse AppCheck.system;
    try check.run(check.context, allocator, io, app, current_app);
}

/// Turn the download into the set of entries the swap exchanges, in `set`.
fn unpackSet(allocator: Allocator, io: std.Io, install: *const Install, archive_path: []const u8, scratch: []const u8, set: []const u8) !void {
    try Dir.cwd().deleteTree(io, scratch);
    try Dir.cwd().deleteTree(io, set);
    defer Dir.cwd().deleteTree(io, scratch) catch {};
    switch (install.kind) {
        .windows_msi => return error.NotAProgram,
        .linux_appimage => {
            try Dir.cwd().createDirPath(io, set);
            const into = try std.fs.path.join(allocator, &.{ set, install.entry_name });
            defer allocator.free(into);
            const executable: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(0o755) else .default_file;
            try copy_file.copyFile(Dir.cwd(), archive_path, Dir.cwd(), into, io, .{ .permissions = executable });
        },
        .linux_folder, .macos_app => {
            _ = try update.unpackTarGz(allocator, io, archive_path, scratch);
            try adoptUnpacked(allocator, io, install, scratch, set);
        },
        .windows_folder => {
            try Dir.cwd().createDirPath(io, scratch);
            try unzip(allocator, io, archive_path, scratch);
            try adoptUnpacked(allocator, io, install, scratch, set);
        },
    }
}

/// The download's own top folder (`zigame/` or `zigame.app/`) becomes `set`,
/// with the app named as the installed one is.
fn adoptUnpacked(allocator: Allocator, io: std.Io, install: *const Install, unpacked: []const u8, set: []const u8) !void {
    switch (install.kind) {
        .macos_app => {
            const app = try std.fs.path.join(allocator, &.{ unpacked, "zigame.app" });
            defer allocator.free(app);
            const stat = Dir.cwd().statFile(io, app, .{ .follow_symlinks = false }) catch return error.NotAProgram;
            if (stat.kind != .directory) return error.NotAProgram;
            try Dir.cwd().createDirPath(io, set);
            const into = try std.fs.path.join(allocator, &.{ set, install.entry_name });
            defer allocator.free(into);
            try Dir.cwd().rename(app, Dir.cwd(), into, io);
        },
        else => {
            const folder = try std.fs.path.join(allocator, &.{ unpacked, "zigame" });
            defer allocator.free(folder);
            for (install.names()) |name| {
                const path = try std.fs.path.join(allocator, &.{ folder, name });
                defer allocator.free(path);
                const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.NotAProgram;
                if (stat.kind != .file) return error.NotAProgram;
            }
            try Dir.cwd().rename(folder, Dir.cwd(), set, io);
        },
    }
}

/// Every name is checked as an archive's path must be (`archive.validatePath`:
/// no drive, no `..`, no `:` reaching an NTFS stream) before it is written.
/// `error.NotAProgram` is the archive's fault alone: a disk that is full, or a
/// file that may not be written, says nothing about what was downloaded.
fn unzip(allocator: Allocator, io: std.Io, zip_path: []const u8, destination: []const u8) !void {
    const buffer = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(buffer);
    var file = try Dir.cwd().openFile(io, zip_path, .{});
    defer file.close(io);
    var reader = file.reader(io, buffer);
    var into = try Dir.cwd().openDir(io, destination, .{});
    defer into.close(io);
    var entries = std.zip.Iterator.init(&reader) catch return error.NotAProgram;
    var name_buffer: [Dir.max_path_bytes]u8 = undefined;
    while (entries.next() catch return error.NotAProgram) |entry| {
        const name = entry.getFilename(&reader, &name_buffer, .{}) catch return error.NotAProgram;
        archive.validatePath(name) catch return error.NotAProgram;
        entry.extract(&reader, .{}, &name_buffer, into) catch |err| return switch (err) {
            error.WriteFailed, error.NoSpaceLeft, error.DiskQuota, error.AccessDenied, error.PermissionDenied => |e| e,
            else => error.NotAProgram,
        };
    }
}

/// The program is this kind's executable format (an MSI is an OLE file): a
/// release that attached the wrong file under a key is refused even though its
/// digest matches the list.
fn checkProgram(io: std.Io, kind: Kind, program: []const u8) !void {
    var head: [8]u8 = @splat(0);
    {
        var file = Dir.cwd().openFile(io, program, .{}) catch return error.NotAProgram;
        defer file.close(io);
        _ = file.readPositionalAll(io, &head, 0) catch return error.NotAProgram;
    }
    const ok = switch (kind) {
        .windows_msi => std.mem.eql(u8, &head, &ole_magic),
        else => runtimes.formatOfBytes(&head) == kind.target().format(),
    };
    if (!ok) return error.NotAProgram;
}

/// The first bytes of an OLE compound file (an `.msi`).
pub const ole_magic = [8]u8{ 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1 };

// ─── Markers ─────────────────────────────────────────────────────────────────

/// `<work>/pending.json`: what the next swap puts in place.
pub const Pending = struct {
    zigame_engine_update: u32 = 0,
    version: []const u8 = "",
    /// `Kind`'s tag.
    kind: []const u8 = "",
    /// Going back to the kept previous version, not forward to the staged
    /// download (whose kept list and digest the swap checks again).
    back: bool = false,
    /// Going back because the version on trial did not start twice, not
    /// because the person asked.
    automatic: bool = false,
    /// Swaps begun with this marker: a swap that a crash interrupted twice is
    /// not tried a third time.
    attempts: u32 = 0,
    /// MSI: hand-overs to the helper begun with this marker; after
    /// `update_engine_swap.max_handoffs` the editor opens and says why.
    handoffs: u32 = 0,
};

/// `<work>/previous.json`: the version the kept folder holds, and the digest
/// of everything in it (`treeDigest`), checked again before Go back.
pub const Previous = struct {
    zigame_engine_previous: u32 = 0,
    version: []const u8 = "",
    tree: []const u8 = "",
};

/// `<work>/trial.json`: a version on trial after a swap, and how many starts
/// have not yet lasted.
pub const Trial = struct {
    zigame_engine_trial: u32 = 0,
    version: []const u8 = "",
    starts: u32 = 0,
};

/// `<work>/went_back.json`: the version gone back from, and the one running
/// again, by itself or by the person's Go back. The automatic download skips
/// `from`; after failed starts the editor says once that it did not start.
pub const WentBack = struct {
    zigame_engine_went_back: u32 = 0,
    from: []const u8 = "",
    to: []const u8 = "",
    /// The editor said so once (or there is nothing to say: the person asked).
    shown: bool = false,
    /// The person asked for it (Go back), not the failed starts.
    manual: bool = false,
};

/// Write `value` as `<work>/<name>`: a crash, or another editor that writes the
/// same marker, leaves the old one or the new one, never half of one.
pub fn writeMarker(allocator: Allocator, io: std.Io, install: *const Install, name: []const u8, value: anytype) !void {
    try install.ensureWork(io);
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{ .whitespace = .indent_2 });
    defer allocator.free(bytes);
    const path = try install.workPath(allocator, name);
    defer allocator.free(path);
    try whole_file.replace(io, path, bytes, .{});
}

/// Read `<work>/<name>` as `T`, or null when it is missing or not one this
/// module wrote (a damaged marker is the same as none).
pub fn readMarker(comptime T: type, allocator: Allocator, io: std.Io, install: *const Install, name: []const u8) ?std.json.Parsed(T) {
    const path = install.workPath(allocator, name) catch return null;
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_marker_bytes)) catch return null;
    defer allocator.free(bytes);
    return std.json.parseFromSlice(T, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

pub fn clearMarker(allocator: Allocator, io: std.Io, install: *const Install, name: []const u8) void {
    const path = install.workPath(allocator, name) catch return;
    defer allocator.free(path);
    Dir.cwd().deleteFile(io, path) catch {};
}

/// The version the previous folder holds, when it is complete. Caller frees
/// through the returned `Parsed`.
pub fn previousVersion(allocator: Allocator, io: std.Io, install: *const Install) ?std.json.Parsed(Previous) {
    var parsed = readMarker(Previous, allocator, io, install, previous_name) orelse return null;
    if (parsed.value.zigame_engine_previous != format_version or !engine_release.validVersion(parsed.value.version) or parsed.value.tree.len != 64) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

/// **What a folder holds, as one digest** (hex SHA-256): every entry's path
/// and kind; a file's size, executable bit and SHA-256; a link's target. A
/// file changed, added or removed anywhere in it changes the digest.
pub fn treeDigest(allocator: Allocator, io: std.Io, folder: []const u8) ![64]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    const Item = struct {
        native: []const u8,
        key: []const u8,
        fn lessThan(_: void, left: @This(), right: @This()) bool {
            return std.mem.lessThan(u8, left.key, right.key);
        }
    };
    var items: std.ArrayList(Item) = .empty;
    {
        var walker = try dir.walk(allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            const native = try arena.dupe(u8, entry.path);
            const key = try arena.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, key, '\\', '/');
            try items.append(arena, .{ .native = native, .key = key });
        }
    }
    std.mem.sort(Item, items.items, {}, Item.lessThan);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var link_buffer: [Dir.max_path_bytes]u8 = undefined;
    for (items.items) |item| {
        hash.update(item.key);
        hash.update(&.{0});
        const stat = try dir.statFile(io, item.native, .{ .follow_symlinks = false });
        switch (stat.kind) {
            .directory => hash.update("d"),
            .sym_link => {
                const length = try dir.readLink(io, item.native, &link_buffer);
                hash.update("l");
                hash.update(link_buffer[0..length]);
            },
            .file => {
                hash.update("f");
                var size: [8]u8 = undefined;
                std.mem.writeInt(u64, &size, stat.size, .little);
                hash.update(&size);
                const executable = if (comptime std.Io.File.Permissions.has_executable_bit) stat.permissions.toMode() & 0o111 != 0 else false;
                hash.update(if (executable) "x" else "-");
                const path = try std.fs.path.join(arena, &.{ folder, item.native });
                const digest = try update.hashFile(allocator, io, path);
                hash.update(&digest);
            },
            else => hash.update("o"),
        }
        hash.update(&.{0});
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

// ─── Locks ───────────────────────────────────────────────────────────────────

/// `<work>/<name>` opened and locked in `mode`, waiting for whoever holds an
/// incompatible lock. The operating system lets go when the process ends.
pub fn waitLock(allocator: Allocator, io: std.Io, work: []const u8, name: []const u8, mode: std.Io.File.Lock) !std.Io.File {
    try ensurePrivate(io, work);
    const path = try std.fs.path.join(allocator, &.{ work, name });
    defer allocator.free(path);
    var file = try shared_file.create(.cwd(), io, path, .{});
    errdefer file.close(io);
    try file.lock(io, mode);
    return file;
}

/// `<work>/<name>` opened and locked, or null when another process holds an
/// incompatible lock. The operating system lets go when the process ends,
/// however it ends.
pub fn takeLock(allocator: Allocator, io: std.Io, work: []const u8, name: []const u8, mode: std.Io.File.Lock) !?std.Io.File {
    try ensurePrivate(io, work);
    const path = try std.fs.path.join(allocator, &.{ work, name });
    defer allocator.free(path);
    var file = try shared_file.create(.cwd(), io, path, .{});
    errdefer file.close(io);
    if (!try file.tryLock(io, mode)) {
        file.close(io);
        return null;
    }
    return file;
}

test {
    _ = @import("update_engine_tests.zig");
    _ = @import("update_engine_safety_tests.zig");
}
