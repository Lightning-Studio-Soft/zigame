//! **Saved games** — the format, and what goes in one
//! (docs/PROJECT_FORMAT.md → "Saves").
//!
//! A save is the smallest honest answer to "put the game back where I was":
//! the scene's **game variables** (score, lives, keys — the `Variables`
//! component), how far its **quests** are (`Quests`, only written by a scene that
//! has them) and every entity carrying a **`Persist`** component, with all of
//! its components. Nothing else: a save is not a snapshot of the world
//! (`snapshots/` is, and it is a scene file), it is the handful of facts the
//! player earned.
//!
//! ```json
//! {
//!   "zigame_save": 1,
//!   "engine": "1.0.0",
//!   "project": "My Game",
//!   "scene": "scenes/main.json",
//!   "playtime": 91.4,
//!   "variables": { "vars": [ { "name": "coins", "number": 7, ... } ] },
//!   "quests": { "tracked": "harbour", "quests": [ { "name": "harbour", "state": "on", "steps": "ff02" } ] },
//!   "entities": [ { "id": 3, "key": "player", "name": "Player", "parent": null,
//!                   "components": { "Transform": { ... }, "Health": { ... } } } ]
//! }
//! ```
//!
//! **Deterministic bytes.** There is no timestamp and no ordering by anything
//! but entity id, so saving the same state twice writes the same file — which
//! is what lets a test assert on it and a person read a `git diff` of one.
//! "When was this written" comes from the filesystem, in `list_saves`.
//!
//! **Numbered.** `zigame_save` is the document's number: an older save is
//! brought forward as it is read (`project/formats.zig`), and a newer one is
//! refused by name rather than half-read. Unknown keys are ignored, so a field
//! added later still loads in an older build.
//!
//! Loading applies the document onto the LIVE world: every entity in the save
//! is found by id and the same `Persist.key`, or by a key only it has (or
//! created with that id), each of its components applied as a partial update;
//! a `Persist` entity the save does not mention is destroyed, because it did
//! not exist when the player saved.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const json_depth = @import("../util/json_depth.zig");
const formats = @import("../project/formats.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const Told = @import("../nav/told.zig").Told;
const device_names = @import("../package/name.zig");
const sample = @import("sample.zig");

const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Entity = sparse_set.Entity;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

const log = @import("../util/log.zig").scoped(.save);

/// The document's number. An older one is brought to it as it is read, and a
/// newer one is refused (`project/formats.zig`). A field that is new needs no
/// step (what a save does not say keeps its default); one whose meaning
/// changed does.
pub const version: u32 = formats.released(.save);
const fur_codec = @import("../fur/codec.zig");
const fur_edits = @import("../fur/edits.zig");
const fur_pack = @import("../fur/pack.zig");
const jobs = @import("../util/jobs.zig");
const blocking_io = @import("../util/blocking_io.zig");

/// Longest slot name. It is a file name, so it stays short and boring.
pub const max_slot_len: usize = 48;

/// The folder saves live in, under the project or the per-user data directory.
pub const dir_name = "saves";

/// The one name in that folder that is not a slot: the player's progress
/// (`progress.zig` holds the same name as `progress.reserved_slot`).
pub const reserved_slot = "progress";

/// Largest save file there is. All of it but the changed coats has to fit in `max_plain_bytes`: what is read of a file
/// becomes many times as large in memory, and a coat's text doesn't.
pub const max_bytes: usize = 64 * 1024 * 1024;
pub const max_plain_bytes: usize = 8 * 1024 * 1024;
/// What the changed coats of one save may take once they are unpacked.
pub const max_coat_bytes: usize = 256 * 1024 * 1024;

/// How a save is larger than one may be.
pub const Over = enum {
    in_all,
    without_coats,
    coats,

    pub fn describe(self: Over) []const u8 {
        return switch (self) {
            .in_all => comptime words("the save", max_bytes),
            .without_coats => comptime words("the save without its changed fur", max_plain_bytes),
            .coats => comptime words("the changed fur in the save, unpacked,", max_coat_bytes),
        };
    }

    fn words(comptime what: []const u8, comptime limit: usize) []const u8 {
        return std.fmt.comptimePrint("{s} would take more than {d} MiB, and no such save can be loaded", .{ what, limit / (1024 * 1024) });
    }
};

/// How `text` is larger than a save may be; null for one that isn't. Whoever writes a save asks before it takes the
/// place of another, and `read` asks before it parses one: what one writes, the other reads.
pub fn over(text: []const u8) ?Over {
    if (text.len > max_bytes) return .in_all;
    var coats: usize = 0;
    var unpacked: usize = 0;
    var strings: Strings = .{ .text = text };
    while (strings.next()) |found| {
        if (!std.mem.eql(u8, found.key, "fur")) continue;
        coats += found.value.len;
        unpacked +|= fur_codec.unpackedBytes(found.value);
    }
    if (text.len - coats > max_plain_bytes) return .without_coats;
    return if (unpacked > max_coat_bytes) .coats else null;
}

/// The strings that stand behind a key, without parsing the rest.
const Strings = struct {
    text: []const u8,
    at: usize = 0,

    const Found = struct { key: []const u8, value: []const u8 };

    fn next(self: *Strings) ?Found {
        var key: ?[]const u8 = null;
        while (std.mem.indexOfScalarPos(u8, self.text, self.at, '"')) |quote| {
            // Between a key and its string there is nothing but the colon.
            if (key != null and std.mem.trim(u8, self.text[self.at..quote], " \t\r\n:").len > 0) key = null;
            const end = self.endOf(quote + 1) orelse break;
            const string = self.text[quote + 1 .. end];
            self.at = end + 1;
            if (key) |name| return .{ .key = name, .value = string };
            const behind = std.mem.indexOfNonePos(u8, self.text, self.at, " \t\r\n") orelse break;
            key = if (self.text[behind] == ':') string else null;
        }
        self.at = self.text.len;
        return null;
    }

    /// Where the string that starts at `from` ends.
    fn endOf(self: *const Strings, from: usize) ?usize {
        var start = from;
        while (true) {
            const quote = std.mem.indexOfScalarPos(u8, self.text, start, '"') orelse return null;
            var slashes: usize = 0;
            while (quote - slashes > from and self.text[quote - slashes - 1] == '\\') slashes += 1;
            if (slashes % 2 == 0) return quote;
            start = quote + 1;
        }
    }
};

pub const Error = error{
    /// The slot name is empty, too long, or is a path rather than a name.
    InvalidSlot,
    /// The file is not a save document.
    NotASave,
    /// Written by a newer engine than this one.
    UnsupportedVersion,
    /// A row is not what the format says it is.
    Malformed,
    /// Larger than a save may be (`over`).
    TooLarge,
    OutOfMemory,
};

/// Whether `slot` is a name this engine will write. Letters, digits, `.`, `-`
/// and `_` only: a slot is a FILE, and a path is refused rather than resolved,
/// so no save can ever be written outside `saves/`. `progress` is not a slot:
/// it is the player's progress file beside them (`progress.zig`), which no
/// save may overwrite and the slot picker must never list — in any letters,
/// since `PROGRESS.json` is that file on Windows' and macOS' file systems.
/// Nor is a Windows device name (`con`, `nul`, `com1`, also as `con.x`):
/// `con.json` is the console there, not a file.
pub fn slotIsValid(slot: []const u8) bool {
    if (slot.len == 0 or slot.len > max_slot_len) return false;
    if (slot[0] == '.') return false;
    if (std.ascii.eqlIgnoreCase(slot, reserved_slot)) return false;
    const stem = slot[0 .. std.mem.indexOfScalar(u8, slot, '.') orelse slot.len];
    if (device_names.isReserved(stem)) return false;
    for (slot) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '_';
        if (!ok) return false;
    }
    return true;
}

