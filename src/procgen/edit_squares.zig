//! **Which edits are over a place**, beside the log of a world that is set into a
//! height map (docs/PROCGEN.md → "A volume set into a height map"). How high the
//! ground is gets asked for every walker and every cell of a crowd's field, and a
//! cave is thousands of edits, a few dozen of them over any one place.
//!
//! The window in squares, each with the numbers of the edits that may reach it, in
//! the log's order. It says nothing the log does not: where it is not up to date,
//! for want of memory, the log is read instead.
const std = @import("std");
const edits_mod = @import("edits.zig");

const Edit = edits_mod.Edit;

/// Squares along a side of the window.
const across = 32;

pub const EditSquares = struct {
    /// The low corner of the window, and how wide one square of it is.
    base: [2]f32 = .{ 0, 0 },
    width: f32 = 1,
    /// Metres past its shape an edit still counts.
    reach: f32 = 0,
    squares: []std.ArrayList(u32) = &.{},
    /// How many edits of the log it holds: its first ones.
    count: usize = 0,

    /// For a window that begins at `base` and is `wide` metres wide.
    pub fn init(base: [2]f32, wide: f32, reach: f32) EditSquares {
        return .{ .base = base, .width = wide / across, .reach = reach };
    }

    pub fn deinit(self: *EditSquares, allocator: std.mem.Allocator) void {
        for (self.squares) |*square| square.deinit(allocator);
        allocator.free(self.squares);
        self.* = undefined;
    }

    /// Take in what `log` has at its end that is not here yet.
    pub fn follow(self: *EditSquares, allocator: std.mem.Allocator, log: []const Edit) void {
        self.take(allocator, log) catch self.clear();
    }

    fn take(self: *EditSquares, allocator: std.mem.Allocator, log: []const Edit) error{OutOfMemory}!void {
        if (self.count >= log.len) return;
        if (self.squares.len == 0) {
            self.squares = try allocator.alloc(std.ArrayList(u32), across * across);
            @memset(self.squares, .empty);
        }
        for (log[self.count..], self.count..) |edit, number| {
            const part = self.partOf(edit);
            for (part[0][1]..part[1][1] + 1) |row| for (part[0][0]..part[1][0] + 1) |column| {
                try self.squares[row * across + column].append(allocator, @intCast(number));
            };
        }
        self.count = log.len;
    }

    /// Forget the edits of `log` from `count` on, before the log does.
    pub fn cut(self: *EditSquares, log: []const Edit, count: usize) void {
        if (self.count != log.len) return self.clear();
        var number = log.len;
        while (number > count) {
            number -= 1;
            const part = self.partOf(log[number]);
            for (part[0][1]..part[1][1] + 1) |row| for (part[0][0]..part[1][0] + 1) |column| {
                _ = self.squares[row * across + column].pop();
            };
        }
        self.count = count;
    }

    /// The log is another: nothing of it is here.
    pub fn clear(self: *EditSquares) void {
        for (self.squares) |*square| square.clearRetainingCapacity();
        self.count = 0;
    }

    /// The numbers of the edits that may reach a place of the window, lowest first,
    /// or null when it does not hold all of a log this long.
    pub fn over(self: *const EditSquares, log_len: usize, at: [2]f32) ?[]const u32 {
        if (self.count != log_len) return null;
        if (log_len == 0) return &.{};
        return self.squares[self.squareAt(at[1], 1) * across + self.squareAt(at[0], 0)].items;
    }

    /// The squares an edit reaches, from the first to the last each way. One beside
    /// the window counts for its edge: what asks looks closer.
    fn partOf(self: *const EditSquares, edit: Edit) [2][2]usize {
        const box = edit.bounds(self.reach);
        return .{
            .{ self.squareAt(box.min[0], 0), self.squareAt(box.min[2], 1) },
            .{ self.squareAt(box.max[0], 0), self.squareAt(box.max[2], 1) },
        };
    }

    fn squareAt(self: *const EditSquares, value: f32, side: usize) usize {
        return @intFromFloat(std.math.clamp(@floor((value - self.base[side]) / self.width), 0, across - 1));
    }
};

test {
    _ = @import("edit_squares_tests.zig");
}
