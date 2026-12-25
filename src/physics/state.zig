//! **The physics state as bytes** (docs/PHYSICS.md → "Saving and restoring
//! the simulation"): the little-endian writer and reader both engines put
//! their `saveState` / `restoreState` through, and the header that keeps a
//! 2D state out of a 3D world.
//!
//! The format is the engine's own and not a file format: it lives in memory
//! between a save and a restore in the same process (a netcode's rollback,
//! a rewind), so there is no versioning story beyond refusing what does not
//! match. Everything is written in a fixed order — entity ids sorted — so
//! two saves of the same simulation are the same bytes.
const std = @import("std");
const types = @import("types.zig");

/// The four bytes every state starts with.
pub const magic = "ZGPS";
/// Bumped when the layout after the header changes (3: each character's wall
/// contact, `wallInfo`; 4: the height of its capsule, and each vehicle's driver
/// direction and, in 2D, wheels; 5: in 3D the ids of the ground's chunks, in 2D
/// the forces waiting for the next step; 6: the characters that fell).
pub const version: u16 = 6;

/// A state for another world (engine, body set) or bytes that do not parse.
pub const Error = error{ StateMismatch, StateCorrupt };

/// Appends fields in order; `finish` hands the bytes to the caller.
pub const Writer = struct {
    bytes: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    /// A buffer that starts with the header for `engine`.
    pub fn init(allocator: std.mem.Allocator, engine: types.Engine) error{OutOfMemory}!Writer {
        var self = Writer{ .allocator = allocator };
        try self.bytes.appendSlice(allocator, magic);
        try self.short(version);
        try self.byte(@backingInt(engine));
        return self;
    }

    /// Free the buffer (after `finish`, the caller owns the bytes instead).
    pub fn deinit(self: *Writer) void {
        self.bytes.deinit(self.allocator);
    }

    /// One byte.
    pub fn byte(self: *Writer, value: u8) error{OutOfMemory}!void {
        try self.bytes.append(self.allocator, value);
    }

    /// A little-endian u16.
    pub fn short(self: *Writer, value: u16) error{OutOfMemory}!void {
        var buffer: [2]u8 = undefined;
        std.mem.writeInt(u16, &buffer, value, .little);
        try self.bytes.appendSlice(self.allocator, &buffer);
    }

    /// A little-endian u32.
    pub fn word(self: *Writer, value: u32) error{OutOfMemory}!void {
        var buffer: [4]u8 = undefined;
        std.mem.writeInt(u32, &buffer, value, .little);
        try self.bytes.appendSlice(self.allocator, &buffer);
    }

    /// A little-endian u64.
    pub fn long(self: *Writer, value: u64) error{OutOfMemory}!void {
        var buffer: [8]u8 = undefined;
        std.mem.writeInt(u64, &buffer, value, .little);
        try self.bytes.appendSlice(self.allocator, &buffer);
    }

    /// An f32, bit for bit.
    pub fn float(self: *Writer, value: f32) error{OutOfMemory}!void {
        try self.word(@bitCast(value));
    }

    /// An f64, bit for bit.
    pub fn double(self: *Writer, value: f64) error{OutOfMemory}!void {
        try self.long(@bitCast(value));
    }

    /// A bool as one byte.
    pub fn boolean(self: *Writer, value: bool) error{OutOfMemory}!void {
        try self.byte(@intFromBool(value));
    }

    /// x, y and z of a vector, bit for bit.
    pub fn vec3(self: *Writer, value: @Vector(4, f32)) error{OutOfMemory}!void {
        const lanes: [4]f32 = value;
        for (lanes[0..3]) |lane| try self.float(lane);
    }

    /// A length-prefixed run of bytes (an engine's own blob).
    pub fn blob(self: *Writer, bytes: []const u8) error{OutOfMemory}!void {
        try self.word(@intCast(bytes.len));
        try self.bytes.appendSlice(self.allocator, bytes);
    }

    /// The bytes, owned by the caller from now on.
    pub fn finish(self: *Writer) error{OutOfMemory}![]u8 {
        return self.bytes.toOwnedSlice(self.allocator);
    }
};

