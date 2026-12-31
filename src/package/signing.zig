//! **Signing, on the person's machine only** (docs/PACKAGING.md
//! → "Signing and what players see").
//!
//! Where signing is configured lives OUTSIDE every project — the per-user
//! config directory, `%APPDATA%\zigame\signing.json` /
//! `$XDG_CONFIG_HOME/zigame/signing.json` / `~/.config/zigame/signing.json`
//! — never `project.json` and never anything a commit carries. It names
//! where the certificate is, never a secret:
//!
//! ```json
//! {
//!   "zigame_signing": 1,
//!   "windows": { "thumbprint": "3F2A…40 hex…", "timestamp_url": "http://timestamp.digicert.com" },
//!   "macos":   { "identity": "Developer ID Application: Jane Doe (TEAM123456)", "notary_profile": "zigame-notary" }
//! }
//! ```
//!
//!   * **Windows:** `signtool` with a certificate in the user's own store
//!     (`thumbprint`, `/sha1` — where a hardware token or a cloud signing
//!     service puts one), or a `.pfx` file outside the project (`pfx`) whose
//!     password comes from the environment variable `pfx_password_env` names.
//!     A key that would hold a password is refused wherever it appears.
//!   * **macOS:** `codesign` with a Developer ID from the login keychain
//!     (`identity`), then `xcrun notarytool` with a keychain profile stored by
//!     `xcrun notarytool store-credentials` (`notary_profile`) and `xcrun
//!     stapler`.
//!
//! `zigame build` signs what it made when this is configured, and obeys D15:
//! **the payload is appended first and the result signed second** (Authenticode
//! hashes trailing data; `single_file.locate` finds the trailer before the
//! signature). A signing failure fails the build with the tool's own words;
//! unconfigured is a line in the report, not an error. The person sets it
//! (`zigame signing set`, Settings → Code signing); the agent reads
//! whether it is set up (`get_signing`) and may WRITE it only through the
//! `set_signing` tool, which asks the person for every write and never names
//! a tool to run (`agentProblem`) — the rule on D27, 2026-09-27.
//! `signing_check.zig` is the Test: a scratch program signed and verified.
//!
//! The `/publish` sheet shows `reality` (what an unsigned build meets on each
//! platform, and what signing costs) and `Status` — both from here, so there is
//! one source for that text.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Environ = std.process.Environ;
const log = @import("../util/log.zig").scoped(.build);
const runtimes = @import("runtimes.zig");
const whole_file = @import("../util/whole_file.zig");
const child_run = @import("../util/child_run.zig");
const folder_walk = @import("../util/folder_walk.zig");
const update_engine = @import("update_engine.zig");

const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag.isDarwin();

/// The file, in the per-user config directory.
pub const file_name = "signing.json";

/// The folder under the platform's config root (the editor's own, too).
pub const app_dir_name = "zigame";

/// Value of `zigame_signing`; a file without it is not one of ours.
pub const format_version: u32 = 1;

/// Where a signature's time comes from unless the person names another: an
/// RFC 3161 server any certificate may use. A timestamped signature stays
/// valid after the certificate expires.
pub const default_timestamp_url = "http://timestamp.digicert.com";

/// What lets a Mac game with the hardened runtime load a library of another team, or of none.
const library_permission =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>com.apple.security.cs.disable-library-validation</key>
    \\    <true/>
    \\</dict>
    \\</plist>
    \\
;

/// Hex digits of a certificate's SHA-1 thumbprint.
pub const thumbprint_len = 40;

/// Largest `signing.json` read.
pub const max_file_bytes = 64 * 1024;

/// Largest output kept from one tool run.
const max_output = 1 << 20;

/// What the person's file says.
pub const Config = struct {
    /// Format marker, always `format_version` in a file `render` writes.
    zigame_signing: u32 = 0,
    windows: ?Windows = null,
    macos: ?MacOs = null,

    pub const Windows = struct {
        /// `signtool.exe` to run; empty finds it on `PATH`, then in the newest
        /// Windows SDK under `%ProgramFiles(x86)%\Windows Kits\10\bin`.
        signtool: []const u8 = "",
        /// SHA-1 thumbprint of a code-signing certificate in the user's store
        /// (`Cert:\CurrentUser\My`). Exactly one of this and `pfx`.
        thumbprint: []const u8 = "",
        /// Absolute path of a `.pfx` / `.p12` file, never inside a project.
        pfx: []const u8 = "",
        /// The environment variable holding the `.pfx`'s password.
        pfx_password_env: []const u8 = "",
        /// RFC 3161 timestamp server; empty signs without a timestamp.
        timestamp_url: []const u8 = default_timestamp_url,
    };

    pub const MacOs = struct {
        /// A "Developer ID Application: …" identity in the login keychain (or
        /// its SHA-1 hash).
        identity: []const u8 = "",
        /// `xcrun notarytool store-credentials <profile>` profile; empty signs
        /// without notarising (Gatekeeper still blocks a download).
        notary_profile: []const u8 = "",
        /// The keychain holding `notary_profile` (`notarytool --keychain`);
        /// empty is the login keychain. A CI runner keeps its profile in a
        /// keychain of its own (docs/PACKAGING.md → "Signing on GitHub").
        notary_keychain: []const u8 = "",
        /// Tools to run; empty finds each on `PATH`.
        codesign: []const u8 = "",
        xcrun: []const u8 = "",
        ditto: []const u8 = "",
    };
};

/// The refusals this module names itself.
pub const Error = error{
    /// Not JSON, not an object of these fields, or the wrong `zigame_signing`.
    NotASigningFile,
    /// A key that would hold a password: passwords never go in this file.
    PasswordInFile,
    /// A field breaks a rule; `check` names which and why.
    InvalidSigning,
    /// Configured, and signing did not happen: the `Signer`'s `failure` holds
    /// the tool's own words.
    SigningFailed,
};

/// A broken rule: the field and a sentence a person can act on.
pub const Problem = struct {
    field: []const u8,
    message: []const u8,
};

