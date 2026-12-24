//! **A line with values in it** (docs/UI.md -> "Bindings", "Lists"):
//!
//! ```
//! "{item.price:,} gold"   a value of the row a list's template is drawn for
//! "{index}."              that row's place, from 1
//! "{coins:k}"             whatever the host answers to: a variable, {level.name}
//! "{item.price * 2:,}"    a sum of them (`Terms`)
//! ```
//!
//! **One pass, and that is the point.** What a value holds is written as it is and
//! never read again as a line: a player who calls themselves `{gold}` or `@quit`
//! is shown by that name, and shows nobody anything else.
//!
//! A name nobody answers to stays exactly as written, so a typo is seen on the
//! screen (`zigame check` names it too). A value the ROW lacks is nothing at all:
//! rows differ, and a sword has no charges.
const std = @import("std");
const data = @import("data.zig");
const strings_mod = @import("strings.zig");
const motions = @import("motions.zig");
const button_prompt = @import("button_prompt.zig");
const variables = @import("../components/variables.zig");

const Writer = std.Io.Writer;

/// Whoever knows the names that are not the row's.
pub const Outside = struct {
    ctx: *anyopaque,
    /// The value called `name`, its words written into `buffer`; null for a name
    /// it does not know.
    lookup: *const fn (ctx: *anyopaque, name: []const u8, buffer: []u8) ?data.Value,
    /// The same as a number, for a name `lookup` answers in words (`70%`); null
    /// for every other name.
    number: ?*const fn (ctx: *anyopaque, name: []const u8) ?f64 = null,

    pub fn find(self: Outside, name: []const u8, buffer: []u8) ?data.Value {
        return self.lookup(self.ctx, name, buffer);
    }
};

/// What a line's names mean where it is shown.
pub const Scope = struct {
    row: ?*const data.Row = null,
    /// The row's place among the rows shown, from 0.
    index: usize = 0,
    outside: ?Outside = null,
    strings: ?*const strings_mod.Table = null,
    /// The line is read for `[b]` and its like once it is written, so a `[` in a
    /// value is doubled (`{item.text:rich}` says the value may carry them).
    rich: bool = false,
    /// What `{link}` says, while a link is what the line is about, and `{menu}`, while a
    /// line of a menu was taken.
    link: ?[]const u8 = null,
    menu: ?[]const u8 = null,
    /// The row this one is compared with, `{other.damage}`; when there is none, a line
    /// that `compares` says nothing in its place.
    other: ?*const data.Row = null,
    compares: bool = false,
    /// What is in the hand, `{drag.name}`, while something is (`carry.zig`).
    drag: ?*const data.Row = null,
    /// The numbers of a widget that has one that runs to what it is (`motions.zig`).
    counts: ?*const motions.Counter = null,

    /// The value a name has here, or what a sum of names comes to; null when nobody
    /// knows one of them.
    pub fn value(self: *const Scope, name: []const u8, buffer: []u8) ?data.Value {
        return self.named(name, buffer) orelse self.sumOf(name, buffer);
    }

    fn named(self: *const Scope, name: []const u8, buffer: []u8) ?data.Value {
        if (self.row) |row| {
            if (std.mem.eql(u8, name, "index")) return .{ .number = @floatFromInt(self.index + 1) };
            if (std.mem.eql(u8, name, "item")) return row.get("value");
            if (std.mem.startsWith(u8, name, "item.")) return ofRow(row, name, "item.");
        }
        if (self.link) |link| if (std.mem.eql(u8, name, link_name)) return .{ .text = link };
        if (self.menu) |menu| if (std.mem.eql(u8, name, menu_name)) return .{ .text = menu };
        if (self.compares and std.mem.startsWith(u8, name, "other.")) return ofRow(self.other, name, "other.");
        if (self.drag != null and std.mem.startsWith(u8, name, drag_prefix)) return ofRow(self.drag, name, drag_prefix);
        const outside = self.outside orelse return null;
        return outside.find(name, buffer);
    }

    fn ofRow(from: ?*const data.Row, name: []const u8, comptime before: []const u8) ?data.Value {
        const found = if (from) |row| row.get(name[before.len..]) else .none;
        // `{item.price * 2}` begins like a value the row does not have.
        return if (found == .none and isSum(name)) null else found;
    }

    /// Whether a name is the line's own here, whatever the host calls its own.
    fn isOwn(self: *const Scope, name: []const u8) bool {
        if (self.row != null and isOfRow(name)) return true;
        if (self.link != null and std.mem.eql(u8, name, link_name)) return true;
        if (self.menu != null and std.mem.eql(u8, name, menu_name)) return true;
        if (self.drag != null and std.mem.startsWith(u8, name, drag_prefix)) return true;
        return self.compares and std.mem.startsWith(u8, name, "other.");
    }

    /// The value itself and not the words a host says it in: what a format, a
    /// comparison and a bar go by.
    pub fn exact(self: *const Scope, name: []const u8, buffer: []u8) ?data.Value {
        if (self.outside) |outside| if (outside.number) |numberOf| {
            if (!self.isOwn(name)) {
                if (numberOf(outside.ctx, name)) |number| return .{ .number = number };
            }
        };
        return self.value(name, buffer);
    }

    /// `{item.price * Amount.value}`. Something in it that is nothing, or no number,
    /// makes the whole of it nothing: a row without a price costs no "0".
    fn sumOf(self: *const Scope, line: []const u8, buffer: []u8) ?data.Value {
        if (!isSum(line)) return null;
        var terms = Terms.of(line);
        var total: f64 = 0;
        var product: f64 = 0;
        var is_nothing = false;
        while (terms.next()) |term| {
            const number = term.number() orelse blk: {
                const found = self.exact(term.text, buffer) orelse return null;
                break :blk found.asNumber() orelse {
                    is_nothing = true;
                    continue;
                };
            };
            switch (term.sign) {
                '*' => product *= number,
                '/' => product = if (number == 0) 0 else product / number,
                else => {
                    total += product;
                    product = if (term.sign == '-') -number else number;
                },
            }
        }
        return if (is_nothing) .none else .{ .number = rounded(total + product) };
    }
};