/// Reads the fields back in the same order; every read past the end is
/// `StateCorrupt`, so a truncated state never indexes out of bounds.
pub const Reader = struct {
    bytes: []const u8,
    cursor: usize = 0,

    /// Checks the header: the magic, the version and that `engine` is the one
    /// the bytes were saved from.
    pub fn init(bytes: []const u8, engine: types.Engine) Error!Reader {
        var self = Reader{ .bytes = bytes };
        if (bytes.len < magic.len + 3) return error.StateCorrupt;
        if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.StateCorrupt;
        self.cursor = magic.len;
        if (try self.short() != version) return error.StateMismatch;
        if (try self.byte() != @backingInt(engine)) return error.StateMismatch;
        return self;
    }

    fn take(self: *Reader, count: usize) Error![]const u8 {
        if (self.bytes.len - self.cursor < count) return error.StateCorrupt;
        const slice = self.bytes[self.cursor..][0..count];
        self.cursor += count;
        return slice;
    }

    /// One byte.
    pub fn byte(self: *Reader) Error!u8 {
        return (try self.take(1))[0];
    }

    /// A little-endian u16.
    pub fn short(self: *Reader) Error!u16 {
        return std.mem.readInt(u16, (try self.take(2))[0..2], .little);
    }

    /// A little-endian u32.
    pub fn word(self: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    /// A little-endian u64.
    pub fn long(self: *Reader) Error!u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }

    /// An f32, bit for bit.
    pub fn float(self: *Reader) Error!f32 {
        return @bitCast(try self.word());
    }

    /// An f64, bit for bit.
    pub fn double(self: *Reader) Error!f64 {
        return @bitCast(try self.long());
    }

    /// A bool from one byte.
    pub fn boolean(self: *Reader) Error!bool {
        return (try self.byte()) != 0;
    }

    /// x, y and z of a vector (w is 0).
    pub fn vec3(self: *Reader) Error!@Vector(4, f32) {
        const x = try self.float();
        const y = try self.float();
        const z = try self.float();
        return .{ x, y, z, 0 };
    }

    /// A length-prefixed run of bytes, borrowed from the input.
    pub fn blob(self: *Reader) Error![]const u8 {
        const length = try self.word();
        return self.take(length);
    }

    /// Nothing may be left over: a state with trailing bytes is not this
    /// world's.
    pub fn finish(self: *const Reader) Error!void {
        if (self.cursor != self.bytes.len) return error.StateCorrupt;
    }
};

/// Sort entity ids so a save writes them in one order whatever a hash map's
/// iteration order is.
pub fn sortedKeys(comptime Value: type, allocator: std.mem.Allocator, map: *const std.AutoHashMapUnmanaged(u32, Value)) error{OutOfMemory}![]u32 {
    const keys = try allocator.alloc(u32, map.count());
    var index: usize = 0;
    var iterator = map.keyIterator();
    while (iterator.next()) |key| : (index += 1) keys[index] = key.*;
    std.mem.sort(u32, keys, {}, std.sort.asc(u32));
    return keys;
}

test "the state round-trips every field type and refuses the other engine, a truncation and a leftover" {
    var writer = try Writer.init(std.testing.allocator, .three_d);
    defer writer.deinit();
    try writer.word(7);
    try writer.float(1.5);
    try writer.double(2.25);
    try writer.boolean(true);
    try writer.vec3(.{ 1, 2, 3, 9 });
    try writer.blob("abc");
    const bytes = try writer.finish();
    defer std.testing.allocator.free(bytes);

    var reader = try Reader.init(bytes, .three_d);
    try std.testing.expectEqual(@as(u32, 7), try reader.word());
    try std.testing.expectEqual(@as(f32, 1.5), try reader.float());
    try std.testing.expectEqual(@as(f64, 2.25), try reader.double());
    try std.testing.expect(try reader.boolean());
    const vector = try reader.vec3();
    try std.testing.expectEqual(@as(f32, 3), vector[2]);
    try std.testing.expectEqual(@as(f32, 0), vector[3]);
    try std.testing.expectEqualStrings("abc", try reader.blob());
    try reader.finish();

    try std.testing.expectError(error.StateMismatch, Reader.init(bytes, .two_d));
    var short = try Reader.init(bytes[0..12], .three_d);
    try std.testing.expectError(error.StateCorrupt, short.double());
    var leftover = try Reader.init(bytes, .three_d);
    _ = try leftover.word();
    try std.testing.expectError(error.StateCorrupt, leftover.finish());
    try std.testing.expectError(error.StateCorrupt, Reader.init("ZGP", .three_d));
}

test "sortedKeys orders a map's entity ids" {
    var map: std.AutoHashMapUnmanaged(u32, u8) = .empty;
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, 9, 0);
    try map.put(std.testing.allocator, 2, 0);
    try map.put(std.testing.allocator, 5, 0);
    const keys = try sortedKeys(u8, std.testing.allocator, &map);
    defer std.testing.allocator.free(keys);
    try std.testing.expectEqualSlices(u32, &.{ 2, 5, 9 }, keys);
}
