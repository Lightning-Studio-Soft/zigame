//! Send the four views with a short list. The JSON on disk always includes
//! every finding and the region ledger, even for a short reply.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const budget = @import("answer_budget.zig");
const Report = @import("../creature/report.zig").Report;

pub fn checkCreature(ctx: tools.Context, args: tool_args.Args, out: *std.json.Stringify) tools.CallError!void {
    const detail = (try args.optionalBool("detail")) orelse false;
    const questions = (try args.optionalBool("questions")) orelse false;
    const result = ctx.ops.checkCreature(ctx.arena, .{
        .model = try args.optionalString("model"),
        .entity = try args.optionalEntity("entity"),
    }) catch |err| return tool_args.writeRefusal(ctx, out, "check_creature", err);
    defer result.deinit();
    const text = if (detail) try std.json.Stringify.valueAlloc(ctx.arena, result.report, .{ .emit_null_optional_fields = false }) else try summary(ctx.arena, result.report, questions);
    const picture = tools.readProjectFile(ctx, result.report.marks) catch null;
    try @import("nav_tools.zig").writeWithPicture(ctx, out, text, picture);
}

pub fn summary(arena: std.mem.Allocator, report: Report, questions: bool) ![]const u8 {
    var short = report;
    if (!questions) short.questions = &.{};
    const findings = try arena.dupe(@import("../creature/report.zig").Finding, report.findings[0..@min(8, report.findings.len)]);
    for (findings) |*finding| finding.where = finding.where[0..1];
    short.findings = findings;
    while (true) {
        const text = try std.json.Stringify.valueAlloc(arena, .{ .summary = short, .more = "See report.json or ask for detail for all places and reviewer questions." }, .{ .emit_null_optional_fields = false });
        if (text.len <= budget.ceiling) return text;
        if (short.findings.len > 0) short.findings = short.findings[0 .. short.findings.len - 1] else {
            return std.json.Stringify.valueAlloc(arena, .{ .failed = report.failed, .warnings = report.warnings, .fur = report.fur, .marks = report.marks, .json = report.json, .declared = report.excused.len, .more = "Read report.json or ask for detail for the findings and excused areas.", .questions = short.questions }, .{});
        }
    }
}
