//! **The `lane` argument** (D54 (3)): every engine tool takes
//! an optional `lane`, routed here, in one place, before any handler runs.
//! Absent (or empty) the call acts on the main copy as it always has; naming a
//! lane, the call is forwarded to that lane's worker (`Router`, which the
//! editor and `zigame mcp` hand in as `Context.lanes`) with `lane` taken out,
//! and the worker's own answer is the answer.
//!
//! - The person's gates hold first: a tool the person always denies, or any
//!   write in a read-only turn, is refused here as on the main copy.
//! - A lane there is not is answered with the lanes there are.
//! - A lane whose worker is not running (stopped, crashed, an editor opened
//!   since) is started again through `lane_new` on the main copy (which
//!   decides its trust again), and the answer says so.
//! - The tools that are about the session rather than a copy (`approve`,
//!   `ask_person`, the `lane_*` tools themselves) ignore `lane` and act on the
//!   main copy: Claude Code's PreToolUse hook stamps `lane` on every call a
//!   subagent makes (L0), these included.
//!
//! `tools/list` gives each routable tool's schema a bare `"lane":{"type":"string"}`;
//! what it means is said once, in `lane_new`'s description
//! (`api/tools_lanes.zig`).
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const lane_ops = @import("../ops/lane_ops.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;

/// The argument's name.
pub const argument = "lane";

/// What `tools/list` adds to a routable tool's `properties`.
pub const schema_property = "\"lane\":{\"type\":\"string\"}";

/// What a lane's call came back as.
pub const Forwarded = union(enum) {
    /// The worker's `result` object, as raw JSON.
    result: []const u8,
    /// The worker answered a JSON-RPC error (its own validation of the arguments).
    rpc_error: struct { code: i64, message: []const u8 },
    /// No worker runs for that lane on this host (never started, stopped, crashed).
    not_running: struct { crashed: bool = false, ended: []const u8 = "" },
    /// It did not answer, in words (it died during the call, or timed out).
    failed: []const u8,
};

/// **Who forwards a lane's calls** (`lanes/workers.zig`'s `Workers`).
pub const Router = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Send `tool` with `arguments_json` (an object, `lane` taken out)
        /// to lane `lane`'s worker; strings in `arena`.
        forward: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!Forwarded,
    };

    pub fn forward(self: Router, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!Forwarded {
        return self.vtable.forward(self.ctx, arena, lane, tool, arguments_json);
    }
};

/// The tools that act on the main copy whatever `lane` says.
pub const unroutable = [_][]const u8{ "approve", "ask_person", "lane_new", "lane_ls", "lane_stop", "merge_lane", "lane_agent", "lane_wait" };

/// Whether a call of `tool` can be sent to a lane.
pub fn routable(tool: []const u8) bool {
    for (unroutable) |name| {
        if (std.mem.eql(u8, name, tool)) return false;
    }
    return true;
}

/// A call's arguments split: the lane it names (null: the main copy) and the
/// rest (`lane` taken out; the same map when it had none).
pub const Split = struct {
    lane: ?[]const u8 = null,
    rest: ?std.json.ObjectMap,
};

/// Take `lane` out of `arguments`. A `lane` that is not a string is an
/// invalid argument; an empty one, or one on a tool that is about the session,
/// is the main copy.
pub fn split(arena: std.mem.Allocator, tool: []const u8, arguments: ?std.json.ObjectMap, problem: *[]const u8) CallError!Split {
    const map = arguments orelse return .{ .rest = null };
    const value = map.get(argument) orelse return .{ .rest = map };
    if (value != .string) {
        problem.* = "argument \"lane\" must be a lane's name (a string); lane_ls lists them";
        return error.InvalidParams;
    }
    var rest: std.json.ObjectMap = .empty;
    var entries = map.iterator();
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, argument)) continue;
        try rest.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    if (value.string.len == 0 or !routable(tool)) return .{ .rest = rest };
    return .{ .lane = value.string, .rest = rest };
}

