//! **Who is in the world, told to one client** (docs/NETWORKING.md → "What
//! appears and what goes"): one stream over the reliable messages, cut where a
//! message is full. So nothing is too big to tell of, forty small things share
//! a message, and what does not fit now is told next.
//!
//! An entry is a thing that is there now, with its description, the same of one
//! that was there before and is this client's to see from now on, one that is
//! gone, or one that left this client's relevance; and the tick it was so, for
//! the client draws the others in the past and a thing comes and goes when the
//! picture gets there. A game's tenth bullet is described almost like its
//! ninth, so a description is **packed against what this client was told
//! before**: both ends keep the last `history_len` bytes of it, and a run of
//! bytes that is in there is told as how long it is and how far back. The
//! messages arrive in order and all of them, so both ends keep the same. A
//! client whose game goes to another scene is told in it that what follows is
//! about that one; and one whose game does not, that its host's has.
//!
//! On the wire an entry begins with two varints: `number << 2 | kind`, and the
//! ticks since the entry before. For a thing that left the number is the
//! entity; for one gone it is `entity << 1`, or `entity << 1 | 1` when parts of
//! it are still in the match: then how many follows, and which (0: all of
//! them). Of no entity at all, it says that another scene begins: the host's
//! own, or with the lowest bit the one the client loaded, and which of its
//! loads that was follows. One that left and is no entity says, with a 1 behind
//! it, that what follows is the client's own player's, and with a 0 that this
//! was all of it. For a spawn it is how many bytes follow: the
//! description's length, then runs. A run is a varint, `length << 1`, and its
//! bytes, or `length << 1 | 1` and how far back they are.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;

/// The longest description told.
pub const max_description: usize = 64 * 1024;
/// The most parts one thing brings with it (`description.zig`), and the most
/// it leaves behind by name.
pub const max_parts: usize = 128;
/// How far back a run may lie.
pub const history_len: usize = 32 * 1024;
/// No match gets to this tick of a host's: at sixty a second it is a hundred
/// thousand years away. One past it is not read, so what a client adds to a
/// tick it was told never runs over.
pub const max_tick: u64 = 1 << 48;

/// A shorter run is told outright.
const min_run: usize = 6;
/// Bytes a run is found by.
const key_len: usize = 4;
const table_bits = 12;
/// What a description that nothing repeats grows by, at most.
const max_overhead: usize = 32;

const Kind = enum(u2) { spawn = 0, gone = 1, left = 2, shown = 3 };

pub const Entry = struct {
    /// The host's tick whose snapshot it goes with.
    tick: u64,
    what: What,

    pub const What = union(enum) {
        /// A thing that is there now: its description
        /// (`description.Description`), good until the next `next`.
        spawn: []const u8,
        /// The same of one that was there before: only now is it this client's
        /// to see (`relevance.zig`).
        shown: []const u8,
        /// Gone from the match.
        gone: Gone,
        /// Still in the match, no longer this client's to see (`relevance.zig`).
        left: Entity,
        /// From here on it is about the scene the client loaded last, its load
        /// of this number: all it was told before was about another world.
        scene: u32,
        /// The host's game is in another scene than the client's: no id of that
        /// is the host's any more.
        away,
        /// True: what follows is the client's own player's, and comes in one
        /// piece. False: that was all of it.
        together: bool,
    };
};

pub const Gone = struct { entity: Entity, stays: Stays = .none };

/// **Which parts of a thing that went are still in the match.** A truck that is
/// destroyed leaves its crate standing where the world orphans it, and a client
/// does as the host did.
pub const Stays = union(enum) {
    none,
    all,
    /// 1 to `max_parts` of them; read ones are good until the next `next`.
    these: []const Entity,
};

/// The descriptions told, the newest `history_len` bytes of them at least.
const Told = struct {
    bytes: std.ArrayList(u8) = .empty,

    /// Room for `more` bytes behind them: how many of the oldest went.
    fn makeRoom(self: *Told, allocator: Allocator, more: usize) error{OutOfMemory}!usize {
        try self.bytes.ensureUnusedCapacity(allocator, more);
        const len = self.bytes.items.len;
        if (len < 2 * history_len) return 0;
        const old = len - history_len;
        std.mem.copyForwards(u8, self.bytes.items[0..history_len], self.bytes.items[old..]);
        self.bytes.shrinkRetainingCapacity(history_len);
        return old;
    }
};