/// `saves/<slot>.json`, written into `buffer`. The caller has already checked
/// the slot.
pub fn relativePath(buffer: []u8, slot: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}.json", .{ dir_name, slot }) catch buffer[0..0];
}

/// The slot a file name is for, or null when it is not a save file.
pub fn slotFromFileName(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, ".json")) return null;
    const slot = name[0 .. name.len - ".json".len];
    if (!slotIsValid(slot)) return null;
    return slot;
}

// ─── Writing ───────────────────────────────────────────────────────────────

/// What the header carries besides the state itself.
pub const Header = struct {
    engine: []const u8 = @import("../version.zig").engine,
    project: []const u8 = "",
    /// The game's own version (`version` in its project.json), so that a later
    /// one knows whose save it reads (`zigame.save.on_load`). Not written
    /// while the game has none.
    version: []const u8 = "",
    /// The scene the save was made in, so loading it in another one can say so.
    scene: []const u8 = "",
    /// Simulated seconds of play.
    playtime: f64 = 0,
};

/// One procedural world's edit log carried alongside a save.
pub const ProcgenSave = struct {
    entity: Entity,
    /// `EditLog.toJson` text (raw JSON object `{"version":1,"edits":[...]}`).
    edits_json: []const u8,
};

/// Optional non-ECS simulation state carried in a save file (omitted when empty
/// so saves without them stay byte-identical).
pub const Extras = struct {
    /// Pre-serialized deterministic JSON object mapping entity ID string -> Lua `self.state`.
    script_states_json: ?[]const u8 = null,
    /// Procedural worlds with live voxel edits (sorted by entity id).
    procgen: []const ProcgenSave = &.{},
    /// Base64-encoded `Crowds.serialize` bytes when the scene has active crowds.
    crowds_b64: ?[]const u8 = null,
    /// What the agents among the saved entities have told, by entity id.
    agents: []const Told = &.{},
};

/// Saved entity ID -> live entity ID resolved during `readWith`.
pub const EntityMapping = struct {
    saved: Entity,
    live: Entity,
};

/// Optional non-ECS data extracted by `readWith`. Caller releases with `deinit`.
pub const RestoredExtras = struct {
    allocator: std.mem.Allocator,
    mappings: []EntityMapping = &.{},
    script_states_json: ?[]u8 = null,
    procgen: []ProcgenSave = &.{},
    crowds_b64: ?[]u8 = null,
    /// By their saved ids.
    agents: []Told = &.{},
    /// Saved ID -> the live ID of its first mapping, so `resolve` is one
    /// lookup rather than a walk of every mapping (filled by `readWith`).
    by_saved: std.AutoHashMapUnmanaged(Entity, Entity) = .empty,

    pub fn deinit(self: *RestoredExtras) void {
        self.by_saved.deinit(self.allocator);
        if (self.mappings.len != 0) self.allocator.free(self.mappings);
        if (self.script_states_json) |text| self.allocator.free(text);
        for (self.procgen) |entry| self.allocator.free(entry.edits_json);
        if (self.procgen.len != 0) self.allocator.free(self.procgen);
        if (self.crowds_b64) |text| self.allocator.free(text);
        if (self.agents.len != 0) self.allocator.free(self.agents);
        self.* = .{ .allocator = self.allocator };
    }

    /// Resolve a saved entity ID to its live entity ID (falling back to `saved`).
    pub fn resolve(self: *const RestoredExtras, saved: Entity) Entity {
        if (self.by_saved.count() != 0) return self.by_saved.get(saved) orelse saved;
        for (self.mappings) |pair| {
            if (pair.saved == saved) return pair.live;
        }
        return saved;
    }
};

/// The whole save document for `world`, as pretty-printed JSON with a trailing
/// newline. Caller frees. Deterministic: entities in id order, components in
/// registry order, no clock anywhere.
pub fn write(
    allocator: std.mem.Allocator,
    world: *const World,
    registry: *const ComponentRegistry,
    header: Header,
) error{OutOfMemory}![]u8 {
    return writeWith(allocator, world, registry, header, .{});
}

