//! **One lane view's frames**: the newest whole frame its worker published
//! into its ring (`lanes/picture_ring.zig`), read without waiting on the worker
//! — a frame being written is skipped, never torn — and how old it is. The
//! texture it is uploaded into is `lane_views.zig`'s; this half needs no GPU,
//! so the reading and the age are tested headless.
const std = @import("std");
const picture_ring = @import("../lanes/picture_ring.zig");

const Allocator = std.mem.Allocator;

pub const Feed = struct {
    /// The ring's path (owned).
    path: []u8,
    /// The newest frame's pixels, RGBA8, `width × height`.
    pixels: std.ArrayList(u8) = .empty,
    width: u32 = 0,
    height: u32 = 0,
    /// The newest frame read (0: none yet).
    sequence: u64 = 0,
    /// When its worker published it (`picture_ring.now`; 0: not known).
    published_ns: u64 = 0,
    /// How old it was when this side read it, nanoseconds (-1: not known).
    read_age_ns: i64 = -1,
    /// New pixels the texture has not had yet.
    fresh: bool = false,

    pub fn init(allocator: Allocator, path: []const u8) Allocator.Error!Feed {
        return .{ .path = try allocator.dupe(u8, path) };
    }

    pub fn deinit(self: *Feed, allocator: Allocator) void {
        self.pixels.deinit(allocator);
        allocator.free(self.path);
        self.* = undefined;
    }

    /// Take the newest whole frame when there is another one; true when it
    /// did. The header alone is read until there is: no pixels are copied for
    /// a frame already shown. A ring not there yet is "nothing new"; a ring
    /// made again counts from 1, which is another frame too.
    pub fn poll(self: *Feed, io: std.Io, allocator: Allocator) bool {
        const latest = picture_ring.latestSequence(io, self.path) catch return false;
        if (latest == 0 or latest == self.sequence) return false;
        const frame = (picture_ring.readLatest(io, allocator, self.path, latest - 1, &self.pixels) catch return false) orelse return false;
        self.sequence = frame.sequence;
        self.width = frame.width;
        self.height = frame.height;
        self.published_ns = frame.published_ns;
        self.read_age_ns = frame.ageNs(picture_ring.now(io));
        self.fresh = true;
        return true;
    }

    /// How old the frame on screen is at `now_ns`, milliseconds; null when
    /// there is none or its ring does not say.
    pub fn ageMs(self: *const Feed, now_ns: u64) ?i64 {
        if (self.sequence == 0 or self.published_ns == 0) return null;
        const age: i64 = @intCast(@min(now_ns -| self.published_ns, std.math.maxInt(i64)));
        return @divFloor(age, std.time.ns_per_ms);
    }
};
