//! **Real uses**: an answer's example is the smallest real use of a feature in
//! the games the engine ships — a scene's entity, a screen's widget, a script's
//! function — found in the files themselves when the question comes (never a written
//! snippet where a game has the thing).
//!
//! The games are the templates and example games (`templates.all`) and the
//! built-in packages (`packages/builtin.zig`), the bytes a new project is made
//! of, so a use here is one the template tests load, compile and play. Where no
//! game uses a feature the answer falls back to a recipe's example, which
//! `mcp/agent_recipes_tool_tests.zig` runs, then to a doc's code block, which
//! `knowhow_lua_tests.zig` compiles and `knowhow_tests.zig` loads.
const std = @import("std");
const templates = @import("../project/templates.zig");
const packages = @import("../packages/builtin.zig");
const recipes = @import("../project/agent_recipes.zig");
const entry_mod = @import("entry.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// One real use, cut to the lines that show it.
pub const Use = struct {
    /// `template platformer_game`, `package coins`, `recipe behaviours`, or the
    /// doc's path.
    owner: []const u8,
    /// The file in it; empty for a recipe's call and a doc's block.
    path: []const u8 = "",
    /// A script's line, from 1; 0 for a scene.
    line: u32 = 0,
    /// The entity, the function or the test it is in; empty when unnamed.
    in: []const u8 = "",
    /// The entity's other components: what the feature stands beside.
    beside: []const []const u8 = &.{},
    /// The component as JSON, or up to three lines of the script.
    text: []const u8,

    /// Whether a shipped game has it, rather than a recipe or a doc.
    pub fn fromGame(self: Use) bool {
        return std.mem.startsWith(u8, self.owner, "template ") or std.mem.startsWith(u8, self.owner, "package ");
    }
};

/// Every file of every shipped game: `callback(context, owner, path, contents)`.
pub fn eachFile(context: anytype, comptime callback: fn (@TypeOf(context), []const u8, []const u8, []const u8) error{OutOfMemory}!void) error{OutOfMemory}!void {
    inline for (templates.all) |template| {
        for (template.files) |file| try callback(context, "template " ++ template.name, file.path, file.contents);
    }
    inline for (packages.all) |package| {
        for (package.files) |file| try callback(context, "package " ++ package.name, file.path, file.contents);
    }
}

// ─── Components ─────────────────────────────────────────────────────────────

/// The smallest use of component `name` that sets `fields` (as many of them as
/// any use does), or null when nothing shows it: the fields it sets to
/// something other than `properties`' default (its JSON Schema's). `blocks`
/// are the docs' code.
pub fn component(arena: Allocator, name: []const u8, properties: ?std.json.ObjectMap, fields: []const []const u8, blocks: []const entry_mod.Block) error{OutOfMemory}!?Use {
    var finder: ComponentFinder = .{ .arena = arena, .name = name, .fields = fields, .properties = properties, .quoted = try std.fmt.allocPrint(arena, "\"{s}\"", .{name}) };
    try eachFile(&finder, ComponentFinder.file);
    if (finder.best) |found| return found;
    inline for (recipes.all) |recipe| {
        for (recipe.files) |example| try finder.file("recipe " ++ recipe.key, example.path, example.text);
        for (recipe.example) |step| try finder.json("recipe " ++ recipe.key, "", step.args);
    }
    if (finder.best) |found| return found;
    for (blocks) |block| {
        if (!std.mem.eql(u8, block.language, "json")) continue;
        try finder.json(block.path, "", block.text);
        if (finder.best) |*found| {
            if (found.line == 0 and std.mem.eql(u8, found.owner, block.path)) found.line = block.line;
        }
    }
    return finder.best;
}

const ComponentFinder = struct {
    arena: Allocator,
    name: []const u8,
    quoted: []const u8,
    fields: []const []const u8,
    properties: ?std.json.ObjectMap,
    best: ?Use = null,
    best_fields: usize = 0,

    fn file(self: *ComponentFinder, owner: []const u8, path: []const u8, contents: []const u8) error{OutOfMemory}!void {
        if (std.mem.endsWith(u8, path, ".json")) try self.json(owner, path, contents);
    }

    fn json(self: *ComponentFinder, owner: []const u8, path: []const u8, text: []const u8) error{OutOfMemory}!void {
        if (std.mem.indexOf(u8, text, self.quoted) == null) return;
        const options: std.json.ParseOptions = .{ .parse_numbers = false };
        const value = std.json.parseFromSliceLeaky(Value, self.arena, text, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A doc shows a component as one member: `"Door": { … }`.
            else => std.json.parseFromSliceLeaky(Value, self.arena, try std.fmt.allocPrint(self.arena, "{{{s}}}", .{text}), options) catch |inner| switch (inner) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            },
        };
        try self.walk(owner, path, value, "", null);
    }

    /// `entity` is the name of the object the walk is inside, `siblings` the
    /// components beside this one.
    fn walk(self: *ComponentFinder, owner: []const u8, path: []const u8, value: Value, entity: []const u8, siblings: ?std.json.ObjectMap) error{OutOfMemory}!void {
        switch (value) {
            .array => |array| for (array.items) |item| try self.walk(owner, path, item, entity, null),
            .object => |object| {
                const named = if (object.get("name")) |text| (if (text == .string) text.string else entity) else entity;
                // A `set_component` call names its component beside its fields.
                if (object.get("component")) |asked| if (asked == .string and std.mem.eql(u8, asked.string, self.name)) {
                    for ([_][]const u8{ "value", "fields", "data" }) |key| {
                        if (object.get(key)) |fields| try self.take(owner, path, fields, named, null);
                    }
                };
                var members = object.iterator();
                while (members.next()) |member| {
                    if (std.mem.eql(u8, member.key_ptr.*, self.name)) {
                        try self.take(owner, path, member.value_ptr.*, named, siblings);
                    } else {
                        const components = if (std.mem.eql(u8, member.key_ptr.*, "components") and member.value_ptr.* == .object) member.value_ptr.object else null;
                        try self.walk(owner, path, member.value_ptr.*, named, components);
                    }
                }
            },
            else => {},
        }
    }

    fn isDefault(self: *const ComponentFinder, field: []const u8, given: Value) bool {
        // A table with no rows is one nobody filled.
        if (given == .array and given.array.items.len == 0) return true;
        const properties = self.properties orelse return false;
        const described = properties.get(field) orelse return false;
        if (described != .object) return false;
        return same(given, described.object.get("default") orelse return false);
    }

    fn take(self: *ComponentFinder, owner: []const u8, path: []const u8, value: Value, entity: []const u8, siblings: ?std.json.ObjectMap) error{OutOfMemory}!void {
        if (value != .object) return;
        var set: std.json.ObjectMap = .empty;
        for (value.object.keys(), value.object.values()) |field, given| {
            if (!self.isDefault(field, given)) try set.put(self.arena, field, given);
        }
        // `{}` shows nothing.
        if (set.count() == 0) return;
        var matched: usize = 0;
        for (self.fields) |field| matched += @intFromBool(set.contains(field));
        const text = try std.json.Stringify.valueAlloc(self.arena, Value{ .object = set }, .{});
        if (self.best) |best| {
            if (matched < self.best_fields) return;
            if (matched == self.best_fields and text.len >= best.text.len) return;
        }
        var beside: std.ArrayList([]const u8) = .empty;
        if (siblings) |others| for (others.keys()) |other| {
            if (!std.mem.eql(u8, other, self.name)) try beside.append(self.arena, other);
        };
        self.best_fields = matched;
        self.best = .{ .owner = owner, .path = path, .in = entity, .beside = beside.items, .text = text };
    }
};

