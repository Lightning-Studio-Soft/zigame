//! **A screen shader ends** (docs/RENDERING.md → "Screen shaders"). A ray march whose step comes to nothing goes on
//! for ever, and a graphics card that is held so long is lost to the whole program, the editor with it. So each loop
//! that isn't seen to end by itself counts its steps, all of them for one pixel together, and is left at `most`.
//!
//! A `for` over a few numbers stays as it is written, and its steps are added at once before it: the old compiler of
//! Direct3D 12 unrolls it, which it no longer can with a second way out, and refuses a derivative in it then. Nothing is
//! counted in a browser: that has a guard of its own, and its compiler takes a texture's plain read only where every
//! pixel comes the same way.
const std = @import("std");
const wgsl = @import("wgsl.zig");

const Allocator = std.mem.Allocator;

/// Steps of one pixel. A march of 100 with 100 more towards the light at each is 10,000.
pub const most = 16_384;
/// A `for` that stays as it is has no more, the loops in it included.
const most_as_written = 1024;
/// And no more loops around each other.
const most_nested = 4;
/// It goes between numbers no further from zero, by no smaller a step. An f32 still tells each step from the next then,
/// and no whole number goes round past its last one.
const furthest = 65_536;
const shortest_step = 1.0 / 64.0;

pub const counter = "zigame_steps";
/// Stands before the file.
pub const declaration = "var<private> " ++ counter ++ ": u32;\n";
const guard = std.fmt.comptimePrint(" {s} += 1u; if ({s} > {d}u) {{ break; }}", .{ counter, counter, most });

/// `source` with the count in its loops, each on its own line, so a compiler's line numbers are the file's.
pub fn counted(arena: Allocator, source: []const u8) error{OutOfMemory}![]const u8 {
    const file: File = try .of(arena, source);
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var has_guard = false;
    // Where the statement at hand begins: an attribute may stand before its `for`.
    var statement: usize = 0;
    var tokens: wgsl.Tokens = .{ .text = source };
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) break;
        if (token.is("{") or token.is("}") or token.is(";")) statement = token.at + 1;
        const is_for = token.is("for");
        if (!is_for and !token.is("loop") and !token.is("while")) continue;
        if (is_for) {
            var ahead = tokens;
            var around: [most_nested][]const u8 = undefined;
            if (file.stepsOf(&ahead, &around, 0)) |steps| if (steps <= most_as_written) {
                try out.appendSlice(arena, source[copied..statement]);
                try out.print(arena, " {s} += {d}u;", .{ counter, @as(u32, @intFromFloat(@ceil(steps))) });
                copied = statement;
                tokens = ahead;
                statement = tokens.at;
                continue;
            };
        }
        // Its body begins at the first brace: neither a head nor an attribute holds one.
        const body = while (true) {
            const each = tokens.next();
            if (each.kind == .end) return source;
            if (each.is("{")) break each.at + 1;
        };
        try out.appendSlice(arena, source[copied..body]);
        try out.appendSlice(arena, guard);
        copied = body;
        statement = body;
        has_guard = true;
    }
    // Nobody reads the count.
    if (!has_guard) return source;
    try out.appendSlice(arena, source[copied..]);
    return out.items;
}

/// As the file writes it.
const Number = struct {
    value: f64,
    /// Of a type that has nothing below zero, or of one that isn't known.
    is_unsigned: bool = false,
};

