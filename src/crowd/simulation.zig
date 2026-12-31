//! **One crowd's simulation** (docs/SCALE.md): the rows, the flow field, the
//! spatial hash and the tick that moves every unit — pure over a `Region` and
//! `Settings`, with no World and no Session, so the gate measures exactly this.
//!
//! A tick is four phases, timed one by one (`Stats`):
//!
//! 1. **field** — `FlowField.rebuildIfDirty`: nothing unless a target or an
//!    obstacle changed since the last tick.
//! 2. **hash** — the spatial hash over the current positions, and the
//!    attacks it answers: the live units within `attack_range` of each
//!    attackable (`Attack`, for the host to turn into damage).
//! 3. **steer** — the parallel pass: for every unit, on the job system, in
//!    partitions of a few thousand rows. It reads every neighbour's CURRENT
//!    position and writes its own NEXT position, velocity, facing, phase and
//!    climb — nothing another row writes — so the answer is the same on one
//!    thread and on eight (`gate25a_tests.zig` holds it to that).
//! 4. **reap** — the dead rows are compacted away in index order, each one
//!    reported once in `deaths` for the host to turn into a trace row.
//!
//! What a unit does (`Step.unit`): follow the field's direction for its cell
//! (or, where the field has none — a target that cannot be reached, a cell it
//! has climbed onto — walk straight at the nearest target); push away from
//! every unit within two radii, weighted by overlap; slow down going uphill;
//! and, where the local density is over `Settings.climb_density`, climb at
//! `climb_speed` up to `climb_height` metres — which is what lets it step onto a
//! blocked cell whose top it has reached, and a dense swarm flow over a wall a
//! thin one stops at. A blocked cell it is not high enough for is never
//! entered: the move slides along the wall instead.
//!
//! Nothing here calls `sin`, `cos`, `atan2` or any other transcendental: the
//! facing is a vector, the spawn disc is rejection-sampled, and every distance
//! is a `@sqrt` — IEEE basic operations only, as D35 asks.
const std = @import("std");
const jobs = @import("../util/jobs.zig");
const bench = @import("../harness/bench.zig");
const units_mod = @import("units.zig");
const flow_field_mod = @import("flow_field.zig");
const spatial_hash_mod = @import("spatial_hash.zig");
const particle_pool = @import("../particles/pool.zig");
const footprint_mod = @import("footprint.zig");

pub const Units = units_mod.Units;
pub const FlowField = flow_field_mod.FlowField;
pub const SpatialHash = spatial_hash_mod.SpatialHash;
pub const Rng = particle_pool.Rng;
pub const Footprint = footprint_mod.Footprint;

/// The square of ground a crowd lives on, and the flow field's cell size.
pub const Region = struct {
    min_x: f32,
    min_z: f32,
    size_x: f32,
    size_z: f32,
    /// Flow-field cell, in metres.
    cell_size: f32 = 1,

    pub fn maxX(self: Region) f32 {
        return self.min_x + self.size_x;
    }

    pub fn maxZ(self: Region) f32 {
        return self.min_z + self.size_z;
    }

    /// Flow-field cells across.
    pub fn cellsX(self: Region) u32 {
        return @max(1, @as(u32, @intFromFloat(@ceil(self.size_x / self.cell_size))));
    }

    pub fn cellsZ(self: Region) u32 {
        return @max(1, @as(u32, @intFromFloat(@ceil(self.size_z / self.cell_size))));
    }
};

