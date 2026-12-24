//! **What a story does to the game** (docs/STORY.md → "What a line does"): the
//! `do` of a line, a choice or a quest. Each deed is one short line of text:
//!
//! | written | what it does |
//! | --- | --- |
//! | `coins += 5`, `coins -= 5` | add to a number, or take from it |
//! | `coins = 0`, `has_key = true`, `hero = "Mira"` | set a variable |
//! | `emit gate_open`, `emit gate_open 3` | tell the game (`zigame.on`, reaction rows) |
//! | `play intro`, `stop intro`, `skip intro` | a time line |
//! | `start harbour`, `done harbour`, `fail harbour` | a quest |
//! | `done harbour.key`, `fail harbour.quiet` | one step of a quest that is on |
//!
//! A `do` is one of them, or a list, done in order. A variable is one the
//! game's `Variables` declares.
const std = @import("std");
const condition = @import("condition.zig");
const story_json = @import("story_json.zig");

const Fact = condition.Fact;
const Scanner = condition.Scanner;

/// Longest text of one deed.
pub const max_len: usize = 200;

pub const Deed = union(enum) {
    set: struct { name: []const u8, value: Fact },
    add: struct { name: []const u8, amount: f64 },
    emit: struct { name: []const u8, number: f64 },
    play: []const u8,
    stop: []const u8,
    skip: []const u8,
    start: []const u8,
    done: []const u8,
    fail: []const u8,

    pub fn readJson(reader: *story_json.Reader, value: story_json.Value) story_json.Error!Deed {
        return parse(reader, try reader.readValue([]const u8, value, null));
    }
};

/// A `do`: one deed or a list of them.
pub const Deeds = struct {
    list: []const Deed = &.{},

    pub const kind_words = "\"coins += 5\" | [\"has_key = true\", \"emit gate_open\"]";

    pub fn readJson(reader: *story_json.Reader, value: story_json.Value) story_json.Error!Deeds {
        if (value == .array) return .{ .list = try reader.readValue([]const Deed, value, null) };
        const one = try reader.arena.alloc(Deed, 1);
        one[0] = try Deed.readJson(reader, value);
        return .{ .list = one };
    }
};

const Verb = enum { emit, play, stop, skip, start, done, fail };

fn parse(reader: *story_json.Reader, text: []const u8) story_json.Error!Deed {
    if (text.len > max_len) return reader.refuse("is {d} letters long; at most {d}", .{ text.len, max_len });
    var scanner: Scanner = .{ .text = text };
    inline for (@typeInfo(Verb).@"enum".field_names) |verb| {
        var ahead = scanner;
        // `start = 3` sets a variable called start.
        if (ahead.word(verb) and !assigns(&ahead)) {
            scanner = ahead;
            const what = scanner.path() orelse return reader.refuse("\"{s}\" does not say what to {s}", .{ text, verb });
            if (comptime std.mem.eql(u8, verb, "emit")) {
                const number = scanner.number() orelse 0;
                try end(reader, &scanner);
                return .{ .emit = .{ .name = what, .number = number } };
            }
            try end(reader, &scanner);
            return @unionInit(Deed, verb, what);
        }
    }
    const name = scanner.name() orelse return reader.refuse("\"{s}\" is not something a line does (coins += 5, has_key = true, emit gate_open)", .{text});
    if (scanner.symbol("+=")) return .{ .add = .{ .name = name, .amount = try amount(reader, &scanner) } };
    if (scanner.symbol("-=")) return .{ .add = .{ .name = name, .amount = -(try amount(reader, &scanner)) } };
    if (!scanner.symbol("==") and scanner.symbol("=")) {
        const value = scanner.value() orelse return reader.refuse("\"{s}\" needs a number, true, false or a word after =", .{text});
        try end(reader, &scanner);
        return .{ .set = .{ .name = name, .value = value } };
    }
    return reader.refuse("\"{s}\": write {s} = …, {s} += … or {s} -= …, or emit an event", .{ text, name, name, name });
}

fn assigns(scanner: *Scanner) bool {
    scanner.skipSpace();
    const left = scanner.text[scanner.at..];
    return std.mem.startsWith(u8, left, "=") or std.mem.startsWith(u8, left, "+=") or std.mem.startsWith(u8, left, "-=");
}

fn amount(reader: *story_json.Reader, scanner: *Scanner) story_json.Error!f64 {
    const number = scanner.number() orelse return reader.refuse("\"{s}\" needs a number to add", .{scanner.text});
    try end(reader, scanner);
    return number;
}

fn end(reader: *story_json.Reader, scanner: *Scanner) story_json.Error!void {
    if (!scanner.atEnd()) return reader.refuse("\"{s}\" has more than one thing in it, at \"{s}\": make it a list", .{ scanner.text, scanner.rest() });
}

test {
    _ = @import("deed_tests.zig");
}
