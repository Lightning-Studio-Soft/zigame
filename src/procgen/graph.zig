//! **The generator graph** (docs/PROCGEN.md → "The generator graph"): a
//! `.gen.json` file describing how a planet's or a terrain volume's surface,
//! caves and biomes are computed from noise — the thing the agent edits when
//! a person says "make the north pole icy with glowing caves".
//!
//! The file is a list of named nodes. Every node evaluates to ONE number at a
//! point of the surface domain (for a planet, the direction from its centre
//! at its nominal radius; for a volume, the point on its ground plane):
//! noise sources (`fbm`, `ridged`, `billow`, `cellular`, `constant`),
//! combiners (`add`, `multiply`, `min`, `max`, `blend`, `scale`, `clamp`,
//! `abs`, `curve`), a domain `warp`, two per-point erosions
//! (`thermal_erosion`, `hydraulic_erosion`), a `caves` field and a `biome`
//! classifier. Three names at the top point at the outputs: `surface` (the
//! height, in units of the component's `max_height`, so a graph is not tied
//! to one planet size), `caves` and `biome`; `materials` names a material per
//! biome id.
//!
//! **Determinism.** Evaluation is f32 arithmetic, `@floor`,
//! `@sqrt`, `@abs`, `@min`/`@max` and integer hashing — one implementation,
//! compiled into every target, no platform libm anywhere on the path — in a
//! fixed order. The same file, seed and point give the same bits natively,
//! on ARM and in the browser.
//!
//! **Erosion is per point, on purpose.** A grid erosion over a whole world is
//! not a function of one chunk, so it could not stream and could not be
//! checked chunk by chunk. `thermal_erosion` moves material down slopes
//! steeper than `talus` by sampling the input at four neighbours `step`
//! metres away (`iterations` times, each sampling the last); `hydraulic_
//! erosion` carves where the slope is steep, pulling the height towards its
//! neighbours' mean in proportion to the gradient. Both read like the real
//! thing at terrain scale and cost a bounded number of samples.
//!
//! Pure and allocation-free after `parse` (the evaluator uses the stack), so
//! a chunk can be generated on any thread.
const std = @import("std");
const noise = @import("noise.zig");
const wfc = @import("wfc.zig");
const formats = @import("../project/formats.zig");

/// Nodes a graph may hold.
pub const max_nodes: usize = 64;
/// A node name's longest form.
pub const max_name_len: usize = 32;
/// Inputs an `add`/`multiply`/`min`/`max` may combine.
pub const max_inputs: usize = 8;
/// Points a `curve` may hold.
pub const max_curve_points: usize = 16;
/// Rules a `biome` may hold, and biome ids (0..15).
pub const max_biome_rules: usize = 16;
/// Materials a graph may name (one per biome id).
pub const max_materials: usize = 16;
/// A material name's longest form (a `MeshRenderer.material` string).
pub const max_material_len: usize = 96;
/// Largest graph file the reader accepts.
pub const max_json_bytes: usize = 256 * 1024;
/// Iterations a `thermal_erosion` may run: each multiplies the samples by five.
pub const max_erosion_iterations: u8 = 2;
/// Scatter rules a graph may hold (docs/PROCGEN.md → "Scattering").
pub const max_scatter_rules: usize = 8;

/// **One scatter rule**: foliage or rocks as instances of a primitive on the
/// surface, by biome and slope (`scatter.zig` places them per chunk).
pub const ScatterRule = struct {
    name: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    /// A primitive (`wfc.primitive_names`).
    mesh: u8 = 0,
    material: [max_material_len]u8 = @splat(0),
    material_len: u8 = 0,
    /// Biome ids it grows on, as bits (0: every biome).
    biomes: u16 = 0,
    /// Instances per square metre of surface.
    density: f32 = 0.01,
    /// Steepest ground it grows on: 1 − (surface normal · up), 0 flat.
    slope_max: f32 = 0.5,
    scale: [3]f32 = .{ 1, 1, 1 },
    /// Each instance's size varies by up to this fraction either way.
    scale_jitter: f32 = 0.25,
    /// Metres it is sunk into the ground (so a trunk does not float on a slope).
    sink: f32 = 0,
    seed_offset: i32 = 0,
    /// The coarsest chunk level it grows on (0: only the finest, near the camera).
    max_level: u8 = 0,

    pub fn getName(self: *const ScatterRule) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn meshName(self: *const ScatterRule) []const u8 {
        return wfc.primitive_names[self.mesh];
    }

    pub fn materialName(self: *const ScatterRule) []const u8 {
        return self.material[0..self.material_len];
    }
};

/// What a node does.
pub const Kind = enum(u8) {
    constant,
    fbm,
    ridged,
    billow,
    cellular,
    add,
    multiply,
    min,
    max,
    blend,
    scale,
    clamp,
    abs,
    curve,
    warp,
    thermal_erosion,
    hydraulic_erosion,
    caves,
    biome,

    /// A noise source: takes `frequency`, `octaves`, `seed_offset`, …
    pub fn isNoise(self: Kind) bool {
        return switch (self) {
            .fbm, .ridged, .billow, .cellular => true,
            else => false,
        };
    }

    /// Takes exactly one `input`.
    pub fn hasInput(self: Kind) bool {
        return switch (self) {
            .scale, .clamp, .abs, .curve, .warp, .thermal_erosion, .hydraulic_erosion => true,
            else => false,
        };
    }

    /// Takes an `inputs` list.
    pub fn hasInputs(self: Kind) bool {
        return switch (self) {
            .add, .multiply, .min, .max => true,
            else => false,
        };
    }

    /// An output node: never another node's input.
    pub fn isOutput(self: Kind) bool {
        return self == .caves or self == .biome;
    }
};

/// An index into `Graph.nodes`.
pub const NodeRef = u8;
/// No node.
pub const none: NodeRef = std.math.maxInt(NodeRef);

/// One `biome` rule: the first whose bounds all hold names the biome.
pub const BiomeRule = struct {
    id: u8 = 0,
    /// The normalised height (`surface` clamped to -1..1).
    height_min: f32 = -std.math.inf(f32),
    height_max: f32 = std.math.inf(f32),
    temperature_min: f32 = -std.math.inf(f32),
    temperature_max: f32 = std.math.inf(f32),
    moisture_min: f32 = -std.math.inf(f32),
    moisture_max: f32 = std.math.inf(f32),

    fn holds(self: BiomeRule, height: f32, temperature: f32, moisture: f32) bool {
        return height >= self.height_min and height <= self.height_max and
            temperature >= self.temperature_min and temperature <= self.temperature_max and
            moisture >= self.moisture_min and moisture <= self.moisture_max;
    }
};