/// Check a configuration's rules; null when it holds.
pub fn check(config: *const Config) ?Problem {
    if (config.windows) |windows| {
        const has_store = windows.thumbprint.len > 0;
        const has_pfx = windows.pfx.len > 0;
        if (has_store == has_pfx) return .{ .field = "windows", .message = "name exactly one certificate: \"thumbprint\" (in your certificate store) or \"pfx\" (a file outside any project)" };
        if (has_store and !validThumbprint(windows.thumbprint)) return .{ .field = "windows.thumbprint", .message = "a thumbprint is 40 hexadecimal digits (spaces allowed), as certmgr or `Get-ChildItem Cert:\\CurrentUser\\My` shows it" };
        if (has_pfx) {
            if (!std.fs.path.isAbsolute(windows.pfx)) return .{ .field = "windows.pfx", .message = "the .pfx path must be absolute" };
            const extension = std.fs.path.extension(windows.pfx);
            if (!std.ascii.eqlIgnoreCase(extension, ".pfx") and !std.ascii.eqlIgnoreCase(extension, ".p12")) return .{ .field = "windows.pfx", .message = "a certificate file ends in .pfx or .p12" };
            if (!validEnvName(windows.pfx_password_env)) return .{ .field = "windows.pfx_password_env", .message = "name the environment variable that holds the .pfx password (letters, digits and _); the password itself never goes in this file" };
        } else if (windows.pfx_password_env.len > 0) {
            return .{ .field = "windows.pfx_password_env", .message = "a password variable only goes with a .pfx" };
        }
        if (windows.timestamp_url.len > 0 and !std.mem.startsWith(u8, windows.timestamp_url, "http://") and !std.mem.startsWith(u8, windows.timestamp_url, "https://")) {
            return .{ .field = "windows.timestamp_url", .message = "a timestamp server is an http:// or https:// URL (empty signs without a timestamp)" };
        }
        if (windows.signtool.len > 0 and !std.fs.path.isAbsolute(windows.signtool)) return .{ .field = "windows.signtool", .message = "the signtool path must be absolute (empty finds it)" };
    }
    if (config.macos) |macos| {
        if (std.mem.trim(u8, macos.identity, " ").len == 0) return .{ .field = "macos.identity", .message = "name the signing identity, e.g. \"Developer ID Application: Jane Doe (TEAM123456)\"" };
        if (macos.notary_keychain.len > 0 and !std.fs.path.isAbsolute(macos.notary_keychain)) return .{ .field = "macos.notary_keychain", .message = "the notary profile's keychain must be an absolute path (empty is the login keychain)" };
        for ([_]struct { []const u8, []const u8 }{
            .{ "macos.codesign", macos.codesign },
            .{ "macos.xcrun", macos.xcrun },
            .{ "macos.ditto", macos.ditto },
        }) |tool| {
            if (tool[1].len > 0 and !std.fs.path.isAbsolute(tool[1])) return .{ .field = tool[0], .message = "a tool path must be absolute (empty finds it on PATH)" };
        }
    }
    return null;
}

fn validThumbprint(text: []const u8) bool {
    var digits: usize = 0;
    for (text) |char| {
        if (char == ' ') continue;
        if (!std.ascii.isHex(char)) return false;
        digits += 1;
    }
    return digits == thumbprint_len;
}

/// A thumbprint with its spaces removed, upper case. Borrows `buffer`.
pub fn compactThumbprint(buffer: *[thumbprint_len]u8, text: []const u8) []const u8 {
    var length: usize = 0;
    for (text) |char| {
        if (char == ' ' or length == buffer.len) continue;
        buffer[length] = std.ascii.toUpper(char);
        length += 1;
    }
    return buffer[0..length];
}

fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '_') return false;
    }
    return true;
}

/// Whether `needle` occurs in `haystack`, ASCII case ignored.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Whether any key, at any depth, would hold a password: a name with
/// "password" in it that is not the name of an environment variable
/// (`..._env`).
fn holdsPassword(value: std.json.Value) bool {
    switch (value) {
        .object => |object| {
            var entries = object.iterator();
            while (entries.next()) |entry| {
                const key = entry.key_ptr.*;
                if (containsIgnoreCase(key, "password") and !std.mem.endsWith(u8, key, "_env")) return true;
                if (holdsPassword(entry.value_ptr.*)) return true;
            }
            return false;
        },
        .array => |array| {
            for (array.items) |item| {
                if (holdsPassword(item)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// The fields that name a program signing RUNS. A build hands that program
/// the file to sign and, for a `.pfx`, its password (`/p`), so only the person
/// sets these — never the agent's `set_signing` (`agentProblem`).
pub const tool_fields = [_][]const u8{ "signtool", "codesign", "xcrun", "ditto" };

/// **What the agent may not write**, or null: a patch that names a tool to
/// run (`tool_fields`), at any platform. The agent's `set_signing` asks the
/// person for every write, and still never picks the program that would be
/// handed a password — a person approving a thumbprint would not read a path.
/// A patch that is not an object of objects is left to `applyPatch` to
/// refuse.
pub fn agentProblem(allocator: Allocator, patch: []const u8) error{OutOfMemory}!?Problem {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, patch, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    inline for (.{ "windows", "macos" }) |platform| {
        if (parsed.value.object.get(platform)) |fields| {
            if (fields == .object) {
                inline for (tool_fields) |tool| {
                    if (fields.object.get(tool) != null) return .{
                        .field = platform ++ "." ++ tool,
                        .message = "the agent never names the program signing runs (it is handed a .pfx password); the person sets tool paths with `zigame signing set` or Settings > Code signing",
                    };
                }
            }
        }
    }
    return null;
}

/// Parse and check a `signing.json`. The result owns every string.
pub fn parse(allocator: Allocator, text: []const u8) (Error || error{OutOfMemory})!std.json.Parsed(Config) {
    {
        var probe = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NotASigningFile,
        };
        defer probe.deinit();
        if (probe.value != .object) return error.NotASigningFile;
        if (holdsPassword(probe.value)) return error.PasswordInFile;
    }
    var parsed = std.json.parseFromSlice(Config, allocator, text, .{ .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotASigningFile,
    };
    errdefer parsed.deinit();
    if (parsed.value.zigame_signing != format_version) return error.NotASigningFile;
    if (check(&parsed.value) != null) return error.InvalidSigning;
    return parsed;
}

/// A configuration as the file holds it: indented, marked, a trailing newline.
/// Caller frees.
pub fn render(allocator: Allocator, config: Config) error{OutOfMemory}![]u8 {
    var stamped = config;
    stamped.zigame_signing = format_version;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(stamped, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Merge a patch into the current file's text (null: no file yet) and answer
/// the new text, checked. The patch is an object with `windows` and/or
/// `macos`: an object merges field by field (a null field goes back to its
/// default), a null removes that platform's signing. `problem`, when given,
/// names the broken rule of an `InvalidSigning`. Caller frees.
pub fn applyPatch(allocator: Allocator, current: ?[]const u8, patch: []const u8, problem: ?*Problem) (Error || error{OutOfMemory})![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const patch_value = std.json.parseFromSliceLeaky(std.json.Value, arena, patch, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotASigningFile,
    };
    if (patch_value != .object) return error.NotASigningFile;
    if (holdsPassword(patch_value)) return error.PasswordInFile;

    var merged: std.json.ObjectMap = .empty;
    if (current) |text| {
        // Checked as a whole first, so a hand-broken file is not patched over.
        var existing = try parse(allocator, text);
        defer existing.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.NotASigningFile;
        merged = value.object;
    }
    try merged.put(arena, "zigame_signing", .{ .integer = format_version });

    var entries = patch_value.object.iterator();
    while (entries.next()) |entry| {
        const platform = entry.key_ptr.*;
        if (!std.mem.eql(u8, platform, "windows") and !std.mem.eql(u8, platform, "macos")) return error.NotASigningFile;
        switch (entry.value_ptr.*) {
            .null => _ = merged.orderedRemove(platform),
            .object => |fields| {
                var target: std.json.ObjectMap = if (merged.get(platform)) |old| switch (old) {
                    .object => |object| object,
                    else => .empty,
                } else .empty;
                var field_entries = fields.iterator();
                while (field_entries.next()) |field| {
                    switch (field.value_ptr.*) {
                        .null => _ = target.orderedRemove(field.key_ptr.*),
                        .string => try target.put(arena, field.key_ptr.*, field.value_ptr.*),
                        else => return error.NotASigningFile,
                    }
                }
                try merged.put(arena, platform, .{ .object = target });
            },
            else => return error.NotASigningFile,
        }
    }

    var text: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(std.json.Value{ .object = merged }, .{}, &text.writer) catch return error.OutOfMemory;
    var parsed = std.json.parseFromSlice(Config, allocator, text.written(), .{ .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotASigningFile,
    };
    defer parsed.deinit();
    if (check(&parsed.value)) |found| {
        if (problem) |slot| slot.* = found;
        return error.InvalidSigning;
    }
    return render(allocator, parsed.value);
}

// ─── Where the file lives ────────────────────────────────────────────────────

/// The environment the location is read from; `null` fields are unset (the
/// convention of `editor/user_paths.zig`, which this layer cannot import).
pub const LocationEnv = struct {
    /// `APPDATA` (Windows).
    app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (POSIX).
    home: ?[]const u8 = null,
    /// `XDG_CONFIG_HOME` (POSIX).
    xdg_config_home: ?[]const u8 = null,
};

/// `<config dir>/zigame/signing.json`, the editor's own config directory, or
/// null when the environment names no home at all. Caller frees.
pub fn configPathWith(allocator: Allocator, env: LocationEnv) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.app_data)) |app_data| return join(allocator, &.{ app_data, app_dir_name, file_name });
        if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, "AppData", "Roaming", app_dir_name, file_name });
        return null;
    }
    if (nonEmpty(env.xdg_config_home)) |xdg| return join(allocator, &.{ xdg, app_dir_name, file_name });
    if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, ".config", app_dir_name, file_name });
    return null;
}

