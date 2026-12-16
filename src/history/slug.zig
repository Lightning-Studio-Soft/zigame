//! Human names → git ref components. A version is the tag `v/<slug>` and a fork
//! the branch `fork/<slug>`, so the slug has to be a legal ref component for
//! every git on every platform, not merely for the one on this machine.
//!
//! The alphabet is deliberately tiny — lowercase ASCII letters, digits and a
//! single `-` between them — because every rule git has about ref names
//! (`..`, `@{`, a leading `.` or `-`, a trailing `.lock`, control characters,
//! `~^:?*[\`) is about characters this alphabet cannot produce.
const std = @import("std");

/// Longest slug we make. Long enough to stay readable in `git branch`, short
/// enough that the whole ref fits a Windows path with the project root in front.
pub const max_len = 48;

pub const Error = error{
    /// The name has no letter or digit in it, so there is nothing to slug.
    InvalidName,
    OutOfMemory,
};

/// `"Before the boss fight!"` → `"before-the-boss-fight"`. Caller frees.
pub fn make(allocator: std.mem.Allocator, name: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pending_dash = false;
    for (name) |byte| {
        const lowered = std.ascii.toLower(byte);
        const keep = (lowered >= 'a' and lowered <= 'z') or (lowered >= '0' and lowered <= '9');
        if (!keep) {
            // A separator only counts once, and never before the first letter.
            pending_dash = out.items.len > 0;
            continue;
        }
        if (out.items.len >= max_len) break;
        if (pending_dash and out.items.len < max_len - 1) try out.append(allocator, '-');
        pending_dash = false;
        try out.append(allocator, lowered);
    }
    if (out.items.len == 0) return error.InvalidName;
    return out.toOwnedSlice(allocator);
}

/// Whether `text` is already a slug `make` could have produced. Used to accept
/// a slug where a name is expected (`deleteVersion("before-the-boss-fight")`).
pub fn isSlug(text: []const u8) bool {
    if (text.len == 0 or text.len > max_len) return false;
    if (text[0] == '-' or text[text.len - 1] == '-') return false;
    var previous_dash = false;
    for (text) |byte| {
        const is_dash = byte == '-';
        if (is_dash and previous_dash) return false;
        const alphanumeric = (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9');
        if (!is_dash and !alphanumeric) return false;
        previous_dash = is_dash;
    }
    return true;
}
