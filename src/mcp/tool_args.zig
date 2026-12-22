//! What every MCP tool handler shares: `Args`, a call's arguments read
//! against its schema (a misfit is `error.InvalidParams` with the problem in
//! words), and the writers of a tool result's text blocks. Split out of
//! `tools.zig`.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const json_depth = @import("../util/json_depth.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const describeOpsError = tools.describeOpsError;

// ─── Argument extraction ─────────────────────────────────────────────────────

pub const Args = struct {
    arena: std.mem.Allocator,
    map: ?std.json.ObjectMap,
    problem: *[]const u8,

    /// The raw value of one argument; null when it is absent.
    pub fn get(self: Args, key: []const u8) ?std.json.Value {
        const map = self.map orelse return null;
        return map.get(key);
    }

    /// Record the problem in words and answer `error.InvalidParams`.
    pub fn fail(self: Args, comptime format: []const u8, format_args: anytype) CallError {
        self.problem.* = std.fmt.allocPrint(self.arena, format, format_args) catch return error.OutOfMemory;
        return error.InvalidParams;
    }

    /// A string argument that must be present.
    pub fn requiredString(self: Args, key: []const u8) CallError![]const u8 {
        return (try self.optionalString(key)) orelse self.fail("missing required argument \"{s}\"", .{key});
    }

    /// A string argument; null when it is absent or null.
    pub fn optionalString(self: Args, key: []const u8) CallError!?[]const u8 {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .string => |string| string,
            .null => null,
            else => self.fail("argument \"{s}\" must be a string", .{key}),
        };
    }

    /// An entity id argument that must be present.
    pub fn requiredEntity(self: Args, key: []const u8) CallError!api.Entity {
        return (try self.optionalEntity(key)) orelse self.fail("missing required argument \"{s}\"", .{key});
    }

    /// An entity id argument; null when it is absent or null.
    pub fn optionalEntity(self: Args, key: []const u8) CallError!?api.Entity {
        const value = self.get(key) orelse return null;
        switch (value) {
            .integer => |integer| {
                // `maxInt` is the ECS null-entity sentinel, never a real id.
                if (integer < 0 or integer >= std.math.maxInt(api.Entity)) {
                    return self.fail("argument \"{s}\" is not an entity id", .{key});
                }
                const entity: api.Entity = @intCast(integer);
                return entity;
            },
            .null => return null,
            else => return self.fail("argument \"{s}\" must be an integer entity id", .{key}),
        }
    }

    /// A non-negative integer argument that fits a `u32`; `default` when it is absent.
    pub fn optionalU32(self: Args, key: []const u8, default: u32) CallError!u32 {
        const value = self.get(key) orelse return default;
        switch (value) {
            .integer => |integer| {
                if (integer < 0 or integer > std.math.maxInt(u32)) {
                    return self.fail("argument \"{s}\" is out of range", .{key});
                }
                const number: u32 = @intCast(integer);
                return number;
            },
            .null => return default,
            else => return self.fail("argument \"{s}\" must be an integer", .{key}),
        }
    }

    /// A number argument; `default` when it is absent.
    pub fn optionalF32(self: Args, key: []const u8, default: f32) CallError!f32 {
        const value = self.get(key) orelse return default;
        return switch (value) {
            .float => |number| @floatCast(number),
            .integer => |number| @floatFromInt(number),
            .null => default,
            else => self.fail("argument \"{s}\" must be a number", .{key}),
        };
    }

    /// A three-number array (a world position); null when the key is absent.
    pub fn optionalVec3(self: Args, key: []const u8) CallError!?[3]f32 {
        const value = self.get(key) orelse return null;
        const items = switch (value) {
            .array => |array| array.items,
            .null => return null,
            else => return self.fail("argument \"{s}\" must be an array of three numbers", .{key}),
        };
        if (items.len != 3) return self.fail("argument \"{s}\" must be an array of three numbers", .{key});
        var out: [3]f32 = undefined;
        for (items, &out) |item, *lane| {
            lane.* = switch (item) {
                .float => |number| @floatCast(number),
                .integer => |number| @floatFromInt(number),
                else => return self.fail("argument \"{s}\" must be an array of three numbers", .{key}),
            };
        }
        return out;
    }

    /// A list of strings; null when the key is absent (which is what makes a
    /// rebinding leave every source it does not name alone).
    pub fn optionalStringArray(self: Args, key: []const u8) CallError!?[]const []const u8 {
        const value = self.get(key) orelse return null;
        const items = switch (value) {
            .array => |array| array.items,
            .null => return null,
            else => return self.fail("argument \"{s}\" must be an array of strings", .{key}),
        };
        const out = self.arena.alloc([]const u8, items.len) catch return error.OutOfMemory;
        for (items, out) |item, *slot| {
            slot.* = switch (item) {
                .string => |text| text,
                else => return self.fail("argument \"{s}\" must be an array of strings", .{key}),
            };
        }
        return out;
    }

    /// A true/false argument; null when it is absent.
    pub fn optionalBool(self: Args, key: []const u8) CallError!?bool {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .bool => |flag| flag,
            .null => null,
            else => self.fail("argument \"{s}\" must be true or false", .{key}),
        };
    }

    /// A non-negative integer argument; null when it is absent.
    pub fn optionalU64(self: Args, key: []const u8) CallError!?u64 {
        const value = self.get(key) orelse return null;
        switch (value) {
            .integer => |integer| {
                if (integer < 0) return self.fail("argument \"{s}\" cannot be negative", .{key});
                const number: u64 = @intCast(integer);
                return number;
            },
            .null => return null,
            else => return self.fail("argument \"{s}\" must be an integer", .{key}),
        }
    }

    /// A camera choice (`game` or `editor`); `default` when it is absent.
    pub fn optionalCamera(self: Args, key: []const u8, default: api.CameraChoice) CallError!api.CameraChoice {
        const text = (try self.optionalString(key)) orelse return default;
        return std.meta.stringToEnum(api.CameraChoice, text) orelse
            self.fail("argument \"{s}\" must be \"game\" or \"editor\"", .{key});
    }

    /// An object argument re-serialised as minified JSON text (the shape every
    /// `*_json` field of the ops contract takes).
    pub fn optionalObjectJson(self: Args, key: []const u8) CallError!?[]const u8 {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .object => try self.valueJson(key, value),
            .null => null,
            else => self.fail("argument \"{s}\" must be an object", .{key}),
        };
    }

    /// An object argument that must be present, as minified JSON text.
    pub fn requiredObjectJson(self: Args, key: []const u8) CallError![]const u8 {
        return (try self.optionalObjectJson(key)) orelse self.fail("missing required argument \"{s}\"", .{key});
    }

    /// Any non-null argument re-serialised as minified JSON text (the `approve`
    /// tool forwards the CLI's suggestions without caring about their shape).
    pub fn optionalJson(self: Args, key: []const u8) CallError!?[]const u8 {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .null => null,
            else => try self.valueJson(key, value),
        };
    }

    /// An argument's value as minified JSON text, refused when it nests deeper
    /// than `json_depth.max_depth`: writing it back is recursive (the pinned
    /// `Stringify` panics past 256 levels in a safe build, and a deep enough one
    /// overflows the stack in any). The MCP server refuses such a body before it
    /// parses it; a `/` row's word or a test's arguments come here unchecked.
    pub fn valueJson(self: Args, key: []const u8, value: std.json.Value) CallError![]const u8 {
        if (nestsDeeper(value, json_depth.max_depth)) return self.fail("argument \"{s}\" nests arrays and objects deeper than {d} levels", .{ key, json_depth.max_depth });
        return Stringify.valueAlloc(self.arena, value, .{});
    }
};