/// How the units behave. The `Crowd` component's fields map onto this.
pub const Settings = struct {
    /// Most units alive at once.
    capacity: u32 = 1000,
    /// Metres per second on flat ground.
    speed: f32 = 3,
    /// Half a unit's width, in metres: two units closer than two radii push apart.
    radius: f32 = 0.4,
    /// How hard they push apart (0 lets them overlap freely).
    separation: f32 = 1,
    /// Units per square metre over which units start to climb.
    climb_density: f32 = 6,
    /// The most a unit climbs, in metres; 0 never climbs.
    climb_height: f32 = 0,
    /// Metres per second up (and back down).
    climb_speed: f32 = 1.5,
    /// Rise per metre from which ground is a wall.
    max_slope: f32 = 1,
    /// How much an uphill cell slows a unit: 1 halves the speed at a rise of
    /// half a cell per cell.
    slope_slowdown: f32 = 0.6,
    /// A new unit's health.
    health: f32 = 1,
    /// The spawn placement stream.
    seed: u32 = 1,
    /// Health a unit in reach of an attackable takes off it per second; 0
    /// never attacks.
    attack_damage: f32 = 0,
    /// Metres from an attackable's edge a unit attacks from.
    attack_range: f32 = 0.6,
};

/// Something the units attack: an entity with health and its footprint.
pub const Attackable = struct {
    entity: u32,
    shape: Footprint,
};

/// One step's attack on one attackable, for the host to apply as damage.
pub const Attack = struct {
    entity: u32,
    /// Live units within reach at the step's start.
    units: u32,
    /// `units × attack_damage × dt`.
    damage: f32,
};

/// One unit's death, for the trace.
pub const Death = struct {
    id: u32,
    x: f32,
    y: f32,
    z: f32,
};

/// The phases a tick is timed in.
pub const Phase = enum(u8) {
    field,
    hash,
    steer,
    reap,
    total,
};

/// Nanoseconds per phase, summed over ticks and for the last one.
pub const Stats = struct {
    total_ns: [phase_count]u64 = @splat(0),
    last_ns: [phase_count]u64 = @splat(0),
    ticks: u64 = 0,

    pub const phase_count = @typeInfo(Phase).@"enum".field_names.len;

    pub fn add(self: *Stats, phase: Phase, ns: u64) void {
        self.total_ns[@backingInt(phase)] += ns;
        self.last_ns[@backingInt(phase)] = ns;
    }

    /// Mean milliseconds per tick of one phase.
    pub fn meanMs(self: *const Stats, phase: Phase) f64 {
        if (self.ticks == 0) return 0;
        return @as(f64, @floatFromInt(self.total_ns[@backingInt(phase)])) / @as(f64, @floatFromInt(self.ticks)) / std.time.ns_per_ms;
    }

    /// Milliseconds the last tick spent in one phase.
    pub fn lastMs(self: *const Stats, phase: Phase) f64 {
        return @as(f64, @floatFromInt(self.last_ns[@backingInt(phase)])) / std.time.ns_per_ms;
    }

    pub fn reset(self: *Stats) void {
        self.* = .{};
    }
};

/// The longest separation push, in units of the crowd's speed: a unit in a
/// pile is pushed by EVERY neighbour within two radii (each pair both ways,
/// so a still pile's centre never moves), and the sum is clamped to this
/// length — a bound that has no direction, so a pile spreads evenly and a
/// crush cannot fling a unit across the region.
/// ⚠ Never bound a pile by counting only the first N neighbours: counted in
/// the hash's scan order (north-west first) every dense crowd slid
/// south-east (`simulation_tests`: a still pile moved 4.4 m in 3 s).
pub const max_push: f32 = 2;

/// Most rows of its own hash cell a unit may share and still read every row
/// of the nine cells around it. Past this it stands in a pile and SAMPLES
/// them: every n-th row of each cell (n = its own cell's rows over this,
/// rounded up) from a start scrambled per unit and step, each standing for n
/// rows — an estimate with no favourite direction, at a cost bounded by the
/// crowding, not by how many units stand there (`gate25a_tests`: a pile of
/// 100,000 on one target stepped in 20.7 ms read whole, 13 ms with the old
/// first-16 cap, which still walked every row).
pub const max_rows_per_cell: u32 = 4;

