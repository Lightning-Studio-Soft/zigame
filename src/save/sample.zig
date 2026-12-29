//! **A project's sample saves** (docs/PROJECT_FORMAT.md -> "Sample saves"):
//! players' saved games kept in `tests/saves/`, which every later version of
//! the game, and of zigame, still has to open. This file says what a check of
//! one answers and finds what a load lost; `ops/sample_save_ops.zig` plays it.
//!
//! **A load goes on without what it has no place for**, because half a saved
//! game is worth more to a player than none, and says so only in the log. The
//! person who changes the game has to hear it before a player does. So a check
//! loads a sample the way the game does, and lays what the game would save
//! right then beside what the sample said (`compare`): a value that is gone,
//! or another, is a loss. Where the loader knows why, it says so as it reads
//! (`Losses`), and the comparison leaves that one alone.
//!
//! Pure: no I/O, no session.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const Entity = sparse_set.Entity;
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;

/// Where a project keeps them.
pub const folder = "tests/saves";

/// One thing a save said that the game does not have after loading it.
pub const Loss = struct {
    /// Whose it was: the entity's name in the save, or `entity 7`. "" for what
    /// is no entity's (a game variable, a player's progress).
    of: []const u8 = "",
    /// How many entities lost the same thing for the same reason.
    count: u32 = 1,
    /// `Health`, `Health.armor`, `self.state.coins`, `the variable stamina`;
    /// "" for the whole entity.
    what: []const u8 = "",
    why: []const u8,
};

/// What a sample is.
pub const Kind = enum {
    /// A saved game (`save.zig`).
    save,
    /// A player's progress (`progress.zig`).
    progress,
};

/// What one sample came to.
pub const Check = struct {
    /// Project-relative: `tests/saves/before.json`.
    file: []const u8,
    kind: Kind = .save,
    /// The zigame that wrote it, and the game's own version then; "" when it
    /// does not say.
    engine: []const u8 = "",
    version: []const u8 = "",
    /// The scene it was saved in.
    scene: []const u8 = "",
    /// Entities a save holds, levels a progress file does.
    holds: u32 = 0,
    /// Why it does not load at all; "" when it does.
    refused: []const u8 = "",
    lost: []const Loss = &.{},
    /// Losses past `Losses.most`.
    more_lost: usize = 0,
    /// What the scene starts with and the load takes away, because the save
    /// has no row for it: the player used it up, or the game has gained it
    /// since. What the save has under another key is lost instead.
    removed: []const []const u8 = &.{},
    /// The scripts that failed, from the game's start to the frames after the
    /// load.
    errors: []const []const u8 = &.{},

    /// Whether a player with this save finds everything they had.
    pub fn whole(self: Check) bool {
        return self.refused.len == 0 and self.lost.len == 0 and self.errors.len == 0;
    }
};

