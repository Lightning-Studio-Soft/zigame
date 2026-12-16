//! The MCP tool `render_asset` (docs/ASSETS.md → "The engine's own views"): one model file under
//! `assets/` drawn by the engine's own renderer from named views, its pictures' paths and the
//! file's numbers as the tool result's text. Split out of `tools.zig` like the other handler
//! files; `callTool`'s switch dispatches here.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const asset_render_ops = @import("../ops/asset_render_ops.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeErrorText = tool_args.writeErrorText;

fn optionalU32(args: Args, name: []const u8, default: u32) CallError!u32 {
    return @intCast(@min((try args.optionalU64(name)) orelse default, std.math.maxInt(u32)));
}

/// The `render_asset` tool. A refusal is an error result whose text says why
/// and still carries the file's numbers when it was read.
pub fn renderAsset(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const file = try args.requiredString("file");
    var result = ctx.ops.renderAsset(ctx.arena, .{
        .file = file,
        .views = (try args.optionalStringArray("views")) orelse &.{},
        .turntable_frames = try optionalU32(args, "turntable_frames", 8),
        .width = try optionalU32(args, "width", 512),
        .height = try optionalU32(args, "height", 512),
        .out_dir = (try args.optionalString("out_dir")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try asset_render_ops.writeJson(&json, &result);
    if (!result.ok) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    try writeTextResult(out, document.written());
}