/// `write`, plus optional script states, procgen edit logs, and crowd state.
pub fn writeWith(
    allocator: std.mem.Allocator,
    world: *const World,
    registry: *const ComponentRegistry,
    header: Header,
    extras: Extras,
) error{OutOfMemory}![]u8 {
    // Entities in ID order, not in the order the world happens to hold them:
    // loading a save destroys and re-creates entities, so iteration order after
    // a load is not the order before one, and "the same state writes the same
    // bytes" would be false for exactly the case that matters.
    var marked: std.ArrayList(Entity) = .empty;
    defer marked.deinit(allocator);
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const persist = world.getComponent(entity, components.Persist) orelse continue;
        if (!persist.active) continue;
        try marked.append(allocator, entity);
    }
    std.mem.sort(Entity, marked.items, {}, lessThanEntity);

    var coats = try Coats.of(allocator, world, marked.items);
    defer coats.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.ensureUnusedCapacity(coats.bytes + 4096);
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeDocument(&jws, world, registry, header, marked.items, &coats, extras) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The text of every changed coat among those that are saved. Packing one takes as long as all the rest of a save, so
/// several are packed side by side.
const Coats = struct {
    rows: []Row = &.{},
    bytes: usize = 0,

    const Row = struct {
        entity: Entity,
        patch: *const fur_edits.Patch,
        text: error{OutOfMemory}![]u8 = &.{},
    };
    /// The workers don't share the caller's.
    const worker_allocator = std.heap.page_allocator;

    fn of(allocator: std.mem.Allocator, world: *const World, marked: []const Entity) error{OutOfMemory}!Coats {
        if (world.fur_edits.by_entity.count() == 0) return .{};
        var rows: std.ArrayList(Row) = .empty;
        errdefer rows.deinit(allocator);
        for (marked) |entity| {
            const patch = world.fur_edits.by_entity.getPtr(entity) orelse continue;
            // One of other pictures than it wears now is not on it.
            if (fur_codec.layout(world, entity) != patch.key or fur_pack.countOf(patch) == 0) continue;
            try rows.append(allocator, .{ .entity = entity, .patch = patch });
        }
        var self: Coats = .{ .rows = try rows.toOwnedSlice(allocator) };
        errdefer self.deinit(allocator);
        self.pack(allocator);
        for (self.rows) |*row| self.bytes += (try row.text).len + 32;
        return self;
    }

    fn pack(self: *Coats, allocator: std.mem.Allocator) void {
        const count = self.rows.len;
        if (count > 1) {
            const threads: u32 = @min(count, jobs.defaultThreadCount());
            if (jobs.Pool.init(allocator, blocking_io.io(), threads)) |made| {
                var pool = made;
                defer pool.deinit();
                return pool.run(count, @intCast(@min(count, std.math.maxInt(u32))), self, packSome);
            } else |_| {}
        }
        self.packSome(0, 0, count);
    }

    fn packSome(self: *Coats, _: u32, start: usize, end: usize) void {
        for (self.rows[start..end]) |*row| row.text = fur_codec.encode(worker_allocator, row.patch);
    }

    /// In the order of `marked`, which is by id.
    fn get(self: *const Coats, entity: Entity) ?[]const u8 {
        const at = std.sort.binarySearch(Row, self.rows, entity, struct {
            fn compare(wanted: Entity, row: Row) std.math.Order {
                return std.math.order(wanted, row.entity);
            }
        }.compare) orelse return null;
        return self.rows[at].text catch null;
    }

    fn deinit(self: *Coats, allocator: std.mem.Allocator) void {
        for (self.rows) |*row| {
            const text = row.text catch continue;
            if (text.len > 0) worker_allocator.free(text);
        }
        allocator.free(self.rows);
    }
};

fn lessThanEntity(_: void, left: Entity, right: Entity) bool {
    return left < right;
}

fn writeDocument(
    jws: *Stringify,
    world: *const World,
    registry: *const ComponentRegistry,
    header: Header,
    marked: []const Entity,
    coats: *const Coats,
    extras: Extras,
) Stringify.Error!void {
    try jws.beginObject();
    try formats.write(jws, .save);
    try jws.objectField("engine");
    try jws.write(header.engine);
    try jws.objectField("project");
    try jws.write(header.project);
    if (header.version.len > 0) {
        try jws.objectField("version");
        try jws.write(header.version);
    }
    try jws.objectField("scene");
    try jws.write(header.scene);
    try jws.objectField("playtime");
    try jws.write(header.playtime);
    if (floating_origin.stateOf(world)) |state| {
        try jws.objectField("origin");
        try jws.write(.{ .x = state.origin[0], .y = state.origin[1], .z = state.origin[2], .cell = state.cell });
    }

    try jws.objectField("variables");
    if (findVariables(world)) |entity| {
        const meta = &components.variables_meta;
        const ptr = world.getComponentByMeta(entity, meta) orelse unreachable;
        try serialization.writeComponent(jws, meta, ptr);
    } else {
        try jws.write(null);
    }
    if (components.quests_mod.table(world)) |quests| {
        try jws.objectField("quests");
        try serialization.writeComponent(jws, &components.quests_meta, @ptrCast(quests));
    }

    try jws.objectField("entities");
    try jws.beginArray();
    for (marked) |entity| {
        const persist = world.getComponent(entity, components.Persist) orelse continue;
        try jws.beginObject();
        try jws.objectField("id");
        try jws.write(entity);
        try jws.objectField("key");
        try serialization.writeText(jws, persist.getKey());
        try jws.objectField("name");
        try serialization.writeText(jws, world.getName(entity));
        try jws.objectField("parent");
        try jws.write(world.getParent(entity));
        try jws.objectField("components");
        try serialization.writeComponents(jws, world, registry, entity);
        if (coats.get(entity)) |text| {
            try jws.objectField("fur");
            try jws.beginWriteRaw();
            try jws.writer.print("\"{s}\"", .{text});
            jws.endWriteRaw();
        }
        try jws.endObject();
    }
    try jws.endArray();

    if (extras.script_states_json) |json_text| {
        if (json_text.len > 0) {
            try jws.objectField("script_states");
            try jws.beginWriteRaw();
            try jws.writer.writeAll(json_text);
            jws.endWriteRaw();
        }
    }
    if (extras.procgen.len > 0) {
        try jws.objectField("procgen");
        try jws.beginArray();
        for (extras.procgen) |entry| {
            try jws.beginObject();
            try jws.objectField("entity");
            try jws.write(entry.entity);
            try jws.objectField("edits");
            try jws.write(entry.edits_json);
            try jws.endObject();
        }
        try jws.endArray();
    }
    if (extras.crowds_b64) |encoded| {
        if (encoded.len > 0) {
            try jws.objectField("crowds");
            try jws.write(encoded);
        }
    }
    if (extras.agents.len > 0) {
        try jws.objectField("agents");
        try jws.write(extras.agents);
    }
    try jws.endObject();
}

/// The entity holding the scene's `Variables` (the lowest id, so a scene with
/// two behaves the same way twice), or null.
pub fn findVariables(world: *const World) ?Entity {
    var found: ?Entity = null;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (world.getComponentByMeta(entity, &components.variables_meta) == null) continue;
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

// ─── Reading ───────────────────────────────────────────────────────────────

/// What a save says about itself, without applying it — what `list_saves`
/// shows.
pub const Summary = struct {
    version: u32 = 0,
    engine: []const u8 = "",
    project: []const u8 = "",
    /// The game's own version then; "" when the save does not say.
    game_version: []const u8 = "",
    scene: []const u8 = "",
    playtime: f64 = 0,
    entities: u32 = 0,
    variables: u32 = 0,
    /// Where the scene's floating origin was: what the positions are counted from. Null when the
    /// scene has none, and in a save of zigame 1.0.
    origin: ?floating_origin.Place = null,
};

/// A save as this zigame would have written it: parsed, and brought forward
/// from an older format. Lives in `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Error!Value {
    if (over(text)) |how| if (how != .coats) return error.TooLarge;
    if (json_depth.exceeds(text, json_depth.max_depth)) return error.NotASave;
    const written = std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotASave,
    };
    return .{ .object = try documentOf(arena, written) };
}

