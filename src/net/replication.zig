//! **Replication from the registry** (docs/NETWORKING.md → "State sync"):
//! what a `Replicated` entity sends, worked out from the component registry's
//! own field descriptions — no serialiser is written per component.
//!
//! A **layout** is the list of *slots* one entity's `Replicated.fields`
//! names: for every component named, one slot for whether the entity has it,
//! then one per field (or per lane of a vector, or per field of every row of
//! a row table), each with the codec its descriptor calls for
//! (`quantize.zig`'s table); `velocity` adds three slots for the physics
//! body's velocity. A **record** is one entity's state in those slots, as
//! integers — the quantised form both ends compare bit for bit. `encode`
//! writes a record as the difference from a baseline record (a changed bit
//! per slot, one for all of a `Table` in which nothing changed, then the
//! changed slots: a position as a small signed step count, a flag as nothing
//! at all, a text as its bytes); `decode` is its inverse, and `apply` puts a
//! record — or the blend of two, for interpolation — back into a world.
//!
//! The format is the engine's own, between two peers of one build of one
//! project (the channel's game identity refuses anything else); it is not
//! versioned beyond that. Every length a stream supplies is checked before it
//! is believed (`BitReader`).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const component_registry = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const placed = @import("../effects/placed.zig");
const quantize = @import("quantize.zig");

const Allocator = std.mem.Allocator;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;
const ComponentRegistry = component_registry.ComponentRegistry;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const Replicated = components.Replicated;
const BitWriter = quantize.BitWriter;
const BitReader = quantize.BitReader;

/// Most slots one entity's layout may hold: a character that plays clips,
/// reaches, has bones turned by hand and falls takes some 1,100, of which it
/// uses few (`Table`).
pub const max_slots: usize = 2048;
/// The velocity's step, as a multiple of the position's: 1 cm/s at a millimetre.
pub const velocity_scale: f32 = 10;

/// How one slot's value becomes an integer and travels.
pub const Codec = enum(u8) {
    /// The entity has the component (1) or not (0).
    presence,
    boolean,
    /// Whole quanta of `Slot.quantum`, an `i32` (sign-extended into the value).
    fixed,
    /// `Slot.bits` across the descriptor's `[min, max]`.
    bounded,
    float32,
    float64,
    /// An `i64`, sent as the zigzag of its difference.
    integer,
    /// An enum's variant index.
    enumeration,
    /// An entity id plus one (0: none).
    entity,
    /// A colour lane, 0 … 255.
    colour,
    /// A rotation, smallest three in 32 bits.
    quaternion,
    /// A string: the value is its hash; the bytes travel in `Record.texts`.
    text,

    /// Whether a value between two snapshots is a blend (true) or a step.
    pub fn blends(self: Codec) bool {
        return switch (self) {
            .fixed, .bounded, .float32, .float64, .colour, .quaternion => true,
            else => false,
        };
    }
};

/// Where a slot's value lives.
pub const Source = enum(u8) {
    field,
    row_field,
    row_count,
    presence,
    velocity,
};

pub const Slot = struct {
    meta: *const ComponentMeta,
    source: Source,
    codec: Codec,
    descriptor: ?*const FieldDescriptor = null,
    rows: ?*const RowsDescriptor = null,
    row: u16 = 0,
    lane: u2 = 0,
    bits: u7 = 0,
    quantum: f32 = 0,
    /// What it holds in a row of a `Table` that isn't there.
    empty: u64 = 0,
};

/// **A component of many slots that change seldom, most of them of rows that
/// aren't there**: a character's `Ragdoll`, its limbs that reach, its bones
/// turned by hand, the shapes it wears. One bit says that nothing of it changed; when something did,
/// its number of rows goes first and a bit for each of them, and only the rows
/// that changed have slots with a bit of their own. A record holds what a new
/// row begins with in those that aren't there, whatever the component has left
/// lying in them.
pub const Table = struct {
    /// All of the component's slots.
    slots: Span,
    /// The one that says how many rows there are.
    count: usize,
    /// Those of its rows, `each` for one.
    rows: Span,
    each: usize,
    /// Its rows may come later than the rest of a record, in their order; those
    /// of one that doesn't wait, a fall, never without each other
    /// (`state_sync_part.zig`).
    waits: bool,
    /// Its rows stand in the order of their names, so one that comes or goes moves
    /// those after it: a row is found again by its name, and one that went fades out.
    by_name: bool,

    const names = [_][]const u8{ "Ragdoll", "LimbIk", "PosedBones", "BlendShapes" };
    /// The most a layout has.
    pub const most = names.len;
    /// A bit for each row.
    const RowSet = std.StaticBitSet(256);

    fn isOne(meta: *const ComponentMeta) bool {
        for (names) |name| if (std.mem.eql(u8, name, meta.name)) return meta.rows.len == 1 and meta.rows[0].capacity <= RowSet.bit_length;
        return false;
    }

    pub fn capacity(self: *const Table) usize {
        return self.rows.count / self.each;
    }

    /// The bits its number of rows takes.
    fn countBits(self: *const Table) u7 {
        return std.math.log2_int(usize, self.capacity()) + 1;
    }

    /// Whether `slot` is one of a row past the first `count`.
    pub fn isPast(self: *const Table, slot: usize, count: u64) bool {
        return (self.rowOf(slot) orelse return false) >= count;
    }

    /// The most that is said of it before the values, in bits, but for `each` for
    /// a row that changed: how many rows, which of them changed, and which of its
    /// other fields; and of one that goes by name, that its rows are told where they
    /// stand (`encodePart`).
    pub fn headBits(self: *const Table, to: *const Record) usize {
        const there: usize = @intCast(@min(self.capacity(), to.values[self.count]));
        return @as(usize, self.countBits()) + there + (self.slots.count - self.rows.count - 1) + @intFromBool(self.by_name);
    }

    /// Which row it is, of a table that goes by name: its first slot is the name.
    fn nameOf(self: *const Table, row: usize, values: []const u64) u64 {
        return values[self.rows.first + row * self.each];
    }

    /// Whether every row that both have stands where it stood, by its name.
    fn isInPlace(self: *const Table, from: *const Record, to: *const Record) bool {
        const both: usize = @intCast(@min(from.values[self.count], to.values[self.count]));
        return for (0..both) |row| {
            if (self.nameOf(row, from.values) != self.nameOf(row, to.values)) break false;
        } else true;
    }

    /// Whether anything of it is another in `to` than in `from`.
    pub fn differs(self: *const Table, from: *const Record, to: *const Record) bool {
        const span = self.slots;
        return !std.mem.eql(u64, from.values[span.first..][0..span.count], to.values[span.first..][0..span.count]);
    }

    /// The row `slot` is of, or null.
    pub fn rowOf(self: *const Table, slot: usize) ?usize {
        return if (self.rows.has(slot)) (slot - self.rows.first) / self.each else null;
    }

    /// Its slots of `row` in `values`.
    pub fn valuesOf(self: *const Table, row: usize, values: []const u64) []const u64 {
        return values[self.rows.first + row * self.each ..][0..self.each];
    }

    /// Whether the row `slot` is of is there in both, and the same one: the same
    /// limb, the same bone, by its words and whole numbers.
    fn goesOn(self: *const Table, layout: *const Layout, slot: usize, from: *const Record, to: *const Record) bool {
        if (self.isPast(slot, from.values[self.count]) or self.isPast(slot, to.values[self.count])) return false;
        const first = slot - (slot - self.rows.first) % self.each;
        for (layout.slots[first..][0..self.each], first..) |*other, index| switch (other.codec) {
            .text, .integer => if (from.values[index] != to.values[index]) return false,
            else => {},
        };
        return true;
    }

    /// The slot of `to` that says what `slot`, of the same row, says in `from`: null
    /// when the row isn't there any more. `near` is how far the row before it had
    /// moved, and becomes how far this one has.
    fn slotIn(self: *const Table, layout: *const Layout, slot: usize, from: *const Record, to: *const Record, near: *isize) ?usize {
        if (!self.by_name) return if (self.goesOn(layout, slot, from, to)) slot else null;
        const row: isize = @intCast(self.rowOf(slot).?);
        const name = self.nameOf(@intCast(row), from.values);
        const there: isize = @intCast(to.values[self.count]);
        // Rows come and go one at a time: it is where the last one was, or beside it.
        var away: isize = 0;
        while (away <= there) : (away += 1) for ([2]isize{ near.* + away, near.* - away }) |moved| {
            const at = row + moved;
            if (at < 0 or at >= there or self.nameOf(@intCast(at), to.values) != name) continue;
            near.* = moved;
            return @intCast(@as(isize, @intCast(slot)) + moved * @as(isize, @intCast(self.each)));
        };
        return null;
    }
};