/// One node, every kind's parameters in one flat record (the evaluator
/// switches on `kind`; the reader fills what the kind takes).
pub const Node = struct {
    name: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .constant,
    /// `constant`: the value.
    value: f32 = 0,
    /// Noise, `warp` and `caves`: features per metre.
    frequency: f32 = 0.01,
    octaves: u8 = 4,
    lacunarity: f32 = 2,
    persistence: f32 = 0.5,
    /// Noise: the output's scale, and what is added after.
    amplitude: f32 = 1,
    offset: f32 = 0,
    /// Added to the world seed for this node, so two noises differ.
    seed_offset: i32 = 0,
    /// The one input (`hasInput`) or the list (`hasInputs`); `blend` is
    /// `a`, `b`, `mask` in that order.
    inputs: [max_inputs]NodeRef = @splat(none),
    input_count: u8 = 0,
    /// `scale`: `input * factor + offset`.
    factor: f32 = 1,
    /// `clamp`.
    min: f32 = -1,
    max: f32 = 1,
    /// `curve`: `(x, y)` pairs with ascending x, linear between, clamped past
    /// the ends.
    points: [max_curve_points][2]f32 = undefined,
    point_count: u8 = 0,
    /// Erosion: the slope (height per metre) material rests at, the distance
    /// to the neighbours sampled, how much of the difference moves, and how
    /// many passes.
    talus: f32 = 0.5,
    step: f32 = 2,
    strength: f32 = 0.5,
    iterations: u8 = 1,
    /// `caves`: air where the noise is above `threshold`, only within
    /// `max_depth` metres of the surface, fading in over `surface_fade`.
    threshold: f32 = 0.6,
    max_depth: f32 = 40,
    surface_fade: f32 = 4,
    /// `biome`: the classifier's inputs (either may be `none`) and rules.
    temperature: NodeRef = none,
    moisture: NodeRef = none,
    rules: [max_biome_rules]BiomeRule = undefined,
    rule_count: u8 = 0,

    pub fn getName(self: *const Node) []const u8 {
        return self.name[0..self.name_len];
    }

    fn setName(self: *Node, text: []const u8) void {
        const len = @min(text.len, max_name_len);
        @memcpy(self.name[0..len], text[0..len]);
        self.name_len = @intCast(len);
    }
};

/// Where a node is evaluated: the point in the noise domain (metres), two
/// unit tangents for the erosions' neighbours, and — on a planet — the
/// sphere's radius, so a shifted frame is put back on the sphere.
pub const Frame = struct {
    p: [3]f32,
    t1: [3]f32 = .{ 1, 0, 0 },
    t2: [3]f32 = .{ 0, 0, 1 },
    /// 0 for a flat domain.
    radius: f32 = 0,

    /// The frame `a` metres along `t1` and `b` along `t2` from this one.
    pub fn shifted(self: Frame, a: f32, b: f32) Frame {
        var moved = self;
        moved.p = .{
            self.p[0] + self.t1[0] * a + self.t2[0] * b,
            self.p[1] + self.t1[1] * a + self.t2[1] * b,
            self.p[2] + self.t1[2] * a + self.t2[2] * b,
        };
        if (self.radius > 0) {
            const len = @sqrt(moved.p[0] * moved.p[0] + moved.p[1] * moved.p[1] + moved.p[2] * moved.p[2]);
            if (len > 1e-6) {
                const scale = self.radius / len;
                moved.p = .{ moved.p[0] * scale, moved.p[1] * scale, moved.p[2] * scale };
            }
        }
        return moved;
    }
};

/// What a `caves` node says at a point, for the field to carve with.
pub const CaveSample = struct {
    /// The cave noise, 0..1-ish; air where it is above `threshold`.
    value: f32,
    threshold: f32,
    max_depth: f32,
    surface_fade: f32,
};

/// Why a graph could not be read, with the node it happened in (empty when
/// the problem is the file as a whole).
pub const Diag = struct {
    message: [192]u8 = @splat(0),
    message_len: u8 = 0,
    node: [max_name_len]u8 = @splat(0),
    node_len: u8 = 0,

    pub fn text(self: *const Diag) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn nodeName(self: *const Diag) []const u8 {
        return self.node[0..self.node_len];
    }

    fn set(self: *Diag, node: []const u8, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.message, fmt, args) catch self.message[0..];
        self.message_len = @intCast(written.len);
        const len = @min(node.len, max_name_len);
        @memcpy(self.node[0..len], node[0..len]);
        self.node_len = @intCast(len);
    }
};

pub const ParseError = error{ OutOfMemory, InvalidGraph };