/// A sum as a person does it: 0.1 and 0.2 are 0.3.
fn rounded(number: f64) f64 {
    if (!std.math.isFinite(number)) return 0;
    const places: f64 = if (@abs(number) < 1e6) 1e9 else if (@abs(number) < 1e12) 1e3 else return number;
    return @round(number * places) / places;
}

/// **What stands between two braces may be a sum** of names and numbers: `+ - * /`
/// with a space on both sides, which no value's name has, and `*` and `/` before the
/// other two.
pub const Terms = struct {
    rest: []const u8,
    sign: u8 = '+',

    pub const Term = struct {
        /// What stands before it, `+` for the first.
        sign: u8,
        text: []const u8,

        /// Itself, when it is a number and no name.
        pub fn number(self: Term) ?f64 {
            if (self.text.len == 0 or std.ascii.isAlphabetic(self.text[0])) return null;
            return std.fmt.parseFloat(f64, self.text) catch null;
        }
    };

    pub fn of(text: []const u8) Terms {
        return .{ .rest = text };
    }

    pub fn next(self: *Terms) ?Term {
        if (self.rest.len == 0) return null;
        const sign = self.sign;
        const end = signIn(self.rest) orelse self.rest.len;
        const text = std.mem.trim(u8, self.rest[0..end], " ");
        if (end == self.rest.len) {
            self.rest = "";
        } else {
            self.sign = self.rest[end + 1];
            self.rest = self.rest[end + 3 ..];
        }
        return .{ .sign = sign, .text = text };
    }
};

/// Where the space before the first sign of `text` is.
fn signIn(text: []const u8) ?usize {
    if (text.len < 3) return null;
    for (1..text.len - 1) |index| {
        if (text[index - 1] == ' ' and text[index + 1] == ' ' and std.mem.indexOfScalar(u8, "+-*/", text[index]) != null) return index - 1;
    }
    return null;
}

/// Whether what stands between two braces is a sum and not one name. An action may
/// be called `Fire - left`.
pub fn isSum(name: []const u8) bool {
    return signIn(name) != null and !button_prompt.isPrompt(name);
}