/// One entity's slots, built from its `Replicated`.
pub const Layout = struct {
    slots: []Slot,
    /// The first of Transform.position's three slots, when it is sent.
    position: ?usize = null,
    /// Transform.rotation's slot, when it is sent.
    rotation: ?usize = null,
    /// The first of the velocity's three slots, when it is sent.
    velocity: ?usize = null,
    /// `Ragdoll.state`'s slot, when all of the component is sent: a client
    /// shows what the host says that character does.
    fall: ?usize = null,
    /// And `Ragdoll.time`'s and `Ragdoll.puts`'.
    fall_time: usize = 0,
    fall_puts: usize = 0,
    /// The components sent as a `Table`.
    tables: [Table.most]Table = undefined,
    table_count: usize = 0,
    /// How many slots are texts.
    text_slots: usize = 0,
    /// `Effect.playing` is sent, and `Effect.age`: a client starts the effects
    /// the host does (`apply`).
    effect_playing: bool = false,
    effect_age: bool = false,
    /// The spec it was built from, as a number (two layouts with one key are one).
    key: u64 = 0,

    pub fn deinit(self: *Layout, allocator: Allocator) void {
        allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn tableList(self: *const Layout) []const Table {
        return self.tables[0..self.table_count];
    }

    /// The table `slot` is of, if it is of one.
    pub fn tableOf(self: *const Layout, slot: usize) ?*const Table {
        for (self.tableList()) |*table| if (table.slots.has(slot)) return table;
        return null;
    }

    /// Whether `slot` is one of a row that isn't there, by the numbers of rows in
    /// `values`.
    pub fn isEmpty(self: *const Layout, slot: usize, values: []const u64) bool {
        const table = self.tableOf(slot) orelse return false;
        return table.isPast(slot, values[table.count]);
    }

    /// Whether there is nothing between two records of a character's `Ragdoll`:
    /// one that stands and one that lies are no two ends of a way, and one that
    /// was told to fall in that very tick is nowhere yet.
    fn fallLeaps(self: *const Layout, from: *const Record, to: *const Record) bool {
        const state = self.fall orelse return false;
        const limp = @backingInt(components.ragdoll_mod.State.limp);
        return from.values[state] != to.values[state] or (from.values[state] == limp and from.values[self.fall_time] == 0);
    }

    /// Whether the host put the character elsewhere between two of its records, as
    /// it says itself: null where it doesn't, of one that stands in either.
    pub fn fallIsPut(self: *const Layout, from: *const Record, to: *const Record) ?bool {
        const state = self.fall orelse return null;
        if (from.values[self.fall_puts] != to.values[self.fall_puts]) return true;
        const animated = @backingInt(components.ragdoll_mod.State.animated);
        return if (from.values[state] == animated or to.values[state] == animated) null else false;
    }

    /// Whether it sends anything of component `meta`, if only that it is there.
    pub fn sends(self: *const Layout, meta: *const ComponentMeta) bool {
        for (self.slots) |slot| {
            if (slot.source != .velocity and slot.meta.type_id == meta.type_id) return true;
        }
        return false;
    }
};

/// Slots that follow each other.
pub const Span = struct {
    first: usize = 0,
    count: usize = 0,

    pub fn has(self: Span, slot: usize) bool {
        return slot >= self.first and slot - self.first < self.count;
    }
};

/// Why a `Replicated.fields` list does not describe anything.
pub const BuildError = error{
    OutOfMemory,
    /// A name in the list is no component this engine has.
    UnknownComponent,
    /// `Component.field` names no field of that component.
    UnknownField,
    /// The list asks for more than `max_slots`.
    TooManySlots,
};

/// Why an entity whose layout can't be built is not sent, for a log.
pub fn whyNot(err: BuildError) []const u8 {
    return switch (err) {
        error.UnknownComponent, error.UnknownField => "its Replicated.fields names what this engine has not",
        error.TooManySlots => std.fmt.comptimePrint("its Replicated.fields names more than a snapshot can hold ({d} values)", .{max_slots}),
        error.OutOfMemory => "there is no memory for it",
    };
}

/// The layout key of a `Replicated`: two with one key build one layout.
pub fn layoutKey(replicated: *const Replicated) u64 {
    var hasher = std.hash.Wyhash.init(0x5e_91_1c);
    hasher.update(replicated.getFields());
    hasher.update(&.{@intFromBool(replicated.velocity)});
    hasher.update(std.mem.asBytes(&replicated.precision));
    return hasher.final();
}

/// **The layout `replicated` describes**, against `registry`: a field named
/// alone brings those that are sent with it (`FieldDescriptor.sent_with`).
/// `problem`, when given, receives the name that could not be found.
pub fn buildLayout(allocator: Allocator, registry: *const ComponentRegistry, replicated: *const Replicated, problem: ?*[]const u8) BuildError!Layout {
    var slots: std.ArrayList(Slot) = .empty;
    errdefer slots.deinit(allocator);
    var layout = Layout{ .slots = &.{}, .key = layoutKey(replicated) };
    const quantum: f32 = if (replicated.precision > 0 and std.math.isFinite(replicated.precision)) replicated.precision else 0.001;
    const list = if (replicated.getFields().len == 0) "Transform" else replicated.getFields();

    // The components in the order they are first named, each with the fields
    // asked for (null: all of them).
    const Wanted = struct { meta: *const ComponentMeta, all: bool, names: [16][]const u8 = undefined, count: usize = 0 };
    var wanted: [16]Wanted = undefined;
    var wanted_count: usize = 0;
    var items = std.mem.splitScalar(u8, list, ',');
    while (items.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t\r\n");
        if (item.len == 0) continue;
        const dot = std.mem.indexOfScalar(u8, item, '.');
        const component_name = if (dot) |at| item[0..at] else item;
        const meta = registry.getMetaByName(component_name) orelse {
            if (problem) |out| out.* = component_name;
            return error.UnknownComponent;
        };
        var entry: *Wanted = blk: {
            for (wanted[0..wanted_count]) |*existing| {
                if (existing.meta == meta) break :blk existing;
            }
            if (wanted_count == wanted.len) return error.TooManySlots;
            wanted[wanted_count] = .{ .meta = meta, .all = false };
            wanted_count += 1;
            break :blk &wanted[wanted_count - 1];
        };
        if (dot) |at| {
            const field_name = item[at + 1 ..];
            const descriptor = meta.field(field_name) orelse {
                if (problem) |out| out.* = item;
                return error.UnknownField;
            };
            if (entry.count == entry.names.len) return error.TooManySlots;
            entry.names[entry.count] = descriptor.name;
            entry.count += 1;
        } else entry.all = true;
    }

    for (wanted[0..wanted_count]) |*entry| {
        const first = slots.items.len;
        try slots.append(allocator, .{ .meta = entry.meta, .source = .presence, .codec = .presence });
        for (entry.meta.fields) |*descriptor| {
            if (!entry.all) {
                var named = false;
                for (entry.names[0..entry.count]) |name| {
                    if (std.mem.eql(u8, name, descriptor.name) or std.mem.eql(u8, name, descriptor.sent_with)) named = true;
                }
                if (!named) continue;
            }
            if (std.mem.eql(u8, entry.meta.name, "Effect")) {
                if (std.mem.eql(u8, descriptor.name, "playing")) layout.effect_playing = true;
                if (std.mem.eql(u8, descriptor.name, "age")) layout.effect_age = true;
            }
            const is_transform = std.mem.eql(u8, entry.meta.name, "Transform");
            if (is_transform and std.mem.eql(u8, descriptor.name, "position")) layout.position = slots.items.len;
            if (is_transform and std.mem.eql(u8, descriptor.name, "rotation")) layout.rotation = slots.items.len;
            if (entry.all and std.mem.eql(u8, entry.meta.name, "Ragdoll")) {
                if (std.mem.eql(u8, descriptor.name, "state")) layout.fall = slots.items.len;
                if (std.mem.eql(u8, descriptor.name, "time")) layout.fall_time = slots.items.len;
                if (std.mem.eql(u8, descriptor.name, "puts")) layout.fall_puts = slots.items.len;
            }
            try appendField(allocator, &slots, entry.meta, descriptor, .field, null, 0, quantum);
        }
        if (entry.all) {
            for (entry.meta.rows) |*table| {
                try slots.append(allocator, .{ .meta = entry.meta, .source = .row_count, .codec = .integer, .rows = table });
                var row: usize = 0;
                while (row < table.capacity) : (row += 1) {
                    for (table.fields) |*descriptor| {
                        try appendField(allocator, &slots, entry.meta, descriptor, .row_field, table, @intCast(row), quantum);
                    }
                }
            }
        }
        if (slots.items.len > max_slots) return error.TooManySlots;
        if (entry.all and Table.isOne(entry.meta)) {
            layout.tables[layout.table_count] = tableIn(slots.items, first);
            layout.table_count += 1;
        }
    }
    if (replicated.velocity) {
        layout.velocity = slots.items.len;
        const transform_meta = registry.getMetaByName("Transform") orelse return error.UnknownComponent;
        var lane: u2 = 0;
        while (true) : (lane += 1) {
            try slots.append(allocator, .{ .meta = transform_meta, .source = .velocity, .codec = .fixed, .lane = lane, .quantum = quantum * velocity_scale });
            if (lane == 2) break;
        }
    }
    if (slots.items.len > max_slots) return error.TooManySlots;
    for (slots.items) |slot| {
        if (slot.codec == .text) layout.text_slots += 1;
    }
    layout.slots = try slots.toOwnedSlice(allocator);
    return layout;
}

/// The table whose component's slots are those from `first` on, the last ones
/// there are.
fn tableIn(slots: []Slot, first: usize) Table {
    var count = first;
    while (slots[count].source != .row_count) count += 1;
    const rows = Span{ .first = count + 1, .count = slots.len - count - 1 };
    for (slots[rows.first..]) |*slot| slot.empty = emptyValue(slot.*);
    return .{
        .slots = .{ .first = first, .count = slots.len - first },
        .count = count,
        .rows = rows,
        .each = rows.count / slots[count].rows.?.capacity,
        // A fall is told of as a whole.
        .waits = !std.mem.eql(u8, slots[count].meta.name, "Ragdoll"),
        .by_name = std.mem.eql(u8, slots[count].meta.name, "BlendShapes"),
    };
}

/// What `slot` holds in a row that isn't there: what a new one begins with, and
/// no words.
fn emptyValue(slot: Slot) u64 {
    if (slot.codec == .text) return textHash("");
    const row = slot.rows.?.default_row;
    var value: u64 = 0;
    var none: std.ArrayList(u8) = .empty;
    // Only a text takes memory.
    if (row.len == slot.rows.?.stride) readSlot(.failing, slot, row.ptr, &value, &none, .{}) catch {};
    return value;
}

fn appendField(allocator: Allocator, slots: *std.ArrayList(Slot), meta: *const ComponentMeta, descriptor: *const FieldDescriptor, source: Source, rows: ?*const RowsDescriptor, row: u16, quantum: f32) error{OutOfMemory}!void {
    const base = Slot{ .meta = meta, .source = source, .codec = .integer, .descriptor = descriptor, .rows = rows, .row = row };
    switch (descriptor.field_type) {
        .float => {
            var slot = base;
            const bits = quantize.boundedBits(descriptor.min, descriptor.max);
            if (descriptor.sent_step > 0) {
                slot.codec = .fixed;
                slot.quantum = descriptor.sent_step;
            } else if (bits > 0) {
                slot.codec = .bounded;
                slot.bits = bits;
            } else slot.codec = if (descriptor.size == 8) .float64 else .float32;
            try slots.append(allocator, slot);
        },
        .int => try slots.append(allocator, base),
        .bool => {
            var slot = base;
            slot.codec = .boolean;
            try slots.append(allocator, slot);
        },
        .vec2, .vec3 => {
            var lane: usize = 0;
            while (lane < descriptor.field_type.lanes()) : (lane += 1) {
                var slot = base;
                slot.codec = .fixed;
                slot.lane = @intCast(lane);
                slot.quantum = quantum;
                try slots.append(allocator, slot);
            }
        },
        .vec4 => {
            if (descriptor.quaternion) {
                var slot = base;
                slot.codec = .quaternion;
                try slots.append(allocator, slot);
            } else {
                var lane: usize = 0;
                while (lane < 4) : (lane += 1) {
                    var slot = base;
                    slot.codec = .float32;
                    slot.lane = @intCast(lane);
                    try slots.append(allocator, slot);
                }
            }
        },
        .color => {
            var lane: usize = 0;
            while (lane < 4) : (lane += 1) {
                var slot = base;
                slot.codec = .colour;
                slot.lane = @intCast(lane);
                try slots.append(allocator, slot);
            }
        },
        .string => {
            var slot = base;
            slot.codec = .text;
            try slots.append(allocator, slot);
        },
        .enum_field => {
            var slot = base;
            slot.codec = .enumeration;
            try slots.append(allocator, slot);
        },
        .entity => {
            var slot = base;
            slot.codec = .entity;
            try slots.append(allocator, slot);
        },
    }
}

/// Layouts by key, built once and kept (a match has a handful).
pub const LayoutCache = struct {
    allocator: Allocator,
    layouts: std.AutoHashMapUnmanaged(u64, *Layout) = .empty,

    pub fn init(allocator: Allocator) LayoutCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LayoutCache) void {
        var entries = self.layouts.valueIterator();
        while (entries.next()) |layout| {
            layout.*.deinit(self.allocator);
            self.allocator.destroy(layout.*);
        }
        self.layouts.deinit(self.allocator);
    }

    /// The layout of `replicated`, built the first time it is asked for.
    pub fn get(self: *LayoutCache, registry: *const ComponentRegistry, replicated: *const Replicated) BuildError!*const Layout {
        const key = layoutKey(replicated);
        if (self.layouts.get(key)) |found| return found;
        const layout = try self.allocator.create(Layout);
        errdefer self.allocator.destroy(layout);
        layout.* = try buildLayout(self.allocator, registry, replicated, null);
        errdefer layout.deinit(self.allocator);
        try self.layouts.put(self.allocator, key, layout);
        return layout;
    }
};

