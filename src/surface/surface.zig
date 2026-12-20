//! **The engine's public surface, as text** (docs/PROJECT_FORMAT.md -> "What a
//! version promises"): everything a project, a script, a command line or an
//! agent can name, one fact a line, so a change that takes something away is a
//! failed test and not a broken game.
//!
//! A line is `<kind> <name>` and then tab-separated `key=value` attributes:
//!
//!     field Transform.position  type=array  default=[0,0,0]
//!     arg set_theme.dir  type=string  required=true
//!
//! - `component` / `field`: the Component Registry, through the same JSON Schema
//!   `get_schema` answers with;
//! - `tool` / `arg`: the MCP tool table and each tool's arguments;
//! - `command` / `flag`: `zigame --help`'s usage lines;
//! - `lua`: what a script's environment holds (`scripting/lua_names.zig`);
//! - `project`: the keys of `project.json`;
//! - `format` / `abi`: the numbers written into files and checked at load.
//!
//! What each release had is frozen in `releases.zig`; `compare.zig` says what a
//! newer engine may and may not change. Titles, descriptions, categories and
//! editor ranges are not here: they may change at any time.
const std = @import("std");
const api = @import("../ops/api.zig");
const args = @import("../cli/args.zig");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const manifest = @import("../project/manifest.zig");
const schema = @import("../schema/schema.zig");
const serialization = @import("../scene/serialization.zig");
const sdk = @import("../native/sdk.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;

pub const Error = error{ OutOfMemory, BadSchema };

/// This engine's surface but for Lua's part, which needs a running script
/// runtime: `whole` adds it. Sorted lines; caller frees.
pub fn declared(allocator: Allocator) Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    writeDeclared(arena, &out.writer) catch |err| return switch (err) {
        error.BadSchema => error.BadSchema,
        else => error.OutOfMemory,
    };
    return sortedLines(allocator, out.written());
}

/// `declared` and Lua's lines (`lua_names.write`'s text), sorted. Caller frees.
pub fn whole(allocator: Allocator, lua_lines: []const u8) Error![]u8 {
    const rest = try declared(allocator);
    defer allocator.free(rest);
    const both = try std.mem.concat(allocator, u8, &.{ rest, lua_lines });
    defer allocator.free(both);
    return sortedLines(allocator, both);
}

fn writeDeclared(arena: Allocator, writer: *Writer) (Error || Writer.Error)!void {
    var registry = component_registry.ComponentRegistry.init(arena);
    components.registerBuiltins(&registry) catch return error.OutOfMemory;
    for (registry.allMetas()) |*meta| {
        const text = try schema.componentSchema(arena, meta);
        try writeSchema(arena, writer, .{ .root = "component", .part = "field" }, meta.name, text);
    }
    for (api.tools) |tool| {
        try writeSchema(arena, writer, .{ .root = "tool", .part = "arg" }, tool.name, tool.input_schema);
    }
    for (args.usage_lines) |line| try writeUsage(arena, writer, line.syntax);
    try writeStruct(writer, manifest.Manifest, "");
    try writer.print("format scene\tversion={d}\n", .{serialization.scene_version});
    try writer.print("abi native\tversion={d}\n", .{sdk.abi_version});
}

/// The lines of `text`, sorted, each once, with a final newline. Caller frees.
pub fn sortedLines(allocator: Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var split = std.mem.tokenizeScalar(u8, text, '\n');
    while (split.next()) |line| try lines.append(allocator, line);
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var last: []const u8 = "";
    for (lines.items) |line| {
        if (std.mem.eql(u8, line, last)) continue;
        last = line;
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

// ─── Components and tools: a JSON Schema, flattened ──────────────────────────

const Kinds = struct { root: []const u8, part: []const u8 };

fn writeSchema(arena: Allocator, writer: *Writer, kinds: Kinds, name: []const u8, text: []const u8) (Error || Writer.Error)!void {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return error.BadSchema;
    if (parsed != .object) return error.BadSchema;
    try writer.print("{s} {s}\n", .{ kinds.root, name });
    try writeMembers(arena, writer, kinds.part, name, parsed.object);
}

/// A line for each of `object`'s properties, and under it for each of theirs.
fn writeMembers(arena: Allocator, writer: *Writer, kind: []const u8, path: []const u8, object: std.json.ObjectMap) (Error || Writer.Error)!void {
    const properties = object.get("properties") orelse return;
    if (properties != .object) return error.BadSchema;
    var entries = properties.object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* != .object) return error.BadSchema;
        const child = entry.value_ptr.object;
        const child_path = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, entry.key_ptr.* });
        try writer.print("{s} {s}", .{ kind, child_path });
        try writeAttributes(writer, child);
        if (isRequired(object, entry.key_ptr.*)) try writer.writeAll("\trequired=true");
        try writer.writeByte('\n');
        try writeMembers(arena, writer, kind, child_path, child);
        const items = child.get("items") orelse continue;
        if (items != .object) return error.BadSchema;
        const item_path = try std.fmt.allocPrint(arena, "{s}[]", .{child_path});
        try writer.print("{s} {s}", .{ kind, item_path });
        try writeAttributes(writer, items.object);
        try writer.writeByte('\n');
        try writeMembers(arena, writer, kind, item_path, items.object);
    }
}

