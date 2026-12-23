//! **A picture's mip levels in one file, each readable alone** (docs/ASSETS.md →
//! "Streamed textures"): what `texture_cook.zig` keeps in `.zigame/cooked/`, so
//! a texture starts with its small levels and fetches the large ones when
//! something is close enough to show them.
//!
//!     "zgtx", version, coding, levels, 0   8 bytes
//!     width, height                        8
//!     checksum of all of this header       8
//!     a checksum for each level            8 each, the largest level first
//!     the levels                           the smallest first
//!
//! The smallest levels come first, so one short read brings the header and all
//! a texture starts with. The file may come from a stranger: `Table.read` takes
//! nothing it does not check, and every size and offset is worked out from the
//! picture's size, never read.
//!
//! Core tier: bytes in, bytes out.
const std = @import("std");
const mip_chain = @import("mip_chain.zig");

const Chain = mip_chain.Chain;
const Coding = mip_chain.Coding;

/// No picture the engine decodes is larger (`image/picture.zig`).
pub const most_side = 16384;
pub const most_levels: usize = @as(usize, std.math.log2_int(u32, most_side)) + 1;

/// A texture starts with the levels up to this many pixels a side, and never
/// holds fewer: 22 KB of blocks.
pub const tail_side = 128;

const magic = "zgtx";
const version = 1;
const head_bytes = 24;
/// The most a header takes.
pub const most_header = head_bytes + most_levels * 8;