/// **One entity's state in its layout's slots**, as integers (texts' bytes
/// beside them, each `[len][bytes]` in slot order). Owned; `clone` to keep.
pub const Record = struct {
    values: []u64,
    texts: []u8,

    pub fn deinit(self: *Record, allocator: Allocator) void {
        allocator.free(self.values);
        allocator.free(self.texts);
        self.* = undefined;
    }

    pub fn clone(self: *const Record, allocator: Allocator) error{OutOfMemory}!Record {
        const values = try allocator.dupe(u64, self.values);
        errdefer allocator.free(values);
        return .{ .values = values, .texts = try allocator.dupe(u8, self.texts) };
    }

    /// Bit for bit the same state.
    pub fn eql(self: *const Record, other: *const Record) bool {
        return std.mem.eql(u64, self.values, other.values) and std.mem.eql(u8, self.texts, other.texts);
    }

    /// A number standing for the state (the stream check's).
    pub fn digest(self: *const Record) u64 {
        var hasher = std.hash.Wyhash.init(0x5e_c0_4d);
        hasher.update(std.mem.sliceAsBytes(self.values));
        hasher.update(self.texts);
        return hasher.final();
    }

    /// The bytes of the `index`-th text slot.
    pub fn text(self: *const Record, index: usize) []const u8 {
        var offset: usize = 0;
        var seen: usize = 0;
        while (offset < self.texts.len) {
            const length: usize = self.texts[offset];
            if (seen == index) return self.texts[offset + 1 ..][0..@min(length, self.texts.len - offset - 1)];
            offset += 1 + length;
            seen += 1;
        }
        return "";
    }
};