const File = struct {
    /// Those that are a plain number, by a name that nothing else in the file has.
    constants: std.StringHashMapUnmanaged(Number) = .empty,
    functions: std.StringHashMapUnmanaged(void) = .empty,

    fn of(arena: Allocator, source: []const u8) error{OutOfMemory}!File {
        var self: File = .{};
        const named = try timesNamed(arena, source);
        var declared: wgsl.Declarations = .{ .tokens = .{ .text = source } };
        while (declared.next()) |each| switch (each.kind) {
            .function => try self.functions.put(arena, each.name, {}),
            .constant => {
                if (named.get(each.name) != 1) continue;
                var tokens: wgsl.Tokens = .{ .text = each.detail };
                const is_unsigned = skipType(&tokens);
                if (!tokens.next().is("=")) continue;
                const value = tokens.next();
                const rest = tokens.next();
                if (value.kind != .number or !(rest.is(";") or rest.kind == .end)) continue;
                var number_of = parsed(value.text) orelse continue;
                if (is_unsigned) number_of.is_unsigned = true;
                try self.constants.put(arena, each.name, number_of);
            },
            else => {},
        };
        return self;
    }

    /// How many steps `for (var i = 0; i < 16; i++) { … }` takes, all loops in it counted: from a number to a number,
    /// and nothing else touches `i`. Null when that can't be seen. `tokens` go from behind the word `for` past its body.
    /// `around` holds the variables of the `nested` loops it is in, which it mustn't touch either.
    fn stepsOf(self: *const File, tokens: *wgsl.Tokens, around: *[most_nested][]const u8, nested: usize) ?f64 {
        if (nested == most_nested) return null;
        if (!tokens.next().is("(") or !tokens.next().is("var")) return null;
        const name = tokens.next();
        if (name.kind != .word) return null;
        around[nested] = name.text;
        const is_unsigned = skipType(tokens);
        if (!tokens.next().is("=")) return null;
        const from = self.number(tokens) orelse return null;
        if (!tokens.next().is(";") or !tokens.next().is(name.text)) return null;
        const compared = tokens.next();
        const is_up = compared.is("<");
        if (!is_up and !compared.is(">")) return null;
        const has_last = tokens.peek().is("=");
        if (has_last) _ = tokens.next();
        const to = self.number(tokens) orelse return null;
        if (!tokens.next().is(";") or !tokens.next().is(name.text)) return null;
        const sign = tokens.next();
        if (!sign.is(if (is_up) "+" else "-")) return null;
        const second = tokens.next();
        const by: Number = if (second.is(sign.text)) .{ .value = 1 } else if (second.is("=")) self.number(tokens) orelse return null else return null;
        if (!tokens.next().is(")") or !tokens.next().is("{")) return null;
        if (@abs(from.value) > furthest or @abs(to.value) > furthest or !(by.value >= shortest_step) or by.value > furthest) return null;
        const way = if (is_up) to.value - from.value else from.value - to.value;
        const steps = @max(if (has_last) @floor(way / by.value) + 1 else @ceil(way / by.value), 0);
        // `i >= 0u` is always true, and `i > 0u` may be with a longer step than one.
        const may_wrap = is_unsigned or from.is_unsigned or to.is_unsigned or by.is_unsigned;
        if (!is_up and may_wrap and from.value - steps * by.value < 0) return null;

        var within: f64 = 1;
        var depth: usize = 1;
        var before: []const u8 = "{";
        // Ahead of the brackets it stands in: `&(i)`.
        var outside: []const u8 = "{";
        while (depth > 0) {
            const token = tokens.next();
            defer {
                before = token.text;
                if (!token.is("(")) outside = token.text;
            }
            if (token.kind == .end or token.is("loop") or token.is("while")) return null;
            if (token.is("for")) {
                within += self.stepsOf(tokens, around, nested + 1) orelse return null;
                continue;
            }
            if (token.is("{")) depth += 1;
            if (token.is("}")) depth -= 1;
            // One of the file's own may hold a loop.
            if (self.functions.contains(token.text) and tokens.peek().is("(")) return null;
            if (token.kind != .word or std.mem.eql(u8, before, ".")) continue;
            for (around[0 .. nested + 1]) |variable| if (token.is(variable) and isChanged(before, outside, tokens.*)) return null;
        }
        return steps * within;
    }

    /// A number as it is written, or a `const` of the file that is one.
    fn number(self: *const File, tokens: *wgsl.Tokens) ?Number {
        var token = tokens.next();
        const is_negative = token.is("-");
        if (is_negative) token = tokens.next();
        var value = switch (token.kind) {
            .number => parsed(token.text),
            .word => self.constants.get(token.text),
            else => null,
        } orelse return null;
        if (is_negative) value.value = -value.value;
        return value;
    }
};

/// How often each name is given to something: a constant, a variable, a parameter, a field.
fn timesNamed(arena: Allocator, source: []const u8) error{OutOfMemory}!std.StringHashMapUnmanaged(u32) {
    var named: std.StringHashMapUnmanaged(u32) = .empty;
    var tokens: wgsl.Tokens = .{ .text = source };
    var is_next = false;
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) return named;
        if (token.kind == .word and (is_next or tokens.peek().is(":"))) {
            const times = try named.getOrPutValue(arena, token.text, 0);
            times.value_ptr.* += 1;
        }
        is_next = token.is("const") or token.is("override") or token.is("let") or token.is("var");
        if (token.is("var") and tokens.peek().is("<")) {
            _ = tokens.next();
            _ = tokens.skipPast("<", ">");
        }
    }
}

/// Whether a loop's own variable, `before` ahead of it, `outside` ahead of its brackets and `rest` behind, may be
/// another after this:
/// `i = …`, `i += …`, `i++`, `(i) = …`, `&i`, or a second `i`. Not `i == …` or `i + …`.
fn isChanged(before: []const u8, outside: []const u8, rest: wgsl.Tokens) bool {
    if (std.mem.eql(u8, outside, "&")) return true;
    for ([_][]const u8{ "var", "let", "const" }) |word| if (std.mem.eql(u8, before, word)) return true;
    var after = rest;
    var first = after.next();
    if (std.mem.eql(u8, before, "(")) while (first.is(")")) {
        first = after.next();
    };
    const second = after.next();
    if (first.is("=")) return !second.is("=");
    if (first.kind != .mark or second.at != first.at + 1) return false;
    if (second.is("=")) return !first.is("<") and !first.is(">") and !first.is("!");
    if (first.is("+") or first.is("-")) return second.is(first.text);
    return (first.is("<") or first.is(">")) and second.is(first.text) and after.next().is("=");
}

/// Past `: i32`, where one stands. Whether the type may have nothing below zero.
fn skipType(tokens: *wgsl.Tokens) bool {
    if (!tokens.peek().is(":")) return false;
    _ = tokens.next();
    const name = tokens.next();
    return !name.is("i32") and !name.is("f32");
}

fn parsed(text: []const u8) ?Number {
    if (std.ascii.startsWithIgnoreCase(text, "0x")) return null;
    const value = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, text, "iufh")) catch return null;
    return .{ .value = value, .is_unsigned = std.mem.endsWith(u8, text, "u") };
}

test {
    _ = @import("shader_steps_tests.zig");
}
