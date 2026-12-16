//! Reading a Draco-compressed mesh (`KHR_draco_mesh_compression`): both
//! connectivity methods, every prediction an encoder of today writes and every
//! attribute type. Used when a model is imported, so a game never carries it.
//!
//! Ported from Google's Draco 1.5.7 (Apache-2.0; PORTING.md has the version,
//! what was left out and how it is proved): `draco_tests.zig` compares this
//! decoder's every triangle and every byte of every value against what the
//! reference decoder answered. Only bitstream 2.2 is read — the one the glTF
//! extension names.
//!
//! The bytes are a stranger's. What they may spend is a `Budget`, the corner
//! table refuses any join that would make a walk endless, and arithmetic wraps
//! where the reference's does.
const std = @import("std");
const entropy = @import("draco_entropy.zig");
const corner_table = @import("draco_corners.zig");
const predict = @import("draco_predict.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;
const Reader = entropy.Reader;
const BitDecoder = entropy.BitDecoder;
const CornerTable = corner_table.CornerTable;
const Seams = corner_table.Seams;
const Order = corner_table.Order;
const none = corner_table.none;
const next = corner_table.next;
const previous = corner_table.previous;

pub const Error = entropy.Error || error{
    /// Not a Draco mesh at all.
    NotDraco,
    /// A bitstream other than 2.2, or a point cloud.
    Unsupported,
};

/// How one number of an attribute is stored.
pub const Number = enum(u8) {
    i8 = 1,
    u8 = 2,
    i16 = 3,
    u16 = 4,
    i32 = 5,
    u32 = 6,
    i64 = 7,
    u64 = 8,
    f32 = 9,
    f64 = 10,
    bool = 11,

    pub fn size(self: Number) usize {
        return switch (self) {
            .i8, .u8, .bool => 1,
            .i16, .u16 => 2,
            .i32, .u32, .f32 => 4,
            .i64, .u64, .f64 => 8,
        };
    }
};

pub const Kind = enum(u8) { position, normal, color, tex_coord, generic };

pub const Attribute = struct {
    kind: Kind,
    number: Number,
    components: u8,
    normalized: bool,
    /// What the glTF extension names the attribute by.
    id: u32,
    /// The distinct values, packed, little-endian.
    bytes: []const u8 = &.{},
    /// The value each point has.
    value_of_point: []const u32 = &.{},

    pub fn stride(self: *const Attribute) usize {
        return self.number.size() * self.components;
    }

    /// The bytes of `point`'s value.
    pub fn at(self: *const Attribute, point: usize) []const u8 {
        return self.bytes[@as(usize, self.value_of_point[point]) * self.stride() ..][0..self.stride()];
    }
};

pub const Mesh = struct {
    point_count: u32,
    triangles: []const [3]u32,
    attributes: []const Attribute,

    pub fn attribute(self: *const Mesh, id: u32) ?*const Attribute {
        for (self.attributes) |*each| if (each.id == id) return each;
        return null;
    }
};

/// Decode `bytes` into `arena`, which also holds everything the work needs on
/// the way: give it one to throw away once the mesh has been copied out.
pub fn decode(arena: Allocator, budget: *Budget, bytes: []const u8) Error!Mesh {
    if (!std.mem.startsWith(u8, bytes, "DRACO")) return error.NotDraco;
    var reader = Reader{ .bytes = bytes, .at = 5 };
    const major = try reader.byte();
    const minor = try reader.byte();
    if (major != 2 or minor != 2) return error.Unsupported;
    if (try reader.byte() != 1) return error.Unsupported;
    const method = try reader.byte();
    if (try reader.int(u16) & 0x8000 != 0) try skipMetadata(&reader);
    var decoder = Decoder{ .arena = arena, .budget = budget, .reader = &reader };
    switch (method) {
        0 => try decoder.listedTriangles(),
        1 => try decoder.edgeBreaker(),
        else => return error.BadData,
    }
    try decoder.readAttributes();
    return decoder.finish();
}

/// Names and values the encoder was asked to keep. glTF has no use for them.
fn skipMetadata(reader: *Reader) Error!void {
    const attribute_count = try reader.varint(u32);
    for (0..attribute_count) |_| {
        _ = try reader.varint(u32);
        try skipOneMetadata(reader);
    }
    try skipOneMetadata(reader);
}

fn skipOneMetadata(reader: *Reader) Error!void {
    // Nested entries follow in order, so a count of those still to come is all
    // the nesting there is to remember.
    var waiting: usize = 0;
    var named = false;
    while (true) {
        if (named) _ = try reader.take(try reader.byte());
        for (0..try reader.varint(u32)) |_| {
            _ = try reader.take(try reader.byte());
            const size = try reader.varint(u32);
            if (size == 0) return error.BadData;
            _ = try reader.take(size);
        }
        const nested = try reader.varint(u32);
        if (nested > reader.left()) return error.BadData;
        waiting += nested;
        if (waiting == 0) return;
        waiting -= 1;
        named = true;
    }
}

const Coding = enum(u8) { generic, integer, quantized, normal };

/// An attribute on its way: whole numbers first, then what they stand for.
const Pending = struct {
    attribute: Attribute,
    coding: Coding = .generic,
    /// Numbers per value while they are whole: two for a normal.
    stored_components: usize = 0,
    stored: []i32 = &.{},
    ready: bool = false,
};

/// Attributes written together, in one order.
const Group = struct {
    first: usize = 0,
    count: usize = 0,
    /// The edge-breaker only: which seams the group is cut along, if any.
    seams: ?usize = null,
    walk: Order.Walk = .depth_first,
};

const Decoder = struct {
    arena: Allocator,
    budget: *Budget,
    reader: *Reader,
    point_count: u32 = 0,
    triangles: [][3]u32 = &.{},
    pending: std.ArrayList(Pending) = .empty,
    /// The edge-breaker's, null for a mesh that lists its triangles.
    table: ?CornerTable = null,
    seams: []Seams = &.{},

    fn setPointCount(self: *Decoder, count: usize) Error!void {
        if (count > std.math.maxInt(i32)) return error.BadData;
        self.point_count = @intCast(count);
    }

    fn listedTriangles(self: *Decoder) Error!void {
        const reader = self.reader;
        const count = try reader.varint(u32);
        try self.setPointCount(try reader.varint(u32));
        if (count > std.math.maxInt(u32) / 3) return error.BadData;
        try self.budget.spend(@as(u64, count) * 3 + self.point_count);
        self.triangles = try self.arena.alloc([3]u32, count);
        const flat = std.mem.sliceAsBytes(self.triangles);
        const indices: []u32 = @alignCast(std.mem.bytesAsSlice(u32, flat));
        if (try reader.byte() == 0) {
            try entropy.decodeSymbols(self.arena, self.budget, reader, 1, indices);
            var last: i32 = 0;
            for (indices) |*index| {
                // The sign is the low bit here, without the "minus one".
                const far: i32 = @intCast(index.* >> 1);
                last = std.math.add(i32, last, if (index.* & 1 != 0) -far else far) catch return error.BadData;
                if (last < 0) return error.BadData;
                index.* = @intCast(last);
            }
        } else for (indices) |*index| {
            index.* = if (self.point_count < 1 << 8)
                try reader.byte()
            else if (self.point_count < 1 << 16)
                try reader.int(u16)
            else if (self.point_count < 1 << 21)
                try reader.varint(u32)
            else
                try reader.int(u32);
        }
        for (indices) |index| if (index >= self.point_count) return error.BadData;
    }

    fn edgeBreaker(self: *Decoder) Error!void {
        var breaker = try EdgeBreaker.read(self);
        const vertex_count = try breaker.run();
        self.table = breaker.table;
        self.seams = breaker.seams;
        const table = &self.table.?;
        if (self.seams.len > 0) try self.cutSeams(&breaker.seam_bits);
        try self.budget.spend(table.vertices.len);
        self.triangles = try self.arena.alloc([3]u32, table.faceCount());
        if (self.seams.len == 0) {
            for (self.triangles, 0..) |*triangle, face| triangle.* = table.vertices[face * 3 ..][0..3].*;
            try self.setPointCount(vertex_count);
        } else try self.splitPoints(breaker.open);
        for (self.triangles) |triangle| for (triangle) |point| {
            if (point >= self.point_count) return error.BadData;
        };
    }

    fn cutSeams(self: *Decoder, bits: *const []BitDecoder) Error!void {
        const table = &self.table.?;
        try self.budget.spend(table.vertices.len * self.seams.len);
        for (0..table.faceCount()) |face| {
            const first: u32 = @intCast(face * 3);
            for ([_]u32{ first, first + 1, first + 2 }) |corner| {
                const across = table.opposite(corner);
                // Each edge once, with the face that comes first.
                if (across != none and across / 3 < face) continue;
                for (self.seams, bits.*) |*seams, *decoder| {
                    if (across == none or decoder.next()) try seams.cut(table, corner);
                }
            }
        }
        for (self.seams) |*seams| try seams.number(self.arena, table);
    }

    /// One point per vertex and per distinct set of attribute values there.
    fn splitPoints(self: *Decoder, open: []const bool) Error!void {
        const table = &self.table.?;
        try self.budget.spend(table.vertices.len * self.seams.len);
        const point_of = try self.arena.alloc(u32, table.vertices.len);
        @memset(point_of, none);
        var count: u32 = 0;
        for (table.leftmost.items, 0..) |leftmost, vertex| {
            if (leftmost == none) continue;
            const first = if (open[vertex]) leftmost else try self.firstAfterSeam(leftmost);
            point_of[first] = count;
            count += 1;
            var last = first;
            var corner = table.swingRight(first);
            while (corner != none and corner != first) : (corner = table.swingRight(corner)) {
                const split = for (self.seams) |*seams| {
                    if (seams.vertices[corner] != seams.vertices[last]) break true;
                } else false;
                point_of[corner] = if (split) count else point_of[last];
                count += @intFromBool(split);
                last = corner;
            }
        }
        for (self.triangles, 0..) |*triangle, face| triangle.* = point_of[face * 3 ..][0..3].*;
        try self.setPointCount(count);
    }

    /// Where to start around a closed vertex: just past a seam, so that the
    /// corners between two seams are met in one run.
    fn firstAfterSeam(self: *Decoder, start: u32) Error!u32 {
        const table = &self.table.?;
        for (self.seams) |*seams| {
            const vertex = table.vertex(start);
            if (vertex >= seams.vertex_on_seam.len) return error.BadData;
            if (!seams.vertex_on_seam[vertex]) continue;
            var corner = table.swingRight(start);
            while (corner != start) : (corner = table.swingRight(corner)) {
                if (corner == none) return error.BadData;
                if (seams.vertices[corner] != seams.vertices[start]) return corner;
            }
        }
        return start;
    }

    fn readAttributes(self: *Decoder) Error!void {
        const reader = self.reader;
        const groups = try self.arena.alloc(Group, try reader.byte());
        @memset(groups, .{});
        if (self.table != null) try self.readWalks(groups);
        for (groups) |*group| {
            group.first = self.pending.items.len;
            group.count = try reader.varint(u32);
            // Five bytes is the least a description takes.
            if (group.count == 0 or group.count > reader.left() / 5) return error.BadData;
            for (0..group.count) |_| {
                const kind = std.enums.fromInt(Kind, try reader.byte()) orelse return error.BadData;
                const number = std.enums.fromInt(Number, try reader.byte()) orelse return error.BadData;
                const components = try reader.byte();
                if (components == 0) return error.BadData;
                const normalized = try reader.byte() != 0;
                try self.pending.append(self.arena, .{ .attribute = .{
                    .kind = kind,
                    .number = number,
                    .components = components,
                    .normalized = normalized,
                    .id = try reader.varint(u32),
                } });
            }
            for (self.pending.items[group.first..]) |*pending| {
                pending.coding = std.enums.fromInt(Coding, try reader.byte()) orelse return error.BadData;
                const attribute = &pending.attribute;
                pending.stored_components = if (pending.coding == .normal) 2 else attribute.components;
                switch (pending.coding) {
                    .generic => {},
                    .integer => if (attribute.number.size() > 4 or attribute.number == .f32 or attribute.number == .bool) return error.BadData,
                    .quantized => if (attribute.number != .f32) return error.BadData,
                    .normal => if (attribute.number != .f32 or attribute.components != 3) return error.BadData,
                }
            }
        }
        for (groups) |group| try self.readGroup(group);
    }

    /// Each group's own words about how the encoder walked the mesh for it.
    fn readWalks(self: *Decoder, groups: []Group) Error!void {
        const taken = try self.arena.alloc(bool, self.seams.len + 1);
        @memset(taken, false);
        for (groups) |*group| {
            const which = try self.reader.int(i8);
            const per_corner = try self.reader.byte() != 0;
            group.walk = switch (try self.reader.byte()) {
                0 => .depth_first,
                1 => .prediction_degree,
                else => return error.BadData,
            };
            const slot: usize = if (which < 0) self.seams.len else @intCast(which);
            if (slot > self.seams.len or (which >= 0 and slot == self.seams.len) or taken[slot]) return error.BadData;
            taken[slot] = true;
            if (!per_corner) continue;
            if (which < 0 or group.walk != .depth_first) return error.BadData;
            group.seams = slot;
        }
    }

    fn readGroup(self: *Decoder, group: Group) Error!void {
        const members = self.pending.items[group.first..][0..group.count];
        const value_of_point = try self.arena.alloc(u32, self.point_count);
        var points: []u32 = undefined;
        var layout: ?predict.Layout = null;
        if (self.table) |*table| {
            const view = corner_table.View{ .table = table, .seams = if (group.seams) |index| &self.seams[index] else null };
            const order = try Order.init(self.arena, self.arena, self.budget, view, group.walk);
            points = try self.arena.alloc(u32, order.corners.items.len);
            for (points, order.corners.items) |*point, corner| point.* = self.triangles[corner / 3][corner % 3];
            @memset(value_of_point, none);
            for (0..table.vertices.len) |corner| {
                const vertex = view.vertex(@intCast(corner));
                if (vertex >= order.value_of.len) return error.BadData;
                value_of_point[self.triangles[corner / 3][corner % 3]] = order.value_of[vertex];
            }
            for (value_of_point) |value| if (value >= points.len) return error.BadData;
            layout = .{ .view = view, .corners_of = order.corners.items, .value_of = order.value_of };
        } else {
            points = value_of_point;
            for (points, 0..) |*point, index| point.* = @intCast(index);
        }
        for (members) |*pending| {
            pending.attribute.value_of_point = value_of_point;
            try self.budget.spend(@as(u64, points.len) * pending.attribute.components);
            if (pending.coding == .generic) {
                pending.attribute.bytes = try self.reader.take(points.len * pending.attribute.stride());
            } else {
                pending.stored = try self.arena.alloc(i32, points.len * pending.stored_components);
                try self.readWhole(pending, layout, points);
                pending.ready = true;
            }
        }
        for (members) |*pending| if (pending.coding != .generic) try self.restore(pending);
    }

    /// The numbers as the encoder rounded them.
    fn readWhole(self: *Decoder, pending: *Pending, layout: ?predict.Layout, points: []const u32) Error!void {
        const reader = self.reader;
        const values = pending.stored;
        const components = pending.stored_components;
        var method = try reader.int(i8);
        if (method < -2 or method > 6) return error.BadData;
        var transform: i8 = -1;
        if (method != -2) {
            transform = try reader.int(i8);
            if (transform < -1 or transform > 3) return error.BadData;
            // A transform that does not go with the attribute means no guess
            // was made at all.
            const fits = if (pending.coding == .normal) transform == 2 or transform == 3 else transform == 1;
            if (!fits) method = -2;
        }
        if (method == 3 or method == 2) return error.BadData;
        if (try reader.byte() != 0) {
            try entropy.decodeSymbols(self.arena, self.budget, reader, components, @ptrCast(values));
        } else {
            const width = try reader.byte();
            if (width > 4) return error.BadData;
            const raw = try reader.take(std.math.mul(usize, width, values.len) catch return error.Truncated);
            for (values, 0..) |*value, index| {
                var whole: u32 = 0;
                for (raw[index * width ..][0..width], 0..) |part, at| whole |= @as(u32, part) << @intCast(at * 8);
                value.* = @bitCast(whole);
            }
        }
        // A correction to a normal is never negative; everything else folds
        // the sign into the low bit.
        if (method == -2 or pending.coding != .normal) {
            for (values) |*value| value.* = entropy.signedOf(@bitCast(value.*));
        }
        if (method == -2) return;
        if (pending.coding == .normal) {
            if (method == 6) if (layout) |of| {
                const positions = try self.positionsFor(points);
                var normals = try predict.GeometricNormal.read(reader, transform == 3);
                return normals.decode(of, positions, values);
            };
            const octahedron = try predict.Octahedron.read(reader, transform == 3);
            if (values.len > 0) predict.delta(octahedron, 2, values);
            return;
        }
        if (layout) |of| switch (method) {
            1 => {
                const wrap = try predict.Wrap.read(reader);
                if (values.len > 0) predict.parallelograms(wrap, of, components, values);
                return;
            },
            4 => {
                const constrained = try predict.Constrained.read(self.arena, self.budget, reader, of.view.table.vertices.len);
                if (values.len > 0) try constrained.decode(of, components, values);
                return;
            },
            5 => {
                if (components != 2) return error.BadData;
                const positions = try self.positionsFor(points);
                var coordinates = try predict.TexCoords.read(self.arena, self.budget, reader, points.len);
                return coordinates.decode(of, positions, values);
            },
            6 => return error.BadData,
            else => {},
        };
        const wrap = try predict.Wrap.read(reader);
        if (values.len > 0) predict.delta(wrap, components, values);
    }

    /// The first position attribute, which must have come before.
    fn positionsFor(self: *const Decoder, points: []const u32) Error!predict.Positions {
        for (self.pending.items) |*pending| {
            if (pending.attribute.kind != .position) continue;
            if (!pending.ready or pending.stored_components != 3) return error.BadData;
            return .{ .values = pending.stored, .value_of_point = pending.attribute.value_of_point, .points = points };
        }
        return error.BadData;
    }

    /// Whole numbers into the attribute's own type.
    fn restore(self: *Decoder, pending: *Pending) Error!void {
        const reader = self.reader;
        const attribute = &pending.attribute;
        const size = attribute.number.size();
        const count = pending.stored.len / pending.stored_components;
        const bytes = try self.arena.alloc(u8, count * attribute.stride());
        attribute.bytes = bytes;
        switch (pending.coding) {
            .generic => unreachable,
            .integer => for (pending.stored, 0..) |value, index| {
                const whole: [4]u8 = @bitCast(std.mem.nativeToLittle(i32, value));
                @memcpy(bytes[index * size ..][0..size], whole[0..size]);
            },
            .quantized => {
                var lowest: [256]f32 = undefined;
                for (lowest[0..attribute.components]) |*low| low.* = try reader.float();
                const range = try reader.float();
                const bits = try reader.byte();
                if (bits < 1 or bits > 30) return error.BadData;
                const step = range / @as(f32, @floatFromInt((@as(u32, 1) << @intCast(bits)) - 1));
                for (pending.stored, 0..) |value, index| {
                    const real = @as(f32, @floatFromInt(value)) * step + lowest[index % attribute.components];
                    std.mem.writeInt(u32, bytes[index * 4 ..][0..4], @bitCast(real), .little);
                }
            },
            .normal => {
                const octahedron = try predict.Octahedron.init(try reader.byte());
                for (0..count) |index| {
                    const direction = octahedron.direction(pending.stored[index * 2 ..][0..2].*);
                    for (direction, 0..) |real, axis| {
                        std.mem.writeInt(u32, bytes[index * 12 + axis * 4 ..][0..4], @bitCast(real), .little);
                    }
                }
            },
        }
    }

    fn finish(self: *Decoder) Error!Mesh {
        const attributes = try self.arena.alloc(Attribute, self.pending.items.len);
        for (attributes, self.pending.items) |*attribute, pending| attribute.* = pending.attribute;
        return .{ .point_count = self.point_count, .triangles = self.triangles, .attributes = attributes };
    }
};

/// The edge-breaker: a mesh as one letter a triangle, saying which of its
/// neighbours are already there. The decoder reads the letters last to first.
const EdgeBreaker = struct {
    const Letter = enum { c, s, l, r, e };
    /// A place where the boundary was joined to itself, named by the two
    /// letters it lies between.
    const Split = struct { source: u32, split: u32, right: bool = false };

    decoder: *Decoder,
    table: CornerTable,
    /// Vertices that lie on the mesh's own edge.
    open: []bool,
    letter_count: u32,
    splits: []Split,
    letters: Letters,
    start_faces: BitDecoder,
    seams: []Seams,
    seam_bits: []BitDecoder,

    fn read(decoder: *Decoder) Error!EdgeBreaker {
        const arena = decoder.arena;
        const reader = decoder.reader;
        const by_valence = switch (try reader.byte()) {
            0 => false,
            2 => true,
            else => return error.BadData,
        };
        const vertex_count = try reader.varint(u32);
        const face_count = try reader.varint(u32);
        if (face_count > std.math.maxInt(u32) / 3 or vertex_count > face_count * 3) return error.BadData;
        const seam_count = try reader.byte();
        const letter_count = try reader.varint(u32);
        if (face_count < letter_count or face_count - letter_count > letter_count / 3) return error.BadData;
        const split_letters = try reader.varint(u32);
        if (split_letters > letter_count) return error.BadData;
        try decoder.budget.spend(@as(u64, face_count) * 3 + vertex_count + split_letters);

        const capacity = @as(usize, vertex_count) + split_letters;
        const table = try CornerTable.init(arena, face_count, capacity);
        const open = try arena.alloc(bool, capacity);
        @memset(open, true);
        const splits = try readSplits(arena, reader, face_count);
        var plain: entropy.BitReader = .{ .bytes = &.{} };
        if (!by_valence) {
            const size = try reader.varint(u64);
            if (size > reader.left()) return error.Truncated;
            plain.bytes = try reader.take(@intCast(size));
        }
        const start_faces = try BitDecoder.init(reader);
        const seam_bits = try arena.alloc(BitDecoder, seam_count);
        for (seam_bits) |*bits| bits.* = try .init(reader);
        var letters: Letters = .{ .plain = plain };
        if (by_valence) {
            var contexts: Letters.ByValence = .{ .valences = try arena.alloc(u32, capacity) };
            @memset(contexts.valences, 0);
            for (&contexts.symbols) |*symbols| {
                const count = try reader.varint(u32);
                if (count > face_count) return error.BadData;
                const list = try arena.alloc(u32, count);
                try entropy.decodeSymbols(arena, decoder.budget, reader, 1, list);
                symbols.* = list;
            }
            letters = .{ .by_valence = contexts };
        }
        return .{
            .decoder = decoder,
            .table = table,
            .open = open,
            .letter_count = letter_count,
            .splits = splits,
            .letters = letters,
            .start_faces = start_faces,
            .seams = try arena.alloc(Seams, seam_count),
            .seam_bits = seam_bits,
        };
    }

    fn readSplits(arena: Allocator, reader: *Reader, face_count: u32) Error![]Split {
        const count = try reader.varint(u32);
        if (count > face_count or count > reader.left()) return error.BadData;
        const splits = try arena.alloc(Split, count);
        var source: u32 = 0;
        for (splits) |*split| {
            source = std.math.add(u32, source, try reader.varint(u32)) catch return error.BadData;
            const back = try reader.varint(u32);
            if (back > source or source > std.math.maxInt(i32)) return error.BadData;
            split.* = .{ .source = source, .split = source - back };
        }
        var bits = entropy.BitReader{ .bytes = reader.bytes[reader.at..] };
        for (splits) |*split| split.right = try bits.read(1) != 0;
        reader.at += bits.bytesUsed();
        return splits;
    }

    /// Build every triangle; answers how many vertices the mesh ends with.
    fn run(self: *EdgeBreaker) Error!usize {
        const arena = self.decoder.arena;
        const table = &self.table;
        const budget = self.decoder.budget;
        // The gates: the edge each open loop of the mesh will grow from next.
        var gates: std.ArrayList(u32) = .empty;
        var parked: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        var merged: std.ArrayList(u32) = .empty;
        var splits_left = self.splits.len;
        for (0..self.letter_count) |step| {
            const corner: u32 = @intCast(step * 3);
            const letter = try self.letters.next();
            switch (letter) {
                .c => {
                    const left = gates.getLastOrNull() orelse return error.BadData;
                    const tip = table.vertex(next(left));
                    const right = next(table.leftmostCorner(tip));
                    try table.join(left, corner + 1);
                    try table.join(right, corner + 2);
                    const before = table.vertex(previous(left));
                    const after = table.vertex(next(right));
                    if (tip == before or tip == after) return error.BadData;
                    try table.setVertex(corner, tip);
                    try table.setVertex(corner + 1, after);
                    try table.setVertex(corner + 2, before);
                    try table.setLeftmost(before, corner + 2);
                    self.open[tip] = false;
                    gates.items[gates.items.len - 1] = corner;
                },
                .r, .l => {
                    const gate = gates.getLastOrNull() orelse return error.BadData;
                    const facing = if (letter == .r) corner + 2 else corner + 1;
                    const left = if (letter == .r) corner + 1 else corner;
                    const right = if (letter == .r) corner else corner + 2;
                    try table.join(facing, gate);
                    const fresh = try table.addVertex();
                    try table.setVertex(facing, fresh);
                    try table.setLeftmost(fresh, facing);
                    const before = table.vertex(previous(gate));
                    try table.setVertex(right, before);
                    try table.setLeftmost(before, right);
                    try table.setVertex(left, table.vertex(next(gate)));
                    gates.items[gates.items.len - 1] = corner;
                },
                .s => {
                    const right = gates.pop() orelse return error.BadData;
                    if (parked.get(@intCast(step))) |gate| try gates.append(arena, gate);
                    const left = gates.getLastOrNull() orelse return error.BadData;
                    try table.join(left, corner + 2);
                    try table.join(right, corner + 1);
                    const kept = table.vertex(previous(left));
                    try table.setVertex(corner, kept);
                    try table.setVertex(corner + 1, table.vertex(next(left)));
                    const before = table.vertex(previous(right));
                    try table.setVertex(corner + 2, before);
                    try table.setLeftmost(before, corner + 2);
                    // The two ends of the joined boundary are one vertex.
                    const first = next(right);
                    const gone = table.vertex(first);
                    if (gone == none) return error.BadData;
                    self.letters.merge(kept, gone);
                    try table.setLeftmost(kept, table.leftmostCorner(gone));
                    var around = first;
                    while (around != none) {
                        try budget.spend(1);
                        try table.setVertex(around, kept);
                        around = table.swingLeft(around);
                        if (around == first) return error.BadData;
                    }
                    try table.setLeftmost(gone, none);
                    if (self.seams.len == 0) try merged.append(arena, gone);
                    gates.items[gates.items.len - 1] = corner;
                },
                .e => {
                    for ([_]u32{ corner, corner + 1, corner + 2 }) |each| {
                        const fresh = try table.addVertex();
                        try table.setVertex(each, fresh);
                        try table.setLeftmost(fresh, each);
                    }
                    try gates.append(arena, corner);
                },
            }
            const gate = gates.items[gates.items.len - 1];
            self.letters.reached(table, letter, gate);
            if (letter == .c or letter == .s) continue;
            const from_end: u32 = @intCast(self.letter_count - step - 1);
            while (splits_left > 0) {
                const split = self.splits[splits_left - 1];
                if (split.source > from_end) return error.BadData;
                if (split.source != from_end) break;
                splits_left -= 1;
                try parked.put(arena, self.letter_count - split.split - 1, if (split.right) next(gate) else previous(gate));
            }
        }
        try self.closeLoops(&gates);
        for (self.seams) |*seams| seams.* = try .init(arena, table);
        return self.fillGaps(merged.items);
    }

    /// Each gate left is the first triangle's edge, or an edge of the mesh.
    fn closeLoops(self: *EdgeBreaker, gates: *std.ArrayList(u32)) Error!void {
        const table = &self.table;
        var face: usize = self.letter_count;
        while (gates.pop()) |first| {
            if (!self.start_faces.next()) continue;
            if (face >= table.faceCount()) return error.BadData;
            const corner: u32 = @intCast(face * 3);
            face += 1;
            const after = table.vertex(next(first));
            const second = next(table.leftmostCorner(after));
            const tip = table.vertex(next(second));
            const third = next(table.leftmostCorner(tip));
            const before = table.vertex(next(third));
            try table.join(corner, first);
            try table.join(corner + 1, second);
            try table.join(corner + 2, third);
            for ([_]u32{ tip, before, after }, 0..) |vertex, index| {
                try table.setVertex(corner + @as(u32, @intCast(index)), vertex);
                self.open[vertex] = false;
            }
        }
        if (face != table.faceCount()) return error.BadData;
    }

    /// Move the last vertices into the places of those merged away.
    fn fillGaps(self: *EdgeBreaker, merged: []const u32) Error!usize {
        const table = &self.table;
        var count = table.leftmost.items.len;
        for (merged) |gap| {
            while (count > 0 and table.leftmost.items[count - 1] == none) count -= 1;
            if (count == 0) return error.BadData;
            const last: u32 = @intCast(count - 1);
            if (last < gap) continue;
            var ring = corner_table.Ring.init(.{ .table = table }, table.leftmostCorner(last));
            while (ring.corner != none) : (ring.advance()) {
                try self.decoder.budget.spend(1);
                if (table.vertex(ring.corner) != last) return error.BadData;
                try table.setVertex(ring.corner, gap);
            }
            try table.setLeftmost(gap, table.leftmostCorner(last));
            try table.setLeftmost(last, none);
            self.open[gap] = self.open[last];
            self.open[last] = false;
            count -= 1;
        }
        return count;
    }

    /// Where the next letter comes from.
    const Letters = union(enum) {
        plain: entropy.BitReader,
        by_valence: ByValence,

        /// A list of letters for each number of triangles the vertex ahead
        /// already has, two to seven, read from its end.
        const ByValence = struct {
            valences: []u32,
            symbols: [6][]const u32 = @splat(&.{}),
            context: ?usize = null,
        };

        fn next(self: *Letters) Error!Letter {
            switch (self.*) {
                .plain => |*bits| {
                    if (try bits.read(1) == 0) return .c;
                    return switch (try bits.read(2)) {
                        0 => .s,
                        1 => .l,
                        2 => .r,
                        else => .e,
                    };
                },
                .by_valence => |*lists| {
                    const list = &lists.symbols[lists.context orelse return .e];
                    if (list.len == 0) return error.BadData;
                    const symbol = list.*[list.len - 1];
                    list.* = list.*[0 .. list.len - 1];
                    if (symbol > 4) return error.BadData;
                    return @fromBackingInt(@intCast(symbol));
                },
            }
        }

        fn merge(self: *Letters, kept: u32, gone: u32) void {
            switch (self.*) {
                .plain => {},
                .by_valence => |*lists| if (kept < lists.valences.len and gone < lists.valences.len) {
                    lists.valences[kept] +%= lists.valences[gone];
                },
            }
        }

        fn reached(self: *Letters, table: *const CornerTable, letter: Letter, gate: u32) void {
            const lists = switch (self.*) {
                .plain => return,
                .by_valence => |*lists| lists,
            };
            // What the new triangle adds at the gate, after it and before it.
            const added: [3]u32 = switch (letter) {
                .c, .s => .{ 0, 1, 1 },
                .r => .{ 1, 1, 2 },
                .l => .{ 1, 2, 1 },
                .e => .{ 2, 2, 2 },
            };
            for ([_]u32{ gate, corner_table.next(gate), previous(gate) }, added) |corner, more| {
                const vertex = table.vertex(corner);
                if (vertex < lists.valences.len) lists.valences[vertex] +%= more;
            }
            const ahead = table.vertex(corner_table.next(gate));
            const valence = if (ahead < lists.valences.len) lists.valences[ahead] else 0;
            lists.context = std.math.clamp(valence, 2, 7) - 2;
        }
    };
};

test {
    _ = @import("draco_tests.zig");
}