/// Serve a call that names a lane (`split` said so).
pub fn route(ctx: Context, name: []const u8, lane: []const u8, rest: ?std.json.ObjectMap, out: *Stringify, problem: *[]const u8) CallError!void {
    if (!tools.isTool(name)) return error.UnknownTool;
    if (try tools.gateRefusal(ctx, name)) |refusal| return tool_args.writeErrorText(out, refusal);
    const router = ctx.lanes orelse return tool_args.writeErrorText(out, no_lanes_sentence);
    const arguments_json = if (rest) |map| try Stringify.valueAlloc(ctx.arena, std.json.Value{ .object = map }, .{}) else "{}";

    var note: ?[]const u8 = null;
    var forwarded = try router.forward(ctx.arena, lane, name, arguments_json);
    if (forwarded == .not_running) {
        const before = forwarded.not_running;
        if (try refusedLane(ctx, lane)) |refusal| return tool_args.writeErrorText(out, refusal);
        const started = ctx.ops.laneNew(ctx.arena, .{ .name = lane }) catch |err| return tool_args.writeOpsError(out, err);
        defer started.deinit();
        if (started.refused.len > 0) return tool_args.writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "lane '{s}' could not start: {s}", .{ lane, started.refused }));
        note = if (before.crashed)
            try std.fmt.allocPrint(ctx.arena, "zigame: lane '{s}''s worker had crashed{s}{s}; it was started again for this call (its world starts from the lane's files).", .{ lane, if (before.ended.len > 0) ": " else "", before.ended })
        else
            try std.fmt.allocPrint(ctx.arena, "zigame: lane '{s}''s worker was not running; it was started for this call.", .{lane});
        forwarded = try router.forward(ctx.arena, lane, name, arguments_json);
    }
    switch (forwarded) {
        .result => |result| {
            const answer = if (note) |words| try withNote(ctx.arena, result, words) else result;
            try out.beginWriteRaw();
            try out.writer.writeAll(answer);
            out.endWriteRaw();
        },
        .rpc_error => |failure| {
            if (failure.code == invalid_params) {
                problem.* = try ctx.arena.dupe(u8, failure.message);
                return error.InvalidParams;
            }
            return tool_args.writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "lane '{s}': {s}", .{ lane, failure.message }));
        },
        .not_running => return tool_args.writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "lane '{s}''s worker did not start; lane_ls says how it ended", .{lane})),
        .failed => |words| return tool_args.writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "lane '{s}' did not answer: {s}. The main copy and the other lanes are unaffected; lane_ls says how it ended.", .{ lane, words })),
    }
}

/// JSON-RPC's invalid-params code (the worker's own argument check).
pub const invalid_params: i64 = -32602;

/// What a host without workers answers a call that names a lane.
pub const no_lanes_sentence = "this endpoint serves no lanes (a lane's worker, or a host that runs none): call without \"lane\"";

/// The refusal for a lane there is not, naming the lanes there are; null when it is there.
fn refusedLane(ctx: Context, lane: []const u8) CallError!?[]const u8 {
    const list = ctx.ops.laneLs(ctx.arena) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => try std.fmt.allocPrint(ctx.arena, "the lanes could not be listed ({s})", .{@errorName(err)}),
    };
    defer list.deinit();
    const names = try ctx.arena.alloc([]const u8, list.lanes.len);
    for (list.lanes, names) |row, *slot| {
        if (std.mem.eql(u8, row.name, lane)) return null;
        slot.* = try ctx.arena.dupe(u8, row.name);
    }
    return try lane_ops.unknownLaneSentence(ctx.arena, lane, names);
}

/// `result` (a tool result object) with a text block `words` put first in
/// its `content`; unchanged when it is not that shape.
fn withNote(arena: std.mem.Allocator, result: []const u8, words: []const u8) error{OutOfMemory}![]const u8 {
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{}) catch return result;
    if (value != .object) return result;
    const content = value.object.getPtr("content") orelse return result;
    if (content.* != .array) return result;
    var block: std.json.ObjectMap = .empty;
    try block.put(arena, "type", .{ .string = "text" });
    try block.put(arena, "text", .{ .string = words });
    try content.array.insert(0, .{ .object = block });
    return Stringify.valueAlloc(arena, value, .{});
}

/// Write `schema` (a tool's `inputSchema`, an object with `properties`) with
/// `lane` added to its top-level properties.
pub fn writeSchemaWithLane(writer: *std.Io.Writer, schema: []const u8) std.Io.Writer.Error!void {
    const at = topLevelProperties(schema) orelse return writer.writeAll(schema);
    try writer.writeAll(schema[0..at]);
    try writer.writeAll(schema_property);
    const rest = schema[at..];
    const empty = std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " "), "}");
    if (!empty) try writer.writeAll(",");
    try writer.writeAll(rest);
}

/// The index just after the top-level `"properties":{` of a JSON object
/// schema, or null. Walks the text with a depth count so a nested object's
/// `properties` is never taken for the top one.
pub fn topLevelProperties(schema: []const u8) ?usize {
    const key = "\"properties\"";
    var depth: usize = 0;
    var index: usize = 0;
    var in_string = false;
    while (index < schema.len) : (index += 1) {
        const char = schema[index];
        if (in_string) {
            if (char == '\\') {
                index += 1;
            } else if (char == '"') {
                in_string = false;
            }
            continue;
        }
        switch (char) {
            '{', '[' => depth += 1,
            '}', ']' => depth -|= 1,
            '"' => {
                if (depth == 1 and std.mem.startsWith(u8, schema[index..], key)) {
                    var after = index + key.len;
                    while (after < schema.len and (schema[after] == ' ' or schema[after] == ':')) after += 1;
                    if (after < schema.len and schema[after] == '{') return after + 1;
                }
                in_string = true;
            },
            else => {},
        }
    }
    return null;
}

test {
    _ = @import("lane_route_tests.zig");
}