fn fixedValue(steps: i32) u64 {
    return @bitCast(@as(i64, steps));
}

fn fixedSteps(value: u64) i32 {
    const wide: i64 = @bitCast(value);
    return @intCast(std.math.clamp(wide, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Text slots' hashes: a value that changes when the bytes do.
fn textHash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0x7e_47, bytes);
}

/// The component bytes a slot reads: the entity's, or the defaults when it
/// has none.
fn componentBytes(world: *const World, entity: Entity, meta: *const ComponentMeta) ?[*]const u8 {
    if (world.getComponentByMeta(entity, meta)) |bytes| return bytes;
    if (meta.default_bytes) |defaults| return defaults.ptr;
    return null;
}

/// How a host names an entity on the wire (its own id) and a client finds
/// its own for it.
pub const EntityMap = struct {
    ctx: ?*anyopaque = null,
    /// Host id → this world's entity (null: identity).
    toLocal: ?*const fn (ctx: ?*anyopaque, host: Entity) Entity = null,
    /// This world's entity → host id (null: identity).
    toHost: ?*const fn (ctx: ?*anyopaque, local: Entity) Entity = null,

    fn local(self: EntityMap, host: Entity) Entity {
        const map = self.toLocal orelse return host;
        return map(self.ctx, host);
    }

    fn remote(self: EntityMap, entity: Entity) Entity {
        const map = self.toHost orelse return entity;
        return map(self.ctx, entity);
    }
};

/// **An entity's record now.** `velocity` is its body's (null: none, 0).
pub fn capture(allocator: Allocator, layout: *const Layout, world: *const World, entity: Entity, velocity: ?[3]f32, map: EntityMap) error{OutOfMemory}!Record {
    const values = try allocator.alloc(u64, layout.slots.len);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    for (layout.slots, values, 0..) |slot, *value, index| {
        value.* = 0;
        if (layout.isEmpty(index, values)) {
            try fillEmpty(allocator, slot, value, &texts);
            continue;
        }
        switch (slot.source) {
            .presence => value.* = @intFromBool(world.hasComponentByMeta(entity, slot.meta)),
            .velocity => {
                const lanes = velocity orelse .{ 0, 0, 0 };
                value.* = fixedValue(quantize.toFixed(lanes[slot.lane], slot.quantum));
            },
            .row_count => {
                const bytes = componentBytes(world, entity, slot.meta) orelse continue;
                value.* = field_access.rowCount(bytes, slot.rows.?);
            },
            .field, .row_field => {
                const component = componentBytes(world, entity, slot.meta) orelse {
                    if (slot.codec == .text) try appendText(allocator, &texts, value, "");
                    continue;
                };
                const bytes = if (slot.source == .row_field) field_access.rowPtr(component, slot.rows.?, slot.row) else component;
                try readSlot(allocator, slot, bytes, value, &texts, map);
            },
        }
    }
    return .{ .values = values, .texts = try texts.toOwnedSlice(allocator) };
}

fn fillEmpty(allocator: Allocator, slot: Slot, value: *u64, texts: *std.ArrayList(u8)) error{OutOfMemory}!void {
    if (slot.codec == .text) return appendText(allocator, texts, value, "");
    value.* = slot.empty;
}

fn appendText(allocator: Allocator, texts: *std.ArrayList(u8), value: *u64, bytes: []const u8) error{OutOfMemory}!void {
    const length: usize = @min(bytes.len, 255);
    try texts.append(allocator, @intCast(length));
    try texts.appendSlice(allocator, bytes[0..length]);
    value.* = textHash(bytes[0..length]);
}

fn readSlot(allocator: Allocator, slot: Slot, bytes: [*]const u8, value: *u64, texts: *std.ArrayList(u8), map: EntityMap) error{OutOfMemory}!void {
    const descriptor = slot.descriptor.?;
    switch (slot.codec) {
        .boolean => value.* = @intFromBool(field_access.readBool(bytes, descriptor)),
        .integer => value.* = @bitCast(field_access.readInt(bytes, descriptor)),
        .bounded => {
            var number = field_access.readFloat(bytes, descriptor);
            if (!(number >= descriptor.min and number <= descriptor.max)) number = keptClock(slot, bytes) orelse number;
            value.* = quantize.toBounded(number, descriptor.min, descriptor.max, slot.bits);
        },
        .float32 => {
            const number: f32 = if (descriptor.field_type == .vec4) field_access.readLanes(bytes, descriptor)[slot.lane] else @floatCast(field_access.readFloat(bytes, descriptor));
            value.* = @as(u32, @bitCast(number));
        },
        .float64 => value.* = @bitCast(field_access.readFloat(bytes, descriptor)),
        .fixed => {
            const number: f32 = if (descriptor.field_type == .float) @floatCast(field_access.readFloat(bytes, descriptor)) else field_access.readLanes(bytes, descriptor)[slot.lane];
            value.* = fixedValue(quantize.toFixed(number, slot.quantum));
        },
        .colour => value.* = quantize.toByte(field_access.readLanes(bytes, descriptor)[slot.lane]),
        .quaternion => value.* = quantize.packQuaternion(field_access.readLanes(bytes, descriptor)),
        .enumeration => value.* = field_access.readEnumIndex(bytes, descriptor) orelse 0,
        .entity => {
            const entity = field_access.readEntity(bytes, descriptor);
            value.* = if (entity == null_entity) 0 else @as(u64, map.remote(entity)) + 1;
        },
        .text => try appendText(allocator, texts, value, field_access.readString(bytes, descriptor)),
        .presence => {},
    }
}

/// The record of an entity that has none of its components and stands still:
/// the baseline of a first send, which both ends can build alone.
pub fn defaultRecord(allocator: Allocator, layout: *const Layout) error{OutOfMemory}!Record {
    const values = try allocator.alloc(u64, layout.slots.len);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    for (layout.slots, values, 0..) |slot, *value, index| {
        value.* = 0;
        if (layout.isEmpty(index, values)) {
            try fillEmpty(allocator, slot, value, &texts);
            continue;
        }
        switch (slot.source) {
            .presence, .velocity => {},
            .row_count => if (slot.meta.default_bytes) |defaults| {
                value.* = field_access.rowCount(defaults.ptr, slot.rows.?);
            },
            .field, .row_field => {
                const defaults = slot.meta.default_bytes orelse {
                    if (slot.codec == .text) try appendText(allocator, &texts, value, "");
                    continue;
                };
                const bytes = if (slot.source == .row_field) field_access.rowPtr(defaults.ptr, slot.rows.?, slot.row) else defaults.ptr;
                try readSlot(allocator, slot, bytes, value, &texts, .{});
            },
        }
    }
    return .{ .values = values, .texts = try texts.toOwnedSlice(allocator) };
}

/// What goes before a record's slots: of each `Table` whether anything of it
/// changed, and if so how many rows it has and which of those did. Where the rows
/// of one that goes by name have moved it says that too, so that a row is told as
/// the difference from what it was, and not from whichever stood in its place.
const Heads = struct {
    changed: [Table.most]?Table.RowSet = @splat(null),
    /// The table whose rows have moved. A layout has one at most that goes by name.
    moved: ?*const Table = null,
    /// And where each of them stood: past the last one for a new row.
    was: [Table.RowSet.bit_length]u16 = undefined,

    /// The baseline's slot that `slot` is told as the difference from.
    fn slotBefore(self: *const Heads, slot: usize) usize {
        const table = self.moved orelse return slot;
        const row = table.rowOf(slot) orelse return slot;
        return slot - row * table.each + self.was[row] * table.each;
    }

    /// Where a new row stood: at one that wasn't there, which holds what a row begins
    /// with, and if they all were, at the one in its place.
    fn placeOfNew(table: *const Table, row: usize, there: usize) u16 {
        return @intCast(if (there < table.capacity()) there else row);
    }

    /// Say which rows of `baseline` are gone, and which of `record` are new: the
    /// others are the same ones in the same order.
    fn writeMoves(self: *Heads, writer: *BitWriter, table: *const Table, record: *const Record, baseline: *const Record) void {
        const in_place = table.isInPlace(baseline, record);
        writer.flag(!in_place);
        if (in_place) return;
        self.moved = table;
        for (&self.was, 0..) |*place, row| place.* = @intCast(row);
        const there: usize = @intCast(baseline.values[table.count]);
        var stays: Table.RowSet = .empty;
        var known: Table.RowSet = .empty;
        var next: usize = 0;
        for (0..@intCast(record.values[table.count])) |row| {
            const name = table.nameOf(row, record.values);
            const stood = for (next..there) |old| {
                if (table.nameOf(old, baseline.values) == name) break old;
            } else null;
            self.was[row] = if (stood) |old| @intCast(old) else placeOfNew(table, row, there);
            if (stood) |old| {
                stays.set(old);
                known.set(row);
                next = old + 1;
            }
        }
        for (0..there) |old| writer.flag(stays.isSet(old));
        for (0..@intCast(record.values[table.count])) |row| writer.flag(known.isSet(row));
    }

    fn readMoves(self: *Heads, reader: *BitReader, table: *const Table, count: usize, baseline: []const u64) DecodeError!void {
        if (!try reader.flag()) return;
        self.moved = table;
        for (&self.was, 0..) |*place, row| place.* = @intCast(row);
        const there: usize = @intCast(baseline[table.count]);
        var stays: Table.RowSet = .empty;
        for (0..there) |old| stays.setValue(old, try reader.flag());
        var next = stays.iterator(.{});
        for (self.was[0..count], 0..) |*place, row| {
            place.* = if (try reader.flag()) @intCast(next.next() orelse return error.Malformed) else placeOfNew(table, row, there);
        }
        if (next.next() != null) return error.Malformed;
    }

    /// `finds`: a row that moved is told as the difference from what it was, and not
    /// from the one that stood in its place.
    fn write(writer: *BitWriter, layout: *const Layout, record: *const Record, baseline: *const Record, finds: bool) Heads {
        var self = Heads{};
        for (layout.tableList(), self.changed[0..layout.table_count]) |*table, *changed| {
            const same = !table.differs(baseline, record);
            writer.flag(!same);
            if (same) continue;
            const count = record.values[table.count];
            writer.bits(count, table.countBits());
            if (table.by_name) if (finds) self.writeMoves(writer, table, record, baseline) else writer.flag(false);
            var rows: Table.RowSet = .empty;
            for (0..@intCast(count)) |row| {
                const before = table.rowOf(self.slotBefore(table.rows.first + row * table.each)).?;
                const differs = !std.mem.eql(u64, table.valuesOf(row, record.values), table.valuesOf(before, baseline.values));
                writer.flag(differs);
                rows.setValue(row, differs);
            }
            changed.* = rows;
        }
        return self;
    }

    /// Read them, into what is `values` so far: those of `baseline`.
    fn read(reader: *BitReader, layout: *const Layout, values: []u64, baseline: []const u64) DecodeError!Heads {
        var self = Heads{};
        for (layout.tableList(), self.changed[0..layout.table_count]) |*table, *changed| {
            if (!try reader.flag()) continue;
            const count = try reader.bits(table.countBits());
            if (count > table.capacity()) return error.Malformed;
            if (table.by_name) {
                try self.readMoves(reader, table, @intCast(count), baseline);
                if (self.moved != null) for (table.rows.first..table.rows.first + @as(usize, @intCast(count)) * table.each) |slot| {
                    values[slot] = baseline[self.slotBefore(slot)];
                };
            }
            var rows: Table.RowSet = .empty;
            for (0..@intCast(count)) |row| rows.setValue(row, try reader.flag());
            changed.* = rows;
            values[table.count] = count;
            const kept = @as(usize, @intCast(count)) * table.each;
            const past = table.rows.first + kept;
            for (layout.slots[past..][0 .. table.rows.count - kept], values[past..][0 .. table.rows.count - kept]) |*slot, *value| value.* = slot.empty;
        }
        return self;
    }

    /// Whether `slot` has a bit of its own after them.
    fn leaves(self: *const Heads, layout: *const Layout, slot: usize) bool {
        for (layout.tableList(), self.changed[0..layout.table_count]) |*table, changed| {
            if (!table.slots.has(slot)) continue;
            const rows = changed orelse return false;
            return if (table.rowOf(slot)) |row| rows.isSet(row) else slot != table.count;
        }
        return true;
    }
};

/// **Write `record` as its difference from `baseline`** (same layout): what is
/// said of its tables, a bit per slot that is left, then each changed slot's
/// value.
pub fn encode(writer: *BitWriter, layout: *const Layout, record: *const Record, baseline: *const Record) void {
    encodeAs(writer, layout, record, baseline, true);
}

/// `encode` for a part of a state (`state_sync_part.cut`), which holds rows of the new
/// one beside rows of the old. Each is told from the one that stood in its place, which
/// is what `cut` counted: looked for by name, a row that is there twice would go whole,
/// and a part that was to fit would not.
pub fn encodePart(writer: *BitWriter, layout: *const Layout, record: *const Record, baseline: *const Record) void {
    encodeAs(writer, layout, record, baseline, false);
}

fn encodeAs(writer: *BitWriter, layout: *const Layout, record: *const Record, baseline: *const Record, finds: bool) void {
    const heads = Heads.write(writer, layout, record, baseline, finds);
    for (record.values, 0..) |value, slot| {
        if (heads.leaves(layout, slot)) writer.flag(value != baseline.values[heads.slotBefore(slot)]);
    }
    var text_index: usize = 0;
    for (layout.slots, record.values, 0..) |slot, value, index| {
        defer if (slot.codec == .text) {
            text_index += 1;
        };
        const old = baseline.values[heads.slotBefore(index)];
        if (value == old or !heads.leaves(layout, index)) continue;
        writeValue(writer, slot, value, old, if (slot.codec == .text) record.text(text_index) else "");
    }
}

/// One slot that changed from `old`; `text` is what a text slot says now.
pub fn writeValue(writer: *BitWriter, slot: Slot, value: u64, old: u64, text: []const u8) void {
    switch (slot.codec) {
        .presence, .boolean => {},
        .fixed, .integer => writer.signed(@bitCast(value -% old)),
        .bounded => writer.bits(value, slot.bits),
        .float32, .quaternion => writer.bits(value, 32),
        .float64 => writer.bits(value, 64),
        .enumeration, .entity => writer.varint(value),
        .colour => writer.bits(value, 8),
        .text => {
            writer.varint(text.len);
            writer.bytes(text);
        },
    }
}

pub const DecodeError = error{ OutOfMemory, Truncated, Malformed };

/// **Read what `encode` wrote** against the same `baseline`.
pub fn decode(allocator: Allocator, reader: *BitReader, layout: *const Layout, baseline: *const Record) DecodeError!Record {
    if (baseline.values.len != layout.slots.len) return error.Malformed;
    const values = try allocator.dupe(u64, baseline.values);
    errdefer allocator.free(values);
    var changed_buffer: [max_slots]bool = undefined;
    const changed = changed_buffer[0..layout.slots.len];
    const heads = try Heads.read(reader, layout, values, baseline.values);
    for (changed, 0..) |*flag, slot| flag.* = heads.leaves(layout, slot) and try reader.flag();
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    var text_index: usize = 0;
    for (layout.slots, values, changed, 0..) |slot, *value, was_changed, index| {
        if (slot.codec == .text) {
            defer text_index += 1;
            if (!was_changed) {
                // One of a row that went is empty now, and one of a row that moved is
                // where that was: such a row has its name and no other text.
                const before = heads.slotBefore(index);
                const moved = if (heads.moved) |table| @divExact(@as(isize, @intCast(before)) - @as(isize, @intCast(index)), @as(isize, @intCast(table.each))) else 0;
                const kept = value.* == baseline.values[before] and value.* != slot.empty;
                const bytes = if (kept) baseline.text(@intCast(@as(isize, @intCast(text_index)) + moved)) else "";
                try texts.append(allocator, @intCast(bytes.len));
                try texts.appendSlice(allocator, bytes);
                continue;
            }
            const length = try reader.varint();
            if (length > 255) return error.Malformed;
            var buffer: [255]u8 = undefined;
            try reader.bytes(buffer[0..@intCast(length)]);
            try appendText(allocator, &texts, value, buffer[0..@intCast(length)]);
            continue;
        }
        if (!was_changed) continue;
        switch (slot.codec) {
            .presence, .boolean => value.* ^= 1,
            .fixed => {
                value.* +%= @bitCast(try reader.signed());
                if (!std.math.isFinite(quantize.fromFixed(fixedSteps(value.*), slot.quantum))) return error.Malformed;
            },
            .integer => value.* +%= @bitCast(try reader.signed()),
            .bounded => value.* = try reader.bits(slot.bits),
            .float32 => {
                const raw = try reader.bits(32);
                if (!std.math.isFinite(@as(f32, @bitCast(@as(u32, @truncate(raw)))))) return error.Malformed;
                value.* = raw;
            },
            .quaternion => value.* = try reader.bits(32),
            .float64 => {
                const raw = try reader.bits(64);
                if (!std.math.isFinite(@as(f64, @bitCast(raw)))) return error.Malformed;
                value.* = raw;
            },
            .enumeration, .entity => value.* = try reader.varint(),
            .colour => value.* = try reader.bits(8),
            .text => unreachable,
        }
    }
    return .{ .values = values, .texts = try texts.toOwnedSlice(allocator) };
}

/// How `apply` treats a record.
pub const ApplyOptions = struct {
    /// Blend toward this record by `blend` (0: `record`, 1: `toward`), for
    /// every slot whose codec blends; the rest take `record`'s values.
    toward: ?*const Record = null,
    blend: f32 = 0,
    /// Carried forward this many seconds at the record's velocity (an
    /// extrapolation), on Transform.position.
    extrapolate_seconds: f32 = 0,
    /// Host ids to this world's.
    map: EntityMap = .{},
    /// Leave presence alone (the caller handles a component coming or going).
    presence: bool = true,
    /// Skip `Transform` slots (used when applying host-authoritative non-position
    /// state such as Health, Variables, or Animator onto a client-predicted owned entity).
    skip_transform: bool = false,
    /// Skip a `Ragdoll` too: an owned one is shown at the render clock.
    skip_fall: bool = false,
    /// Only the slots of this component, by name; empty for all.
    only: []const u8 = "",
    /// Leave alone the components it answers true for.
    skip: ?*const fn (meta: *const ComponentMeta) bool = null,
    /// What a component the record brings begins as; without one, or when it
    /// answers null, its defaults.
    start: ?Start = null,

    pub const Start = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, entity: Entity, meta: *const ComponentMeta) ?[]const u8,
    };

    fn skips(self: *const ApplyOptions, meta: *const ComponentMeta) bool {
        if (self.only.len > 0) return !std.mem.eql(u8, meta.name, self.only);
        if (self.skip_transform and std.mem.eql(u8, meta.name, "Transform")) return true;
        if (self.skip_fall and std.mem.eql(u8, meta.name, "Ragdoll")) return true;
        return if (self.skip) |leaves| leaves(meta) else false;
    }
};