fn isRequired(object: std.json.ObjectMap, name: []const u8) bool {
    const required = object.get("required") orelse return false;
    if (required != .array) return false;
    for (required.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, name)) return true;
    }
    return false;
}

/// The keywords that say what a value may be, under the names `compare.zig`
/// has a rule for.
const keywords = [_]struct { json: []const u8, attribute: []const u8 }{
    .{ .json = "type", .attribute = "type" },
    .{ .json = "enum", .attribute = "values" },
    .{ .json = "minimum", .attribute = "min" },
    .{ .json = "maximum", .attribute = "max" },
    .{ .json = "minLength", .attribute = "min_length" },
    .{ .json = "maxLength", .attribute = "max_length" },
    .{ .json = "minItems", .attribute = "min_items" },
    .{ .json = "maxItems", .attribute = "max_items" },
    .{ .json = "default", .attribute = "default" },
};

fn writeAttributes(writer: *Writer, object: std.json.ObjectMap) Writer.Error!void {
    for (keywords) |keyword| {
        const value = object.get(keyword.json) orelse continue;
        try writer.print("\t{s}=", .{keyword.attribute});
        // `type` and `enum` are lists of what is accepted: `a|b`.
        const is_list = value == .array and !std.mem.eql(u8, keyword.json, "default");
        if (is_list) {
            for (value.array.items, 0..) |item, index| {
                if (index != 0) try writer.writeByte('|');
                try writePlain(writer, item);
            }
        } else if (std.mem.eql(u8, keyword.json, "default")) {
            try std.json.Stringify.value(value, .{}, writer);
        } else try writePlain(writer, value);
    }
}

fn writePlain(writer: *Writer, value: Value) Writer.Error!void {
    if (value == .string) return writer.writeAll(value.string);
    try std.json.Stringify.value(value, .{}, writer);
}

// ─── The command line: `zigame --help`'s usage lines ─────────────────────────

/// A usage line's commands and their flags. `zigame scene <dir> move|rotate
/// <id> [--absolute] [--space world|local]` is `command scene move`, `command
/// scene rotate` and, for each, `flag scene move --absolute` and `--space`
/// with the words it takes.
fn writeUsage(arena: Allocator, writer: *Writer, syntax: []const u8) (Error || Writer.Error)!void {
    const prefix = "zigame ";
    if (!std.mem.startsWith(u8, syntax, prefix)) return;
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(arena, "");
    // `zigame drive <file> status | send <text>`: a pipe with room around it
    // separates whole commands, which share what came before the first action.
    var shared: []const u8 = "";
    var in_command = true;
    var tokens = std.mem.tokenizeScalar(u8, syntax[prefix.len..], ' ');
    var depth: usize = 0;
    var flag: ?[]const u8 = null;
    while (tokens.next()) |raw| {
        const depth_before = depth;
        for (raw) |char| switch (char) {
            '[', '(' => depth += 1,
            ']', ')' => depth -|= 1,
            else => {},
        };
        const closes = std.mem.indexOfAny(u8, raw, "])") != null;
        defer if (closes) {
            flag = null;
        };
        const token = std.mem.trim(u8, raw, "[]()");
        if (std.mem.eql(u8, raw, "|")) {
            flag = null;
            if (depth_before == 0) {
                paths.clearRetainingCapacity();
                try paths.append(arena, shared);
                in_command = true;
            }
            continue;
        }
        if (isFlag(token)) {
            in_command = false;
            flag = token;
            for (paths.items) |path| try writer.print("flag {s} {s}\n", .{ path, token });
            continue;
        }
        if (!isWord(token)) continue;
        if (flag) |name| {
            // `--space world|local`: the words that flag takes.
            for (paths.items) |path| try writer.print("flag {s} {s}\tvalues={s}\n", .{ path, name, token });
            continue;
        }
        // `[editor]`, the command a bare `zigame` runs, is the one optional word.
        if (!in_command or (depth_before != 0 or depth != 0) or
            (raw[0] == '[' and paths.items[0].len != 0)) continue;
        var next: std.ArrayList([]const u8) = .empty;
        for (paths.items) |path| {
            var words = std.mem.splitScalar(u8, token, '|');
            while (words.next()) |word| {
                try next.append(arena, if (path.len == 0) word else try std.fmt.allocPrint(arena, "{s} {s}", .{ path, word }));
            }
        }
        paths = next;
        if (shared.len == 0) shared = paths.items[0];
        for (paths.items) |path| try writer.print("command {s}\n", .{path});
    }
}

