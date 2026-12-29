//! **Where each system of each frame ran** — the timeline behind `zigame
//! bench --chrome-trace` and `zigame run --chrome-trace` (docs/TESTING.md →
//! "A timeline: the Chrome trace").
//!
//! `bench.SystemTimings` only ACCUMULATES: after 600 frames it knows physics
//! cost so many nanoseconds in total, not which frame spent them or what ran
//! beside it. A timeline needs every frame kept, so `FrameSpans` is a ring of
//! per-frame records that a host attaches to `SystemTimings.spans` when it
//! wants one, and nothing records anything when none is attached.
//!
//! **Allocation-free while recording.** The ring is allocated once, up front
//! (`init`, sized by the caller: the frame count of a bench, the seconds of a
//! headless run); `begin`/`record`/`end` only write into it. So a frame costs
//! the same allocations with a trace being taken as without — the counter is
//! the thing `bench --compare` gates on everywhere (docs/TESTING.md → "What is
//! counted"). Full, the ring overwrites its oldest frame and counts it in
//! `dropped`, so a long windowed run keeps its newest frames.
//!
//! **Spans come from the clock, not from sums.** Each system's span is the
//! stopwatch reading its lap STARTED at plus the lap's length, so the spans of
//! one frame are disjoint and in tick order by construction, and they sit
//! inside the frame's own span, which is measured by a second stopwatch started
//! before them and read after them (`ops.Session.tickSystems`).
const std = @import("std");
const bench = @import("bench.zig");

const System = bench.System;

/// How many systems a frame is split into (`bench.System`).
pub const system_count = @typeInfo(System).@"enum".field_names.len;

/// One system's slice of one frame, relative to the frame's start.
pub const Span = struct {
    /// Nanoseconds from the frame's start to the moment the system started.
    offset_ns: u64 = 0,
    /// How long it ran, in nanoseconds.
    duration_ns: u64 = 0,
    /// False for a system that did not run this frame — `render`, which runs
    /// outside the tick entirely, never does.
    ran: bool = false,
    /// When it ran among this frame's systems: 0 for the first recorded. Two
    /// systems too quick for the clock share an offset, and this is what still
    /// says which came first (`chrome_trace.write` lays them out by it).
    sequence: u8 = 0,

    /// Nanoseconds from the frame's start to the moment the system finished.
    pub fn endNs(self: Span) u64 {
        return self.offset_ns + self.duration_ns;
    }
};

/// One frame of the timeline.
pub const Frame = struct {
    /// The Session's frame number: frame 0 is the moment Play started, the
    /// same number every event and every `.replay` row carries.
    number: u64 = 0,
    /// Nanoseconds from the first frame this ring recorded to this one's start.
    start_ns: u64 = 0,
    /// The whole frame — the systems plus the loop around them.
    duration_ns: u64 = 0,
    /// Heap allocations the frame's systems made (`bench.CountingAllocator`).
    allocations: u64 = 0,
    /// A rendered bench's CPU work and GPU timestamps, separate from the
    /// wall-clock span (which includes the wait for the device).
    picture: ?Picture = null,
    /// Indexed by `bench.System`.
    systems: [system_count]Span = @splat(.{}),

    pub const Picture = struct {
        tick_ns: u64,
        render_ns: u64,
        encode_ns: u64,
        gpu_ns: ?u64,
        triangles: u64,
        mesh_bytes: u64,
        texture_bytes: u64,
    };

    pub fn span(self: *const Frame, system: System) Span {
        return self.systems[@backingInt(system)];
    }
};

