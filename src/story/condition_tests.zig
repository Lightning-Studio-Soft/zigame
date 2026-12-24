//! What a condition says, and what is said about one that does not read.
const std = @import("std");
const condition = @import("condition.zig");
const story_json = @import("story_json.zig");

const Condition = condition.Condition;
const Fact = condition.Fact;
const expect = std.testing.expect;

/// Three coins, no key, met the guard, called Mira.
const facts: condition.Facts = .{ .ctx = &.{}, .lookup = lookup };

fn lookup(_: *const anyopaque, name: []const u8) ?Fact {
    if (std.mem.eql(u8, name, "coins")) return .{ .number = 3 };
    if (std.mem.eql(u8, name, "has_key")) return .{ .flag = false };
    if (std.mem.eql(u8, name, "met_guard")) return .{ .flag = true };
    if (std.mem.eql(u8, name, "hero")) return .{ .text = "Mira" };
    if (std.mem.eql(u8, name, "nobody")) return .{ .text = "" };
    if (std.mem.eql(u8, name, "quest.gate")) return .{ .text = "done" };
    return null;
}

fn read(arena: std.mem.Allocator, text: []const u8, diag: *story_json.Diag) !Condition {
    var reader: story_json.Reader = .{ .arena = arena, .diag = diag };
    return reader.read(Condition, .{ .string = text });
}

test "a condition holds the way it reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { []const u8, bool }{
        .{ "", true },
        .{ "  ", true },
        .{ "met_guard", true },
        .{ "has_key", false },
        .{ "not has_key", true },
        .{ "!has_key", true },
        .{ "not not has_key", false },
        .{ "coins", true },
        .{ "nobody", false },
        .{ "coins >= 3", true },
        .{ "coins>3", false },
        .{ "coins < 3.5", true },
        .{ "coins <= -1", false },
        .{ "coins = 3", true },
        .{ "coins != 3", false },
        .{ "met_guard == true", true },
        .{ "has_key == false", true },
        .{ "met_guard = 1", true },
        .{ "hero == \"Mira\"", true },
        .{ "hero == 'Mira'", true },
        .{ "hero == Mira", true },
        .{ "hero != \"Mira\"", false },
        .{ "hero == mira", false },
        .{ "hero > 2", false },
        .{ "quest.gate == done", true },
        .{ "coins >= 3 and met_guard", true },
        .{ "coins >= 3, has_key", false },
        .{ "coins >= 3 && !has_key,", true },
        .{ "has_key or met_guard", true },
        .{ "has_key || coins > 9", false },
        // `and` binds closer than `or`.
        .{ "met_guard or has_key and has_key", true },
        .{ "has_key and has_key or met_guard", true },
        .{ "has_key or met_guard and has_key", false },
        .{ "has_key and met_guard or has_key and met_guard or hero", true },
        // Nobody knows it: false whichever way it is asked.
        .{ "nothing", false },
        .{ "not nothing", false },
        .{ "nothing == 0", false },
        .{ "nothing != 0", false },
        .{ "nothing or met_guard", true },
        // `notes` and `order` are names, not `not` and `or`.
        .{ "notes or order", false },
    };
    for (cases) |case| {
        var diag: story_json.Diag = .{};
        const one = read(arena.allocator(), case[0], &diag) catch {
            std.debug.print("\"{s}\": {s}\n", .{ case[0], diag.message() });
            return error.DoesNotRead;
        };
        if (one.holds(facts) != case[1]) {
            std.debug.print("\"{s}\" should be {}\n", .{ case[0], case[1] });
            return error.WrongAnswer;
        }
    }
}

test "a condition that does not read says where and what to write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ ">= 3", "needs a name" },
        .{ "coins >=", "needs a number" },
        .{ "coins >= 3 has_key", "stops making sense at \"has_key\"" },
        .{ "coins and", "ends in the middle" },
        .{ "or coins", "stops making sense" },
        .{ "not coins > 3", "the other way round" },
        .{ "hero == \"Mira", "needs a number" },
        .{ "coins + 1", "stops making sense at \"+ 1\"" },
        .{ "coins >= 3rd", "needs a number" },
    };
    for (cases) |case| {
        var diag: story_json.Diag = .{};
        try std.testing.expectError(error.InvalidField, read(arena.allocator(), case[0], &diag));
        if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
            std.debug.print("\"{s}\" said: {s}\nwanted: {s}\n", .{ case[0], diag.message(), case[1] });
            return error.WrongWords;
        }
    }
}