/// A slot's value as a float (a blendable codec's), for interpolation.
pub fn slotFloat(slot: Slot, value: u64) f64 {
    return switch (slot.codec) {
        .fixed => quantize.fromFixed(fixedSteps(value), slot.quantum),
        .bounded => quantize.fromBounded(value, slot.descriptor.?.min, slot.descriptor.?.max, slot.bits),
        .float32 => @as(f32, @bitCast(@as(u32, @truncate(value)))),
        .float64 => @bitCast(value),
        .colour => quantize.fromByte(value),
        else => @floatFromInt(value),
    };
}

/// The velocity a record carries (zero without one).
pub fn velocityOf(layout: *const Layout, record: *const Record) [3]f32 {
    const first = layout.velocity orelse return .{ 0, 0, 0 };
    var out: [3]f32 = undefined;
    for (&out, 0..) |*lane, index| {
        const slot = layout.slots[first + index];
        lane.* = quantize.fromFixed(fixedSteps(record.values[first + index]), slot.quantum);
    }
    return out;
}

/// The Transform.position a record carries, or null when it sends none.
pub fn positionOf(layout: *const Layout, record: *const Record) ?[3]f32 {
    const first = layout.position orelse return null;
    var out: [3]f32 = undefined;
    for (&out, 0..) |*lane, index| {
        const slot = layout.slots[first + index];
        lane.* = quantize.fromFixed(fixedSteps(record.values[first + index]), slot.quantum);
    }
    return out;
}

