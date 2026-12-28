//! **Where an asset came from, and on what terms** (docs/ASSETS.md → "Credits
//! and licences"). `credits.json` at the project root records, per file or per
//! folder under `assets/`, a source (a URL or a pack's name), an author, a
//! licence and the attribution text a licence asks for; `CREDITS.md` beside it
//! is generated from it and ships with a packaged game.
//!
//! ```json
//! {
//!   "credits": [
//!     { "path": "assets/kenney_platformer-kit/", "title": "Platformer Kit",
//!       "author": "Kenney", "source": "https://kenney.nl/assets/platformer-kit",
//!       "license": "CC0-1.0" },
//!     { "path": "assets/models/fox.glb", "author": "PixelMannen, tomkranis",
//!       "license": "CC-BY-4.0", "attribution": "\"Fox\" by PixelMannen and tomkranis, CC BY 4.0" }
//!   ]
//! }
//! ```
//!
//! A record whose `path` ends in `/` covers every file under that folder — a
//! kit is one record, not two hundred. A file's own record wins over its
//! folder's (`Credits.covering`).
//!
//! **Why a project file and not the import sidecar.** A sidecar is read by
//! every loader and is deleted when its settings return to the defaults; a
//! licence is neither a setting nor something a "reset" may drop. And a kit
//! shares one licence: one record for the folder is what the kit's own
//! `License.txt` says. It is not `project.json` either: the where-used scan
//! reads `project.json`, and a credited file would never count as unused.
//!
//! Core layer: `std.json` and `project/` only.
const std = @import("std");
const project_mod = @import("../project/project.zig");
const formats = @import("../project/formats.zig");
const asset_path = @import("asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;

/// The record, at the project root.
pub const file_name = "credits.json";

/// What `write` generates from it, at the project root (and `zigame build`
/// again beside the packaged game).
pub const markdown_name = "CREDITS.md";

/// Largest `credits.json` the engine reads.
pub const max_bytes: usize = 1024 * 1024;

/// Longest text a field may hold (an attribution paragraph fits; a whole
/// licence text does not belong here — `source` points at it).
pub const max_field_bytes: usize = 2048;

/// Most records a project may hold.
pub const max_entries: usize = 4096;

/// One licence the engine knows by name.
pub const License = struct {
    /// The SPDX identifier (or one of zigame's three: `public-domain`, `own`,
    /// `custom`) — what `credits.json` stores.
    id: []const u8,
    /// Its name, for `CREDITS.md`.
    name: []const u8,
    /// Where its text lives; "" for one that has none.
    url: []const u8,
    /// The licence asks for credit (an author, a notice, the terms): `check`
    /// warns about a record that has none.
    attribution: bool,
    /// The licence lets a game that uses it be sold.
    commercial: bool = true,
    /// Changes to the work must carry the same licence.
    share_alike: bool = false,
    /// Spellings people type, compacted (`compact`): lower case, letters,
    /// digits and dots only — "CC BY 4.0", "cc-by-4.0" and "CC-BY 4.0" all
    /// compact to `ccby4.0`.
    aliases: []const []const u8 = &.{},
};

/// Every licence `credits.json` accepts. Anything else is `custom`, whose
/// terms the attribution text spells out.
pub const licenses = [_]License{
    .{ .id = "CC0-1.0", .name = "CC0 1.0 Universal (public domain dedication)", .url = "https://creativecommons.org/publicdomain/zero/1.0/", .attribution = false, .aliases = &.{ "cc01.0", "cc0", "cczero", "creativecommonszero" } },
    .{ .id = "CC-BY-3.0", .name = "Creative Commons Attribution 3.0", .url = "https://creativecommons.org/licenses/by/3.0/", .attribution = true, .aliases = &.{ "ccby3.0", "ccby3" } },
    .{ .id = "CC-BY-4.0", .name = "Creative Commons Attribution 4.0", .url = "https://creativecommons.org/licenses/by/4.0/", .attribution = true, .aliases = &.{ "ccby4.0", "ccby4" } },
    .{ .id = "CC-BY-SA-3.0", .name = "Creative Commons Attribution-ShareAlike 3.0", .url = "https://creativecommons.org/licenses/by-sa/3.0/", .attribution = true, .share_alike = true, .aliases = &.{ "ccbysa3.0", "ccbysa3" } },
    .{ .id = "CC-BY-SA-4.0", .name = "Creative Commons Attribution-ShareAlike 4.0", .url = "https://creativecommons.org/licenses/by-sa/4.0/", .attribution = true, .share_alike = true, .aliases = &.{ "ccbysa4.0", "ccbysa4" } },
    .{ .id = "CC-BY-NC-3.0", .name = "Creative Commons Attribution-NonCommercial 3.0", .url = "https://creativecommons.org/licenses/by-nc/3.0/", .attribution = true, .commercial = false, .aliases = &.{ "ccbync3.0", "ccbync3" } },
    .{ .id = "CC-BY-NC-4.0", .name = "Creative Commons Attribution-NonCommercial 4.0", .url = "https://creativecommons.org/licenses/by-nc/4.0/", .attribution = true, .commercial = false, .aliases = &.{ "ccbync4.0", "ccbync4" } },
    .{ .id = "CC-BY-NC-SA-4.0", .name = "Creative Commons Attribution-NonCommercial-ShareAlike 4.0", .url = "https://creativecommons.org/licenses/by-nc-sa/4.0/", .attribution = true, .commercial = false, .share_alike = true, .aliases = &.{ "ccbyncsa4.0", "ccbyncsa4" } },
    .{ .id = "OFL-1.1", .name = "SIL Open Font License 1.1", .url = "https://openfontlicense.org/open-font-license-official-text/", .attribution = true, .aliases = &.{ "ofl1.1", "ofl", "silofl", "silofl1.1", "openfontlicense", "silopenfontlicense" } },
    .{ .id = "MIT", .name = "MIT License", .url = "https://opensource.org/license/mit", .attribution = true, .aliases = &.{"mit"} },
    .{ .id = "Apache-2.0", .name = "Apache License 2.0", .url = "https://www.apache.org/licenses/LICENSE-2.0", .attribution = true, .aliases = &.{ "apache2.0", "apache2" } },
    .{ .id = "public-domain", .name = "Public domain", .url = "", .attribution = false, .aliases = &.{ "publicdomain", "pd" } },
    .{ .id = "own", .name = "Made for this game", .url = "", .attribution = false, .aliases = &.{ "own", "ownwork", "original" } },
    .{ .id = "custom", .name = "Other terms (see the attribution)", .url = "", .attribution = true, .aliases = &.{ "custom", "other" } },
};

/// The names `findLicense` accepts, for a refusal's sentence.
pub const license_list = "CC0-1.0, CC-BY-3.0, CC-BY-4.0, CC-BY-SA-3.0, CC-BY-SA-4.0, CC-BY-NC-3.0, CC-BY-NC-4.0, CC-BY-NC-SA-4.0, OFL-1.1, MIT, Apache-2.0, public-domain, own, custom";

/// The licence `text` names — an id, or a spelling people type ("CC0", "CC BY
/// 4.0", "OFL") — or null.
pub fn findLicense(text: []const u8) ?*const License {
    var buffer: [64]u8 = undefined;
    const key = compact(&buffer, text) orelse return null;
    for (&licenses) |*license| {
        var id_buffer: [64]u8 = undefined;
        if (compact(&id_buffer, license.id)) |id| {
            if (std.mem.eql(u8, id, key)) return license;
        }
        for (license.aliases) |alias| {
            if (std.mem.eql(u8, alias, key)) return license;
        }
    }
    return null;
}

/// Lower case, letters, digits and dots only; null when empty or too long.
fn compact(buffer: []u8, text: []const u8) ?[]const u8 {
    var length: usize = 0;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.') continue;
        if (length == buffer.len) return null;
        buffer[length] = std.ascii.toLower(byte);
        length += 1;
    }
    if (length == 0) return null;
    return buffer[0..length];
}