/// A parsed, validated graph.
pub const Graph = struct {
    allocator: std.mem.Allocator,
    nodes: []Node,
    surface: NodeRef,
    caves: NodeRef = none,
    biome: NodeRef = none,
    materials: [max_materials][max_material_len]u8 = undefined,
    material_lens: [max_materials]u8 = @splat(0),
    material_count: u8 = 0,
    /// Foliage and rocks on the surface (`scatter.zig`), in file order.
    scatter: [max_scatter_rules]ScatterRule = @splat(.{}),
    scatter_count: u8 = 0,
    /// A hash of the file's text: what a chunk's identity includes.
    signature: u64,

    /// Read and validate `json`. On `InvalidGraph` the reason is in the log
    /// only; `parseDiagnosed` hands it back.
    pub fn parse(allocator: std.mem.Allocator, json: []const u8) ParseError!Graph {
        var diag: Diag = .{};
        return parseDiagnosed(allocator, json, &diag);
    }

    /// Read and validate `json`; on failure `diag` names the node and the
    /// problem (what `check` prints with the file's path).
    pub fn parseDiagnosed(allocator: std.mem.Allocator, json: []const u8, diag: *Diag) ParseError!Graph {
        if (json.len > max_json_bytes) {
            diag.set("", "the graph file is {d} bytes; the most a graph may be is {d}", .{ json.len, max_json_bytes });
            return error.InvalidGraph;
        }
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{ .max_value_len = max_json_bytes }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                diag.set("", "not valid JSON ({s})", .{@errorName(err)});
                return error.InvalidGraph;
            },
        };
        defer parsed.deinit();
        var reader = Reader{ .allocator = allocator, .diag = diag };
        const document = formats.today(parsed.arena.allocator(), .generator, parsed.value) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            var words: [256]u8 = undefined;
            diag.set("", "{s}", .{formats.why(&words, .generator, parsed.value, err)});
            return error.InvalidGraph;
        };
        var graph = try reader.read(document);
        graph.signature = std.hash.Wyhash.hash(0x5EED_6E4A_F00D, json);
        return graph;
    }

    pub fn deinit(self: *Graph) void {
        self.allocator.free(self.nodes);
        self.* = undefined;
    }

    /// The node called `name`, or null.
    pub fn find(self: *const Graph, name: []const u8) ?NodeRef {
        for (self.nodes, 0..) |*node, index| {
            if (std.mem.eql(u8, node.getName(), name)) return @intCast(index);
        }
        return null;
    }

    /// The material named for biome `id`, or null when the graph names none.
    pub fn materialName(self: *const Graph, id: u8) ?[]const u8 {
        if (id >= self.material_count) return null;
        const len = self.material_lens[id];
        if (len == 0) return null;
        return self.materials[id][0..len];
    }

    /// How far below the surface caves may reach (0 without a `caves` node).
    pub fn caveDepth(self: *const Graph) f32 {
        if (self.caves == none) return 0;
        return self.nodes[self.caves].max_depth;
    }

    /// The surface height at `frame`, in units of the component's
    /// `max_height` (the field clamps it to -1..1).
    pub fn surfaceAt(self: *const Graph, frame: Frame, seed: i32) f32 {
        var memo: Memo = .{};
        return self.eval(self.surface, frame, seed, &memo);
    }

    /// The cave field at a point of the volume (not the surface domain), or
    /// null when the graph has no `caves` node.
    pub fn caveAt(self: *const Graph, p: [3]f32, seed: i32) ?CaveSample {
        if (self.caves == none) return null;
        const node = &self.nodes[self.caves];
        const value = noise.ridge3d(
            seed +% node.seed_offset,
            p[0] * node.frequency,
            p[1] * node.frequency,
            p[2] * node.frequency,
            node.octaves,
            node.lacunarity,
            node.persistence,
        );
        return .{ .value = value, .threshold = node.threshold, .max_depth = node.max_depth, .surface_fade = node.surface_fade };
    }

    /// The biome id at `frame` given the normalised height there (0 when
    /// the graph has no `biome` node or no rule holds).
    pub fn biomeAt(self: *const Graph, frame: Frame, seed: i32, height: f32) u8 {
        if (self.biome == none) return 0;
        const node = &self.nodes[self.biome];
        var memo: Memo = .{};
        const temperature = if (node.temperature == none) 0 else self.eval(node.temperature, frame, seed, &memo);
        const moisture = if (node.moisture == none) 0 else self.eval(node.moisture, frame, seed, &memo);
        for (node.rules[0..node.rule_count]) |rule| {
            if (rule.holds(height, temperature, moisture)) return rule.id;
        }
        return 0;
    }

    /// Evaluate any node at `frame` — the console's and the tests' door.
    pub fn evalNode(self: *const Graph, node: NodeRef, frame: Frame, seed: i32) f32 {
        var memo: Memo = .{};
        return self.eval(node, frame, seed, &memo);
    }

    /// Hash of the graph's text.
    pub fn digest(self: *const Graph) u64 {
        return self.signature;
    }

    // ─── Evaluation ────────────────────────────────────────────────────

    /// One point's values, so a node two others share is computed once.
    const Memo = struct {
        values: [max_nodes]f32 = undefined,
        done: std.StaticBitSet(max_nodes) = .empty,
    };

    fn eval(self: *const Graph, ref: NodeRef, frame: Frame, seed: i32, memo: *Memo) f32 {
        if (memo.done.isSet(ref)) return memo.values[ref];
        const value = self.compute(ref, frame, seed, memo);
        memo.values[ref] = value;
        memo.done.set(ref);
        return value;
    }

    fn compute(self: *const Graph, ref: NodeRef, frame: Frame, seed: i32, memo: *Memo) f32 {
        const node = &self.nodes[ref];
        const p = frame.p;
        return switch (node.kind) {
            .constant => node.value,
            .fbm => noise.fbm3d(seed +% node.seed_offset, p[0] * node.frequency, p[1] * node.frequency, p[2] * node.frequency, node.octaves, node.lacunarity, node.persistence) * node.amplitude + node.offset,
            .ridged => noise.ridge3d(seed +% node.seed_offset, p[0] * node.frequency, p[1] * node.frequency, p[2] * node.frequency, node.octaves, node.lacunarity, node.persistence) * node.amplitude + node.offset,
            .billow => noise.billow3d(seed +% node.seed_offset, p[0] * node.frequency, p[1] * node.frequency, p[2] * node.frequency, node.octaves, node.lacunarity, node.persistence) * node.amplitude + node.offset,
            .cellular => noise.cellular3d(seed +% node.seed_offset, p[0] * node.frequency, p[1] * node.frequency, p[2] * node.frequency) * node.amplitude + node.offset,
            .add => blk: {
                var total: f32 = 0;
                for (node.inputs[0..node.input_count]) |input| total += self.eval(input, frame, seed, memo);
                break :blk total;
            },
            .multiply => blk: {
                var total: f32 = 1;
                for (node.inputs[0..node.input_count]) |input| total *= self.eval(input, frame, seed, memo);
                break :blk total;
            },
            .min => blk: {
                var lowest: f32 = std.math.inf(f32);
                for (node.inputs[0..node.input_count]) |input| lowest = @min(lowest, self.eval(input, frame, seed, memo));
                break :blk lowest;
            },
            .max => blk: {
                var highest: f32 = -std.math.inf(f32);
                for (node.inputs[0..node.input_count]) |input| highest = @max(highest, self.eval(input, frame, seed, memo));
                break :blk highest;
            },
            .blend => blk: {
                const a = self.eval(node.inputs[0], frame, seed, memo);
                const b = self.eval(node.inputs[1], frame, seed, memo);
                const mask = std.math.clamp(self.eval(node.inputs[2], frame, seed, memo), 0, 1);
                break :blk a + (b - a) * mask;
            },
            .scale => self.eval(node.inputs[0], frame, seed, memo) * node.factor + node.offset,
            .clamp => std.math.clamp(self.eval(node.inputs[0], frame, seed, memo), node.min, node.max),
            .abs => @abs(self.eval(node.inputs[0], frame, seed, memo)),
            .curve => curveAt(node, self.eval(node.inputs[0], frame, seed, memo)),
            .warp => blk: {
                // Three fbm samples move the point; the input is read there.
                const warp_seed = seed +% node.seed_offset;
                const fx = p[0] * node.frequency;
                const fy = p[1] * node.frequency;
                const fz = p[2] * node.frequency;
                const dx = noise.fbm3d(warp_seed, fx, fy, fz, 3, 2, 0.5) * node.amplitude;
                const dy = noise.fbm3d(warp_seed +% 31, fx + 5.2, fy + 1.3, fz + 7.1, 3, 2, 0.5) * node.amplitude;
                const dz = noise.fbm3d(warp_seed +% 67, fx + 8.3, fy + 2.8, fz + 3.6, 3, 2, 0.5) * node.amplitude;
                var warped = frame;
                warped.p = .{ p[0] + dx, p[1] + dy, p[2] + dz };
                var fresh: Memo = .{};
                break :blk self.eval(node.inputs[0], warped, seed, &fresh);
            },
            .thermal_erosion => self.thermal(node, frame, seed, node.iterations),
            .hydraulic_erosion => self.hydraulic(node, frame, seed),
            // Outputs are not values other nodes read (the reader refuses
            // that); asked anyway, they are 0.
            .caves, .biome => 0,
        };
    }

    /// The input at a frame, from a fresh memo (another point).
    fn inputAt(self: *const Graph, node: *const Node, frame: Frame, seed: i32) f32 {
        var fresh: Memo = .{};
        return self.eval(node.inputs[0], frame, seed, &fresh);
    }

    /// `iterations` passes of talus-limited material transport, each
    /// reading the previous pass at the four neighbours (five samples a
    /// pass, so 5^iterations of the input).
    fn thermal(self: *const Graph, node: *const Node, frame: Frame, seed: i32, iterations: u8) f32 {
        const here = if (iterations <= 1) self.inputAt(node, frame, seed) else self.thermal(node, frame, seed, iterations - 1);
        const rest = node.talus * node.step;
        var delta: f32 = 0;
        const offsets = [4][2]f32{ .{ node.step, 0 }, .{ -node.step, 0 }, .{ 0, node.step }, .{ 0, -node.step } };
        for (offsets) |offset| {
            const neighbour_frame = frame.shifted(offset[0], offset[1]);
            const there = if (iterations <= 1) self.inputAt(node, neighbour_frame, seed) else self.thermal(node, neighbour_frame, seed, iterations - 1);
            const diff = there - here;
            // Past the angle of repose material moves; below it, nothing.
            if (diff > rest) {
                delta += diff - rest;
            } else if (diff < -rest) {
                delta += diff + rest;
            }
        }
        return here + delta * (node.strength * 0.25);
    }

    /// Slope-gated smoothing: where the gradient is steep, the height is
    /// pulled towards its neighbours' mean — the carved-valley look of a
    /// hydraulic pass, per point.
    fn hydraulic(self: *const Graph, node: *const Node, frame: Frame, seed: i32) f32 {
        const here = self.inputAt(node, frame, seed);
        const east = self.inputAt(node, frame.shifted(node.step, 0), seed);
        const west = self.inputAt(node, frame.shifted(-node.step, 0), seed);
        const north = self.inputAt(node, frame.shifted(0, node.step), seed);
        const south = self.inputAt(node, frame.shifted(0, -node.step), seed);
        const mean = (east + west + north + south) * 0.25;
        const gx = (east - west) / (2 * node.step);
        const gz = (north - south) / (2 * node.step);
        const slope = @min(@sqrt(gx * gx + gz * gz) / @max(node.talus, 1e-4), 1);
        return here + (mean - here) * (node.strength * slope);
    }

    fn curveAt(node: *const Node, x: f32) f32 {
        const points = node.points[0..node.point_count];
        if (x <= points[0][0]) return points[0][1];
        const last = points[points.len - 1];
        if (x >= last[0]) return last[1];
        for (points[0 .. points.len - 1], points[1..]) |from, to| {
            if (x < to[0]) {
                const span = to[0] - from[0];
                const t = if (span > 0) (x - from[0]) / span else 0;
                return from[1] + (to[1] - from[1]) * t;
            }
        }
        return last[1];
    }
};