pub const Table = struct {
    width: u32,
    height: u32,
    /// Every level there is, down to 1x1; 1 for a picture without any.
    count: u8,
    coding: Coding,
    /// By level, the largest first.
    sums: [most_levels]u64 = @splat(0),

    /// `chain` is whole: from its largest level to its smallest.
    pub fn of(chain: *const Chain) Table {
        std.debug.assert(chain.built == chain.wanted and chain.built <= most_levels);
        var self = Table{ .width = chain.width(), .height = chain.height(), .count = @intCast(chain.built), .coding = chain.coding };
        for (chain.levels(), self.sums[0..self.count]) |level, *sum| sum.* = sumOf(level.rgba);
        return self;
    }

    /// The same without the checksums, for a chain that is in no file. Some of
    /// its largest levels may be gone.
    pub fn sizesOf(chain: *const Chain) Table {
        const size = chain.largest();
        return .{ .width = size.width, .height = size.height, .count = @intCast(chain.built + chain.skipped), .coding = chain.coding };
    }

    pub const Size = struct { width: u32, height: u32 };

    pub fn sizeAt(self: *const Table, level: usize) Size {
        const shift: u5 = @intCast(level);
        return .{ .width = @max(self.width >> shift, 1), .height = @max(self.height >> shift, 1) };
    }

    /// The larger side of that level.
    pub fn sideAt(self: *const Table, level: usize) u32 {
        const size = self.sizeAt(level);
        return @max(size.width, size.height);
    }

    pub fn bytesAt(self: *const Table, level: usize) usize {
        const size = self.sizeAt(level);
        return self.coding.bytesFor(size.width, size.height);
    }

    /// What a texture that starts at `first` takes: that level and every
    /// smaller one.
    pub fn bytesFrom(self: *const Table, first: usize) u64 {
        var total: u64 = 0;
        for (first..self.count) |level| total += self.bytesAt(level);
        return total;
    }

    pub fn headerBytes(self: *const Table) usize {
        return head_bytes + @as(usize, self.count) * 8;
    }

    /// Where a level starts in the file.
    pub fn offsetOf(self: *const Table, level: usize) u64 {
        return self.headerBytes() + self.bytesFrom(level + 1);
    }

    pub fn fileBytes(self: *const Table) u64 {
        return self.headerBytes() + self.bytesFrom(0);
    }

    /// The smallest a texture of this picture is ever held: its tail, or, for
    /// blocks, the last level before it that is whole blocks (what a graphics
    /// card takes as a texture's first level).
    pub fn lastFirst(self: *const Table) u8 {
        var first: u8 = 0;
        for (0..self.count) |level| {
            const size = self.sizeAt(level);
            if (self.coding.isBlocks() and (size.width % 4 != 0 or size.height % 4 != 0)) break;
            first = @intCast(level);
            if (@max(size.width, size.height) <= tail_side) break;
        }
        return first;
    }

    /// The level to start at for a picture wanted at no more than `side`
    /// pixels.
    pub fn firstWithin(self: *const Table, side: u32) u8 {
        const last = self.lastFirst();
        for (0..last) |level| if (self.sideAt(level) <= side) return @intCast(level);
        return last;
    }

    pub fn write(self: *const Table, buffer: *[most_header]u8) []const u8 {
        @memcpy(buffer[0..4], magic);
        buffer[4..8].* = .{ version, @backingInt(self.coding), self.count, 0 };
        std.mem.writeInt(u32, buffer[8..12], self.width, .little);
        std.mem.writeInt(u32, buffer[12..16], self.height, .little);
        for (self.sums[0..self.count], 0..) |sum, level| std.mem.writeInt(u64, buffer[head_bytes + level * 8 ..][0..8], sum, .little);
        const all = buffer[0..self.headerBytes()];
        std.mem.writeInt(u64, buffer[16..24], headerSum(all), .little);
        return all;
    }

    /// The header at the start of `bytes`, or null when it is none.
    pub fn read(bytes: []const u8) ?Table {
        if (bytes.len < head_bytes or !std.mem.eql(u8, bytes[0..4], magic) or bytes[4] != version or bytes[7] != 0) return null;
        const coding = std.enums.fromInt(Coding, bytes[5]) orelse return null;
        var self = Table{
            .coding = coding,
            .count = bytes[6],
            .width = std.mem.readInt(u32, bytes[8..12], .little),
            .height = std.mem.readInt(u32, bytes[12..16], .little),
        };
        if (self.width == 0 or self.height == 0 or self.width > most_side or self.height > most_side) return null;
        if (coding.isBlocks() and (self.width % 4 != 0 or self.height % 4 != 0)) return null;
        if (self.count != 1 and self.count != mip_chain.levelCount(self.width, self.height)) return null;
        if (bytes.len < self.headerBytes()) return null;
        if (std.mem.readInt(u64, bytes[16..24], .little) != headerSum(bytes[0..self.headerBytes()])) return null;
        for (self.sums[0..self.count], 0..) |*sum, level| sum.* = std.mem.readInt(u64, bytes[head_bytes + level * 8 ..][0..8], .little);
        return self;
    }

    /// Whether `bytes` are that level.
    pub fn holds(self: *const Table, level: usize, bytes: []const u8) bool {
        return bytes.len == self.bytesAt(level) and sumOf(bytes) == self.sums[level];
    }

    /// Whether `chain` is levels `first` up to `end` of a picture like this one,
    /// each of its size: what a texture made from this table has room for.
    pub fn describes(self: *const Table, chain: *const Chain, first: usize, end: usize) bool {
        if (chain.coding != self.coding or chain.skipped != first or chain.built != end - first) return false;
        for (chain.levels(), first..) |level, index| {
            const size = self.sizeAt(index);
            if (level.width != size.width or level.height != size.height or level.rgba.len != self.bytesAt(index)) return false;
        }
        return true;
    }
};

/// What a chain that starts further down left in its file.
pub const Rest = struct {
    /// The file's name in `.zigame/cooked/`.
    key: [32]u8,
    table: Table,
};

fn sumOf(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0x7467, bytes);
}

/// Over the header with its own checksum left out.
fn headerSum(header: []const u8) u64 {
    var hash = std.hash.Wyhash.init(0x6874);
    hash.update(header[0..16]);
    hash.update(header[head_bytes..]);
    return hash.final();
}

test {
    _ = @import("level_file_tests.zig");
}
