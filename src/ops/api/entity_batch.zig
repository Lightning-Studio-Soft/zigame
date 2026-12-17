//! The ops contract's types for reading and changing many entities in one call
//! (docs/PROJECT_FORMAT.md → "Many entities in one call"): `get_entities` answers many
//! entities with their components' fields, `edit_entities` applies a list of edits all or
//! nothing. An agent that looped over `get_entity` and `set_component` made one round trip,
//! one card in the chat and one answer to re-read per entity.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Entity = api.Entity;
const freeArena = api.freeArena;

/// **Entities by what they are**, not by id (`ops/entity_select.zig`): every
/// key given must hold. An `edit_entities` row may carry one instead of
/// `entity`, and `get_entities` takes one too.
pub const EntitySelector = struct {
    /// Entities whose `Tag` is exactly this ("" any).
    tag: []const u8 = "",
    /// Entities named exactly this ("" any).
    name: []const u8 = "",
    /// The root of every instance of this prefab file ("" any).
    prefab: []const u8 = "",
    /// The copies this Spawner made; they are live only while the game plays.
    spawner: ?Entity = null,
    /// Entities holding this component ("" any).
    has: []const u8 = "",
};

/// The keys of a selector, in a row or in `get_entities`' arguments.
pub const selector_keys = [_][]const u8{ "where", "prefab", "spawner", "has" };

/// Whether `key` is one of `selector_keys`.
pub fn isSelectorKey(key: []const u8) bool {
    for (selector_keys) |known| {
        if (std.mem.eql(u8, known, key)) return true;
    }
    return false;
}

/// Why a selector is refused, in words (`parseSelector`, `entity_select.matches`).
pub const SelectorWhy = struct {
    buffer: [320]u8 = undefined,
    len: usize = 0,

    /// The words.
    pub fn text(self: *const SelectorWhy) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn set(self: *SelectorWhy, comptime format: []const u8, format_args: anytype) error{Refused} {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // A message longer than the buffer is simply cut.
        writer.print(format, format_args) catch {};
        self.len = writer.buffered().len;
        return error.Refused;
    }
};

/// The selector in `object`'s keys, or null when it holds none of them.
pub fn parseSelector(object: std.json.ObjectMap, why: *SelectorWhy) error{Refused}!?EntitySelector {
    var selector: EntitySelector = .{};
    var found = false;
    if (object.get("where")) |value| {
        found = true;
        if (value != .object) return why.set("where is an object such as {{\"tag\": \"ball\"}} or {{\"name\": \"Coin\"}}", .{});
        var iter = value.object.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const said = switch (entry.value_ptr.*) {
                .string => |string| string,
                else => return why.set("where.{s} must be a string", .{key}),
            };
            if (std.mem.eql(u8, key, "tag")) {
                selector.tag = said;
            } else if (std.mem.eql(u8, key, "name")) {
                selector.name = said;
            } else return why.set("where.{s}: where takes tag and name", .{key});
        }
        if (selector.tag.len == 0 and selector.name.len == 0) return why.set("where names nothing: give a tag or a name", .{});
    }
    if (object.get("prefab")) |value| {
        found = true;
        selector.prefab = switch (value) {
            .string => |string| string,
            else => return why.set("prefab must be a prefab file such as \"prefabs/ball.json\"", .{}),
        };
    }
    if (object.get("spawner")) |value| {
        found = true;
        selector.spawner = switch (value) {
            .integer => |number| if (number < 0 or number > std.math.maxInt(Entity)) return why.set("spawner {d} is not an entity id", .{number}) else @as(Entity, @intCast(number)),
            else => return why.set("spawner must be an entity id (an integer)", .{}),
        };
    }
    if (object.get("has")) |value| {
        found = true;
        selector.has = switch (value) {
            .string => |string| string,
            else => return why.set("has must be a component name such as \"RigidBody\"", .{}),
        };
    }
    return if (found) selector else null;
}
/// `get_entities`: which entities, and how much of each.
pub const GetEntitiesRequest = struct {
    /// These entities, in this order. Empty: every entity, narrowed by `filter` and
    /// `component`, in id order.
    entities: []const Entity = &.{},
    /// Only entities whose name holds this, in any case ("" all).
    filter: []const u8 = "",
    /// Only entities that hold this component ("" all).
    component: []const u8 = "",
    /// Answer only these components of each entity (empty: every one it holds).
    components: []const []const u8 = &.{},
    /// Every field; false leaves out a field that holds its component's default.
    all_fields: bool = false,
    /// Skip this many of the matching entities (the next page).
    offset: usize = 0,
    /// Stop once the rows' JSON passes this many bytes, the first row always
    /// answered (the agent's page, `answer_budget.rows_chars`); 0 answers every
    /// row. Rows past the page are never written.
    budget: usize = 0,
    /// Only the entities this matches (null: no selector). With one, the read
    /// also says which fields differ among them (`differs`).
    select: ?EntitySelector = null,
};

/// Most ids one `get_entities` call takes (an id asked twice counts once).
pub const max_read_entities: usize = 4096;
/// Most component names one `get_entities` call takes.
pub const max_read_components: usize = 64;

/// One entity as `get_entities` answers it.
pub const EntityFields = struct {
    id: Entity,
    name: []const u8,
    parent: ?Entity,
    /// `{"Transform": {...}, ...}`, minified: the components asked for that it holds.
    components_json: []const u8,
};