// ─── The reader ────────────────────────────────────────────────────────────

/// A name with no node behind it, as the reader resolves references.
const pending_ref: NodeRef = none;

const Reader = struct {
    allocator: std.mem.Allocator,
    diag: *Diag,
    /// Names of every node in file order (the second pass resolves
    /// references against these).
    names: [max_nodes][]const u8 = undefined,
    count: usize = 0,

    fn fail(self: *Reader, node: []const u8, comptime fmt: []const u8, args: anytype) ParseError {
        self.diag.set(node, fmt, args);
        return error.InvalidGraph;
    }

    fn read(self: *Reader, root: std.json.Value) ParseError!Graph {
        const object = switch (root) {
            .object => |map| map,
            else => return self.fail("", "the graph file must be a JSON object", .{}),
        };
        const nodes_value = object.get("nodes") orelse return self.fail("", "the graph has no \"nodes\" list", .{});
        const list = switch (nodes_value) {
            .array => |array| array.items,
            else => return self.fail("", "\"nodes\" must be a list of node objects", .{}),
        };
        if (list.len == 0) return self.fail("", "the graph has no nodes", .{});
        if (list.len > max_nodes) return self.fail("", "the graph has {d} nodes; the most it may have is {d}", .{ list.len, max_nodes });

        // Pass one: names and kinds, so a reference may point forward.
        for (list, 0..) |value, index| {
            const node_object = switch (value) {
                .object => |map| map,
                else => return self.fail("", "node {d} is not an object", .{index}),
            };
            const name = try self.stringOf(node_object, "name", "") orelse return self.fail("", "node {d} has no \"name\"", .{index});
            if (name.len == 0 or name.len > max_name_len) return self.fail(name, "a node name is 1 to {d} characters", .{max_name_len});
            for (self.names[0..self.count]) |seen| {
                if (std.mem.eql(u8, seen, name)) return self.fail(name, "two nodes are called \"{s}\"", .{name});
            }
            self.names[self.count] = name;
            self.count += 1;
        }

        const nodes = try self.allocator.alloc(Node, list.len);
        errdefer self.allocator.free(nodes);
        for (list, 0..) |value, index| {
            nodes[index] = try self.readNode(value.object, self.names[index]);
        }

        var graph = Graph{ .allocator = self.allocator, .nodes = nodes, .surface = none, .signature = 0 };
        const surface_name = try self.stringOf(object, "surface", "") orelse return self.fail("", "the graph names no \"surface\" node", .{});
        graph.surface = self.resolve(surface_name, "surface") orelse return self.fail("", "\"surface\" names \"{s}\", which is not a node", .{surface_name});
        if (nodes[graph.surface].kind.isOutput()) return self.fail(surface_name, "\"surface\" cannot be a {s} node", .{@tagName(nodes[graph.surface].kind)});
        if (try self.stringOf(object, "caves", "")) |caves_name| {
            graph.caves = self.resolve(caves_name, "caves") orelse return self.fail("", "\"caves\" names \"{s}\", which is not a node", .{caves_name});
            if (nodes[graph.caves].kind != .caves) return self.fail(caves_name, "\"caves\" must name a caves node, not a {s}", .{@tagName(nodes[graph.caves].kind)});
        }
        if (try self.stringOf(object, "biome", "")) |biome_name| {
            graph.biome = self.resolve(biome_name, "biome") orelse return self.fail("", "\"biome\" names \"{s}\", which is not a node", .{biome_name});
            if (nodes[graph.biome].kind != .biome) return self.fail(biome_name, "\"biome\" must name a biome node, not a {s}", .{@tagName(nodes[graph.biome].kind)});
        }
        if (object.get("materials")) |materials| {
            const items = switch (materials) {
                .array => |array| array.items,
                else => return self.fail("", "\"materials\" must be a list of material names, one per biome id", .{}),
            };
            if (items.len > max_materials) return self.fail("", "\"materials\" lists {d} names; the most is {d}", .{ items.len, max_materials });
            for (items, 0..) |item, index| {
                const text = switch (item) {
                    .string => |string| string,
                    else => return self.fail("", "materials[{d}] is not a string", .{index}),
                };
                if (text.len >= max_material_len) return self.fail("", "materials[{d}] is longer than {d} bytes", .{ index, max_material_len - 1 });
                @memcpy(graph.materials[index][0..text.len], text);
                graph.material_lens[index] = @intCast(text.len);
            }
            graph.material_count = @intCast(items.len);
        }
        if (object.get("scatter")) |scatter| try self.readScatter(scatter, &graph);
        try self.checkAcyclic(&graph);
        try self.checkCost(&graph);
        return graph;
    }

    /// The most input evaluations one sample of any node may cost. Erosion
    /// reads its input at five points from a FRESH memo each, so chained
    /// erosion multiplies: fifteen `thermal_erosion` nodes in a row were
    /// 25^15 evaluations a sample, and a 2 KB cloned `.gen.json` hung the
    /// editor at open (2026-11-18). One erosion node of the
    /// most iterations, over a graph of every other kind, is well under it.
    pub const max_sample_cost: u64 = 4096;

    /// Refuse a graph whose worst sample (`cost` below) is past
    /// `max_sample_cost`. Runs after `checkAcyclic`, so the walk ends.
    fn checkCost(self: *Reader, graph: *const Graph) ParseError!void {
        var memo: [max_nodes]u64 = @splat(0);
        for (graph.nodes, 0..) |*node, index| {
            const cost = costOf(graph, @intCast(index), &memo);
            if (cost > max_sample_cost) return self.fail(node.getName(), "one sample of this node reads its inputs {d} times or more (erosion chained on erosion multiplies); the most is {d}", .{ max_sample_cost, max_sample_cost });
        }
    }

    /// A node's cost: one, plus its own fan-out times what its inputs cost
    /// (counted without sharing, as erosion's fresh memos do), saturating.
    fn costOf(graph: *const Graph, ref: NodeRef, memo: *[max_nodes]u64) u64 {
        if (memo[ref] != 0) return memo[ref];
        const node = &graph.nodes[ref];
        const fan_out: u64 = switch (node.kind) {
            .thermal_erosion => std.math.powi(u64, 5, node.iterations) catch std.math.maxInt(u64),
            .hydraulic_erosion => 5,
            else => 1,
        };
        var inputs_cost: u64 = 0;
        for (node.inputs[0..node.input_count]) |input| inputs_cost +|= costOf(graph, input, memo);
        if (node.kind == .biome) {
            inline for (.{ node.temperature, node.moisture }) |input| {
                if (input != none) inputs_cost +|= costOf(graph, input, memo);
            }
        }
        const cost = 1 +| (fan_out *| inputs_cost);
        memo[ref] = cost;
        return cost;
    }

    /// `"scatter": [{"name": "pine", "mesh": "cone", "material": "#2e5a2a",
    /// "biomes": [0], "density": 0.02, "slope_max": 0.3, "scale": [1, 3, 1]}]`
    /// — each rule's findings name the rule the way a node's name the node.
    fn readScatter(self: *Reader, value: std.json.Value, graph: *Graph) ParseError!void {
        const items = switch (value) {
            .array => |array| array.items,
            else => return self.fail("", "\"scatter\" must be a list of scatter rules", .{}),
        };
        if (items.len > max_scatter_rules) return self.fail("", "\"scatter\" lists {d} rules; the most is {d}", .{ items.len, max_scatter_rules });
        for (items, 0..) |item, index| {
            const object = switch (item) {
                .object => |map| map,
                else => return self.fail("", "scatter[{d}] is not an object", .{index}),
            };
            var rule = ScatterRule{};
            const name = try self.stringOf(object, "name", "") orelse return self.fail("", "scatter[{d}] has no \"name\"", .{index});
            if (name.len == 0 or name.len > max_name_len) return self.fail(name, "a scatter rule's name is 1 to {d} characters", .{max_name_len});
            for (graph.scatter[0..graph.scatter_count]) |*seen| {
                if (std.mem.eql(u8, seen.getName(), name)) return self.fail(name, "two scatter rules are called \"{s}\"", .{name});
            }
            @memcpy(rule.name[0..name.len], name);
            rule.name_len = @intCast(name.len);
            var keys = object.iterator();
            while (keys.next()) |entry| {
                const allowed = [_][]const u8{ "name", "comment", "mesh", "material", "biomes", "density", "slope_max", "scale", "scale_jitter", "sink", "seed_offset", "max_level" };
                const known = for (allowed) |key| {
                    if (std.mem.eql(u8, key, entry.key_ptr.*)) break true;
                } else false;
                if (!known) return self.fail(name, "a scatter rule has no parameter \"{s}\"", .{entry.key_ptr.*});
            }
            const mesh = try self.stringOf(object, "mesh", name) orelse return self.fail(name, "a scatter rule needs a \"mesh\" (cube, sphere, plane, cylinder, cone, torus)", .{});
            rule.mesh = for (wfc.primitive_names, 0..) |known, position| {
                if (std.mem.eql(u8, known, mesh)) break @intCast(position);
            } else return self.fail(name, "\"mesh\" is \"{s}\"; a scatter rule draws a cube, sphere, plane, cylinder, cone or torus", .{mesh});
            if (try self.stringOf(object, "material", name)) |material| {
                if (material.len >= max_material_len) return self.fail(name, "\"material\" is longer than {d} bytes", .{max_material_len - 1});
                @memcpy(rule.material[0..material.len], material);
                rule.material_len = @intCast(material.len);
            }
            if (object.get("biomes")) |biomes| {
                const list = switch (biomes) {
                    .array => |array| array.items,
                    else => return self.fail(name, "\"biomes\" must be a list of biome ids (0 to 15)", .{}),
                };
                for (list) |id_value| {
                    const id = try self.numberValue(id_value, name, "biomes", 0, @floatFromInt(max_materials - 1));
                    rule.biomes |= @as(u16, 1) << @intFromFloat(id);
                }
            }
            rule.density = try self.numberOf(object, "density", name, rule.density, 0, 4);
            rule.slope_max = try self.numberOf(object, "slope_max", name, rule.slope_max, 0, 2);
            if (object.get("scale")) |scale_value| {
                switch (scale_value) {
                    .array => |array| {
                        if (array.items.len != 3) return self.fail(name, "\"scale\" is a number or [x, y, z]", .{});
                        for (array.items, 0..) |axis, position| rule.scale[position] = try self.numberValue(axis, name, "scale", 0.001, 1000);
                    },
                    else => {
                        const uniform = try self.numberValue(scale_value, name, "scale", 0.001, 1000);
                        rule.scale = .{ uniform, uniform, uniform };
                    },
                }
            }
            rule.scale_jitter = try self.numberOf(object, "scale_jitter", name, rule.scale_jitter, 0, 0.95);
            rule.sink = try self.numberOf(object, "sink", name, rule.sink, -100, 100);
            rule.seed_offset = @intFromFloat(try self.numberOf(object, "seed_offset", name, @floatFromInt(rule.seed_offset), -1e9, 1e9));
            rule.max_level = @intFromFloat(try self.numberOf(object, "max_level", name, 0, 0, 3));
            graph.scatter[graph.scatter_count] = rule;
            graph.scatter_count += 1;
        }
    }

    fn resolve(self: *Reader, name: []const u8, _: []const u8) ?NodeRef {
        for (self.names[0..self.count], 0..) |seen, index| {
            if (std.mem.eql(u8, seen, name)) return @intCast(index);
        }
        return null;
    }

    fn readNode(self: *Reader, object: std.json.ObjectMap, name: []const u8) ParseError!Node {
        var node = Node{};
        node.setName(name);
        const kind_name = try self.stringOf(object, "kind", name) orelse return self.fail(name, "the node has no \"kind\"", .{});
        node.kind = std.meta.stringToEnum(Kind, kind_name) orelse return self.fail(name, "unknown node kind \"{s}\" (constant, fbm, ridged, billow, cellular, add, multiply, min, max, blend, scale, clamp, abs, curve, warp, thermal_erosion, hydraulic_erosion, caves, biome)", .{kind_name});

        // Every key must be one the kind takes, so a typo is a finding.
        var keys = object.iterator();
        while (keys.next()) |entry| {
            if (!keyAllowed(node.kind, entry.key_ptr.*)) return self.fail(name, "a {s} node has no parameter \"{s}\"", .{ @tagName(node.kind), entry.key_ptr.* });
        }

        switch (node.kind) {
            .constant => node.value = try self.numberOf(object, "value", name, 0, -1e9, 1e9),
            .fbm, .ridged, .billow, .cellular, .caves, .warp => {
                node.frequency = try self.numberOf(object, "frequency", name, node.frequency, 1e-6, 1e4);
                node.octaves = @intFromFloat(try self.numberOf(object, "octaves", name, @floatFromInt(node.octaves), 1, 8));
                node.lacunarity = try self.numberOf(object, "lacunarity", name, node.lacunarity, 1, 4);
                node.persistence = try self.numberOf(object, "persistence", name, node.persistence, 0, 1);
                node.amplitude = try self.numberOf(object, "amplitude", name, node.amplitude, -1e6, 1e6);
                node.offset = try self.numberOf(object, "offset", name, node.offset, -1e6, 1e6);
                node.seed_offset = @intFromFloat(try self.numberOf(object, "seed_offset", name, @floatFromInt(node.seed_offset), -1e9, 1e9));
                if (node.kind == .caves) {
                    node.threshold = try self.numberOf(object, "threshold", name, node.threshold, 0, 1);
                    node.max_depth = try self.numberOf(object, "max_depth", name, node.max_depth, 0, 1e6);
                    node.surface_fade = try self.numberOf(object, "surface_fade", name, node.surface_fade, 0, 1e6);
                }
                if (node.kind == .warp) try self.readInput(object, name, &node);
            },
            .add, .multiply, .min, .max => {
                const list_value = object.get("inputs") orelse return self.fail(name, "a {s} node needs an \"inputs\" list", .{@tagName(node.kind)});
                const items = switch (list_value) {
                    .array => |array| array.items,
                    else => return self.fail(name, "\"inputs\" must be a list of node names", .{}),
                };
                if (items.len < 2 or items.len > max_inputs) return self.fail(name, "\"inputs\" lists {d} names; a {s} takes 2 to {d}", .{ items.len, @tagName(node.kind), max_inputs });
                for (items, 0..) |item, index| {
                    const text = switch (item) {
                        .string => |string| string,
                        else => return self.fail(name, "inputs[{d}] is not a node name", .{index}),
                    };
                    node.inputs[index] = try self.inputRef(name, text);
                }
                node.input_count = @intCast(items.len);
            },
            .blend => {
                node.inputs[0] = try self.inputRef(name, try self.stringOf(object, "a", name) orelse return self.fail(name, "a blend node needs \"a\", \"b\" and \"mask\"", .{}));
                node.inputs[1] = try self.inputRef(name, try self.stringOf(object, "b", name) orelse return self.fail(name, "a blend node needs \"a\", \"b\" and \"mask\"", .{}));
                node.inputs[2] = try self.inputRef(name, try self.stringOf(object, "mask", name) orelse return self.fail(name, "a blend node needs \"a\", \"b\" and \"mask\"", .{}));
                node.input_count = 3;
            },
            .scale => {
                try self.readInput(object, name, &node);
                node.factor = try self.numberOf(object, "factor", name, node.factor, -1e6, 1e6);
                node.offset = try self.numberOf(object, "offset", name, node.offset, -1e6, 1e6);
            },
            .clamp => {
                try self.readInput(object, name, &node);
                node.min = try self.numberOf(object, "min", name, node.min, -1e9, 1e9);
                node.max = try self.numberOf(object, "max", name, node.max, -1e9, 1e9);
                if (node.min > node.max) return self.fail(name, "\"min\" ({d}) is above \"max\" ({d})", .{ node.min, node.max });
            },
            .abs => try self.readInput(object, name, &node),
            .curve => {
                try self.readInput(object, name, &node);
                const points_value = object.get("points") orelse return self.fail(name, "a curve node needs a \"points\" list of [x, y] pairs", .{});
                const items = switch (points_value) {
                    .array => |array| array.items,
                    else => return self.fail(name, "\"points\" must be a list of [x, y] pairs", .{}),
                };
                if (items.len < 2 or items.len > max_curve_points) return self.fail(name, "\"points\" has {d} pairs; a curve takes 2 to {d}", .{ items.len, max_curve_points });
                for (items, 0..) |item, index| {
                    const pair = switch (item) {
                        .array => |array| array.items,
                        else => return self.fail(name, "points[{d}] is not an [x, y] pair", .{index}),
                    };
                    if (pair.len != 2) return self.fail(name, "points[{d}] is not an [x, y] pair", .{index});
                    node.points[index] = .{ try self.numberValue(pair[0], name, "points", -1e9, 1e9), try self.numberValue(pair[1], name, "points", -1e9, 1e9) };
                    if (index > 0 and node.points[index][0] <= node.points[index - 1][0]) return self.fail(name, "points[{d}].x must be above points[{d}].x (x ascends)", .{ index, index - 1 });
                }
                node.point_count = @intCast(items.len);
            },
            .thermal_erosion, .hydraulic_erosion => {
                try self.readInput(object, name, &node);
                node.talus = try self.numberOf(object, "talus", name, node.talus, 0, 1e4);
                node.step = try self.numberOf(object, "step", name, node.step, 1e-3, 1e6);
                node.strength = try self.numberOf(object, "strength", name, node.strength, 0, 1);
                node.iterations = @intFromFloat(try self.numberOf(object, "iterations", name, @floatFromInt(node.iterations), 1, @floatFromInt(max_erosion_iterations)));
            },
            .biome => {
                if (try self.stringOf(object, "temperature", name)) |text| node.temperature = try self.inputRef(name, text);
                if (try self.stringOf(object, "moisture", name)) |text| node.moisture = try self.inputRef(name, text);
                const rules_value = object.get("rules") orelse return self.fail(name, "a biome node needs a \"rules\" list", .{});
                const items = switch (rules_value) {
                    .array => |array| array.items,
                    else => return self.fail(name, "\"rules\" must be a list of rule objects", .{}),
                };
                if (items.len == 0 or items.len > max_biome_rules) return self.fail(name, "\"rules\" has {d} rules; a biome takes 1 to {d}", .{ items.len, max_biome_rules });
                for (items, 0..) |item, index| {
                    const rule_object = switch (item) {
                        .object => |map| map,
                        else => return self.fail(name, "rules[{d}] is not an object", .{index}),
                    };
                    var rule = BiomeRule{};
                    var rule_keys = rule_object.iterator();
                    while (rule_keys.next()) |entry| {
                        if (!ruleKeyAllowed(entry.key_ptr.*)) return self.fail(name, "rules[{d}] has no parameter \"{s}\"", .{ index, entry.key_ptr.* });
                    }
                    rule.id = @intFromFloat(try self.numberOf(rule_object, "id", name, 0, 0, @floatFromInt(max_materials - 1)));
                    rule.height_min = try self.numberOf(rule_object, "height_min", name, rule.height_min, -1e9, 1e9);
                    rule.height_max = try self.numberOf(rule_object, "height_max", name, rule.height_max, -1e9, 1e9);
                    rule.temperature_min = try self.numberOf(rule_object, "temperature_min", name, rule.temperature_min, -1e9, 1e9);
                    rule.temperature_max = try self.numberOf(rule_object, "temperature_max", name, rule.temperature_max, -1e9, 1e9);
                    rule.moisture_min = try self.numberOf(rule_object, "moisture_min", name, rule.moisture_min, -1e9, 1e9);
                    rule.moisture_max = try self.numberOf(rule_object, "moisture_max", name, rule.moisture_max, -1e9, 1e9);
                    node.rules[index] = rule;
                }
                node.rule_count = @intCast(items.len);
            },
        }
        return node;
    }

    fn readInput(self: *Reader, object: std.json.ObjectMap, name: []const u8, node: *Node) ParseError!void {
        const text = try self.stringOf(object, "input", name) orelse return self.fail(name, "a {s} node needs an \"input\"", .{@tagName(node.kind)});
        node.inputs[0] = try self.inputRef(name, text);
        node.input_count = 1;
    }

    /// A reference to a node another node reads: it must exist and must not
    /// be an output (`caves`, `biome`) — checked once every kind is known.
    fn inputRef(self: *Reader, name: []const u8, text: []const u8) ParseError!NodeRef {
        return self.resolve(text, name) orelse self.fail(name, "\"{s}\" is not a node in this graph", .{text});
    }

    fn stringOf(self: *Reader, object: std.json.ObjectMap, key: []const u8, node: []const u8) ParseError!?[]const u8 {
        const value = object.get(key) orelse return null;
        return switch (value) {
            .string => |string| string,
            .null => null,
            else => self.fail(node, "\"{s}\" must be a string", .{key}),
        };
    }

    fn numberOf(self: *Reader, object: std.json.ObjectMap, key: []const u8, node: []const u8, default: f32, low: f32, high: f32) ParseError!f32 {
        const value = object.get(key) orelse return default;
        return self.numberValue(value, node, key, low, high);
    }

    fn numberValue(self: *Reader, value: std.json.Value, node: []const u8, key: []const u8, low: f32, high: f32) ParseError!f32 {
        const number: f64 = switch (value) {
            .integer => |integer| @floatFromInt(integer),
            .float => |float| float,
            else => return self.fail(node, "\"{s}\" must be a number", .{key}),
        };
        if (!std.math.isFinite(number)) return self.fail(node, "\"{s}\" is not a finite number", .{key});
        const narrowed: f32 = @floatCast(number);
        if (narrowed < low or narrowed > high) return self.fail(node, "\"{s}\" is {d}; it must be between {d} and {d}", .{ key, narrowed, low, high });
        return narrowed;
    }

    /// The graph must be a DAG, and an output node is nobody's input.
    fn checkAcyclic(self: *Reader, graph: *const Graph) ParseError!void {
        for (graph.nodes) |*node| {
            for (node.inputs[0..node.input_count]) |input| {
                if (graph.nodes[input].kind.isOutput()) return self.fail(node.getName(), "\"{s}\" is a {s} node, an output; it cannot be an input", .{ graph.nodes[input].getName(), @tagName(graph.nodes[input].kind) });
            }
            if (node.kind == .biome) {
                inline for (.{ node.temperature, node.moisture }) |input| {
                    if (input != none and graph.nodes[input].kind.isOutput()) return self.fail(node.getName(), "\"{s}\" is an output; it cannot be a biome's input", .{graph.nodes[input].getName()});
                }
            }
        }
        // Three colours: unvisited, on the path, finished.
        var state: [max_nodes]u8 = @splat(0);
        for (graph.nodes, 0..) |_, index| {
            if (state[index] == 0) try self.visit(graph, @intCast(index), &state);
        }
    }

    fn visit(self: *Reader, graph: *const Graph, ref: NodeRef, state: *[max_nodes]u8) ParseError!void {
        state[ref] = 1;
        const node = &graph.nodes[ref];
        var inputs: [max_inputs + 2]NodeRef = undefined;
        var count: usize = 0;
        for (node.inputs[0..node.input_count]) |input| {
            inputs[count] = input;
            count += 1;
        }
        if (node.kind == .biome) {
            if (node.temperature != none) {
                inputs[count] = node.temperature;
                count += 1;
            }
            if (node.moisture != none) {
                inputs[count] = node.moisture;
                count += 1;
            }
        }
        for (inputs[0..count]) |input| {
            if (state[input] == 1) return self.fail(node.getName(), "a cycle: \"{s}\" reads \"{s}\", which reads back to it", .{ node.getName(), graph.nodes[input].getName() });
            if (state[input] == 0) try self.visit(graph, input, state);
        }
        state[ref] = 2;
    }
};

