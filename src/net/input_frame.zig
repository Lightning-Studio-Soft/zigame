//! **One player's input for one tick, on the wire** (docs/NETWORKING.md →
//! "Input frames"): the project's ACTIONS, never keys — a bit per digital
//! action and a quantised value per axis action, both in the input map's own
//! order, so two machines with the same `project.json` read a frame the same
//! way. A key, a stick or an injected press becomes a frame on the machine it
//! was pressed on (`capturePages`), and every machine — that one included —
//! puts the frame into the slot's snapshot the same way (`applyPages`), which
//! is what makes the simulation a function of the frames alone.
//!
//! **Pages.** A frame is one or more `InputFrame` pages of 64 digital and 8
//! axis actions. Every map up to that is one page, so an ordinary game's frame
//! is what it always was; a project declares as many actions as it likes,
//! and its frame takes as many
//! pages as its map needs (`Shape`). Both ends of a match have the same map
//! (the game id covers it, `game_id.zig`), and a peer's frame is read against
//! this side's own shape: a bit past its last action is refused. Over the
//! network a frame has at most `max_pages` pages (2,048 digital and 256 axis
//! actions), so that one changing whole still fits a datagram.
//!
//! What a frame does not carry: raw keys (a networked game reads actions;
//! docs/SCRIPTING.md → "Input") and the pointer's position.
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const input_snapshot = @import("../scripting/input.zig");

const ActionMap = action_map.ActionMap;
const InputSnapshot = input_snapshot.InputSnapshot;
const Allocator = std.mem.Allocator;

/// Digital actions one page carries.
pub const page_buttons: usize = 64;
/// Axis actions one page carries.
pub const page_axes: usize = 8;
/// One page's axis actions (the names a frame of one page had).
pub const max_axes: usize = page_axes;
pub const max_buttons: usize = page_buttons;
/// Bytes of one page written whole (`InputFrame.encode`): a digest's food,
/// not the wire's (`Shape.encode` writes a map's own length).
pub const wire_len: usize = 8 + 2 * page_axes;
/// **Pages a frame carries over the network** at most: 2,048 digital and 256
/// axis actions. A frame of every one of them changing at once still fits
/// one datagram (`channel.max_message_len`), which is what bounds it; a
/// map's actions past it play on the machine they are pressed on alone, and
/// `zigame check` names them.
pub const max_pages: usize = 32;

/// **One page of a frame**: 64 digital actions and 8 axis actions. A frame of
/// one page is a whole frame for every map up to that.
pub const InputFrame = struct {
    /// Bit N: the page's N-th digital action of the map is down.
    buttons: u64 = 0,
    /// The page's N-th axis action of the map, `value * 32767`.
    axes: [page_axes]i16 = @splat(0),

    pub const empty: InputFrame = .{};

    pub fn eql(self: InputFrame, other: InputFrame) bool {
        return self.buttons == other.buttons and std.mem.eql(i16, &self.axes, &other.axes);
    }

    /// Whether anything at all is pressed or pushed.
    pub fn isEmpty(self: InputFrame) bool {
        return self.eql(empty);
    }

    /// The page written whole, `wire_len` bytes.
    pub fn encode(self: InputFrame, out: *[wire_len]u8) void {
        std.mem.writeInt(u64, out[0..8], self.buttons, .little);
        for (self.axes, 0..) |value, index| std.mem.writeInt(i16, out[8 + index * 2 ..][0..2], value, .little);
    }

    /// The page read back from its `wire_len` bytes (`encode`).
    pub fn decode(bytes: []const u8) error{Malformed}!InputFrame {
        if (bytes.len < wire_len) return error.Malformed;
        var frame = InputFrame{ .buttons = std.mem.readInt(u64, bytes[0..8], .little) };
        for (&frame.axes, 0..) |*value, index| value.* = std.mem.readInt(i16, bytes[8 + index * 2 ..][0..2], .little);
        return frame;
    }

    /// The place of the digital action called `name` when it is on the
    /// first page (a bit of `buttons`), or null.
    pub fn buttonIndex(map: *const ActionMap, name: []const u8) ?u6 {
        const index = buttonIndexOf(map, name) orelse return null;
        return if (index < page_buttons) @intCast(index) else null;
    }

    /// `capturePages` for a frame of one page (the map's first 64 and 8).
    pub fn capture(map: *const ActionMap, snapshot: *const InputSnapshot) InputFrame {
        var frame: [1]InputFrame = .{.{}};
        capturePages(map, snapshot, &frame);
        return frame[0];
    }

    /// `applyPages` for a frame of one page.
    pub fn apply(self: InputFrame, map: *const ActionMap, snapshot: *InputSnapshot) void {
        applyPages(&.{self}, map, snapshot);
    }

    /// Press or release the digital action called `name`, when it is on the
    /// first page (no-op otherwise, and for an unknown one).
    pub fn setButton(self: *InputFrame, map: *const ActionMap, name: []const u8, down: bool) void {
        setButtonIn(self[0..1], map, name, down);
    }

    /// Push the axis action called `name` to `value`, when it is on the first
    /// page (no-op otherwise, and for an unknown one).
    pub fn setAxis(self: *InputFrame, map: *const ActionMap, name: []const u8, value: f32) void {
        setAxisIn(self[0..1], map, name, value);
    }
};

