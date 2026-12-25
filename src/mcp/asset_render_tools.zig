//! The MCP tool `render_asset` (docs/ASSETS.md → "The engine's own views"): one model file under
//! `assets/` drawn by the engine's own renderer from named views: its pictures' paths and the
//! file's numbers as text, then the contact sheet as an image, so looking at the model takes no
//! second call. Split out of `tools.zig` like the other handler files; `callTool`'s switch
//! dispatches here.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const asset_render_ops = @import("../ops/asset_render_ops.zig");
const png = @import("../image/png.zig");
const resample = @import("../image/resample.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeOpsError = tool_args.writeOpsError;
const writeErrorText = tool_args.writeErrorText;

/// The longest side of the sheet in the answer; the file keeps its own size.
const shown_sheet_side: u32 = 1280;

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
        .body = (try args.optionalBool("body")) orelse false,
        .clip = (try args.optionalString("clip")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try asset_render_ops.writeJson(&json, &result, if ((try args.optionalBool("detail")) orelse false) .every else .worn);
    if (!result.ok) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    // `views: ["none"]` draws nothing, and a sheet that cannot be read back leaves its path.
    const sheet = if (result.sheet.len > 0) shownSheet(ctx, result.sheet) else null;
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try tool_args.writeTextBlock(out, document.written());
    if (sheet) |bytes| try tool_args.writeImageBlock(ctx.arena, out, bytes);
    try out.endArray();
    try out.endObject();
}

/// The contact sheet's PNG, made smaller when a side is over `shown_sheet_side`; null when it
/// cannot be read.
fn shownSheet(ctx: Context, path: []const u8) ?[]const u8 {
    const bytes = tools.readProjectFile(ctx, path) catch return null;
    const whole = png.decode(ctx.arena, bytes) catch return null;
    if (@max(whole.width, whole.height) <= shown_sheet_side) return bytes;
    const size = resample.fittedSize(whole.width, whole.height, shown_sheet_side, shown_sheet_side);
    const pixels = resample.fit(ctx.arena, whole.rgba, whole.width, whole.height, size.width, size.height, .straight) catch return null;
    return png.encodeRgba(ctx.arena, size.width, size.height, pixels) catch null;
}
