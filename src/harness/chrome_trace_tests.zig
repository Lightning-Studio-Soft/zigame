//! The Chrome trace writer and the reader that holds it to its promises.
const std = @import("std");
const chrome_trace = @import("chrome_trace.zig");
const frame_spans = @import("frame_spans.zig");

const FrameSpans = frame_spans.FrameSpans;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Two frames with known clock readings: 1 µs frames, 1 ms apart, their
/// systems at odd nanosecond offsets so a rounding slip would show.
fn twoFrames() !FrameSpans {
    var ring = try FrameSpans.init(allocator, 8);
    errdefer ring.deinit(allocator);
    ring.begin(0, 5_000_000);
    ring.record(.ui, 5_000_010, 7);
    ring.record(.physics, 5_000_017, 400);
    ring.record(.scripts, 5_000_417, 333);
    ring.end(1_000, 12);
    ring.begin(1, 6_000_000);
    ring.record(.ui, 6_000_001, 2);
    ring.record(.physics, 6_000_003, 500);
    ring.end(999, 0);
    return ring;
}

fn render(ring: *const FrameSpans, options: chrome_trace.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try chrome_trace.write(&out.writer, ring, options);
    return out.toOwnedSlice();
}

test "a rendered bench trace keeps per-frame CPU, GPU and geometry readings" {
    var ring = try twoFrames();
    defer ring.deinit(allocator);
    ring.frames[0].picture = .{ .tick_ns = 99, .render_ns = 410, .encode_ns = 122, .gpu_ns = 400, .triangles = 2000, .mesh_bytes = 12345, .texture_bytes = 789 };
    const bytes = try render(&ring, .{});
    defer allocator.free(bytes);
    const summary = try chrome_trace.check(allocator, bytes);
    try expectEqual(2, summary.frames);
    try expect(std.mem.indexOf(u8, bytes, "\"encode_ns\":122") != null);
    try expect(std.mem.indexOf(u8, bytes, "\"gpu_ns\":400") != null);
}

