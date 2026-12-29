//! **The timeline as a Chrome trace** (docs/TESTING.md → "A timeline: the
//! Chrome trace"): the frames a `FrameSpans` ring kept, written in the Trace
//! Event Format's JSON object form, which Perfetto (ui.perfetto.dev) and
//! `chrome://tracing` open as they are.
//!
//! ```
//! {"traceEvents":[
//! {"name":"process_name","ph":"M","pid":1,"tid":1,"args":{"name":"My Game"}},
//! {"name":"thread_name","ph":"M","pid":1,"tid":1,"args":{"name":"simulation"}},
//! {"name":"frame","cat":"frame","ph":"X","ts":0.000,"dur":1.685,"pid":1,"tid":1,"args":{"frame":0,"allocations":373}},
//! {"name":"ui","cat":"system","ph":"X","ts":0.000,"dur":0.002,"pid":1,"tid":1,"args":{"frame":0}},
//! {"name":"physics","cat":"system","ph":"X","ts":0.002,"dur":0.022,"pid":1,"tid":1,"args":{"frame":0}},
//! …
//! ],"displayTimeUnit":"ms","otherData":{"generator":"zigame","frames":600,"dropped_frames":0}}
//! ```
//!
//! One complete (`"ph":"X"`) event per frame and one per system that ran in
//! it, all on one track, so a viewer draws each frame as a bar with its
//! systems nested under it. `ts` and `dur` are MICROSECONDS, as the format
//! requires, written from integer nanoseconds with exactly three decimals —
//! no float ever rounds a system's end past its frame's. `ts` 0 is the start of
//! the oldest frame kept. Events come frame by frame, the frame first and its
//! systems in the order the tick ran them (`Span.sequence`), each drawn at
//! least `min_span_ns` long so none is mistaken for a child of its neighbour.
//! `check` reads a trace back and holds it to all of that.
//!
//! The JSONL event trace (`--trace`) says WHAT happened; this says WHEN, and
//! how long it took.
const std = @import("std");
const bench = @import("bench.zig");
const frame_spans = @import("frame_spans.zig");

const FrameSpans = frame_spans.FrameSpans;
const System = bench.System;

/// Process and thread ids of the one track. Any constant works; a viewer
/// only groups by them.
pub const pid: u32 = 1;
pub const tid: u32 = 1;

/// How many frames `zigame run --chrome-trace` keeps when the run has no end
/// it knows of (a window, or `--headless` without `--seconds`): the newest
/// five minutes at 60 Hz, about 4 MB. A bench keeps exactly its frames.
pub const default_capacity: usize = 5 * 60 * 60;

/// The most any run keeps: the newest hour at 60 Hz, about 50 MB of ring.
pub const max_capacity: usize = 60 * 60 * 60;

/// The ring a run of `seconds` simulated seconds needs to keep every frame
/// (60 per second, plus the frame a partial step rounds up to), or
/// `default_capacity` when the run has no end it knows of — never more than
/// `max_capacity`. A longer run keeps its newest frames and the trace says how
/// many it dropped.
pub fn capacityFor(seconds: ?f64) usize {
    const known = seconds orelse return default_capacity;
    if (!std.math.isFinite(known) or known <= 0) return default_capacity;
    const frames = @ceil(known * 60) + 1;
    if (frames >= @as(f64, @floatFromInt(max_capacity))) return max_capacity;
    return @intFromFloat(frames);
}

pub const Options = struct {
    /// What Perfetto calls the process: the project's name.
    process_name: []const u8 = "zigame",
    /// What it calls the track the frames are on.
    thread_name: []const u8 = "simulation",
};

/// `nanoseconds` as microseconds with three decimals: `1234567` → `1234.567`.
const Microseconds = struct {
    nanoseconds: u64,

    pub fn format(self: Microseconds, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d:0>3}", .{ self.nanoseconds / 1000, self.nanoseconds % 1000 });
    }
};

fn micros(nanoseconds: u64) Microseconds {
    return .{ .nanoseconds = nanoseconds };
}

