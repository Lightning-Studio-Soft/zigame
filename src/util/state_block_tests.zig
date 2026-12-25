//! The block of memory a simulation can go back in: pieces that never overlap,
//! saves that put every byte and every pointer back, and what happens when it
//! is full.
const std = @import("std");
const builtin = @import("builtin");
const state_block = @import("state_block.zig");

const StateBlock = state_block.StateBlock;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// What a piece should hold, kept outside the block.
const Piece = struct { at: [*]u8, len: usize, fill: u8, alignment: usize };

const Model = struct {
    pieces: std.ArrayList(Piece) = .empty,

    fn deinit(self: *Model) void {
        self.pieces.deinit(allocator);
    }

    fn copy(self: *const Model) !Model {
        return .{ .pieces = try self.pieces.clone(allocator) };
    }

    fn check(self: *const Model, block: *StateBlock) !void {
        try expectEqual(self.pieces.items.len, block.liveCount());
        for (self.pieces.items) |piece| {
            try expect(block.owns(piece.at));
            try expect(@intFromPtr(piece.at) % piece.alignment == 0);
            for (piece.at[0..piece.len]) |byte| try expectEqual(piece.fill, byte);
        }
    }

    /// Take, give, grow or write over a piece.
    fn step(self: *Model, block: *StateBlock, random: std.Random) !void {
        const pieces = &self.pieces;
        const roll = random.uintLessThan(u32, 100);
        if (pieces.items.len == 0 or roll < 45) {
            // Mostly small, now and then one that has pages of its own.
            const len = switch (random.uintLessThan(u32, 10)) {
                0 => random.intRangeAtMost(usize, 30_000, 200_000),
                1, 2 => random.intRangeAtMost(usize, 1_000, 20_000),
                else => random.intRangeAtMost(usize, 1, 600),
            };
            const alignment = @as(usize, 1) << random.intRangeAtMost(u5, 0, 8);
            const at = block.take(len, alignment) orelse return error.OutOfMemory;
            const piece = Piece{ .at = at, .len = len, .fill = random.int(u8), .alignment = alignment };
            @memset(at[0..len], piece.fill);
            try pieces.append(allocator, piece);
        } else if (roll < 85) {
            const gone = pieces.swapRemove(random.uintLessThan(usize, pieces.items.len));
            @memset(gone.at[0..gone.len], 0xDD);
            block.give(gone.at);
        } else {
            const piece = &pieces.items[random.uintLessThan(usize, pieces.items.len)];
            piece.fill = random.int(u8);
            piece.len = @min(block.roomOf(piece.at), piece.len + 7);
            @memset(piece.at[0..piece.len], piece.fill);
        }
    }
};

test "pieces of every size stand apart, and going back puts each one where it was" {
    var prng = std.Random.DefaultPrng.init(0x5EED_B10C);
    const random = prng.random();
    const block = try StateBlock.create(allocator, 32 * 1024 * 1024);
    defer block.destroy();
    var model: Model = .{};
    defer model.deinit();
    for (0..40) |_| {
        for (0..60) |_| try model.step(block, random);
        const saved = try block.save();
        defer block.drop(saved);
        var then = try model.copy();
        defer then.deinit();
        const used = block.used();
        // Another life from here on, and back.
        for (0..random.uintLessThan(usize, 150)) |_| try model.step(block, random);
        try model.check(block);
        block.restore(&saved);
        model.pieces.clearRetainingCapacity();
        try model.pieces.appendSlice(allocator, then.pieces.items);
        try model.check(block);
        try expectEqual(used, block.used());
    }
    try expect(!block.spilled);
    for (model.pieces.items) |piece| block.give(piece.at);
    model.pieces.clearRetainingCapacity();
    try expectEqual(@as(usize, 0), block.liveCount());
    try expectEqual(@as(usize, 0), block.liveBytes());
}

test "the same calls after going back answer the same places" {
    const block = try StateBlock.create(allocator, 4 * 1024 * 1024);
    defer block.destroy();
    for (0..50) |index| {
        const piece = block.take(100 + index * 40, 16).?;
        if (index % 3 == 0) block.give(piece);
    }
    const saved = try block.save();
    defer block.drop(saved);
    var first: [80]usize = undefined;
    for (&first, 0..) |*at, index| at.* = @intFromPtr(block.take(60 + index * 900, 32).?);
    block.restore(&saved);
    for (first, 0..) |at, index| try expectEqual(at, @intFromPtr(block.take(60 + index * 900, 32).?));
}

