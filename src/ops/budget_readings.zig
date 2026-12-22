//! **What a bench measured, against the project's budgets** (`project.json` →
//! `perf`, docs/PROJECT_FORMAT.md → "Performance budget"): the frame always
//! (16.6 ms unless the project says), the memory and the download where it sets
//! them. The command line and the tool say them alike.
//!
//! The frame is held as `zigame perf` holds it: the slower of the two sides,
//! without the CPU's wait for the graphics card, since a game's window does not
//! wait either, without what other programs had the processor for, and without
//! the frames that stood out, the first pictures above all.
const std = @import("std");
const api = @import("api.zig");
const session_mod = @import("ops.zig");
const perf_ops = @import("perf_ops.zig");
const download_check = @import("../project/download_check.zig");
const words = @import("../harness/memory_report_words.zig");
const report_words = @import("../harness/frame_report_words.zig");
const stepsOwed = @import("../harness/frame_report.zig").stepsOwed;

const Allocator = std.mem.Allocator;
const print = std.fmt.allocPrint;

/// A bench's own numbers.
pub const Measured = struct {
    /// Every system of one step of the game, without a picture.
    tick_ms: f64,
    /// What the CPU did for the picture; null when none was drawn.
    draw_ms: ?f64 = null,
    /// The graphics card's side; null when no picture was drawn, or it cannot
    /// time one.
    gpu_ms: ?f64 = null,

    /// The quicker of two runs, part by part.
    pub fn keepBest(self: *Measured, other: Measured) void {
        self.tick_ms = @min(self.tick_ms, other.tick_ms);
        if (other.draw_ms) |ms| self.draw_ms = @min(self.draw_ms orelse ms, ms);
        if (other.gpu_ms) |ms| self.gpu_ms = @min(self.gpu_ms orelse ms, ms);
    }
};

/// Each budget's reading, `allocator`'s. Free with `free`.
pub fn collect(allocator: Allocator, session: *session_mod.Session, measured: Measured) error{OutOfMemory}![]const api.BudgetReading {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: std.ArrayList(api.BudgetReading) = .empty;
    errdefer {
        for (list.items) |reading| freeReading(allocator, reading);
        list.deinit(allocator);
    }
    try add(allocator, &list, try frame(arena, measured, perf_ops.budgetOf(&session.project)));
    const memory_budget = perf_ops.memoryBudgetOf(&session.project);
    if (memory_budget != 0) try add(allocator, &list, try memory(arena, session, memory_budget));
    if (try download_check.read(arena, &session.project)) |found| try add(allocator, &list, .{
        .budget = .download,
        .used = found.megabytes(),
        .allowed = found.budget_mb,
        .over = found.over(),
        .says = try found.says(arena),
        .next = try found.next(arena, &session.project),
    });
    return list.toOwnedSlice(allocator);
}

pub fn free(allocator: Allocator, readings: []const api.BudgetReading) void {
    for (readings) |reading| freeReading(allocator, reading);
    allocator.free(readings);
}

fn freeReading(allocator: Allocator, reading: api.BudgetReading) void {
    allocator.free(reading.says);
    allocator.free(reading.next);
}

/// `reading` with its sentences copied out of the arena.
fn add(allocator: Allocator, list: *std.ArrayList(api.BudgetReading), reading: api.BudgetReading) error{OutOfMemory}!void {
    var kept = reading;
    kept.says = try allocator.dupe(u8, reading.says);
    errdefer allocator.free(kept.says);
    kept.next = try allocator.dupe(u8, reading.next);
    errdefer allocator.free(kept.next);
    try list.append(allocator, kept);
}