/// The shortest span a system is drawn as. The clock ticks in 100 ns on
/// Windows, so a system with nothing to do often laps 0 — and then starts
/// exactly where the next one does, and Perfetto (which sorts slices that
/// start together longest first) draws it INSIDE that one: 9 of 60 `scripts`
/// spans of a `zigame run` came out one level down, under `animation`. One
/// nanosecond is a hundredth of the clock's own resolution and keeps every
/// system a sibling under its frame. The ring keeps what the clock said.
pub const min_span_ns: u64 = 1;

/// One system as it is drawn.
const Placed = struct {
    system: System,
    sequence: u8,
    offset_ns: u64,
    duration_ns: u64,

    fn ranBefore(_: void, left: Placed, right: Placed) bool {
        return left.sequence < right.sequence;
    }
};

/// Lay out one frame's systems for drawing: in the order the tick ran them,
/// never shorter than `min_span_ns`, never starting before the one before
/// ended. Returns how many ran, and the frame's length grown to hold the last.
fn place(frame: *const frame_spans.Frame, placed: *[frame_spans.system_count]Placed) struct { count: usize, frame_ns: u64 } {
    var count: usize = 0;
    inline for (@typeInfo(System).@"enum".field_names) |name| {
        const system = @field(System, name);
        const span = frame.span(system);
        if (span.ran) {
            placed[count] = .{ .system = system, .sequence = span.sequence, .offset_ns = span.offset_ns, .duration_ns = span.duration_ns };
            count += 1;
        }
    }
    std.mem.sort(Placed, placed[0..count], {}, Placed.ranBefore);
    var cursor: u64 = 0;
    for (placed[0..count]) |*item| {
        item.offset_ns = @max(item.offset_ns, cursor);
        item.duration_ns = @max(item.duration_ns, min_span_ns);
        cursor = item.offset_ns + item.duration_ns;
    }
    return .{ .count = count, .frame_ns = @max(frame.duration_ns, cursor) };
}

/// Write the whole trace. Streams: nothing is built in memory first, so a
/// long run's timeline costs its file and not a copy of it.
pub fn write(writer: *std.Io.Writer, spans: *const FrameSpans, options: Options) std.Io.Writer.Error!void {
    const origin = if (spans.count > 0) spans.get(0).start_ns else 0;
    try writer.writeAll("{\"traceEvents\":[\n");
    try writer.print("{{\"name\":\"process_name\",\"ph\":\"M\",\"pid\":{d},\"tid\":{d},\"args\":{{\"name\":{f}}}}}", .{ pid, tid, std.json.fmt(options.process_name, .{}) });
    try writer.print(",\n{{\"name\":\"thread_name\",\"ph\":\"M\",\"pid\":{d},\"tid\":{d},\"args\":{{\"name\":{f}}}}}", .{ pid, tid, std.json.fmt(options.thread_name, .{}) });
    var placed: [frame_spans.system_count]Placed = undefined;
    // Where the last frame drawn ended: a frame the floor above lengthened by
    // a nanosecond must not start the next one inside it.
    var drawn_until: u64 = 0;
    for (0..spans.count) |index| {
        const frame = spans.get(index);
        const start = @max(frame.start_ns - origin, drawn_until);
        const layout = place(frame, &placed);
        drawn_until = start + layout.frame_ns;
        try writer.print(
            ",\n{{\"name\":\"frame\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":{f},\"dur\":{f},\"pid\":{d},\"tid\":{d},\"args\":{{\"frame\":{d},\"allocations\":{d}",
            .{ micros(start), micros(layout.frame_ns), pid, tid, frame.number, frame.allocations },
        );
        if (frame.picture) |picture| {
            try writer.print(",\"tick_ns\":{d},\"render_ns\":{d},\"encode_ns\":{d},\"triangles\":{d},\"mesh_bytes\":{d},\"texture_bytes\":{d}", .{ picture.tick_ns, picture.render_ns, picture.encode_ns, picture.triangles, picture.mesh_bytes, picture.texture_bytes });
            if (picture.gpu_ns) |ns| try writer.print(",\"gpu_ns\":{d}", .{ns});
        }
        try writer.writeAll("}}");
        for (placed[0..layout.count]) |item| {
            try writer.print(
                ",\n{{\"name\":\"{s}\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":{f},\"dur\":{f},\"pid\":{d},\"tid\":{d},\"args\":{{\"frame\":{d}}}}}",
                .{ item.system.name(), micros(start + item.offset_ns), micros(item.duration_ns), pid, tid, frame.number },
            );
        }
    }
    try writer.print(
        "\n],\"displayTimeUnit\":\"ms\",\"otherData\":{{\"generator\":\"zigame\",\"frames\":{d},\"dropped_frames\":{d}}}}}\n",
        .{ spans.count, spans.dropped },
    );
}

