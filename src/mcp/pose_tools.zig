//! The MCP tool `pose_bones` (docs/RENDERING.md → "Bones turned by hand"): a
//! skinned character's bones turned by hand, a limb handed from IK to them or
//! back, the pose it stands in kept as a file, and how it stands, in the lines
//! `zigame scene <dir> bones` prints. `callTool`'s switch in `tools.zig`
//! dispatches here.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const api = @import("../ops/api.zig");
const pose_ops = @import("../ops/pose_ops.zig");

/// The `pose_bones` tool.
pub fn poseBones(ctx: tools.Context, args: tool_args.Args, out: *std.json.Stringify) tools.CallError!void {
    const to = (try args.optionalString("to")) orelse "fk";
    const detail = (try args.optionalBool("detail")) orelse false;
    const save_as = (try args.optionalString("save_as")) orelse "";
    var report = ctx.ops.poseBones(ctx.arena, .{
        .entity = try args.requiredEntity("entity"),
        .bones_json = (try args.optionalObjectJson("bones")) orelse "",
        .release_all = (try args.optionalBool("release_all")) orelse false,
        .ease = if (args.get("ease") != null) try args.optionalF32("ease", 0) else null,
        .limb = (try args.optionalString("limb")) orelse "",
        .to = std.meta.stringToEnum(api.LimbTo, to) orelse return args.fail("\"to\" is \"fk\" (its bones turned by hand) or \"ik\" (its end held)", .{}),
        .save_as = save_as,
        .detail = detail,
    }) catch |err| return tool_args.writeOpsError(out, err);
    defer report.deinit();
    if (!report.ok) return tool_args.writeErrorText(out, report.refused);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    pose_ops.writeText(&text.writer, &report, detail) catch return error.OutOfMemory;
    if (report.saved) text.writer.print("Look at the pose: render_asset {f}\n", .{std.json.fmt(.{ .file = report.model, .clip = save_as }, .{})}) catch return error.OutOfMemory;
    return tool_args.writeTextResult(out, text.written());
}