/// Where a record has its entity, in its parent's space: null for what the
/// layout does not send.
pub const Place = struct {
    position: ?[3]f32 = null,
    rotation: ?[4]f32 = null,
};

/// **Where `record` has its entity**, blended as `options` say.
pub fn placeOf(layout: *const Layout, record: *const Record, options: ApplyOptions) Place {
    var place = Place{ .position = positionOf(layout, record) };
    if (options.toward) |toward| {
        if (place.position) |*position| {
            const other = positionOf(layout, toward).?;
            for (position, other) |*lane, value| lane.* += (value - lane.*) * options.blend;
        }
    }
    const slot = layout.rotation orelse return place;
    place.rotation = quantize.unpackQuaternion(@truncate(record.values[slot]));
    if (options.toward) |toward| place.rotation = nlerp(place.rotation.?, quantize.unpackQuaternion(@truncate(toward.values[slot])), options.blend);
    return place;
}

/// **What `record` says of component `meta`**, written into `bytes`, a whole
/// component: the fields the layout sends, exactly as they were sent.
pub fn writeComponent(layout: *const Layout, meta: *const ComponentMeta, bytes: [*]u8, record: *const Record, map: EntityMap) void {
    var text_index: usize = 0;
    for (layout.slots, 0..) |slot, index| {
        defer if (slot.codec == .text) {
            text_index += 1;
        };
        if (slot.meta.type_id != meta.type_id) continue;
        switch (slot.source) {
            .row_count => field_access.setRowCount(bytes, slot.rows.?, @intCast(@min(record.values[index], slot.rows.?.capacity))),
            .field, .row_field => {
                const target = if (slot.source == .row_field) field_access.rowPtrMut(bytes, slot.rows.?, slot.row) else bytes;
                const number: ?f64 = if (slot.codec.blends() and slot.codec != .quaternion) slotFloat(slot, record.values[index]) else null;
                writeSlot(slot, target, record, index, text_index, number, null, .{ .map = map }) catch {};
            },
            .presence, .velocity => {},
        }
    }
}