/// Write the trace to `path` (already resolved: `output_file.resolvePath`),
/// creating its directory.
pub fn writeFile(io: std.Io, path: []const u8, spans: *const FrameSpans, options: Options) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    var file = try cwd.createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var file_writer = file.writerStreaming(io, &buffer);
    try write(&file_writer.interface, spans, options);
    try file_writer.interface.flush();
}

// ─── Reading one back ────────────────────────────────────────────────────────

/// What `check` found in a trace.
pub const Summary = struct {
    /// Frame events.
    frames: usize = 0,
    /// System events, per `bench.System`.
    systems: [frame_spans.system_count]usize = @splat(0),
    /// `otherData.dropped_frames`.
    dropped: u64 = 0,
    /// A hash of every event's name, category, phase, ids and frame number —
    /// everything but the clock. Two traces of the same run have the same one.
    shape: u64 = 0,

    pub fn systemCount(self: *const Summary, system: System) usize {
        return self.systems[@backingInt(system)];
    }
};

pub const CheckError = error{
    OutOfMemory,
    /// Not JSON, or not the object form with a `traceEvents` array.
    NotATrace,
    /// An event without a field the format or this writer requires.
    MissingField,
    /// A system name `bench.System` does not have.
    UnknownSystem,
    /// A system event with no frame event before it for its frame.
    OrphanSpan,
    /// A system that starts before its frame or ends after it.
    SpanOutsideFrame,
    /// Two systems of one frame overlapping, or one system twice in a frame.
    SpansOverlap,
    /// A frame starting before the previous one ended.
    FramesOverlap,
    /// A system span of no length. Perfetto sorts slices that start together
    /// longest first, so a zero-length span is drawn INSIDE the system that
    /// starts where it does — one level too deep, under the wrong parent.
    EmptySpan,
};

/// Slack for comparing microseconds read back as floats: the writer's values
/// are exact to the nanosecond, a float of one is not.
const epsilon_us: f64 = 1e-6;