/// `configPathWith` over an environment map.
pub fn configPathFrom(allocator: Allocator, environ: *const Environ.Map) ?[]u8 {
    return configPathWith(allocator, .{
        .app_data = environ.get("APPDATA"),
        .home = environ.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_config_home = environ.get("XDG_CONFIG_HOME"),
    });
}

/// The process environment as library code can reach it (the PEB on Windows,
/// libc's `environ` when linked, otherwise empty) as a map. Caller deinits.
pub fn readEnviron(allocator: Allocator) error{OutOfMemory}!Environ.Map {
    const block: Environ = if (is_windows) .{ .block = .global } else if (builtin.link_libc) blk: {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        break :blk .{ .block = .{ .slice = slice } };
    } else .empty;
    return block.createMap(allocator) catch error.OutOfMemory;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn join(allocator: Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}

/// Read the file at `path`: null when there is none (signing is not set up).
pub fn load(allocator: Allocator, io: std.Io, path: []const u8) !?std.json.Parsed(Config) {
    const text = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |other| return other,
    };
    defer allocator.free(text);
    return try parse(allocator, text);
}

/// Merge `patch` into the file at `path` (created with its folder when
/// absent) and write it back whole. The person's door: `zigame signing set`,
/// and the `set_signing` op, which is never an MCP tool.
pub fn saveAt(allocator: Allocator, io: std.Io, path: []const u8, patch: []const u8, problem: ?*Problem) !void {
    return saveAtForProject(allocator, io, path, patch, null, problem);
}

/// `saveAt`, also refusing a `.pfx` inside `project_root` (when a project is open).
pub fn saveAtForProject(allocator: Allocator, io: std.Io, path: []const u8, patch: []const u8, project_root: ?[]const u8, problem: ?*Problem) !void {
    // Two changes at once each keep what the other one set.
    var turn: whole_file.Turn = try .take(io, path);
    defer turn.end(io);
    const current = try whole_file.read(allocator, io, path, max_file_bytes);
    defer if (current) |text| allocator.free(text);
    const next = try applyPatch(allocator, current, patch, problem);
    defer allocator.free(next);
    if (project_root) |root| {
        var parsed = try parse(allocator, next);
        defer parsed.deinit();
        if (parsed.value.windows) |windows| {
            if (windows.pfx.len > 0 and try pfxInsideProject(allocator, io, root, windows.pfx)) {
                if (problem) |slot| slot.* = .{
                    .field = "windows.pfx",
                    .message = "the certificate file is inside the project, so building would copy it into the game: keep it outside any project folder",
                };
                return error.InvalidSigning;
            }
        }
    }
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try whole_file.replace(io, path, next, .{ .in_place = true });
}

// ─── The tools ───────────────────────────────────────────────────────────────

/// A tool this machine would run: the path the person set, else the first
/// `name` on `PATH`, else (signtool only) the newest Windows SDK's. Null when
/// none is there. Caller frees.
pub fn findTool(allocator: Allocator, io: std.Io, configured: []const u8, name: []const u8, environ: *const Environ.Map) !?[]u8 {
    if (configured.len > 0) {
        return if (std.fs.path.isAbsolute(configured) and isFile(io, configured)) try allocator.dupe(u8, configured) else null;
    }
    const executable = if (is_windows) try std.fmt.allocPrint(allocator, "{s}.exe", .{name}) else try allocator.dupe(u8, name);
    defer allocator.free(executable);
    if (environ.get("PATH") orelse environ.get("Path")) |path_value| {
        if (try findOnPath(allocator, io, executable, path_value)) |found| return found;
    }
    if (is_windows and std.mem.eql(u8, name, "signtool")) {
        if (environ.get("ProgramFiles(x86)")) |program_files| return findInWindowsKits(allocator, io, program_files);
    }
    return null;
}

