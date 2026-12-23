//! The perf monitor: the budget line, the sustained window, the latch and the
//! attribution, on hand-made samples (no clock, no world).
const std = @import("std");
const perf = @import("perf.zig");

const Monitor = perf.Monitor;
const Sample = perf.Sample;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const ms: u64 = 1_000_000;

/// A frame whose tick took `tick` ms, all of it in `system`, with `script` as
/// the slowest script when given.
fn frame(number: u64, tick: u64, system: perf.System, script: ?perf.Entity) Sample {
    var sample = Sample{ .frame = number, .tick_ns = tick * ms };
    sample.systems[@backingInt(system)] = tick * ms;
    if (script) |entity| {
        sample.script_entity = entity;
        sample.script_ns = tick * ms;
    }
    return sample;
}

/// Feed `frames` samples and count the verdicts.
fn run(monitor: *Monitor, first: u64, frames: u64, tick: u64, system: perf.System) u32 {
    var verdicts: u32 = 0;
    for (first..first + frames) |number| {
        if (monitor.observe(frame(number, tick, system, null)) != null) verdicts += 1;
    }
    return verdicts;
}

test "a steady scene under the budget never warns" {
    var monitor = Monitor{};
    try expectEqual(@as(u32, 0), run(&monitor, 0, 600, 4, .scripts));
    try expectEqual(@as(u32, 0), monitor.overInWindow());
    try expectEqual(perf.history_capacity, monitor.len);
}

test "a single hitch is not a warning, and neither is a burst of slow frames" {
    var monitor = Monitor{};
    try expectEqual(@as(u32, 0), run(&monitor, 0, 100, 4, .scripts));
    // One 80 ms stall: a scene load, a breakpoint, the OS.
    try expect(monitor.observe(frame(100, 80, .physics, null)) == null);
    try expectEqual(@as(u32, 1), monitor.overInWindow());
    try expectEqual(@as(u32, 0), run(&monitor, 101, 100, 4, .scripts));
    // Thirty slow frames in a row is half a second of stutter: still under
    // the three quarters of a window the rule asks for.
    try expectEqual(@as(u32, 0), run(&monitor, 201, 30, 20, .scripts));
    try expectEqual(@as(u32, 0), run(&monitor, 231, 100, 4, .scripts));
}

test "frames that are over the budget only because of other programs never warn" {
    var monitor = Monitor{};
    var slow = frame(0, 40, .scripts, 7);
    slow.others_ns = 25 * ms;
    for (0..200) |_| try expect(monitor.observe(slow) == null);
    // They were over it all the same, and the panel's line says so.
    try expectEqual(@as(u32, perf.window_frames), monitor.overInWindow());
    // The game's own part of it is too much now.
    slow.others_ns = 20 * ms;
    var verdicts: u32 = 0;
    for (0..200) |_| {
        const verdict = monitor.observe(slow) orelse continue;
        verdicts += 1;
        try expectEqual(perf.warn_frames, verdict.over);
        try expectEqual(@as(?perf.Entity, 7), verdict.script_entity);
    }
    try expectEqual(@as(u32, 1), verdicts);
}

test "a sustained breach warns once, on the frame the window crosses three quarters" {
    var monitor = Monitor{};
    try expectEqual(@as(u32, 0), run(&monitor, 0, 60, 4, .scripts));
    var fired_at: ?u64 = null;
    var verdicts: u32 = 0;
    for (60..660) |number| {
        if (monitor.observe(frame(number, 25, .scripts, null))) |verdict| {
            verdicts += 1;
            fired_at = verdict.frame;
            try expectEqual(perf.System.scripts, verdict.system);
            try expectEqual(perf.warn_frames, verdict.over);
            try expectEqual(@as(u32, perf.window_frames), verdict.window);
            try std.testing.expectApproxEqAbs(@as(f64, 25), verdict.frame_ms, 1e-9);
            try std.testing.expectApproxEqAbs(@as(f64, 25), verdict.system_ms, 1e-9);
            try std.testing.expectApproxEqAbs(perf.default_budget_ms, verdict.budget_ms, 1e-9);
        }
    }
    // Ten seconds of a slow game is ONE warning.
    try expectEqual(@as(u32, 1), verdicts);
    // The 45th slow frame: frame 60 is the first.
    try expectEqual(@as(?u64, 60 + perf.warn_frames - 1), fired_at);
}

test "the latch re-arms only once the window has recovered" {
    var monitor = Monitor{};
    try expectEqual(@as(u32, 1), run(&monitor, 0, 120, 25, .scripts));
    // Recovering part way (the window still two-thirds slow) keeps it latched…
    try expectEqual(@as(u32, 0), run(&monitor, 120, 20, 4, .scripts));
    try expectEqual(@as(u32, 0), run(&monitor, 140, 20, 25, .scripts));
    try expect(monitor.latched);
    // …a real recovery re-arms it, and the next breach is a new warning.
    try expectEqual(@as(u32, 0), run(&monitor, 160, 60, 4, .scripts));
    try expect(!monitor.latched);
    try expectEqual(@as(u32, 1), run(&monitor, 220, 60, 30, .physics));
}