/// Read the header and the counts, without touching the world. The returned
/// strings point INTO `text`, so keep it alive (or copy them).
pub fn summarize(allocator: std.mem.Allocator, text: []const u8) Error!Summary {
    // The same doors as `readWith`: what load refuses, the list says.
    if (over(text)) |how| if (how != .coats) return error.TooLarge;
    if (json_depth.exceeds(text, json_depth.max_depth)) return error.NotASave;
    var parsed = std.json.parseFromSlice(Value, allocator, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotASave,
    };
    defer parsed.deinit();
    const object = try documentOf(parsed.arena.allocator(), parsed.value);

    var summary = Summary{ .version = formats.numberIn(.save, parsed.value) catch return error.NotASave };
    summary.engine = try dupeField(allocator, object, "engine");
    summary.project = try dupeField(allocator, object, "project");
    summary.game_version = try dupeField(allocator, object, "version");
    summary.scene = try dupeField(allocator, object, "scene");
    if (object.get("playtime")) |value| summary.playtime = playtimeOf(value);
    if (object.get("origin")) |value| summary.origin = originOf(value);
    if (object.get("entities")) |value| switch (value) {
        .array => |array| summary.entities = std.math.cast(u32, array.items.len) orelse std.math.maxInt(u32),
        else => {},
    };
    if (object.get("variables")) |value| switch (value) {
        .object => |vars| {
            if (vars.get("vars")) |rows| switch (rows) {
                .array => |array| summary.variables = std.math.cast(u32, array.items.len) orelse std.math.maxInt(u32),
                else => {},
            };
        },
        else => {},
    };
    return summary;
}

fn originOf(value: Value) ?floating_origin.Place {
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    var cells: floating_origin.Cells = undefined;
    for (&cells, [_][]const u8{ "x", "y", "z" }) |*cell, axis| {
        cell.* = switch (object.get(axis) orelse return null) {
            .integer => |whole| std.math.cast(i32, whole) orelse return null,
            else => return null,
        };
    }
    const cell: f32 = switch (object.get("cell") orelse return null) {
        .integer => |whole| @floatFromInt(whole),
        .float => |number| @floatCast(number),
        else => return null,
    };
    return .{ .cells = cells, .cell = floating_origin.sanitisedCell(cell) };
}

fn dupeField(allocator: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) error{OutOfMemory}![]const u8 {
    const value = object.get(key) orelse return "";
    return switch (value) {
        .string => |text| try allocator.dupe(u8, text),
        else => "",
    };
}

/// Free the strings `summarize` allocated.
pub fn freeSummary(allocator: std.mem.Allocator, summary: Summary) void {
    if (summary.engine.len != 0) allocator.free(summary.engine);
    if (summary.project.len != 0) allocator.free(summary.project);
    if (summary.game_version.len != 0) allocator.free(summary.game_version);
    if (summary.scene.len != 0) allocator.free(summary.scene);
}

/// What `read` did, for the log line and the tests.
pub const Applied = struct {
    /// Entities the save restored or created.
    restored: u32 = 0,
    /// Entities it had to create because they were gone.
    created: u32 = 0,
    /// `Persist` entities destroyed because the save did not know them.
    removed: u32 = 0,
    /// The scene the save was made in. A fixed buffer rather than a slice: the
    /// parsed document is freed before `read` returns, so a slice into it would
    /// dangle (which is exactly what the first run of this code did).
    scene_buffer: [max_scene_len + 1]u8 = @splat(0),
    scene_len: u8 = 0,
    /// Simulated seconds of play recorded in the save.
    playtime: f64 = 0,

    /// The scene the save was made in ("" when it names none).
    pub fn scene(self: *const Applied) []const u8 {
        return self.scene_buffer[0..self.scene_len];
    }
};

/// Longest scene path an `Applied` carries back.
pub const max_scene_len: usize = 127;

/// **Apply a save onto the live world.** Variables come back, every entity in
/// the document is restored (matched by id when its `Persist.key` is the same,
/// else by a key only it has, else re-created, never overwriting an unrelated
/// non-Persist entity), parent links are restored, and a `Persist` entity the
/// document does not mention is destroyed.
pub fn read(
    allocator: std.mem.Allocator,
    world: *World,
    registry: *const ComponentRegistry,
    text: []const u8,
) Error!Applied {
    return readWith(allocator, world, registry, text, null);
}

/// `read`, also returning resolved entity ID mappings and optional extra state
/// (`script_states`, `procgen`, `crowds`, `agents`) into `out_extras`.
pub fn readWith(
    allocator: std.mem.Allocator,
    world: *World,
    registry: *const ComponentRegistry,
    text: []const u8,
    out_extras: ?*RestoredExtras,
) Error!Applied {
    return readBy(allocator, world, registry, text, .{ .extras = out_extras });
}

/// How `readBy` puts a save back.
pub const Options = struct {
    /// Whether a row and a live entity need the same `Persist.key` to be one:
    /// `strict_save_keys` in `project/behaviour.zig`. Without it, it is
    /// 1.0.0's way in all four places that ask, so a game finished on 1.0.0
    /// loads its players' saves as it always did: no key stands for any key, a
    /// row that is re-created may take the id of an entity this load destroyed,
    /// and one whose own `Persist` says it is not saved stays so.
    strict_keys: bool = true,
    /// Whether a variable the save does not know has the scene's value, which is
    /// `keep_new_variables` in `project/behaviour.zig`. 1.0.0 took it away.
    keep_new_variables: bool = true,
    /// The variables as the scene has them; null when they still are as they
    /// were before the load.
    start: ?*const components.Variables = null,
    /// The quests as the scene has them; null when they still are as they were
    /// before the load.
    start_quests: ?*const components.Quests = null,
    /// Where `readWith`'s extras go.
    extras: ?*RestoredExtras = null,
    /// Told what the load leaves out, and why (a check of a sample save).
    lost: ?*sample.Losses = null,
};