/// **Component `meta` of `entity` as a client told of it now has it**: a copy
/// in which what is sent of it is rounded as on the wire. Null when nothing of
/// it is sent; the caller frees it.
pub fn asSent(allocator: Allocator, registry: *const ComponentRegistry, world: *const World, entity: Entity, meta: *const ComponentMeta) BuildError!?[]align(16) u8 {
    const replicated = world.getComponent(entity, Replicated) orelse return null;
    const bytes = componentBytes(world, entity, meta) orelse return null;
    var layout = try buildLayout(allocator, registry, replicated, null);
    defer layout.deinit(allocator);
    if (!layout.sends(meta)) return null;
    var record = try capture(allocator, &layout, world, entity, null, .{});
    defer record.deinit(allocator);
    const copy = try allocator.alignedAlloc(u8, .@"16", meta.size);
    @memcpy(copy, bytes[0..meta.size]);
    writeComponent(&layout, meta, copy.ptr, &record, .{});
    return copy;
}

/// Copy the fields of component `meta` the layout sends from one whole
/// component to another.
pub fn copySent(layout: *const Layout, meta: *const ComponentMeta, from: [*]const u8, to: [*]u8) void {
    for (layout.slots) |slot| {
        if (slot.meta.type_id != meta.type_id) continue;
        switch (slot.source) {
            .row_count => field_access.setRowCount(to, slot.rows.?, field_access.rowCount(from, slot.rows.?)),
            .field, .row_field => {
                const descriptor = slot.descriptor.?;
                const source = if (slot.source == .row_field) field_access.rowPtr(from, slot.rows.?, slot.row) else from;
                const target = if (slot.source == .row_field) field_access.rowPtrMut(to, slot.rows.?, slot.row) else to;
                @memcpy(target[descriptor.offset..][0..descriptor.size], source[descriptor.offset..][0..descriptor.size]);
                if (descriptor.len_offset) |len_offset| target[len_offset] = source[len_offset];
            },
            .presence, .velocity => {},
        }
    }
}

