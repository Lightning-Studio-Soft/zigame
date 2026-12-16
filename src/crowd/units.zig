//! **The units of one crowd, as rows** (docs/SCALE.md → "Units are rows"):
//! structure-of-arrays, one `[]f32` per quantity, never an ECS entity each. A
//! quarter of a million units is fifteen arrays of a megabyte, walked in order
//! by every phase of the tick — the shape a cache and a worker partition want.
//!
//! Three rules keep the rows a lockstep game can trust:
//!
//! - **The row order is a function of the history.** A spawn appends; a reap
//!   (`compact`) removes the dead in index order and keeps the rest in theirs;
//!   `reorder` applies a permutation the caller computed from the rows (the
//!   spatial hash's cell order, every few ticks, so that neighbours in space
//!   are neighbours in memory). Two runs with the same spawns, deaths and
//!   reorders hold the same unit at the same index, so a digest over the rows
//!   in order is a digest of the state.
//! - **Ids are stable and O(1).** An id is a slot (`0 … capacity`) with a
//!   generation in its high bits; `slot_row` says which row a slot is in right
//!   now, and a reap or a reorder keeps it current. A Lua script's handle to a
//!   unit outlives every reap and every reorder, and a handle to a unit that
//!   died answers null even after its slot is reused (until the generation
//!   wraps, 4,095 reuses later).
//! - **No angle.** A unit's facing is a unit vector (`hx`, `hz`), so no `atan2`
//!   — a transcendental the targets need not agree on — is ever on the path.
//!
//! Positions are double-buffered (`x`/`nx` …): a tick reads every neighbour's
//! OLD position and writes its own NEW one, so a partition never sees another
//! partition's writes, whichever thread ran first.
const std = @import("std");
const jobs = @import("../util/jobs.zig");

/// A unit is alive or waiting for the reap.
pub const State = enum(u8) { alive = 0, dead = 1 };

/// Bits of an id that are the slot; the rest are the generation.
pub const slot_bits: u5 = 20;
/// The most slots an id can name (`components.crowd.max_capacity`).
pub const max_slots: u32 = 1 << slot_bits;
const slot_mask: u32 = max_slots - 1;
/// A slot with no row.
const no_row: u32 = std.math.maxInt(u32);

/// The slot an id names.
pub fn slotOf(id: u32) u32 {
    return id & slot_mask;
}

/// One row's copy, for a query's answer.
pub const Row = struct {
    id: u32,
    x: f32,
    y: f32,
    z: f32,
    health: f32,
};