/// The host's end, one a client.
pub const Teller = struct {
    allocator: Allocator,
    told: Told = .{},
    /// Bytes told before `told`'s first.
    dropped: u32 = 0,
    /// Where each four bytes were told last (made with the first spawn).
    places: []u32 = &.{},
    runs: std.ArrayList(u8) = .empty,
    /// Entries not yet in a message, whole or in part.
    waiting: std.ArrayList(u8) = .empty,
    /// Of `waiting`, what is in one.
    sent: usize = 0,
    /// Entries told: the number of the newest one, from 1.
    count: u32 = 0,
    /// The newest one's tick.
    tick: u64 = 0,

    pub fn init(allocator: Allocator) Teller {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Teller) void {
        self.told.bytes.deinit(self.allocator);
        self.allocator.free(self.places);
        self.runs.deinit(self.allocator);
        self.waiting.deinit(self.allocator);
        self.* = undefined;
    }

    /// Tell of a thing that is there at `tick`. Its entry's bytes, all told.
    pub fn spawn(self: *Teller, description: []const u8, tick: u64) error{OutOfMemory}!usize {
        return self.describe(.spawn, description, tick);
    }

    /// Tell of one that was there before `tick`.
    pub fn show(self: *Teller, description: []const u8, tick: u64) error{OutOfMemory}!usize {
        return self.describe(.shown, description, tick);
    }

    fn describe(self: *Teller, kind: Kind, description: []const u8, tick: u64) error{OutOfMemory}!usize {
        std.debug.assert(description.len <= max_description);
        if (self.places.len == 0) {
            self.places = try self.allocator.alloc(u32, 1 << table_bits);
            @memset(self.places, 0);
        }
        self.runs.clearRetainingCapacity();
        try self.runs.ensureTotalCapacity(self.allocator, description.len + max_overhead);
        const before = self.unsent();
        try self.waiting.ensureUnusedCapacity(self.allocator, description.len + max_overhead);
        self.dropped +%= @intCast(try self.told.makeRoom(self.allocator, description.len));
        // Nothing below asks for memory: the two ends stay alike.
        putVarint(&self.runs, description.len);
        self.pack(description);
        self.head(kind, self.runs.items.len, tick);
        self.waiting.appendSliceAssumeCapacity(self.runs.items);
        return self.unsent() - before;
    }

    /// Tell that one is gone at `tick`, and which of its parts are not.
    pub fn gone(self: *Teller, entity: Entity, stays: Stays, tick: u64) error{OutOfMemory}!void {
        const these: []const Entity = if (stays == .these) stays.these else &.{};
        std.debug.assert(these.len <= max_parts and (stays != .these or these.len > 0));
        try self.waiting.ensureUnusedCapacity(self.allocator, max_overhead + these.len * 5);
        self.head(.gone, @as(u64, entity) << 1 | @intFromBool(stays != .none), tick);
        if (stays == .none) return;
        putVarint(&self.waiting, these.len);
        for (these) |part| putVarint(&self.waiting, part);
    }

    /// Tell that one left this client's relevance at `tick`.
    pub fn left(self: *Teller, entity: Entity, tick: u64) error{OutOfMemory}!void {
        try self.waiting.ensureUnusedCapacity(self.allocator, max_overhead);
        self.head(.left, entity, tick);
    }

    /// Tell that what follows is about the scene its `load`th load brought it
    /// to, from `tick` on.
    pub fn scene(self: *Teller, load: u32, tick: u64) error{OutOfMemory}!void {
        try self.waiting.ensureUnusedCapacity(self.allocator, max_overhead);
        self.head(.gone, @as(u64, sparse_set.null_entity) << 1 | 1, tick);
        putVarint(&self.waiting, load);
    }

    /// Tell that what follows is about another scene than the one it is in.
    pub fn away(self: *Teller, tick: u64) error{OutOfMemory}!void {
        try self.waiting.ensureUnusedCapacity(self.allocator, max_overhead);
        self.head(.gone, @as(u64, sparse_set.null_entity) << 1, tick);
    }

    /// Tell that what follows is its own player's and comes in one piece, or
    /// (`begins` is false) that this was all of it.
    pub fn together(self: *Teller, begins: bool, tick: u64) error{OutOfMemory}!void {
        try self.waiting.ensureUnusedCapacity(self.allocator, max_overhead);
        self.head(.left, sparse_set.null_entity, tick);
        putVarint(&self.waiting, @intFromBool(begins));
    }

    /// Bytes not in a message yet.
    pub fn unsent(self: *const Teller) usize {
        return self.waiting.items.len - self.sent;
    }

    /// The next message, at most `limit` bytes of it; empty when all is sent.
    /// Then `took` says how much of it went.
    pub fn front(self: *const Teller, limit: usize) []const u8 {
        const rest = self.waiting.items[self.sent..];
        return rest[0..@min(rest.len, limit)];
    }

    pub fn took(self: *Teller, len: usize) void {
        self.sent += len;
        const rest = self.waiting.items[self.sent..];
        // What went is let go once it is the larger part, though some always
        // waits; so a byte is moved about once.
        if (rest.len > self.sent) return;
        @memcpy(self.waiting.items[0..rest.len], rest);
        self.waiting.shrinkRetainingCapacity(rest.len);
        self.sent = 0;
    }

    fn head(self: *Teller, kind: Kind, number: u64, tick: u64) void {
        putVarint(&self.waiting, number << 2 | @backingInt(kind));
        putVarint(&self.waiting, tick -| self.tick);
        self.tick = @max(self.tick, tick);
        self.count +%= 1;
    }

    /// `text` as runs, and behind what was told.
    fn pack(self: *Teller, text: []const u8) void {
        var at = self.told.bytes.items.len;
        self.told.bytes.appendSliceAssumeCapacity(text);
        const all = self.told.bytes.items;
        // The first byte not told yet.
        var plain = at;
        while (at + key_len <= all.len) {
            const place = self.placeOf(all, at);
            const here = self.dropped +% @as(u32, @intCast(at));
            const back: usize = here -% place.*;
            place.* = here;
            // A place never written answers a distance too, so the bytes decide.
            const length = if (back >= 1 and back <= @min(at, history_len)) alike(all, at - back, at) else 0;
            if (length < min_run) {
                at += 1;
                continue;
            }
            self.say(all[plain..at]);
            putVarint(&self.runs, length << 1 | 1);
            putVarint(&self.runs, back);
            const end = at + length;
            at += 1;
            while (at < end and at + key_len <= all.len) : (at += 1) {
                self.placeOf(all, at).* = self.dropped +% @as(u32, @intCast(at));
            }
            at = end;
            plain = end;
        }
        self.say(all[plain..]);
    }

    fn placeOf(self: *Teller, all: []const u8, at: usize) *u32 {
        const key = std.mem.readInt(u32, all[at..][0..key_len], .little);
        return &self.places[(key *% 0x9E37_79B1) >> (32 - table_bits)];
    }

    /// Bytes told outright.
    fn say(self: *Teller, bytes: []const u8) void {
        if (bytes.len == 0) return;
        putVarint(&self.runs, bytes.len << 1);
        self.runs.appendSliceAssumeCapacity(bytes);
    }
};

