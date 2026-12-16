//! **Tag colours** — the colour a tag's chip is drawn in, in the editor's scene
//! tree (docs/PROJECT_FORMAT.md →
//! "`editor`").
//!
//! ```json
//! "editor": {
//!   "tag_colors": { "enemy": "red", "loot": "#c0c0c0" }
//! }
//! ```
//!
//! **A colour belongs to the tag NAME, project-wide — not to an entity.** A
//! `Tag` is a word a game groups things by (`Collectible.collector_tag`,
//! `Trigger.filter_tag`, `@enemy` in the tree's filter all match the word), so
//! "enemy is red" is a statement about the word: a new enemy spawned by a
//! `Spawner`, pasted from another level or written by the agent is red the
//! moment it has the tag, and recolouring the enemies is ONE edit rather than
//! one per entity. A per-entity field would let two "enemy" rows disagree, and
//! would put an editor preference into every scene file and every save. It is
//! a preference the next person working on this game should get, so it lives
//! beside the other project editor preferences (`snap`, `cameras`), and like
//! them it never reaches the game.
//!
//! **Every tag has a colour, saved or not.** A tag nobody coloured gets one of
//! the eight `palette` swatches, picked by a stable hash of the lower-cased
//! word, so the chips are told apart from the first frame and the same word is
//! the same colour in every project and every session. A saved entry is a
//! palette NAME (`red`) or a `#rrggbb` hex — the spellings `MeshRenderer`'s
//! material already accepts.
//!
//! **Theme-safe.** The palette is one lightness family, the one the design
//! system's status colours use (`destructive` `#E87070`, `warning`, `success`),
//! and the editor never paints the raw colour behind text: a chip is the
//! colour's TONAL surface with its tonal ink (`ds` `statusSoft` /
//! `onStatusSoft`, mixed towards the theme's own background), and a custom hex
//! whose ink would fall under 4.5:1 is inked in the theme's primary text
//! instead (`editor/tag_chip.zig`, tested per swatch).
//!
//! **Read leniently, written strictly** — the `editor_settings.zig` rule. A
//! hand-written entry the engine cannot use (`"coin": "chartreuse"`) reads as
//! that tag's automatic colour and never stops the project opening; `check`
//! says which entry and why (`problems`). Every write goes through
//! `setPatch`, which refuses anything the reader would have ignored.
//!
//! Pure data, no I/O: browser-clean like the rest of `project/`'s models.
const std = @import("std");

pub const Error = error{InvalidTagColor};

/// The key under `editor` in `project.json`.
pub const key = "tag_colors";

/// The longest tag a colour can be saved for: a `Tag` holds 31 bytes.
pub const max_tag_bytes: usize = 31;

/// A colour as three bytes.
pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    /// `#rrggbb`, lower case, into `buffer`.
    pub fn hex(self: Rgb, buffer: *[7]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "#{x:0>2}{x:0>2}{x:0>2}", .{ self.r, self.g, self.b }) catch unreachable;
    }

    fn of(value: u24) Rgb {
        return .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
    }
};

/// One named colour of the palette.
pub const Swatch = struct {
    name: []const u8,
    rgb: Rgb,
};

/// **The eight colours a tag can be given by name**, and the ones an
/// uncoloured tag is picked from. One lightness family — the design system's
/// status colours' — so a chip's tonal surface and ink clear 4.5:1 for every
/// one of them (`tag_chip_tests.zig` measures it). The order is part of the
/// format: `automatic` indexes it, so appending is safe and reordering
/// recolours every project's uncoloured tags.
pub const palette = [_]Swatch{
    .{ .name = "red", .rgb = .of(0xE87070) },
    .{ .name = "orange", .rgb = .of(0xF0A06A) },
    .{ .name = "yellow", .rgb = .of(0xE8C86D) },
    .{ .name = "green", .rgb = .of(0x6FCF97) },
    .{ .name = "teal", .rgb = .of(0x5FD0C8) },
    .{ .name = "blue", .rgb = .of(0x7CA8FF) },
    .{ .name = "purple", .rgb = .of(0xB69CFF) },
    .{ .name = "pink", .rgb = .of(0xF08CC8) },
};

/// The words a write accepts for "no saved colour": the tag goes back to its
/// automatic one.
pub fn meansAutomatic(color: []const u8) bool {
    return std.ascii.eqlIgnoreCase(color, "auto") or std.ascii.eqlIgnoreCase(color, "automatic");
}

/// The palette entry called `name` (any case), or null.
pub fn swatchNamed(name: []const u8) ?Swatch {
    for (palette) |swatch| {
        if (std.ascii.eqlIgnoreCase(swatch.name, name)) return swatch;
    }
    return null;
}

/// **A colour spelling**: a palette name (any case) or `#rrggbb` (any case).
/// Null for anything else — `#rgb`, a CSS name, an alpha.
pub fn parseColor(text: []const u8) ?Rgb {
    if (swatchNamed(text)) |swatch| return swatch.rgb;
    if (text.len != 7 or text[0] != '#') return null;
    const value = std.fmt.parseInt(u24, text[1..], 16) catch return null;
    return .of(value);
}

/// **The spelling a write stores**: a palette name in lower case, a hex as
/// `#rrggbb` in lower case — so the same colour typed two ways is the same
/// file. Null when `text` is not a colour.
pub fn normalized(buffer: *[7]u8, text: []const u8) ?[]const u8 {
    if (swatchNamed(text)) |swatch| return swatch.name;
    const rgb = parseColor(text) orelse return null;
    return rgb.hex(buffer);
}