/// The first `dir/name` along a `PATH` value that is a file. Caller frees.
pub fn findOnPath(allocator: Allocator, io: std.Io, name: []const u8, path_value: []const u8) !?[]u8 {
    const separator: u8 = if (is_windows) ';' else ':';
    var dirs = std.mem.tokenizeScalar(u8, path_value, separator);
    while (dirs.next()) |raw| {
        const dir = std.mem.trim(u8, raw, " \"");
        // A relative entry (`.`) is the CHILD's folder — a cloned project:
        // only absolute folders are searched (util/program_path.zig's rule).
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir, name });
        if (isFile(io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

/// `<Program Files (x86)>\Windows Kits\10\bin\<newest 10.x>\<arch>\signtool.exe`,
/// where the Windows SDK's "Signing Tools for Desktop Apps" put it. Caller frees.
pub fn findInWindowsKits(allocator: Allocator, io: std.Io, program_files_x86: []const u8) !?[]u8 {
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86 => "x86",
        else => "x64",
    };
    const bin = try std.fs.path.join(allocator, &.{ program_files_x86, "Windows Kits", "10", "bin" });
    defer allocator.free(bin);
    var dir = Dir.cwd().openDir(io, bin, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var best: ?[]u8 = null;
    var best_version: [4]u32 = @splat(0);
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "10.")) continue;
        const version = parseVersion(entry.name) orelse continue;
        if (best != null and !versionLess(best_version, version)) continue;
        const candidate = try std.fs.path.join(allocator, &.{ bin, entry.name, arch, "signtool.exe" });
        if (!isFile(io, candidate)) {
            allocator.free(candidate);
            continue;
        }
        if (best) |old| allocator.free(old);
        best = candidate;
        best_version = version;
    }
    return best;
}

fn parseVersion(text: []const u8) ?[4]u32 {
    var parts: [4]u32 = @splat(0);
    var fields = std.mem.splitScalar(u8, text, '.');
    for (&parts) |*part| {
        const field = fields.next() orelse break;
        part.* = std.fmt.parseInt(u32, field, 10) catch return null;
    }
    return parts;
}

fn versionLess(left: [4]u32, right: [4]u32) bool {
    for (left, right) |a, b| {
        if (a != b) return a < b;
    }
    return false;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// Whether `path` is a Windows PE executable (what `signtool` signs).
pub fn isPe(io: std.Io, path: []const u8) bool {
    const file = Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var head: [0x40]u8 = undefined;
    if ((file.readPositionalAll(io, &head, 0) catch return false) != head.len) return false;
    if (head[0] != 'M' or head[1] != 'Z') return false;
    var signature: [4]u8 = undefined;
    const at = std.mem.readInt(u32, head[0x3C..0x40], .little);
    if ((file.readPositionalAll(io, &signature, at) catch return false) != signature.len) return false;
    return std.mem.eql(u8, &signature, "PE\x00\x00");
}

// ─── Signing what a build made ───────────────────────────────────────────────

/// Where a build reads the person's configuration from.
pub const Source = union(enum) {
    /// Sign nothing and say nothing: the library default, and every test
    /// that is not about signing.
    none,
    /// The person's own file in the per-user config directory.
    user,
    /// The file at this path (a test's, or a Session pointed elsewhere).
    file: []const u8,
};

/// What a build is told about signing.
pub const Setup = struct {
    source: Source = .none,
    /// The environment tools, `PATH` and the `.pfx` password are read from;
    /// null is the process's own.
    environ: ?*const Environ.Map = null,
};

/// What happened to one artefact.
pub const Outcome = enum {
    /// Signed (Windows), or signed without notarising (macOS).
    signed,
    /// Signed, notarised and stapled (macOS).
    notarized,
    /// Not signed, and the note says why — unconfigured, or not possible here.
    unsigned,
};

/// One line of the build's signing report.
pub const Entry = struct {
    path: []u8,
    outcome: Outcome,
    note: []u8,
};

/// Every artefact signing looked at, in order.
pub const Report = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Report, allocator: Allocator) void {
        for (self.entries.items) |entry| {
            allocator.free(entry.path);
            allocator.free(entry.note);
        }
        self.entries.deinit(allocator);
        self.* = undefined;
    }
};