test "the named system is the one with the most time in the slow frames" {
    var monitor = Monitor{};
    for (0..60) |number| {
        var sample = Sample{ .frame = number, .tick_ns = 20 * ms };
        sample.systems[@backingInt(perf.System.physics)] = 12 * ms;
        sample.systems[@backingInt(perf.System.scripts)] = 6 * ms;
        if (monitor.observe(sample)) |verdict| {
            try expectEqual(perf.System.physics, verdict.system);
            try std.testing.expectApproxEqAbs(@as(f64, 12), verdict.system_ms, 1e-9);
            return;
        }
    }
    return error.NeverWarned;
}

test "the render billed to a frame counts against the budget" {
    var monitor = Monitor{};
    for (0..60) |number| {
        var sample = Sample{ .frame = number, .tick_ns = 3 * ms };
        sample.systems[@backingInt(perf.System.render)] = 15 * ms;
        if (monitor.observe(sample)) |verdict| {
            try expectEqual(perf.System.render, verdict.system);
            try std.testing.expectApproxEqAbs(@as(f64, 18), verdict.frame_ms, 1e-9);
            return;
        }
    }
    return error.NeverWarned;
}

test "the script named is the one that cost the most across the slow frames, not the last one" {
    var monitor = Monitor{};
    // Entity 7 is the slowest on most frames; entity 9 is slower on a few —
    // including the frame the warning fires on (the 45th, frame 44), and it
    // is the LAST one met, so neither "the newest frame's" nor "the last seen"
    // is the answer.
    for (0..60) |number| {
        const nine = number % 10 == 4;
        var sample = Sample{ .frame = number, .tick_ns = 22 * ms };
        sample.systems[@backingInt(perf.System.scripts)] = 20 * ms;
        sample.script_entity = if (nine) 9 else 7;
        sample.script_ns = if (nine) 19 * ms else 15 * ms;
        if (monitor.observe(sample)) |verdict| {
            try expectEqual(@as(?perf.Entity, 7), verdict.script_entity);
            try expect(verdict.script_ms > 10);
            return;
        }
    }
    return error.NeverWarned;
}

test "reset forgets the frames and the latch but keeps the budget and the numbering" {
    var monitor = Monitor{ .budget_ms = 33.3 };
    try expectEqual(@as(u32, 1), run(&monitor, 0, 60, 40, .scripts));
    const verdict = perf.Verdict{ .system = .scripts, .over = 45, .window = 60, .frame_ms = 40, .system_ms = 40, .budget_ms = 33.3 };
    _ = monitor.record(.{ .verdict = verdict });
    monitor.reset();
    try expectEqual(@as(usize, 0), monitor.len);
    try expect(!monitor.latched);
    try expectEqual(@as(usize, 0), monitor.warningList().len);
    try std.testing.expectApproxEqAbs(@as(f64, 33.3), monitor.budget_ms, 1e-9);
    try expectEqual(@as(u64, 2), monitor.record(.{ .verdict = verdict }).seq);
}

test "the warning list keeps the newest, numbered in order" {
    var monitor = Monitor{};
    const verdict = perf.Verdict{ .system = .render, .over = 50, .window = 60, .frame_ms = 30, .system_ms = 20, .budget_ms = 16.6 };
    for (0..perf.max_warnings + 3) |_| _ = monitor.record(.{ .verdict = verdict });
    const list = monitor.warningList();
    try expectEqual(perf.max_warnings, list.len);
    try expectEqual(@as(u64, 4), list[0].seq);
    try expectEqual(@as(u64, perf.max_warnings + 3), list[list.len - 1].seq);
}

test "a disabled monitor keeps no frames and raises nothing" {
    var monitor = Monitor{ .enabled = false };
    try expectEqual(@as(u32, 0), run(&monitor, 0, 120, 40, .scripts));
    try expectEqual(@as(usize, 0), monitor.len);
}

