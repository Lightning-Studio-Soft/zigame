//! **The edit log** (docs/PROCGEN.md → "Editing"): every dig, fill and
//! smooth a planet or terrain volume has taken, in order. Seed + graph + this
//! log IS the world: the log is what a project saves, what a saved game will
//! carry and what a late joiner is sent (Phase 27 part 2), and replaying it
//! into a fresh world gives the same chunks bit for bit.
//!
//! An edit is an SDF operation over the base density: `dig` makes the
//! inside of its shape air (`max(d, -shape)`), `fill` makes it solid
//! (`min(d, shape)`), `smooth` pulls the density towards the mean of its six
//! neighbours one cell away, fading out towards the shape's edge. Positions
//! are in the entity's LOCAL space, so a moved planet keeps its craters.
//!
//! The JSON form is `{"version": 1, "edits": [{"op": "dig", "shape":
//! "sphere", "at": [x, y, z], "radius": r}, …]}`; numbers are written with
//! the shortest text that reads back to the same f32, so the file round-trips
//! byte for byte.
const std = @import("std");
const formats = @import("../project/formats.zig");

/// What an edit does to the density.
pub const Op = enum(u8) {
    dig,
    fill,
    smooth,
};

/// The region an edit covers.
pub const Shape = enum(u8) {
    sphere,
    box,
};

/// Largest edit log the reader accepts (about 40 000 edits).
pub const max_json_bytes: usize = 4 * 1024 * 1024;
/// Edits a log may hold.
pub const max_edits: usize = 65_536;
/// The most a radius or half extent may be, in metres.
pub const max_extent: f32 = 1000;

/// An axis-aligned box, for "which chunks does this touch".
pub const Box = struct {
    min: [3]f32,
    max: [3]f32,

    pub fn intersects(self: Box, other: Box) bool {
        return self.min[0] <= other.max[0] and self.max[0] >= other.min[0] and
            self.min[1] <= other.max[1] and self.max[1] >= other.min[1] and
            self.min[2] <= other.max[2] and self.max[2] >= other.min[2];
    }
};

/// One edit.
pub const Edit = struct {
    op: Op = .dig,
    shape: Shape = .sphere,
    /// The shape's centre, in the entity's local space.
    center: [3]f32 = .{ 0, 0, 0 },
    /// A sphere's radius (also `smooth`'s reach), metres.
    radius: f32 = 1,
    /// A box's half extents, metres.
    half_extents: [3]f32 = .{ 1, 1, 1 },

    /// The signed distance from `p` to the shape's surface (negative inside).
    pub fn shapeDistance(self: Edit, p: [3]f32) f32 {
        const dx = p[0] - self.center[0];
        const dy = p[1] - self.center[1];
        const dz = p[2] - self.center[2];
        return switch (self.shape) {
            .sphere => @sqrt(dx * dx + dy * dy + dz * dz) - self.radius,
            .box => blk: {
                const qx = @abs(dx) - self.half_extents[0];
                const qy = @abs(dy) - self.half_extents[1];
                const qz = @abs(dz) - self.half_extents[2];
                const ox = @max(qx, 0);
                const oy = @max(qy, 0);
                const oz = @max(qz, 0);
                break :blk @sqrt(ox * ox + oy * oy + oz * oz) + @min(@max(qx, @max(qy, qz)), 0);
            },
        };
    }

    /// The region the edit can change, grown by `margin` (a smooth reads
    /// one cell around, and a mesh vertex sits up to a cell from its sample).
    pub fn bounds(self: Edit, margin: f32) Box {
        const reach: [3]f32 = switch (self.shape) {
            .sphere => .{ self.radius, self.radius, self.radius },
            .box => self.half_extents,
        };
        return .{
            .min = .{ self.center[0] - reach[0] - margin, self.center[1] - reach[1] - margin, self.center[2] - reach[2] - margin },
            .max = .{ self.center[0] + reach[0] + margin, self.center[1] + reach[1] + margin, self.center[2] + reach[2] + margin },
        };
    }

    /// Whether all of `box` is in the shape.
    pub fn holds(self: Edit, box: Box) bool {
        var far: [3]f32 = undefined;
        for (&far, self.center, box.min, box.max) |*most, at, low, high| most.* = @max(at - low, high - at);
        return switch (self.shape) {
            .sphere => far[0] * far[0] + far[1] * far[1] + far[2] * far[2] < self.radius * self.radius,
            .box => far[0] < self.half_extents[0] and far[1] < self.half_extents[1] and far[2] < self.half_extents[2],
        };
    }

    /// Why an edit is not acceptable, or null.
    pub fn problem(self: Edit) ?[]const u8 {
        for (self.center) |value| {
            if (!std.math.isFinite(value)) return "the position is not a finite number";
        }
        switch (self.shape) {
            .sphere => {
                if (!(self.radius > 0)) return "the radius must be above 0";
                if (self.radius > max_extent) return "the radius is more than 1000 m";
            },
            .box => {
                for (self.half_extents) |value| {
                    if (!(value > 0)) return "every half extent must be above 0";
                    if (value > max_extent) return "a half extent is more than 1000 m";
                }
            },
        }
        return null;
    }
};

pub const ParseError = error{ OutOfMemory, InvalidEditLog };