/// `read`, the way `options` says.
pub fn readBy(
    allocator: std.mem.Allocator,
    world: *World,
    registry: *const ComponentRegistry,
    text: []const u8,
    options: Options,
) Error!Applied {
    // `script_states` is written back out below with std's `Stringify`, which
    // holds 256 levels under safety checks (one more indexed out of bounds)
    // and recurses in every build: a stranger's 300-deep save took the
    // process down. No save this engine writes nests past `max_depth` (a
    // script's state stops at 32 tables), so a deeper one is not a save.
    if (over(text)) |how| if (how != .coats) return error.TooLarge;
    if (json_depth.exceeds(text, json_depth.max_depth)) return error.NotASave;
    var parsed = std.json.parseFromSlice(Value, allocator, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotASave,
    };
    defer parsed.deinit();
    const object = try documentOf(parsed.arena.allocator(), parsed.value);

    var applied = Applied{};
    if (object.get("scene")) |value| switch (value) {
        .string => |scene| {
            const length = @min(scene.len, max_scene_len);
            @memcpy(applied.scene_buffer[0..length], scene[0..length]);
            applied.scene_len = @intCast(length);
        },
        else => {},
    };
    if (object.get("playtime")) |value| applied.playtime = playtimeOf(value);

    // The variables first: a reaction row that reads one during the same frame
    // sees the loaded value, not the one it is replacing.
    const had: ?components.Variables = if (components.variables_mod.tableConst(world)) |table| table.* else null;
    if (object.get("variables")) |value| switch (value) {
        .object => try applyVariables(world, registry, value),
        .null => {},
        else => return error.Malformed,
    };

    const none = [_]Value{};
    const entities: []const Value = if (object.get("entities")) |value| switch (value) {
        .array => |array| array.items,
        .null => &none,
        else => return error.Malformed,
    } else &none;

    // Every lookup below goes through tables built once: an 8 MiB save holds
    // ~330k entities, and walking the document (or the world) once per
    // entity was a hang on load (`Matcher`).
    var matcher: Matcher = .{ .strict = options.strict_keys };
    defer matcher.deinit(allocator);
    try matcher.indexSaved(allocator, entities);
    try matcher.countLive(allocator, world);

    if (options.lost) |lost| try lost.before(world);

    // Everything marked `Persist` that this save does not carry is gone: it did
    // not exist when the player saved. Collected first, because creating
    // entities below would otherwise be walked into.
    var doomed: std.ArrayList(Entity) = .empty;
    defer doomed.deinit(allocator);
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const mark = world.getComponent(entity, components.Persist) orelse continue;
        // `active = false` means "not part of a saved game at all", so it is
        // out of the sweep as well as out of the file — the alternative is
        // that turning the flag off deletes the entity on the next load.
        if (!mark.active) continue;
        if (matcher.mentions(entity, mark.getKey())) continue;
        doomed.append(allocator, entity) catch return error.OutOfMemory;
    }
    for (doomed.items) |entity| {
        if (options.lost) |lost| lost.takenAway(entity);
        _ = world.destroyEntity(entity);
        applied.removed += 1;
    }
    // The live keys point into the component store, which the destroys just
    // moved: the candidates are taken afresh from what is left.
    try matcher.chainLive(allocator, world);

    var mappings: std.ArrayList(EntityMapping) = .empty;
    defer mappings.deinit(allocator);
    const ParentLink = struct { child: Entity, saved_parent: ?Entity };
    var parent_links: std.ArrayList(ParentLink) = .empty;
    defer parent_links.deinit(allocator);

    var fur_budget: usize = max_coat_bytes;
    for (entities) |entity_value| {
        const entity_object = switch (entity_value) {
            .object => |entity_object| entity_object,
            else => return error.Malformed,
        };
        const saved_id = entityId(entity_object, "id") orelse return error.Malformed;
        const saved_key = entityKey(entity_object);

        // Resolve target entity:
        // 1. Exact ID match on an unclaimed live `Persist` entity with the same
        //    key (`Matcher.same`).
        // 2. Unique `Persist.key` match on an unclaimed live `Persist` entity (survives scene renumbering).
        // 3. Re-create at `saved_id` if free, else allocate a fresh ID (never stomp a non-Persist entity).
        //
        // The same key, not a "compatible" one: an id is recycled, so a row
        // with no key at a keyed entity's id is most often a new entity that
        // took the id of one the game destroyed. Matched, it kept that
        // entity's name and components under its own (fuzz `save`).
        var live_id: Entity = undefined;
        var created_now = false;
        const exact_ok = world.isAlive(saved_id) and !matcher.claimed.contains(saved_id) and blk: {
            const mark = world.getComponent(saved_id, components.Persist) orelse break :blk false;
            break :blk matcher.same(saved_key, mark.getKey());
        };
        if (exact_ok) {
            live_id = saved_id;
            if (options.lost) |lost| try lost.putOnto(saved_id, rowName(entity_object), saved_key);
        } else if (saved_key.len > 0 and matcher.savedKeyCount(saved_key) == 1) {
            if (matcher.takeLiveByKey(saved_key)) |matched| {
                live_id = matched;
            } else {
                live_id = try createOrAlloc(world, saved_id, options.strict_keys);
                created_now = true;
            }
        } else {
            live_id = try createOrAlloc(world, saved_id, options.strict_keys);
            created_now = true;
        }

        if (created_now) {
            applied.created += 1;
            if (options.lost) |lost| try lost.madeAnew(saved_id, rowName(entity_object), saved_key);
            if (entity_object.get("name")) |name_value| switch (name_value) {
                .string => |name| world.setName(live_id, name) catch return error.OutOfMemory,
                else => {},
            };
        }
        mappings.append(allocator, .{ .saved = saved_id, .live = live_id }) catch return error.OutOfMemory;
        try matcher.claim(allocator, saved_id, live_id);
        if (entity_object.get("parent")) |parent_val| {
            switch (parent_val) {
                .null => parent_links.append(allocator, .{ .child = live_id, .saved_parent = null }) catch return error.OutOfMemory,
                .integer => |raw| if (raw >= 0 and raw <= serialization.max_entity_id) {
                    parent_links.append(allocator, .{ .child = live_id, .saved_parent = @intCast(raw) }) catch return error.OutOfMemory;
                },
                else => {},
            }
        }

        applied.restored += 1;
        try applyComponents(world, registry, live_id, entity_object, saved_id, options.lost);
        world.fur_edits.remove(world.allocator, live_id);
        if (entity_object.get("fur")) |encoded| furOf(world, live_id, encoded, &fur_budget) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // The rest of the save is worth having without it.
            log.warn("load: the changed fur of {s} (entity {d}) is left out, it has the one of its files ({s})", .{ world.getName(live_id) orelse "an entity", live_id, @errorName(err) });
            if (options.lost) |lost| try lost.tell(saved_id, world.getName(live_id), sample.changed_fur, @errorName(err));
        };
        // Every row's entity ends the load as an active `Persist` carrying
        // the row's `key`: that is what the row was matched by, and what the
        // writer writes the row from. A file whose `Persist` says another
        // key, says `active: false` or is missing (the engine writes none of
        // them) matched by one key here and by another on the next load, or
        // dropped the row from the next save so that a key once shared was
        // unique there: the next load found the scene's entity where this
        // one had re-created the row, its name and components came back with
        // it, and saving after the load wrote different bytes (fuzz `save`).
        const mark = world.getComponentMut(live_id, components.Persist) orelse blk: {
            if (!options.strict_keys) continue;
            world.setComponent(live_id, components.Persist, .{}) catch return error.OutOfMemory;
            break :blk world.getComponentMut(live_id, components.Persist) orelse unreachable;
        };
        mark.key = @splat(0);
        @memcpy(mark.key[0..saved_key.len], saved_key);
        mark.key_len = @intCast(saved_key.len);
        if (options.strict_keys) mark.active = true;
    }
    // After the rows: the table may be a `Persist` entity's, which has just
    // brought its own copy of it.
    if (options.start orelse if (had) |*before| before else null) |start| try keepNewVariables(world, start, options);

    // Second pass: restore parent-child hierarchy links now that all entities exist.
    for (parent_links.items) |link| {
        if (link.saved_parent) |saved_parent| {
            const live_parent: Entity = matcher.first_live.get(saved_parent) orelse saved_parent;
            if (world.isAlive(live_parent) and live_parent != link.child) {
                world.setParent(link.child, live_parent) catch {};
            }
        } else if (world.getParent(link.child) != null) {
            world.clearParent(link.child);
        }
    }

    // After the entities, so a table made for it takes no saved one's id.
    try applyQuests(world, registry, object.get("quests"), options.start_quests);

    if (options.extras) |extras| {
        extras.deinit();
        extras.mappings = mappings.toOwnedSlice(allocator) catch return error.OutOfMemory;
        extras.by_saved = matcher.first_live;
        matcher.first_live = .empty;
        if (object.get("script_states")) |ss_val| switch (ss_val) {
            .object => {
                var buf: std.Io.Writer.Allocating = .init(allocator);
                defer buf.deinit();
                var jws: Stringify = .{ .writer = &buf.writer };
                jws.write(ss_val) catch return error.OutOfMemory;
                extras.script_states_json = buf.toOwnedSlice() catch return error.OutOfMemory;
            },
            else => {},
        };
        if (object.get("procgen")) |pg_val| switch (pg_val) {
            .array => |arr| {
                var list: std.ArrayList(ProcgenSave) = .empty;
                errdefer {
                    for (list.items) |item| allocator.free(item.edits_json);
                    list.deinit(allocator);
                }
                for (arr.items) |item| {
                    const obj = switch (item) {
                        .object => |m| m,
                        else => continue,
                    };
                    const ent = entityId(obj, "entity") orelse continue;
                    const edits_str = switch (obj.get("edits") orelse continue) {
                        .string => |s| s,
                        else => continue,
                    };
                    const copy = allocator.dupe(u8, edits_str) catch return error.OutOfMemory;
                    list.append(allocator, .{ .entity = ent, .edits_json = copy }) catch {
                        allocator.free(copy);
                        return error.OutOfMemory;
                    };
                }
                extras.procgen = list.toOwnedSlice(allocator) catch return error.OutOfMemory;
            },
            else => {},
        };
        if (object.get("crowds")) |c_val| switch (c_val) {
            .string => |encoded| {
                if (encoded.len > 0) extras.crowds_b64 = allocator.dupe(u8, encoded) catch return error.OutOfMemory;
            },
            else => {},
        };
        if (object.get("agents")) |value| switch (value) {
            .array => |rows| {
                var list: std.ArrayList(Told) = .empty;
                errdefer list.deinit(allocator);
                for (rows.items) |*row| switch (row.*) {
                    .object => |*told| try list.append(allocator, .read(entityId(told.*, "entity") orelse continue, told)),
                    else => {},
                };
                extras.agents = try list.toOwnedSlice(allocator);
            },
            else => {},
        };
    }

    return applied;
}