/// **How big a map's frame is**: its digital and its axis actions. The
/// default, one full page, is what a model reads before it knows the map.
pub const Shape = struct {
    buttons: usize = page_buttons,
    axes: usize = page_axes,

    /// The shape of `map`'s frames.
    pub fn of(map: *const ActionMap) Shape {
        var shape: Shape = .{ .buttons = 0, .axes = 0 };
        for (map.slice()) |*action| {
            if (action.getName().len == 0) continue;
            switch (action.kind) {
                .digital => shape.buttons += 1,
                .axis => shape.axes += 1,
            }
        }
        return shape;
    }

    /// The shape a match carries over the network (`max_pages`).
    pub fn network(self: Shape) Shape {
        return .{ .buttons = @min(self.buttons, max_pages * page_buttons), .axes = @min(self.axes, max_pages * page_axes) };
    }

    /// Whether `bytes` is a frame of this shape in the fixed encoding: its
    /// exact length, and no bit set past the last digital action.
    pub fn checkBytes(self: Shape, bytes: []const u8) error{Malformed}!void {
        if (bytes.len != self.wireLen()) return error.Malformed;
        const spare = self.buttons % 8;
        if (spare != 0 and bytes[self.buttons / 8] >> @intCast(spare) != 0) return error.Malformed;
    }

    /// Pages a frame takes: at least one.
    pub fn pages(self: Shape) usize {
        return @max(1, divCeil(self.buttons, page_buttons), divCeil(self.axes, page_axes));
    }

    /// Bytes of a frame in the fixed encoding (`encode`, state sync's): a bit
    /// per digital action, two bytes per axis action. 24 for one full page.
    pub fn wireLen(self: Shape) usize {
        return divCeil(self.buttons, 8) + 2 * self.axes;
    }

    /// Digital actions on page `page`.
    pub fn pageButtons(self: Shape, page: usize) usize {
        return @min(self.buttons -| page * page_buttons, page_buttons);
    }

    /// Axis actions on page `page`.
    pub fn pageAxes(self: Shape, page: usize) usize {
        return @min(self.axes -| page * page_axes, page_axes);
    }

    /// Whether `frame` holds nothing past the map's own actions: a peer's
    /// frame that does is not this game's.
    pub fn holds(self: Shape, frame: []const InputFrame) bool {
        if (frame.len != self.pages()) return false;
        for (frame, 0..) |page, index| {
            const buttons = self.pageButtons(index);
            if (buttons < page_buttons and page.buttons >> @intCast(buttons) != 0) return false;
            for (page.axes[self.pageAxes(index)..]) |value| if (value != 0) return false;
        }
        return true;
    }

    /// **Write `frame` in the fixed encoding**: exactly `wireLen` bytes, the
    /// digital actions' bits first (least significant first), then each axis
    /// action's 16 bits, little-endian.
    pub fn encode(self: Shape, frame: []const InputFrame, out: []u8) void {
        std.debug.assert(frame.len == self.pages() and out.len >= self.wireLen());
        const button_bytes = divCeil(self.buttons, 8);
        for (out[0..button_bytes], 0..) |*byte, index| {
            byte.* = @truncate(frame[index / 8].buttons >> @intCast(8 * (index % 8)));
        }
        for (0..self.axes) |axis| {
            std.mem.writeInt(i16, out[button_bytes + 2 * axis ..][0..2], frame[axis / page_axes].axes[axis % page_axes], .little);
        }
    }

    /// **Read a frame a peer sent** in the fixed encoding: exactly `wireLen`
    /// bytes into `out` (`pages()` pages), refusing any other length and a bit
    /// past the map's last digital action (`checkBytes`).
    pub fn decode(self: Shape, bytes: []const u8, out: []InputFrame) error{Malformed}!void {
        std.debug.assert(out.len == self.pages());
        try self.checkBytes(bytes);
        @memset(out, .{});
        const button_bytes = divCeil(self.buttons, 8);
        for (bytes[0..button_bytes], 0..) |byte, index| {
            out[index / 8].buttons |= @as(u64, byte) << @intCast(8 * (index % 8));
        }
        for (0..self.axes) |axis| {
            out[axis / page_axes].axes[axis % page_axes] = std.mem.readInt(i16, bytes[button_bytes + 2 * axis ..][0..2], .little);
        }
        std.debug.assert(self.holds(out));
    }
};