/// Signs the artefacts of one build with the person's configuration, and
/// keeps the report. A failure is `error.SigningFailed` with `failure` set.
pub const Signer = struct {
    allocator: Allocator,
    io: std.Io,
    /// Null for `Source.none`: nothing is signed and nothing reported.
    config_path: ?[]u8 = null,
    loaded: ?std.json.Parsed(Config) = null,
    environ: Environ.Map,
    /// The project being built: a `.pfx` inside it would be copied into the
    /// game, so it is refused.
    project_root: ?[]const u8 = null,
    report: Report = .{},
    /// What went wrong, in the tool's own words when a tool said it (owned).
    failure: ?[]u8 = null,
    /// Notarise a signed `.app` when a notary profile is set. The Test
    /// (`signing_check.zig`) turns it off: it signs a scratch app, and
    /// uploading that to Apple would take minutes and prove nothing more.
    notarize: bool = true,

    /// Read the configuration `setup` names. A file that is there and broken
    /// is `error.SigningFailed` (the build cannot honour what the person set
    /// up); an absent one is simply "not set up".
    pub fn init(allocator: Allocator, io: std.Io, setup: Setup, project_root: ?[]const u8) !Signer {
        var environ: Environ.Map = if (setup.source == .none)
            Environ.Map.init(allocator)
        else if (setup.environ) |given| blk: {
            var copy = Environ.Map.init(allocator);
            errdefer copy.deinit();
            try copy.putAll(given);
            break :blk copy;
        } else try readEnviron(allocator);
        errdefer environ.deinit();
        var signer = Signer{ .allocator = allocator, .io = io, .environ = environ, .project_root = project_root };
        const path: ?[]u8 = switch (setup.source) {
            .none => null,
            .user => configPathFrom(allocator, &signer.environ),
            .file => |given| try allocator.dupe(u8, given),
        };
        signer.config_path = path;
        if (path) |config_path| {
            signer.loaded = load(allocator, io, config_path) catch |err| {
                signer.failure = try std.fmt.allocPrint(allocator, "the signing setup in {s} cannot be used ({s}): {s}", .{
                    config_path,
                    @errorName(err),
                    describeLoadError(err),
                });
                return signer;
            };
            if (signer.loaded) |*parsed| {
                if (project_root) |root| {
                    if (parsed.value.windows) |windows| {
                        if (windows.pfx.len > 0 and (try pfxInsideProject(allocator, io, root, windows.pfx))) {
                            signer.failure = try std.fmt.allocPrint(allocator, "the certificate {s} is inside the project being built, so it would be copied into the game: move it out and update windows.pfx", .{windows.pfx});
                        }
                    }
                }
            }
        }
        return signer;
    }

    pub fn deinit(self: *Signer) void {
        if (self.loaded) |*parsed| parsed.deinit();
        if (self.config_path) |path| self.allocator.free(path);
        if (self.failure) |message| self.allocator.free(message);
        self.report.deinit(self.allocator);
        self.environ.deinit();
        self.* = undefined;
    }

    /// Whether this build looks at signing at all (`Source.none` does not).
    pub fn active(self: *const Signer) bool {
        return self.config_path != null;
    }

    /// Fails with the load error `init` kept, if any.
    pub fn ready(self: *Signer) !void {
        if (self.failure != null) return Error.SigningFailed;
    }

    /// Hand the report over (the Signer keeps an empty one).
    pub fn takeReport(self: *Signer) Report {
        const report = self.report;
        self.report = .{};
        return report;
    }

    /// Hand the failure message over.
    pub fn takeFailure(self: *Signer) ?[]u8 {
        const message = self.failure;
        self.failure = null;
        return message;
    }

    fn config(self: *const Signer) ?*const Config {
        return if (self.loaded) |*parsed| &parsed.value else null;
    }

    /// Sign a Windows executable in place with `signtool`: `display_name` is
    /// what Windows shows as the program's name (`/d`). A file that is not a
    /// PE is not Windows's to sign, and is passed over without a line.
    pub fn signWindows(self: *Signer, path: []const u8, display_name: []const u8) !void {
        if (!self.active()) return;
        try self.ready();
        if (!isPe(self.io, path)) return;
        const windows = (if (self.config()) |found| found.windows else null) orelse
            return self.note(path, .unsigned, "not signed: no Windows signing is set up on this machine (`zigame signing set`); SmartScreen warns players about an unsigned program", .{});

        const tool = (try findTool(self.allocator, self.io, windows.signtool, "signtool", &self.environ)) orelse {
            if (!is_windows and windows.signtool.len == 0) {
                return self.note(path, .unsigned, "not signed: signtool runs on Windows only; build on Windows to sign this executable", .{});
            }
            if (windows.signtool.len > 0) return self.fail("windows.signtool names {s}, which is not there", .{windows.signtool});
            return self.fail("signtool.exe was not found on PATH or in a Windows SDK: install the Windows SDK's signing tools, or set windows.signtool", .{});
        };
        defer self.allocator.free(tool);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ tool, "sign", "/fd", "SHA256" });
        var thumbprint_buffer: [thumbprint_len]u8 = undefined;
        var password: []const u8 = "";
        if (windows.thumbprint.len > 0) {
            try argv.appendSlice(self.allocator, &.{ "/sha1", compactThumbprint(&thumbprint_buffer, windows.thumbprint) });
        } else {
            if (self.project_root) |root| {
                if (containsPath(root, windows.pfx)) return self.fail("the certificate {s} is inside the project being built, so it would be copied into the game: move it out and update windows.pfx", .{windows.pfx});
            }
            if (!isFile(self.io, windows.pfx)) return self.fail("windows.pfx names {s}, which is not there", .{windows.pfx});
            password = self.environ.get(windows.pfx_password_env) orelse "";
            if (password.len == 0) return self.fail("the environment variable {s} (windows.pfx_password_env) is not set: set it to the .pfx password before building", .{windows.pfx_password_env});
            try argv.appendSlice(self.allocator, &.{ "/f", windows.pfx, "/p", password });
        }
        if (windows.timestamp_url.len > 0) try argv.appendSlice(self.allocator, &.{ "/tr", windows.timestamp_url, "/td", "SHA256" });
        try argv.appendSlice(self.allocator, &.{ "/d", display_name, path });

        try self.runTool("signtool", argv.items, path, password);
        if (windows.thumbprint.len > 0) {
            const compact = compactThumbprint(&thumbprint_buffer, windows.thumbprint);
            return self.note(path, .signed, "signed with signtool (certificate {s}... in your store){s}", .{ compact[0..8], timestampNote(windows.timestamp_url) });
        }
        return self.note(path, .signed, "signed with signtool (the certificate in {s}){s}", .{ windows.pfx, timestampNote(windows.timestamp_url) });
    }

    /// A Mac game's launcher, when the signature it was copied with does not hold for the copy:
    /// the program in zigame.app is sealed to that app's `Info.plist`, and macOS kills it
    /// anywhere else. Before a payload is appended, which `codesign` refuses.
    pub fn signMacLauncher(self: *Signer, path: []const u8) !void {
        if (!is_macos or !self.active()) return;
        if (try runtimes.formatOfFile(self.io, path) != .mach_o) return;
        const codesign = (try findTool(self.allocator, self.io, "", "codesign", &self.environ)) orelse return;
        defer self.allocator.free(codesign);
        if (self.runTool("codesign", &.{ codesign, "--verify", "--strict", path }, path, "")) |_| return else |err| {
            if (err != error.SigningFailed) return err;
            if (self.takeFailure()) |words| self.allocator.free(words);
        }
        try self.runTool("codesign", &.{ codesign, "--force", "--sign", "-", "--timestamp=none", path }, path, "");
    }

    /// No Developer ID is set up. The launcher in the `.app` is a copy of zigame, and a
    /// downloaded zigame is signed as itself: macOS refuses to start that inside another
    /// app. An ad-hoc signature of the app's own runs on the Mac that made it; off a Mac,
    /// `make_dmg.sh` gives it one.
    fn signForThisMac(self: *Signer, app_path: []const u8) !void {
        const why = "no macOS signing is set up on this machine (`zigame signing set`); Gatekeeper blocks a downloaded app that is not signed and notarised";
        if (is_macos) {
            if (try findTool(self.allocator, self.io, "", "codesign", &self.environ)) |codesign| {
                defer self.allocator.free(codesign);
                try self.runTool("codesign", &.{ codesign, "--force", "--deep", "--sign", "-", "--timestamp=none", app_path }, app_path, "");
                return self.note(app_path, .unsigned, "signed for this Mac only: " ++ why, .{});
            }
        }
        return self.note(app_path, .unsigned, "not signed: " ++ why, .{});
    }

    /// Sign a macOS `.app` with `codesign`, then notarise and staple it when a
    /// notary profile is set. `codesign` exists only on a Mac; elsewhere this
    /// is a line in the report.
    pub fn signMacApp(self: *Signer, app_path: []const u8) !void {
        if (!self.active()) return;
        try self.ready();
        const macos = (if (self.config()) |found| found.macos else null) orelse
            return self.signForThisMac(app_path);

        const codesign = (try findTool(self.allocator, self.io, macos.codesign, "codesign", &self.environ)) orelse {
            if (!is_macos and macos.codesign.len == 0) {
                return self.note(app_path, .unsigned, "not signed: codesign runs on macOS only; build the .app on a Mac to sign and notarise it", .{});
            }
            return self.fail("codesign was not found: install Xcode's command line tools (xcode-select --install), or set macos.codesign", .{});
        };
        defer self.allocator.free(codesign);
        const permission = if (try self.signLibraries(codesign, macos.identity, app_path)) try self.libraryPermission(app_path) else null;
        defer if (permission) |path| {
            Dir.cwd().deleteFile(self.io, path) catch {};
            self.allocator.free(path);
        };
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{ codesign, "--force", "--options", "runtime", "--timestamp" });
        if (permission) |path| try argv.appendSlice(self.allocator, &.{ "--entitlements", path });
        try argv.appendSlice(self.allocator, &.{ "--sign", macos.identity, app_path });
        try self.runTool("codesign", argv.items, app_path, "");

        if (macos.notary_profile.len == 0) {
            return self.note(app_path, .signed, "signed as {s}, not notarised: Gatekeeper still blocks it when downloaded (set macos.notary_profile)", .{macos.identity});
        }
        if (!self.notarize) return self.note(app_path, .signed, "signed as {s} (not sent for notarisation)", .{macos.identity});
        const xcrun = (try findTool(self.allocator, self.io, macos.xcrun, "xcrun", &self.environ)) orelse
            return self.fail("xcrun was not found: install Xcode's command line tools (xcode-select --install), or set macos.xcrun", .{});
        defer self.allocator.free(xcrun);
        const ditto = (try findTool(self.allocator, self.io, macos.ditto, "ditto", &self.environ)) orelse
            return self.fail("ditto was not found (it ships with macOS), or set macos.ditto", .{});
        defer self.allocator.free(ditto);

        // notarytool takes a zip, not a folder; the zip is only the upload.
        const zip = try std.fmt.allocPrint(self.allocator, "{s}-notarize.zip", .{std.mem.trimEnd(u8, app_path, "/\\")});
        defer self.allocator.free(zip);
        defer Dir.cwd().deleteFile(self.io, zip) catch {};
        try self.runTool("ditto", &.{ ditto, "-c", "-k", "--keepParent", app_path, zip }, app_path, "");
        var submit: std.ArrayList([]const u8) = .empty;
        defer submit.deinit(self.allocator);
        try submit.appendSlice(self.allocator, &.{ xcrun, "notarytool", "submit", zip, "--keychain-profile", macos.notary_profile });
        if (macos.notary_keychain.len > 0) try submit.appendSlice(self.allocator, &.{ "--keychain", macos.notary_keychain });
        try submit.append(self.allocator, "--wait");
        const submitted = try self.runToolOutput("notarytool", submit.items, app_path);
        defer self.allocator.free(submitted);
        if (!containsIgnoreCase(submitted, "status: accepted")) {
            return self.fail("Apple did not accept {s} for notarisation:\n{s}\n(`xcrun notarytool log <id> --keychain-profile {s}` shows why)", .{ std.fs.path.basename(app_path), std.mem.trim(u8, submitted, " \r\n"), macos.notary_profile });
        }
        try self.runTool("stapler", &.{ xcrun, "stapler", "staple", app_path }, app_path, "");
        return self.note(app_path, .notarized, "signed as {s}, notarised and stapled: it opens on any Mac without a warning", .{macos.identity});
    }

    /// The hardened runtime, which notarising asks for, loads only libraries that Apple or
    /// the same team signed, and an app can carry one with somebody else's signature. So an
    /// app with a library in it gets the permission the zigame it is a copy of has
    /// (`tools/mac/zigame.entitlements`), in a file beside it for as long as `codesign`
    /// reads it; any other app gets none.
    fn libraryPermission(self: *Signer, app_path: []const u8) ![]u8 {
        const path = try std.fmt.allocPrint(self.allocator, "{s}-entitlements.plist", .{std.mem.trimEnd(u8, app_path, "/\\")});
        errdefer self.allocator.free(path);
        try Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = library_permission });
        return path;
    }

    /// Signs the libraries in the app, before the app's own signature seals them: Apple's
    /// notary wants a developer's on each, and Zig signs a game's native code ad hoc. One
    /// that has a team's signature (a store's runtime) keeps it. Whether there is any.
    fn signLibraries(self: *Signer, codesign: []const u8, identity: []const u8, app_path: []const u8) !bool {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const resources = try std.fs.path.join(arena, &.{ app_path, "Contents", "Resources" });
        var dir = Dir.cwd().openDir(self.io, resources, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |other| return other,
        };
        defer dir.close(self.io);
        // All of them first: `codesign` writes into the folders that are walked.
        var libraries: std.ArrayList([]const u8) = .empty;
        var walker = try dir.walk(arena);
        defer folder_walk.end(&walker, self.io);
        while (try walker.next(self.io)) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".dylib")) continue;
            try libraries.append(arena, try std.fs.path.join(arena, &.{ resources, entry.path }));
        }
        for (libraries.items) |library| {
            if (try self.hasTeam(codesign, library)) continue;
            try self.runTool("codesign", &.{ codesign, "--force", "--options", "runtime", "--timestamp", "--sign", identity, library }, library, "");
        }
        return libraries.items.len > 0;
    }

    /// Whether a developer's team signed `path`; `codesign` fails on a file nobody signed.
    fn hasTeam(self: *Signer, codesign: []const u8, path: []const u8) !bool {
        const said = self.runToolOutput("codesign", &.{ codesign, "-dv", "--verbose=2", path }, path) catch |err| {
            if (err != error.SigningFailed) return err;
            if (self.takeFailure()) |words| self.allocator.free(words);
            return false;
        };
        defer self.allocator.free(said);
        return update_engine.teamIdentifier(said).len > 0;
    }

    fn note(self: *Signer, path: []const u8, outcome: Outcome, comptime format: []const u8, args: anytype) !void {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const text = try std.fmt.allocPrint(self.allocator, format, args);
        errdefer self.allocator.free(text);
        try self.report.entries.append(self.allocator, .{ .path = owned_path, .outcome = outcome, .note = text });
        log.info("{s}: {s}", .{ std.fs.path.basename(path), text });
    }

    fn fail(self: *Signer, comptime format: []const u8, args: anytype) error{ SigningFailed, OutOfMemory } {
        if (self.failure) |old| self.allocator.free(old);
        self.failure = try std.fmt.allocPrint(self.allocator, format, args);
        return error.SigningFailed;
    }

    /// Run a tool; anything but exit 0 fails signing with its own output. A
    /// `secret` (the `.pfx` password) is blanked out of what is reported.
    fn runTool(self: *Signer, name: []const u8, argv: []const []const u8, target: []const u8, secret: []const u8) !void {
        const output = try self.runToolOutputSecret(name, argv, target, secret);
        self.allocator.free(output);
    }

    fn runToolOutput(self: *Signer, name: []const u8, argv: []const []const u8, target: []const u8) ![]u8 {
        return self.runToolOutputSecret(name, argv, target, "");
    }

    /// Run a tool and answer its stdout + stderr (caller frees).
    fn runToolOutputSecret(self: *Signer, name: []const u8, argv: []const []const u8, target: []const u8, secret: []const u8) ![]u8 {
        const result = child_run.runUnheld(self.allocator, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(max_output),
            .stderr_limit = .limited(max_output),
        }) catch |err| return self.fail("{s} could not be started for {s} ({s})", .{ name, std.fs.path.basename(target), @errorName(err) });
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        const output = try std.mem.concat(self.allocator, u8, &.{ result.stdout, result.stderr });
        errdefer self.allocator.free(output);
        const code: ?u8 = switch (result.term) {
            .exited => |exit_code| exit_code,
            else => null,
        };
        if (code == null or code.? != 0) {
            const words = try redact(self.allocator, std.mem.trim(u8, output, " \r\n"), secret);
            defer self.allocator.free(words);
            const command = try describeCommand(self.allocator, argv, secret);
            defer self.allocator.free(command);
            if (code) |exit_code| {
                return self.fail("{s} could not sign {s} (exit {d}):\n{s}\ncommand: {s}", .{ name, std.fs.path.basename(target), exit_code, words, command });
            }
            return self.fail("{s} could not sign {s} (it stopped abnormally):\n{s}\ncommand: {s}", .{ name, std.fs.path.basename(target), words, command });
        }
        return output;
    }
};

