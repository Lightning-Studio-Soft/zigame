//! A glTF file as something to change: its JSON as a tree, its bytes by buffer
//! view, its numbers by accessor, and the plain `.glb` it becomes. What is
//! changed, and why, is `convert.zig`'s.
//!
//! The file is a stranger's: every length is checked against what is there,
//! every allocation comes out of the import's `Budget`, and what is wrong is
//! said in the `Diag`.
const std = @import("std");
const gltf = @import("../gltf.zig");
const span = @import("../../util/span.zig");
const Budget = @import("budget.zig").Budget;
const meshopt = @import("meshopt.zig");

const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;

pub const Error = error{
    OutOfMemory,
    /// Unpacked, it is more than one import may take.
    TooComplex,
    /// Not a model, or one that breaks its own rules.
    InvalidModel,
    /// A file it names is not there.
    MissingFile,
    /// A part of a format that is not read here.
    Unsupported,
};

/// Deepest nesting of the JSON. What is written out again is walked by
/// recursion, and a glTF file needs some ten levels.
const max_depth = 64;

pub const meshopt_names = [_][]const u8{ "EXT_meshopt_compression", "KHR_meshopt_compression" };

pub const Tree = struct {
    arena: Allocator,
    budget: *Budget,
    diag: *gltf.Diag,
    files: ?gltf.Resolver,
    root: ObjectMap,
    /// The binary part of a `.glb`.
    bin: ?[]const u8,
    /// Each buffer, once something has asked for it.
    buffers: []?[]const u8,
    /// The bytes of each buffer view, once something has asked for them.
    views: std.ArrayList(?[]const u8),
    /// How many views the meshopt decoder unpacked.
    unpacked: u32 = 0,

    pub fn open(arena: Allocator, budget: *Budget, diag: *gltf.Diag, bytes: []const u8, files: ?gltf.Resolver) Error!Tree {
        var tree = Tree{
            .arena = arena,
            .budget = budget,
            .diag = diag,
            .files = files,
            .root = .empty,
            .bin = null,
            .buffers = &.{},
            .views = .empty,
        };
        const json = try tree.splitContainer(bytes);
        if (tooDeep(json)) return tree.fail(error.InvalidModel, "its JSON is nested deeper than {d} levels", .{max_depth});
        const root = std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return tree.fail(error.InvalidModel, "its JSON cannot be read ({s})", .{@errorName(err)}),
        };
        if (root != .object) return tree.fail(error.InvalidModel, "its JSON is not an object", .{});
        tree.root = root.object;
        tree.buffers = try arena.alloc(?[]const u8, tree.list("buffers").len);
        @memset(tree.buffers, null);
        try tree.views.appendNTimes(arena, null, tree.list("bufferViews").len);
        return tree;
    }

    pub fn fail(self: *const Tree, err: Error, comptime format: []const u8, args: anytype) Error {
        self.diag.set(format, args);
        return err;
    }

    /// Say which part of the file a decoder could not read.
    pub fn failDecode(self: *const Tree, err: anyerror, comptime what: []const u8, index: usize) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooComplex => self.fail(error.TooComplex, what ++ " holds more than an import may unpack", .{index}),
            error.Unsupported => self.fail(error.Unsupported, what ++ " uses a form of its format that is not read here", .{index}),
            error.Truncated => self.fail(error.InvalidModel, what ++ " ends before its data does", .{index}),
            else => self.fail(error.InvalidModel, what ++ " holds data that cannot be unpacked", .{index}),
        };
    }

    fn splitContainer(self: *Tree, bytes: []const u8) Error![]const u8 {
        if (bytes.len < 4 or std.mem.readInt(u32, bytes[0..4], .little) != gltf.glb_magic) return bytes;
        if (bytes.len < 20) return self.fail(error.InvalidModel, "its header is cut short", .{});
        const total: usize = std.mem.readInt(u32, bytes[8..12], .little);
        if (total > bytes.len) return self.fail(error.InvalidModel, "it says it has {d} bytes and has {d}", .{ total, bytes.len });
        var json: ?[]const u8 = null;
        var at: usize = 12;
        while (span.fits(usize, at, 8, total)) {
            const length: usize = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const kind = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
            at += 8;
            if (!span.fits(usize, at, length, total)) return self.fail(error.InvalidModel, "a part of it runs past its end", .{});
            if (kind == gltf.json_chunk and json == null) json = bytes[at..][0..length];
            if (kind == gltf.bin_chunk and self.bin == null) self.bin = bytes[at..][0..length];
            at += length;
            const padding = (4 - length % 4) % 4;
            if (!span.fits(usize, at, padding, total)) break;
            at += padding;
        }
        return json orelse self.fail(error.InvalidModel, "it has no JSON part", .{});
    }

    /// The items of one of the root's lists; none when there is no such list.
    pub fn list(self: *const Tree, name: []const u8) []Value {
        const value = self.root.getPtr(name) orelse return &.{};
        return if (value.* == .array) value.array.items else &.{};
    }

    /// The object at `index` of one of the root's lists.
    pub fn item(self: *const Tree, name: []const u8, index: usize) Error!*ObjectMap {
        const items = self.list(name);
        if (index >= items.len or items[index] != .object) return self.fail(error.InvalidModel, "{s}[{d}] is named and is not there", .{ name, index });
        return &items[index].object;
    }

    /// Add to one of the root's lists; the pointers `list` and `item` gave
    /// before are gone.
    pub fn append(self: *Tree, name: []const u8, object: ObjectMap) Error!usize {
        const slot = try self.root.getOrPut(self.arena, name);
        if (!slot.found_existing or slot.value_ptr.* != .array) slot.value_ptr.* = .{ .array = .init(self.arena) };
        try slot.value_ptr.array.append(.{ .object = object });
        return slot.value_ptr.array.items.len - 1;
    }

    pub fn uses(self: *const Tree, list_name: []const u8, extension: []const u8) bool {
        for (self.list(list_name)) |value| {
            if (value == .string and std.mem.eql(u8, value.string, extension)) return true;
        }
        return false;
    }

    /// Take an extension's name off both lists.
    fn dropExtension(self: *Tree, extension: []const u8) void {
        for ([_][]const u8{ "extensionsUsed", "extensionsRequired" }) |name| {
            const value = self.root.getPtr(name) orelse continue;
            if (value.* != .array) continue;
            var at: usize = 0;
            while (at < value.array.items.len) {
                const entry = value.array.items[at];
                if (entry == .string and std.mem.eql(u8, entry.string, extension)) _ = value.array.orderedRemove(at) else at += 1;
            }
            if (value.array.items.len == 0) _ = self.root.orderedRemove(name);
        }
    }

    // ─── Bytes ───────────────────────────────────────────────────────────

    /// What a `uri` names: text in the file itself, or a file beside it.
    pub fn load(self: *Tree, uri: []const u8) Error![]const u8 {
        if (std.ascii.startsWithIgnoreCase(uri, "data:")) {
            const comma = std.mem.indexOfScalar(u8, uri, ',') orelse return self.fail(error.InvalidModel, "a data URI has no data", .{});
            const text = std.mem.trimEnd(u8, uri[comma + 1 ..], "=");
            const decoder = std.base64.standard_no_pad.Decoder;
            const size = decoder.calcSizeForSlice(text) catch return self.fail(error.InvalidModel, "a data URI is not base64", .{});
            const bytes = try self.arena.alloc(u8, size);
            decoder.decode(bytes, text) catch return self.fail(error.InvalidModel, "a data URI is not base64", .{});
            return bytes;
        }
        const path = switch (try gltf.externalPath(self.arena, uri)) {
            .path => |path| path,
            .refused => |why| return self.fail(error.InvalidModel, "it names a file this will not read: {s}", .{why}),
        };
        const files = self.files orelse return self.fail(error.MissingFile, "it needs {s}, which did not come with it", .{path});
        return files.load(self.arena, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(error.MissingFile, "it needs {s}, which is not beside it", .{path}),
        };
    }

    fn buffer(self: *Tree, index: usize) Error![]const u8 {
        const object = try self.item("buffers", index);
        if (self.buffers[index]) |bytes| return bytes;
        const bytes = if (stringIn(object, "uri")) |uri|
            try self.load(uri)
        else if (index == 0 and self.bin != null)
            self.bin.?
        else
            return self.fail(error.InvalidModel, "buffers[{d}] has no data", .{index});
        self.buffers[index] = bytes;
        return bytes;
    }

    /// The bytes of a buffer view, unpacked if meshopt packed them.
    pub fn view(self: *Tree, index: usize) Error![]const u8 {
        const object = try self.item("bufferViews", index);
        if (self.views.items[index]) |bytes| return bytes;
        const bytes = if (self.packedView(object)) |how|
            try self.unpack(index, how)
        else
            try self.slice(object, index);
        self.views.items[index] = bytes;
        return bytes;
    }

    fn slice(self: *Tree, object: *const ObjectMap, index: usize) Error![]const u8 {
        const whole = try self.buffer(try self.sizeIn(object, "buffer", null));
        const start = try self.sizeIn(object, "byteOffset", 0);
        const length = try self.sizeIn(object, "byteLength", null);
        if (!span.fits(usize, start, length, whole.len)) return self.fail(error.InvalidModel, "bufferViews[{d}] runs past its buffer", .{index});
        return whole[start..][0..length];
    }

    /// The meshopt half of a buffer view, when it is the only half with data.
    pub fn packedView(self: *const Tree, object: *ObjectMap) ?*ObjectMap {
        for (meshopt_names) |name| {
            const how = extensionIn(object, name) orelse continue;
            if (self.uses("extensionsRequired", name)) return how;
            const index = intIn(object, "buffer") orelse return how;
            const buffers = self.list("buffers");
            if (index < 0 or index >= buffers.len or buffers[@intCast(index)] != .object) return how;
            const owner = &buffers[@intCast(index)].object;
            if (stringIn(owner, "uri") != null) return null;
            const placeholder = for (meshopt_names) |other| {
                const said = extensionIn(owner, other) orelse continue;
                if (said.get("fallback")) |value| if (value == .bool and value.bool) break true;
            } else false;
            return if (placeholder or index != 0 or self.bin == null) how else null;
        }
        return null;
    }

    fn unpack(self: *Tree, index: usize, how: *const ObjectMap) Error![]const u8 {
        const source = try self.slice(how, index);
        const count = try self.sizeIn(how, "count", null);
        const stride = try self.sizeIn(how, "byteStride", null);
        if (stride == 0 or stride > 256) return self.fail(error.InvalidModel, "bufferViews[{d}] has items of {d} bytes", .{ index, stride });
        const length = std.math.mul(usize, count, stride) catch return error.TooComplex;
        try self.budget.spend(length);
        self.unpacked += 1;
        const mode = stringIn(how, "mode") orelse "";
        if (std.mem.eql(u8, mode, "ATTRIBUTES")) {
            const bytes = try self.arena.alloc(u8, length);
            meshopt.decodeVertices(bytes, stride, source) catch |err| return self.failDecode(err, "bufferViews[{d}]", index);
            const filter_name = stringIn(how, "filter") orelse "NONE";
            if (std.mem.eql(u8, filter_name, "NONE")) return bytes;
            const filters = std.StaticStringMap(meshopt.Filter).initComptime(.{
                .{ "OCTAHEDRAL", .octahedral },
                .{ "QUATERNION", .quaternion },
                .{ "EXPONENTIAL", .exponential },
                .{ "COLOR", .color },
            });
            const filter = filters.get(filter_name) orelse return self.failDecode(error.Unsupported, "bufferViews[{d}]", index);
            meshopt.unfilter(filter, bytes, stride) catch |err| return self.failDecode(err, "bufferViews[{d}]", index);
            return bytes;
        }
        if (stride != 2 and stride != 4) return self.fail(error.InvalidModel, "bufferViews[{d}] has indices of {d} bytes", .{ index, stride });
        const indices = try self.arena.alloc(u32, count);
        (if (std.mem.eql(u8, mode, "TRIANGLES"))
            meshopt.decodeTriangles(indices, source)
        else if (std.mem.eql(u8, mode, "INDICES"))
            meshopt.decodeSequence(indices, source)
        else
            error.Unsupported) catch |err| return self.failDecode(err, "bufferViews[{d}]", index);
        return self.narrow(indices, stride);
    }

    /// Numbers as the two or four bytes a file keeps each in.
    pub fn narrow(self: *Tree, indices: []const u32, size: usize) Error![]const u8 {
        const bytes = try self.arena.alloc(u8, indices.len * size);
        for (indices, 0..) |index, at| switch (size) {
            2 => std.mem.writeInt(u16, bytes[at * 2 ..][0..2], std.math.cast(u16, index) orelse return self.fail(error.InvalidModel, "an index is too large for two bytes", .{}), .little),
            else => std.mem.writeInt(u32, bytes[at * 4 ..][0..4], index, .little),
        };
        return bytes;
    }

    /// Keep `bytes` in the new file. `stride` is for items that do not follow
    /// each other closely.
    pub fn addView(self: *Tree, bytes: []const u8, stride: ?usize) Error!usize {
        var object: ObjectMap = .empty;
        if (stride) |size| try object.put(self.arena, "byteStride", .{ .integer = @intCast(size) });
        const index = try self.append("bufferViews", object);
        try self.views.append(self.arena, bytes);
        return index;
    }

    // ─── Numbers ─────────────────────────────────────────────────────────

    pub const Component = enum(u16) {
        byte = 5120,
        unsigned_byte = 5121,
        short = 5122,
        unsigned_short = 5123,
        unsigned_int = 5125,
        float = 5126,

        pub fn size(self: Component) usize {
            return switch (self) {
                .byte, .unsigned_byte => 1,
                .short, .unsigned_short => 2,
                .unsigned_int, .float => 4,
            };
        }

        /// The largest value, which a normalized number is divided by.
        pub fn most(self: Component) f64 {
            return switch (self) {
                .byte => 127,
                .unsigned_byte => 255,
                .short => 32767,
                .unsigned_short => 65535,
                .unsigned_int => 4294967295,
                .float => 1,
            };
        }

        pub fn read(self: Component, bytes: []const u8) f64 {
            return switch (self) {
                .byte => @floatFromInt(@as(i8, @bitCast(bytes[0]))),
                .unsigned_byte => @floatFromInt(bytes[0]),
                .short => @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little)),
                .unsigned_short => @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little)),
                .unsigned_int => @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)),
                .float => @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little))),
            };
        }

        pub fn write(self: Component, bytes: []u8, value: f64) void {
            switch (self) {
                .byte => bytes[0] = @bitCast(toInt(i8, value)),
                .unsigned_byte => bytes[0] = toInt(u8, value),
                .short => std.mem.writeInt(i16, bytes[0..2], toInt(i16, value), .little),
                .unsigned_short => std.mem.writeInt(u16, bytes[0..2], toInt(u16, value), .little),
                .unsigned_int => std.mem.writeInt(u32, bytes[0..4], toInt(u32, value), .little),
                .float => std.mem.writeInt(u32, bytes[0..4], @bitCast(@as(f32, @floatCast(value))), .little),
            }
        }

        fn toInt(comptime Int: type, value: f64) Int {
            if (std.math.isNan(value)) return 0;
            return std.math.lossyCast(Int, @round(value));
        }
    };

    pub fn component(self: *const Tree, object: *const ObjectMap) Error!Component {
        return std.enums.fromInt(Component, intIn(object, "componentType") orelse 0) orelse self.fail(error.InvalidModel, "an accessor has an unknown componentType", .{});
    }

    const widths = std.StaticStringMap(usize).initComptime(.{
        .{ "SCALAR", 1 }, .{ "VEC2", 2 }, .{ "VEC3", 3 }, .{ "VEC4", 4 },
    });

    /// How many numbers an item of the accessor has.
    pub fn width(self: *const Tree, object: *const ObjectMap) Error!usize {
        return widths.get(stringIn(object, "type") orelse "") orelse self.fail(error.InvalidModel, "an accessor's type is not one this can change", .{});
    }

    pub const Numbers = struct {
        width: usize,
        /// `width` after `width`, a normalized one between -1 and 1.
        values: []f64,

        pub fn count(self: Numbers) usize {
            return self.values.len / self.width;
        }

        pub fn at(self: Numbers, index: usize) []const f64 {
            return self.values[index * self.width ..][0..self.width];
        }
    };

    /// Every number of an accessor, its sparse changes made.
    pub fn numbers(self: *Tree, index: usize) Error!Numbers {
        const object = try self.item("accessors", index);
        const kind = try self.component(object);
        const across = try self.width(object);
        const count = try self.sizeIn(object, "count", null);
        const total = std.math.mul(usize, count, across) catch return error.TooComplex;
        try self.budget.spend(total);
        const scale: f64 = if (object.get("normalized")) |value| (if (value == .bool and value.bool) kind.most() else 1) else 1;
        const source = if (object.get("bufferView") != null) whole: {
            const view_index = try self.sizeIn(object, "bufferView", null);
            const bytes = try self.view(view_index);
            const stride = try self.sizeIn(try self.item("bufferViews", view_index), "byteStride", 0);
            // Asked before there is room made for what the file says it holds.
            break :whole try self.rows(bytes, try self.sizeIn(object, "byteOffset", 0), stride, kind, across, count, index);
        } else null;
        const values = try self.arena.alloc(f64, total);
        if (source) |found| found.read(values, scale) else @memset(values, 0);
        if (object.getPtr("sparse")) |value| {
            if (value.* != .object) return self.fail(error.InvalidModel, "accessors[{d}].sparse is not an object", .{index});
            const sparse = &value.object;
            const changes = try self.sizeIn(sparse, "count", null);
            const where = objectIn(sparse, "indices") orelse return self.fail(error.InvalidModel, "accessors[{d}].sparse has no indices", .{index});
            const what = objectIn(sparse, "values") orelse return self.fail(error.InvalidModel, "accessors[{d}].sparse has no values", .{index});
            if (changes > count) return self.fail(error.InvalidModel, "accessors[{d}].sparse changes more than there is", .{index});
            const place_rows = try self.rows(try self.view(try self.sizeIn(where, "bufferView", null)), try self.sizeIn(where, "byteOffset", 0), 0, try self.component(where), 1, changes, index);
            const changed_rows = try self.rows(try self.view(try self.sizeIn(what, "bufferView", null)), try self.sizeIn(what, "byteOffset", 0), 0, kind, across, changes, index);
            const places = try self.arena.alloc(f64, changes);
            const changed = try self.arena.alloc(f64, changes * across);
            place_rows.read(places, 1);
            changed_rows.read(changed, scale);
            for (places, 0..) |place, change| {
                if (!(place >= 0 and place < @as(f64, @floatFromInt(count)))) return self.fail(error.InvalidModel, "accessors[{d}].sparse changes an item that is not there", .{index});
                @memcpy(values[@as(usize, @intFromFloat(place)) * across ..][0..across], changed[change * across ..][0..across]);
            }
        }
        return .{ .width = across, .values = values };
    }

    /// Where an accessor's items are, all of them inside `bytes`.
    const Rows = struct {
        bytes: []const u8,
        stride: usize,
        kind: Component,
        across: usize,

        fn read(self: Rows, values: []f64, scale: f64) void {
            const size = self.kind.size();
            for (0..values.len / self.across) |row| for (0..self.across) |column| {
                const value = self.kind.read(self.bytes[row * self.stride + column * size ..]);
                values[row * self.across + column] = if (scale == 1) value else @max(value / scale, -1);
            };
        }
    };

    fn rows(self: *const Tree, bytes: []const u8, offset: usize, given_stride: usize, kind: Component, across: usize, count: usize, index: usize) Error!Rows {
        const size = kind.size() * across;
        const stride = if (given_stride > 0) given_stride else size;
        const last = std.math.mul(usize, count -| 1, stride) catch return error.TooComplex;
        if (count > 0 and (last > bytes.len or !span.fits(usize, offset, size, bytes.len - last))) return self.fail(error.InvalidModel, "accessors[{d}] runs past its bytes", .{index});
        return .{ .bytes = if (count > 0) bytes[offset..] else bytes, .stride = stride, .kind = kind, .across = across };
    }

    /// A new accessor over bytes of its own.
    pub fn addAccessor(self: *Tree, bytes: []const u8, stride: ?usize, kind: Component, type_name: []const u8, count: usize) Error!usize {
        var object: ObjectMap = .empty;
        try object.put(self.arena, "bufferView", .{ .integer = @intCast(try self.addView(bytes, stride)) });
        try object.put(self.arena, "componentType", .{ .integer = @backingInt(kind) });
        try object.put(self.arena, "count", .{ .integer = @intCast(count) });
        try object.put(self.arena, "type", .{ .string = type_name });
        return self.append("accessors", object);
    }

    /// A new accessor of indices, in two bytes each when they all fit.
    pub fn addIndices(self: *Tree, indices: []const u32) Error!usize {
        var largest: u32 = 0;
        for (indices) |index| largest = @max(largest, index);
        // The largest of each size is left out: the format keeps it for
        // "start a new strip".
        const small = largest < 0xFFFF;
        return self.addAccessor(try self.narrow(indices, if (small) 2 else 4), null, if (small) .unsigned_short else .unsigned_int, "SCALAR", indices.len);
    }

    /// A whole number the file must have, or may leave out.
    pub fn sizeIn(self: *const Tree, object: *const ObjectMap, name: []const u8, missing: ?usize) Error!usize {
        const value = object.get(name) orelse return missing orelse self.fail(error.InvalidModel, "it leaves out a \"{s}\" it needs", .{name});
        const number: i64 = switch (value) {
            .integer => |integer| integer,
            .float => |float| if (float >= 0 and float <= 4294967295 and @floor(float) == float) @intFromFloat(float) else -1,
            else => -1,
        };
        if (number < 0 or number > std.math.maxInt(u32)) return self.fail(error.InvalidModel, "its \"{s}\" is not a size", .{name});
        return @intCast(number);
    }

    // ─── The new file ────────────────────────────────────────────────────

    /// The whole model as one `.glb`: only the views something still names,
    /// each starting on four bytes. `undone` are the extensions it no longer
    /// asks for.
    pub fn finish(self: *Tree, undone: []const []const u8) Error![]const u8 {
        const used = try self.arena.alloc(?usize, self.views.items.len);
        @memset(used, null);
        for (self.root.keys(), self.root.values()) |name, *value| {
            if (!std.mem.eql(u8, name, "bufferViews")) try self.markViews(value, used);
        }
        var bin: std.ArrayList(u8) = .empty;
        var kept = std.json.Array.init(self.arena);
        for (used, 0..) |*slot, index| {
            if (slot.* == null) continue;
            const bytes = try self.view(index);
            const object = try self.item("bufferViews", index);
            for (meshopt_names) |name| try dropExtensionIn(object, name);
            try bin.appendNTimes(self.arena, 0, (4 - bin.items.len % 4) % 4);
            try object.put(self.arena, "buffer", .{ .integer = 0 });
            try object.put(self.arena, "byteOffset", .{ .integer = @intCast(bin.items.len) });
            try object.put(self.arena, "byteLength", .{ .integer = @intCast(bytes.len) });
            try bin.appendSlice(self.arena, bytes);
            if (bin.items.len > gltf.max_file_bytes) return self.tooLarge();
            slot.* = kept.items.len;
            try kept.append(.{ .object = object.* });
        }
        for (self.root.keys(), self.root.values()) |name, *value| {
            if (!std.mem.eql(u8, name, "bufferViews")) try self.renumberViews(value, used);
        }
        _ = self.root.orderedRemove("bufferViews");
        _ = self.root.orderedRemove("buffers");
        // Not before the views are read: which half of one to read can hang on
        // what the file asks for.
        for (undone) |name| self.dropExtension(name);
        if (kept.items.len > 0) {
            try self.root.put(self.arena, "bufferViews", .{ .array = kept });
            var whole: ObjectMap = .empty;
            try whole.put(self.arena, "byteLength", .{ .integer = @intCast(bin.items.len) });
            _ = try self.append("buffers", whole);
        }
        const json = std.json.Stringify.valueAlloc(self.arena, Value{ .object = self.root }, .{}) catch return error.OutOfMemory;
        if (json.len + bin.items.len + 64 > gltf.max_file_bytes) return self.tooLarge();
        return gltf.encodeGlb(self.arena, json, bin.items);
    }

    fn tooLarge(self: *const Tree) Error {
        return self.fail(error.TooComplex, "unpacked it is larger than {d} MB, the most a model may be", .{gltf.max_file_bytes / (1024 * 1024)});
    }

    /// Every `bufferView` the file names, an unknown extension's too: they all
    /// call it that.
    fn markViews(self: *const Tree, value: *const Value, used: []?usize) Error!void {
        switch (value.*) {
            .array => |array| for (array.items) |*entry| try self.markViews(entry, used),
            .object => |object| for (object.keys(), object.values()) |name, *entry| {
                if (std.mem.eql(u8, name, "extras")) continue;
                if (std.mem.eql(u8, name, "bufferView")) {
                    const index = try self.sizeIn(&object, name, null);
                    if (index >= used.len) return self.fail(error.InvalidModel, "bufferViews[{d}] is named and is not there", .{index});
                    used[index] = index;
                } else try self.markViews(entry, used);
            },
            else => {},
        }
    }

    fn renumberViews(self: *const Tree, value: *Value, used: []const ?usize) Error!void {
        switch (value.*) {
            .array => |array| for (array.items) |*entry| try self.renumberViews(entry, used),
            .object => |*object| for (object.keys(), object.values()) |name, *entry| {
                if (std.mem.eql(u8, name, "extras")) continue;
                if (std.mem.eql(u8, name, "bufferView")) {
                    entry.* = .{ .integer = @intCast(used[try self.sizeIn(object, name, null)].?) };
                } else try self.renumberViews(entry, used);
            },
            else => {},
        }
    }
};