/// **Put a record into `world`** on `entity` (this world's): each component
/// named added or removed as the record says, each field written — blended
/// toward `options.toward` where the codec blends, carried forward at the
/// record's velocity by `options.extrapolate_seconds`. An effect starts here
/// when the host says so (`effects/placed.zig`).
pub fn apply(world: *World, layout: *const Layout, entity: Entity, record: *const Record, options: ApplyOptions) error{OutOfMemory}!void {
    var present = true;
    // How far the row at hand is from where it is in `toward`, in slots, and null when
    // it isn't there; and how far the rows of its table had moved so far.
    var row_moved: ?isize = null;
    var moved: isize = 0;
    var text_index: usize = 0;
    const velocity = velocityOf(layout, record);
    const falls = if (options.toward) |toward| layout.fallLeaps(record, toward) else false;
    for (layout.slots, 0..) |slot, index| {
        defer if (slot.codec == .text) {
            text_index += 1;
        };
        if (slot.source == .presence) {
            present = record.values[index] != 0;
            if (options.skips(slot.meta)) continue;
            if (!options.presence) {
                present = world.hasComponentByMeta(entity, slot.meta);
                continue;
            }
            if (present) {
                if (options.start) |start| {
                    if (!world.hasComponentByMeta(entity, slot.meta)) {
                        if (start.call(start.ctx, entity, slot.meta)) |bytes| world.setComponentByMeta(entity, slot.meta, bytes) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {},
                        };
                    }
                }
                _ = world.ensureComponentByMeta(entity, slot.meta) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            } else if (world.hasComponentByMeta(entity, slot.meta)) {
                world.removeComponentByMeta(entity, slot.meta);
            }
            continue;
        }
        if (slot.source == .velocity or !present) continue;
        if (options.skips(slot.meta)) continue;
        const component = world.getComponentByMetaMut(entity, slot.meta) orelse continue;
        var next = if (falls and slot.meta == layout.slots[layout.fall.?].meta) null else options.toward;
        var there = index;
        var fades = false;
        if (slot.source == .row_field) if (layout.tableOf(index)) |table| {
            if (table.isPast(index, record.values[table.count])) continue;
            // One limb is nowhere on the way to another.
            if ((index - table.rows.first) % table.each == 0) {
                if (index == table.rows.first) moved = 0;
                row_moved = if (options.toward) |toward| if (table.slotIn(layout, index, record, toward, &moved)) |at| @as(isize, @intCast(at)) - @as(isize, @intCast(index)) else null else null;
            }
            if (row_moved) |by| {
                there = @intCast(@as(isize, @intCast(index)) + by);
            } else {
                fades = table.by_name and next != null;
                next = null;
            }
        };
        switch (slot.source) {
            .row_count => {
                const count: usize = @intCast(@min(record.values[index], slot.rows.?.capacity));
                field_access.setRowCount(component, slot.rows.?, count);
            },
            .field, .row_field => {
                const bytes = if (slot.source == .row_field) field_access.rowPtrMut(component, slot.rows.?, slot.row) else component;
                var value_float: ?f64 = null;
                if (slot.codec.blends() and slot.codec != .quaternion) {
                    var number = slotFloat(slot, record.values[index]);
                    const is_variables = std.mem.eql(u8, slot.meta.name, "Variables") or isMachineParameter(slot);
                    const is_anim_time = isAnimationTime(slot);
                    if (fades) number *= 1 - options.blend;
                    if (next) |toward| {
                        const other = slotFloat(slot, toward.values[there]);
                        if (is_variables) {
                            // Game counters/scores step discreetly instead of displaying 2.3333.
                            if (options.blend >= 0.5) number = other;
                        } else if (is_anim_time and other != number and (other < number) != runsBackwards(slot, bytes)) {
                            // It started again, or its clock did (`keptClock`): never drawn between the two.
                            if (options.blend >= 0.5) number = other;
                        } else {
                            number += (other - number) * options.blend;
                        }
                    }
                    if (options.extrapolate_seconds != 0 and layout.position != null and index >= layout.position.? and index < layout.position.? + 3) {
                        number += velocity[index - layout.position.?] * options.extrapolate_seconds;
                    }
                    value_float = number;
                }
                writeSlot(slot, bytes, record, index, text_index, value_float, next, options) catch {};
            },
            else => {},
        }
    }
    if (layout.effect_playing) placed.tell(world, entity, layout.effect_age);
}

/// An `Animator`'s or an `AnimationLayers` row's clock, one of an
/// `AnimationStates` row's, or a `Ragdoll`'s: it only goes against the way it
/// runs when the clip (or the state) starts again, and is never drawn half way
/// between.
fn isAnimationTime(slot: Slot) bool {
    const name = (slot.descriptor orelse return false).name;
    if (std.mem.eql(u8, slot.meta.name, "Animator") or std.mem.eql(u8, slot.meta.name, "Ragdoll")) return std.mem.eql(u8, name, "time");
    if (std.mem.eql(u8, slot.meta.name, "AnimationStates")) {
        return std.mem.eql(u8, name, "time") or std.mem.eql(u8, name, "from_time") or std.mem.eql(u8, name, "fade_time");
    }
    if (!std.mem.eql(u8, slot.meta.name, "AnimationLayers")) return false;
    return std.mem.eql(u8, name, "time") or std.mem.eql(u8, name, "from_time");
}

/// **An `Animator`'s clock once it has left what its slot holds**: the same
/// moment of the clip inside it (`Animator.keptTime`), since a looping clip's
/// clock runs on for ever, and below 0 when it plays backwards. Held to the
/// range, as every other field is, the clip would stand still on the client.
fn keptClock(slot: Slot, bytes: [*]const u8) ?f64 {
    if (slot.source != .field or !std.mem.eql(u8, slot.meta.name, "Animator") or !isAnimationTime(slot)) return null;
    const animator = @as(*align(1) const components.Animator, @ptrCast(bytes)).*;
    return animator.keptTime();
}

/// Whether the clip of an animation clock plays backwards: the `speed` beside
/// it is below 0 (`bytes` is the component, or the row).
fn runsBackwards(slot: Slot, bytes: [*]const u8) bool {
    const fields = if (slot.source == .row_field) slot.rows.?.fields else slot.meta.fields;
    for (fields) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, "speed")) return field_access.readFloat(bytes, descriptor) < 0;
    }
    return false;
}

/// An animation state machine's parameter: a bool or a trigger is 0 or 1
/// and a transition reads it, so it steps like a game counter.
fn isMachineParameter(slot: Slot) bool {
    const name = (slot.descriptor orelse return false).name;
    return std.mem.eql(u8, slot.meta.name, "AnimationStates") and std.mem.eql(u8, name, "value");
}

fn writeSlot(slot: Slot, bytes: [*]u8, record: *const Record, index: usize, text_index: usize, blended: ?f64, next: ?*const Record, options: ApplyOptions) field_access.Error!void {
    const descriptor = slot.descriptor.?;
    const value = record.values[index];
    switch (slot.codec) {
        .boolean => field_access.writeBool(bytes, descriptor, value != 0),
        .integer => try field_access.writeInt(bytes, descriptor, @bitCast(value)),
        .bounded, .float64 => field_access.writeFloat(bytes, descriptor, blended.?),
        .float32 => {
            if (descriptor.field_type == .vec4) {
                var lanes = field_access.readLanes(bytes, descriptor);
                lanes[slot.lane] = @floatCast(blended.?);
                field_access.writeLanes(bytes, descriptor, lanes);
            } else field_access.writeFloat(bytes, descriptor, blended.?);
        },
        .fixed, .colour => {
            if (descriptor.field_type == .float) return field_access.writeFloat(bytes, descriptor, blended.?);
            var lanes = field_access.readLanes(bytes, descriptor);
            lanes[slot.lane] = @floatCast(blended.?);
            field_access.writeLanes(bytes, descriptor, lanes);
        },
        .quaternion => {
            var lanes = quantize.unpackQuaternion(@truncate(value));
            if (next) |toward| {
                const other = quantize.unpackQuaternion(@truncate(toward.values[index]));
                lanes = nlerp(lanes, other, options.blend);
            }
            field_access.writeLanes(bytes, descriptor, lanes);
        },
        .enumeration => try field_access.writeEnumIndex(bytes, descriptor, @intCast(@min(value, 255))),
        .entity => {
            const entity: Entity = if (value == 0) null_entity else options.map.local(@intCast(@min(value - 1, std.math.maxInt(Entity))));
            field_access.writeEntity(bytes, descriptor, entity);
        },
        .text => try field_access.writeString(bytes, descriptor, record.text(text_index)),
        .presence => {},
    }
}

/// The shorter blend of two unit quaternions, renormalised.
pub fn nlerp(from: [4]f32, to: [4]f32, amount: f32) [4]f32 {
    var dot: f32 = 0;
    for (from, to) |a, b| dot += a * b;
    const sign: f32 = if (dot < 0) -1 else 1;
    var out: [4]f32 = undefined;
    var length_squared: f32 = 0;
    for (&out, from, to) |*lane, a, b| {
        lane.* = a + (b * sign - a) * amount;
        length_squared += lane.* * lane.*;
    }
    if (!(length_squared > 1e-12)) return from;
    const inverse = 1 / @sqrt(length_squared);
    for (&out) |*lane| lane.* *= inverse;
    return out;
}

test {
    _ = @import("replication_tests.zig");
}