/// **What a load loses, as it is found**: the same thing of many entities is
/// one row with a count. Everything lives in `arena`.
pub const Losses = struct {
    arena: Allocator,
    list: std.ArrayList(Loss) = .empty,
    /// Different losses past `most`.
    more: usize = 0,
    /// The names of what the load takes away (`Check.removed`).
    removed: std.ArrayList([]const u8) = .empty,
    /// `what` and `why` of each row, to its place in `list`.
    seen: std.StringHashMapUnmanaged(usize) = .empty,
    /// `<saved id>/<what>` of what the loader gave its reason for.
    told: std.StringHashMapUnmanaged(void) = .empty,
    /// The scene's marked entities as the save found them, by id, and every
    /// name among them.
    own: std.AutoArrayHashMapUnmanaged(Entity, Own) = .empty,
    own_names: std.StringHashMapUnmanaged(void) = .empty,
    /// The scene's other entities that have a name, by id: no save holds one,
    /// and no load takes one away.
    unmarked: std.AutoArrayHashMapUnmanaged(Entity, []const u8) = .empty,
    /// The rows the load made an entity for, as the scene had none.
    made: std.ArrayList(Made) = .empty,

    /// Rows a check keeps of one sample.
    pub const most = 100;

    const Own = struct {
        name: []const u8,
        key: []const u8,
        /// The first entity under it that no save holds, and how many are.
        under: []const u8 = "",
        under_count: usize = 0,
        taken: bool = false,
        /// It is what a row was made anew for.
        again: bool = false,
    };

    const Made = struct { id: Entity, name: []const u8, key: []const u8, again: bool = false };

    pub fn add(self: *Losses, of: []const u8, what: []const u8, why: []const u8) error{OutOfMemory}!void {
        const key = try std.fmt.allocPrint(self.arena, "{s}\x00{s}", .{ what, why });
        const slot = try self.seen.getOrPut(self.arena, key);
        if (slot.found_existing) {
            if (slot.value_ptr.* < self.list.items.len) self.list.items[slot.value_ptr.*].count +|= 1;
            return;
        }
        slot.value_ptr.* = self.list.items.len;
        if (self.list.items.len == most) {
            slot.value_ptr.* = std.math.maxInt(usize);
            self.more += 1;
            return;
        }
        try self.list.append(self.arena, .{
            .of = try self.arena.dupe(u8, of),
            .what = key[0..what.len],
            .why = key[what.len + 1 ..],
        });
    }

    /// The loader leaves `what` of the saved entity `id` out, and says why.
    pub fn tell(self: *Losses, id: Entity, name: ?[]const u8, what: []const u8, why: []const u8) error{OutOfMemory}!void {
        try self.told.put(self.arena, try std.fmt.allocPrint(self.arena, "{d}/{s}", .{ id, what }), {});
        try self.add(try labelOf(self.arena, id, name), what, why);
    }

    /// `tell`, of what is no entity's.
    pub fn tellAll(self: *Losses, what: []const u8, why: []const u8) error{OutOfMemory}!void {
        try self.told.put(self.arena, try std.fmt.allocPrint(self.arena, "0/{s}", .{what}), {});
        try self.add("", what, why);
    }

    fn isTold(self: *const Losses, id: Entity, what: []const u8) bool {
        if (self.told.count() == 0) return false;
        var buffer: [160]u8 = undefined;
        return self.told.contains(std.fmt.bufPrint(&buffer, "{d}/{s}", .{ id, what }) catch return false);
    }

    /// The scene as it is before the load: what is marked in it, what is
    /// under each that no save holds, and the rest by name.
    pub fn before(self: *Losses, world: *const World) error{OutOfMemory}!void {
        var entities = world.entityIterator();
        while (entities.next()) |entity| {
            const name = try self.arena.dupe(u8, world.getName(entity) orelse "");
            const mark = world.getComponent(entity, components.Persist);
            if (mark == null or !mark.?.active) {
                if (name.len > 0) try self.unmarked.put(self.arena, entity, name);
                continue;
            }
            var own: Own = .{ .name = name, .key = try self.arena.dupe(u8, mark.?.getKey()) };
            for (world.getChildren(entity) orelse &.{}) |child| {
                if (world.getComponent(child, components.Persist)) |other| if (other.active) continue;
                if (own.under_count == 0) own.under = try self.arena.dupe(u8, try labelOf(self.arena, child, world.getName(child)));
                own.under_count += 1;
            }
            try self.own.put(self.arena, entity, own);
            try self.own_names.put(self.arena, own.name, {});
        }
    }

    /// The load destroys an entity of the scene the save has no row for.
    pub fn takenAway(self: *Losses, id: Entity) void {
        if (self.own.getPtr(id)) |own| own.taken = true;
    }

    /// The load makes an entity for the row `id`: the scene has none for it.
    pub fn madeAnew(self: *Losses, id: Entity, name: ?[]const u8, key: []const u8) error{OutOfMemory}!void {
        try self.made.append(self.arena, .{ .id = id, .name = try self.arena.dupe(u8, name orelse ""), .key = try self.arena.dupe(u8, key) });
    }

    /// The load puts the row `id` onto the scene's entity with that id. When
    /// no key says so, another name may be the same thing under a new one, but
    /// not where the scene has one of the row's name besides: then the ids are
    /// another scene's.
    pub fn putOnto(self: *Losses, id: Entity, name: ?[]const u8, key: []const u8) error{OutOfMemory}!void {
        const wanted = name orelse return;
        const onto = self.own.get(id) orelse return;
        if (key.len > 0 and std.mem.eql(u8, key, onto.key)) return;
        if (wanted.len == 0 or onto.name.len == 0 or std.mem.eql(u8, wanted, onto.name)) return;
        if (!self.own_names.contains(wanted)) return;
        try self.add(wanted, "", try std.fmt.allocPrint(self.arena, "a load puts it onto the scene's {s}, which has its id now ({d})", .{ onto.name, id }));
    }

    /// **What the load took away and made anew is one entity that a save no
    /// longer finds**: its key is another one now, or its id is. By its id
    /// when both have a key, or one name; an id alone may have gone to
    /// something else once the game destroyed the first. Else by its name,
    /// when the load made as many of that name as it took: for certain when
    /// both have a key, and else when something of the scene hangs on it. A
    /// thing the player picked up and dropped again has its name too.
    fn settle(self: *Losses) error{OutOfMemory}!void {
        for (self.made.items) |*row| {
            const own = self.own.getPtr(row.id) orelse continue;
            if (!own.taken or own.again) continue;
            const one_name = own.name.len > 0 and std.mem.eql(u8, row.name, own.name);
            if (one_name or (row.key.len > 0 and own.key.len > 0)) try self.tellAgain(row, own, row.id);
        }

        const Named = struct { taken: std.ArrayList(Entity) = .empty, rows: usize = 0, next: usize = 0 };
        var names: std.StringHashMapUnmanaged(Named) = .empty;
        for (self.own.keys(), self.own.values()) |id, own| {
            if (!own.taken or own.again or own.name.len == 0) continue;
            const slot = try names.getOrPut(self.arena, own.name);
            if (!slot.found_existing) slot.value_ptr.* = .{};
            try slot.value_ptr.taken.append(self.arena, id);
        }
        for (self.made.items) |row| if (!row.again) if (names.getPtr(row.name)) |named| {
            named.rows += 1;
        };
        for (self.made.items) |*row| {
            if (row.again) continue;
            const named = names.getPtr(row.name) orelse continue;
            if (named.rows != named.taken.items.len) continue;
            const id = named.taken.items[named.next];
            named.next += 1;
            const own = self.own.getPtr(id).?;
            if (own.under_count > 0 or (row.key.len > 0 and own.key.len > 0)) try self.tellAgain(row, own, id);
        }

        for (self.made.items) |*row| {
            if (row.again) continue;
            const id = self.besideIt(row.*) orelse continue;
            row.again = true;
            try self.add(row.name, "", try std.fmt.allocPrint(self.arena, "a load makes a second one beside the scene's own (entity {d}), which no save holds any more: its Persist is gone or off", .{id}));
        }

        for (self.own.keys(), self.own.values()) |id, own| {
            if (!own.taken or own.again) continue;
            const label = try labelOf(self.arena, id, own.name);
            const makes_one = if (names.get(own.name)) |named| named.rows > 0 else false;
            try self.removed.append(self.arena, if (makes_one) try std.fmt.allocPrint(self.arena, "{s} (the save makes one of its own)", .{label}) else label);
        }
    }

    /// The scene's entity that `row` was when it was saved, and that nothing
    /// marks now: the scene keeps it, and the row stands there too. By its id
    /// and its name; by its name alone for a row with a key, when there is one of
    /// each.
    fn besideIt(self: *const Losses, row: Made) ?Entity {
        if (row.name.len == 0) return null;
        if (self.unmarked.get(row.id)) |name| if (std.mem.eql(u8, name, row.name)) return row.id;
        if (row.key.len == 0) return null;
        var rows: usize = 0;
        for (self.made.items) |other| rows += @intFromBool(std.mem.eql(u8, other.name, row.name));
        if (rows != 1) return null;
        var found: ?Entity = null;
        for (self.unmarked.keys(), self.unmarked.values()) |id, name| {
            if (!std.mem.eql(u8, name, row.name)) continue;
            if (found != null) return null;
            found = id;
        }
        return found;
    }

    /// `own`, the scene's `id`, is what `row` was made anew for.
    fn tellAgain(self: *Losses, row: *Made, own: *Own, id: Entity) error{OutOfMemory}!void {
        row.again = true;
        own.again = true;
        var words: std.Io.Writer.Allocating = .init(self.arena);
        writeAgain(&words.writer, row.*, own.*, id) catch return error.OutOfMemory;
        try self.add(try labelOf(self.arena, row.id, row.name), "", words.written());
    }

    fn writeAgain(out: *std.Io.Writer, row: Made, own: Own, id: Entity) std.Io.Writer.Error!void {
        const one_name = own.name.len == 0 or std.mem.eql(u8, row.name, own.name);
        try out.print("a load takes the scene's {s} away and makes a new one", .{if (one_name) "own" else own.name});
        if (own.under_count > 0) try out.print(", without {s}", .{own.under});
        if (own.under_count > 1) try out.print(" and {d} more", .{own.under_count - 1});
        if (own.under_count > 0) try out.print(", which {s} under it in the scene", .{if (own.under_count > 1) "are" else "is"});
        const was = std.json.fmt(row.key, .{});
        const is = std.json.fmt(own.key, .{});
        if (std.mem.eql(u8, row.key, own.key)) {
            try out.print(": it was entity {d} and is {d} now, and ", .{ row.id, id });
            return if (own.key.len == 0) out.writeAll("has no key") else out.print("others have its key {f} too", .{is});
        }
        if (row.key.len == 0) return out.print(": it had no key and has {f} now", .{is});
        if (own.key.len == 0) return out.print(": its key was {f} and it has none now", .{was});
        try out.print(": its key was {f} and is {f} now", .{ was, is });
    }
};