pub fn objectIn(object: *const ObjectMap, name: []const u8) ?*ObjectMap {
    const value = object.getPtr(name) orelse return null;
    return if (value.* == .object) &value.object else null;
}

pub fn arrayIn(object: *const ObjectMap, name: []const u8) []Value {
    const value = object.getPtr(name) orelse return &.{};
    return if (value.* == .array) value.array.items else &.{};
}

pub fn stringIn(object: *const ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

pub fn intIn(object: *const ObjectMap, name: []const u8) ?i64 {
    const value = object.get(name) orelse return null;
    return if (value == .integer) value.integer else null;
}

pub fn extensionIn(object: *const ObjectMap, name: []const u8) ?*ObjectMap {
    return objectIn(objectIn(object, "extensions") orelse return null, name);
}

/// Take one extension off an object, and the list with it when it was the last.
pub fn dropExtensionIn(object: *ObjectMap, name: []const u8) error{OutOfMemory}!void {
    const extensions = objectIn(object, "extensions") orelse return;
    _ = extensions.orderedRemove(name);
    if (extensions.count() == 0) _ = object.orderedRemove("extensions");
}

fn tooDeep(json: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var at: usize = 0;
    while (at < json.len) : (at += 1) switch (json[at]) {
        '"' => quoted = !quoted,
        '\\' => if (quoted) {
            at += 1;
        },
        '[', '{' => if (!quoted) {
            depth += 1;
            if (depth > max_depth) return true;
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return false;
}
