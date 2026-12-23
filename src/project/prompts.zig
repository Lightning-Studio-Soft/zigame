//! **Example prompts** — the sentences an empty chat offers as chips
//! (docs/TEMPLATES.md → "Example prompts").
//!
//! ```json
//! {
//!   "prompts": [
//!     "Make the player jump higher",
//!     "Add a moving platform between the second and third platforms",
//!     "Give the player a double jump"
//!   ]
//! }
//! ```
//!
//! **A plain file in the project, `prompts.json` at its root**, not a list in
//! the binary: every template ships three that work on IT (the platformer's are
//! about jumping, the top-down game's about pickups and enemies), and a project
//! that has grown past them — or a teacher handing out a starter — edits the
//! file and the chat offers the new ones the next time the project opens. The
//! engine never writes it after `zigame new`.
//!
//! **A chip fills the composer; it never sends.** A prompt is a paid turn the
//! moment it goes to the agent, so clicking one only puts the sentence where the
//! person can read it, change it and press Enter themselves (`chat_pane.zig`).
//!
//! **Read leniently.** A missing file is no chips; a file this reader cannot use
//! is no chips too, and `zigame check` says why (`diagnose`) — the chat never
//! refuses to open over a list of suggestions. Entries past `max_prompts`, blank
//! ones and ones longer than `max_prompt_bytes` are skipped, each named by
//! `check`.
//!
//! Pure data, no I/O: browser-clean like the rest of `project/`'s models. The
//! chat pane reads the file through `Project.readFile` and hands the bytes here.
const std = @import("std");
const formats = @import("formats.zig");
const newer_file = @import("newer_file.zig");

/// The file, at the project root.
pub const file_name = "prompts.json";

/// Most prompts a project keeps. The chat shows every one it has; a template
/// ships exactly `template_count`.
pub const max_prompts: usize = 6;

/// How many every template ships (`project_tests.zig` refuses one with fewer).
pub const template_count: usize = 3;

/// Longest prompt, in bytes. A chip wraps, but a paragraph is not a
/// suggestion; the composer holds far more than this.
pub const max_prompt_bytes: usize = 160;

/// Largest `prompts.json` read at all.
pub const max_file_bytes: usize = 16 * 1024;

/// The prompts a file holds, copied into fixed storage so the chat can keep
/// them for the life of the pane without an allocator.
pub const Prompts = struct {
    buffers: [max_prompts][max_prompt_bytes]u8 = undefined,
    lens: [max_prompts]usize = @splat(0),
    count: usize = 0,

    /// Prompt `index` (`index < count`).
    pub fn get(self: *const Prompts, index: usize) []const u8 {
        return self.buffers[index][0..self.lens[index]];
    }

    /// Whether both hold the same prompts in the same order.
    pub fn eql(self: *const Prompts, other: *const Prompts) bool {
        if (self.count != other.count) return false;
        for (0..self.count) |index| {
            if (!std.mem.eql(u8, self.get(index), other.get(index))) return false;
        }
        return true;
    }

    /// Append one prompt; false when it was skipped (blank, too long, full).
    fn add(self: *Prompts, text: []const u8) bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > max_prompt_bytes) return false;
        if (self.count == max_prompts) return false;
        @memcpy(self.buffers[self.count][0..trimmed.len], trimmed);
        self.lens[self.count] = trimmed.len;
        self.count += 1;
        return true;
    }
};

/// The file's shape. Unknown keys are ignored, so a later field (a title, an
/// icon per prompt) does not break an older engine.
const Document = struct {
    prompts: []const []const u8 = &.{},
};

/// The usable prompts in `bytes`, or an empty list when the file is not a
/// prompts document at all (`diagnose` says why).
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Prompts {
    var out: Prompts = .{};
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const document = try read(arena.allocator(), bytes) orelse return out;
    for (document.prompts) |text| _ = out.add(text);
    return out;
}

/// The file at today's number (`formats.zig`), in `arena`, or null when it is
/// not a prompts document this zigame reads.
fn read(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?Document {
    const today = formats.text(arena, .prompts, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return std.json.parseFromSliceLeaky(Document, arena, today, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// One thing `check` says about a `prompts.json`.
pub const Problem = struct {
    kind: Kind,
    /// The 0-based entry the problem is about (`blank`, `too_long`, `extra`).
    index: usize = 0,
    /// The file's number (`newer`).
    number: u32 = 0,

    pub const Kind = enum {
        /// Not JSON, or not `{"prompts": [strings]}`.
        malformed,
        /// A newer zigame wrote it, and this one does not read it.
        newer,
        /// An entry with nothing but spaces in it.
        blank,
        /// An entry longer than `max_prompt_bytes`.
        too_long,
        /// An entry past `max_prompts`.
        extra,
    };

    /// The sentence `zigame check` prints.
    pub fn describe(self: Problem, buffer: []u8) []const u8 {
        return switch (self.kind) {
            .malformed => std.fmt.bufPrint(buffer, "not a prompts file: expected {{\"prompts\": [\"...\", ...]}}; the chat shows no example prompts", .{}) catch "not a prompts file",
            .newer => newer: {
                var words: [newer_file.max_words]u8 = undefined;
                break :newer std.fmt.bufPrint(buffer, "{s}; the chat shows no example prompts", .{formats.newer(&words, .prompts, self.number)}) catch "a newer zigame wrote it; the chat shows no example prompts";
            },
            .blank => std.fmt.bufPrint(buffer, "prompt {d} is blank and is skipped", .{self.index + 1}) catch "a blank prompt",
            .too_long => std.fmt.bufPrint(buffer, "prompt {d} is longer than {d} bytes and is skipped", .{ self.index + 1, max_prompt_bytes }) catch "a prompt is too long",
            .extra => std.fmt.bufPrint(buffer, "prompt {d} is past the first {d}; the chat shows only those", .{ self.index + 1, max_prompts }) catch "too many prompts",
        };
    }
};

/// Everything the reader would skip or refuse, in file order, into `out`.
/// Answers how many were written.
pub fn diagnose(allocator: std.mem.Allocator, bytes: []const u8, out: []Problem) error{OutOfMemory}!usize {
    if (out.len == 0) return 0;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const document = try read(arena.allocator(), bytes) orelse {
        var whole: std.Io.Reader = .fixed(bytes);
        const newer = newer_file.numberIn(allocator, .prompts, &whole);
        out[0] = if (newer) |found| .{ .kind = .newer, .number = found.number } else .{ .kind = .malformed };
        return 1;
    };
    var written: usize = 0;
    var kept: usize = 0;
    for (document.prompts, 0..) |text, index| {
        if (written == out.len) break;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const kind: ?Problem.Kind = if (trimmed.len == 0)
            .blank
        else if (trimmed.len > max_prompt_bytes)
            .too_long
        else if (kept == max_prompts)
            .extra
        else
            null;
        if (kind) |found| {
            out[written] = .{ .kind = found, .index = index };
            written += 1;
        } else {
            kept += 1;
        }
    }
    return written;
}

test {
    _ = @import("prompts_tests.zig");
}