/// How many bytes from `from` on are the bytes from `to` on.
fn alike(all: []const u8, from: usize, to: usize) usize {
    var length: usize = 0;
    while (to + length < all.len and all[from + length] == all[to + length]) length += 1;
    return length;
}

/// The client's end. What a host sends that no `Teller` wrote ends it: from
/// there on nothing can be read.
pub const Listener = struct {
    allocator: Allocator,
    told: Told = .{},
    waiting: std.ArrayList(u8) = .empty,
    /// Of `waiting`, what was read.
    read: usize = 0,
    /// Entries read: the number of the newest one.
    count: u32 = 0,
    /// The newest one's tick.
    tick: u64 = 0,
    broken: bool = false,
    /// What the newest `Gone` leaves behind.
    stays: [max_parts]Entity = undefined,

    /// An entry that is not whole yet, and one message more.
    const max_waiting = max_description + max_overhead + 2048;

    pub fn init(allocator: Allocator) Listener {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Listener) void {
        self.told.bytes.deinit(self.allocator);
        self.waiting.deinit(self.allocator);
        self.* = undefined;
    }

    /// One message's bytes.
    pub fn take(self: *Listener, bytes: []const u8) error{OutOfMemory}!void {
        if (self.broken) return;
        const rest = self.waiting.items.len - self.read;
        std.mem.copyForwards(u8, self.waiting.items[0..rest], self.waiting.items[self.read..]);
        self.waiting.shrinkRetainingCapacity(rest);
        self.read = 0;
        if (bytes.len > max_waiting - @min(rest, max_waiting)) {
            self.broken = true;
            return;
        }
        try self.waiting.appendSlice(self.allocator, bytes);
    }

    /// The next entry that is here whole.
    pub fn next(self: *Listener) error{OutOfMemory}!?Entry {
        if (self.broken) return null;
        return self.parse() catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Incomplete => null,
            error.Malformed => {
                self.broken = true;
                return null;
            },
        };
    }

    fn parse(self: *Listener) error{ OutOfMemory, Incomplete, Malformed }!Entry {
        var reader = Reader{ .bytes = self.waiting.items[self.read..] };
        const first = try reader.varint();
        const number = first >> 2;
        const kind: Kind = @fromBackingInt(@as(u2, @truncate(first)));
        const tick = std.math.add(u64, self.tick, try reader.varint()) catch return error.Malformed;
        if (tick > max_tick) return error.Malformed;
        const what: Entry.What = switch (kind) {
            .gone => blk: {
                const entity = std.math.cast(Entity, number >> 1) orelse return error.Malformed;
                if (entity == sparse_set.null_entity) {
                    if (number & 1 == 0) break :blk .away;
                    break :blk .{ .scene = std.math.cast(u32, try reader.varint()) orelse return error.Malformed };
                }
                break :blk .{ .gone = .{ .entity = entity, .stays = if (number & 1 == 0) .none else try self.readStays(&reader) } };
            },
            .left => blk: {
                const entity = std.math.cast(Entity, number) orelse return error.Malformed;
                if (entity == sparse_set.null_entity) break :blk .{ .together = try reader.varint() != 0 };
                break :blk .{ .left = entity };
            },
            .spawn, .shown => blk: {
                if (number > max_description + max_overhead) return error.Malformed;
                const text = try self.unpack(try reader.take(@intCast(number)));
                break :blk if (kind == .spawn) .{ .spawn = text } else .{ .shown = text };
            },
        };
        self.read += reader.at;
        self.count +%= 1;
        self.tick = tick;
        return .{ .tick = tick, .what = what };
    }

    fn readStays(self: *Listener, reader: *Reader) error{ Incomplete, Malformed }!Stays {
        const count = std.math.cast(usize, try reader.varint()) orelse return error.Malformed;
        if (count == 0) return .all;
        if (count > max_parts) return error.Malformed;
        for (self.stays[0..count]) |*part| part.* = std.math.cast(Entity, try reader.varint()) orelse return error.Malformed;
        return .{ .these = self.stays[0..count] };
    }

    /// The description its `runs` tell, behind what was told.
    fn unpack(self: *Listener, runs: []const u8) error{ OutOfMemory, Malformed }![]const u8 {
        var reader = Reader{ .bytes = runs };
        const len: usize = std.math.cast(usize, reader.varint() catch return error.Malformed) orelse return error.Malformed;
        if (len > max_description) return error.Malformed;
        _ = try self.told.makeRoom(self.allocator, len);
        const start = self.told.bytes.items.len;
        errdefer self.told.bytes.shrinkRetainingCapacity(start);
        const end = start + len;
        while (reader.at < runs.len) {
            const first = reader.varint() catch return error.Malformed;
            const length = std.math.cast(usize, first >> 1) orelse return error.Malformed;
            const here = self.told.bytes.items.len;
            if (length == 0 or length > end - here) return error.Malformed;
            if (first & 1 == 0) {
                self.told.bytes.appendSliceAssumeCapacity(reader.take(length) catch return error.Malformed);
                continue;
            }
            const back = std.math.cast(usize, reader.varint() catch return error.Malformed) orelse return error.Malformed;
            if (back == 0 or back > here or back > history_len) return error.Malformed;
            // Byte by byte: a run may reach into itself.
            for (0..length) |_| self.told.bytes.appendAssumeCapacity(self.told.bytes.items[self.told.bytes.items.len - back]);
        }
        if (self.told.bytes.items.len != end) return error.Malformed;
        return self.told.bytes.items[start..];
    }
};

