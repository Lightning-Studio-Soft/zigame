//! **A lane's picture, shared**: the worker
//! reads its frame back and writes it into a file the editor reads, three
//! slots round, so the editor always finds a whole frame without waiting for
//! the worker and the worker never waits for the editor. The file lives where
//! the editor says — `/dev/shm` on Linux (memory, not disk), the temp folder
//! elsewhere — never inside the project.
//!
//! The layout (little-endian):
//!
//! | bytes | what |
//! |---|---|
//! | 0..8 | `ZGLANE01` |
//! | 8..12 | version (1) |
//! | 12..16 | slots (3) |
//! | 16..20, 20..24 | width, height in pixels |
//! | 24..28 | stride (width × 4) |
//! | 28..32 | slot bytes (stride × height) |
//! | 32..40 | the last frame published (0: none yet) |
//! | 40..64 | each slot's frame (0 while it is written) |
//! | 64..68 | the last frame's render and read-back, in microseconds |
//! | 68..72 | its copy into the ring, in microseconds |
//! | 72..80 | when it was published: `now()`, nanoseconds (0: not known) |
//! | 80..128 | zero |
//! | 128.. | the slots, RGBA8, rows top first |
//!
//! Frame `n` goes into slot `n % 3`. A reader takes the last frame number,
//! checks its slot holds it, copies the pixels and checks again: a slot
//! rewritten under it reads as a miss, never as a torn picture.
const std = @import("std");
const builtin = @import("builtin");

pub const magic = "ZGLANE01";
pub const version: u32 = 1;
pub const slot_count: u32 = 3;
pub const header_bytes: u64 = 128;
/// The largest picture a ring holds (a 4K frame).
pub const max_width: u32 = 3840;
pub const max_height: u32 = 2160;

const sequence_at: u64 = 32;
const slot_sequence_at: u64 = 40;
const render_us_at: u64 = 64;
const publish_us_at: u64 = 68;
const published_at: u64 = 72;
/// Read and written by this user alone.
const owner_only: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

pub const Error = error{ InvalidSize, IoFailed };

/// A frame read back.
pub const Frame = struct {
    sequence: u64,
    width: u32,
    height: u32,
    /// What the frame cost its worker: rendering and reading it back, then its copy here.
    render_us: u32 = 0,
    publish_us: u32 = 0,
    /// When its worker published it (`now()`); 0 when the ring does not say.
    published_ns: u64 = 0,

    /// How old the frame is at `now_ns` (`now()`), or -1 when not known.
    pub fn ageNs(self: Frame, now_ns: u64) i64 {
        if (self.published_ns == 0) return -1;
        return if (now_ns > self.published_ns) @intCast(now_ns - self.published_ns) else 0;
    }
};

/// **The ring's clock**: the machine's monotonic clock, which every process on
/// it shares (`CLOCK_MONOTONIC`, `QueryPerformanceCounter`,
/// `mach_absolute_time`), so the editor can tell how old a worker's frame is.
pub fn now(io: std.Io) u64 {
    const ns = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    return if (ns > 0) @intCast(ns) else 1;
}

/// The worker's end: makes the file and publishes frames into it.
pub const Writer = struct {
    file: std.Io.File,
    width: u32,
    height: u32,
    sequence: u64 = 0,

    /// Make (or remake, at a new size) the ring at `path`, readable and
    /// writable by this user only.
    pub fn create(io: std.Io, path: []const u8, width: u32, height: u32) Error!Writer {
        if (width == 0 or height == 0 or width > max_width or height > max_height) return error.InvalidSize;
        const file = std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true, .permissions = owner_only }) catch return error.IoFailed;
        errdefer file.close(io);
        var header: [header_bytes]u8 = @splat(0);
        @memcpy(header[0..8], magic);
        std.mem.writeInt(u32, header[8..12], version, .little);
        std.mem.writeInt(u32, header[12..16], slot_count, .little);
        std.mem.writeInt(u32, header[16..20], width, .little);
        std.mem.writeInt(u32, header[20..24], height, .little);
        std.mem.writeInt(u32, header[24..28], width * 4, .little);
        std.mem.writeInt(u32, header[28..32], slotBytes(width, height), .little);
        file.setLength(io, header_bytes + @as(u64, slot_count) * slotBytes(width, height)) catch return error.IoFailed;
        file.writePositionalAll(io, &header, 0) catch return error.IoFailed;
        return .{ .file = file, .width = width, .height = height };
    }

    pub fn close(self: *Writer, io: std.Io) void {
        self.file.close(io);
    }

    /// Publish `pixels` (tightly packed RGBA8 at the ring's size) as the next
    /// frame; `render_us` is what rendering and reading it back cost.
    pub fn publish(self: *Writer, io: std.Io, pixels: []const u8, render_us: u32) Error!u64 {
        return self.publishStamped(io, pixels, render_us, null);
    }

    /// `publish`, saying it was published at `stamp` (`now()`; 0: not known)
    /// instead of now: a test's old frame, a demo's frame that never ages.
    pub fn publishStamped(self: *Writer, io: std.Io, pixels: []const u8, render_us: u32, stamp: ?u64) Error!u64 {
        const bytes = slotBytes(self.width, self.height);
        if (pixels.len != bytes) return error.InvalidSize;
        const started = std.Io.Timestamp.now(io, .awake);
        const next = self.sequence + 1;
        const slot = next % slot_count;
        try self.writeU64(io, slot_sequence_at + slot * 8, 0);
        self.file.writePositionalAll(io, pixels, header_bytes + slot * bytes) catch return error.IoFailed;
        try self.writeU64(io, slot_sequence_at + slot * 8, next);
        const publish_us: u32 = @intCast(std.math.clamp(@divFloor(started.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds(), 1000), 0, std.math.maxInt(u32)));
        var costs: [16]u8 = undefined;
        std.mem.writeInt(u32, costs[0..4], render_us, .little);
        std.mem.writeInt(u32, costs[4..8], publish_us, .little);
        std.mem.writeInt(u64, costs[8..16], stamp orelse now(io), .little);
        self.file.writePositionalAll(io, &costs, render_us_at) catch return error.IoFailed;
        try self.writeU64(io, sequence_at, next);
        self.sequence = next;
        return next;
    }

    fn writeU64(self: *Writer, io: std.Io, offset: u64, value: u64) Error!void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        self.file.writePositionalAll(io, &bytes, offset) catch return error.IoFailed;
    }
};

