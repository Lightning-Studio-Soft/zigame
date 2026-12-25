//! **Memory that can be taken back** (docs/PHYSICS.md → "Going back a few
//! ticks"): everything one simulation allocates stands in one block, at one
//! address. A save is a copy of the part in use; a restore puts the bytes back
//! where they were. Every pointer inside is right again without being looked
//! at, and the simulation goes on bit for bit as it did then: its ids, its
//! caches, the order of its tables.
//!
//! The block keeps its own books inside itself (where the next piece is cut,
//! which pieces are free), so they go back with the rest. Small pieces come
//! back through one list per size; large ones through a list of free stretches,
//! which a save leaves out. It leaves out what is idle in a large piece too
//! (`Idle`): the rest of a table that is nearly empty.
//!
//! What must survive a restore (a model read from a file) does not belong in
//! here. When the block is full, a piece comes from the ordinary heap instead
//! and `spilled` says so: the simulation goes on, and can no longer be saved.
//! Used by one thread.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const page: usize = 4096;

/// Address space kept for a block; a page nobody has written costs nothing.
/// (A browser gives its memory out in powers of two, and std wants a word
/// beside what was asked for: a whole 16 MB would take 32 of it.)
pub const default_capacity: usize = if (builtin.cpu.arch.isWasm()) 16 * 1024 * 1024 - page else 64 * 1024 * 1024;

/// Every piece starts on this, and has one of these in front of it.
const grain: usize = 16;
/// The largest piece (with its prefix) that comes from a list of one size.
const max_small: usize = 32 * 1024;
/// 16 … 128 in steps of 16, then four sizes for each doubling up to `max_small`.
const class_count: usize = 8 + 4 * 8;
/// Free stretches remembered; past it one is lost until the block is emptied.
const max_free: usize = 256;

const Stretch = extern struct { start: u64, len: u64 };

/// In front of every piece: the cell it was cut from.
const Prefix = extern struct { cell: u64, len: u64 };

const Books = extern struct {
    /// Where the next new piece is cut.
    end: u64,
    /// Pieces handed out and not given back, and their bytes.
    live: u64,
    live_bytes: u64,
    /// The first free cell of each size, 0 for none; a free cell's first eight
    /// bytes name the next.
    lists: [class_count]u64,
    free_count: u64,
    /// Free stretches larger than `max_small`, in the order they stand.
    free: [max_free]Stretch,
};

const first_piece = std.mem.alignForward(usize, @sizeOf(Books), 64);

comptime {
    std.debug.assert(@sizeOf(Prefix) == grain);
    std.debug.assert(sizeOfClass(class_count - 1) == max_small);
}

/// **A stretch of a piece with nothing in it now**: the rest of a table.
pub const Idle = struct {
    bytes: []const u8,
    /// What every byte of it is, and is again after going back. Null where the table
    /// is written before it is read: there stays what stood there last.
    blank: ?u8 = null,
};

/// Stretches one save can leave out.
pub const max_idle: usize = 8;

/// A copy of a block as it was.
pub const Save = struct {
    /// The whole buffer, which may be longer than what is used of it.
    buffer: []align(grain) u8,
    len: usize,
    /// What it left out of the pieces, in the order they stand.
    holes: [max_idle]Hole = undefined,
    hole_count: usize = 0,

    const Hole = struct { start: usize, len: usize, blank: ?u8 };

    fn holesIn(self: *const Save) []const Hole {
        return self.holes[0..self.hole_count];
    }
};