pub const Units = struct {
    allocator: std.mem.Allocator,
    capacity: u32,
    /// Live rows: `[0, count)` of every array.
    count: u32 = 0,
    x: []f32,
    y: []f32,
    z: []f32,
    /// The write side of the position buffers (`swapPositions`), and the
    /// scratch a `reorder` gathers through.
    nx: []f32,
    ny: []f32,
    nz: []f32,
    vx: []f32,
    vy: []f32,
    vz: []f32,
    /// Facing on the ground plane, a unit vector.
    hx: []f32,
    hz: []f32,
    health: []f32,
    /// Walk cycle, `[0, 1)`: what an animation reads.
    phase: []f32,
    /// Metres the unit has climbed above the ground of its cell.
    climb: []f32,
    id: []u32,
    state: []u8,
    /// Per slot: the row holding it, or `no_row`.
    slot_row: []u32,
    /// Per slot: the generation its next (or current) id carries, never 0.
    slot_generation: []u16,
    /// Free slots as a stack: `free[free_count - 1]` is taken next.
    free: []u32,
    free_count: u32,
    /// Scratch for `reorder` (`u32` and `u8` rows; floats go through `nx`).
    scratch_u32: []u32,
    scratch_u8: []u8,

    /// Every array is allocated once, at `capacity`, and never grown: a spawn
    /// past the cap answers null rather than reallocating mid-tick.
    pub fn init(allocator: std.mem.Allocator, capacity: u32) !Units {
        if (capacity > max_slots) return error.TooMany;
        var self: Units = undefined;
        self.allocator = allocator;
        self.capacity = capacity;
        self.count = 0;
        var made: usize = 0;
        errdefer self.freeArrays(made);
        inline for (float_fields) |name| {
            @field(self, name) = try allocator.alloc(f32, capacity);
            @memset(@field(self, name), 0);
            made += 1;
        }
        inline for (u32_fields) |name| {
            @field(self, name) = try allocator.alloc(u32, capacity);
            made += 1;
        }
        self.state = try allocator.alloc(u8, capacity);
        made += 1;
        self.scratch_u8 = try allocator.alloc(u8, capacity);
        made += 1;
        self.slot_generation = try allocator.alloc(u16, capacity);
        made += 1;
        @memset(self.id, 0);
        @memset(self.state, 0);
        @memset(self.slot_row, no_row);
        @memset(self.slot_generation, 1);
        // Slot 0 is taken first: the stack holds the highest slot at the bottom.
        for (self.free, 0..) |*slot, index| slot.* = @intCast(capacity - 1 - index);
        self.free_count = capacity;
        return self;
    }

    const float_fields = [_][]const u8{ "x", "y", "z", "nx", "ny", "nz", "vx", "vy", "vz", "hx", "hz", "health", "phase", "climb" };
    const u32_fields = [_][]const u8{ "id", "slot_row", "free", "scratch_u32" };

    fn freeArrays(self: *Units, made: usize) void {
        var index: usize = 0;
        inline for (float_fields) |name| {
            if (index < made) self.allocator.free(@field(self, name));
            index += 1;
        }
        inline for (u32_fields) |name| {
            if (index < made) self.allocator.free(@field(self, name));
            index += 1;
        }
        if (index < made) self.allocator.free(self.state);
        index += 1;
        if (index < made) self.allocator.free(self.scratch_u8);
        index += 1;
        if (index < made) self.allocator.free(self.slot_generation);
    }

    pub fn deinit(self: *Units) void {
        self.freeArrays(float_fields.len + u32_fields.len + 3);
        self.* = undefined;
    }

    /// Append one unit; its id, or null when the crowd is at capacity.
    pub fn spawnOne(self: *Units, px: f32, py: f32, pz: f32, facing_x: f32, facing_z: f32, health: f32) ?u32 {
        if (self.count >= self.capacity or self.free_count == 0) return null;
        const index = self.count;
        self.free_count -= 1;
        const slot = self.free[self.free_count];
        const id = (@as(u32, self.slot_generation[slot]) << slot_bits) | slot;
        self.slot_row[slot] = index;
        self.x[index] = px;
        self.y[index] = py;
        self.z[index] = pz;
        self.nx[index] = px;
        self.ny[index] = py;
        self.nz[index] = pz;
        self.vx[index] = 0;
        self.vy[index] = 0;
        self.vz[index] = 0;
        self.hx[index] = facing_x;
        self.hz[index] = facing_z;
        self.health[index] = health;
        self.phase[index] = 0;
        self.climb[index] = 0;
        self.id[index] = id;
        self.state[index] = @backingInt(State.alive);
        self.count += 1;
        return id;
    }

    /// Make the written positions the current ones.
    pub fn swapPositions(self: *Units) void {
        std.mem.swap([]f32, &self.x, &self.nx);
        std.mem.swap([]f32, &self.y, &self.ny);
        std.mem.swap([]f32, &self.z, &self.nz);
    }

    /// Remove every dead row, keeping the live ones in order; each dead slot
    /// goes back on the free stack with its generation bumped. Answers how
    /// many went. `visit`, when given, is called with each dead row's index
    /// BEFORE it is overwritten (the death events).
    pub fn compact(self: *Units, ctx: anytype, comptime visit: ?fn (@TypeOf(ctx), *const Units, u32) void) u32 {
        var kept: u32 = 0;
        var index: u32 = 0;
        while (index < self.count) : (index += 1) {
            if (self.state[index] == @backingInt(State.dead)) {
                if (visit) |call| call(ctx, self, index);
                const slot = slotOf(self.id[index]);
                self.slot_row[slot] = no_row;
                self.slot_generation[slot] = nextGeneration(self.slot_generation[slot]);
                self.free[self.free_count] = slot;
                self.free_count += 1;
                continue;
            }
            if (kept != index) {
                self.copyRow(index, kept);
                self.slot_row[slotOf(self.id[kept])] = kept;
            }
            kept += 1;
        }
        const removed = self.count - kept;
        self.count = kept;
        return removed;
    }

    /// The generation after `current`: never 0, wraps in the id's high bits.
    fn nextGeneration(current: u16) u16 {
        return if (current >= max_generation) 1 else current + 1;
    }

    /// The highest generation an id's high bits hold (4,095).
    pub const max_generation: u16 = (1 << (32 - @as(u32, slot_bits))) - 1;

    fn copyRow(self: *Units, from: u32, to: u32) void {
        inline for (float_fields) |name| @field(self, name)[to] = @field(self, name)[from];
        self.id[to] = self.id[from];
        self.state[to] = self.state[from];
    }

    /// The row holding unit `id`, or null when no such unit is in the rows.
    pub fn indexOfId(self: *const Units, id: u32) ?u32 {
        const slot = slotOf(id);
        if (slot >= self.capacity) return null;
        const index = self.slot_row[slot];
        if (index == no_row or index >= self.count or self.id[index] != id) return null;
        return index;
    }

    /// One row, copied.
    pub fn row(self: *const Units, index: u32) Row {
        return .{ .id = self.id[index], .x = self.x[index], .y = self.y[index], .z = self.z[index], .health = self.health[index] };
    }

    pub fn isAlive(self: *const Units, index: u32) bool {
        return self.state[index] == @backingInt(State.alive);
    }

    /// The highest unit, in metres (0 when there are none).
    pub fn maxHeight(self: *const Units) f32 {
        var highest: f32 = 0;
        for (self.y[0..self.count]) |value| highest = @max(highest, value);
        return highest;
    }

    const Gather = struct {
        from: []const f32,
        to: []f32,
        perm: []const u32,

        fn run(self: *Gather, partition: u32, start: usize, end: usize) void {
            _ = partition;
            for (start..end) |index| self.to[index] = self.from[self.perm[index]];
        }
    };

    const GatherU32 = struct {
        from: []const u32,
        to: []u32,
        perm: []const u32,

        fn run(self: *GatherU32, partition: u32, start: usize, end: usize) void {
            _ = partition;
            for (start..end) |index| self.to[index] = self.from[self.perm[index]];
        }
    };

    const Relink = struct {
        units: *Units,

        fn run(self: *Relink, partition: u32, start: usize, end: usize) void {
            _ = partition;
            for (start..end) |index| self.units.slot_row[slotOf(self.units.id[index])] = @intCast(index);
        }
    };

    /// Put the rows in the order `perm` gives (`perm[k]` is the old row that
    /// becomes row `k`; a permutation of `[0, count)`), on the pool. The state
    /// rows keep their values; the write buffers are scratch and are not kept.
    pub fn reorder(self: *Units, perm: []const u32, pool: *jobs.Pool) void {
        const count: usize = self.count;
        std.debug.assert(perm.len == count);
        const partitions = jobs.partitionsFor(count, 8192);
        // The floats: gather into the write side and swap it in. `nx` is
        // scratch for `x` and so on; the other rows borrow `nx` in turn.
        inline for (.{ "x", "y", "z" }, .{ "nx", "ny", "nz" }) |name, scratch_name| {
            var gather = Gather{ .from = @field(self, name), .to = @field(self, scratch_name), .perm = perm };
            pool.run(count, partitions, &gather, Gather.run);
            std.mem.swap([]f32, &@field(self, name), &@field(self, scratch_name));
        }
        inline for (.{ "vx", "vy", "vz", "hx", "hz", "health", "phase", "climb" }) |name| {
            var gather = Gather{ .from = @field(self, name), .to = self.nx, .perm = perm };
            pool.run(count, partitions, &gather, Gather.run);
            std.mem.swap([]f32, &@field(self, name), &self.nx);
        }
        var ids = GatherU32{ .from = self.id, .to = self.scratch_u32, .perm = perm };
        pool.run(count, partitions, &ids, GatherU32.run);
        std.mem.swap([]u32, &self.id, &self.scratch_u32);
        for (0..count) |index| self.scratch_u8[index] = self.state[perm[index]];
        std.mem.swap([]u8, &self.state, &self.scratch_u8);
        var relink = Relink{ .units = self };
        pool.run(count, partitions, &relink, Relink.run);
    }

    /// Hash of every row in index order — floats canonicalised the way the
    /// world digest does (`-0` is `0`, every NaN one pattern), so a difference
    /// is a difference of state — plus the free stack, which decides the next
    /// spawn's id.
    pub fn digest(self: *const Units, seed: u64) u64 {
        var hasher: std.hash.Wyhash = .init(seed);
        const count: u64 = self.count;
        hasher.update(std.mem.asBytes(&count));
        for (0..self.count) |index| {
            inline for (digest_fields) |name| hashFloat(&hasher, @field(self, name)[index]);
            hasher.update(std.mem.asBytes(&self.id[index]));
            hasher.update(std.mem.asBytes(&self.state[index]));
        }
        hasher.update(std.mem.sliceAsBytes(self.free[0..self.free_count]));
        hasher.update(std.mem.sliceAsBytes(self.slot_generation));
        return hasher.final();
    }

    /// The rows that are state: the write buffers are scratch.
    const digest_fields = [_][]const u8{ "x", "y", "z", "vx", "vy", "vz", "hx", "hz", "health", "phase", "climb" };

    /// How many bytes `write` produces.
    pub fn serializedSize(self: *const Units) usize {
        const count: usize = self.count;
        const free_count: usize = self.free_count;
        return @sizeOf(u32) * 3 + count * (@sizeOf(f32) * digest_fields.len + @sizeOf(u32) + 1) + free_count * @sizeOf(u32) + @as(usize, self.capacity) * @sizeOf(u16);
    }

    /// The rows as bytes (little-endian, in index order): `capacity`, `count`,
    /// `free_count`, each array of `digest_fields`, the ids, the states, the
    /// free stack and every slot's generation.
    pub fn write(self: *const Units, out: []u8) []u8 {
        var cursor: usize = 0;
        std.mem.writeInt(u32, out[cursor..][0..4], self.capacity, .little);
        cursor += 4;
        std.mem.writeInt(u32, out[cursor..][0..4], self.count, .little);
        cursor += 4;
        std.mem.writeInt(u32, out[cursor..][0..4], self.free_count, .little);
        cursor += 4;
        inline for (digest_fields) |name| {
            for (@field(self, name)[0..self.count]) |value| {
                std.mem.writeInt(u32, out[cursor..][0..4], @bitCast(value), .little);
                cursor += 4;
            }
        }
        for (self.id[0..self.count]) |value| {
            std.mem.writeInt(u32, out[cursor..][0..4], value, .little);
            cursor += 4;
        }
        @memcpy(out[cursor..][0..self.count], self.state[0..self.count]);
        cursor += self.count;
        for (self.free[0..self.free_count]) |value| {
            std.mem.writeInt(u32, out[cursor..][0..4], value, .little);
            cursor += 4;
        }
        for (self.slot_generation) |value| {
            std.mem.writeInt(u16, out[cursor..][0..2], value, .little);
            cursor += 2;
        }
        return out[0..cursor];
    }

    pub const ReadError = error{ Malformed, TooMany };

    /// The farthest from the origin a unit stands, or climbs, in metres, that
    /// `check` takes. No crowd the engine runs is near it, and a step divides
    /// a move by a 120th of a second: from 3e38 m out, the velocity it wrote
    /// was not a number, and the next restore refused the engine's own save.
    pub const max_coordinate: f32 = 1e9;

    /// Check `write`'s bytes against these rows WITHOUT changing a row: the
    /// header and the length, every state, every slot in a row or on the free
    /// stack exactly once, every generation in range, every row a finite
    /// number, every position and climb within `max_coordinate`, and every
    /// walk phase 0 up to 1. Only `scratch_u32`
    /// (scratch between ticks) is written. Answers how many bytes they cover.
    /// A save's or a peer's bytes are a stranger's: `read` wrote rows and
    /// emptied `slot_row` before its last checks, so a blob failing one left
    /// ids naming slots past the capacity for the next reorder or reap to
    /// index with (a panic; a heap write in ReleaseFast).
    pub fn check(self: *Units, bytes: []const u8) ReadError!usize {
        if (bytes.len < 12) return error.Malformed;
        const capacity = std.mem.readInt(u32, bytes[0..4], .little);
        const count = std.mem.readInt(u32, bytes[4..8], .little);
        const free_count = std.mem.readInt(u32, bytes[8..12], .little);
        if (capacity != self.capacity or count > capacity or free_count > capacity) return error.TooMany;
        if (@as(u64, count) + free_count != capacity) return error.Malformed;
        const needed = @sizeOf(u32) * 3 + @as(usize, count) * (@sizeOf(f32) * digest_fields.len + @sizeOf(u32) + 1) + @as(usize, free_count) * @sizeOf(u32) + @as(usize, capacity) * @sizeOf(u16);
        if (bytes.len < needed) return error.Malformed;
        const ids_at = @sizeOf(u32) * 3 + @as(usize, count) * @sizeOf(f32) * digest_fields.len;
        const states_at = ids_at + @as(usize, count) * @sizeOf(u32);
        const free_at = states_at + count;
        const generations_at = free_at + @as(usize, free_count) * @sizeOf(u32);
        for (bytes[states_at..][0..count]) |value| {
            if (value > @backingInt(State.dead)) return error.Malformed;
        }
        var cursor: usize = @sizeOf(u32) * 3;
        inline for (digest_fields) |name| {
            for (0..count) |_| {
                const value: f32 = @bitCast(std.mem.readInt(u32, bytes[cursor..][0..4], .little));
                cursor += 4;
                if (!std.math.isFinite(value)) return error.Malformed;
                if (comptime (std.mem.eql(u8, name, "x") or std.mem.eql(u8, name, "y") or std.mem.eql(u8, name, "z") or std.mem.eql(u8, name, "climb"))) {
                    if (@abs(value) > max_coordinate) return error.Malformed;
                }
                if (comptime std.mem.eql(u8, name, "phase")) {
                    if (!(value >= 0 and value < 1)) return error.Malformed;
                }
            }
        }
        const seen = self.scratch_u32[0..capacity];
        @memset(seen, 0);
        for (0..count) |index| {
            const slot = slotOf(std.mem.readInt(u32, bytes[ids_at + index * 4 ..][0..4], .little));
            if (slot >= capacity or seen[slot] != 0) return error.Malformed;
            seen[slot] = 1;
        }
        for (0..free_count) |index| {
            const slot = std.mem.readInt(u32, bytes[free_at + index * 4 ..][0..4], .little);
            if (slot >= capacity or seen[slot] != 0) return error.Malformed;
            seen[slot] = 1;
        }
        for (0..capacity) |index| {
            const generation = std.mem.readInt(u16, bytes[generations_at + index * 2 ..][0..2], .little);
            if (generation == 0 or generation > max_generation) return error.Malformed;
        }
        return needed;
    }

    /// Replace every row from `write`'s bytes (written by rows of the same
    /// capacity), all or nothing: `check` first, and a refused blob leaves
    /// every row as it was. Answers how many bytes it read.
    pub fn read(self: *Units, bytes: []const u8) ReadError!usize {
        _ = try self.check(bytes);
        const count = std.mem.readInt(u32, bytes[4..8], .little);
        const free_count = std.mem.readInt(u32, bytes[8..12], .little);
        var cursor: usize = 12;
        inline for (digest_fields) |name| {
            for (@field(self, name)[0..count]) |*value| {
                value.* = @bitCast(std.mem.readInt(u32, bytes[cursor..][0..4], .little));
                cursor += 4;
            }
        }
        for (self.id[0..count]) |*value| {
            value.* = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
            cursor += 4;
        }
        @memcpy(self.state[0..count], bytes[cursor..][0..count]);
        cursor += count;
        for (self.free[0..free_count]) |*value| {
            value.* = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
            cursor += 4;
        }
        for (self.slot_generation) |*value| {
            value.* = std.mem.readInt(u16, bytes[cursor..][0..2], .little);
            cursor += 2;
        }
        // Relink the slots from the rows (`check` saw each slot once).
        @memset(self.slot_row, no_row);
        for (self.id[0..count], 0..) |id, index| self.slot_row[slotOf(id)] = @intCast(index);
        self.count = count;
        self.free_count = free_count;
        @memcpy(self.nx[0..count], self.x[0..count]);
        @memcpy(self.ny[0..count], self.y[0..count]);
        @memcpy(self.nz[0..count], self.z[0..count]);
        return cursor;
    }
};

/// The bit pattern every NaN is folded to (the world digest's).
const nan_pattern: u32 = 0x7fc0_0001;

fn hashFloat(hasher: *std.hash.Wyhash, value: f32) void {
    const bits: u32 = if (std.math.isNan(value)) nan_pattern else if (value == 0) 0 else @bitCast(value);
    hasher.update(std.mem.asBytes(&bits));
}

test {
    _ = @import("units_tests.zig");
}