test "a warning reads as one sentence and names its offender" {
    var warning = perf.Warning{ .verdict = .{ .system = .scripts, .over = 60, .window = 60, .frame_ms = 21.34, .system_ms = 20.9, .budget_ms = 16.6 } };
    warning.setName("Tower");
    warning.setDetail("scripts/slow.lua");
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try perf.writeHeadline(&writer, &warning);
    try std.testing.expectEqualStrings("scripts went over the 16.6 ms budget on 60 of the last 60 frames (21.3 ms a frame, scripts 20.9 ms)", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    try perf.writeOffender(&writer, &warning);
    try std.testing.expectEqualStrings("Tower · scripts/slow.lua", writer.buffered());
    // A name longer than the field is cut on a character, never mid-sequence.
    var long: [80]u8 = undefined;
    for (0..40) |index| @memcpy(long[index * 2 ..][0..2], "é");
    warning.setName(&long);
    try expect(std.unicode.utf8ValidateSlice(warning.name()));
    try expect(warning.name().len <= perf.max_name_bytes);
}

// ─── The memory budget (Phase 18) ───────────────────────────────────────────

const mb: u64 = 1024 * 1024;

/// A frame under the frame budget holding `textures` MB of textures and one MB
/// of everything else.
fn memoryFrame(number: u64, textures: u64) Sample {
    var sample = frame(number, 4, .scripts, null);
    sample.memory.set(.gpu_textures, textures * mb);
    sample.memory.set(.ecs, mb);
    return sample;
}

test "a sustained breach of the memory budget warns once, naming the biggest category" {
    var monitor = Monitor{ .memory_budget_bytes = 100 * mb };
    var verdicts: u32 = 0;
    // Under the line for a second: nothing.
    for (0..60) |number| {
        try expect(monitor.observe(memoryFrame(number, 80)) == null);
        try expect(monitor.observeMemory() == null);
    }
    // A level that sits over it: ONE warning, on the 45th frame over.
    var fired_at: ?u64 = null;
    for (60..600) |number| {
        try expect(monitor.observe(memoryFrame(number, 150)) == null);
        if (monitor.observeMemory()) |verdict| {
            verdicts += 1;
            fired_at = verdict.frame;
            try expectEqual(perf.Verdict.Kind.memory, verdict.kind);
            try expectEqual(perf.MemoryCategory.gpu_textures, verdict.memory_category);
            try expectEqual(151 * mb, verdict.memory.total());
            try expectEqual(100 * mb, verdict.memory_budget_bytes);
            try std.testing.expectEqualStrings("memory", verdict.subject());
        }
    }
    try expectEqual(@as(u32, 1), verdicts);
    try expectEqual(@as(?u64, 60 + perf.warn_frames - 1), fired_at);

    // The warning in one sentence, the same words everywhere it is read: a
    // fresh monitor over the line from its first frame fires on its 45th.
    var fresh = Monitor{ .memory_budget_bytes = 100 * mb };
    var found: ?perf.Verdict = null;
    for (0..60) |number| {
        _ = fresh.observe(memoryFrame(number, 150));
        if (fresh.observeMemory()) |verdict| found = verdict;
    }
    var warning = perf.Warning{ .verdict = found orelse return error.NoMemoryWarning };
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try perf.writeHeadline(&writer, &warning);
    try std.testing.expectEqualStrings("memory went over the 100.0 MB budget on 45 of the last 45 frames (151.0 MB, GPU textures 150.0 MB)", writer.buffered());
}

test "no memory budget holds memory to nothing, and a spike is not a warning" {
    var unlimited = Monitor{};
    for (0..300) |number| {
        _ = unlimited.observe(memoryFrame(number, 4096));
        try expect(unlimited.observeMemory() == null);
    }
    var spiky = Monitor{ .memory_budget_bytes = 100 * mb };
    for (0..600) |number| {
        // Thirty frames of a streaming spike every two seconds.
        const textures: u64 = if (number % 120 < 30) 150 else 50;
        _ = spiky.observe(memoryFrame(number, textures));
        try expect(spiky.observeMemory() == null);
    }
}

test "the frame and memory budgets latch apart: slow and big warns once about each" {
    var monitor = Monitor{ .memory_budget_bytes = 100 * mb };
    var frame_verdicts: u32 = 0;
    var memory_verdicts: u32 = 0;
    for (0..300) |number| {
        var sample = frame(number, 25, .physics, null);
        sample.memory.set(.lua, 200 * mb);
        if (monitor.observe(sample) != null) frame_verdicts += 1;
        if (monitor.observeMemory()) |verdict| {
            memory_verdicts += 1;
            try expectEqual(perf.MemoryCategory.lua, verdict.memory_category);
        }
    }
    try expectEqual(@as(u32, 1), frame_verdicts);
    try expectEqual(@as(u32, 1), memory_verdicts);
    // A reset (Stop, a scene load) keeps the memory budget, like the frame one.
    monitor.reset();
    try expectEqual(100 * mb, monitor.memory_budget_bytes);
    try expect(!monitor.memory_latched);
}

test "memory usage totals its categories and names the largest" {
    var usage = perf.MemoryUsage{};
    try expectEqual(@as(u64, 0), usage.total());
    usage.set(.meshes, 3);
    usage.set(.audio, 9);
    usage.set(.ecs, 2);
    try expectEqual(@as(u64, 14), usage.total());
    try expectEqual(perf.MemoryCategory.audio, usage.largest());
    try std.testing.expectEqualStrings("GPU textures", perf.MemoryCategory.gpu_textures.label());
    try expectEqual(@as(u64, 512 * mb), perf.mbToBytes(512));
    try expectEqual(@as(u64, 0), perf.mbToBytes(0));
}
