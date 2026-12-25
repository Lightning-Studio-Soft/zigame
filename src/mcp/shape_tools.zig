//! The MCP tool `blend_shapes` (docs/RENDERING.md → "Animation" → "Morph
//! targets"): a character's shapes by name and what it wears of them, in the lines
//! `zigame scene <dir> shapes` prints. `callTool`'s switch in `tools.zig`
//! dispatches here.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const shape_ops = @import("../ops/shape_ops.zig");

/// The `blend_shapes` tool.
pub fn blendShapes(ctx: tools.Context, args: tool_args.Args, out: *std.json.Stringify) tools.CallError!void {
    const detail = (try args.optionalBool("detail")) orelse false;
    var report = ctx.ops.blendShapes(ctx.arena, .{
        .entity = try args.requiredEntity("entity"),
        .shapes_json = (try args.optionalObjectJson("shapes")) orelse "",
        .only = (try args.optionalBool("only")) orelse false,
        .replace = try args.optionalBool("replace"),
        .filter = (try args.optionalString("filter")) orelse "",
        .detail = detail,
    }) catch |err| return tool_args.writeOpsError(out, err);
    defer report.deinit();
    if (!report.ok) return tool_args.writeErrorText(out, report.refused);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    shape_ops.writeText(&text.writer, &report, detail) catch return error.OutOfMemory;
    return tool_args.writeTextResult(out, text.written());
}