/// One record: a file, or a folder (its `path` ends in `/`), and its terms.
/// Strings are borrowed from whoever made it (a `Credits` owns its own).
pub const Entry = struct {
    /// `assets/x.glb`, or `assets/kit/` for every file under the folder.
    path: []const u8,
    /// What the work is called ("Platformer Kit"); "" uses the file's name.
    title: []const u8 = "",
    /// Who made it.
    author: []const u8 = "",
    /// Where it came from: a URL or a pack's name.
    source: []const u8 = "",
    /// A licence id from `licenses`; "" when nobody recorded one.
    license: []const u8 = "",
    /// The credit line a licence asks for, or the terms of a `custom` one.
    attribution: []const u8 = "",

    /// Whether this record covers a whole folder.
    pub fn isFolder(self: Entry) bool {
        return std.mem.endsWith(u8, self.path, "/");
    }

    /// The licence this record names, or null when it names none.
    pub fn licenseInfo(self: Entry) ?*const License {
        if (self.license.len == 0) return null;
        return findLicense(self.license);
    }

    /// The licence asks for credit and the record gives none: no author and no
    /// attribution text (what `check` warns about).
    pub fn lacksAttribution(self: Entry) bool {
        const license = self.licenseInfo() orelse return false;
        if (!license.attribution) return false;
        if (std.mem.eql(u8, license.id, "custom")) return self.attribution.len == 0;
        return self.author.len == 0 and self.attribution.len == 0;
    }

    /// Whether `path` (canonical, project-relative) is this record's file or
    /// lies under its folder.
    pub fn covers(self: Entry, path: []const u8) bool {
        if (self.isFolder()) return std.mem.startsWith(u8, path, self.path);
        return std.mem.eql(u8, path, self.path);
    }

    /// What `CREDITS.md` calls it: the title, else the file or folder name.
    pub fn displayTitle(self: Entry) []const u8 {
        if (self.title.len > 0) return self.title;
        const trimmed = std.mem.trimEnd(u8, self.path, "/");
        return std.fs.path.basenamePosix(trimmed);
    }
};