test "a table of the standard library goes back in its own order" {
    const block = try StateBlock.create(allocator, 4 * 1024 * 1024);
    defer block.destroy();
    const Table = struct { map: std.AutoHashMapUnmanaged(u32, u64) = .empty, list: std.ArrayList(u32) = .empty };
    const table = try block.allocator().create(Table);
    table.* = .{};
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..300) |_| {
        const key = random.uintLessThan(u32, 500);
        if (random.boolean()) try table.map.put(block.allocator(), key, key * 3) else _ = table.map.remove(key);
        try table.list.append(block.allocator(), key);
    }
    var before: std.ArrayList(u32) = .empty;
    defer before.deinit(allocator);
    var keys = table.map.keyIterator();
    while (keys.next()) |key| try before.append(allocator, key.*);
    const saved = try block.save();
    defer block.drop(saved);

    for (0..2000) |index| {
        try table.map.put(block.allocator(), @intCast(1000 + index), 1);
        try table.list.append(block.allocator(), 1);
    }
    table.map.clearAndFree(block.allocator());
    block.restore(&saved);
    try expectEqual(before.items.len, table.map.count());
    try expectEqual(@as(usize, 300), table.list.items.len);
    keys = table.map.keyIterator();
    for (before.items) |key| {
        try expectEqual(key, keys.next().?.*);
        try expectEqual(@as(u64, key) * 3, table.map.get(key).?);
    }
}

test "a piece is blank wherever it stands: on new pages, where others stood, and after going back" {
    const block = try StateBlock.create(allocator, 8 * 1024 * 1024);
    defer block.destroy();
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    var pieces: [40]?[]u8 = @splat(null);
    for (0..2000) |_| {
        const slot = &pieces[random.uintLessThan(usize, pieces.len)];
        if (slot.*) |piece| {
            block.give(piece.ptr);
            slot.* = null;
            continue;
        }
        const len = if (random.uintLessThan(u8, 10) == 0) random.intRangeAtMost(usize, 33_000, 90_000) else random.intRangeAtMost(usize, 1, 3_000);
        const piece = block.take(len, 16).?[0..len];
        try expect(std.mem.allEqual(u8, piece, 0));
        @memset(piece, 0xaa);
        slot.* = piece;
    }
    const saved = try block.save();
    defer block.drop(saved);
    @memset(block.take(2 * 1024 * 1024, 16).?[0 .. 2 * 1024 * 1024], 0xaa);
    block.restore(&saved);
    try expect(std.mem.allEqual(u8, block.take(2 * 1024 * 1024, 16).?[0 .. 2 * 1024 * 1024], 0));
}

test "what does not fit comes from the heap, and the block says it cannot be saved whole" {
    const block = try StateBlock.create(allocator, 64 * 1024);
    defer block.destroy();
    const inside = try block.allocator().alloc(u8, 10_000);
    try expect(block.owns(inside.ptr) and !block.spilled);
    const outside = try block.allocator().alloc(u8, 100_000);
    try expect(!block.owns(outside.ptr) and block.spilled);
    try expect(block.take(100_000, 16) == null);
    block.allocator().free(outside);
    block.allocator().free(inside);
    block.empty();
    try expect(!block.spilled);
}

test "a large piece that is free is left out of a save, and its place is used again" {
    const block = try StateBlock.create(allocator, 8 * 1024 * 1024);
    defer block.destroy();
    const first = block.take(1024 * 1024, 16).?;
    const second = block.take(1024 * 1024, 16).?;
    const last = block.take(64, 16).?;
    _ = last;
    const whole = try block.save();
    try expect(whole.len > 2 * 1024 * 1024);
    block.drop(whole);
    block.give(first);
    const half = try block.save();
    try expect(half.len < 1100 * 1024);
    block.drop(half);
    block.give(second);
    const small = try block.save();
    try expect(small.len < 20 * 1024);
    block.drop(small);
    // One stretch again, not two of a megabyte.
    try expectEqual(@intFromPtr(first), @intFromPtr(block.take(2 * 1024 * 1024, 16).?));
}