/// ", timestamped by <url>" or a warning when there is no timestamp.
fn timestampNote(url: []const u8) []const u8 {
    return if (url.len > 0) ", timestamped" else ", NOT timestamped: the signature stops being valid when the certificate expires";
}

/// `text` with every occurrence of `secret` replaced. Caller frees.
fn redact(allocator: Allocator, text: []const u8, secret: []const u8) ![]u8 {
    if (secret.len == 0) return allocator.dupe(u8, text);
    return std.mem.replaceOwned(u8, allocator, text, secret, "********");
}

/// A command line to quote in a failure, the secret blanked. Caller frees.
fn describeCommand(allocator: Allocator, argv: []const []const u8, secret: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (argv, 0..) |arg, index| {
        if (index > 0) try out.writer.writeByte(' ');
        const shown: []const u8 = if (secret.len > 0 and std.mem.eql(u8, arg, secret)) "********" else if (index == 0) std.fs.path.basename(arg) else arg;
        if (std.mem.indexOfScalar(u8, shown, ' ') != null) {
            try out.writer.print("\"{s}\"", .{shown});
        } else {
            try out.writer.writeAll(shown);
        }
    }
    return out.toOwnedSlice();
}

/// True when `pfx` resolves inside `project_root` (normalizing `/`, `\`, `.`,
/// `..`, and symlinks when the file or folder exists).
pub fn pfxInsideProject(allocator: Allocator, io: std.Io, project_root: []const u8, pfx: []const u8) error{OutOfMemory}!bool {
    const clean_root = try std.fs.path.resolvePosix(allocator, &.{project_root});
    defer allocator.free(clean_root);
    const slashed_pfx = try allocator.dupe(u8, pfx);
    defer allocator.free(slashed_pfx);
    std.mem.replaceScalar(u8, slashed_pfx, '\\', '/');
    const slashed_root = try allocator.dupe(u8, project_root);
    defer allocator.free(slashed_root);
    std.mem.replaceScalar(u8, slashed_root, '\\', '/');
    const norm_root = try std.fs.path.resolvePosix(allocator, &.{slashed_root});
    defer allocator.free(norm_root);
    const norm_pfx = try std.fs.path.resolvePosix(allocator, &.{slashed_pfx});
    defer allocator.free(norm_pfx);
    if (containsPath(norm_root, norm_pfx)) return true;
    if (comptime builtin.os.tag != .wasi) {
        const real_root = Dir.cwd().realPathFileAlloc(io, project_root, allocator) catch null;
        defer if (real_root) |owned| allocator.free(owned);
        const real_pfx = Dir.cwd().realPathFileAlloc(io, pfx, allocator) catch null;
        defer if (real_pfx) |owned| allocator.free(owned);
        if (real_root != null and real_pfx != null and containsPath(real_root.?, real_pfx.?)) return true;
    }
    return false;
}