/// Unit `index`'s scramble on step `tick` (murmur3's finaliser): which rows of
/// a pile it samples. Uncorrelated with where the rows stand (a
/// cell's first rows after a reorder are the ones that came from the
/// north-west) and a function of the state alone, so every thread count agrees.
pub fn sampleSeed(index: u32, tick: u64) u32 {
    var mixed: u32 = index *% 0x9E37_79B1 ^ @as(u32, @truncate(tick)) *% 0xC2B2_AE3D;
    mixed ^= mixed >> 16;
    mixed *%= 0x85EB_CA6B;
    mixed ^= mixed >> 13;
    mixed *%= 0xC2B2_AE35;
    mixed ^= mixed >> 16;
    return mixed;
}

/// The push on a unit at `(px, pz)` from one at `(x, z)`: away from it,
/// weighted by how much the two overlap; nothing beyond `contact` (two
/// radii) or on the very same spot. `inverse_contact` is `1 / contact`, so a
/// contact costs one square root and one division.
inline fn pushFrom(px: f32, pz: f32, x: f32, z: f32, contact_sq: f32, inverse_contact: f32) [2]f32 {
    const ox = px - x;
    const oz = pz - z;
    const dist_sq = ox * ox + oz * oz;
    if (dist_sq >= contact_sq or dist_sq < 1e-8) return .{ 0, 0 };
    const dist = @sqrt(dist_sq);
    // (contact - dist) / contact, along the unit vector o / dist.
    const scale = (1 - dist * inverse_contact) / dist;
    return .{ ox * scale, oz * scale };
}

/// Ticks between two reorders of the rows into cell order.
pub const reorder_interval: u64 = 8;
/// Rows per job partition.
pub const partition_grain: usize = 2048;
/// Metres of walk per cycle of `phase`.
pub const stride: f32 = 1.2;
/// A unit may step onto a blocked cell this far below its height.
pub const step_slack: f32 = 0.05;
/// The seed of every crowd digest.
pub const digest_seed: u64 = 0x25_C0_0D;