/// Whether two JSON values say the same: numbers by value, whatever way they
/// are written (`1` and `1.0`).
fn same(left: Value, right: Value) bool {
    if (numberOf(left)) |a| return if (numberOf(right)) |b| a == b else false;
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .null => true,
        .bool => |on| on == right.bool,
        .string => |text| std.mem.eql(u8, text, right.string),
        .array => |array| array.items.len == right.array.items.len and for (array.items, right.array.items) |a, b| {
            if (!same(a, b)) break false;
        } else true,
        // Only an empty object is worth calling equal.
        .object => |object| object.count() == 0 and right.object.count() == 0,
        else => false,
    };
}

fn numberOf(value: Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

// ─── Scripts and play tests ─────────────────────────────────────────────────

/// Lines an example of a script shows.
const shown_lines = 3;

/// The smallest use of a script function (`zigame.physics.raycast`,
/// `self:get`, `t.press`, `on_start`): the call in the shortest function or
/// test that makes it, with the lines around it.
pub fn function(arena: Allocator, name: []const u8, blocks: []const entry_mod.Block) error{OutOfMemory}!?Use {
    const needle: []const u8 = if (std.mem.startsWith(u8, name, "self:"))
        // Any handle has the method, whatever it is called.
        try std.fmt.allocPrint(arena, ":{s}(", .{name["self:".len..]})
    else if (std.mem.startsWith(u8, name, "on_"))
        try std.fmt.allocPrint(arena, "function {s}(", .{name})
    else if (std.mem.startsWith(u8, name, "self."))
        name
    else
        try std.fmt.allocPrint(arena, "{s}(", .{name});
    var finder: CallFinder = .{ .arena = arena, .needle = needle };
    try eachFile(&finder, CallFinder.file);
    if (finder.best) |found| return found;
    inline for (recipes.all) |recipe| {
        for (recipe.files) |example| {
            if (example.copy_of.len == 0) try finder.file("recipe " ++ recipe.key, example.path, example.text);
        }
    }
    if (finder.best) |found| return found;
    for (blocks) |block| {
        if (!std.mem.eql(u8, block.language, "lua")) continue;
        try finder.script(block.path, "", block.text, block.line - 1);
    }
    return finder.best;
}

const CallFinder = struct {
    arena: Allocator,
    needle: []const u8,
    best: ?Use = null,
    best_lines: usize = 0,

    fn file(self: *CallFinder, owner: []const u8, path: []const u8, contents: []const u8) error{OutOfMemory}!void {
        if (std.mem.endsWith(u8, path, ".lua")) try self.script(owner, path, contents, 0);
    }

    fn script(self: *CallFinder, owner: []const u8, path: []const u8, text: []const u8, lines_above: u32) error{OutOfMemory}!void {
        if (std.mem.indexOf(u8, text, self.needle) == null) return;
        var lines: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, text, '\n');
        while (split.next()) |line| try lines.append(self.arena, std.mem.trimEnd(u8, line, "\r"));
        for (lines.items, 0..) |line, at| {
            if (!calls(line, self.needle)) continue;
            const around = enclosing(lines.items, at);
            const size = around.end - around.start;
            if (self.best != null and size >= self.best_lines) continue;
            self.best_lines = size;
            self.best = .{
                .owner = owner,
                .path = path,
                .line = @intCast(lines_above + at + 1),
                .in = scopeName(lines.items[around.start]),
                .text = try excerpt(self.arena, lines.items[around.start..around.end], at - around.start),
            };
        }
    }
};