/// True when `root` is `inner` or contains it (separator-agnostic, case-insensitive on Windows).
fn containsPath(root: []const u8, inner: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (inner.len < trimmed.len) return false;
    for (trimmed, inner[0..trimmed.len]) |left, right| {
        const left_sep = left == '/' or left == '\\';
        const right_sep = right == '/' or right == '\\';
        if (left_sep and right_sep) continue;
        const same = if (is_windows) std.ascii.toLower(left) == std.ascii.toLower(right) else left == right;
        if (!same) return false;
    }
    if (inner.len == trimmed.len) return true;
    return inner[trimmed.len] == '/' or inner[trimmed.len] == '\\';
}

/// A sentence for each way `load` refuses a file.
pub fn describeLoadError(err: anyerror) []const u8 {
    return switch (err) {
        error.NotASigningFile => "it is not a zigame signing file (it needs \"zigame_signing\": 1 and only the windows and macos objects)",
        error.PasswordInFile => "it holds a password; passwords never go in this file — name an environment variable in windows.pfx_password_env instead",
        error.InvalidSigning => "one of its fields breaks a rule; `zigame signing set` names which",
        else => "it could not be read",
    };
}

// ─── What the person — and the agent — may read ──────────────────────────────

/// One platform's signing, as the `/publish` sheet and `get_signing` show it.
/// Never a secret: a `.pfx` password is only ever "set" or "not set".
pub const PlatformStatus = struct {
    configured: bool = false,
    /// "certificate store" / "pfx file" (Windows), "Developer ID" (macOS).
    method: []const u8 = "",
    /// The thumbprint, the `.pfx` path or the identity the person named.
    certificate: []const u8 = "",
    /// Windows with a `.pfx`: the variable, and whether it is set right now.
    password_env: []const u8 = "",
    password_set: bool = false,
    /// macOS: notarised as well as signed.
    notarize: bool = false,
    /// macOS: the notarytool keychain profile's name, and the keychain it is
    /// in ("" is the login keychain). Names, never credentials.
    notary_profile: []const u8 = "",
    notary_keychain: []const u8 = "",
    /// Windows: the timestamp server.
    timestamp_url: []const u8 = "",
    /// The tool that would run, or "" when none was found.
    tool: []const u8 = "",
    /// Whether a build on this machine would sign for this platform now.
    ready: bool = false,
    /// Why not, when it would not ("" when ready or not configured).
    problem: []const u8 = "",
};