/// What a link stands for, in the lines that are about it.
pub const link_name = "link";
/// …and the line of a menu that was taken.
pub const menu_name = "menu";
/// …and before a value of what is in the hand.
pub const drag_prefix = "drag.";

/// Whether a name means something in a row, whatever the host calls its own.
pub fn isOfRow(name: []const u8) bool {
    return std.mem.eql(u8, name, "item") or std.mem.eql(u8, name, "index") or std.mem.startsWith(u8, name, "item.");
}

/// Room for the words of one value a host answers with.
pub const value_room: usize = 512;

/// Whether `line` holds at least one `{name}`.
pub fn hasValues(line: []const u8) bool {
    return variables.hasBinding(line);
}

/// Whether a value `line` names is nothing here: a row that says no `icon` has no
/// picture, and none called `art/.png`.
pub fn lacks(line: []const u8, scope: *const Scope) bool {
    return Counted.of(line, scope).nothing != 0;
}

/// Whether `line` names values and every one of them is nothing here: an empty slot has
/// nothing to say, whatever is written round that.
pub fn lacksAll(line: []const u8, scope: *const Scope) bool {
    return Counted.of(line, scope).isEmpty();
}

/// How many of the values some lines name are something here, and how many are nothing.
pub const Counted = struct {
    something: usize = 0,
    nothing: usize = 0,

    pub fn of(line: []const u8, scope: *const Scope) Counted {
        var counted = Counted{};
        counted.add(line, scope);
        return counted;
    }

    pub fn isEmpty(self: Counted) bool {
        return self.nothing != 0 and self.something == 0;
    }

    pub fn add(self: *Counted, line: []const u8, scope: *const Scope) void {
        var index: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, index, '{')) |open| {
            if (open + 1 < line.len and line[open + 1] == '{') {
                index = open + 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, line, open + 1, '}') orelse break;
            index = close + 1;
            var buffer: [value_room]u8 = undefined;
            // A name nobody knows stays as it is written.
            const value = scope.value(Name.of(line[open + 1 .. close]).name, &buffer) orelse {
                self.something += 1;
                continue;
            };
            const is_nothing = switch (value) {
                .none => true,
                .text => |text| text.len == 0,
                .boolean, .number => false,
            };
            if (is_nothing) self.nothing += 1 else self.something += 1;
        }
    }
};

/// `line` with its values in it. Text past the writer's room is cut.
pub fn write(writer: *Writer, line: []const u8, scope: *const Scope) Writer.Error!void {
    var index: usize = 0;
    while (index < line.len) {
        const open = std.mem.indexOfScalarPos(u8, line, index, '{') orelse return writer.writeAll(line[index..]);
        try writer.writeAll(line[index..open]);
        if (open + 1 < line.len and line[open + 1] == '{') {
            try writer.writeByte('{');
            index = open + 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, line, open + 1, '}') orelse return writer.writeAll(line[open..]);
        index = close + 1;
        const said = Name.of(line[open + 1 .. close]);
        var buffer: [value_room]u8 = undefined;
        const known = if (said.format.len == 0) scope.value(said.name, &buffer) else scope.exact(said.name, &buffer);
        const found = known orelse {
            try writer.writeAll(line[open .. close + 1]);
            continue;
        };
        const running = if (scope.counts != null and found == .number) scope.counts.?.said(said.name, found.number) else null;
        try writeValue(writer, if (running) |number| .{ .number = number } else found, said.format, scope);
    }
}

/// `line` with its values in it, in `buffer`: the line itself when it has none.
pub fn into(buffer: []u8, line: []const u8, scope: *const Scope) []const u8 {
    if (std.mem.indexOfScalar(u8, line, '{') == null) return line;
    var writer: Writer = .fixed(buffer);
    write(&writer, line, scope) catch {};
    return data.cutText(writer.buffered(), buffer.len);
}

/// `line` with only the values `scope` knows in it, everything else byte for byte
/// as it is: for text that is read as a line again where it goes. There a `{` in a
/// value would begin a name, so `is_line` doubles it.
pub fn fill(buffer: []u8, line: []const u8, scope: *const Scope, is_line: bool) []const u8 {
    var writer: Writer = .fixed(buffer);
    fillInto(&writer, line, scope, is_line) catch {};
    return data.cutText(writer.buffered(), buffer.len);
}