/// Whether `value` holds more than `limit` arrays and objects inside each
/// other. It stops `limit` levels down, so it never recurses deeper than that.
pub fn nestsDeeper(value: std.json.Value, limit: usize) bool {
    switch (value) {
        .array => |list| {
            if (limit == 0) return true;
            for (list.items) |item| if (nestsDeeper(item, limit - 1)) return true;
            return false;
        },
        .object => |map| {
            if (limit == 0) return true;
            for (map.values()) |item| if (nestsDeeper(item, limit - 1)) return true;
            return false;
        },
        else => return false,
    }
}

// ─── Result rendering ────────────────────────────────────────────────────────

pub fn writeTextBlock(out: *Stringify, text: []const u8) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("type");
    try out.write("text");
    try out.objectField("text");
    try out.write(text);
    try out.endObject();
}

/// One PNG as an image block, for the model to look at.
pub fn writeImageBlock(arena: std.mem.Allocator, out: *Stringify, png: []const u8) (std.mem.Allocator.Error || Stringify.Error)!void {
    const encoder = std.base64.standard.Encoder;
    const encoded = encoder.encode(try arena.alloc(u8, encoder.calcSize(png.len)), png);
    try out.beginObject();
    try out.objectField("type");
    try out.write("image");
    try out.objectField("data");
    try out.write(encoded);
    try out.objectField("mimeType");
    try out.write("image/png");
    try out.endObject();
}