/// Keys every node may carry.
const common_keys = [_][]const u8{ "name", "kind", "comment" };

fn keyAllowed(kind: Kind, key: []const u8) bool {
    for (common_keys) |common| {
        if (std.mem.eql(u8, key, common)) return true;
    }
    const allowed: []const []const u8 = switch (kind) {
        .constant => &.{"value"},
        .fbm, .ridged, .billow, .cellular => &.{ "frequency", "octaves", "lacunarity", "persistence", "amplitude", "offset", "seed_offset" },
        .caves => &.{ "frequency", "octaves", "lacunarity", "persistence", "amplitude", "offset", "seed_offset", "threshold", "max_depth", "surface_fade" },
        .warp => &.{ "input", "frequency", "octaves", "lacunarity", "persistence", "amplitude", "offset", "seed_offset" },
        .add, .multiply, .min, .max => &.{"inputs"},
        .blend => &.{ "a", "b", "mask" },
        .scale => &.{ "input", "factor", "offset" },
        .clamp => &.{ "input", "min", "max" },
        .abs => &.{"input"},
        .curve => &.{ "input", "points" },
        .thermal_erosion, .hydraulic_erosion => &.{ "input", "talus", "step", "strength", "iterations" },
        .biome => &.{ "temperature", "moisture", "rules" },
    };
    for (allowed) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn ruleKeyAllowed(key: []const u8) bool {
    const allowed = [_][]const u8{ "id", "name", "comment", "height_min", "height_max", "temperature_min", "temperature_max", "moisture_min", "moisture_max" };
    for (allowed) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// **The graph a `Planet` or `TerrainVolume` with no `graph` file uses**: an
/// earth-like world — continents from low-frequency fbm, ridged mountains
/// blended in over the land, caves in the first 30 m, and five biomes
/// (grass, sand, rock, snow, sea floor) with a material each. No erosion
/// node: one thermal pass is five more evaluations of everything below it
/// per sample, and the shipped chain is what a 2 m dig remeshes inside 16 ms
/// (`gate27a_tests.zig`); add one where the look is worth it.
pub const default_json =
    \\{
    \\  "surface": "relief",
    \\  "caves": "caves",
    \\  "biome": "biome",
    \\  "materials": ["#3f7a34", "#c9b784", "#7d8287", "#eef2f5", "#2f5d86"],
    \\  "nodes": [
    \\    {"name": "continents", "kind": "fbm", "frequency": 0.012, "octaves": 5, "persistence": 0.5},
    \\    {"name": "mountains", "kind": "ridged", "frequency": 0.03, "octaves": 4, "seed_offset": 500},
    \\    {"name": "land", "kind": "curve", "input": "continents", "points": [[-1, 0], [0, 0], [0.35, 1], [1, 1]]},
    \\    {"name": "relief", "kind": "blend", "a": "continents", "b": "mountains", "mask": "land"},
    \\    {"name": "temperature", "kind": "fbm", "frequency": 0.008, "octaves": 3, "seed_offset": 900},
    \\    {"name": "moisture", "kind": "fbm", "frequency": 0.01, "octaves": 3, "seed_offset": 1300},
    \\    {"name": "caves", "kind": "caves", "frequency": 0.05, "octaves": 3, "threshold": 0.84, "max_depth": 30, "surface_fade": 6, "seed_offset": 1000},
    \\    {"name": "biome", "kind": "biome", "temperature": "temperature", "moisture": "moisture", "rules": [
    \\      {"id": 4, "height_max": -0.15},
    \\      {"id": 3, "height_min": 0.7},
    \\      {"id": 2, "height_min": 0.45},
    \\      {"id": 1, "temperature_min": 0.2, "moisture_max": 0.0},
    \\      {"id": 0}
    \\    ]}
    \\  ]
    \\}
    \\
;

test {
    _ = @import("graph_tests.zig");
}
