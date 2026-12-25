//! **"What changed", in words** — the line every checkpoint card carries
//!.
//!
//! "Turn 3 · 2 files changed" says nothing a person can check. What they want
//! is "Added Ball · changed Ground's Collider · new script bounce.lua", and a
//! list under it they can open. `compare` already answers that down to the
//! entity field (`scene_diff.zig`); this turns its answer into:
//!
//! - a **headline**: a few phrases, entities first (what the person sees in
//!   the picture), then scripts, assets, scenes, prefabs and everything else;
//! - **lines**: one per change — `+ Ball`, `- Lamp`,
//!   `~ Ball · Transform.position: [0, 1, 0] → [0, 5, 0]`, `+ scripts/bounce.lua`.
//!
//! Pure: a `Comparison`'s files and scenes in, arena strings out. No git, no
//! dvui — the editor draws it, and the tests read it as text.
const std = @import("std");
const history = @import("history.zig");
const scene_diff = @import("scene_diff.zig");

const Allocator = std.mem.Allocator;
const FileDiff = history.FileDiff;
const SceneDiff = scene_diff.SceneDiff;

/// Phrases the headline names before the rest become "+N more".
pub const max_phrases: usize = 4;
/// Names one phrase lists before the rest become "and N more".
pub const max_names: usize = 2;
/// Lines the list holds; past this `Summary.more` counts the rest.
pub const max_lines: usize = 40;
/// Bytes of one value a line shows (a whole component can be long).
pub const max_value: usize = 48;

/// One change, as a row of the expandable list.
pub const Line = struct {
    pub const Kind = enum { added, removed, changed };
    kind: Kind,
    /// "+ Ball", "- Lamp", "~ Ball · Transform.position: [0, 1, 0] → [0, 5, 0]".
    text: []const u8,
};

/// What one checkpoint (or any two revisions) changed, ready to draw.
pub const Summary = struct {
    /// "Added Ball · changed Ground's Collider · new script bounce.lua";
    /// "" when nothing differs.
    headline: []const u8 = "",
    /// Entities first (per scene: added, removed, then each changed field),
    /// then the files no entity line already tells.
    lines: []const Line = &.{},
    /// Changes past `max_lines`, not in `lines`.
    more: usize = 0,

    /// Every change the summary knows of, listed or not.
    pub fn count(self: Summary) usize {
        return self.lines.len + self.more;
    }

    /// Nothing differs.
    pub fn isEmpty(self: Summary) bool {
        return self.count() == 0;
    }
};

/// The summary of a `compare` answer. Every string is in `arena`.
pub fn fromComparison(arena: Allocator, comparison: history.Comparison) Allocator.Error!Summary {
    return build(arena, comparison.files, comparison.scenes);
}

/// The summary of a file-level diff and the entity-level diffs of the scenes
/// among it. Every string is in `arena`.
pub fn build(arena: Allocator, files: []const FileDiff, scenes: []const SceneDiff) Allocator.Error!Summary {
    const named: Summary = .{ .headline = try headline(arena, files, scenes) };
    return withLines(named, arena, files, scenes);
}

// ─── The headline ───────────────────────────────────────────────────────────

/// What kind of file a path is, as a person names it.
const Family = enum {
    script,
    asset,
    scene,
    prefab,
    screen,
    timeline,
    talk,
    quest,
    effect,
    other,

    fn of(path: []const u8) Family {
        if (std.mem.startsWith(u8, path, "scripts/")) return .script;
        if (std.mem.startsWith(u8, path, "assets/")) return .asset;
        if (std.mem.startsWith(u8, path, "scenes/")) return .scene;
        if (std.mem.startsWith(u8, path, "prefabs/")) return .prefab;
        if (std.mem.startsWith(u8, path, "ui/")) return .screen;
        if (std.mem.startsWith(u8, path, "timelines/")) return .timeline;
        if (std.mem.startsWith(u8, path, "talks/")) return .talk;
        if (std.mem.startsWith(u8, path, "quests/")) return .quest;
        if (std.mem.startsWith(u8, path, "effects/")) return .effect;
        return .other;
    }

    /// "script" / "scripts", as a noun after "new" or "edited".
    fn noun(self: Family, many: bool) []const u8 {
        return switch (self) {
            .script => if (many) "scripts" else "script",
            .asset => if (many) "assets" else "asset",
            .scene => if (many) "scenes" else "scene",
            .prefab => if (many) "prefabs" else "prefab",
            .screen => if (many) "screens" else "screen",
            .timeline => if (many) "time lines" else "time line",
            .talk => if (many) "conversations" else "conversation",
            .quest => if (many) "quests" else "quest",
            .effect => if (many) "effects" else "effect",
            .other => if (many) "files" else "file",
        };
    }
};