/// `{"content":[{"type":"text","text":<text>}]}`.
pub fn writeTextResult(out: *Stringify, text: []const u8) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, text);
    try out.endArray();
    try out.endObject();
}

/// A tool execution error (the op refused or failed): an `isError` result, not
/// a protocol error, so the model sees the message and can react.
pub fn writeOpsError(out: *Stringify, err: api.Error) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, describeOpsError(err));
    try out.endArray();
    try out.objectField("isError");
    try out.write(true);
    try out.endObject();
}

/// `writeOpsError` with the op's own sentence, when it logged one that starts
/// with `<what>: ` (every op that refuses a file does): which file and what is
/// wrong in it, not only the kind of error.
pub fn writeRefusal(ctx: Context, out: *Stringify, comptime what: []const u8, err: api.Error) Stringify.Error!void {
    if (err == error.OutOfMemory) return writeOpsError(out, err);
    const lines = ctx.ops.logs(ctx.arena, 12) catch return writeOpsError(out, err);
    var index = lines.len;
    while (index > 0) {
        index -= 1;
        const line = lines[index];
        if (!std.mem.eql(u8, line.level, "error") or !std.mem.startsWith(u8, line.text, what ++ ":")) continue;
        const text = std.fmt.allocPrint(ctx.arena, "{s}: {s}", .{ @errorName(err), line.text }) catch break;
        return writeErrorText(out, text);
    }
    return writeOpsError(out, err);
}

pub fn writeSentence(ctx: Context, out: *Stringify, comptime format: []const u8, format_args: anytype) CallError!void {
    const text = try std.fmt.allocPrint(ctx.arena, format, format_args);
    try writeTextResult(out, text);
}

/// Every debug-draw layer's name, comma separated: what a refused layer name
/// is answered with, generated from the layers so a new one is never missing.
pub const layer_names: []const u8 = blk: {
    var text: []const u8 = "";
    for (std.meta.tags(@import("../debug_draw/toggles.zig").Layer), 0..) |layer, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ @tagName(layer);
    }
    break :blk text;
};

pub fn writeErrorText(out: *Stringify, text: []const u8) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, text);
    try out.endArray();
    try out.objectField("isError");
    try out.write(true);
    try out.endObject();
}

// ─── Transform and selection ─────────────────────────────────────────────────

/// A three-number array required by name, so the error says which one is wrong.
pub fn requiredTriple(args: Args, key: []const u8) CallError![3]f32 {
    return (try args.optionalVec3(key)) orelse args.fail("argument \"{s}\" must be an array of three numbers", .{key});
}

/// The entity-id array both `transform` and `select` take.
pub fn entityList(ctx: Context, args: Args, key: []const u8) CallError![]api.Entity {
    const value = args.get(key) orelse return args.fail("missing required argument \"{s}\"", .{key});
    const items = switch (value) {
        .array => |array| array.items,
        else => return args.fail("argument \"{s}\" must be an array of entity ids", .{key}),
    };
    const wanted = try ctx.arena.alloc(api.Entity, items.len);
    for (items, wanted) |item, *slot| {
        const number = switch (item) {
            .integer => |integer| integer,
            else => return args.fail("argument \"{s}\" must be an array of entity ids", .{key}),
        };
        if (number < 0 or number >= std.math.maxInt(api.Entity)) {
            return args.fail("argument \"{s}\" holds something that is not an entity id", .{key});
        }
        slot.* = @intCast(number);
    }
    return wanted;
}