/// Numbers and bytes off the front of a slice.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn varint(self: *Reader) error{ Incomplete, Malformed }!u64 {
        var value: u64 = 0;
        for (0..10) |index| {
            if (self.at + index >= self.bytes.len) return error.Incomplete;
            const byte = self.bytes[self.at + index];
            const part: u64 = byte & 0x7F;
            const shift: u6 = @intCast(index * 7);
            if (part << shift >> shift != part) return error.Malformed;
            value |= part << shift;
            if (byte & 0x80 == 0) {
                self.at += index + 1;
                return value;
            }
        }
        return error.Malformed;
    }

    pub fn take(self: *Reader, len: usize) error{Incomplete}![]const u8 {
        if (len > self.bytes.len - self.at) return error.Incomplete;
        defer self.at += len;
        return self.bytes[self.at..][0..len];
    }
};

/// `value`, seven bits a byte, the lowest first. `out` has the room.
fn putVarint(out: *std.ArrayList(u8), value: u64) void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) out.appendAssumeCapacity(@as(u8, @truncate(rest)) | 0x80);
    out.appendAssumeCapacity(@truncate(rest));
}

/// The same onto a writer (`Reader.varint` reads it).
pub fn writeVarint(writer: *std.Io.Writer, value: u64) std.Io.Writer.Error!void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) try writer.writeByte(@as(u8, @truncate(rest)) | 0x80);
    try writer.writeByte(@truncate(rest));
}

test {
    _ = @import("roster_tests.zig");
}