pub fn slotBytes(width: u32, height: u32) u32 {
    return width * 4 * height;
}

/// The editor's end: the last whole frame in the ring at `path` into
/// `pixels` (grown to fit), or null when there is none yet or every try met
/// a slot being rewritten. A frame no newer than `after` is not read again.
pub fn readLatest(io: std.Io, allocator: std.mem.Allocator, path: []const u8, after: u64, pixels: *std.ArrayList(u8)) (Error || error{OutOfMemory})!?Frame {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.IoFailed;
    defer file.close(io);
    var tries: u32 = 0;
    while (tries < 3) : (tries += 1) {
        var header: [header_bytes]u8 = undefined;
        const got = file.readPositionalAll(io, &header, 0) catch return error.IoFailed;
        if (got != header_bytes or !std.mem.eql(u8, header[0..8], magic)) return error.IoFailed;
        if (std.mem.readInt(u32, header[8..12], .little) != version) return error.IoFailed;
        const width = std.mem.readInt(u32, header[16..20], .little);
        const height = std.mem.readInt(u32, header[20..24], .little);
        if (width == 0 or height == 0 or width > max_width or height > max_height) return error.InvalidSize;
        const bytes = slotBytes(width, height);
        const sequence = std.mem.readInt(u64, header[sequence_at..][0..8], .little);
        if (sequence == 0 or sequence <= after) return null;
        const slot = sequence % slot_count;
        const held_at = slot_sequence_at + slot * 8;
        if (std.mem.readInt(u64, header[held_at..][0..8], .little) != sequence) continue;
        try pixels.resize(allocator, bytes);
        const read = file.readPositionalAll(io, pixels.items, header_bytes + slot * bytes) catch return error.IoFailed;
        if (read != bytes) return error.IoFailed;
        var check: [8]u8 = undefined;
        _ = file.readPositionalAll(io, &check, held_at) catch return error.IoFailed;
        if (std.mem.readInt(u64, &check, .little) != sequence) continue;
        return .{
            .sequence = sequence,
            .width = width,
            .height = height,
            .render_us = std.mem.readInt(u32, header[render_us_at..][0..4], .little),
            .publish_us = std.mem.readInt(u32, header[publish_us_at..][0..4], .little),
            .published_ns = std.mem.readInt(u64, header[published_at..][0..8], .little),
        };
    }
    return null;
}

/// The newest frame's sequence, from the header alone (0: none yet): what a
/// reader polls each frame before it copies any pixels. A ring made again
/// (its worker restarted, or a view asked for a new size) counts from 1 again,
/// so a reader asks "is it another frame", not "is it a larger number".
pub fn latestSequence(io: std.Io, path: []const u8) Error!u64 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.IoFailed;
    defer file.close(io);
    var header: [sequence_at + 8]u8 = undefined;
    const got = file.readPositionalAll(io, &header, 0) catch return error.IoFailed;
    if (got != header.len or !std.mem.eql(u8, header[0..8], magic)) return error.IoFailed;
    return std.mem.readInt(u64, header[sequence_at..][0..8], .little);
}

/// Where a lane's ring goes on this machine: `/dev/shm` when there is one
/// (memory), else `fallback_dir` (the editor's temp folder). Caller frees.
pub fn defaultPath(allocator: std.mem.Allocator, io: std.Io, fallback_dir: []const u8, lane: []const u8, pid: i64) error{OutOfMemory}![]u8 {
    const name = try std.fmt.allocPrint(allocator, "zigame-lane-{d}-{s}.ring", .{ pid, lane });
    defer allocator.free(name);
    const shm = "/dev/shm";
    const has_shm = builtin.os.tag == .linux and if (std.Io.Dir.accessAbsolute(io, shm, .{})) |_| true else |_| false;
    const folder = if (has_shm) shm else fallback_dir;
    return std.fs.path.join(allocator, &.{ folder, name });
}

test {
    _ = @import("picture_ring_tests.zig");
}