/// A fixed-capacity ring of `Frame`s. Owned by whoever attached it; detach it
/// (`SystemTimings.spans = null`) before `deinit`.
pub const FrameSpans = struct {
    /// The storage, allocated once by `init`.
    frames: []Frame,
    /// Index of the oldest kept frame.
    head: usize = 0,
    /// Frames kept, at most `frames.len`.
    count: usize = 0,
    /// Frames overwritten because the ring was full, oldest first.
    dropped: u64 = 0,
    /// The clock reading the first recorded frame started at; every
    /// `start_ns` is measured from it.
    origin: ?i96 = null,
    /// The frame between `begin` and `end`.
    pending: Frame = .{},
    /// The clock reading `pending` started at.
    pending_started: i96 = 0,
    /// True between `begin` and `end`.
    open: bool = false,
    /// Systems recorded in `pending` so far: the next one's `sequence`.
    pending_recorded: u8 = 0,

    /// A ring that keeps the last `capacity` frames (at least one). The only
    /// allocation it ever makes.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) error{OutOfMemory}!FrameSpans {
        const frames = try allocator.alloc(Frame, @max(capacity, 1));
        return .{ .frames = frames };
    }

    pub fn deinit(self: *FrameSpans, allocator: std.mem.Allocator) void {
        allocator.free(self.frames);
        self.* = undefined;
    }

    /// Forget every frame, keep the storage. The next frame starts the
    /// timeline at 0 again.
    pub fn clear(self: *FrameSpans) void {
        self.* = .{ .frames = self.frames };
    }

    /// Open frame `number`, which started at clock reading `started`. A frame
    /// still open (a tick that never reached `end`) is discarded.
    pub fn begin(self: *FrameSpans, number: u64, started: i96) void {
        const origin = self.origin orelse started;
        self.origin = origin;
        self.pending = .{ .number = number, .start_ns = nonNegative(started - origin) };
        self.pending_started = started;
        self.pending_recorded = 0;
        self.open = true;
    }

    /// `system` ran from clock reading `started` for `duration_ns`. Outside
    /// `begin`/`end` it is ignored. A system recorded twice in one frame
    /// covers both runs.
    pub fn record(self: *FrameSpans, system: System, started: i96, duration_ns: u64) void {
        if (!self.open) return;
        const offset = nonNegative(started - self.pending_started);
        const slot = &self.pending.systems[@backingInt(system)];
        if (!slot.ran) {
            slot.* = .{ .offset_ns = offset, .duration_ns = duration_ns, .ran = true, .sequence = self.pending_recorded };
            self.pending_recorded +|= 1;
            return;
        }
        const finish = @max(slot.endNs(), offset + duration_ns);
        slot.offset_ns = @min(slot.offset_ns, offset);
        slot.duration_ns = finish - slot.offset_ns;
    }

    /// Close the open frame: it lasted `duration_ns` and its systems made
    /// `allocations` heap allocations. The frame is never shorter than the
    /// last system in it — a clock stepping backwards (`Stopwatch.lap` reads
    /// that as 0) must not turn a nested span into an overlapping one.
    pub fn end(self: *FrameSpans, duration_ns: u64, allocations: u64) void {
        if (!self.open) return;
        self.open = false;
        var frame = self.pending;
        var longest = duration_ns;
        for (frame.systems) |span| {
            if (span.ran) longest = @max(longest, span.endNs());
        }
        frame.duration_ns = longest;
        frame.allocations = allocations;
        self.push(frame);
    }

    fn push(self: *FrameSpans, frame: Frame) void {
        if (self.count < self.frames.len) {
            self.frames[(self.head + self.count) % self.frames.len] = frame;
            self.count += 1;
            return;
        }
        self.frames[self.head] = frame;
        self.head = (self.head + 1) % self.frames.len;
        self.dropped += 1;
    }

    /// The `index`-th kept frame, oldest first.
    pub fn get(self: *const FrameSpans, index: usize) *const Frame {
        std.debug.assert(index < self.count);
        return &self.frames[(self.head + index) % self.frames.len];
    }
};

fn nonNegative(nanoseconds: i96) u64 {
    if (nanoseconds <= 0) return 0;
    return @intCast(@min(nanoseconds, std.math.maxInt(u64)));
}

test {
    _ = @import("frame_spans_tests.zig");
}