fn fillInto(writer: *Writer, line: []const u8, scope: *const Scope, is_line: bool) Writer.Error!void {
    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, index, '{')) |open| {
        try writer.writeAll(line[index..open]);
        index = open;
        if (open + 1 < line.len and line[open + 1] == '{') {
            try writer.writeAll("{{");
            index += 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, line, open + 1, '}') orelse break;
        index = close + 1;
        const said = Name.of(line[open + 1 .. close]);
        var buffer: [value_room]u8 = undefined;
        const found = scope.exact(said.name, &buffer) orelse {
            if (isSum(said.name)) try fillSum(writer, said, scope) else try writer.writeAll(line[open .. close + 1]);
            continue;
        };
        if (!is_line) {
            try writeValue(writer, found, said.format, scope);
            continue;
        }
        var words_buffer: [value_room]u8 = undefined;
        var own: Writer = .fixed(&words_buffer);
        writeValue(&own, found, said.format, scope) catch {};
        for (data.cutText(own.buffered(), words_buffer.len)) |byte| {
            if (byte == '{') try writer.writeByte('{');
            try writer.writeByte(byte);
        }
    }
    try writer.writeAll(line[index..]);
}

/// A sum with a name in it that `scope` does not know: the numbers of those it knows
/// go in, and whoever reads the line next has the rest.
fn fillSum(writer: *Writer, said: Name, scope: *const Scope) Writer.Error!void {
    var terms = Terms.of(said.name);
    var is_first = true;
    try writer.writeByte('{');
    while (terms.next()) |term| {
        if (!is_first) try writer.print(" {c} ", .{term.sign});
        is_first = false;
        var buffer: [value_room]u8 = undefined;
        const found = if (term.number() != null) null else scope.exact(term.text, &buffer);
        if (found) |value| try writer.print("{d}", .{value.asNumber() orelse 0}) else try writer.writeAll(term.text);
    }
    if (said.format.len != 0) try writer.print(":{s}", .{said.format});
    try writer.writeByte('}');
}

/// The value of a line that is one `{name}` and nothing else (a bar's source);
/// null for any other line, and for a name nobody knows.
pub fn single(line: []const u8, scope: *const Scope, buffer: []u8) ?data.Value {
    if (line.len < 3 or line[0] != '{' or line[1] == '{' or line[line.len - 1] != '}') return null;
    if (std.mem.indexOfScalar(u8, line, '}') != line.len - 1) return null;
    return scope.exact(Name.of(line[1 .. line.len - 1]).name, buffer);
}

/// `name:format` taken apart. `action:jump` is a name as a whole: the button of an
/// action (`button_prompt.zig`), which has one way of being written.
pub const Name = struct {
    name: []const u8,
    format: []const u8 = "",

    pub fn of(text: []const u8) Name {
        if (button_prompt.isPrompt(text)) return .{ .name = text };
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return .{ .name = text };
        return .{ .name = text[0..colon], .format = text[colon + 1 ..] };
    }
};

/// **How a value is written**: `+` a sign, `,` thousands apart, `.2` decimals,
/// `%` a share as a percentage, `k` short (12.5k, 3.1M), `clock` seconds as
/// minutes, `@` a key of `strings.json`, `rich` with its styles.
pub const Format = struct {
    sign: bool = false,
    thousands: bool = false,
    decimals: ?u8 = null,
    percent: bool = false,
    short: bool = false,
    clock: bool = false,
    key: bool = false,
    rich: bool = false,

    /// Null for a format there is none of (`zigame check` says so).
    pub fn of(text: []const u8) ?Format {
        if (std.mem.eql(u8, text, "clock")) return .{ .clock = true };
        if (std.mem.eql(u8, text, "rich")) return .{ .rich = true };
        if (std.mem.eql(u8, text, "@")) return .{ .key = true };
        var out: Format = .{};
        var index: usize = 0;
        while (index < text.len) : (index += 1) switch (text[index]) {
            '+' => out.sign = true,
            ',' => out.thousands = true,
            '%' => out.percent = true,
            'k' => out.short = true,
            '.' => {
                if (index + 1 >= text.len or !std.ascii.isDigit(text[index + 1])) return null;
                index += 1;
                out.decimals = @min(text[index] - '0', 6);
            },
            else => return null,
        };
        return out;
    }

    fn isPlain(self: Format) bool {
        return std.meta.eql(self, .{});
    }
};

