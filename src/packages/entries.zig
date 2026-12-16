//! **`project.json` → `packages`** — which packages a project uses and exactly
//! which files it expects of each (docs/PROJECT_FORMAT.md → "Packages"):
//!
//! ```json
//! "packages": [
//!   { "name": "coins", "url": "zigame:coins", "rev": "0.1.0", "hash": "sha256-…" },
//!   { "name": "enemies", "url": "https://github.com/someone/enemies.git", "rev": "3f2a…", "hash": "sha256-…" }
//! ]
//! ```
//!
//! | key | what it says |
//! | --- | --- |
//! | `name` | the package's own name (its `package.json`), and its folder: `packages/<name>/` |
//! | `url` | where it came from: a git URL or local repository, or `zigame:<name>` for a package this engine carries |
//! | `rev` | the commit it was fetched at (40 hex digits), or the engine version an embedded one came with |
//! | `hash` | `content_hash` of the files it was laid down as — what every load checks |
//!
//! **Read leniently, written strictly** (the rule `editor` and `publish`
//! follow): an entry the engine cannot use is skipped with a reason (`check`
//! prints it) and never stops the project opening; every write goes through
//! `validate` first and is sorted by name, so two machines write one list the
//! same way. Pure: no I/O.
const std = @import("std");
const package_json = @import("package_json.zig");
const content_hash = @import("content_hash.zig");

const Allocator = std.mem.Allocator;

/// The manifest key.
pub const key = "packages";
/// Longest `url`.
pub const max_url_len: usize = 512;
/// Longest `rev`.
pub const max_rev_len: usize = 128;
/// Most packages one project may use.
pub const max_entries: usize = 64;
/// The scheme of a package this engine carries in its own binary.
pub const builtin_scheme = "zigame:";

/// One package a project uses.
pub const Entry = struct {
    name: []const u8,
    url: []const u8,
    rev: []const u8,
    hash: []const u8,

    /// Whether this package comes from the engine's own binary (`zigame:`).
    pub fn isBuiltin(self: Entry) bool {
        return std.mem.startsWith(u8, self.url, builtin_scheme);
    }
};

/// An entry `read` skipped, and why.
pub const Skipped = struct {
    /// Its position in the list (0 first).
    index: usize,
    /// Its `name` when it had a readable one, else "".
    name: []const u8,
    why: []const u8,
};

/// What `project.json` says, usable entries apart from the rest. Strings live
/// in `arena`.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry,
    skipped: []Skipped,

    /// Free the entries, the skipped reasons and their strings.
    pub fn deinit(self: *List) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The entry called `name`, or null.
    pub fn find(self: *const List, name: []const u8) ?Entry {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }
};

/// Read the manifest's `packages` value (null when the key is absent).
/// Lenient: a malformed entry, a duplicate name or a list that is not a list
/// is `skipped`, never an error.
pub fn read(allocator: Allocator, value: ?std.json.Value) error{OutOfMemory}!List {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    var skipped: std.ArrayList(Skipped) = .empty;
    const list_value = value orelse return .{ .arena = arena, .entries = &.{}, .skipped = &.{} };
    switch (list_value) {
        .null => {},
        .array => |array| for (array.items, 0..) |item, index| {
            const outcome = entryOf(item);
            switch (outcome) {
                .skip => |why| try skipped.append(scratch, .{ .index = index, .name = try scratch.dupe(u8, nameOf(item)), .why = why }),
                .ok => |entry| {
                    var duplicate = false;
                    for (entries.items) |seen| {
                        if (std.mem.eql(u8, seen.name, entry.name)) duplicate = true;
                    }
                    if (duplicate) {
                        try skipped.append(scratch, .{ .index = index, .name = try scratch.dupe(u8, entry.name), .why = "a second entry for a package already listed (the first one counts)" });
                    } else if (entries.items.len == max_entries) {
                        try skipped.append(scratch, .{ .index = index, .name = try scratch.dupe(u8, entry.name), .why = "more than 64 packages" });
                    } else {
                        try entries.append(scratch, .{
                            .name = try scratch.dupe(u8, entry.name),
                            .url = try scratch.dupe(u8, entry.url),
                            .rev = try scratch.dupe(u8, entry.rev),
                            .hash = try scratch.dupe(u8, entry.hash),
                        });
                    }
                },
            }
        },
        else => try skipped.append(scratch, .{ .index = 0, .name = "", .why = "\"packages\" must be a list of {\"name\", \"url\", \"rev\", \"hash\"} objects" }),
    }
    return .{
        .arena = arena,
        .entries = try entries.toOwnedSlice(scratch),
        .skipped = try skipped.toOwnedSlice(scratch),
    };
}

