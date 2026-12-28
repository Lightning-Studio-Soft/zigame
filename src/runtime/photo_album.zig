//! Two in-memory pictures for a before/after view. Their names look like
//! textures to a material or Image, but are never resolved as file paths.
const std = @import("std");

pub const names = [_][]const u8{ "@photo/0.png", "@photo/1.png" };

/// Which of the two handles this is, if either.
pub fn index(name: []const u8) ?usize {
    for (names, 0..) |key, slot| if (std.mem.eql(u8, name, key)) return slot;
    return null;
}

/// A renderer can draw several sessions. A fresh id keeps their textures
/// apart, even if the allocator gives the same address to a later frame.
var next_id = std.atomic.Value(usize).init(1);

pub const Image = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    id: usize = 0,
};

pub const Album = struct {
    images: [names.len]?Image = @splat(null),
    next: usize = 0,

    /// Take ownership of the readback allocated with the page allocator.
    pub fn keep(self: *Album, image: Image) []const u8 {
        const slot = self.next;
        self.next = (slot + 1) % names.len;
        if (self.images[slot]) |old| std.heap.page_allocator.free(old.pixels);
        self.images[slot] = image;
        self.images[slot].?.id = next_id.fetchAdd(1, .monotonic);
        return names[slot];
    }

    /// Drop both frames when the play session ends.
    pub fn deinit(self: *Album) void {
        for (self.images) |image| if (image) |held| std.heap.page_allocator.free(held.pixels);
        self.* = .{};
    }
};
