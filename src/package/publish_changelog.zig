//! **The changelog a release carries**: the captions of the
//! checkpoints since the previous release — the words the person (or the
//! agent, on their behalf) already wrote for each change, in the order they
//! were made. Nothing is invented and nothing is asked for.
//!
//! What counts, walking the checkpoints newest first down to (not including)
//! the previous release's commit:
//!
//! * an `agent:` or `edit:` checkpoint's caption, once;
//! * **net of undo and redo** — an undone checkpoint is not in the release;
//!   a redone one is (`history.read` is the one reading of a subject);
//! * **not across a rollback** — a rollback restored an older tree, so the
//!   checkpoints it rolled back past are not in the release either (the walk
//!   skips from a rollback down to the checkpoint its `Rollback-Of:` names);
//! * **not the release's own bookkeeping** — `Release <version>` (the publish
//!   checkpoint) and `Publish settings…` (the sheet's own edits) describe the
//!   publishing, not the game.
//!
//! The same caption twice (ten drags of one cube) is listed once.
const std = @import("std");
const history = @import("../history/history.zig");
const metadata_settings = @import("../project/metadata_settings.zig");

/// The caption of the checkpoint a publish makes: `Release 1.0.1`.
pub const release_prefix = "Release ";
/// Captions the `/publish` sheet writes for its settings edits.
pub const settings_prefix = "Publish settings";
/// The file at the project's root the sections are prepended to.
pub const file_name = "CHANGELOG.md";
/// What a release with no listed change says.
pub const empty_line = "No recorded changes.";

/// One checkpoint as the walk needs it (newest first).
pub const Entry = struct {
    /// Full sha.
    id: []const u8 = "",
    /// The subject as committed (`edit: Added a coin`).
    subject: []const u8,
    /// The strip greys it: a rollback at HEAD rolled back past it.
    newer_than_current: bool = false,
    /// A rollback commit's `Rollback-Of:` target.
    rollback_of: ?[]const u8 = null,
};

/// Whether `caption` is the release's own bookkeeping rather than the game's.
pub fn isBookkeeping(caption: []const u8) bool {
    if (std.mem.startsWith(u8, caption, settings_prefix)) return true;
    if (std.mem.startsWith(u8, caption, release_prefix)) {
        const version = caption[release_prefix.len..];
        return version.len > 0 and metadata_settings.validVersion(version);
    }
    return false;
}

/// The captions that make a release's changelog, oldest first. The slices
/// borrow `newest_first`'s subjects; the list itself is the caller's to free.
pub fn captions(allocator: std.mem.Allocator, newest_first: []const Entry) error{OutOfMemory}![][]const u8 {
    var picked: std.ArrayList([]const u8) = .empty;
    defer picked.deinit(allocator);
    var undone: usize = 0;
    var skip_until: ?[]const u8 = null;
    for (newest_first) |entry| {
        if (skip_until) |target| {
            if (!std.mem.startsWith(u8, entry.id, target) or entry.id.len == 0) continue;
            skip_until = null;
        }
        if (entry.newer_than_current) continue;
        if (entry.rollback_of) |target| {
            if (std.mem.startsWith(u8, entry.subject, history.prefix.rollback)) {
                skip_until = target;
                continue;
            }
        }
        const reading = history.read(entry.subject);
        // A copy kept of a file that went is no change to the game.
        if (reading.isKept()) continue;
        switch (reading.direction) {
            .not_a_checkpoint => {},
            .reverts => undone += 1,
            .applies => {
                if (undone > 0) {
                    undone -= 1;
                    continue;
                }
                const caption = std.mem.trim(u8, history.captionOf(reading.inner), " \t\r\n");
                if (caption.len == 0 or isBookkeeping(caption)) continue;
                try picked.append(allocator, caption);
            },
        }
    }
    // Oldest first, each caption once where it first appeared.
    std.mem.reverse([]const u8, picked.items);
    var unique: std.ArrayList([]const u8) = .empty;
    errdefer unique.deinit(allocator);
    for (picked.items) |caption| {
        var seen = false;
        for (unique.items) |earlier| {
            if (std.mem.eql(u8, earlier, caption)) seen = true;
        }
        if (!seen) try unique.append(allocator, caption);
    }
    return unique.toOwnedSlice(allocator);
}

/// One release's section: `## <version>`, a blank line, one `- caption` per
/// change (or `empty_line`). Caller frees.
pub fn section(allocator: std.mem.Allocator, version: []const u8, list: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    out.writer.print("## {s}\n\n", .{version}) catch return error.OutOfMemory;
    try writeItems(&out.writer, list);
    return out.toOwnedSlice();
}

/// The same list as the updater manifest's `notes`: the bullet lines alone.
/// Caller frees.
pub fn notes(allocator: std.mem.Allocator, list: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeItems(&out.writer, list);
    const text = std.mem.trimEnd(u8, out.written(), "\n");
    return allocator.dupe(u8, text);
}

fn writeItems(writer: *std.Io.Writer, list: []const []const u8) error{OutOfMemory}!void {
    if (list.len == 0) {
        writer.print("- {s}\n", .{empty_line}) catch return error.OutOfMemory;
        return;
    }
    for (list) |caption| {
        // One line per change: a caption with a line break in it would read
        // as two items.
        writer.writeAll("- ") catch return error.OutOfMemory;
        for (caption) |byte| writer.writeByte(if (byte == '\n' or byte == '\r') ' ' else byte) catch return error.OutOfMemory;
        writer.writeByte('\n') catch return error.OutOfMemory;
    }
}

/// `CHANGELOG.md` with `new_section` (for `version`) on top: after the title,
/// above every older section. A section for the SAME version already there —
/// a publish retried after a failed build — is replaced rather than repeated.
/// An empty `existing` starts the file. Caller frees.
pub fn prepend(allocator: std.mem.Allocator, existing: []const u8, version: []const u8, new_section: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (std.mem.trim(u8, existing, " \t\r\n").len == 0) {
        try out.appendSlice(allocator, "# Changelog\n\n");
        try out.appendSlice(allocator, new_section);
        return out.toOwnedSlice(allocator);
    }
    const first = sectionStart(existing, 0) orelse existing.len;
    const head = std.mem.trimEnd(u8, existing[0..first], " \t\r\n");
    try out.appendSlice(allocator, head);
    try out.appendSlice(allocator, "\n\n");
    try out.appendSlice(allocator, new_section);
    var rest = existing[first..];
    if (rest.len > 0 and isHeaderFor(rest, version)) {
        const next = sectionStart(rest, 1) orelse rest.len;
        rest = rest[next..];
    }
    if (rest.len > 0) {
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, rest);
    }
    return out.toOwnedSlice(allocator);
}

/// Offset of the first `## ` line at or after `from`.
fn sectionStart(text: []const u8, from: usize) ?usize {
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (offset >= from and std.mem.startsWith(u8, line, "## ")) return offset;
        offset += line.len + 1;
    }
    return null;
}

fn isHeaderFor(text: []const u8, version: []const u8) bool {
    const line = std.mem.trimEnd(u8, std.mem.sliceTo(text, '\n'), " \t\r");
    return line.len == 3 + version.len and std.mem.eql(u8, line[3..], version);
}