pub const StateBlock = struct {
    backing: Allocator,
    memory: []align(page) u8,
    /// A piece did not fit: a save would miss it.
    spilled: bool = false,
    /// No piece ever reached past here: the pages beyond are blank.
    written: usize = first_piece,
    /// Buffers of saves that are done with, for the next ones: a save a tick
    /// asks the heap for nothing.
    spare: std.ArrayList([]align(grain) u8) = .empty,

    /// A block of `capacity` bytes, empty. `backing` gives the saves their
    /// buffers and takes what does not fit.
    pub fn create(backing: Allocator, capacity: usize) error{OutOfMemory}!*StateBlock {
        const self = try backing.create(StateBlock);
        errdefer backing.destroy(self);
        const len = std.mem.alignForward(usize, capacity, page);
        // Asked for raw: a checked build writes a pattern over what
        // `Allocator.alloc` hands out, which would touch every page.
        const memory = std.heap.page_allocator.rawAlloc(len, .fromByteUnits(page), @returnAddress()) orelse return error.OutOfMemory;
        self.* = .{ .backing = backing, .memory = @alignCast(memory[0..len]) };
        // A page the system hands out is blank; the browser may hand out one
        // that was in use.
        if (builtin.cpu.arch.isWasm()) self.written = len;
        self.empty();
        return self;
    }

    /// Free the block and everything in it. Its saves are dropped before.
    pub fn destroy(self: *StateBlock) void {
        const backing = self.backing;
        for (self.spare.items) |buffer| backing.free(buffer);
        self.spare.deinit(backing);
        std.heap.page_allocator.rawFree(self.memory, .fromByteUnits(page), @returnAddress());
        backing.destroy(self);
    }

    /// As `create` made it.
    pub fn empty(self: *StateBlock) void {
        self.books().* = std.mem.zeroes(Books);
        self.books().end = first_piece;
        self.spilled = false;
    }

    fn books(self: *const StateBlock) *Books {
        return @ptrCast(self.memory.ptr);
    }

    /// Bytes from the block's start to the end of its last piece.
    pub fn used(self: *const StateBlock) usize {
        return @intCast(self.books().end);
    }

    /// Pieces handed out and not given back.
    pub fn liveCount(self: *const StateBlock) usize {
        return @intCast(self.books().live);
    }

    /// Bytes of those pieces, with what stands in front of each.
    pub fn liveBytes(self: *const StateBlock) usize {
        return @intCast(self.books().live_bytes);
    }

    // ─── Pieces ─────────────────────────────────────────────────────────

    /// `len` bytes on `alignment`, or null when they do not fit. They are
    /// zero, wherever they stand: what an engine leaves unset reads the same
    /// on every machine, whatever stood there before.
    pub fn take(self: *StateBlock, len: usize, alignment: usize) ?[*]u8 {
        if (alignment > page) return null;
        const slack = if (alignment > grain) alignment - grain else 0;
        if (len > self.memory.len) return null;
        const wanted = len + slack + @sizeOf(Prefix);
        const book = self.books();
        var size: usize = undefined;
        const cell: usize = if (wanted <= max_small) small: {
            const class = classOf(wanted);
            size = sizeOfClass(class);
            const head = book.lists[class];
            if (head == 0) break :small self.cut(size) orelse return null;
            book.lists[class] = self.word(@intCast(head)).*;
            break :small @intCast(head);
        } else large: {
            size = std.mem.alignForward(usize, wanted, page);
            break :large self.takeStretch(size) orelse self.cut(size) orelse return null;
        };
        book.live += 1;
        book.live_bytes += size;
        const at = std.mem.alignForward(usize, cell + @sizeOf(Prefix), @max(alignment, grain));
        const end = at + len;
        if (at < self.written) @memset(self.memory[at..@min(end, self.written)], 0);
        self.written = @max(self.written, end);
        self.prefixAt(at).* = .{ .cell = cell, .len = size };
        return self.memory.ptr + at;
    }

    /// Give back what `take` answered.
    pub fn give(self: *StateBlock, piece: [*]const u8) void {
        const prefix = self.prefixAt(self.offsetOf(piece)).*;
        const book = self.books();
        book.live -= 1;
        book.live_bytes -= prefix.len;
        const cell: usize = @intCast(prefix.cell);
        const len: usize = @intCast(prefix.len);
        if (len <= max_small) {
            const class = classOf(len);
            self.word(cell).* = book.lists[class];
            book.lists[class] = cell;
        } else self.giveStretch(cell, len);
    }

    /// Whether `piece` stands in this block.
    pub fn owns(self: *const StateBlock, piece: [*]const u8) bool {
        const address = @intFromPtr(piece);
        const start = @intFromPtr(self.memory.ptr);
        return address >= start and address - start < self.memory.len;
    }

    /// How many bytes a piece can hold where it stands.
    pub fn roomOf(self: *const StateBlock, piece: [*]const u8) usize {
        const at = self.offsetOf(piece);
        const prefix = self.prefixAt(at).*;
        return @as(usize, @intCast(prefix.cell + prefix.len)) - at;
    }

    fn offsetOf(self: *const StateBlock, piece: [*]const u8) usize {
        return @intFromPtr(piece) - @intFromPtr(self.memory.ptr);
    }

    fn prefixAt(self: *const StateBlock, at: usize) *Prefix {
        return @ptrCast(@alignCast(self.memory.ptr + at - @sizeOf(Prefix)));
    }

    fn word(self: *const StateBlock, at: usize) *u64 {
        return @ptrCast(@alignCast(self.memory.ptr + at));
    }

    /// A new piece from the end.
    fn cut(self: *StateBlock, len: usize) ?usize {
        const book = self.books();
        const at: usize = @intCast(book.end);
        if (len > self.memory.len - at) return null;
        book.end += len;
        return at;
    }

    /// A free stretch that holds `len`: the tightest one, its rest stays free.
    fn takeStretch(self: *StateBlock, len: usize) ?usize {
        const book = self.books();
        const stretches = book.free[0..@intCast(book.free_count)];
        var best: ?usize = null;
        for (stretches, 0..) |stretch, index| {
            if (stretch.len < len) continue;
            if (best == null or stretch.len < stretches[best.?].len) best = index;
        }
        const chosen = &stretches[best orelse return null];
        const at: usize = @intCast(chosen.start);
        chosen.start += len;
        chosen.len -= len;
        if (chosen.len == 0) self.dropStretch(best.?);
        return at;
    }

    fn dropStretch(self: *StateBlock, index: usize) void {
        const book = self.books();
        const count: usize = @intCast(book.free_count);
        std.mem.copyForwards(Stretch, book.free[index .. count - 1], book.free[index + 1 .. count]);
        book.free_count -= 1;
    }

    /// Add a free stretch, joined with the ones beside it; one that ends where
    /// the block's used part ends shortens that part.
    fn giveStretch(self: *StateBlock, start: usize, len: usize) void {
        const book = self.books();
        var from: u64 = start;
        var size: u64 = len;
        var index: usize = 0;
        while (index < book.free_count and book.free[index].start < from) index += 1;
        if (index < book.free_count and from + size == book.free[index].start) {
            size += book.free[index].len;
            self.dropStretch(index);
        }
        if (index > 0 and book.free[index - 1].start + book.free[index - 1].len == from) {
            index -= 1;
            from = book.free[index].start;
            size += book.free[index].len;
            self.dropStretch(index);
        }
        if (from + size == book.end) {
            book.end = from;
            return;
        }
        const count: usize = @intCast(book.free_count);
        if (count == max_free) return;
        std.mem.copyBackwards(Stretch, book.free[index + 1 .. count + 1], book.free[index..count]);
        book.free[index] = .{ .start = from, .len = size };
        book.free_count += 1;
    }

    // ─── Going back ─────────────────────────────────────────────────────

    /// The block as it is now. Give it back with `drop`.
    pub fn save(self: *StateBlock) error{OutOfMemory}!Save {
        return self.saveWithout(&.{});
    }

    /// `save`, without what is `idle` in its pieces (`max_idle` at most).
    pub fn saveWithout(self: *StateBlock, idle: []const Idle) error{OutOfMemory}!Save {
        var saved = Save{ .buffer = &.{}, .len = first_piece };
        for (idle) |stretch| {
            // What did not fit in the block stands in the heap.
            if (stretch.bytes.len == 0 or !self.owns(stretch.bytes.ptr)) continue;
            const hole = Save.Hole{ .start = self.offsetOf(stretch.bytes.ptr), .len = stretch.bytes.len, .blank = stretch.blank };
            var index = saved.hole_count;
            while (index > 0 and saved.holes[index - 1].start > hole.start) : (index -= 1) saved.holes[index] = saved.holes[index - 1];
            saved.holes[index] = hole;
            saved.hole_count += 1;
        }
        var walk = self.parts(saved.holesIn());
        while (walk.next()) |part| saved.len += part.len;
        saved.buffer = try self.bufferFor(saved.len);
        @memcpy(saved.buffer[0..first_piece], self.memory[0..first_piece]);
        var at: usize = first_piece;
        walk = self.parts(saved.holesIn());
        while (walk.next()) |part| {
            @memcpy(saved.buffer[at..][0..part.len], part);
            at += part.len;
        }
        return saved;
    }

    /// The block as it was at `save`. What the save left out is not looked at:
    /// it is made blank, or it stays as it stands now.
    pub fn restore(self: *StateBlock, saved: *const Save) void {
        @memcpy(self.memory[0..first_piece], saved.buffer[0..first_piece]);
        var at: usize = first_piece;
        // The books are the saved ones by now: they say where the parts stood.
        var walk = self.parts(saved.holesIn());
        while (walk.next()) |part| {
            @memcpy(part, saved.buffer[at..][0..part.len]);
            at += part.len;
        }
        std.debug.assert(at == saved.len);
        for (saved.holesIn()) |hole| {
            if (hole.blank) |blank| @memset(self.memory[hole.start..][0..hole.len], blank);
        }
    }

    /// A save nobody goes back to any more.
    pub fn drop(self: *StateBlock, saved: Save) void {
        self.spare.append(self.backing, saved.buffer) catch self.backing.free(saved.buffer);
    }

    /// The used part between the free stretches and `holes`, which stand inside
    /// pieces: no two of them share a byte.
    const Parts = struct {
        block: *const StateBlock,
        holes: []const Save.Hole,
        at: usize = first_piece,
        free_seen: usize = 0,
        holes_seen: usize = 0,

        fn next(self: *Parts) ?[]u8 {
            const book = self.block.books();
            const end: usize = @intCast(book.end);
            while (self.at < end) {
                const from = self.at;
                const free: usize = if (self.free_seen < book.free_count) @intCast(book.free[self.free_seen].start) else end;
                const hole: usize = if (self.holes_seen < self.holes.len) self.holes[self.holes_seen].start else end;
                const stop = @min(free, hole, end);
                if (hole < free) {
                    self.at = hole + self.holes[self.holes_seen].len;
                    self.holes_seen += 1;
                } else if (free < end) {
                    self.at = free + @as(usize, @intCast(book.free[self.free_seen].len));
                    self.free_seen += 1;
                } else self.at = end;
                if (stop > from) return self.block.memory[from..stop];
            }
            return null;
        }
    };

    fn parts(self: *const StateBlock, holes: []const Save.Hole) Parts {
        return .{ .block = self, .holes = holes };
    }

    fn bufferFor(self: *StateBlock, len: usize) error{OutOfMemory}![]align(grain) u8 {
        while (self.spare.pop()) |buffer| {
            if (buffer.len >= len) return buffer;
            // It has grown since: they all have to.
            self.backing.free(buffer);
        }
        const roomy = std.mem.alignForward(usize, len + len / 8, page);
        return self.backing.alignedAlloc(u8, .fromByteUnits(grain), roomy);
    }

    // ─── As an allocator ────────────────────────────────────────────────

    /// The block as an `Allocator`, for the simulation's own tables.
    pub fn allocator(self: *StateBlock) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self: *StateBlock = @ptrCast(@alignCast(ctx));
        if (self.take(len, alignment.toByteUnits())) |piece| return piece;
        const outside = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.spilled = true;
        return outside;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) bool {
        const self: *StateBlock = @ptrCast(@alignCast(ctx));
        if (!self.owns(memory.ptr)) return self.backing.rawResize(memory, alignment, new_len, return_address);
        return new_len <= self.roomOf(memory.ptr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        return if (resizeFn(ctx, memory, alignment, new_len, return_address)) memory.ptr else null;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const self: *StateBlock = @ptrCast(@alignCast(ctx));
        if (self.owns(memory.ptr)) self.give(memory.ptr) else self.backing.rawFree(memory, alignment, return_address);
    }
};