/// A parsed save as this engine would have written it, in `arena` when an older
/// one had to be brought forward.
fn documentOf(arena: std.mem.Allocator, written: Value) Error!std.json.ObjectMap {
    if (written != .object) return error.NotASave;
    const document = formats.today(arena, .save, written) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => error.NotASave,
        error.NewerFile => error.UnsupportedVersion,
    };
    return if (document == .object) document.object else error.NotASave;
}

/// Seconds of play out of a save: a finite number, or 0. A `.number_string`
/// (std.json's form of a number past `i64`, which is how it reads back the
/// long integer it writes for a large float) is parsed like any other. Past
/// what the Session's `f32` clock holds is no playtime either: `1e300` became
/// `inf` there, and the next save wrote a number no reader takes back.
fn playtimeOf(value: Value) f64 {
    const seconds: f64 = switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string => |text| std.fmt.parseFloat(f64, text) catch 0,
        else => 0,
    };
    if (!std.math.isFinite(seconds) or @abs(seconds) > std.math.floatMax(f32)) return 0;
    return seconds;
}

fn entityId(object: std.json.ObjectMap, key: []const u8) ?Entity {
    const value = object.get(key) orelse return null;
    return switch (value) {
        // The scene format's bound: a save RE-CREATES the entities it names.
        .integer => |raw| if (raw >= 0 and raw <= serialization.max_entity_id) @intCast(raw) else null,
        else => null,
    };
}

/// A row's `components` applied onto `entity`, which the save calls `saved_id`.
fn applyComponents(world: *World, registry: *const ComponentRegistry, entity: Entity, row: std.json.ObjectMap, saved_id: Entity, lost: ?*sample.Losses) Error!void {
    const components_value = row.get("components") orelse return;
    const table = switch (components_value) {
        .object => |table| table,
        .null => return,
        else => return error.Malformed,
    };
    var component_iter = table.iterator();
    while (component_iter.next()) |entry| {
        const meta = registry.getMetaByName(entry.key_ptr.*) orelse {
            // A component this build does not have: an older save from a
            // newer game, or a component that was removed. Say so and keep
            // the rest of the entity rather than failing the whole load.
            log.warn("save: entity {d} has no component called \"{s}\" in this build; skipped", .{ entity, entry.key_ptr.* });
            if (lost) |losses| try losses.tell(saved_id, rowName(row), entry.key_ptr.*, "the game has no such component");
            continue;
        };
        if (serialization.saidAnew(table, entry.key_ptr.*, meta)) continue;
        const ptr = world.ensureComponentByMeta(entity, meta) catch return error.OutOfMemory;
        var diag = serialization.Diag{ .hold_range = true };
        serialization.applyComponentJsonRegistryDiag(registry, meta, ptr, entry.value_ptr.*, &diag) catch {
            log.warn("save: entity {d} {s}: {s}", .{ entity, meta.name, diag.message() });
            if (lost) |losses| {
                var words: [320]u8 = undefined;
                const why = std.fmt.bufPrint(&words, "{s}, so none of it is read", .{diag.message()}) catch diag.message();
                try losses.tell(saved_id, rowName(row), meta.name, why);
            }
        };
    }
}

