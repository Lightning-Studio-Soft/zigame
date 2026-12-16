//! **A project tool's argument schema** (docs/PROJECT_FORMAT.md → "Project
//! tools"): the JSON Schema a `register_tool{ schema = … }` declares, checked
//! when the tool is registered and applied to every call's arguments before
//! the handler runs. Pure: JSON values in, words out.
//!
//! The subset is what an agent needs to call a tool right and a person needs
//! to read one, and every keyword in it is ENFORCED — a keyword the engine
//! would only pass along is refused at registration rather than trusted:
//!
//! | keyword | on | |
//! | --- | --- | --- |
//! | `type` | any | `object` at the root (the default there); `string`, `number`, `integer`, `boolean`, `array`, `object` below |
//! | `description` | any | shown to the agent |
//! | `properties`, `required` | object | |
//! | `additionalProperties` | object | `false` by default: an argument the schema does not name is refused, so a typo is caught |
//! | `enum` | string, number, integer | the values it may take |
//! | `minimum`, `maximum` | number, integer | inclusive |
//! | `maxLength` | string | bytes |
//! | `items` | array | the schema every item follows |
//! | `default` | any | documentation only (the handler sees what was sent) |
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;

/// Deepest nesting a schema may have.
pub const max_depth: usize = 8;

/// Words for the person or the agent (a schema problem, an argument problem).
pub const Words = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    /// The words, or "" when there are none.
    pub fn message(self: *const Words) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Keep the words, cut to fit the buffer.
    pub fn set(self: *Words, comptime format: []const u8, format_args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, format, format_args) catch self.buffer[0..];
        self.len = text.len;
    }
};

const Kind = enum { string, number, integer, boolean, array, object };

const allowed_keywords = [_][]const u8{
    "type",    "description", "properties", "required",  "additionalProperties",
    "enum",    "minimum",     "maximum",    "maxLength", "items",
    "default",
};

// ─── Checking a schema ───────────────────────────────────────────────────

/// Whether `schema` is one a project tool may declare; `words` says why not.
/// A null schema (the tool takes no arguments) is fine.
pub fn check(schema: ?Value, words: *Words) bool {
    const root = schema orelse return true;
    if (root != .object) {
        words.set("schema must be a table of JSON Schema keywords (type, properties, required ...)", .{});
        return false;
    }
    if (root.object.get("type")) |kind| {
        if (kind != .string or !std.mem.eql(u8, kind.string, "object")) {
            words.set("schema: a tool's arguments are one object, so the root's type is \"object\"", .{});
            return false;
        }
    }
    return checkNode(root, "schema", 0, words);
}

fn kindOf(node: Value, where: []const u8, words: *Words) ?Kind {
    const text = node.object.get("type") orelse return .object;
    if (text != .string) {
        words.set("{s}: \"type\" must be a string", .{where});
        return null;
    }
    return std.meta.stringToEnum(Kind, text.string) orelse {
        words.set("{s}: type \"{s}\" is not one a tool takes (string, number, integer, boolean, array, object)", .{ where, text.string });
        return null;
    };
}