pub const ParseError = error{
    /// The file is not JSON, or not the shape above.
    InvalidJson,
    /// A key, a path or a value the format does not allow; `Diag` says which.
    InvalidField,
    OutOfMemory,
};

/// What went wrong, in words a person can act on.
pub const Diag = struct {
    buffer: [256]u8 = undefined,
    length: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }
};

/// The canonical form of a record's path: `assets/` added when missing,
/// forward slashes, a folder's trailing `/` kept, nothing that climbs out
/// (`asset_path.escapesProject`), no `.` segment, no control byte. Null when
/// it is none of that or does not fit `buffer`.
pub fn normalizePath(buffer: []u8, path: []const u8) ?[]const u8 {
    const canonical = asset_path.normalize(buffer, path) orelse return null;
    if (asset_path.escapesProject(canonical)) return null;
    for (canonical) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == ':' or byte == '#') return null;
    }
    var parts = std.mem.splitScalar(u8, canonical, '/');
    var index: usize = 0;
    while (parts.next()) |part| : (index += 1) {
        // A trailing "" is the folder marker; any other empty or "." part is
        // a path written two ways, which would never match a file's.
        if (part.len == 0 and parts.peek() == null and index > 0) continue;
        if (part.len == 0 or std.mem.eql(u8, part, ".")) return null;
    }
    // `assets/` alone (every asset) is a folder record too.
    return canonical;
}