/// The ordered log.
pub const EditLog = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Edit) = .empty,

    pub fn init(allocator: std.mem.Allocator) EditLog {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EditLog) void {
        self.items.deinit(self.allocator);
    }

    /// Append one edit. `error.InvalidEdit` for a shape with no size.
    pub fn append(self: *EditLog, edit: Edit) error{ OutOfMemory, InvalidEdit, TooManyEdits }!void {
        if (edit.problem() != null) return error.InvalidEdit;
        if (self.items.items.len >= max_edits) return error.TooManyEdits;
        try self.items.append(self.allocator, edit);
    }

    pub fn count(self: *const EditLog) usize {
        return self.items.items.len;
    }

    pub fn slice(self: *const EditLog) []const Edit {
        return self.items.items;
    }

    /// Forget every edit.
    pub fn clear(self: *EditLog) void {
        self.items.clearRetainingCapacity();
    }

    /// Hash of the whole log: part of a chunk's identity.
    pub fn digest(self: *const EditLog) u64 {
        var hasher: std.hash.Wyhash = .init(0xED17_0000_0000_0001);
        for (self.items.items) |edit| {
            hasher.update(&.{ @backingInt(edit.op), @backingInt(edit.shape) });
            hasher.update(std.mem.asBytes(&edit.center));
            hasher.update(std.mem.asBytes(&edit.radius));
            hasher.update(std.mem.asBytes(&edit.half_extents));
        }
        return hasher.final();
    }

    /// The log as JSON. Free with the allocator.
    pub fn toJson(self: *const EditLog, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        self.write(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }

    /// Write the log as JSON to `writer`.
    pub fn write(self: *const EditLog, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"version\": {d}, \"edits\": [", .{formats.number(.edits)});
        for (self.items.items, 0..) |edit, index| {
            try writer.writeAll(if (index == 0) "\n  " else ",\n  ");
            try writer.print("{{\"op\": \"{s}\", \"shape\": \"{s}\", \"at\": [{d}, {d}, {d}]", .{ @tagName(edit.op), @tagName(edit.shape), edit.center[0], edit.center[1], edit.center[2] });
            switch (edit.shape) {
                .sphere => try writer.print(", \"radius\": {d}}}", .{edit.radius}),
                .box => try writer.print(", \"half_extents\": [{d}, {d}, {d}]}}", .{ edit.half_extents[0], edit.half_extents[1], edit.half_extents[2] }),
            }
        }
        try writer.writeAll(if (self.items.items.len == 0) "]}\n" else "\n]}\n");
    }

    /// Replace the log with the edits in `json`. On failure the log is left
    /// as it was.
    pub fn loadJson(self: *EditLog, json: []const u8) ParseError!void {
        if (json.len > max_json_bytes) return error.InvalidEditLog;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{ .max_value_len = max_json_bytes }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidEditLog,
        };
        defer parsed.deinit();
        const document = formats.today(parsed.arena.allocator(), .edits, parsed.value) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NewerFile, error.NoNumber => error.InvalidEditLog,
        };
        const root = switch (document) {
            .object => |map| map,
            else => return error.InvalidEditLog,
        };
        const list = switch (root.get("edits") orelse return error.InvalidEditLog) {
            .array => |array| array.items,
            else => return error.InvalidEditLog,
        };
        if (list.len > max_edits) return error.InvalidEditLog;
        var fresh: std.ArrayList(Edit) = .empty;
        errdefer fresh.deinit(self.allocator);
        try fresh.ensureTotalCapacity(self.allocator, list.len);
        for (list) |value| {
            const object = switch (value) {
                .object => |map| map,
                else => return error.InvalidEditLog,
            };
            var edit = Edit{};
            edit.op = std.meta.stringToEnum(Op, try stringField(object, "op")) orelse return error.InvalidEditLog;
            edit.shape = std.meta.stringToEnum(Shape, try stringField(object, "shape")) orelse return error.InvalidEditLog;
            edit.center = try vec3Field(object, "at");
            switch (edit.shape) {
                .sphere => edit.radius = try numberField(object, "radius"),
                .box => edit.half_extents = try vec3Field(object, "half_extents"),
            }
            if (edit.problem() != null) return error.InvalidEditLog;
            fresh.appendAssumeCapacity(edit);
        }
        self.items.deinit(self.allocator);
        self.items = fresh;
    }
};

fn stringField(object: std.json.ObjectMap, key: []const u8) ParseError![]const u8 {
    return switch (object.get(key) orelse return error.InvalidEditLog) {
        .string => |text| text,
        else => error.InvalidEditLog,
    };
}

fn numberValue(value: std.json.Value) ParseError!f32 {
    const number: f64 = switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => return error.InvalidEditLog,
    };
    if (!std.math.isFinite(number)) return error.InvalidEditLog;
    return @floatCast(number);
}

fn numberField(object: std.json.ObjectMap, key: []const u8) ParseError!f32 {
    return numberValue(object.get(key) orelse return error.InvalidEditLog);
}

fn vec3Field(object: std.json.ObjectMap, key: []const u8) ParseError![3]f32 {
    const list = switch (object.get(key) orelse return error.InvalidEditLog) {
        .array => |array| array.items,
        else => return error.InvalidEditLog,
    };
    if (list.len != 3) return error.InvalidEditLog;
    return .{ try numberValue(list[0]), try numberValue(list[1]), try numberValue(list[2]) };
}

test {
    _ = @import("edits_tests.zig");
}