/// What `get_entities` read. Free with `deinit`.
pub const EntitiesRead = struct {
    arena: *std.heap.ArenaAllocator,
    /// Every entity in the world (what `filter` and `component` narrowed).
    total: usize = 0,
    /// The entities that matched, every page of them.
    matched: usize = 0,
    /// Where `rows` starts among them (the request's `offset`, at most `matched`).
    offset: usize = 0,
    /// The page: from `offset`, as many as `budget` allows.
    rows: []const EntityFields = &.{},
    /// Ids asked for that are not alive, in the order asked.
    missing: []const Entity = &.{},
    /// With a selector: `Component.field` for every field not the same in all
    /// the rows, `Component (held by k of n)` for one only some hold.
    differs: []const []const u8 = &.{},
    /// Why the selector matched nothing ("" when it did, or there was none).
    refused: []const u8 = "",

    /// Free everything it holds.
    pub fn deinit(self: EntitiesRead) void {
        freeArena(self.arena);
    }
};

/// `edit_entities`: the rows.
pub const EditEntitiesRequest = struct {
    /// A JSON array of edits, applied in order. Each row holds the arguments of one
    /// single tool and `do` names which: `set_component` (the default: entity,
    /// component, fields), `remove_component` (entity, component), `rename` (entity,
    /// name), `destroy` (entity) or `spawn` (name, components, parent).
    edits_json: []const u8,
};

/// Most rows one `edit_entities` call takes.
pub const max_edit_rows: usize = 4096;

/// What `edit_entities` did. Free with `deinit`.
pub const EditedEntities = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing changed, naming the row (`edits[3]: entity 41 is not alive ...`); "" when
    /// every row applied. Every row is checked before any applies.
    refused: []const u8 = "",
    /// Rows applied.
    rows: usize = 0,
    /// Fields set by `set_component` rows, and components those rows added.
    fields_set: usize = 0,
    components_added: usize = 0,
    components_removed: usize = 0,
    renamed: usize = 0,
    /// Entities destroyed by `destroy` rows, their children not counted.
    destroyed: usize = 0,
    /// The entities `spawn` rows made, in row order.
    spawned: []const Entity = &.{},
    /// Distinct existing entities the rows changed.
    entities: usize = 0,
    /// What the doors add after the summary, or "": through the agent's door while
    /// the game plays, the rows that did not reach the scene Stop restores (a spawn
    /// or a destroy, as the single tools; a row the saved copy cannot take).
    note: []const u8 = "",

    /// Free everything it holds.
    pub fn deinit(self: EditedEntities) void {
        freeArena(self.arena);
    }

    /// The one line the doors answer: "set 452 fields on 140 entities; spawned 2 (41, 42)".
    pub fn summary(self: EditedEntities, allocator: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var text: std.Io.Writer.Allocating = .init(allocator);
        errdefer text.deinit();
        const writer = &text.writer;
        var parts: usize = 0;
        if (self.fields_set > 0) {
            writer.print("set {d} field{s}", .{ self.fields_set, plural(self.fields_set) }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (self.components_added > 0) {
            writer.print("{s}added {d} component{s}", .{ separator(parts), self.components_added, plural(self.components_added) }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (self.components_removed > 0) {
            writer.print("{s}removed {d} component{s}", .{ separator(parts), self.components_removed, plural(self.components_removed) }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (self.renamed > 0) {
            writer.print("{s}renamed {d}", .{ separator(parts), self.renamed }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (self.destroyed > 0) {
            writer.print("{s}destroyed {d} (with their children)", .{ separator(parts), self.destroyed }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (parts > 0) writer.print(" on {d} entit{s}", .{ self.entities, if (self.entities == 1) "y" else "ies" }) catch return error.OutOfMemory;
        if (self.spawned.len > 0) {
            writer.print("{s}spawned {d} (", .{ if (parts > 0) "; " else "", self.spawned.len }) catch return error.OutOfMemory;
            writeIds(writer, self.spawned) catch return error.OutOfMemory;
            writer.writeByte(')') catch return error.OutOfMemory;
            parts += 1;
        }
        if (parts == 0) writer.writeAll("nothing changed") catch return error.OutOfMemory;
        writer.print(", in {d} row{s}", .{ self.rows, plural(self.rows) }) catch return error.OutOfMemory;
        return text.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn plural(count: usize) []const u8 {
        return if (count == 1) "" else "s";
    }

    /// Every id, in row order, comma-separated: three or more that count up
    /// or down by one are written first-last ("41-74", "7-5": what a free
    /// list hands back), so a list of thousands stays short and complete.
    pub fn writeIds(writer: *std.Io.Writer, ids: []const Entity) std.Io.Writer.Error!void {
        var index: usize = 0;
        while (index < ids.len) {
            if (index > 0) try writer.writeAll(", ");
            const first = ids[index];
            var end = index + 1;
            if (end < ids.len and (ids[end] == first +% 1 or ids[end] == first -% 1)) {
                const step = ids[end] -% first;
                while (end + 1 < ids.len and ids[end + 1] == ids[end] +% step) end += 1;
                end += 1;
            }
            if (end - index >= 3) {
                try writer.print("{d}-{d}", .{ first, ids[end - 1] });
            } else {
                try writer.print("{d}", .{first});
                end = index + 1;
            }
            index = end;
        }
    }

    fn separator(parts: usize) []const u8 {
        return if (parts == 0) "" else ", ";
    }
};