/// Everything `get_signing` answers. Strings are owned by `arena`.
pub const Status = struct {
    /// Where the person's file is (or would be).
    config_path: []const u8 = "",
    /// "missing" (not set up), "ok", or "invalid" (`problem` says why).
    file: []const u8 = "missing",
    problem: []const u8 = "",
    windows: PlatformStatus = .{},
    macos: PlatformStatus = .{},
    /// What players meet on each platform, and what signing costs.
    explained: []const Reality = &reality.all,
};

/// Read the status of `setup`'s configuration, allocating from `arena`.
pub fn readStatus(arena: Allocator, io: std.Io, setup: Setup) !Status {
    var environ: Environ.Map = if (setup.environ) |given| blk: {
        var copy = Environ.Map.init(arena);
        try copy.putAll(given);
        break :blk copy;
    } else try readEnviron(arena);
    const path: ?[]const u8 = switch (setup.source) {
        .none => null,
        .user => configPathFrom(arena, &environ),
        .file => |given| given,
    };
    var status = Status{ .config_path = path orelse "" };
    const config_path = path orelse return status;
    var loaded = load(arena, io, config_path) catch |err| {
        status.file = "invalid";
        status.problem = describeLoadError(err);
        return status;
    } orelse return status;
    defer loaded.deinit();
    status.file = "ok";
    const config = loaded.value;

    if (config.windows) |windows| {
        var platform = PlatformStatus{ .configured = true, .timestamp_url = try arena.dupe(u8, windows.timestamp_url) };
        if (windows.thumbprint.len > 0) {
            platform.method = "certificate store";
            platform.certificate = try arena.dupe(u8, windows.thumbprint);
        } else {
            platform.method = "pfx file";
            platform.certificate = try arena.dupe(u8, windows.pfx);
            platform.password_env = try arena.dupe(u8, windows.pfx_password_env);
            const password: []const u8 = environ.get(windows.pfx_password_env) orelse "";
            platform.password_set = password.len > 0;
        }
        const tool = try findTool(arena, io, windows.signtool, "signtool", &environ);
        platform.tool = tool orelse "";
        platform.problem = if (tool == null)
            (if (is_windows or windows.signtool.len > 0) "signtool.exe was not found: install the Windows SDK's signing tools, or set windows.signtool" else "signtool runs on Windows only")
        else if (windows.pfx.len > 0 and !isFile(io, windows.pfx))
            "the .pfx file is not there"
        else if (windows.pfx.len > 0 and !platform.password_set)
            "the password variable is not set in this environment"
        else
            "";
        platform.ready = platform.problem.len == 0;
        status.windows = platform;
    }
    if (config.macos) |macos| {
        var platform = PlatformStatus{
            .configured = true,
            .method = "Developer ID",
            .certificate = try arena.dupe(u8, macos.identity),
            .notarize = macos.notary_profile.len > 0,
            .notary_profile = try arena.dupe(u8, macos.notary_profile),
            .notary_keychain = try arena.dupe(u8, macos.notary_keychain),
        };
        const tool = try findTool(arena, io, macos.codesign, "codesign", &environ);
        platform.tool = tool orelse "";
        platform.problem = if (tool == null)
            (if (is_macos or macos.codesign.len > 0) "codesign was not found: install Xcode's command line tools" else "codesign runs on macOS only")
        else
            "";
        platform.ready = platform.problem.len == 0;
        status.macos = platform;
    }
    return status;
}

/// `readStatus` as the JSON `get_signing` answers. Caller frees.
pub fn statusJson(allocator: Allocator, io: std.Io, setup: Setup) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const status = try readStatus(arena_state.allocator(), io, setup);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(status, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// ─── What players meet, explained ────────────────────────────────────────────

/// A titled paragraph the `/publish` sheet shows as it is.
pub const Reality = struct {
    title: []const u8,
    body: []const u8,
};

/// What an unsigned build meets on each platform, and what signing costs — the
/// one place this text lives (the `/publish` sheet and `get_signing` show it;
/// docs/PACKAGING.md → "Signing and what players see" is the long form). No
/// prices: they change; the shape of the cost does not.
pub const reality = struct {
    // Outside: https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation, checked 2026-12-22
    // Outside: https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions, checked 2026-12-22
    pub const windows: Reality = .{
        .title = "Windows: SmartScreen",
        .body = "The first time someone runs a downloaded program Windows has not seen before, SmartScreen shows \"Windows protected your PC\". They click More info, then Run anyway. Unsigned, it names an unknown publisher, and every new version starts again from nothing; signed, it names you, and the warning stops once enough players have run programs signed with your certificate (SmartScreen calls this reputation). Since 2024 no kind of certificate skips that wait, extended validation (EV) included. Where Smart App Control is on, as on some Windows 11 PCs, an unsigned program that Microsoft does not know is refused outright, with no Run anyway; one with a valid signature runs.",
    };
    // Outside: https://support.apple.com/en-us/102445, checked 2026-12-22
    pub const macos: Reality = .{
        .title = "macOS: Gatekeeper",
        .body = "A downloaded app that is not signed with a Developer ID and notarised by Apple does not open: macOS says it cannot check it for malicious software. The player can still open it once: on macOS 14 and earlier, Control-click the app and choose Open; on macOS 15 and later, try to open it, then go to System Settings > Privacy & Security and click Open Anyway. In Terminal, xattr -d com.apple.quarantine on the app does the same. Signed and notarised, it opens like any other app.",
    };
    // Outside: https://developer.apple.com/programs/, checked 2026-12-22
    pub const costs: Reality = .{
        .title = "What signing costs",
        .body = "Windows: a code-signing certificate from a certificate authority is a yearly fee and days to weeks of identity checks (an individual shows ID; a company shows its registration). Its private key must live on a hardware token or in a cloud signing service, so it arrives as a USB key or an account, not a file to copy. macOS: the Apple Developer Program is a yearly fee and needs an Apple Account with two-factor authentication (an organisation also needs a D-U-N-S number); notarising each build is free and usually takes minutes. zigame never holds either: the certificate stays in your store or keychain.",
    };
    pub const all = [_]Reality{ windows, macos, costs };
};