fn checkNode(node: Value, where: []const u8, depth: usize, words: *Words) bool {
    if (depth > max_depth) {
        words.set("{s}: a schema nested deeper than {d} levels", .{ where, max_depth });
        return false;
    }
    if (node != .object) {
        words.set("{s} must be a table of JSON Schema keywords", .{where});
        return false;
    }
    var keywords = node.object.iterator();
    while (keywords.next()) |entry| {
        const known = for (allowed_keywords) |keyword| {
            if (std.mem.eql(u8, keyword, entry.key_ptr.*)) break true;
        } else false;
        if (!known) {
            words.set("{s}: \"{s}\" is not a keyword a project tool's schema takes (type, description, properties, required, additionalProperties, enum, minimum, maximum, maxLength, items, default)", .{ where, entry.key_ptr.* });
            return false;
        }
    }
    // A node with no `type` below the root is an object only if it says
    // anything object-shaped; a bare `{ description = … }` is refused so a
    // forgotten type is not silently "any object".
    if (node.object.get("type") == null and depth > 0) {
        words.set("{s}: needs a \"type\"", .{where});
        return false;
    }
    const kind = kindOf(node, where, words) orelse return false;
    if (node.object.get("description")) |text| if (text != .string) {
        words.set("{s}: \"description\" must be a string", .{where});
        return false;
    };
    const object_only = [_][]const u8{ "properties", "required", "additionalProperties" };
    const numeric_only = [_][]const u8{ "minimum", "maximum" };
    for (object_only) |keyword| if (node.object.get(keyword) != null and kind != .object) {
        words.set("{s}: \"{s}\" is for an object", .{ where, keyword });
        return false;
    };
    for (numeric_only) |keyword| if (node.object.get(keyword)) |bound| {
        if (kind != .number and kind != .integer) {
            words.set("{s}: \"{s}\" is for a number or an integer", .{ where, keyword });
            return false;
        }
        if (numberOf(bound) == null) {
            words.set("{s}: \"{s}\" must be a number", .{ where, keyword });
            return false;
        }
    };
    if (node.object.get("maxLength")) |length| {
        if (kind != .string) {
            words.set("{s}: \"maxLength\" is for a string", .{where});
            return false;
        }
        if (length != .integer or length.integer < 0) {
            words.set("{s}: \"maxLength\" must be a whole number", .{where});
            return false;
        }
    }
    if (node.object.get("enum")) |choices| {
        if (kind != .string and kind != .number and kind != .integer) {
            words.set("{s}: \"enum\" is for a string, a number or an integer", .{where});
            return false;
        }
        if (choices != .array or choices.array.items.len == 0) {
            words.set("{s}: \"enum\" must be a non-empty list", .{where});
            return false;
        }
        for (choices.array.items) |choice| {
            const fits = switch (kind) {
                .string => choice == .string,
                else => numberOf(choice) != null,
            };
            if (!fits) {
                words.set("{s}: every \"enum\" value must be a {s}", .{ where, @tagName(kind) });
                return false;
            }
        }
    }
    if (node.object.get("items")) |items| {
        if (kind != .array) {
            words.set("{s}: \"items\" is for an array", .{where});
            return false;
        }
        var buffer: [96]u8 = undefined;
        const inner = std.fmt.bufPrint(&buffer, "{s}.items", .{where}) catch where;
        if (!checkNode(items, inner, depth + 1, words)) return false;
    }
    if (node.object.get("additionalProperties")) |flag| if (flag != .bool) {
        words.set("{s}: \"additionalProperties\" must be true or false", .{where});
        return false;
    };
    if (node.object.get("properties")) |properties| {
        // An empty Lua table converts to `{}`, an object: that is "no properties".
        if (properties != .object) {
            words.set("{s}: \"properties\" must map argument names to schemas", .{where});
            return false;
        }
        var fields = properties.object.iterator();
        while (fields.next()) |entry| {
            var buffer: [96]u8 = undefined;
            const inner = std.fmt.bufPrint(&buffer, "{s}.{s}", .{ where, entry.key_ptr.* }) catch where;
            if (!checkNode(entry.value_ptr.*, inner, depth + 1, words)) return false;
        }
    }
    if (node.object.get("required")) |required| {
        const names: []const Value = switch (required) {
            .array => |array| array.items,
            // `required = {}` in Lua is an empty table, which converts to `{}`.
            .object => |object| if (object.count() == 0) &.{} else {
                words.set("{s}: \"required\" must be a list of argument names", .{where});
                return false;
            },
            else => {
                words.set("{s}: \"required\" must be a list of argument names", .{where});
                return false;
            },
        };
        for (names) |name| {
            if (name != .string) {
                words.set("{s}: \"required\" must be a list of argument names", .{where});
                return false;
            }
            const declared = if (node.object.get("properties")) |properties| properties == .object and properties.object.get(name.string) != null else false;
            if (!declared) {
                words.set("{s}: \"{s}\" is required but not in \"properties\"", .{ where, name.string });
                return false;
            }
        }
    }
    return true;
}