/// One value as its format says it; words that are no number are written as
/// they are whatever the format wanted.
fn writeValue(writer: *Writer, value: data.Value, format: []const u8, scope: *const Scope) Writer.Error!void {
    const how = Format.of(format) orelse Format{};
    if (how.key and value == .text) {
        const table = scope.strings orelse return writeText(writer, value.text, scope.rich);
        return writeText(writer, table.lookup(value.text) orelse value.text, scope.rich);
    }
    if (how.isPlain() or how.key or how.rich) {
        if (value == .text) return writeText(writer, value.text, scope.rich and !how.rich);
        return value.write(writer);
    }
    const number = value.asNumber() orelse {
        if (value == .text) return writeText(writer, value.text, scope.rich);
        return;
    };
    try writeNumber(writer, number, how);
}

/// Words as they are, or with every `[` doubled for a line that is read for
/// styles afterwards.
fn writeText(writer: *Writer, text: []const u8, doubled: bool) Writer.Error!void {
    if (!doubled) return writer.writeAll(text);
    for (text) |char| {
        if (char == '[') try writer.writeByte('[');
        try writer.writeByte(char);
    }
}

fn writeNumber(writer: *Writer, given: f64, how: Format) Writer.Error!void {
    if (!std.math.isFinite(given)) return writer.writeAll("0");
    if (how.clock) return writeClock(writer, given);
    var number = given;
    var ending: []const u8 = "";
    var decimals = how.decimals;
    if (how.percent) {
        number *= 100;
        ending = "%";
        if (decimals == null) decimals = 0;
    } else if (how.short) {
        const size = @abs(number);
        const step: struct { f64, []const u8 } = if (size >= 999_950_000) .{ 1e9, "B" } else if (size >= 999_950) .{ 1e6, "M" } else if (size >= 1000) .{ 1e3, "k" } else .{ 1, "" };
        number /= step[0];
        ending = step[1];
        // 12.5k, but 125k: three figures say enough.
        if (decimals == null and step[0] != 1) decimals = if (@abs(number) < 99.95) 1 else 0;
    }
    var buffer: [400]u8 = undefined;
    var digits: Writer = .fixed(&buffer);
    if (decimals) |places| {
        digits.printFloat(@abs(number), .{ .mode = .decimal, .precision = places }) catch {};
    } else {
        variables.formatNumber(&digits, @abs(number)) catch {};
    }
    var text = digits.buffered();
    if (how.short and how.decimals == null and std.mem.endsWith(u8, text, ".0")) text = text[0 .. text.len - 2];
    const is_zero = for (text) |char| {
        if (char != '0' and char != '.') break false;
    } else true;
    if (number < 0 and !is_zero) {
        try writer.writeByte('-');
    } else if (how.sign and !is_zero) {
        try writer.writeByte('+');
    }
    const whole = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
    for (text[0..whole], 0..) |char, index| {
        if (how.thousands and index != 0 and (whole - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(char);
    }
    try writer.writeAll(text[whole..]);
    try writer.writeAll(ending);
}

/// 75 is `1:15`, 3675 is `1:01:15`; the part of a second still running counts, so
/// a countdown reads 0:01 until it is over.
fn writeClock(writer: *Writer, seconds: f64) Writer.Error!void {
    const total: u64 = @intFromFloat(@ceil(std.math.clamp(seconds, 0, 359_999_999)));
    const hours = total / 3600;
    if (hours != 0) return writer.print("{d}:{d:0>2}:{d:0>2}", .{ hours, total / 60 % 60, total % 60 });
    return writer.print("{d}:{d:0>2}", .{ total / 60, total % 60 });
}

test {
    _ = @import("words_tests.zig");
}