/// A project's records, kept sorted by path. Owns every string.
pub const Credits = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: Allocator) Credits {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Credits) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The record that covers `path`: the file's own, else the deepest
    /// folder's. `path` is canonical (`asset_path.normalize`).
    pub fn covering(self: *const Credits, path: []const u8) ?*const Entry {
        var best: ?*const Entry = null;
        for (self.entries.items) |*entry| {
            if (!entry.covers(path)) continue;
            if (!entry.isFolder()) return entry;
            if (best == null or entry.path.len > best.?.path.len) best = entry;
        }
        return best;
    }

    /// The record whose path is exactly `path` (canonical), or null.
    pub fn find(self: *const Credits, path: []const u8) ?*const Entry {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }

    /// Add `entry`, or replace the record with the same path. Validated as
    /// `parse` validates (`diag` says what is wrong); the licence is stored
    /// by its id whatever spelling it came in.
    pub fn set(self: *Credits, entry: Entry, diag: *Diag) ParseError!void {
        const arena = self.arena.allocator();
        var path_buffer: [asset_path.max_path_len]u8 = undefined;
        const path = normalizePath(&path_buffer, entry.path) orelse {
            diag.set("\"{s}\" is not a path under assets/", .{entry.path});
            return error.InvalidField;
        };
        var owned = Entry{ .path = try arena.dupe(u8, path) };
        inline for (.{ "title", "author", "source", "attribution" }) |field| {
            const text = @field(entry, field);
            try checkText(field, text, diag);
            @field(owned, field) = try arena.dupe(u8, text);
        }
        if (entry.license.len > 0) {
            const license = findLicense(entry.license) orelse {
                diag.set("\"{s}\" is not a licence zigame knows; use one of {s}", .{ entry.license, license_list });
                return error.InvalidField;
            };
            owned.license = license.id;
        }
        for (self.entries.items) |*existing| {
            if (std.mem.eql(u8, existing.path, owned.path)) {
                existing.* = owned;
                return;
            }
        }
        if (self.entries.items.len >= max_entries) {
            diag.set("more than {d} records", .{max_entries});
            return error.InvalidField;
        }
        var at: usize = 0;
        while (at < self.entries.items.len and std.mem.lessThan(u8, self.entries.items[at].path, owned.path)) at += 1;
        try self.entries.insert(arena, at, owned);
    }

    /// Drop the record whose path is `path` (any spelling `normalizePath`
    /// accepts). True when there was one.
    pub fn remove(self: *Credits, path: []const u8) bool {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = normalizePath(&buffer, path) orelse return false;
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.path, canonical)) {
                _ = self.entries.orderedRemove(index);
                return true;
            }
        }
        return false;
    }

    /// `credits.json` as text: two-space indented, records in path order,
    /// empty fields left out, one trailing newline. Caller frees.
    pub fn encode(self: *const Credits, allocator: Allocator) error{OutOfMemory}![]u8 {
        var document: std.Io.Writer.Allocating = .init(allocator);
        errdefer document.deinit();
        writeJson(&document.writer, self.entries.items) catch return error.OutOfMemory;
        return formats.stamp(allocator, .credits, try document.toOwnedSlice());
    }

    /// `CREDITS.md`: one section per record, in path order, each naming the
    /// files, who made them, where they came from, the licence and its link,
    /// and the attribution line. `game` heads the page. Caller frees.
    pub fn renderMarkdown(self: *const Credits, allocator: Allocator, game: []const u8) error{OutOfMemory}![]u8 {
        var document: std.Io.Writer.Allocating = .init(allocator);
        errdefer document.deinit();
        writeMarkdown(&document.writer, self.entries.items, game) catch return error.OutOfMemory;
        return document.toOwnedSlice();
    }
};

fn checkText(comptime field: []const u8, text: []const u8, diag: *Diag) ParseError!void {
    if (text.len > max_field_bytes) {
        diag.set("{s} is longer than {d} bytes", .{ field, max_field_bytes });
        return error.InvalidField;
    }
    for (text) |byte| {
        // A line break would end the Markdown item it is written into.
        if (byte < 0x20 or byte == 0x7f) {
            diag.set("{s} holds a control character (keep it on one line)", .{field});
            return error.InvalidField;
        }
    }
    if (!std.unicode.utf8ValidateSlice(text)) {
        diag.set("{s} is not UTF-8", .{field});
        return error.InvalidField;
    }
}

