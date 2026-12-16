//! **The profiler seam** (docs/TESTING.md): zones and frame marks
//! for a deep dive in the [Tracy](https://github.com/wolfpld/tracy) profiler,
//! compiled to NOTHING unless the executable was built with `-Dtracy=true`.
//!
//! The engine already measures itself without a profiler — every system of
//! every tick (`harness/bench.zig`), the Chrome trace of any run
//! (`harness/chrome_trace.zig`), the perf overlay. Tracy is for the question
//! those cannot answer: what happened INSIDE a slow system, with the engine's
//! own zones next to the allocator, the GPU submits and whatever else Tracy
//! samples.
//!
//! **Off is free.** `enabled` is comptime: off, `zone` returns a zero-size
//! value and `end`, `name` and `frameMark` are empty inline functions, so a
//! zone in the tick costs exactly nothing and the three `extern` functions
//! below are never referenced (the browser module imports none of them —
//! `zig build web-check` asserts it has zero imports).
//!
//! **Who turns it on.** The executable's ROOT does: `src/main.zig` sets
//! `pub const zigame_tracy` from the `-Dtracy` build option, and `build.zig`
//! compiles Tracy's client (`public/TracyClient.cpp` from the checkout
//! `-Dtracy-src` names; BSD-3-Clause, never vendored) into that one binary.
//! Every other root — the test binaries, the browser module, a game — leaves
//! it out, so no core module needs a build option to compile.
//!
//! The C API is declared by hand rather than translated: three functions and
//! two plain structs, whose layout `TracyC.h` fixes (a `srcloc` of three
//! pointers and two `uint32_t`, a zone context of a `uint32_t` and an `int`).
const std = @import("std");
const root = @import("root");

/// Whether this binary carries the Tracy client.
pub const enabled: bool = @hasDecl(root, "zigame_tracy") and root.zigame_tracy;

/// `___tracy_source_location_data`: must outlive the zone (Tracy keeps the
/// pointer), so every call site gets its own static one.
const SourceLocation = extern struct {
    name: ?[*:0]const u8,
    function: [*:0]const u8,
    file: [*:0]const u8,
    line: u32,
    color: u32,
};

/// `TracyCZoneCtx`.
const ZoneContext = extern struct {
    id: u32,
    active: c_int,
};

extern fn ___tracy_emit_zone_begin(location: *const SourceLocation, active: c_int) ZoneContext;
extern fn ___tracy_emit_zone_end(context: ZoneContext) void;
extern fn ___tracy_emit_zone_name(context: ZoneContext, text: [*]const u8, size: usize) void;
extern fn ___tracy_emit_frame_mark(name: ?[*:0]const u8) void;

/// One open zone. `end` it exactly once (`defer zone.end()`).
pub const Zone = struct {
    context: if (enabled) ZoneContext else void = if (enabled) .{ .id = 0, .active = 0 } else {},

    /// Close the zone.
    pub inline fn end(self: Zone) void {
        if (enabled) ___tracy_emit_zone_end(self.context);
    }

    /// Rename the zone while it is open — how one call site can stand for
    /// every system the tick laps (`bench.SystemTimings.lap`). Tracy copies
    /// the text.
    pub inline fn name(self: Zone, text: []const u8) void {
        if (enabled) ___tracy_emit_zone_name(self.context, text.ptr, text.len);
    }
};

/// Open a zone called `label` at `src` (pass `@src()`).
pub inline fn zone(comptime src: std.builtin.SourceLocation, comptime label: [:0]const u8) Zone {
    if (!enabled) return .{};
    const Static = struct {
        const location: SourceLocation = .{
            .name = label.ptr,
            .function = src.fn_name.ptr,
            .file = src.file.ptr,
            .line = src.line,
            .color = 0,
        };
    };
    return .{ .context = ___tracy_emit_zone_begin(&Static.location, 1) };
}

/// The end of one frame on Tracy's frame timeline (one per simulated tick).
pub inline fn frameMark() void {
    if (enabled) ___tracy_emit_frame_mark(null);
}

test {
    _ = @import("trace_tests.zig");
}
