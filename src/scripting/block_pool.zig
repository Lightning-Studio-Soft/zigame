//! **Where Lua's small blocks come from** (docs/SCRIPTING.md → "What a script
//! costs"): every table, vector and string a script or a binding makes is two
//! or three blocks of 16 to 200 bytes, thrown away a few frames later. Asking
//! the host's allocator for each was nearly every allocation a game's frame
//! made (docs/TESTING.md → "What is counted, and what is not").
//!
//! The pool carves blocks out of 16 KiB chunks, one size class a chunk, and a
//! freed block is the next one handed out. Once a game's heap has been through
//! one collection its frames take nothing from the host. A block over
//! `largest_block` goes straight to the host, as it always did.
//!
//! **Memory goes back.** A chunk whose last block is freed is free for any
//! size, and the pool keeps no more empty chunks than it has in use (and
//! `spare_chunks`): that is what a collection frees and the next one needs.
//!
//! It sits UNDER the sandbox's cap (`limits.MemoryLimiter`), which goes on
//! counting the bytes Lua asked for, and it decides nothing Lua can see: the
//! collector is paced by those same bytes. Single-threaded, like the state.
const std = @import("std");

const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

/// Chunks sit on this boundary, which is how a block finds its chunk.
pub const chunk_alignment: usize = 16 * 1024;
/// A little short of the boundary, so a `malloc` that keeps a header beside
/// each block packs chunks end to end.
pub const chunk_bytes: usize = chunk_alignment - 16;
/// The step between size classes, and the alignment of every block (what Lua
/// asks for: `max_align_t`).
pub const granule: usize = 16;
/// The largest block the pool keeps: a table of 32 named fields is 768 bytes.
pub const largest_block: usize = 1024;
/// Empty chunks kept however little is in use.
pub const spare_chunks: usize = 4;

const class_count = largest_block / granule;
const header_bytes = std.mem.alignForward(usize, @sizeOf(Chunk), granule);

const Block = struct { next: ?*Block };

const Chunk = struct {
    /// The chunks of this class with a block to give, or the empty ones.
    previous: ?*Chunk,
    next: ?*Chunk,
    /// Blocks handed out once and back.
    free: ?*Block,
    /// Bytes of a block.
    size: u32,
    /// Blocks handed out now.
    live: u32,
    /// Blocks handed out at least once; the rest of the chunk is untouched.
    carved: u32,
    /// Blocks the chunk holds.
    capacity: u32,

    fn of(block: *anyopaque) *Chunk {
        return @ptrFromInt(std.mem.alignBackward(usize, @intFromPtr(block), chunk_alignment));
    }

    fn take(self: *Chunk) [*]u8 {
        self.live += 1;
        if (self.free) |block| {
            self.free = block.next;
            return @ptrCast(block);
        }
        const bytes: [*]u8 = @ptrCast(self);
        const at = header_bytes + @as(usize, self.carved) * self.size;
        self.carved += 1;
        return bytes + at;
    }
};

pub const BlockPool = struct {
    child: Allocator,
    /// Per size class, the chunks with a block to give.
    open: [class_count]?*Chunk = @splat(null),
    /// Chunks with no block handed out, for any class.
    empty: ?*Chunk = null,
    empty_chunks: usize = 0,
    /// Chunks with a block handed out.
    used_chunks: usize = 0,

    pub fn allocator(self: *BlockPool) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Every block is back by now (the Lua state is closed).
    pub fn deinit(self: *BlockPool) void {
        std.debug.assert(self.used_chunks == 0);
        while (self.empty) |chunk| {
            self.empty = chunk.next;
            self.release(chunk);
        }
        self.* = undefined;
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn pooled(len: usize, alignment: Alignment) bool {
        return len != 0 and len <= largest_block and alignment.toByteUnits() <= granule;
    }

    fn classOf(len: usize) usize {
        return (len - 1) / granule;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BlockPool = @ptrCast(@alignCast(ctx));
        if (!pooled(len, alignment)) return self.child.rawAlloc(len, alignment, ret_addr);
        const class = classOf(len);
        const chunk = self.open[class] orelse self.openChunk(class, ret_addr) orelse return null;
        const block = chunk.take();
        if (chunk.live == chunk.capacity) unlink(&self.open[class], chunk);
        return block;
    }

    /// In place only within the block's own class; `remap` the same, so a
    /// block that changes class is allocated, copied and freed by the caller
    /// (`Allocator.realloc`).
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BlockPool = @ptrCast(@alignCast(ctx));
        const was = pooled(memory.len, alignment);
        if (was != pooled(new_len, alignment)) return false;
        if (was) return classOf(memory.len) == classOf(new_len);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BlockPool = @ptrCast(@alignCast(ctx));
        const was = pooled(memory.len, alignment);
        if (was != pooled(new_len, alignment)) return null;
        if (was) return if (classOf(memory.len) == classOf(new_len)) memory.ptr else null;
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *BlockPool = @ptrCast(@alignCast(ctx));
        if (!pooled(memory.len, alignment)) return self.child.rawFree(memory, alignment, ret_addr);
        const class = classOf(memory.len);
        const chunk = Chunk.of(memory.ptr);
        std.debug.assert(chunk.size == (class + 1) * granule);
        const block: *Block = @ptrCast(@alignCast(memory.ptr));
        block.* = .{ .next = chunk.free };
        chunk.free = block;
        if (chunk.live == chunk.capacity) link(&self.open[class], chunk);
        chunk.live -= 1;
        if (chunk.live != 0) return;
        unlink(&self.open[class], chunk);
        self.used_chunks -= 1;
        link(&self.empty, chunk);
        self.empty_chunks += 1;
        while (self.empty_chunks > self.used_chunks + spare_chunks) {
            const spare = self.empty.?;
            unlink(&self.empty, spare);
            self.empty_chunks -= 1;
            self.release(spare);
        }
    }

    /// A chunk for `class`, at the head of its open ones.
    fn openChunk(self: *BlockPool, class: usize, ret_addr: usize) ?*Chunk {
        const chunk: *Chunk = if (self.empty) |kept| blk: {
            unlink(&self.empty, kept);
            self.empty_chunks -= 1;
            break :blk kept;
        } else @ptrCast(@alignCast(self.child.rawAlloc(chunk_bytes, .fromByteUnits(chunk_alignment), ret_addr) orelse return null));
        const size = (class + 1) * granule;
        chunk.* = .{
            .previous = null,
            .next = null,
            .free = null,
            .size = @intCast(size),
            .live = 0,
            .carved = 0,
            .capacity = @intCast((chunk_bytes - header_bytes) / size),
        };
        link(&self.open[class], chunk);
        self.used_chunks += 1;
        return chunk;
    }

    fn release(self: *BlockPool, chunk: *Chunk) void {
        const bytes: [*]align(chunk_alignment) u8 = @ptrCast(@alignCast(chunk));
        self.child.rawFree(bytes[0..chunk_bytes], .fromByteUnits(chunk_alignment), @returnAddress());
    }

    fn link(head: *?*Chunk, chunk: *Chunk) void {
        chunk.previous = null;
        chunk.next = head.*;
        if (head.*) |first| first.previous = chunk;
        head.* = chunk;
    }

    fn unlink(head: *?*Chunk, chunk: *Chunk) void {
        if (chunk.previous) |previous| previous.next = chunk.next else head.* = chunk.next;
        if (chunk.next) |next| next.previous = chunk.previous;
        chunk.previous = null;
        chunk.next = null;
    }
};

test {
    _ = @import("block_pool_tests.zig");
}