/// What scripts had made of an entity's fur, as the save has it.
fn furOf(world: *World, entity: Entity, saved: Value, budget: *usize) !void {
    if (saved != .string) return error.Malformed;
    const key = fur_codec.layout(world, entity) orelse return error.NoFur;
    var patch = try fur_codec.decode(world.allocator, saved.string, key, budget);
    errdefer patch.deinit(world.allocator);
    _ = try world.fur_edits.put(world.allocator, entity, patch);
}

/// The row's own id when it is free, else an id no entity has had yet. Not a
/// recycled one: that can be the id of an entity this load just destroyed,
/// and the next load, finding the row's key at that entity's id, kept the
/// scene's entity for the row instead of re-creating it (fuzz `save`). Without
/// `unused_only` it is the world's next one, recycled or not.
fn createOrAlloc(world: *World, wanted: Entity, unused_only: bool) Error!Entity {
    if (!world.isAlive(wanted)) {
        if (world.createEntityWithId(wanted)) |_| {
            return wanted;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    const unused = world.entities.next;
    if (unused_only and unused <= serialization.max_entity_id) {
        if (world.createEntityWithId(unused)) |_| {
            return unused;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    // Past the bound a save can name, a recycled id is the one that loads.
    return world.createEntity() catch return error.OutOfMemory;
}

fn rowName(row: std.json.ObjectMap) ?[]const u8 {
    const value = row.get("name") orelse return null;
    return if (value == .string) value.string else null;
}

fn entityKey(object: std.json.ObjectMap) []const u8 {
    const value = object.get("key") orelse return "";
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

/// **How `readWith` matches saved rows to live entities, in linear time.**
/// Each table is built once, so a lookup per row is a hash probe rather than
/// a walk of the document or the world (an 8 MiB save holds ~330k entities:
/// the walks were O(N^2), the key match O(N^3)). It answers exactly what the
/// walks did: the same counts, the same first unclaimed entity per key.
const Matcher = struct {
    /// `Options.strict_keys`.
    strict: bool,
    /// Saved rows per non-empty `key` (every row of the document counts).
    saved_keys: std.StringHashMapUnmanaged(u32) = .empty,
    /// Saved ids, each with whether some row of that id has no key.
    saved_ids: std.AutoHashMapUnmanaged(Entity, bool) = .empty,
    /// The (id, key) pairs of the keyed saved rows.
    saved_pairs: std.HashMapUnmanaged(IdKey, void, IdKeyContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Live active `Persist` entities per non-empty key. The keys point into
    /// the component store: read only before anything is destroyed.
    live_keys: std.StringHashMapUnmanaged(u32) = .empty,
    /// Per key that one saved row carries: the live entities carrying it, in
    /// id order, as a chain through `chain_entity` / `chain_next`.
    live_chain: std.StringHashMapUnmanaged(Chain) = .empty,
    chain_entity: std.ArrayList(Entity) = .empty,
    chain_next: std.ArrayList(u32) = .empty,
    /// Live entities a saved row has taken.
    claimed: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Saved id -> the live id of its first mapping.
    first_live: std.AutoHashMapUnmanaged(Entity, Entity) = .empty,

    const IdKey = struct { id: Entity, key: []const u8 };
    const IdKeyContext = struct {
        pub fn hash(_: IdKeyContext, pair: IdKey) u64 {
            var hasher = std.hash.Wyhash.init(pair.id);
            hasher.update(pair.key);
            return hasher.final();
        }
        pub fn eql(_: IdKeyContext, a: IdKey, b: IdKey) bool {
            return a.id == b.id and std.mem.eql(u8, a.key, b.key);
        }
    };
    const Chain = struct { head: u32, tail: u32 };
    const end_of_chain = std.math.maxInt(u32);

    fn deinit(self: *Matcher, allocator: std.mem.Allocator) void {
        self.saved_keys.deinit(allocator);
        self.saved_ids.deinit(allocator);
        self.saved_pairs.deinit(allocator);
        self.live_keys.deinit(allocator);
        self.live_chain.deinit(allocator);
        self.chain_entity.deinit(allocator);
        self.chain_next.deinit(allocator);
        self.claimed.deinit(allocator);
        self.first_live.deinit(allocator);
    }

    fn indexSaved(self: *Matcher, allocator: std.mem.Allocator, entities: []const Value) Error!void {
        for (entities) |value| {
            const object = switch (value) {
                .object => |object| object,
                else => continue,
            };
            const key = entityKey(object);
            // A key no `Persist` holds is not one the engine wrote, and the
            // entity could not carry it after the load: refused before the
            // load destroys anything.
            if (key.len > components.persist_mod.max_key_len) return error.Malformed;
            if (key.len > 0) {
                const count = self.saved_keys.getOrPut(allocator, key) catch return error.OutOfMemory;
                count.value_ptr.* = if (count.found_existing) count.value_ptr.* +| 1 else 1;
            }
            const id = entityId(object, "id") orelse continue;
            const seen = self.saved_ids.getOrPut(allocator, id) catch return error.OutOfMemory;
            if (!seen.found_existing) seen.value_ptr.* = false;
            if (key.len == 0) {
                seen.value_ptr.* = true;
            } else {
                self.saved_pairs.put(allocator, .{ .id = id, .key = key }, {}) catch return error.OutOfMemory;
            }
        }
    }

    fn countLive(self: *Matcher, allocator: std.mem.Allocator, world: *const World) Error!void {
        for (world.entitiesWith(components.Persist)) |entity| {
            const mark = world.getComponent(entity, components.Persist) orelse continue;
            if (!mark.active or mark.key_len == 0) continue;
            const count = self.live_keys.getOrPut(allocator, mark.getKey()) catch return error.OutOfMemory;
            count.value_ptr.* = if (count.found_existing) count.value_ptr.* +| 1 else 1;
        }
    }

    /// Whether a row with `saved_key` is the live entity with its id, whose
    /// key is `live_key`.
    fn same(self: *const Matcher, saved_key: []const u8, live_key: []const u8) bool {
        if (!self.strict and (saved_key.len == 0 or live_key.len == 0)) return true;
        return std.mem.eql(u8, saved_key, live_key);
    }

    fn savedKeyCount(self: *const Matcher, key: []const u8) u32 {
        return self.saved_keys.get(key) orelse 0;
    }

    /// Whether the save carries the live `entity`: a row with its id and the
    /// same key (`same`), or its key is the only one of its kind on both sides.
    fn mentions(self: *const Matcher, entity: Entity, live_key: []const u8) bool {
        if (self.saved_ids.get(entity)) |has_unkeyed| {
            if (!self.strict and (live_key.len == 0 or has_unkeyed)) return true;
            const same_key = if (live_key.len == 0) has_unkeyed else self.saved_pairs.contains(.{ .id = entity, .key = live_key });
            if (same_key) return true;
        }
        return live_key.len > 0 and self.savedKeyCount(live_key) == 1 and (self.live_keys.get(live_key) orelse 0) == 1;
    }

    /// The live candidates for each key one saved row carries, in id order.
    /// The chain's keys are the document's strings, which outlive the loads.
    fn chainLive(self: *Matcher, allocator: std.mem.Allocator, world: *const World) Error!void {
        self.live_keys.clearAndFree(allocator);
        var iter = world.entityIterator();
        while (iter.next()) |entity| {
            const mark = world.getComponent(entity, components.Persist) orelse continue;
            if (!mark.active or mark.key_len == 0) continue;
            const saved = self.saved_keys.getEntry(mark.getKey()) orelse continue;
            if (saved.value_ptr.* != 1) continue;
            const at: u32 = @intCast(self.chain_entity.items.len);
            self.chain_entity.append(allocator, entity) catch return error.OutOfMemory;
            self.chain_next.append(allocator, end_of_chain) catch return error.OutOfMemory;
            const chain = self.live_chain.getOrPut(allocator, saved.key_ptr.*) catch return error.OutOfMemory;
            if (chain.found_existing) {
                self.chain_next.items[chain.value_ptr.tail] = at;
                chain.value_ptr.tail = at;
            } else {
                chain.value_ptr.* = .{ .head = at, .tail = at };
            }
        }
    }

    /// The first live entity carrying `key` that no row has taken yet.
    fn takeLiveByKey(self: *Matcher, key: []const u8) ?Entity {
        const chain = self.live_chain.getPtr(key) orelse return null;
        var at = chain.head;
        while (at != end_of_chain) : (at = self.chain_next.items[at]) {
            const entity = self.chain_entity.items[at];
            if (!self.claimed.contains(entity)) {
                chain.head = at;
                return entity;
            }
        }
        chain.head = end_of_chain;
        return null;
    }

    fn claim(self: *Matcher, allocator: std.mem.Allocator, saved: Entity, live: Entity) Error!void {
        self.claimed.put(allocator, live, {}) catch return error.OutOfMemory;
        const first = self.first_live.getOrPut(allocator, saved) catch return error.OutOfMemory;
        if (!first.found_existing) first.value_ptr.* = live;
    }
};

fn applyVariables(world: *World, registry: *const ComponentRegistry, value: Value) Error!void {
    const meta = &components.variables_meta;
    const entity = findVariables(world) orelse return;
    const ptr = world.getComponentByMetaMut(entity, meta) orelse return;
    var diag = serialization.Diag{ .hold_range = true };
    serialization.applyComponentJsonRegistryDiag(registry, meta, ptr, value, &diag) catch {
        log.warn("save: variables not restored: {s}", .{diag.message()});
        return error.Malformed;
    };
}

/// The quests as they were, in their order, then the ones the save does not know as
/// the scene has them (`start`): on, when a new game begins with them. All of them,
/// and which is tracked, for a save from before the game had any. Where the one the
/// save tracks is over, or it tracks none, the tracker goes on to a new one that is
/// on, as it does in play. Whether it shows is the scene's.
fn applyQuests(world: *World, registry: *const ComponentRegistry, value: ?Value, start: ?*const components.Quests) Error!void {
    const quests_mod = components.quests_mod;
    var saved: components.Quests = .{};
    const given: Value = value orelse .null;
    switch (given) {
        .object => {
            var diag = serialization.Diag{};
            serialization.applyComponentJsonRegistryDiag(registry, &components.quests_meta, @ptrCast(&saved), given, &diag) catch {
                log.warn("save: quests not restored: {s}", .{diag.message()});
                return error.Malformed;
            };
        },
        .null => if (quests_mod.table(world) == null) return,
        else => return error.Malformed,
    }
    const live = quests_mod.tableOrMake(world) catch return error.OutOfMemory;
    const scene = start orelse live;
    var rows: components.Quests = .{ .tracker = live.tracker };
    for (saved.all()) |*quest| rows.quests[rows.take(quest.getName()) orelse continue] = quest.*;
    for (scene.all()) |*quest| {
        if (rows.find(quest.getName()) == null) rows.quests[rows.take(quest.getName()) orelse continue] = quest.*;
    }
    // One that is in neither was begun since, and is not any more.
    for (live.all()) |*quest| _ = rows.take(quest.getName());
    rows.setTracked(if (saved.all().len > 0) saved.getTracked() else scene.getTracked());
    if (!isOn(&rows, rows.getTracked())) {
        for (scene.all()) |*quest| if (quest.state == .on and saved.find(quest.getName()) == null) rows.setTracked(quest.getName());
        const first = scene.getTracked();
        if (isOn(&rows, first) and saved.find(first) == null) rows.setTracked(first);
    }
    live.* = rows;
}

fn isOn(quests: *const components.Quests, name: []const u8) bool {
    return quests.quests[quests.find(name) orelse return false].state == .on;
}

/// **A save's variables replace the scene's as a whole**, so one the game has
/// gained since is gone: it comes back after them with the value the scene has
/// for it (`start`), so a load gives the same game whatever was played before.
/// A save that knows every variable changes nothing here.
fn keepNewVariables(world: *World, start: *const components.Variables, options: Options) Error!void {
    if (!options.keep_new_variables and options.lost == null) return;
    const now = components.variables_mod.tableConst(world) orelse return;
    for (start.all()) |*row| {
        if (now.get(row.getName()) != null) continue;
        const table = components.variables_mod.table(world).?;
        const full = table.var_count >= table.vars.len;
        if (options.keep_new_variables and !full) {
            table.vars[table.var_count] = row.*;
            table.var_count += 1;
            continue;
        }
        const losses = options.lost orelse continue;
        var words: [96]u8 = undefined;
        const what = std.fmt.bufPrint(&words, "the variable {s}", .{row.getName()}) catch continue;
        try losses.add("", what, if (options.keep_new_variables)
            "the save is from before the game had it, and the save's own variables fill the table"
        else
            "the save is from before the game had it, and a load takes away what the save does not know; `zigame behaviour <dir> on keep_new_variables` gives it the scene's value");
    }
}

test {
    _ = sample;
    _ = @import("save_tests.zig");
    _ = @import("review_save_tests.zig");
    _ = @import("fur_save_tests.zig");
    _ = @import("paths.zig");
}