pub const Simulation = struct {
    allocator: std.mem.Allocator,
    region: Region,
    settings: Settings,
    units: Units,
    field: FlowField,
    hash: SpatialHash,
    stats: Stats = .{},
    rng: Rng,
    /// The targets as points, for a unit with no field direction.
    target_points: std.ArrayList([2]f32) = .empty,
    /// Deaths since the host last drained them.
    deaths: std.ArrayList(Death) = .empty,
    /// What the units attack, in the host's order (`setAttackables`).
    attackables: std.ArrayList(Attackable) = .empty,
    /// The attacks since the host last drained them.
    attacks: std.ArrayList(Attack) = .empty,
    /// Units spawned over the crowd's life.
    spawned_total: u64 = 0,
    /// Units that died over the crowd's life.
    deaths_total: u64 = 0,
    /// Ticks run over the crowd's life: the reorder schedule, so it is state.
    tick_index: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, region: Region, settings: Settings) !Simulation {
        var units = try Units.init(allocator, settings.capacity);
        errdefer units.deinit();
        var field = try FlowField.init(allocator, region.cellsX(), region.cellsZ(), region.cell_size, region.min_x, region.min_z);
        errdefer field.deinit();
        const hash_cell = @max(settings.radius * 2, 0.5);
        var hash = try SpatialHash.init(allocator, region.min_x, region.min_z, region.size_x, region.size_z, hash_cell, settings.capacity);
        errdefer hash.deinit();
        return .{
            .allocator = allocator,
            .region = region,
            .settings = settings,
            .units = units,
            .field = field,
            .hash = hash,
            .rng = Rng.init(settings.seed),
        };
    }

    pub fn deinit(self: *Simulation) void {
        self.units.deinit();
        self.field.deinit();
        self.hash.deinit();
        self.target_points.deinit(self.allocator);
        self.deaths.deinit(self.allocator);
        self.attackables.deinit(self.allocator);
        self.attacks.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn aliveCount(self: *const Simulation) u32 {
        return self.units.count;
    }

    /// The highest unit, in metres.
    pub fn maxHeight(self: *const Simulation) f32 {
        return self.units.maxHeight();
    }

    /// The live settings: everything but `capacity` and `seed` takes effect on
    /// the next tick (those two size the buffers and the stream).
    pub fn applySettings(self: *Simulation, settings: Settings) void {
        var next = settings;
        next.capacity = self.settings.capacity;
        next.seed = self.settings.seed;
        self.settings = next;
    }

    /// Where the units walk to, as points on the ground plane (each the one
    /// cell it falls in); the field is rebuilt on the next tick when the set
    /// changed.
    pub fn setTargets(self: *Simulation, points: []const [2]f32) !void {
        var cells: std.ArrayList(u32) = .empty;
        defer cells.deinit(self.allocator);
        for (points) |point| {
            if (self.field.cellOf(point[0], point[1])) |cell| try cells.append(self.allocator, cell);
        }
        try self.setTargetArea(cells.items, points);
    }

    /// Where the units walk to as target CELLS (an area: every cell under a
    /// base), and the points a unit the field sends nowhere walks straight at.
    pub fn setTargetArea(self: *Simulation, cells: []const u32, points: []const [2]f32) !void {
        try self.field.setTargets(cells);
        self.target_points.clearRetainingCapacity();
        try self.target_points.appendSlice(self.allocator, points);
    }

    /// What the units attack from the next step on (in this order, which is
    /// the order the attacks are reported in).
    pub fn setAttackables(self: *Simulation, list: []const Attackable) !void {
        self.attackables.clearRetainingCapacity();
        try self.attackables.appendSlice(self.allocator, list);
    }

    /// Block the flow field under a box on the ground plane whose top is at
    /// `top` metres (`FlowField.blockBox`).
    pub fn blockBox(self: *Simulation, min_x: f32, min_z: f32, max_x: f32, max_z: f32, top: f32) void {
        self.field.blockBox(min_x, min_z, max_x, max_z, top);
    }

    /// Spawn up to `count` units in a disc of `spread` metres around `centre`
    /// (on the ground of their cell), facing +X. Answers how many fit.
    pub fn spawn(self: *Simulation, count: u32, centre: [3]f32, spread: f32) u32 {
        var made: u32 = 0;
        while (made < count) : (made += 1) {
            var offset_x: f32 = 0;
            var offset_z: f32 = 0;
            if (spread > 0) {
                // Uniform in the disc by rejection: no sine or cosine on the path.
                var tries: u32 = 0;
                while (tries < 16) : (tries += 1) {
                    const ux = self.rng.range(-1, 1);
                    const uz = self.rng.range(-1, 1);
                    if (ux * ux + uz * uz <= 1) {
                        offset_x = ux * spread;
                        offset_z = uz * spread;
                        break;
                    }
                }
            }
            const px = self.clampX(centre[0] + offset_x);
            const pz = self.clampZ(centre[2] + offset_z);
            const cell = self.field.clampedCellOf(px, pz);
            const py = @max(centre[1], self.field.top[cell]);
            if (self.units.spawnOne(px, py, pz, 1, 0, self.settings.health) == null) break;
        }
        self.spawned_total +%= made;
        return made;
    }

    fn clampX(self: *const Simulation, value: f32) f32 {
        const margin = self.settings.radius;
        return @min(@max(value, self.region.min_x + margin), self.region.maxX() - margin);
    }

    fn clampZ(self: *const Simulation, value: f32) f32 {
        const margin = self.settings.radius;
        return @min(@max(value, self.region.min_z + margin), self.region.maxZ() - margin);
    }

    /// One fixed step of `dt` seconds on `pool`.
    pub fn tick(self: *Simulation, pool: *jobs.Pool, dt: f32) !void {
        var total = bench.Stopwatch.start(pool.ioOf());
        var clock = bench.Stopwatch.start(pool.ioOf());
        _ = try self.field.rebuildIfDirty();
        self.stats.add(.field, clock.lap());

        if (self.units.count > 0) {
            self.hash.build(&self.units, pool);
            // Every few ticks the rows are put in cell order, so a row's
            // neighbours in space are its neighbours in memory: the hash's
            // random increments, the neighbour walk and the reap all turn
            // near-sequential (docs/SCALE.md → "Local motion" says what it
            // is worth). The permutation is the counting sort's own, computed
            // on one thread, so the order is the same on every run.
            if (self.tick_index % reorder_interval == 0) {
                self.units.reorder(self.hash.sorted[0..self.units.count], pool);
                self.hash.markReordered();
            }
            // What the units reach at the step's start attacks, read from
            // the hash just built (timed with it).
            try self.attack(dt);
            self.stats.add(.hash, clock.lap());

            var step = Step{ .sim = self, .dt = dt };
            const count: usize = self.units.count;
            pool.run(count, jobs.partitionsFor(count, partition_grain), &step, Step.run);
            self.units.swapPositions();
            self.stats.add(.steer, clock.lap());
        } else {
            self.stats.add(.hash, 0);
            self.stats.add(.steer, 0);
        }

        try self.reap();
        self.stats.add(.reap, clock.lap());
        self.stats.add(.total, total.lap());
        self.stats.ticks += 1;
        self.tick_index +%= 1;
    }

    /// Count, for every attackable, the live units within `attack_range` of
    /// its footprint — through the hash cells its reach covers — and report
    /// the damage they do this step. Serial, in the attackables' order: a
    /// count has no order to disagree on, and the report's order is the
    /// host's.
    fn attack(self: *Simulation, dt: f32) !void {
        const damage = self.settings.attack_damage;
        if (!(damage > 0) or self.attackables.items.len == 0) return;
        const reach = @max(self.settings.attack_range, 0);
        const hash = &self.hash;
        const rows = &self.units;
        for (self.attackables.items) |target| {
            const box = target.shape.bounds();
            const first = hash.cellOf(box[0] - reach, box[1] - reach);
            const last = hash.cellOf(box[2] + reach, box[3] + reach);
            var units: u32 = 0;
            var cz = hash.cellZ(first);
            while (cz <= hash.cellZ(last)) : (cz += 1) {
                var cx = hash.cellX(first);
                while (cx <= hash.cellX(last)) : (cx += 1) {
                    for (hash.rows(cz * hash.width + cx)) |row| {
                        if (!rows.isAlive(row)) continue;
                        if (target.shape.distanceTo(rows.x[row], rows.z[row]) <= reach) units += 1;
                    }
                }
            }
            if (units == 0) continue;
            try self.attacks.append(self.allocator, .{
                .entity = target.entity,
                .units = units,
                .damage = @as(f32, @floatFromInt(units)) * damage * dt,
            });
        }
    }

    /// Remove the dead, each reported once in `deaths`.
    pub fn reap(self: *Simulation) !void {
        var collect = Collect{ .sim = self, .failed = false };
        const removed = self.units.compact(&collect, Collect.visit);
        self.deaths_total +%= removed;
        if (collect.failed) return error.OutOfMemory;
    }

    const Collect = struct {
        sim: *Simulation,
        failed: bool,

        fn visit(self: *Collect, units: *const Units, index: u32) void {
            self.sim.deaths.append(self.sim.allocator, .{
                .id = units.id[index],
                .x = units.x[index],
                .y = units.y[index],
                .z = units.z[index],
            }) catch {
                self.failed = true;
            };
        }
    };

    /// **The rows as they are drawn**: read, never written, the heights in `heights`. The first
    /// units are spawned before the ground is laid under them, and the step puts each on it. So
    /// before the first one (a still picture, the editor before Play) they are drawn where that
    /// step puts them, not at the crowd's own height, to the waist in a hill. The rows keep
    /// theirs: the digest of a recording made with 1.0 has them.
    pub fn drawnUnits(self: *const Simulation, allocator: std.mem.Allocator, heights: *std.ArrayList(f32)) error{OutOfMemory}!Units {
        var units = self.units;
        if (self.tick_index != 0) return units;
        try heights.resize(allocator, units.count);
        // A cell's top is its ground where nothing blocks it: one look a unit, and nothing to ask.
        for (heights.items, units.x[0..units.count], units.z[0..units.count], units.climb[0..units.count]) |*height, px, pz, climb| {
            height.* = self.field.top[self.field.clampedCellOf(px, pz)] + climb;
        }
        units.y = heights.items;
        return units;
    }

    /// The rows' digest: order-dependent over the rows, which is the point —
    /// index order is the crowd's history (`units.zig`).
    pub fn digest(self: *const Simulation) u64 {
        return self.units.digest(digest_seed);
    }

    /// The bytes a lockstep save keeps (`restore` takes them back): the rows
    /// and the spawn stream. The field is rebuilt from the world it came from.
    pub fn serialize(self: *const Simulation, allocator: std.mem.Allocator) ![]u8 {
        const size = header_size + self.units.serializedSize();
        const out = try allocator.alloc(u8, size);
        errdefer allocator.free(out);
        @memcpy(out[0..4], magic);
        std.mem.writeInt(u32, out[4..8], format_version, .little);
        std.mem.writeInt(u64, out[8..16], self.rng.state, .little);
        std.mem.writeInt(u64, out[16..24], self.spawned_total, .little);
        std.mem.writeInt(u64, out[24..32], self.deaths_total, .little);
        std.mem.writeInt(u64, out[32..40], self.tick_index, .little);
        const written = self.units.write(out[header_size..]);
        return out[0 .. header_size + written.len];
    }

    pub const RestoreError = error{ Malformed, TooMany, WrongFormat };

    /// Check what `serialize` wrote without changing anything (`Units.check`).
    /// The counters are taken as they are: they wrap (`+%=`) rather than
    /// trust a stranger's bytes to stay short of their top.
    pub fn check(self: *Simulation, bytes: []const u8) RestoreError!void {
        if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], magic)) return error.WrongFormat;
        if (std.mem.readInt(u32, bytes[4..8], .little) != format_version) return error.WrongFormat;
        _ = try self.units.check(bytes[header_size..]);
    }

    /// Put back what `serialize` wrote, all or nothing (`check` first).
    pub fn restore(self: *Simulation, bytes: []const u8) RestoreError!void {
        try self.check(bytes);
        const rng_state = std.mem.readInt(u64, bytes[8..16], .little);
        const spawned = std.mem.readInt(u64, bytes[16..24], .little);
        const died = std.mem.readInt(u64, bytes[24..32], .little);
        const ticks = std.mem.readInt(u64, bytes[32..40], .little);
        _ = try self.units.read(bytes[header_size..]);
        self.rng.state = rng_state;
        self.spawned_total = spawned;
        self.deaths_total = died;
        self.tick_index = ticks;
        self.deaths.clearRetainingCapacity();
        self.attacks.clearRetainingCapacity();
    }

    const magic = "ZGCR";
    const format_version: u32 = 1;
    const header_size: usize = 40;

    /// The parallel phase: one partition of rows.
    const Step = struct {
        sim: *Simulation,
        dt: f32,

        fn run(self: *Step, partition: u32, start: usize, end: usize) void {
            _ = partition;
            for (start..end) |index| self.unit(@intCast(index));
        }

        fn unit(self: *Step, index: u32) void {
            const sim = self.sim;
            const settings = &sim.settings;
            const field = &sim.field;
            const hash = &sim.hash;
            const rows = &sim.units;
            const dt = self.dt;

            const px = rows.x[index];
            const py = rows.y[index];
            const pz = rows.z[index];
            const here = field.clampedCellOf(px, pz);

            // Where to: the field, or straight at the nearest target.
            var dir = field.directionAt(here);
            if (dir[0] == 0 and dir[1] == 0 and !field.isTarget(here)) dir = self.towardNearestTarget(px, pz);

            // Push away from what is within two radii; count what is near. A
            // unit whose own cell holds more than `max_rows_per_cell` stands
            // in a pile and samples the rows around it instead of reading them all.
            const cell = hash.cell_of[index];
            const own = hash.cell_start[cell + 1] - hash.cell_start[cell];
            const read = if (own <= max_rows_per_cell)
                self.separation(index, cell, px, pz, 1)
            else
                self.separation(index, cell, px, pz, (own + max_rows_per_cell - 1) / max_rows_per_cell);
            var push_x = read.push[0];
            var push_z = read.push[1];
            var near = read.near;
            if (near > 0) near -= 1;
            const push_sq = push_x * push_x + push_z * push_z;
            if (push_sq > max_push * max_push) {
                const shrink = max_push / @sqrt(push_sq);
                push_x *= shrink;
                push_z *= shrink;
            }
            const area = 9 * hash.cell_size * hash.cell_size;
            const density = @as(f32, @floatFromInt(near)) / area;

            // Climb where it is crowded, come back down where it is not.
            var climb = rows.climb[index];
            if (settings.climb_height > 0 and density > settings.climb_density) {
                climb = @min(climb + settings.climb_speed * dt, settings.climb_height);
            } else {
                climb = @max(climb - settings.climb_speed * dt, 0);
            }

            // Slower uphill.
            var factor: f32 = 1;
            if (dir[0] != 0 or dir[1] != 0) {
                const ahead = field.clampedCellOf(px + dir[0] * field.cell_size, pz + dir[1] * field.cell_size);
                const rise = field.ground[ahead] - field.ground[here];
                if (rise > 0) factor = @min(@max(1 - rise / field.cell_size * settings.slope_slowdown, 0.25), 1);
            }
            const speed = settings.speed * factor;
            const vx = (dir[0] + push_x * settings.separation) * speed;
            const vz = (dir[1] + push_z * settings.separation) * speed;

            // Move, but never into a cell the unit is not high enough for.
            var next_x = sim.clampX(px + vx * dt);
            var next_z = sim.clampZ(pz + vz * dt);
            const height_now = py;
            if (!self.canEnter(field.clampedCellOf(next_x, next_z), height_now)) {
                if (self.canEnter(field.clampedCellOf(next_x, pz), height_now)) {
                    next_z = pz;
                } else if (self.canEnter(field.clampedCellOf(px, next_z), height_now)) {
                    next_x = px;
                } else {
                    next_x = px;
                    next_z = pz;
                }
            }
            const landed = field.clampedCellOf(next_x, next_z);
            var next_y = field.ground[landed] + climb;
            if (field.isBlocked(landed)) next_y = @max(next_y, field.top[landed]);

            const moved_x = next_x - px;
            const moved_z = next_z - pz;
            const moved_sq = moved_x * moved_x + moved_z * moved_z;
            rows.nx[index] = next_x;
            rows.ny[index] = next_y;
            rows.nz[index] = next_z;
            rows.vx[index] = moved_x / dt;
            rows.vy[index] = (next_y - py) / dt;
            rows.vz[index] = moved_z / dt;
            rows.climb[index] = climb;
            if (moved_sq > 1e-10) {
                const moved = @sqrt(moved_sq);
                rows.hx[index] = moved_x / moved;
                rows.hz[index] = moved_z / moved;
                var phase = rows.phase[index] + moved / stride;
                // Whole strides drop off at once, and a jump no float holds
                // starts the walk over: taking 1 away at a time never ended
                // once 1 no longer moved the float (a unit a stranger's blob
                // put 1e38 m out is clamped back in one step).
                if (phase >= 1) phase = if (std.math.isFinite(phase)) phase - @floor(phase) else 0;
                rows.phase[index] = phase;
            }
        }

        /// What the nine hash cells around a unit add up to.
        const Read = struct {
            /// The separation push, before `max_push`.
            push: [2]f32,
            /// Rows in the nine cells, the unit's own among them.
            near: u32,
        };

        /// The separation on unit `index` from the nine hash cells around
        /// `cell`: every row within two radii when `every` is 1; otherwise
        /// every `every`-th row of each cell from a start scrambled per unit
        /// and step (`sampleSeed`), each standing for `every` rows.
        inline fn separation(self: *const Step, index: u32, cell: u32, px: f32, pz: f32, every: u32) Read {
            const sim = self.sim;
            const hash = &sim.hash;
            const rows = &sim.units;
            const contact = sim.settings.radius * 2;
            const contact_sq = contact * contact;
            const inverse_contact = 1 / contact;
            const seed = if (every == 1) 0 else sampleSeed(index, sim.tick_index);
            var push_x: f32 = 0;
            var push_z: f32 = 0;
            var near: u32 = 0;
            const cx: i32 = @intCast(hash.cellX(cell));
            const cz: i32 = @intCast(hash.cellZ(cell));
            var dz: i32 = -1;
            while (dz <= 1) : (dz += 1) {
                const nz = cz + dz;
                if (nz < 0 or nz >= hash.height) continue;
                var dx: i32 = -1;
                while (dx <= 1) : (dx += 1) {
                    const nx = cx + dx;
                    if (nx < 0 or nx >= hash.width) continue;
                    const other_cell = @as(u32, @intCast(nz)) * hash.width + @as(u32, @intCast(nx));
                    const first = hash.cell_start[other_cell];
                    const last = hash.cell_start[other_cell + 1];
                    near += last - first;
                    if (every == 1) {
                        for (hash.sorted[first..last]) |other| {
                            if (other == index) continue;
                            const push = pushFrom(px, pz, rows.x[other], rows.z[other], contact_sq, inverse_contact);
                            push_x += push[0];
                            push_z += push[1];
                        }
                    } else {
                        const scramble: u64 = seed +% other_cell *% 0x9E37_79B1;
                        var slot = first + @as(u32, @intCast((scramble * every) >> 32));
                        while (slot < last) : (slot += every) {
                            const other = hash.sorted[slot];
                            if (other == index) continue;
                            const push = pushFrom(px, pz, rows.x[other], rows.z[other], contact_sq, inverse_contact);
                            push_x += push[0];
                            push_z += push[1];
                        }
                    }
                }
            }
            if (every != 1) {
                const times: f32 = @floatFromInt(every);
                push_x *= times;
                push_z *= times;
            }
            return .{ .push = .{ push_x, push_z }, .near = near };
        }

        /// A unit at `height` may enter `cell` when it is open, or when the
        /// unit has climbed to its top.
        fn canEnter(self: *const Step, cell: u32, height: f32) bool {
            const field = &self.sim.field;
            if (!field.isBlocked(cell)) return true;
            return height + step_slack >= field.top[cell];
        }

        /// A unit vector toward the nearest target point, or zero with none.
        fn towardNearestTarget(self: *const Step, px: f32, pz: f32) [2]f32 {
            var best_sq: f32 = std.math.inf(f32);
            var best: [2]f32 = .{ 0, 0 };
            for (self.sim.target_points.items) |point| {
                const dx = point[0] - px;
                const dz = point[1] - pz;
                const dist_sq = dx * dx + dz * dz;
                if (dist_sq < best_sq) {
                    best_sq = dist_sq;
                    best = .{ dx, dz };
                }
            }
            if (!(best_sq < std.math.inf(f32)) or best_sq < 1e-4) return .{ 0, 0 };
            const dist = @sqrt(best_sq);
            return .{ best[0] / dist, best[1] / dist };
        }
    };
};

test {
    _ = @import("simulation_tests.zig");
}
