//! **One frame, opened** (docs/TESTING.md → "The last ten minutes"): the
//! report of a single one of the frames a history kept. It says what the frame
//! took against the ones around it, what happened in it, and its time system
//! by system, in the shape of every other report (`frame_report.zig`).
const std = @import("std");
const report = @import("frame_report.zig");
const parts = @import("parts.zig");
const history_words = @import("frame_history_words.zig");
const words = @import("frame_report_words.zig");

pub const Opened = struct {
    /// The Session's number of it.
    number: u64,
    /// Null in a run.
    seconds_ago: ?f64 = null,
    cpu_ms: f64,
    /// Null: nobody timed the picture.
    gpu_ms: ?f64 = null,
    usual_ms: f64,
    budget_ms: f64,
    systems: []const report.System = &.{},
    /// What else may have run in a system's time.
    parts: std.EnumSet(parts.Kind) = .empty,
    /// The hitch it is part of.
    hitch: ?report.Hitch = null,
};

/// The report of it. Everything in it is `arena`'s, or `opened`'s own.
pub fn ofFrame(arena: std.mem.Allocator, opened: *const Opened) error{OutOfMemory}!report.Report {
    const cost = @max(opened.cpu_ms, opened.gpu_ms orelse 0);
    const over = cost > opened.budget_ms;
    var found: ?report.Finding = null;
    if (opened.hitch) |*hitch| {
        found = .{
            .kind = .hitch,
            .side = hitch.side,
            .ms = cost,
            .name = try std.fmt.allocPrint(arena, "frame {d}", .{opened.number}),
            .what = try history_words.openedCause(arena, opened.number, hitch),
            .next = hitch.next,
        };
    } else if (dearest(opened.systems)) |system| {
        found = .{
            .kind = report.kindOf(system.system),
            .side = .cpu,
            .ms = system.ms,
            .name = system.system.name(),
            .what = try history_words.openedWhat(arena, system, opened.parts),
            .next = history_words.ask_for_all,
        };
    }
    const findings = try arena.alloc(report.Finding, @intFromBool(found != null));
    if (found) |finding| findings[0] = finding;
    const rows = try arena.alloc(report.Row, opened.systems.len);
    for (rows, opened.systems) |*row, *system| row.* = .{ .name = system.system.name(), .ms = system.ms };
    std.mem.sort(report.Row, rows, {}, struct {
        fn dearer(_: void, left: report.Row, right: report.Row) bool {
            return left.ms.? > right.ms.?;
        }
    }.dearer);
    return .{
        .verdict = try history_words.openedVerdict(arena, opened),
        .over = over,
        .over_memory = false,
        .stutters = opened.hitch != null,
        .budget_ms = opened.budget_ms,
        .frame_ms = cost,
        .cpu_ms = opened.cpu_ms,
        .gpu_ms = opened.gpu_ms,
        .worst_ms = cost,
        .frames = 1,
        .stretch = null,
        .width = 0,
        .height = 0,
        .memory_bytes = 0,
        .memory_budget_bytes = null,
        .findings = findings,
        .systems = rows,
        .passes = &.{},
    };
}

fn dearest(systems: []const report.System) ?*const report.System {
    var most: ?*const report.System = null;
    for (systems) |*system| if (most == null or system.ms > most.?.ms) {
        most = system;
    };
    return most;
}

test {
    _ = @import("opened_frame_tests.zig");
}