/// Which list a cell of at least `len` bytes comes from.
fn classOf(len: usize) usize {
    if (len <= 128) return (@max(len, 1) + 15) / 16 - 1;
    // 128 … 256 is the first doubling, in steps of a quarter of its start.
    // (A `usize`: what `log2_int` answers is too narrow for the sum below
    // where `usize` has 32 bits.)
    const doubling: usize = std.math.log2_int(usize, len - 1) - 7;
    const step = @as(usize, 32) << @intCast(doubling);
    const base = @as(usize, 128) << @intCast(doubling);
    return 8 + doubling * 4 + (len - base + step - 1) / step - 1;
}

fn sizeOfClass(class: usize) usize {
    if (class < 8) return (class + 1) * 16;
    const doubling = (class - 8) / 4;
    const step = @as(usize, 32) << @intCast(doubling);
    const base = @as(usize, 128) << @intCast(doubling);
    return base + step * ((class - 8) % 4 + 1);
}

test {
    _ = @import("state_block_tests.zig");
}

test "a cell is never smaller than what it was asked for, nor a quarter larger" {
    var len: usize = 1;
    while (len <= max_small) : (len += 1) {
        const size = sizeOfClass(classOf(len));
        try std.testing.expect(size >= len);
        try std.testing.expect(size - len < @max(16, len / 4 + 1));
        try std.testing.expectEqual(classOf(len), classOf(size));
    }
}
