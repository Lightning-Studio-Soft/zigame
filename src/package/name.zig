//! The name a packaged game carries on disk: `zigame build` uses it for the
//! bundle folder and for the executable inside it, so a display name like
//! "My Game: Chapter 2" has to become something every file system accepts.
//!
//! The rule (one place, so the folder, the executable and the launch file's
//! title can never disagree): keep ASCII letters, digits, space, `-` and `_`;
//! turn every other byte — punctuation, path separators, control characters and
//! non-ASCII bytes — into `_`, collapsing a run of them into a single `_`; then
//! trim spaces, `_` and `-` from both ends and cut to `max_len` bytes.
const std = @import("std");

/// Longest name `sanitize` returns. A bundle folder plus an executable of the
/// same name inside it still fits a normal path at this length.
pub const max_len = 64;

/// Sanitise `raw` into `buffer` per the rule in the file header. The result
/// borrows `buffer`; it is empty when nothing survives (a name of only
/// punctuation), which callers report as "pass --name".
pub fn sanitize(buffer: *[max_len]u8, raw: []const u8) []const u8 {
    var length: usize = 0;
    // A run of rejected bytes owes one `_`, written only once a kept byte
    // follows it — which is what trims a leading or trailing run.
    var owed_separator = false;
    for (raw) |byte| {
        if (!isKept(byte)) {
            owed_separator = true;
            continue;
        }
        if (owed_separator) {
            owed_separator = false;
            if (length > 0) {
                if (length == max_len) break;
                buffer[length] = '_';
                length += 1;
            }
        }
        if (length == max_len) break;
        buffer[length] = byte;
        length += 1;
    }
    return std.mem.trim(u8, buffer[0..length], " _-");
}

/// Bytes kept as themselves: ASCII letters, digits, space, `-` and `_`.
fn isKept(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == ' ' or byte == '-' or byte == '_';
}

/// Names Windows refuses for a file whatever the extension (`CON.exe` cannot be
/// created). Checked on every platform so a bundle built on Linux still runs on
/// Windows.
const reserved_names = [_][]const u8{
    "CON",  "PRN",  "AUX",  "NUL",
    "COM1", "COM2", "COM3", "COM4",
    "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3",
    "LPT4", "LPT5", "LPT6", "LPT7",
    "LPT8", "LPT9",
};

/// True when `candidate` is a reserved Windows device name (case-insensitive).
pub fn isReserved(candidate: []const u8) bool {
    for (reserved_names) |reserved| {
        if (std.ascii.eqlIgnoreCase(candidate, reserved)) return true;
    }
    return false;
}

/// The folder or the file of `path` that Windows makes no file of, or null.
/// (`con.effect.json` is `con` to it: it reads no further than the first dot.)
pub fn reservedIn(path: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        const before_dot = part[0 .. std.mem.findScalar(u8, part, '.') orelse part.len];
        if (isReserved(before_dot)) return before_dot;
    }
    return null;
}
