//! The MCP tool `borrow_clips` (docs/RENDERING.md → "Clips from another
//! model"): one character plays the clips of another, in the lines `zigame
//! asset <dir> borrow` prints. `callTool`'s switch in `tools.zig` dispatches
//! here.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const api = @import("../ops/api.zig");
const clip_ops = @import("../ops/clip_ops.zig");

/// The `borrow_clips` tool.
pub fn borrowClips(ctx: tools.Context, args: tool_args.Args, out: *std.json.Stringify) tools.CallError!void {
    const detail = (try args.optionalBool("detail")) orelse false;
    var report = ctx.ops.borrowClips(ctx.arena, .{
        .model = try args.requiredString("model"),
        .from = (try args.optionalString("from")) orelse "",
        // An object or a list of names: the op says what is wrong with others.
        .clips_json = (try args.optionalJson("clips")) orelse "",
        .bones_json = (try args.optionalObjectJson("bones")) orelse "",
        .turns_json = (try args.optionalObjectJson("turns")) orelse "",
        .stride = if (args.get("stride") != null) try args.optionalF32("stride", 0) else null,
        .feet = try args.optionalBool("feet"),
        .hands = try args.optionalBool("hands"),
        .remove = (try args.optionalBool("remove")) orelse false,
        .detail = detail,
    }) catch |err| return tool_args.writeOpsError(out, err);
    defer report.deinit();
    if (!report.ok) return tool_args.writeErrorText(out, report.refused);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    clip_ops.writeText(&text.writer, &report, detail) catch return error.OutOfMemory;
    if (report.written) if (firstClip(&report)) |clip| {
        text.writer.print("Look at each of them: render_asset {f}. An arm or a leg that comes out wrong is put right with turns.\n", .{std.json.fmt(.{ .file = report.model, .clip = clip }, .{})}) catch return error.OutOfMemory;
    };
    return tool_args.writeTextResult(out, text.written());
}

/// The first clip that is borrowed.
fn firstClip(report: *const api.BorrowClipsReport) ?[]const u8 {
    for (report.lenders) |*lender| if (lender.clips.len > 0) return lender.clips[0].name;
    return null;
}