fn headline(arena: Allocator, files: []const FileDiff, scenes: []const SceneDiff) Allocator.Error![]const u8 {
    var phrases: std.ArrayList([]const u8) = .empty;

    // Entities, across every scene that changed.
    var added: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var changed: std.ArrayList(scene_diff.EntityChange) = .empty;
    var unreadable: usize = 0;
    for (scenes) |scene| {
        for (scene.added) |entity| try added.append(arena, entity.name);
        for (scene.removed) |entity| try removed.append(arena, entity.name);
        for (scene.changed) |entity| try changed.append(arena, entity);
        if (scene.note != null) unreadable += 1;
    }
    if (added.items.len > 0) try phrases.append(arena, try namesPhrase(arena, "added", added.items));
    if (removed.items.len > 0) try phrases.append(arena, try namesPhrase(arena, "removed", removed.items));
    if (changed.items.len == 1) {
        try phrases.append(arena, try oneEntityPhrase(arena, changed.items[0]));
    } else if (changed.items.len > 1) {
        const names = try arena.alloc([]const u8, changed.items.len);
        for (changed.items, names) |entity, *name| name.* = entity.name;
        try phrases.append(arena, try namesPhrase(arena, "changed", names));
    }
    if (unreadable > 0) {
        try phrases.append(arena, try std.fmt.allocPrint(arena, "{d} scene{s} not readable", .{ unreadable, plural(unreadable) }));
    }

    // Files, by family. A modified scene is already told by its entities.
    inline for (comptime std.enums.values(Family)) |family| {
        inline for (.{ FileDiff.Change.added, FileDiff.Change.modified, FileDiff.Change.removed }) |change| {
            if (!(family == .scene and change == .modified)) {
                if (try filesPhrase(arena, files, family, change)) |phrase| try phrases.append(arena, phrase);
            }
        }
    }

    if (phrases.items.len == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    const shown = @min(phrases.items.len, max_phrases);
    for (phrases.items[0..shown], 0..) |phrase, index| {
        if (index > 0) out.writer.writeAll(" · ") catch return error.OutOfMemory;
        if (index == 0 and phrase.len > 0) {
            // Sentence case: the first phrase starts the line.
            out.writer.writeByte(std.ascii.toUpper(phrase[0])) catch return error.OutOfMemory;
            out.writer.writeAll(phrase[1..]) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll(phrase) catch return error.OutOfMemory;
        }
    }
    if (phrases.items.len > shown) {
        out.writer.print(" · +{d} more", .{phrases.items.len - shown}) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// "added Ball", "added Ball and Ground", "added Ball, Ground and 3 more".
fn namesPhrase(arena: Allocator, verb: []const u8, names: []const []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll(verb) catch return error.OutOfMemory;
    writer.writeByte(' ') catch return error.OutOfMemory;
    if (names.len > max_names) {
        for (names[0..max_names], 0..) |name, index| {
            if (index > 0) writer.writeAll(", ") catch return error.OutOfMemory;
            writer.writeAll(entityName(name)) catch return error.OutOfMemory;
        }
        writer.print(" and {d} more", .{names.len - max_names}) catch return error.OutOfMemory;
    } else {
        for (names, 0..) |name, index| {
            if (index > 0) writer.writeAll(if (index == names.len - 1) " and " else ", ") catch return error.OutOfMemory;
            writer.writeAll(entityName(name)) catch return error.OutOfMemory;
        }
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// One changed entity, by what changed in it: "changed Ball's Transform",
/// "changed Ball's Transform and RigidBody", "changed Ball (4 parts)". The
/// entity's own name, parent and sibling order read as "name", "parent" and
/// "place in the tree".
fn oneEntityPhrase(arena: Allocator, entity: scene_diff.EntityChange) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (entity.fields) |field| {
        const part = partName(field);
        for (parts.items) |seen| {
            if (std.mem.eql(u8, seen, part)) break;
        } else try parts.append(arena, part);
    }
    const name = entityName(entity.name);
    return switch (parts.items.len) {
        0 => std.fmt.allocPrint(arena, "changed {s}", .{name}),
        1 => std.fmt.allocPrint(arena, "changed {s}'s {s}", .{ name, parts.items[0] }),
        2 => std.fmt.allocPrint(arena, "changed {s}'s {s} and {s}", .{ name, parts.items[0], parts.items[1] }),
        else => std.fmt.allocPrint(arena, "changed {s} ({d} parts)", .{ name, parts.items.len }),
    };
}

/// A component's name, or what an entity-level field is called.
fn partName(field: scene_diff.FieldChange) []const u8 {
    if (field.component.len > 0) return field.component;
    if (std.mem.eql(u8, field.field, "order")) return "place in the tree";
    return field.field;
}

/// "new script bounce.lua", "3 new scripts", "edited script spin.lua",
/// "deleted asset crate.png"; null when no file of that family changed that way.
fn filesPhrase(arena: Allocator, files: []const FileDiff, family: Family, change: FileDiff.Change) Allocator.Error!?[]const u8 {
    var matched: usize = 0;
    var first: []const u8 = "";
    for (files) |file| {
        if (file.change != change or Family.of(file.path) != family) continue;
        if (matched == 0) first = file.path;
        matched += 1;
    }
    if (matched == 0) return null;
    const verb = switch (change) {
        .added => "new",
        .modified => "edited",
        .removed => "deleted",
    };
    if (matched > 1) return try std.fmt.allocPrint(arena, "{d} {s} {s}", .{ matched, verb, family.noun(true) });
    // One file of the family: named. A file with no family of its own
    // (`project.json`) is named by its path, which is what a person knows it
    // by — after the verb, so sentence case never capitalizes a file name.
    if (family == .other) {
        return switch (change) {
            .added => try std.fmt.allocPrint(arena, "new file {s}", .{first}),
            .modified => try std.fmt.allocPrint(arena, "changed {s}", .{first}),
            .removed => try std.fmt.allocPrint(arena, "deleted {s}", .{first}),
        };
    }
    return try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ verb, family.noun(false), std.fs.path.basenamePosix(first) });
}

fn entityName(name: []const u8) []const u8 {
    return if (name.len > 0) name else "an entity";
}

fn plural(count_of: usize) []const u8 {
    return if (count_of == 1) "" else "s";
}

// ─── The lines ──────────────────────────────────────────────────────────────

const LineList = struct {
    arena: Allocator,
    items: std.ArrayList(Line) = .empty,
    more: usize = 0,

    fn add(self: *LineList, kind: Line.Kind, comptime format: []const u8, format_args: anytype) Allocator.Error!void {
        if (self.items.items.len == max_lines) {
            self.more += 1;
            return;
        }
        try self.items.append(self.arena, .{ .kind = kind, .text = try std.fmt.allocPrint(self.arena, format, format_args) });
    }
};

fn withLines(summary: Summary, arena: Allocator, files: []const FileDiff, scenes: []const SceneDiff) Allocator.Error!Summary {
    var list: LineList = .{ .arena = arena };
    // With more than one scene in the diff, each entity line says where it is.
    const name_scenes = scenes.len > 1;
    for (scenes) |scene| {
        const where = if (name_scenes) std.fs.path.basenamePosix(scene.path) else "";
        const open = if (name_scenes) " (" else "";
        const close = if (name_scenes) ")" else "";
        for (scene.added) |entity| try list.add(.added, "+ {s}{s}{s}{s}", .{ entityName(entity.name), open, where, close });
        for (scene.removed) |entity| try list.add(.removed, "- {s}{s}{s}{s}", .{ entityName(entity.name), open, where, close });
        for (scene.changed) |entity| {
            for (entity.fields) |field| {
                try list.add(.changed, "~ {s} · {s}{s}{s}: {s} → {s}{s}{s}{s}", .{
                    entityName(entity.name),
                    if (field.component.len > 0) field.component else "",
                    if (field.component.len > 0 and field.field.len > 0) "." else "",
                    if (field.field.len > 0) field.field else "",
                    clip(field.old orelse "-", max_value),
                    clip(field.new orelse "-", max_value),
                    open,
                    where,
                    close,
                });
            }
        }
        if (scene.note) |note| try list.add(.changed, "~ {s} ({s})", .{ scene.path, note });
    }
    for (files) |file| {
        if (file.change == .modified and Family.of(file.path) == .scene and sceneTold(scenes, file.path)) continue;
        switch (file.change) {
            .added => try list.add(.added, "+ {s}", .{file.path}),
            .removed => try list.add(.removed, "- {s}", .{file.path}),
            .modified => try list.add(.changed, "~ {s}", .{file.path}),
        }
    }
    var result = summary;
    result.lines = try list.items.toOwnedSlice(arena);
    result.more = list.more;
    return result;
}

/// The scene's entity diff already says what changed in it.
fn sceneTold(scenes: []const SceneDiff, path: []const u8) bool {
    for (scenes) |scene| {
        if (!std.mem.eql(u8, scene.path, path)) continue;
        return scene.added.len + scene.removed.len + scene.changed.len > 0 or scene.note != null;
    }
    return false;
}

/// `text` cut to `max` bytes at a code-point boundary.
fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut_at = max;
    while (cut_at > 0 and (text[cut_at] & 0xC0) == 0x80) cut_at -= 1;
    return text[0..cut_at];
}

test {
    _ = @import("change_summary_tests.zig");
}