/// `--absolute` or `-h`, and not the `->` of a line that says what comes out.
fn isFlag(token: []const u8) bool {
    const name = std.mem.trimStart(u8, token, "-");
    return name.len != 0 and name.len < token.len and std.ascii.isAlphabetic(name[0]);
}

/// `move` or `move|rotate`, and not a `<placeholder>`, an `N` or a path.
fn isWord(token: []const u8) bool {
    if (token.len == 0 or !std.ascii.isLower(token[0])) return false;
    for (token) |char| switch (char) {
        'a'...'z', '0'...'9', '_', '-', '|' => {},
        else => return false,
    };
    return true;
}

// ─── project.json ────────────────────────────────────────────────────────────

/// A line for each field of a settings struct, and under it for each of its.
fn writeStruct(writer: *Writer, comptime T: type, comptime path: []const u8) Writer.Error!void {
    @setEvalBranchQuota(20_000);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        const field_path = path ++ name;
        try writer.print("project {s}\ttype={s}", .{ field_path, comptime jsonType(Field) });
        const Inner = Unwrapped(Field);
        if (@typeInfo(Inner) == .@"enum") {
            for (@typeInfo(Inner).@"enum".field_names, 0..) |variant, index| {
                try writer.print("{s}{s}", .{ if (index == 0) "\tvalues=" else "|", variant });
            }
        }
        // A struct's own lines carry its defaults. The engine's version is not
        // one: it is what this file is named after.
        if (comptime !isPlainStruct(Inner) and !std.mem.eql(u8, field_path, "engine")) {
            if (comptime defaultOf(T, name)) |default| {
                try writer.writeAll("\tdefault=");
                try std.json.Stringify.value(default, .{}, writer);
            }
        }
        try writer.writeByte('\n');
        if (comptime isPlainStruct(Inner)) try writeStruct(writer, Inner, field_path ++ ".");
    }
}

fn defaultOf(comptime T: type, comptime name: []const u8) ?@FieldType(T, name) {
    const info = @typeInfo(T).@"struct";
    for (info.field_names, 0..) |field_name, index| {
        if (std.mem.eql(u8, field_name, name)) return info.field_attrs[index].defaultValue(info.field_types[index]);
    }
    unreachable;
}

fn Unwrapped(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |optional| Unwrapped(optional.child),
        else => T,
    };
}

/// A struct whose fields are its keys: not a JSON value kept raw, nor a map.
fn isPlainStruct(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and !std.meta.hasFn(T, "jsonParse");
}

fn jsonType(comptime T: type) []const u8 {
    const Inner = Unwrapped(T);
    if (Inner == Value) return "any";
    return switch (@typeInfo(Inner)) {
        .bool => "boolean",
        .int => "integer",
        .float => "number",
        .@"enum" => "string",
        .@"struct" => "object",
        .pointer => |pointer| if (pointer.child == u8) "string" else "array",
        .array, .vector => "array",
        else => @compileError("project.json: no JSON type for " ++ @typeName(Inner)),
    };
}

test {
    _ = @import("compare.zig");
    _ = @import("surface_tests.zig");
    _ = @import("whole.zig");
}