/// **Read a trace back and hold it to what `write` promises**: the object form,
/// complete events with `ts`/`dur` in microseconds, every system of a frame
/// inside that frame and none overlapping another, frames one after the
/// other. What the tests use on a real `bench` and `run`, and what can say no
/// (`chrome_trace_tests.zig` shows each error).
pub fn check(allocator: std.mem.Allocator, text: []const u8) CheckError!Summary {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotATrace,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotATrace;
    const events_value = parsed.value.object.get("traceEvents") orelse return error.NotATrace;
    if (events_value != .array) return error.NotATrace;

    var summary = Summary{};
    if (parsed.value.object.get("otherData")) |other| {
        if (other == .object) {
            if (other.object.get("dropped_frames")) |dropped| {
                if (dropped == .integer and dropped.integer >= 0) summary.dropped = @intCast(dropped.integer);
            }
        }
    }

    var hasher = std.hash.Wyhash.init(0);
    // The frame the system events that follow belong to.
    var frame_number: ?i64 = null;
    var frame_start: f64 = 0;
    var frame_end: f64 = 0;
    var previous_frame_end: f64 = -1;
    var seen: [frame_spans.system_count]bool = @splat(false);
    for (events_value.array.items) |event| {
        if (event != .object) return error.MissingField;
        const fields = event.object;
        const name = try stringField(fields, "name");
        const phase = try stringField(fields, "ph");
        const event_pid = try integerField(fields, "pid");
        const event_tid = try integerField(fields, "tid");
        hasher.update(name);
        hasher.update(phase);
        hasher.update(std.mem.asBytes(&event_pid));
        hasher.update(std.mem.asBytes(&event_tid));
        if (!std.mem.eql(u8, phase, "X")) continue;

        const category = try stringField(fields, "cat");
        hasher.update(category);
        const start = try numberField(fields, "ts");
        const duration = try numberField(fields, "dur");
        if (start < 0 or duration < 0) return error.MissingField;
        const args = fields.get("args") orelse return error.MissingField;
        if (args != .object) return error.MissingField;
        const number = try integerField(args.object, "frame");
        hasher.update(std.mem.asBytes(&number));

        if (std.mem.eql(u8, category, "frame")) {
            if (start + epsilon_us < previous_frame_end) return error.FramesOverlap;
            frame_number = number;
            frame_start = start;
            frame_end = start + duration;
            previous_frame_end = frame_end;
            seen = @splat(false);
            summary.frames += 1;
            continue;
        }
        const system = System.parse(name) orelse return error.UnknownSystem;
        if (!(duration > 0)) return error.EmptySpan;
        if (frame_number == null or frame_number.? != number) return error.OrphanSpan;
        if (start + epsilon_us < frame_start or start + duration > frame_end + epsilon_us) return error.SpanOutsideFrame;
        if (seen[@backingInt(system)]) return error.SpansOverlap;
        seen[@backingInt(system)] = true;
        summary.systems[@backingInt(system)] += 1;
    }
    try checkDisjoint(events_value.array.items);
    summary.shape = hasher.final();
    return summary;
}

/// Within each frame, the systems sorted by start never overlap. A second pass
/// so the first can stay in file order.
fn checkDisjoint(events: []const std.json.Value) CheckError!void {
    const Interval = struct { start: f64, end: f64 };
    var intervals: [frame_spans.system_count]Interval = undefined;
    var count: usize = 0;
    var index: usize = 0;
    while (index <= events.len) : (index += 1) {
        const at_frame = index == events.len or isFrameEvent(events[index]);
        if (at_frame) {
            const found = intervals[0..count];
            std.mem.sort(Interval, found, {}, struct {
                fn lessThan(_: void, left: Interval, right: Interval) bool {
                    return left.start < right.start;
                }
            }.lessThan);
            for (found[0..found.len -| 1], found[@min(1, found.len)..]) |earlier, later| {
                if (later.start + epsilon_us < earlier.end) return error.SpansOverlap;
            }
            count = 0;
            continue;
        }
        const fields = events[index].object;
        const phase = fields.get("ph") orelse continue;
        if (phase != .string or !std.mem.eql(u8, phase.string, "X")) continue;
        if (count == intervals.len) return error.SpansOverlap;
        const start = try numberField(fields, "ts");
        intervals[count] = .{ .start = start, .end = start + try numberField(fields, "dur") };
        count += 1;
    }
}

fn isFrameEvent(event: std.json.Value) bool {
    if (event != .object) return false;
    const category = event.object.get("cat") orelse return false;
    return category == .string and std.mem.eql(u8, category.string, "frame");
}

fn stringField(fields: std.json.ObjectMap, key: []const u8) CheckError![]const u8 {
    const value = fields.get(key) orelse return error.MissingField;
    if (value != .string) return error.MissingField;
    return value.string;
}

fn integerField(fields: std.json.ObjectMap, key: []const u8) CheckError!i64 {
    const value = fields.get(key) orelse return error.MissingField;
    if (value != .integer) return error.MissingField;
    return value.integer;
}

fn numberField(fields: std.json.ObjectMap, key: []const u8) CheckError!f64 {
    const value = fields.get(key) orelse return error.MissingField;
    return switch (value) {
        .float => |number| if (std.math.isFinite(number)) number else error.MissingField,
        .integer => |number| @floatFromInt(number),
        // `std.json` keeps a number it will not round as its text.
        .number_string => |digits| std.fmt.parseFloat(f64, digits) catch error.MissingField,
        else => error.MissingField,
    };
}

test {
    _ = @import("chrome_trace_tests.zig");
}