fn nameOf(item: std.json.Value) []const u8 {
    if (item != .object) return "";
    const name = item.object.get("name") orelse return "";
    return if (name == .string) name.string else "";
}

const Outcome = union(enum) { ok: Entry, skip: []const u8 };

fn entryOf(item: std.json.Value) Outcome {
    if (item != .object) return .{ .skip = "an entry must be an object: {\"name\", \"url\", \"rev\", \"hash\"}" };
    const object = item.object;
    var entry: Entry = .{ .name = "", .url = "", .rev = "", .hash = "" };
    inline for (.{ "name", "url", "rev", "hash" }) |field| {
        const found = object.get(field) orelse return .{ .skip = "an entry has no \"" ++ field ++ "\"" };
        if (found != .string) return .{ .skip = "an entry's \"" ++ field ++ "\" must be a string" };
        @field(entry, field) = found.string;
    }
    if (validate(entry)) |why| return .{ .skip = why };
    return .{ .ok = entry };
}

/// Why `entry` may not be written, or null when it may.
pub fn validate(entry: Entry) ?[]const u8 {
    if (!package_json.validName(entry.name)) return "a package name is 1-48 lower-case letters, digits, '-' or '_'";
    if (!validReference(entry.url, max_url_len)) return "a package url is 1-512 bytes of one line of text that does not start with '-'";
    if (!validReference(entry.rev, max_rev_len)) return "a package rev is 1-128 bytes of one line of text that does not start with '-'";
    if (!content_hash.isWellFormed(entry.hash)) return "a package hash is \"sha256-\" and 64 lower-case hex digits";
    return null;
}

/// Whether `url` may be recorded (and handed to git).
pub fn validUrl(url: []const u8) bool {
    return validReference(url, max_url_len);
}

/// Whether `rev` may be recorded (and handed to git).
pub fn validRev(rev: []const u8) bool {
    return validReference(rev, max_rev_len);
}

/// Text that goes to git as one argument: printable UTF-8, no leading `-` (an
/// option git would read), no space at either end (a local folder may have
/// one inside its name).
fn validReference(text: []const u8, maximum: usize) bool {
    if (text.len == 0 or text.len > maximum) return false;
    if (text[0] == '-' or text[0] == ' ' or text[text.len - 1] == ' ') return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < ' ' or byte == 127) return false;
    return true;
}

/// Whether `rev` is a full commit id (40 lower-case hex digits).
pub fn isCommitId(rev: []const u8) bool {
    if (rev.len != 40) return false;
    for (rev) |byte| {
        const hex = std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f');
        if (!hex) return false;
    }
    return true;
}

/// `entries` with `entry` in it — replacing the one of the same name, or
/// added — sorted by name. The slice is allocated; its strings are borrowed.
pub fn with(allocator: Allocator, entries: []const Entry, entry: Entry) error{OutOfMemory}![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(allocator);
    var replaced = false;
    for (entries) |existing| {
        if (std.mem.eql(u8, existing.name, entry.name)) {
            try out.append(allocator, entry);
            replaced = true;
        } else try out.append(allocator, existing);
    }
    if (!replaced) try out.append(allocator, entry);
    sortByName(out.items);
    return out.toOwnedSlice(allocator);
}

/// `entries` without the one called `name`. Allocated; strings borrowed.
pub fn without(allocator: Allocator, entries: []const Entry, name: []const u8) error{OutOfMemory}![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(allocator);
    for (entries) |existing| {
        if (!std.mem.eql(u8, existing.name, name)) try out.append(allocator, existing);
    }
    return out.toOwnedSlice(allocator);
}

fn sortByName(entries: []Entry) void {
    std.mem.sort(Entry, entries, {}, struct {
        fn lessThan(_: void, left: Entry, right: Entry) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.lessThan);
}

/// The `packages` value as JSON text — sorted by name, keys in the order the
/// table above gives them — for `Project.setManifestKey`. Every entry must
/// pass `validate` (a caller that skipped it gets `error.InvalidEntry`).
pub fn render(allocator: Allocator, entries: []const Entry) error{ OutOfMemory, InvalidEntry }![]u8 {
    const sorted = try allocator.dupe(Entry, entries);
    defer allocator.free(sorted);
    sortByName(sorted);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    json.beginArray() catch return error.OutOfMemory;
    for (sorted) |entry| {
        if (validate(entry) != null) return error.InvalidEntry;
        json.beginObject() catch return error.OutOfMemory;
        inline for (.{ "name", "url", "rev", "hash" }) |field| {
            json.objectField(field) catch return error.OutOfMemory;
            json.write(@field(entry, field)) catch return error.OutOfMemory;
        }
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test {
    _ = @import("entries_tests.zig");
}