/// Whether `line` has the call outside a comment, as a whole name.
fn calls(line: []const u8, needle: []const u8) bool {
    const at = std.mem.indexOf(u8, line, needle) orelse return false;
    if (std.mem.indexOf(u8, line[0..at], "--") != null) return false;
    if (at == 0 or needle[0] == ':') return true;
    const before = line[at - 1];
    return !std.ascii.isAlphanumeric(before) and before != '_' and before != '.' and before != ':';
}

const Span = struct { start: usize, end: usize };

/// The top-level function or test around line `at`: from the nearest line at
/// the margin above it to the next line at the margin; the whole run of
/// statements for code outside any.
fn enclosing(lines: []const []const u8, at: usize) Span {
    var start = at;
    while (start > 0 and !atMargin(lines[start])) start -= 1;
    var end = at + 1;
    while (end < lines.len and !(atMargin(lines[end]) and end > at)) end += 1;
    // The closing `end` belongs to it.
    if (end < lines.len and std.mem.startsWith(u8, lines[end], "end")) end += 1;
    return .{ .start = start, .end = end };
}

fn atMargin(line: []const u8) bool {
    return line.len != 0 and line[0] != ' ' and line[0] != '\t';
}

/// `on_update` of `function on_update(self, dt)`, a test's name; empty for a
/// line that opens neither.
fn scopeName(line: []const u8) []const u8 {
    for ([_][]const u8{ "local function ", "function " }) |keyword| {
        if (!std.mem.startsWith(u8, line, keyword)) continue;
        const rest = line[keyword.len..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, '(') orelse rest.len];
    }
    if (std.mem.startsWith(u8, line, "test(\"")) {
        const rest = line["test(".len..];
        return rest[0 .. (std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse rest.len - 1) + 1];
    }
    return "";
}

/// Up to `shown_lines` lines of `scope` around line `at`, without blank and
/// comment lines, their shared margin taken off.
fn excerpt(arena: Allocator, scope: []const []const u8, at: usize) error{OutOfMemory}![]const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    var before: usize = at;
    while (before > 0) {
        before -= 1;
        if (shows(scope[before])) {
            // The scope's own first line is already named.
            if (before != 0) try kept.append(arena, scope[before]);
            break;
        }
    }
    try kept.append(arena, scope[at]);
    var after = at + 1;
    while (after < scope.len and kept.items.len < shown_lines) : (after += 1) {
        if (shows(scope[after]) and !std.mem.eql(u8, std.mem.trim(u8, scope[after], " )"), "end")) try kept.append(arena, scope[after]);
    }
    var margin: usize = std.math.maxInt(usize);
    for (kept.items) |line| margin = @min(margin, std.mem.indexOfNone(u8, line, " \t") orelse 0);
    var out: std.ArrayList(u8) = .empty;
    for (kept.items, 0..) |line, index| {
        if (index > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line[margin..]);
    }
    return out.items;
}

fn shows(line: []const u8) bool {
    const bare = std.mem.trim(u8, line, " \t");
    return bare.len != 0 and !std.mem.startsWith(u8, bare, "--");
}