/// What an entity is called for a person: its name, or its id.
pub fn labelOf(arena: Allocator, id: Entity, name: ?[]const u8) error{OutOfMemory}![]const u8 {
    if (name) |text| if (text.len > 0) return text;
    return std.fmt.allocPrint(arena, "entity {d}", .{id});
}

/// The id each saved entity went to (`save.RestoredExtras.by_saved`).
pub const Live = std.AutoHashMapUnmanaged(Entity, Entity);

/// **What `said` holds that `has` does not.** `said` is a saved game and `has`
/// what the game writes right after loading it, both parsed and in today's
/// format (`save.parse`). `said` may use names from before
/// (`ecs/old_name.zig`): the registry knows them.
pub fn compare(losses: *Losses, registry: *const ComponentRegistry, live: *const Live, said: Value, has: Value) error{OutOfMemory}!void {
    if (said != .object or has != .object) return;
    const before = said.object;
    const after = has.object;
    try losses.settle();
    var walk: Walk = .{ .losses = losses, .registry = registry, .live = live };
    try walk.variables(before, after);

    var now: Rows = try .in(losses.arena, after);
    var was: Rows = try .in(losses.arena, before);
    for (listIn(before, "entities")) |row| {
        if (row != .object) continue;
        const id = idOf(row.object.get("id")) orelse continue;
        walk.id = id;
        walk.of = try labelOf(losses.arena, id, textIn(row.object, "name"));
        const other = now.map.get(live.get(id) orelse id) orelse {
            try losses.add(walk.of, "", "the game does not save it after the load");
            continue;
        };
        try walk.entity(row.object, other);
    }

    if (objectIn(before, "script_states")) |states| {
        const others = objectIn(after, "script_states");
        var iterator = states.iterator();
        while (iterator.next()) |state| {
            if (isNothing(state.value_ptr.*)) continue;
            const id = std.fmt.parseInt(Entity, state.key_ptr.*, 10) catch continue;
            walk.of = try labelOf(losses.arena, id, was.nameOf(id));
            var buffer: [24]u8 = undefined;
            const key = std.fmt.bufPrint(&buffer, "{d}", .{live.get(id) orelse id}) catch unreachable;
            const other: Value = if (others) |map| map.get(key) orelse .null else .null;
            if (other == .null) {
                try losses.add(walk.of, "self.state", "no script of it is running after the load");
                continue;
            }
            try walk.below(&.{ .name = "self.state" }, state.value_ptr.*, other);
        }
    }

    for (listIn(before, "procgen")) |row| {
        if (row != .object) continue;
        const id = idOf(row.object.get("entity")) orelse continue;
        if (losses.isTold(id, ground_edits)) continue;
        const goes = live.get(id) orelse id;
        for (listIn(after, "procgen")) |other| {
            if (other == .object and idOf(other.object.get("entity")) == goes) break;
        } else try losses.add(try labelOf(losses.arena, id, was.nameOf(id)), ground_edits, "it has no such ground after the load");
    }
    if (textIn(before, "crowds")) |crowds| {
        const other = textIn(after, "crowds") orelse "";
        if (crowds.len > 0 and other.len == 0 and !losses.isTold(0, the_crowds)) {
            try losses.add("", the_crowds, "the game has none after the load");
        }
    }
}