/// **The colour a tag nobody coloured gets**: a palette swatch picked by the
/// FNV-1a hash of the word in lower case. Stable across sessions, projects and
/// machines, and the same for `Enemy` and `enemy` (which `@enemy` in the
/// tree's filter also treats as one).
pub fn automatic(tag: []const u8) Swatch {
    var hash: u32 = 0x811c9dc5;
    for (tag) |byte| {
        hash ^= std.ascii.toLower(byte);
        hash *%= 0x01000193;
    }
    return palette[hash % palette.len];
}

/// A tag a colour may be saved for: 1 … 31 bytes of valid UTF-8 with no
/// control characters — anything a `Tag` can hold.
pub fn validTag(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > max_tag_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(tag)) return false;
    for (tag) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// What one tag is drawn in.
pub const Resolved = struct {
    rgb: Rgb,
    /// The saved spelling (`red`, `#c0c0c0`), or the automatic swatch's name.
    /// Borrows from the manifest or from `palette`.
    color: []const u8,
    /// A usable entry for this tag is in `project.json`.
    saved: bool,
};

/// The `editor.tag_colors` object, or null when there is none (or it is not an
/// object — `problems` says so).
pub fn table(editor: ?std.json.Value) ?std.json.ObjectMap {
    const block = editor orelse return null;
    if (block != .object) return null;
    const colors = block.object.get(key) orelse return null;
    if (colors != .object) return null;
    return colors.object;
}

/// **The colour `tag` is drawn in**, from `Manifest.editor`. Lenient: an
/// entry that is not a colour reads as the tag's automatic colour.
pub fn resolve(editor: ?std.json.Value, tag: []const u8) Resolved {
    if (table(editor)) |colors| {
        if (colors.get(tag)) |value| {
            if (value == .string) {
                if (parseColor(value.string)) |rgb| return .{ .rgb = rgb, .color = value.string, .saved = true };
            }
        }
    }
    const swatch = automatic(tag);
    return .{ .rgb = swatch.rgb, .color = swatch.name, .saved = false };
}

/// **Check a `set_tag_color` request and wrap it for `project.json`.**
///
/// `color` is a palette name or `#rrggbb` (stored normalised), or null /
/// `auto` to remove the saved entry so the automatic colour applies again —
/// and removing the last one removes `tag_colors` itself, so the file lists
/// only what the project changed. `editor` is the CURRENT `editor` block (read
/// from the file, not the parsed manifest, so a hand edit is not lost).
/// Answers the merge patch `Project.manifestWithPatch` applies. Caller frees.
pub fn setPatch(
    allocator: std.mem.Allocator,
    editor: ?std.json.Value,
    tag: []const u8,
    color: ?[]const u8,
) (Error || error{OutOfMemory})![]u8 {
    if (!validTag(tag)) return error.InvalidTagColor;
    var buffer: [7]u8 = undefined;
    const stored: ?[]const u8 = if (color) |text| blk: {
        if (meansAutomatic(text)) break :blk null;
        break :blk normalized(&buffer, text) orelse return error.InvalidTagColor;
    } else null;

    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer };
    writePatch(&json, editor, tag, stored) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

fn writePatch(json: *std.json.Stringify, editor: ?std.json.Value, tag: []const u8, stored: ?[]const u8) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("editor");
    try json.beginObject();
    try json.objectField(key);
    if (stored == null and removesLast(editor, tag)) {
        try json.write(null);
    } else {
        try json.beginObject();
        try json.objectField(tag);
        try json.write(stored);
        try json.endObject();
    }
    try json.endObject();
    try json.endObject();
}

/// Removing `tag` leaves `tag_colors` with nothing in it (or it had nothing).
fn removesLast(editor: ?std.json.Value, tag: []const u8) bool {
    const colors = table(editor) orelse return true;
    var entries = colors.iterator();
    while (entries.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, tag)) return false;
    }
    return true;
}

/// Why one saved entry cannot be used.
pub const Problem = struct {
    pub const Kind = enum {
        /// `tag_colors` is there and is not an object.
        not_an_object,
        /// The key is not something a `Tag` can hold.
        bad_tag,
        /// The value is not a palette name or `#rrggbb`.
        bad_color,
    };

    kind: Kind,
    /// The entry's key ("" for `not_an_object`). Borrows from `editor`.
    tag: []const u8 = "",
    /// The entry's value when it is a string, else "".
    value: []const u8 = "",
};

/// **What `check` says about `editor.tag_colors`**: every entry the lenient
/// reader ignores, in file order, into `out`; answers how many (at most
/// `out.len`). Nothing here is an error — a bad entry only costs its tag the
/// saved colour — so `check` reports these as warnings.
pub fn problems(editor: ?std.json.Value, out: []Problem) usize {
    const block = editor orelse return 0;
    if (block != .object) return 0;
    const colors = block.object.get(key) orelse return 0;
    if (colors != .object) {
        if (out.len == 0) return 0;
        out[0] = .{ .kind = .not_an_object };
        return 1;
    }
    var count: usize = 0;
    var entries = colors.object.iterator();
    while (entries.next()) |entry| {
        if (count == out.len) break;
        const tag = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        const text: []const u8 = if (value == .string) value.string else "";
        if (!validTag(tag)) {
            out[count] = .{ .kind = .bad_tag, .tag = tag, .value = text };
            count += 1;
        } else if (value != .string or parseColor(value.string) == null) {
            out[count] = .{ .kind = .bad_color, .tag = tag, .value = text };
            count += 1;
        }
    }
    return count;
}

/// The palette's names, comma-separated — what an error message offers.
pub const palette_names = blk: {
    var text: []const u8 = "";
    for (palette, 0..) |swatch, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ swatch.name;
    }
    break :blk text;
};
