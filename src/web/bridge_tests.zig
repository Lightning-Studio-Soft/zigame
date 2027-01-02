//! **What the engine asks of WebGPU, a browser's page has.** In a page every `wgpu…` call is a function of
//! `web/zigame-webgpu.js`, and one that isn't there throws where it is called: a game with bounced light stopped at
//! its first picture, for one form of a dispatch that nothing had used before (docs/WEB.md -> "The WebGPU bridge").
//!
//! Both are read as text, so this fails on any machine, with no browser and no Node. `node tools/web/check.mjs`
//! holds the bridge against the module that is made, with what dvui's own backend calls.
const std = @import("std");
const builtin = @import("builtin");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const bridge_path = "web/zigame-webgpu.js";
/// Every file of the engine is a good deal smaller.
const most_bytes: std.Io.Limit = .limited(4 << 20);

/// What a browser's build never calls, and why. The wasm has no such call: `builtin.cpu.arch` leaves it out.
const native_only = [_]struct { name: []const u8, why: []const u8 }{
    .{ .name = "wgpuCommandEncoderResolveQuerySet", .why = "the graphics card's clock is read natively alone (gpu/passes.zig)" },
    .{ .name = "wgpuCommandEncoderWriteTimestamp", .why = "the same clock" },
    .{ .name = "wgpuDeviceCreateQuerySet", .why = "the same clock, and its counters" },
    .{ .name = "wgpuQuerySetRelease", .why = "the same clock, and its counters" },
    .{ .name = "wgpuQueueGetTimestampPeriod", .why = "the same clock" },
    .{ .name = "wgpuRenderPassEncoderBeginPipelineStatisticsQuery", .why = "wgpu-native's own counters, which no browser has" },
    .{ .name = "wgpuRenderPassEncoderEndPipelineStatisticsQuery", .why = "the same counters" },
    .{ .name = "wgpuQueueSubmitForIndex", .why = "wgpu-native's own form of a submission, to wait for it (gpu/submit.zig)" },
};

const Names = std.StringArrayHashMapUnmanaged([]const u8);

/// The functions of `source` after each `wgpu.`, with the file that calls one first. Both are copies that `names` keeps.
fn addCalls(names: *Names, source: []const u8, path: []const u8) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = raw[0 .. std.mem.indexOf(u8, raw, "//") orelse raw.len];
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, "wgpu.wgpu")) |at| {
            const name = nameAt(line[at + "wgpu.".len ..]);
            from = at + "wgpu.".len + name.len;
            if (at > 0 and isOfAName(line[at - 1])) continue;
            if (name.len == "wgpu".len or !std.ascii.isUpper(name["wgpu".len]) or names.contains(name)) continue;
            const kept = try allocator.dupe(u8, name);
            errdefer allocator.free(kept);
            const where = try allocator.dupe(u8, path);
            errdefer allocator.free(where);
            try names.put(allocator, kept, where);
        }
    }
}

/// The functions that the bridge has: a line of its table begins with the name, and `(` or `:` comes after it.
fn addMade(names: *Names, source: []const u8) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "wgpu")) continue;
        const name = nameAt(line);
        const after = line[name.len..];
        const is_method = std.mem.startsWith(u8, after, "(") and std.mem.indexOf(u8, after, ") {") != null;
        if (!is_method and !std.mem.startsWith(u8, after, ": ")) continue;
        if (names.contains(name)) continue;
        const kept = try allocator.dupe(u8, name);
        errdefer allocator.free(kept);
        try names.put(allocator, kept, "");
    }
}

fn free(names: *Names) void {
    for (names.keys(), names.values()) |name, where| {
        allocator.free(name);
        allocator.free(where);
    }
    names.deinit(allocator);
}

fn nameAt(text: []const u8) []const u8 {
    for (text, 0..) |byte, at| if (!isOfAName(byte)) return text[0..at];
    return text;
}

fn isOfAName(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

test "a page has every WebGPU function that the engine calls in a browser" {
    // Node's WASI, which runs these as a browser's build, sees no folder of ours.
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    var made: Names = .empty;
    defer free(&made);
    {
        const bridge = try std.Io.Dir.cwd().readFileAlloc(io, bridge_path, allocator, most_bytes);
        defer allocator.free(bridge);
        try addMade(&made, bridge);
    }
    var called: Names = .empty;
    defer free(&called);
    {
        var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            // A test draws natively, and may ask for what no page has.
            if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
            const source = try entry.dir.readFileAlloc(io, entry.basename, allocator, most_bytes);
            defer allocator.free(source);
            try addCalls(&called, source, entry.path);
        }
    }
    // Both were read as they are written.
    try std.testing.expect(called.count() > 60 and made.count() > 100);
    var wrong: usize = 0;
    next: for (called.keys(), called.values()) |name, where| {
        if (made.contains(name)) continue;
        for (native_only) |one| if (std.mem.eql(u8, one.name, name)) continue :next;
        wrong += 1;
        std.debug.print("src/{s} calls {s}, and {s} has no such function: a game in a browser stops there\n", .{ where, name, bridge_path });
    }
    for (native_only) |one| {
        if (called.contains(one.name) and !made.contains(one.name)) continue;
        wrong += 1;
        std.debug.print("{s} is on the list of what only a native build calls ({s}), and that is no longer so: take it off\n", .{ one.name, one.why });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "whatever opens a device for a game says what it draws on" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    // Without that the engine asks a software driver for what it can't draw.
    for ([_][]const u8{ "src/gpu/device.zig", "src/gpu/headless.zig", "src/web/canvas_view.zig" }) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, most_bytes);
        defer allocator.free(source);
        errdefer std.debug.print("{s} opens a device and never tells gpu/adapter_class.zig on what\n", .{path});
        try std.testing.expect(std.mem.indexOf(u8, source, "wgpuAdapterRequestDevice(") != null);
        try std.testing.expect(std.mem.indexOf(u8, source, "madeOn(.{ .type = info.adapterType") != null or std.mem.indexOf(u8, source, "adapter_class.noteOf(adapter)") != null);
    }
}

test "a call and a function of the page are known by how they are written" {
    var called: Names = .empty;
    defer free(&called);
    try addCalls(&called,
        \\const wgpu = @import("wgpu");
        \\pass.end(wgpu.wgpuQueueSubmit(queue, 1, &list), wgpu.wgpuBufferRelease);
        \\// wgpu.wgpuOnlySpokenOf is no call.
        \\const kind = wgpu.WGPUBufferUsage_Storage; my_wgpu.wgpuOther(1);
    , "gpu/one.zig");
    try std.testing.expectEqual(2, called.count());
    try std.testing.expectEqualStrings("gpu/one.zig", called.get("wgpuQueueSubmit").?);
    try std.testing.expect(called.contains("wgpuBufferRelease"));
    var made: Names = .empty;
    defer free(&made);
    try addMade(&made,
        \\    wgpuBufferRelease: release,
        \\    wgpuQueueSubmit(queue, count, list) {
        \\    wgpuInstanceProcessEvents() {},
        \\      wgpuInside(queue);
        \\    // wgpuSpokenOf(queue) {
    );
    try std.testing.expectEqual(3, made.count());
    try std.testing.expect(made.contains("wgpuBufferRelease") and made.contains("wgpuQueueSubmit"));
}