fn numberOf(value: Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

// ─── Rendering ───────────────────────────────────────────────────────────

/// The schema as the JSON an MCP `inputSchema` carries: `type: "object"` at
/// the root even when the declaration left it out, `additionalProperties`
/// spelled on every object (so the agent sees the rule the engine applies),
/// keys in a fixed order. `schema` must have passed `check`. Caller frees.
pub fn render(allocator: Allocator, schema: ?Value) error{OutOfMemory}![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    var out: Stringify = .{ .writer = &buffer.writer };
    const empty: Value = .{ .object = .empty };
    renderNode(&out, schema orelse empty, true) catch return error.OutOfMemory;
    return buffer.toOwnedSlice() catch error.OutOfMemory;
}

fn renderNode(out: *Stringify, node: Value, root: bool) Stringify.Error!void {
    const object = node.object;
    try out.beginObject();
    try out.objectField("type");
    try out.write(if (object.get("type")) |kind| kind.string else if (root) "object" else "object");
    if (object.get("description")) |text| {
        try out.objectField("description");
        try out.write(text.string);
    }
    const is_object = if (object.get("type")) |kind| std.mem.eql(u8, kind.string, "object") else true;
    if (is_object) {
        try out.objectField("properties");
        try out.beginObject();
        if (object.get("properties")) |properties| {
            var fields = properties.object.iterator();
            while (fields.next()) |entry| {
                try out.objectField(entry.key_ptr.*);
                try renderNode(out, entry.value_ptr.*, false);
            }
        }
        try out.endObject();
        if (object.get("required")) |required| if (required == .array and required.array.items.len > 0) {
            try out.objectField("required");
            try out.write(required);
        };
        try out.objectField("additionalProperties");
        try out.write(if (object.get("additionalProperties")) |flag| flag.bool else false);
    }
    inline for (.{ "enum", "minimum", "maximum", "maxLength", "default" }) |keyword| {
        if (object.get(keyword)) |value| {
            try out.objectField(keyword);
            try out.write(value);
        }
    }
    if (object.get("items")) |items| {
        try out.objectField("items");
        try renderNode(out, items, false);
    }
    try out.endObject();
}

// ─── Validating arguments ────────────────────────────────────────────────

/// Whether `arguments` fit `schema` (which passed `check`); `words` names the
/// first argument that does not, the way a built-in tool's error does.
pub fn validate(schema: ?Value, arguments: Value, words: *Words) bool {
    const empty: Value = .{ .object = .empty };
    if (arguments != .object) {
        words.set("the arguments must be one JSON object", .{});
        return false;
    }
    return validateNode(schema orelse empty, arguments, "", words);
}

fn validateNode(node: Value, value: Value, path: []const u8, words: *Words) bool {
    const object = node.object;
    const kind: Kind = if (object.get("type")) |text| std.meta.stringToEnum(Kind, text.string).? else .object;
    const number = numberOf(value);
    const fits = switch (kind) {
        .string => value == .string,
        .boolean => value == .bool,
        .integer => number != null and @floor(number.?) == number.?,
        .number => number != null,
        .array => value == .array,
        .object => value == .object,
    };
    if (!fits) {
        if (path.len == 0) {
            words.set("the arguments must be {s}", .{article(kind)});
        } else words.set("argument \"{s}\" must be {s}", .{ path, article(kind) });
        return false;
    }
    if (object.get("enum")) |choices| {
        const matched = for (choices.array.items) |choice| {
            const same = switch (kind) {
                .string => std.mem.eql(u8, choice.string, value.string),
                else => numberOf(choice).? == number.?,
            };
            if (same) break true;
        } else false;
        if (!matched) {
            var list_buffer: [160]u8 = undefined;
            words.set("argument \"{s}\" must be one of {s}", .{ path, enumList(&list_buffer, choices.array.items) });
            return false;
        }
    }
    if (kind == .number or kind == .integer) {
        if (object.get("minimum")) |bound| if (number.? < numberOf(bound).?) {
            words.set("argument \"{s}\" must be at least {d}", .{ path, numberOf(bound).? });
            return false;
        };
        if (object.get("maximum")) |bound| if (number.? > numberOf(bound).?) {
            words.set("argument \"{s}\" must be at most {d}", .{ path, numberOf(bound).? });
            return false;
        };
    }
    if (kind == .string) if (object.get("maxLength")) |length| if (value.string.len > @as(usize, @intCast(length.integer))) {
        words.set("argument \"{s}\" must be at most {d} bytes", .{ path, length.integer });
        return false;
    };
    if (kind == .array) if (object.get("items")) |items| {
        for (value.array.items, 0..) |item, position| {
            var buffer: [128]u8 = undefined;
            const inner = std.fmt.bufPrint(&buffer, "{s}[{d}]", .{ path, position }) catch path;
            if (!validateNode(items, item, inner, words)) return false;
        }
    };
    if (kind == .object) {
        const properties: ?std.json.ObjectMap = if (object.get("properties")) |found| found.object else null;
        const open = if (object.get("additionalProperties")) |flag| flag.bool else false;
        // An argument the schema does not name first: `{"cuont": 2}` is a
        // typo to name, not a "missing count".
        if (!open) {
            var names = value.object.iterator();
            while (names.next()) |entry| {
                const declared = if (properties) |map| map.contains(entry.key_ptr.*) else false;
                if (declared) continue;
                var buffer: [128]u8 = undefined;
                const inner = if (path.len == 0) entry.key_ptr.* else std.fmt.bufPrint(&buffer, "{s}.{s}", .{ path, entry.key_ptr.* }) catch entry.key_ptr.*;
                var names_buffer: [160]u8 = undefined;
                words.set("unknown argument \"{s}\" (this tool takes {s})", .{ inner, propertyList(&names_buffer, properties) });
                return false;
            }
        }
        // A JSON null is an absent argument, so it does not satisfy `required`.
        if (object.get("required")) |required| if (required == .array) for (required.array.items) |name| {
            const given = value.object.get(name.string);
            if (given == null or given.? == .null) {
                if (path.len == 0) {
                    words.set("missing required argument \"{s}\"", .{name.string});
                } else words.set("missing required argument \"{s}.{s}\"", .{ path, name.string });
                return false;
            }
        };
        var fields = value.object.iterator();
        while (fields.next()) |entry| {
            var buffer: [128]u8 = undefined;
            const inner = if (path.len == 0) entry.key_ptr.* else std.fmt.bufPrint(&buffer, "{s}.{s}", .{ path, entry.key_ptr.* }) catch entry.key_ptr.*;
            const declared = if (properties) |map| map.get(entry.key_ptr.*) else null;
            if (declared) |child| {
                if (entry.value_ptr.* == .null) continue;
                if (!validateNode(child, entry.value_ptr.*, inner, words)) return false;
            }
        }
    }
    return true;
}

fn article(kind: Kind) []const u8 {
    return switch (kind) {
        .string => "a string",
        .number => "a number",
        .integer => "a whole number",
        .boolean => "true or false",
        .array => "a list",
        .object => "an object",
    };
}

fn enumList(buffer: []u8, choices: []const Value) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    for (choices, 0..) |choice, index| {
        if (index > 0) writer.writeAll(", ") catch break;
        switch (choice) {
            .string => |text| writer.print("\"{s}\"", .{text}) catch break,
            else => writer.print("{d}", .{numberOf(choice).?}) catch break,
        }
    }
    return writer.buffered();
}

fn propertyList(buffer: []u8, properties: ?std.json.ObjectMap) []const u8 {
    const map = properties orelse return "no arguments";
    if (map.count() == 0) return "no arguments";
    var writer = std.Io.Writer.fixed(buffer);
    var keys = map.iterator();
    var index: usize = 0;
    while (keys.next()) |entry| : (index += 1) {
        if (index > 0) writer.writeAll(", ") catch break;
        writer.writeAll(entry.key_ptr.*) catch break;
    }
    return writer.buffered();
}

test {
    _ = @import("tool_schema_tests.zig");
}
