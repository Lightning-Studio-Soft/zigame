//! JSON-RPC 2.0 framing for the MCP server: parses a POST body (one message or a
//! batch) into requests and notifications, and writes responses and error
//! objects with `std.json.Stringify`. Transport-agnostic — `server.zig` maps the
//! outcome onto HTTP status codes.
const std = @import("std");
const Stringify = std.json.Stringify;
const json_depth = @import("../util/json_depth.zig");

/// JSON-RPC 2.0 error codes, plus the MCP resource code.
pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    /// MCP: `resources/read` of a URI the server does not serve.
    resource_not_found = -32002,
};

/// A request id. JSON-RPC allows strings and numbers; `null` is what an error
/// response carries when the request's id could not be read.
pub const Id = union(enum) {
    null,
    integer: i64,
    string: []const u8,

    pub fn jsonStringify(self: Id, stringify: anytype) !void {
        switch (self) {
            .null => try stringify.write(null),
            .integer => |value| try stringify.write(value),
            .string => |value| try stringify.write(value),
        }
    }
};

/// A well-formed request or notification.
pub const Message = struct {
    /// `null` for notifications, which never get a response.
    id: ?Id,
    method: []const u8,
    /// The `params` member when present (an object or an array).
    params: ?std.json.Value,
};

/// Why a body member is not a valid JSON-RPC 2.0 request object.
pub const Invalid = struct {
    /// Echoed in the error response when it could be read, else `null`.
    id: Id,
    reason: []const u8,
};

/// One member of a POST body after classification.
pub const Incoming = union(enum) {
    message: Message,
    /// A JSON-RPC *response* (`result`/`error` with an id). This server never
    /// sends requests, so a response is accepted and ignored.
    response,
    invalid: Invalid,
};

/// A parsed body.
pub const Parsed = struct {
    items: []const Incoming,
    /// The body was a JSON array (a JSON-RPC batch); responses go back as an array.
    is_batch: bool,
};

pub const ParseError = error{
    /// The body is not valid JSON (`-32700`).
    ParseError,
    /// The body nests arrays and objects deeper than `json_depth.max_depth`
    /// (also `-32700`): refused before it is parsed.
    TooDeep,
    OutOfMemory,
};

/// Parses a POST body. Everything returned points into memory allocated from
/// `arena`, which is never freed piecemeal: pass an arena.
pub fn parse(arena: std.mem.Allocator, body: []const u8) ParseError!Parsed {
    // A body nested past what the tools can re-serialize is refused whole,
    // before it is parsed (`util/json_depth.zig`).
    if (json_depth.exceeds(body, json_depth.max_depth)) return error.TooDeep;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParseError,
    };
    switch (root) {
        .array => |array| {
            if (array.items.len == 0) {
                const items = try arena.alloc(Incoming, 1);
                items[0] = invalid(.null, "empty batch");
                return .{ .items = items, .is_batch = false };
            }
            const items = try arena.alloc(Incoming, array.items.len);
            for (array.items, items) |value, *item| item.* = classify(value);
            return .{ .items = items, .is_batch = true };
        },
        else => {
            const items = try arena.alloc(Incoming, 1);
            items[0] = classify(root);
            return .{ .items = items, .is_batch = false };
        },
    }
}

fn classify(value: std.json.Value) Incoming {
    const object = switch (value) {
        .object => |object| object,
        else => return invalid(.null, "a JSON-RPC message must be an object"),
    };
    var id: ?Id = null;
    if (object.get("id")) |id_value| {
        id = switch (id_value) {
            .integer => |integer| .{ .integer = integer },
            .string => |string| .{ .string = string },
            .null => return invalid(.null, "id must not be null"),
            else => return invalid(.null, "id must be a string or an integer"),
        };
    }
    const echo_id: Id = id orelse .null;
    const version = object.get("jsonrpc") orelse return invalid(echo_id, "missing jsonrpc member");
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) {
        return invalid(echo_id, "jsonrpc must be \"2.0\"");
    }
    const method = object.get("method") orelse {
        if (id != null and (object.get("result") != null or object.get("error") != null)) return .response;
        return invalid(echo_id, "missing method");
    };
    if (method != .string) return invalid(echo_id, "method must be a string");
    const params = object.get("params");
    if (params) |present| switch (present) {
        .object, .array => {},
        else => return invalid(echo_id, "params must be an object or an array"),
    };
    return .{ .message = .{ .id = id, .method = method.string, .params = params } };
}

fn invalid(id: Id, reason: []const u8) Incoming {
    return .{ .invalid = .{ .id = id, .reason = reason } };
}

/// Writes `{"jsonrpc":"2.0","id":<id>,"result":` and leaves the object open: the
/// caller writes the result value, then `endResponse`.
pub fn beginResult(stringify: *Stringify, id: Id) Stringify.Error!void {
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("result");
}

/// Closes a response opened by `beginResult`.
pub fn endResponse(stringify: *Stringify) Stringify.Error!void {
    try stringify.endObject();
}

/// Writes a complete error response. `data_json`, when given, is raw JSON for
/// the error's `data` member.
pub fn writeError(
    stringify: *Stringify,
    id: Id,
    code: ErrorCode,
    message: []const u8,
    data_json: ?[]const u8,
) Stringify.Error!void {
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("error");
    try stringify.beginObject();
    try stringify.objectField("code");
    try stringify.write(@backingInt(code));
    try stringify.objectField("message");
    try stringify.write(message);
    if (data_json) |data| {
        try stringify.objectField("data");
        try stringify.print("{s}", .{data});
    }
    try stringify.endObject();
    try stringify.endObject();
}

test {
    _ = @import("jsonrpc_tests.zig");
}