/// What `Loss.what` calls a procedural world's saved edits, and the crowds.
pub const ground_edits = "the edits of its ground";
pub const the_crowds = "the crowds";
pub const changed_fur = "what scripts made of its fur";

/// **The same for a player's progress** (`progress.zig`): `has` is what the
/// game keeps of the file. A record of a scene `scenes.has` does not know is
/// lost too: no level shows it.
pub fn compareProgress(losses: *Losses, said: Value, has: Value, scenes: anytype) error{OutOfMemory}!void {
    if (said != .object or has != .object) return;
    var walk: Walk = .{ .losses = losses, .registry = undefined, .live = undefined };
    for (listIn(said.object, "levels")) |row| {
        if (row != .object) continue;
        const scene = textIn(row.object, "scene") orelse continue;
        const name = try std.fmt.allocPrint(losses.arena, "the record of {s}", .{scene});
        if (!scenes.has(scene)) {
            try losses.add("", name, "the game has no such scene");
            continue;
        }
        for (listIn(has.object, "levels")) |other| {
            if (other != .object) continue;
            if (!std.mem.eql(u8, textIn(other.object, "scene") orelse "", scene)) continue;
            try walk.below(&.{ .name = name }, row, other);
            break;
        } else try losses.add("", name, "the game does not keep it");
    }
    if (said.object.get("settings")) |settings| {
        try walk.below(&.{ .name = "settings" }, settings, has.object.get("settings") orelse .null);
    }
}