fn frame(arena: Allocator, measured: Measured, budget_ms: f64) error{OutOfMemory}!api.BudgetReading {
    const steps = stepsOwed(budget_ms);
    const cpu_ms = measured.tick_ms * @as(f64, @floatFromInt(steps)) + (measured.draw_ms orelse 0);
    const used = @max(cpu_ms, measured.gpu_ms orelse 0);
    const over = used > budget_ms;
    const takes = if (steps == 1) "A frame takes" else try print(arena, "A frame, which is {d} steps of the game, takes", .{steps});
    const sides = if (measured.gpu_ms) |gpu_ms|
        try print(arena, "{s} {d:.1} ms on the CPU and {d:.1} ms on the GPU", .{ takes, cpu_ms, gpu_ms })
    else
        try print(arena, "{s} {d:.1} ms on the CPU{s}", .{ takes, cpu_ms, if (measured.draw_ms == null) ", without its picture" else "" });
    return .{
        .budget = .frame,
        .used = used,
        .allowed = budget_ms,
        .over = over,
        .without_picture = measured.draw_ms == null,
        .says = try print(arena, "{s}, {s} {d} ms.", .{ sides, if (over) "and the budget is" else "within the budget of", budget_ms }),
        .next = if (over) "`zigame perf <dir>` (the get_perf tool) says what takes it." else "",
    };
}

fn memory(arena: Allocator, session: *const session_mod.Session, budget: u64) error{OutOfMemory}!api.BudgetReading {
    const usage = perf_ops.memoryUsage(session);
    const held = usage.total();
    const over = held > budget;
    // Every renderer holds a few pictures of its own: none at all is no
    // renderer.
    const unseen = usage.of(.gpu_textures) == 0 and usage.of(.meshes) == 0;
    return .{
        .budget = .memory,
        .used = megabytes(held),
        .allowed = megabytes(budget),
        .over = over,
        .without_picture = unseen,
        .says = try print(arena, "The game holds {f}{s}, {s} {d} MB.", .{
            words.size(held),
            if (unseen) " beside what the graphics card holds" else "",
            if (over) "and the memory budget is" else "within the memory budget of",
            megabytes(budget),
        }),
        .next = if (over) "`zigame perf <dir> --memory` (get_perf with memory) says what holds it." else "",
    };
}

fn megabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

/// Whether a bench says that other programs held it up.
pub fn heldUp(result: *const api.BenchResult) bool {
    return report_words.othersMatter(result.other_programs_ms, result.ms_per_frame + result.render_ms_per_frame);
}

/// `"budgets": […]`: what each is, what was measured, and the words for it
/// where it is passed.
pub fn writeField(json: *std.json.Stringify, readings: []const api.BudgetReading) std.json.Stringify.Error!void {
    try json.objectField("budgets");
    try json.beginArray();
    for (readings) |reading| {
        try json.beginObject();
        try json.objectField("budget");
        try json.write(@tagName(reading.budget));
        try json.objectField(if (reading.budget == .frame) "ms" else "mb");
        try json.write(reading.used);
        try json.objectField("allowed");
        try json.write(reading.allowed);
        try json.objectField("over");
        try json.write(reading.over);
        if (reading.without_picture) {
            try json.objectField("without_picture");
            try json.write(true);
        }
        if (reading.over) {
            try json.objectField("says");
            try json.write(reading.says);
            try json.objectField("next");
            try json.write(reading.next);
        }
        try json.endObject();
    }
    try json.endArray();
}

/// For a terminal: one row of what was measured and allowed, then a line for
/// each that is passed.
pub fn writeText(out: *std.Io.Writer, readings: []const api.BudgetReading) std.Io.Writer.Error!void {
    if (readings.len == 0) return;
    try out.writeAll("  budgets      ");
    for (readings, 0..) |reading, index| {
        if (index != 0) try out.writeAll(", ");
        const unit = if (reading.budget == .frame) "ms" else "MB";
        try out.print("{t} {d:.1} of {d} {s}{s}", .{ reading.budget, reading.used, reading.allowed, unit, if (reading.without_picture) " (no picture)" else "" });
    }
    try out.writeByte('\n');
    for (readings) |reading| if (reading.over) {
        try out.print("OVER BUDGET: {s}{s}{s}\n", .{ reading.says, if (reading.next.len == 0) "" else " ", reading.next });
    };
}

test {
    _ = @import("budget_readings_tests.zig");
}