/// Parse `credits.json`. Unknown keys, a path outside `assets/`, a licence the
/// engine does not know and the same path twice are refused with `diag`
/// naming the record — the format is strict for the reason the sidecar is: a
/// misspelt `licence` that silently recorded nothing is the bug.
pub fn parse(allocator: Allocator, json: []const u8, diag: *Diag) ParseError!Credits {
    if (json.len > max_bytes) {
        diag.set("credits.json exceeds {d} bytes", .{max_bytes});
        return error.InvalidJson;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        diag.set("expected a JSON object with a \"credits\" list", .{});
        return error.InvalidJson;
    }
    const document = formats.today(parsed.arena.allocator(), .credits, parsed.value) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diag.set("{s}", .{formats.why(&words, .credits, parsed.value, err)});
        return error.InvalidJson;
    };
    var credits = Credits.init(allocator);
    errdefer credits.deinit();
    var keys = document.object.iterator();
    while (keys.next()) |top| {
        if (!std.mem.eql(u8, top.key_ptr.*, "credits")) {
            diag.set("unknown key \"{s}\" (only \"credits\")", .{top.key_ptr.*});
            return error.InvalidField;
        }
    }
    const list = document.object.get("credits") orelse return credits;
    if (list != .array) {
        diag.set("\"credits\" must be a list", .{});
        return error.InvalidJson;
    }
    if (list.array.items.len > max_entries) {
        diag.set("more than {d} records", .{max_entries});
        return error.InvalidField;
    }
    for (list.array.items, 0..) |item, index| {
        if (item != .object) {
            diag.set("credits[{d}] is not an object", .{index});
            return error.InvalidField;
        }
        var entry = Entry{ .path = "" };
        var fields = item.object.iterator();
        while (fields.next()) |field| {
            const key = field.key_ptr.*;
            const value = field.value_ptr.*;
            if (value != .string) {
                diag.set("credits[{d}].{s} must be a string", .{ index, key });
                return error.InvalidField;
            }
            if (std.mem.eql(u8, key, "path")) {
                entry.path = value.string;
            } else if (std.mem.eql(u8, key, "title")) {
                entry.title = value.string;
            } else if (std.mem.eql(u8, key, "author")) {
                entry.author = value.string;
            } else if (std.mem.eql(u8, key, "source")) {
                entry.source = value.string;
            } else if (std.mem.eql(u8, key, "license")) {
                entry.license = value.string;
            } else if (std.mem.eql(u8, key, "attribution")) {
                entry.attribution = value.string;
            } else {
                diag.set("credits[{d}]: unknown key \"{s}\" (path, title, author, source, license, attribution)", .{ index, key });
                return error.InvalidField;
            }
        }
        if (entry.path.len == 0) {
            diag.set("credits[{d}] has no path", .{index});
            return error.InvalidField;
        }
        var path_buffer: [asset_path.max_path_len]u8 = undefined;
        if (normalizePath(&path_buffer, entry.path)) |canonical| {
            if (credits.find(canonical) != null) {
                diag.set("credits[{d}]: {s} is recorded twice", .{ index, canonical });
                return error.InvalidField;
            }
        }
        var inner = Diag{};
        credits.set(entry, &inner) catch |err| {
            diag.set("credits[{d}]: {s}", .{ index, inner.message() });
            return err;
        };
    }
    return credits;
}