test "a timeline is the Trace Event Format: complete events in microseconds, systems under their frame" {
    var ring = try twoFrames();
    defer ring.deinit(allocator);
    const text = try render(&ring, .{ .process_name = "Moon \"Base\"" });
    defer allocator.free(text);

    // It is JSON, in the object form a viewer opens.
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("ms", root.get("displayTimeUnit").?.string);
    const events = root.get("traceEvents").?.array.items;
    // Two metadata rows, then a frame and its systems, twice.
    try expectEqual(@as(usize, 2 + (1 + 3) + (1 + 2)), events.len);
    try std.testing.expectEqualStrings("process_name", events[0].object.get("name").?.string);
    // The project's name survives quotes (it is JSON-escaped, not pasted).
    try std.testing.expectEqualStrings("Moon \"Base\"", events[0].object.get("args").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("thread_name", events[1].object.get("name").?.string);
    const frame = events[2].object;
    try std.testing.expectEqualStrings("frame", frame.get("name").?.string);
    try std.testing.expectEqualStrings("X", frame.get("ph").?.string);
    try expectEqual(@as(i64, 12), frame.get("args").?.object.get("allocations").?.integer);

    // Microseconds with exactly three decimals, from integer nanoseconds: the
    // first frame starts the timeline at 0, the second 1000 µs later, and a
    // system 17 ns into the frame is at 0.017.
    try expect(std.mem.indexOf(u8, text, "\"name\":\"frame\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":0.000,\"dur\":1.000,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"physics\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.017,\"dur\":0.400,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"frame\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":1000.000,\"dur\":0.999,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"physics\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":1000.003,\"dur\":0.500,") != null);

    // …and the reader agrees with all of it.
    const summary = try chrome_trace.check(allocator, text);
    try expectEqual(@as(usize, 2), summary.frames);
    try expectEqual(@as(usize, 2), summary.systemCount(.ui));
    try expectEqual(@as(usize, 2), summary.systemCount(.physics));
    try expectEqual(@as(usize, 1), summary.systemCount(.scripts));
    try expectEqual(@as(usize, 0), summary.systemCount(.render));
    try expectEqual(@as(u64, 0), summary.dropped);
}

test "an empty timeline is still a trace a viewer opens" {
    var ring = try FrameSpans.init(allocator, 1);
    defer ring.deinit(allocator);
    const text = try render(&ring, .{});
    defer allocator.free(text);
    const summary = try chrome_trace.check(allocator, text);
    try expectEqual(@as(usize, 0), summary.frames);
}

test "a wrapped ring says how many frames it dropped, and starts its timeline at the oldest kept" {
    var ring = try FrameSpans.init(allocator, 2);
    defer ring.deinit(allocator);
    for (0..5) |number| {
        ring.begin(number, @intCast(number * 10_000));
        ring.record(.scripts, @intCast(number * 10_000 + 100), 1_000);
        ring.end(2_000, 0);
    }
    const text = try render(&ring, .{});
    defer allocator.free(text);
    const summary = try chrome_trace.check(allocator, text);
    try expectEqual(@as(usize, 2), summary.frames);
    try expectEqual(@as(u64, 3), summary.dropped);
    try expect(std.mem.indexOf(u8, text, "\"ts\":0.000,\"dur\":2.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":3,") != null);
}

test "the same run twice has the same shape; a different run does not" {
    var first = try twoFrames();
    defer first.deinit(allocator);
    var again = try twoFrames();
    defer again.deinit(allocator);
    // The same frames and systems at different clock readings: the shape
    // ignores the clock.
    for (again.frames[0..again.count]) |*frame| {
        frame.start_ns += 77;
        frame.duration_ns += 3;
    }
    const first_text = try render(&first, .{});
    defer allocator.free(first_text);
    const again_text = try render(&again, .{});
    defer allocator.free(again_text);
    try expect(!std.mem.eql(u8, first_text, again_text));
    try expectEqual((try chrome_trace.check(allocator, first_text)).shape, (try chrome_trace.check(allocator, again_text)).shape);

    // One system fewer in one frame is a different shape.
    again.frames[1].systems[@backingInt(@as(@import("bench.zig").System, .ui))].ran = false;
    const fewer = try render(&again, .{});
    defer allocator.free(fewer);
    try expect((try chrome_trace.check(allocator, first_text)).shape != (try chrome_trace.check(allocator, fewer)).shape);
}

// ─── The reader can say no ───────────────────────────────────────────────────

fn wrap(comptime events: []const u8) []const u8 {
    return "{\"traceEvents\":[" ++ events ++ "]}";
}

const frame_0 = "{\"name\":\"frame\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":0.000,\"dur\":10.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}";

test "the reader refuses what a viewer would draw wrong" {
    try std.testing.expectError(error.NotATrace, chrome_trace.check(allocator, "[1,2]"));
    try std.testing.expectError(error.NotATrace, chrome_trace.check(allocator, "{\"events\":[]}"));
    try std.testing.expectError(error.MissingField, chrome_trace.check(allocator, wrap("{\"name\":\"frame\",\"ph\":\"X\"}")));
    // A system that pokes out of the end of its frame.
    try std.testing.expectError(error.SpanOutsideFrame, chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"physics\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":9.000,\"dur\":2.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}")));
    // Two systems of one frame on top of each other — what physics timing the
    // UI's slice as well used to draw.
    try std.testing.expectError(error.SpansOverlap, chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"physics\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.000,\"dur\":5.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}" ++
        ",{\"name\":\"ui\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":1.000,\"dur\":1.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}")));
    // A system of a frame that has no frame event.
    try std.testing.expectError(error.OrphanSpan, chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"ui\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":1.000,\"dur\":1.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":7}}")));
    try std.testing.expectError(error.UnknownSystem, chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"telepathy\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":1.000,\"dur\":1.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}")));
    // A system of no length, which a viewer nests under its neighbour.
    try std.testing.expectError(error.EmptySpan, chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"scripts\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":1.000,\"dur\":0.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}")));
    // A frame that starts before the last one finished.
    try std.testing.expectError(error.FramesOverlap, chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"frame\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":5.000,\"dur\":10.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":1}}")));
    // …and the well-formed version of the same frame passes.
    const fine = try chrome_trace.check(allocator, wrap(frame_0 ++
        ",{\"name\":\"ui\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.000,\"dur\":1.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}" ++
        ",{\"name\":\"physics\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":1.000,\"dur\":5.000,\"pid\":1,\"tid\":1,\"args\":{\"frame\":0}}"));
    try expectEqual(@as(usize, 1), fine.frames);
}