fn divCeil(a: usize, b: usize) usize {
    return (a + b - 1) / b;
}

/// **Read a slot's resolved actions** out of a snapshot the map has already
/// been applied to (raw keys → actions), in the map's order, into `out`'s
/// pages (the actions past them are not carried).
pub fn capturePages(map: *const ActionMap, snapshot: *const InputSnapshot, out: []InputFrame) void {
    @memset(out, .{});
    var button: usize = 0;
    var axis: usize = 0;
    for (map.slice()) |*action| {
        const name = action.getName();
        if (name.len == 0) continue;
        switch (action.kind) {
            .digital => {
                defer button += 1;
                if (button / page_buttons >= out.len) continue;
                if (snapshot.actionDown(name)) out[button / page_buttons].buttons |= bit(button);
            },
            .axis => {
                defer axis += 1;
                if (axis / page_axes >= out.len) continue;
                out[axis / page_axes].axes[axis % page_axes] = quantise(snapshot.axis(name));
            },
        }
    }
}

/// **Write a frame into a slot's snapshot**: each digital action down or up,
/// each axis action at its value, in the map's order — the same call on
/// every machine. Actions past the frame's pages are left alone.
pub fn applyPages(frame: []const InputFrame, map: *const ActionMap, snapshot: *InputSnapshot) void {
    var place: usize = 0;
    var button: usize = 0;
    var axis: usize = 0;
    for (map.slice()) |*action| {
        const name = action.getName();
        if (name.len == 0) continue;
        switch (action.kind) {
            .digital => {
                defer button += 1;
                if (button / page_buttons >= frame.len) continue;
                const down = frame[button / page_buttons].buttons & bit(button) != 0;
                snapshot.setNextAction(&place, name, down) catch {};
            },
            .axis => {
                defer axis += 1;
                if (axis / page_axes >= frame.len) continue;
                snapshot.setAxis(name, dequantise(frame[axis / page_axes].axes[axis % page_axes])) catch {};
            },
        }
    }
}

/// The place of the digital action called `name` among the map's digital
/// actions (page `index / 64`, bit `index % 64`), or null.
pub fn buttonIndexOf(map: *const ActionMap, name: []const u8) ?usize {
    var button: usize = 0;
    for (map.slice()) |*action| {
        if (action.getName().len == 0 or action.kind != .digital) continue;
        if (std.ascii.eqlIgnoreCase(action.getName(), name)) return button;
        button += 1;
    }
    return null;
}

/// The place of the axis action called `name` among the map's axis actions
/// (page `index / 8`), or null.
pub fn axisIndex(map: *const ActionMap, name: []const u8) ?usize {
    var axis: usize = 0;
    for (map.slice()) |*action| {
        if (action.getName().len == 0 or action.kind != .axis) continue;
        if (std.ascii.eqlIgnoreCase(action.getName(), name)) return axis;
        axis += 1;
    }
    return null;
}

/// Press or release the digital action called `name` in `frame` (no-op for
/// an unknown one, or one past the frame's pages).
pub fn setButtonIn(frame: []InputFrame, map: *const ActionMap, name: []const u8, down: bool) void {
    const index = buttonIndexOf(map, name) orelse return;
    if (index / page_buttons >= frame.len) return;
    const page = &frame[index / page_buttons];
    if (down) page.buttons |= bit(index) else page.buttons &= ~bit(index);
}

/// Flip the digital action at `index` (`buttonIndexOf`) in `frame`.
pub fn toggleButton(frame: []InputFrame, index: usize) void {
    if (index / page_buttons >= frame.len) return;
    frame[index / page_buttons].buttons ^= bit(index);
}

/// Push the axis action called `name` to `value` in `frame` (no-op for an
/// unknown one, or one past the frame's pages).
pub fn setAxisIn(frame: []InputFrame, map: *const ActionMap, name: []const u8, value: f32) void {
    const index = axisIndex(map, name) orelse return;
    if (index / page_axes >= frame.len) return;
    frame[index / page_axes].axes[index % page_axes] = quantise(value);
}

/// Whether nothing is pressed or pushed on any page.
pub fn isEmptyPages(frame: []const InputFrame) bool {
    for (frame) |page| if (!page.isEmpty()) return false;
    return true;
}