/// The entities of a document by id.
const Rows = struct {
    map: std.AutoHashMapUnmanaged(Entity, ObjectMap) = .empty,

    fn in(arena: Allocator, document: ObjectMap) error{OutOfMemory}!Rows {
        var self: Rows = .{};
        for (listIn(document, "entities")) |row| {
            if (row != .object) continue;
            const id = idOf(row.object.get("id")) orelse continue;
            const slot = try self.map.getOrPut(arena, id);
            if (!slot.found_existing) slot.value_ptr.* = row.object;
        }
        return self;
    }

    fn nameOf(self: *const Rows, id: Entity) ?[]const u8 {
        return textIn(self.map.get(id) orelse return null, "name");
    }
};

/// Where in a value the walk is. Printed only for a loss: a save is as large
/// as a player made it.
const Path = struct {
    up: ?*const Path = null,
    name: []const u8 = "",
    index: ?usize = null,

    fn write(self: *const Path, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.up) |up| {
            try up.write(out);
            if (self.index) |index| return out.print("[{d}]", .{index});
            try out.writeByte('.');
        }
        try out.writeAll(self.name);
    }
};

const Walk = struct {
    losses: *Losses,
    registry: *const ComponentRegistry,
    live: *const Live,
    /// The saved entity it is at.
    id: Entity = 0,
    of: []const u8 = "",

    fn variables(self: *Walk, before: ObjectMap, after: ObjectMap) error{OutOfMemory}!void {
        const meta = &components.variables_meta;
        const saved = objectIn(before, "variables") orelse return;
        const now = objectIn(after, "variables");
        var members = saved.iterator();
        while (members.next()) |member| {
            const table = meta.rowTable(member.key_ptr.*) orelse continue;
            if (serialization.saidAnew(saved, member.key_ptr.*, table)) continue;
            const rows = if (member.value_ptr.* == .array) member.value_ptr.array.items else continue;
            const others = if (now) |document| listIn(document, table.name) else &.{};
            for (rows, 0..) |row, index| {
                if (row != .object) continue;
                const name = try std.fmt.allocPrint(self.losses.arena, "the variable {s}", .{textIn(row.object, "name") orelse "?"});
                if (index >= others.len or others[index] != .object) {
                    try self.losses.add("", name, if (now == null) "the scene has no Variables" else "the game does not have it after the load");
                    continue;
                }
                try self.fields(&.{ .name = name }, table, row.object, others[index].object);
            }
        }
    }

    fn entity(self: *Walk, saved: ObjectMap, now: ObjectMap) error{OutOfMemory}!void {
        if (idOf(saved.get("parent"))) |parent| {
            if (idOf(now.get("parent")) != (self.live.get(parent) orelse parent)) {
                try self.losses.add(self.of, "its parent", "the entity it was under is not in the game after the load");
            }
        }
        const said = objectIn(saved, "components") orelse return;
        const has = objectIn(now, "components") orelse return;
        var members = said.iterator();
        while (members.next()) |member| {
            // One the game does not have, or refused, the loader has told.
            const meta = self.registry.getMetaByName(member.key_ptr.*) orelse continue;
            if (serialization.saidAnew(said, member.key_ptr.*, meta)) continue;
            // A load writes its key from the row (`save.readBy`).
            if (std.mem.eql(u8, meta.name, components.persist_meta.name)) continue;
            if (self.losses.isTold(self.id, meta.name)) continue;
            const path: Path = .{ .name = meta.name };
            const other = has.get(meta.name) orelse {
                try self.gone(&path);
                continue;
            };
            if (member.value_ptr.* != .object or other != .object) continue;
            try self.fields(&path, meta, member.value_ptr.object, other.object);
        }
    }

    /// The members of a component or of a row, by today's names. `known` is
    /// what describes them.
    fn fields(self: *Walk, path: *const Path, known: anytype, said: ObjectMap, has: ObjectMap) error{OutOfMemory}!void {
        var members = said.iterator();
        while (members.next()) |member| {
            const value = member.value_ptr.*;
            if (known.field(member.key_ptr.*)) |descriptor| {
                if (serialization.saidAnew(said, member.key_ptr.*, descriptor)) continue;
                const at: Path = .{ .up = path, .name = descriptor.name };
                const now = has.get(descriptor.name) orelse .null;
                switch (descriptor.field_type) {
                    .entity => try self.reference(&at, value),
                    .enum_field => {
                        const word = if (value == .string) descriptor.word(value.string) else null;
                        const text = if (word) |index| descriptor.enum_names[index] else continue;
                        if (now != .string or !std.mem.eql(u8, now.string, text)) try self.changed(&at, .{ .string = text }, now);
                    },
                    else => if (!isClipClock(known, descriptor)) try self.below(&at, value, now),
                }
                continue;
            }
            if (@TypeOf(known) == *const ComponentMeta) if (known.rowTable(member.key_ptr.*)) |table| {
                if (serialization.saidAnew(said, member.key_ptr.*, table)) continue;
                const at: Path = .{ .up = path, .name = table.name };
                const rows = if (value == .array) value.array.items else continue;
                const others = listIn(has, table.name);
                for (rows, 0..) |row, index| {
                    if (index >= others.len) {
                        try self.fewer(&at, rows.len, others.len);
                        break;
                    }
                    if (row != .object or others[index] != .object) continue;
                    try self.fields(&.{ .up = &at, .index = index }, table, row.object, others[index].object);
                }
                continue;
            };
            // A field the script on it declares.
            try self.below(&.{ .up = path, .name = member.key_ptr.* }, value, has.get(member.key_ptr.*) orelse .null);
        }
    }

    /// The clock of a looping clip has no end, and falls below 0 when the clip
    /// plays backwards; its field has a range, and a load holds it to that
    /// (`Diag.hold_range`). The player has the clip either way.
    fn isClipClock(known: anytype, descriptor: *const FieldDescriptor) bool {
        if (@TypeOf(known) != *const ComponentMeta) return false;
        return known.type_id == components.animator_meta.type_id and std.mem.eql(u8, descriptor.name, "time");
    }

    /// An entity a field points at: a load gives a saved entity another id
    /// when the scene has numbered its own anew, and the field keeps the old.
    fn reference(self: *Walk, path: *const Path, said: Value) error{OutOfMemory}!void {
        const target = idOf(said) orelse return;
        const goes = self.live.get(target) orelse return;
        if (goes == target) return;
        try self.say(path, "it points at entity {d}, which is entity {d} after the load", .{ target, goes });
    }

    /// Any value a script or a player made. As deep as the document at most,
    /// which the loader bounds (`util/json_depth.zig`).
    fn below(self: *Walk, path: *const Path, said: Value, has: Value) error{OutOfMemory}!void {
        switch (said) {
            .object => |members| {
                // An empty table is `{}` or `[]`, whichever a writer says.
                if (members.count() == 0) return;
                if (has != .object) return self.changed(path, said, has);
                var iterator = members.iterator();
                while (iterator.next()) |member| {
                    const at: Path = .{ .up = path, .name = member.key_ptr.* };
                    if (has.object.get(member.key_ptr.*)) |now| {
                        try self.below(&at, member.value_ptr.*, now);
                    } else if (!isNothing(member.value_ptr.*)) try self.gone(&at);
                }
            },
            .array => |array| {
                if (array.items.len == 0) return;
                if (has != .array) return self.changed(path, said, has);
                const others = has.array.items;
                for (array.items, 0..) |item, index| {
                    if (index >= others.len) return self.fewer(path, array.items.len, others.len);
                    try self.below(&.{ .up = path, .index = index }, item, others[index]);
                }
            },
            .null => if (has != .null) try self.changed(path, said, has),
            .bool => |flag| if (has != .bool or has.bool != flag) try self.changed(path, said, has),
            .string => |text| if (has != .string or !std.mem.eql(u8, has.string, text)) try self.changed(path, said, has),
            .integer, .float, .number_string => if (!sameNumber(said, has)) try self.changed(path, said, has),
        }
    }

    fn gone(self: *Walk, path: *const Path) error{OutOfMemory}!void {
        try self.say(path, "the game does not have it after the load", .{});
    }

    fn fewer(self: *Walk, path: *const Path, said: usize, has: usize) error{OutOfMemory}!void {
        try self.say(path, "it held {d} and holds {d} after the load", .{ said, has });
    }

    fn changed(self: *Walk, path: *const Path, said: Value, has: Value) error{OutOfMemory}!void {
        if (has == .null) return self.gone(path);
        var said_buffer: [shown_value]u8 = undefined;
        var has_buffer: [shown_value]u8 = undefined;
        try self.say(path, "it was {s} and is {s} after the load", .{ shown(&said_buffer, said), shown(&has_buffer, has) });
    }

    fn say(self: *Walk, path: *const Path, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        var what: std.Io.Writer.Allocating = .init(self.losses.arena);
        path.write(&what.writer) catch return error.OutOfMemory;
        try self.losses.add(self.of, what.written(), try std.fmt.allocPrint(self.losses.arena, format, args));
    }
};