test "a trace written to a file reads back the same" {
    var ring = try twoFrames();
    defer ring.deinit(allocator);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..length], "perf", "bench.json" });
    defer allocator.free(path);

    // The directory does not exist yet; writing makes it.
    try chrome_trace.writeFile(std.testing.io, path, &ring, .{ .process_name = "proj" });
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1024 * 1024));
    defer allocator.free(text);
    const in_memory = try render(&ring, .{ .process_name = "proj" });
    defer allocator.free(in_memory);
    try std.testing.expectEqualStrings(in_memory, text);
}

test "a run keeps every frame of the seconds it was told, and the newest minutes of one it was not" {
    try expectEqual(@as(usize, 121), chrome_trace.capacityFor(2));
    try expectEqual(@as(usize, 32), chrome_trace.capacityFor(0.51));
    try expectEqual(chrome_trace.default_capacity, chrome_trace.capacityFor(null));
    try expectEqual(chrome_trace.default_capacity, chrome_trace.capacityFor(-1));
    try expectEqual(chrome_trace.default_capacity, chrome_trace.capacityFor(std.math.nan(f64)));
    // Ten hours of play is not ten hours of ring.
    try expectEqual(chrome_trace.max_capacity, chrome_trace.capacityFor(36_000));
}

test "a system too quick for the clock is drawn one nanosecond long, after the one before it" {
    // The clock ticks in 100 ns on Windows, so a system that has nothing to do
    // (particles with no emitters, scripts with no instance) often laps 0 —
    // and starts exactly where the next one does. Perfetto put 9 of 60 such
    // `scripts` spans of a `zigame run` one level down, under `animation`.
    var ring = try FrameSpans.init(allocator, 1);
    defer ring.deinit(allocator);
    ring.begin(0, 0);
    ring.record(.ui, 0, 0);
    ring.record(.physics, 0, 40);
    ring.record(.scripts, 100, 0);
    ring.record(.animation, 100, 50);
    ring.record(.audio, 150, 0);
    ring.end(150, 0);
    const text = try render(&ring, .{});
    defer allocator.free(text);

    // In the order the tick ran them, each at least 1 ns and none before the
    // end of the one before; the frame grows to hold the last.
    try expect(std.mem.indexOf(u8, text, "\"name\":\"frame\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":0.000,\"dur\":0.152,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"ui\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.000,\"dur\":0.001,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"physics\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.001,\"dur\":0.040,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"scripts\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.100,\"dur\":0.001,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"animation\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.101,\"dur\":0.050,") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"audio\",\"cat\":\"system\",\"ph\":\"X\",\"ts\":0.151,\"dur\":0.001,") != null);
    // ui ran first, so it is written first, whatever `bench.System` says.
    try expect(std.mem.indexOf(u8, text, "\"name\":\"ui\"").? < std.mem.indexOf(u8, text, "\"name\":\"physics\"").?);
    _ = try chrome_trace.check(allocator, text);
    // The ring itself keeps what the clock said.
    try expectEqual(@as(u64, 0), ring.get(0).span(.scripts).duration_ns);
}

test "a frame the floor lengthened does not start the next one inside it" {
    // Two frames the clock read as back to back, the first all zero-length
    // laps: drawn, the first is 2 ns long, so the second starts at 0.002.
    var ring = try FrameSpans.init(allocator, 2);
    defer ring.deinit(allocator);
    ring.begin(0, 1_000);
    ring.record(.ui, 1_000, 0);
    ring.record(.physics, 1_000, 0);
    ring.end(0, 0);
    ring.begin(1, 1_000);
    ring.record(.ui, 1_000, 300);
    ring.end(300, 0);
    const text = try render(&ring, .{});
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"ts\":0.002,\"dur\":0.300,\"pid\":1,\"tid\":1,\"args\":{\"frame\":1,") != null);
    const summary = try chrome_trace.check(allocator, text);
    try expectEqual(@as(usize, 2), summary.frames);
}