/// Whether two frames of one shape are the same.
pub fn eqlPages(a: []const InputFrame, b: []const InputFrame) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!left.eql(right)) return false;
    return true;
}

fn bit(index: usize) u64 {
    return @as(u64, 1) << @intCast(index % page_buttons);
}

/// **`count` frames of one shape**, each `pages` pages, one after another: in
/// place for one page (an ordinary game's buffers cost what they always did),
/// on the heap past it — sized once (`widen`, at a match's start), never per
/// frame. A person calls `deinit`; a copy of the value only borrows.
pub fn Frames(comptime count: usize) type {
    return struct {
        const Self = @This();

        pages: usize = 1,
        narrow: [count]InputFrame = @splat(.{}),
        wide: []InputFrame = &.{},
        allocator: ?Allocator = null,

        /// Room for `count` frames of `pages` pages, every one empty.
        pub fn widen(self: *Self, allocator: Allocator, pages: usize) error{OutOfMemory}!void {
            self.deinit();
            @memset(&self.narrow, .{});
            if (pages <= 1) return;
            const wide = try allocator.alloc(InputFrame, count * pages);
            @memset(wide, .{});
            self.* = .{ .pages = pages, .wide = wide, .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            if (self.allocator) |allocator| allocator.free(self.wide);
            self.pages = 1;
            self.wide = &.{};
            self.allocator = null;
        }

        /// Frame `index`'s pages.
        pub fn at(self: *Self, index: usize) []InputFrame {
            return self.run(index, 1);
        }

        pub fn get(self: *const Self, index: usize) []const InputFrame {
            return @constCast(self).at(index);
        }

        /// Frames `first` … `first + n - 1`, their pages one after another.
        pub fn run(self: *Self, first: usize, n: usize) []InputFrame {
            std.debug.assert(first + n <= count);
            return if (self.pages == 1) self.narrow[first..][0..n] else self.wide[first * self.pages ..][0 .. n * self.pages];
        }
    };
}

/// **`count` frames written in the fixed encoding** (`Shape.encode`), each
/// the shape's `wireLen` bytes: in place up to one full page's 24, on the
/// heap past it — sized once (`widen`), never per frame. All zero is the
/// empty frame. The owner calls `deinit`.
pub fn FrameBytes(comptime count: usize) type {
    return struct {
        const Self = @This();

        shape: Shape = .{},
        narrow: [count * wire_len]u8 = @splat(0),
        wide: []u8 = &.{},
        allocator: ?Allocator = null,

        /// Room for `count` frames of `shape`, every one empty.
        pub fn widen(self: *Self, allocator: Allocator, shape: Shape) error{OutOfMemory}!void {
            self.deinit();
            @memset(&self.narrow, 0);
            self.shape = shape;
            if (shape.wireLen() <= wire_len) return;
            const wide = try allocator.alloc(u8, count * shape.wireLen());
            @memset(wide, 0);
            self.wide = wide;
            self.allocator = allocator;
        }

        pub fn deinit(self: *Self) void {
            if (self.allocator) |allocator| allocator.free(self.wide);
            self.wide = &.{};
            self.allocator = null;
        }

        /// Frame `index`'s bytes.
        pub fn at(self: *Self, index: usize) []u8 {
            std.debug.assert(index < count);
            const len = self.shape.wireLen();
            return if (self.allocator == null) self.narrow[index * len ..][0..len] else self.wide[index * len ..][0..len];
        }

        pub fn get(self: *const Self, index: usize) []const u8 {
            return @constCast(self).at(index);
        }

        /// Frame `index` read into `out` (`shape.pages()` pages).
        pub fn read(self: *const Self, index: usize, out: []InputFrame) void {
            self.shape.decode(self.get(index), out) catch @memset(out, .{});
        }

        /// `frame` written as frame `index`.
        pub fn write(self: *Self, index: usize, frame: []const InputFrame) void {
            self.shape.encode(frame, self.at(index));
        }
    };
}

/// `-1 … 1` to the 16 bits on the wire (clamped; NaN reads as 0).
pub fn quantise(value: f32) i16 {
    if (!std.math.isFinite(value)) return 0;
    const clamped = std.math.clamp(value, -1.0, 1.0);
    return @intFromFloat(@round(clamped * std.math.maxInt(i16)));
}

/// The 16 bits back to a value; `quantise(dequantise(q)) == q`.
pub fn dequantise(value: i16) f32 {
    return @as(f32, @floatFromInt(value)) / @as(f32, std.math.maxInt(i16));
}

test {
    _ = @import("input_frame_tests.zig");
}