/// How much of a value a sentence quotes.
const shown_value = 48;

/// `value` as JSON, cut to `buffer`.
fn shown(buffer: *[shown_value]u8, value: Value) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    std.json.Stringify.value(value, .{}, &writer) catch {
        // Cut before a character it holds half of.
        var end: usize = buffer.len - 3;
        while (end > 0 and buffer[end] & 0xC0 == 0x80) end -= 1;
        @memcpy(buffer[end..][0..3], "...");
        return buffer[0 .. end + 3];
    };
    return writer.buffered();
}

/// Two numbers a player would call the same: a component holds 32 bits of what
/// the file spells out.
fn sameNumber(said: Value, has: Value) bool {
    const before = numberOf(said) orelse return false;
    const after = numberOf(has) orelse return false;
    if (before == after) return true;
    const limit = std.math.floatMax(f32);
    if (@abs(before) > limit or @abs(after) > limit) return false;
    return @as(f32, @floatCast(before)) == @as(f32, @floatCast(after));
}

fn numberOf(value: Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

/// What a Lua table cannot tell from a member that is not there.
fn isNothing(value: Value) bool {
    return switch (value) {
        .null => true,
        .object => |members| members.count() == 0,
        .array => |array| array.items.len == 0,
        else => false,
    };
}

fn idOf(value: ?Value) ?Entity {
    const raw = value orelse return null;
    return if (raw == .integer) std.math.cast(Entity, raw.integer) else null;
}

fn listIn(object: ObjectMap, key: []const u8) []const Value {
    const value = object.get(key) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

fn objectIn(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn textIn(object: ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

// ─── In words ──────────────────────────────────────────────────────────────

/// One loss as a sentence: `Hero: Health: …`.
pub fn writeLoss(out: *std.Io.Writer, loss: Loss) std.Io.Writer.Error!void {
    if (loss.of.len > 0) {
        try out.writeAll(loss.of);
        if (loss.count > 1) try out.print(" and {d} more", .{loss.count - 1});
        try out.writeAll(": ");
    }
    if (loss.what.len > 0) try out.print("{s}: ", .{loss.what});
    try out.writeAll(loss.why);
}

/// **A check in words**, for a person: what the sample is, then a line for
/// each thing lost, at most `limit` of them.
pub fn writeWords(out: *std.Io.Writer, check: Check, limit: usize) std.Io.Writer.Error!void {
    try out.print("{s}: ", .{check.file});
    if (check.kind == .progress) {
        try out.print("a player's progress in {d} level{s}", .{ check.holds, plural(check.holds) });
    } else {
        try out.print("a saved game of {s}, {d} entit{s}", .{ if (check.scene.len > 0) check.scene else "no scene", check.holds, if (check.holds == 1) "y" else "ies" });
        if (check.engine.len > 0) try out.print(", by zigame {s}", .{check.engine});
        if (check.version.len > 0) try out.print(" (the game's {s})", .{check.version});
    }
    if (check.refused.len > 0) return out.print("\n  does not load: {s}\n", .{check.refused});
    try out.writeAll(if (check.whole()) ": loads whole\n" else "\n");
    for (check.lost[0..@min(check.lost.len, limit)]) |loss| {
        try out.writeAll("  lost: ");
        try writeLoss(out, loss);
        try out.writeByte('\n');
    }
    const hidden = check.lost.len -| limit + check.more_lost;
    if (hidden > 0) try out.print("  … and {d} more lost\n", .{hidden});
    for (check.errors) |problem| try out.print("  a script fails: {s}\n", .{problem});
    if (check.removed.len > 0) {
        try out.writeAll("  taken away, as the player used it up or the game has gained it since: ");
        for (check.removed[0..@min(check.removed.len, limit)], 0..) |name, index| {
            try out.print("{s}{s}", .{ if (index > 0) ", " else "", name });
        }
        if (check.removed.len > limit) try out.print(" and {d} more", .{check.removed.len - limit});
        try out.writeByte('\n');
    }
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

test {
    _ = @import("sample_tests.zig");
}