fn writeJson(writer: *std.Io.Writer, entries: []const Entry) std.json.Stringify.Error!void {
    var out: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try out.beginObject();
    try out.objectField("credits");
    try out.beginArray();
    for (entries) |entry| {
        try out.beginObject();
        try out.objectField("path");
        try out.write(entry.path);
        inline for (.{ "title", "author", "source", "license", "attribution" }) |field| {
            const text = @field(entry, field);
            if (text.len > 0) {
                try out.objectField(field);
                try out.write(text);
            }
        }
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
    try writer.writeByte('\n');
}

/// The first line of every generated `CREDITS.md`; `check` knows a file it
/// wrote by it.
pub const markdown_banner = "<!-- Generated by zigame from credits.json: edit that file, or run `zigame asset <dir> credit`. -->";

fn writeMarkdown(writer: *std.Io.Writer, entries: []const Entry, game: []const u8) std.Io.Writer.Error!void {
    try writer.print("{s}\n\n# Credits\n\n", .{markdown_banner});
    if (game.len > 0) {
        try writer.print("{s} uses the work of these people, on these terms.\n", .{game});
    } else {
        try writer.writeAll("This game uses the work of these people, on these terms.\n");
    }
    for (entries) |entry| {
        try writer.print("\n## {s}\n\n", .{entry.displayTitle()});
        if (entry.isFolder()) {
            try writer.print("- Files: every file under `{s}`\n", .{entry.path});
        } else {
            try writer.print("- File: `{s}`\n", .{entry.path});
        }
        if (entry.author.len > 0) try writer.print("- By: {s}\n", .{entry.author});
        if (entry.source.len > 0) try writer.print("- Source: {s}\n", .{entry.source});
        if (entry.licenseInfo()) |license| {
            if (license.url.len > 0) {
                try writer.print("- Licence: {s} ({s}) — {s}\n", .{ license.name, license.id, license.url });
            } else {
                try writer.print("- Licence: {s}\n", .{license.name});
            }
        } else {
            try writer.writeAll("- Licence: not recorded\n");
        }
        if (entry.attribution.len > 0) try writer.print("- Attribution: {s}\n", .{entry.attribution});
    }
}

// ─── The project's files ─────────────────────────────────────────────────────

pub const ReadError = ParseError || error{
    /// `credits.json` exists and could not be read (or is too large).
    Unreadable,
};

/// The project's records: none when there is no `credits.json`; an error
/// naming the record when there is one and it is wrong.
pub fn read(allocator: Allocator, project: *const project_mod.Project, diag: *Diag) ReadError!Credits {
    const bytes = project.readFile(allocator, file_name, max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return Credits.init(allocator),
        else => {
            diag.set("cannot read {s} ({s})", .{ file_name, @errorName(err) });
            return error.Unreadable;
        },
    };
    defer allocator.free(bytes);
    return parse(allocator, bytes, diag);
}

/// Write `credits.json` and regenerate `CREDITS.md` from it. With no records
/// left both files go: a project that credits nothing carries neither.
pub fn write(allocator: Allocator, project: *const project_mod.Project, credits: *const Credits) !void {
    if (credits.entries.items.len == 0) {
        inline for (.{ file_name, markdown_name }) |name| {
            const absolute = try project.resolve(allocator, name);
            defer allocator.free(absolute);
            std.Io.Dir.cwd().deleteFile(blocking_io.io(), absolute) catch {};
        }
        return;
    }
    const json = try credits.encode(allocator);
    defer allocator.free(json);
    try project.writeFile(file_name, json);
    const markdown = try credits.renderMarkdown(allocator, project.manifest().name);
    defer allocator.free(markdown);
    try project.writeFile(markdown_name, markdown);
}

// ─── Reading a kit's own licence file ────────────────────────────────────────

/// Whether `name` (a file's base name) is a kit's licence text: `License.txt`,
/// `LICENSE`, `licence.md`, `COPYING`, any case.
pub fn isLicenseFileName(name: []const u8) bool {
    const stem_end = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    const extension = name[stem_end..];
    if (extension.len > 0 and !std.ascii.eqlIgnoreCase(extension, ".txt") and !std.ascii.eqlIgnoreCase(extension, ".md")) return false;
    const stem = name[0..stem_end];
    const known = [_][]const u8{ "license", "licence", "copying", "license-cc0", "licence-cc0" };
    for (known) |word| {
        if (std.ascii.eqlIgnoreCase(stem, word)) return true;
    }
    return false;
}

/// The one licence a kit's licence file names, or null when it names none or
/// more than one (a guess is worse than asking). Read by the URL or the name a
/// licence text carries: Kenney's and Quaternius' say "Creative Commons Zero,
/// CC0" and link creativecommons.org/publicdomain/zero.
pub fn detectLicense(text: []const u8) ?*const License {
    const Marker = struct { needle: []const u8, id: []const u8 };
    const markers = [_]Marker{
        .{ .needle = "publicdomain/zero", .id = "CC0-1.0" },
        .{ .needle = "creative commons zero", .id = "CC0-1.0" },
        .{ .needle = "cc0", .id = "CC0-1.0" },
        .{ .needle = "licenses/by-nc-sa/4.0", .id = "CC-BY-NC-SA-4.0" },
        .{ .needle = "licenses/by-nc/4.0", .id = "CC-BY-NC-4.0" },
        .{ .needle = "licenses/by-nc/3.0", .id = "CC-BY-NC-3.0" },
        .{ .needle = "licenses/by-sa/4.0", .id = "CC-BY-SA-4.0" },
        .{ .needle = "licenses/by-sa/3.0", .id = "CC-BY-SA-3.0" },
        .{ .needle = "licenses/by/4.0", .id = "CC-BY-4.0" },
        .{ .needle = "licenses/by/3.0", .id = "CC-BY-3.0" },
        .{ .needle = "attribution 4.0 international", .id = "CC-BY-4.0" },
        .{ .needle = "sil open font license", .id = "OFL-1.1" },
    };
    var found: ?*const License = null;
    for (markers) |marker| {
        if (std.ascii.findIgnoreCase(text, marker.needle) == null) continue;
        const license = findLicense(marker.id).?;
        if (found) |other| {
            if (other != license) return null;
        }
        found = license;
    }
    return found;
}

// ─── `zigame check` ──────────────────────────────────────────────────────────

/// The project's credits for `zigame check`, through `collector` (anything
/// with validate.zig's `add(severity, path, line, fmt, args)`):
///
/// - a `credits.json` that does not parse is an error naming the record;
/// - a record whose licence asks for credit and gives none is a warning;
/// - a record with no licence, a non-commercial licence, or a path naming
///   nothing in the project is a warning;
/// - a `CREDITS.md` that is not what `credits.json` generates is a warning.
pub fn checkProject(allocator: Allocator, project: *const project_mod.Project, collector: anytype) error{OutOfMemory}!void {
    var diag = Diag{};
    var credits = read(allocator, project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try collector.add(.err, file_name, null, "{s}", .{diag.message()});
            return;
        },
    };
    defer credits.deinit();
    for (credits.entries.items) |entry| {
        const exists = if (entry.isFolder()) project.exists(std.mem.trimEnd(u8, entry.path, "/")) else project.exists(entry.path);
        if (!exists) {
            try collector.add(.warn, file_name, null, "{s} is credited but not in the project", .{entry.path});
            continue;
        }
        const license = entry.licenseInfo() orelse {
            try collector.add(.warn, file_name, null, "{s} has no licence recorded (set one with `zigame asset <dir> credit {f} --license …`)", .{ entry.path, shell_word.ofProject(entry.path, "<file>") });
            continue;
        };
        if (entry.lacksAttribution()) {
            if (std.mem.eql(u8, license.id, "custom")) {
                try collector.add(.warn, file_name, null, "{s} is under custom terms and no attribution says what they are", .{entry.path});
            } else {
                try collector.add(.warn, file_name, null, "{s} is {s}, which needs attribution, and no author or attribution is recorded", .{ entry.path, license.id });
            }
        }
        if (!license.commercial) {
            try collector.add(.warn, file_name, null, "{s} is {s}: non-commercial, so a game that uses it cannot be sold", .{ entry.path, license.id });
        }
    }
    if (credits.entries.items.len == 0) return;
    const expected = try credits.renderMarkdown(allocator, project.manifest().name);
    defer allocator.free(expected);
    const on_disk = project.readFile(allocator, markdown_name, max_bytes * 4) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try collector.add(.warn, markdown_name, null, "missing; `zigame asset <dir> credit --refresh` writes it from credits.json", .{});
            return;
        },
    };
    defer allocator.free(on_disk);
    if (!std.mem.eql(u8, on_disk, expected)) {
        try collector.add(.warn, markdown_name, null, "out of date with credits.json; `zigame asset <dir> credit --refresh` writes it again", .{});
    }
}

test {
    _ = @import("credits_tests.zig");
}