/// A piece that is filled from the front, as far as `used`.
const HalfUsed = struct {
    bytes: []u8,
    used: usize = 0,
    /// What stands in the rest of it, where the table reads that.
    blank: ?u8,

    fn fillTo(self: *HalfUsed, used: usize, random: std.Random) void {
        random.bytes(self.bytes[0..used]);
        if (self.blank) |blank| @memset(self.bytes[used..], blank);
        self.used = used;
    }

    fn idle(self: *const HalfUsed) state_block.Idle {
        return .{ .bytes = self.bytes[self.used..], .blank = self.blank };
    }
};

test "a save leaves out what is idle in a piece, and going back needs nothing that stands there" {
    const block = try StateBlock.create(allocator, 8 * 1024 * 1024);
    defer block.destroy();
    var prng = std.Random.DefaultPrng.init(23);
    const random = prng.random();
    const len = 100_000;
    var tables: [4]HalfUsed = undefined;
    var between: [4][]u8 = undefined;
    for (&tables, &between, 0..) |*table, *piece, index| {
        table.* = .{ .bytes = block.take(len, 16).?[0..len], .blank = if (index % 2 == 0) null else 0xff };
        table.fillTo(0, random);
        piece.* = block.take(40_000, 16).?[0..40_000];
        random.bytes(piece.*);
    }
    // Free stretches before, between and after what is idle.
    block.give(between[0].ptr);
    block.give(between[2].ptr);

    const Kept = struct { saved: state_block.Save, used: [4]usize, hash: u64 };
    var kept: [12]Kept = undefined;
    const hashOf = struct {
        fn of(all: []const HalfUsed, pieces: []const []u8) u64 {
            var hasher = std.hash.Wyhash.init(0);
            for (all) |table| hasher.update(table.bytes[0..table.used]);
            hasher.update(pieces[1]);
            hasher.update(pieces[3]);
            return hasher.final();
        }
    }.of;
    for (&kept, 0..) |*one, round| {
        var used: usize = 0;
        for (&tables) |*table| {
            // Empty, full, and anything between them.
            table.fillTo(if (round == 0) 0 else if (round == 1) len else random.uintAtMost(usize, len), random);
            used += table.used;
        }
        random.bytes(between[1]);
        // In any order; what stands outside the block is nobody's concern.
        var outside: [64]u8 = undefined;
        const idle = [_]state_block.Idle{ tables[2].idle(), tables[0].idle(), .{ .bytes = &outside }, tables[3].idle(), tables[1].idle() };
        one.saved = try block.saveWithout(&idle);
        for (&one.used, tables) |*mine, table| mine.* = table.used;
        one.hash = hashOf(&tables, &between);
        try expect(one.saved.len >= used + 80_000 and one.saved.len < used + 80_000 + 40 * 1024);
    }
    defer for (kept) |one| block.drop(one.saved);
    for (0..100) |_| {
        const one = &kept[random.uintLessThan(usize, kept.len)];
        for (tables) |table| random.bytes(table.bytes);
        random.bytes(between[1]);
        block.restore(&one.saved);
        for (&tables, one.used) |*table, used| {
            table.used = used;
            if (table.blank) |blank| try expect(std.mem.allEqual(u8, table.bytes[used..], blank));
        }
        try expectEqual(one.hash, hashOf(&tables, &between));
        try expectEqual(@as(usize, 6), block.liveCount());
    }
}

test "a block takes no more of a browser's page than it says" {
    if (!builtin.cpu.arch.isWasm()) return error.SkipZigTest;
    // A page gives its memory out in powers of two, and `resize` says whether a
    // piece could grow where it lies: a block with room for half as much again
    // was given twice what it asked for.
    const block = try StateBlock.create(allocator, state_block.default_capacity);
    defer block.destroy();
    const half_more = block.memory.len + block.memory.len / 2;
    const could_grow = std.heap.page_allocator.rawResize(block.memory, .fromByteUnits(4096), half_more, @returnAddress());
    try expectEqual(false, could_grow);
}
