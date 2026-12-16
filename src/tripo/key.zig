//! **The person's Tripo key, kept per user** (D44 → 1, within D37): the API
//! key lives in the per-user config directory beside `signing.json` —
//! `%APPDATA%\zigame\tripo.json`, `$XDG_CONFIG_HOME/zigame/tripo.json` or
//! `~/.config/zigame/tripo.json` — never in a project and never in anything a
//! commit carries:
//!
//! ```json
//! { "zigame_tripo": 1, "api_key": "tsk_…" }
//! ```
//!
//! It is never printed and never logged: the status says set or not set,
//! nothing of the value. The person sets and clears it (`zigame tripo key
//! set|clear`, which reads the key from standard input so it never stands in
//! a shell's history, or Settings → General → Tripo account…,
//! `editor/tripo_settings_page.zig`, whose field shows a dot per character);
//! no MCP tool reads or writes it, and the agent never sees it. On POSIX the
//! file is its user's alone (mode 0600).
//!
//! A test never touches the person's own file: `Session.tripo_host.key_file`
//! names a file in the test's sandbox, and in a test build an unset one is no
//! key at all (`tripo_ops.keyPath`).
const std = @import("std");
const builtin = @import("builtin");
const signing = @import("../package/signing.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The file, in the per-user config directory, beside `signing.json`.
pub const file_name = "tripo.json";

/// Value of `zigame_tripo`; a file without it is not one of ours.
pub const format_version: u32 = 1;

/// Larger than any key file this writes, by far.
pub const max_file_bytes: usize = 4096;

/// Longer than any Tripo key (`tsk_` and some 60 characters).
pub const max_key_len: usize = 256;

/// The file's mode on POSIX: the person's alone.
const private_file: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

/// `<config dir>/zigame/tripo.json`, or null when the environment names no
/// home at all. Caller frees.
pub fn pathWith(allocator: Allocator, env: signing.LocationEnv) ?[]u8 {
    const beside = signing.configPathWith(allocator, env) orelse return null;
    defer allocator.free(beside);
    const dir = std.fs.path.dirname(beside) orelse return null;
    return std.fs.path.join(allocator, &.{ dir, file_name }) catch null;
}

/// The person's own file, from this process's environment: the one the
/// editor's Settings links (D44 → 1). Null when the environment names no home
/// at all, and always in a test build — a test names its sandbox's file
/// (`Session.tripo_host.key_file`), never the person's. Caller frees.
pub fn defaultPath(allocator: Allocator) ?[]u8 {
    if (builtin.is_test) return null;
    var environ = signing.readEnviron(allocator) catch return null;
    defer environ.deinit();
    return pathFrom(allocator, &environ);
}

/// `pathWith` over an environment map.
pub fn pathFrom(allocator: Allocator, environ: *const std.process.Environ.Map) ?[]u8 {
    const beside = signing.configPathFrom(allocator, environ) orelse return null;
    defer allocator.free(beside);
    const dir = std.fs.path.dirname(beside) orelse return null;
    return std.fs.path.join(allocator, &.{ dir, file_name }) catch null;
}

pub const KeyError = error{
    /// Nothing but white space.
    Empty,
    /// A space, a control character or a non-ASCII byte inside it: a key is
    /// one printable word, so this is a paste of something else.
    BadCharacter,
    TooLong,
};

/// The key in `text`, trimmed of the white space and line ending a paste or
/// a pipe brings, or why it cannot be one.
pub fn clean(text: []const u8) KeyError![]const u8 {
    const key = std.mem.trim(u8, text, " \t\r\n");
    if (key.len == 0) return KeyError.Empty;
    if (key.len > max_key_len) return KeyError.TooLong;
    for (key) |byte| {
        if (byte <= ' ' or byte >= 0x7f) return KeyError.BadCharacter;
    }
    return key;
}

/// A sentence for `clean`'s refusal. Names nothing of the key.
pub fn describe(err: KeyError) []const u8 {
    return switch (err) {
        KeyError.Empty => "no key was given: paste the key from your Tripo account's API keys page",
        KeyError.BadCharacter => "that is not a key: a Tripo key is one word with no spaces (it starts with tsk_)",
        KeyError.TooLong => "that is longer than any Tripo key: paste the key alone",
    };
}

const File = struct {
    zigame_tripo: u32 = 0,
    api_key: []const u8 = "",
};

pub const LoadError = error{
    /// The file is there and is not one of ours, or holds no usable key.
    InvalidKeyFile,
};

/// The key in the file at `path`, or null when there is no file. Caller frees.
pub fn load(allocator: Allocator, io: std.Io, path: []const u8) !?[]u8 {
    // The file and what parsing it needs stay on this stack, wiped before it
    // is left: a release build's `free` leaves what it frees readable, so the
    // only copy on the heap is the one handed back (the caller wipes it).
    var file_bytes: [max_file_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &file_bytes);
    var parse_bytes: [max_file_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &parse_bytes);
    const text = Dir.cwd().readFile(io, path, &file_bytes) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |other| return other,
    };
    // Filling the buffer means a file larger than any this writes.
    if (text.len == file_bytes.len) return LoadError.InvalidKeyFile;
    var parse_memory: std.heap.FixedBufferAllocator = .init(&parse_bytes);
    const parsed = std.json.parseFromSliceLeaky(File, parse_memory.allocator(), text, .{ .ignore_unknown_fields = true }) catch return LoadError.InvalidKeyFile;
    if (parsed.zigame_tripo != format_version) return LoadError.InvalidKeyFile;
    const key = clean(parsed.api_key) catch return LoadError.InvalidKeyFile;
    return try allocator.dupe(u8, key);
}

/// Write `key` (already `clean`) to `path`, creating its folder, the file the
/// person's alone. A file already there is replaced, never appended to. The
/// text is made on this stack and wiped after; `allocator` is unused, kept so
/// every caller reads the same as `load`'s.
pub fn save(allocator: Allocator, io: std.Io, path: []const u8, key: []const u8) !void {
    _ = allocator;
    var text_bytes: [max_file_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &text_bytes);
    var writer: std.Io.Writer = .fixed(&text_bytes);
    std.json.Stringify.value(File{ .zigame_tripo = format_version, .api_key = key }, .{ .whitespace = .indent_2 }, &writer) catch return KeyError.TooLong;
    const text = writer.buffered();
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    // A file created earlier with a wider mode keeps it on truncation; gone
    // first, the new one is made with the private mode.
    Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    };
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .permissions = private_file } });
}

/// What a status line may say of the key: whether one is set, never what.
pub const State = enum {
    not_set,
    set,
    /// A file is there that zigame did not write, or that holds no key.
    not_ours,
};

/// Whether a key is set at `path`. The value read to tell is wiped before it
/// is freed.
pub fn state(allocator: Allocator, io: std.Io, path: []const u8) !State {
    const loaded = load(allocator, io, path) catch |err| switch (err) {
        LoadError.InvalidKeyFile => return .not_ours,
        else => |other| return other,
    };
    const value = loaded orelse return .not_set;
    std.crypto.secureZero(u8, value);
    allocator.free(value);
    return .set;
}

/// Forget the key: delete the file. True when there was one.
pub fn clear(io: std.Io, path: []const u8) !bool {
    Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |other| return other,
    };
    return true;
}

test {
    _ = @import("key_tests.zig");
}
