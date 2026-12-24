//! A line with values in it: `src/ui/words.zig`.
const std = @import("std");
const testing = std.testing;
const words = @import("words.zig");
const data = @import("data.zig");
const strings_mod = @import("strings.zig");

fn outside(_: *anyopaque, name: []const u8, buffer: []u8) ?data.Value {
    if (std.mem.eql(u8, name, "coins")) return .{ .number = 1234567 };
    if (std.mem.eql(u8, name, "hero")) return .{ .text = std.fmt.bufPrint(buffer, "{s}", .{"Ada {gold}"}) catch return null };
    if (std.mem.eql(u8, name, "share")) return .{ .number = 0.256 };
    return null;
}

/// A row with these values, and what a line reads for it.
const Case = struct {
    set: data.Set,

    fn init(fields: []const data.Field) !Case {
        var out = Case{ .set = data.Set.init(testing.allocator) };
        errdefer out.set.deinit();
        try out.set.insert(0, fields);
        return out;
    }

    fn deinit(self: *Case) void {
        self.set.deinit();
    }

    fn scope(self: *Case) words.Scope {
        return .{ .row = &self.set.rows.items[0], .index = 6, .outside = .{ .ctx = undefined, .lookup = outside } };
    }

    fn expect(self: *Case, line: []const u8, wanted: []const u8) !void {
        var buffer: [256]u8 = undefined;
        const shown = self.scope();
        try testing.expectEqualStrings(wanted, words.into(&buffer, line, &shown));
    }
};

test "a line shows its row's values, the row's place and the game's own" {
    var case = try Case.init(&.{
        .{ .name = "name", .value = .{ .text = "Sword" } },
        .{ .name = "price", .value = .{ .number = 1250 } },
        .{ .name = "stats.damage", .value = .{ .number = 12.5 } },
    });
    defer case.deinit();
    try case.expect("{index}. {item.name}: {item.price} gold", "7. Sword: 1250 gold");
    try case.expect("{item.stats.damage} of {coins}", "12.5 of 1234567");
    try case.expect("no values at all", "no values at all");
    try case.expect("{{not one} and an open {brace", "{not one} and an open {brace");
}

test "a value a row lacks is nothing, and a name nobody knows stays as written" {
    var case = try Case.init(&.{.{ .name = "name", .value = .{ .text = "Sword" } }});
    defer case.deinit();
    try case.expect("[{item.charges}] {coinz}", "[] {coinz}");
    // Without a row the template reads as it was written, which is what an
    // editor shows.
    var buffer: [64]u8 = undefined;
    const bare: words.Scope = .{};
    try testing.expectEqualStrings("{item.name}", words.into(&buffer, "{item.name}", &bare));
}

test "a file named by a value there is not is no file" {
    var case = try Case.init(&.{
        .{ .name = "icon", .value = .{ .text = "sword" } },
        .{ .name = "badge", .value = .{ .text = "" } },
        .{ .name = "level", .value = .{ .number = 0 } },
    });
    defer case.deinit();
    const shown = case.scope();
    for ([_][]const u8{ "art/{item.icon}.png", "art/{item.level}.png", "art/sword.png", "", "{{item.badge}", "art/{coinz}.png" }) |line| {
        try testing.expect(!words.lacks(line, &shown));
    }
    for ([_][]const u8{ "art/{item.badge}.png", "{item.picture}", "{item.icon}/{item.picture}.png" }) |line| {
        try testing.expect(words.lacks(line, &shown));
    }
    try testing.expect(!words.lacks("art/{item.picture}.png", &.{}));
}

test "a player's name is never read as a line of its own" {
    var case = try Case.init(&.{
        .{ .name = "from", .value = .{ .text = "{coins}" } },
        .{ .name = "text", .value = .{ .text = "@quit {{hello" } },
    });
    defer case.deinit();
    try case.expect("{item.from}: {item.text}", "{coins}: @quit {{hello");
    try case.expect("{hero}", "Ada {gold}");
}

test "a row that is one value is {item}" {
    var case = try Case.init(&.{.{ .name = "value", .value = .{ .text = "a line" } }});
    defer case.deinit();
    try case.expect("- {item}", "- a line");
}

test "a number is written the way its format says" {
    var case = try Case.init(&.{
        .{ .name = "price", .value = .{ .number = 1234567 } },
        .{ .name = "small", .value = .{ .number = 950 } },
        .{ .name = "change", .value = .{ .number = -1250.5 } },
        .{ .name = "gain", .value = .{ .number = 5 } },
        .{ .name = "none", .value = .{ .number = 0 } },
        .{ .name = "share", .value = .{ .number = 0.256 } },
        .{ .name = "left", .value = .{ .number = 74.2 } },
        .{ .name = "word", .value = .{ .text = "soon" } },
    });
    defer case.deinit();
    try case.expect("{item.price:,}", "1,234,567");
    try case.expect("{item.change:,}", "-1,250.5");
    try case.expect("{item.small:,}", "950");
    try case.expect("{item.change:.1}", "-1250.5");
    try case.expect("{item.change:,.2}", "-1,250.50");
    try case.expect("{item.gain:+}{item.none:+}{item.change:+.0}", "+50-1251");
    try case.expect("{item.share:%} {item.share:.1%} {item.share:+%}", "26% 25.6% +26%");
    try case.expect("{item.price:k} {item.small:k} {item.change:k}", "1.2M 950 -1.3k");
    try case.expect("{item.left:clock}", "1:15");
    try case.expect("{item.price:clock}", "342:56:07");
    try case.expect("{item.word:,} {item.word:clock} {item.gone:,}", "soon soon ");
    // A format there is none of writes the value as it is.
    try case.expect("{item.price:wide}", "1234567");
    try testing.expect(words.Format.of("wide") == null);
    try testing.expect(words.Format.of(".") == null);
    try testing.expect(words.Format.of("+,.2") != null);
}

test "short numbers keep three figures and go up a letter in time" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "0" },          .{ 999, "999" },     .{ 1000, "1k" },       .{ 1500, "1.5k" },
        .{ 99_949, "99.9k" }, .{ 99_960, "100k" }, .{ 999_960, "1M" },    .{ 12_340_000, "12.3M" },
        .{ 1e9, "1B" },       .{ -1500, "-1.5k" }, .{ 1e15, "1000000B" },
    };
    for (cases) |entry| {
        var case = try Case.init(&.{.{ .name = "many", .value = .{ .number = entry[0] } }});
        defer case.deinit();
        try case.expect("{item.many:k}", entry[1]);
    }
}

test "a value is a key of the strings table only when the line says so" {
    const allocator = testing.allocator;
    var table = try strings_mod.fromJson(allocator, "{ \"sword\": \"Epee\" }");
    defer table.deinit();
    var case = try Case.init(&.{.{ .name = "kind", .value = .{ .text = "sword" } }});
    defer case.deinit();
    var scope = case.scope();
    scope.strings = &table;
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("sword is Epee", words.into(&buffer, "{item.kind} is {item.kind:@}", &scope));
}

test "in a line with styles a value cannot bring styles of its own" {
    var case = try Case.init(&.{.{ .name = "from", .value = .{ .text = "[b]Eve" } }});
    defer case.deinit();
    var scope = case.scope();
    scope.rich = true;
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("[b][[b]Eve[/b]", words.into(&buffer, "[b]{item.from}[/b]", &scope));
    try testing.expectEqualStrings("[b]Eve", words.into(&buffer, "{item.from:rich}", &scope));
}

/// A host that shows the name it was asked for, so that a test sees what came.
fn echoed(_: *anyopaque, name: []const u8, buffer: []u8) ?data.Value {
    if (!std.mem.startsWith(u8, name, "action:")) return null;
    if (std.mem.endsWith(u8, name, "nowhere")) return null;
    return .{ .text = std.fmt.bufPrint(buffer, "<{s}>", .{name["action:".len..]}) catch return null };
}

test "an action's button is asked for by the whole of its name, and has no way of being written" {
    const shown = words.Scope{ .outside = .{ .ctx = undefined, .lookup = echoed } };
    var buffer: [256]u8 = undefined;
    const cases = [_]struct { line: []const u8, wanted: []const u8 }{
        .{ .line = "Press {action:jump} to climb", .wanted = "Press <jump> to climb" },
        // What stands behind the colon may be a player, an end of an axis, two axes, or
        // words that would be a format or a sum anywhere else.
        .{ .line = "{action:jump 2}", .wanted = "<jump 2>" },
        .{ .line = "{action:Horizontal-}", .wanted = "<Horizontal->" },
        .{ .line = "{action:Horizontal,Vertical}", .wanted = "<Horizontal,Vertical>" },
        .{ .line = "{action:k}", .wanted = "<k>" },
        .{ .line = "{action:Fire - left}", .wanted = "<Fire - left>" },
        // One nothing answers stays as it is written, so that a typo is seen.
        .{ .line = "{action:nowhere}", .wanted = "{action:nowhere}" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.wanted, words.into(&buffer, case.line, &shown));
        try testing.expectEqualStrings(case.wanted, words.fill(&buffer, case.line, &shown, false));
    }
}

test "a bar's source is one name and nothing else" {
    var case = try Case.init(&.{.{ .name = "hp", .value = .{ .number = 40 } }});
    defer case.deinit();
    const scope = case.scope();
    var buffer: [64]u8 = undefined;
    try testing.expectEqual(@as(f64, 40), words.single("{item.hp}", &scope, &buffer).?.number);
    try testing.expectEqual(@as(f64, 1234567), words.single("{coins}", &scope, &buffer).?.number);
    try testing.expect(words.single("{item.hp}{coins}", &scope, &buffer) == null);
    try testing.expect(words.single("hp", &scope, &buffer) == null);
    try testing.expect(words.single("{nobody}", &scope, &buffer) == null);
    try testing.expect(words.single("{{hp}", &scope, &buffer) == null);
}

test "a line past its room is cut at a character, wherever the room ends" {
    var case = try Case.init(&.{.{ .name = "name", .value = .{ .text = "Épée 刀 🗡 d'Été" } }});
    defer case.deinit();
    const scope = case.scope();
    var buffer: [24]u8 = undefined;
    for ([_][]const u8{ "{item.name} of the king", "{index} 剣 été 🗡 {item.name}" }) |line| {
        for (0..buffer.len + 1) |room| {
            const shown = words.into(buffer[0..room], line, &scope);
            try testing.expect(std.unicode.utf8ValidateSlice(shown));
            // Nothing more is lost than the one that does not fit.
            try testing.expect(shown.len + 4 > room);
            try testing.expect(std.unicode.utf8ValidateSlice(words.fill(buffer[0..room], line, &scope, true)));
        }
    }
}

test "a value longer than there is room for one ends with a whole character where its line is read again" {
    var long: [600]u8 = undefined;
    for (0..long.len / 3) |index| long[index * 3 ..][0..3].* = "剣".*;
    var case = try Case.init(&.{.{ .name = "text", .value = .{ .text = &long } }});
    defer case.deinit();
    const scope = case.scope();
    var buffer: [2048]u8 = undefined;
    // 512 is two thirds into a letter.
    const shown = words.fill(&buffer, "{item.text}!", &scope, true);
    try testing.expect(std.unicode.utf8ValidateSlice(shown));
    try testing.expectEqualStrings("剣!", shown[shown.len - 4 ..]);
}

test "what stands between two braces may be a sum of names and numbers" {
    var case = try Case.init(&.{
        .{ .name = "price", .value = .{ .number = 12.5 } },
        .{ .name = "count", .value = .{ .number = 4 } },
        .{ .name = "none", .value = .{ .number = 0 } },
        .{ .name = "word", .value = .{ .text = "soon" } },
        .{ .name = "digits", .value = .{ .text = "40" } },
        .{ .name = "two-handed", .value = .{ .number = 2 } },
    });
    defer case.deinit();
    try case.expect("{item.price * item.count} gold", "50 gold");
    // Times and divided by go before plus and minus, wherever they stand.
    try case.expect("{100 - item.price * item.count + 1}", "51");
    try case.expect("{item.count / 8 + 1:.2}", "1.50");
    try case.expect("{item.count - 10}", "-6");
    try case.expect("{coins - item.price * 2:,}", "1,234,542");
    try case.expect("{item.count * 60:clock} {item.count / 16:%} {item.count - 2:+}", "4:00 25% +2");
    // Words that are a number count as one, as a condition has them.
    try case.expect("{item.digits * 2}", "80");
    // A sum as a person does it.
    try case.expect("{0.1 + 0.2} {1.1 * 3}", "0.3 3.3");
    // Divided by nothing is nothing to show, and never a word of a computer's.
    try case.expect("{item.count / item.none}", "0");
    // A sign without room round it is part of a name.
    try case.expect("{item.two-handed} {item.two-handed - 1}", "2 1");
}

test "a sum of something that is not there is nothing, and one with a name nobody knows waits for it" {
    var case = try Case.init(&.{
        .{ .name = "price", .value = .{ .number = 12.5 } },
        .{ .name = "word", .value = .{ .text = "soon" } },
    });
    defer case.deinit();
    try case.expect("[{item.price * item.charges}] [{item.word + 1}]", "[] []");
    try case.expect("{gold - item.price:,}", "{gold - item.price:,}");
    // Where the line is read again, what is known goes in and the next reader has the
    // rest: this is how a row's reaction writes a line that follows the game.
    const scope = case.scope();
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("{gold - 12.5:,}", words.fill(&buffer, "{gold - item.price:,}", &scope, true));
    try testing.expectEqualStrings("{gold - 1}", words.fill(&buffer, "{gold - 1}", &scope, true));
    try testing.expectEqualStrings("{12.5 - gold / 2 * 0.256}", words.fill(&buffer, "{item.price - gold / 2 * share}", &scope, true));
    try testing.expectEqualStrings("25 of {gold}", words.fill(&buffer, "{item.price * 2} of {gold}", &scope, true));
}

test "the terms of a sum are its names and numbers with the sign before each" {
    var terms = words.Terms.of("item.price * 2 - Bag.count");
    const wanted = [_]struct { u8, []const u8, ?f64 }{ .{ '+', "item.price", null }, .{ '*', "2", 2 }, .{ '-', "Bag.count", null } };
    for (wanted) |entry| {
        const term = terms.next().?;
        try testing.expectEqual(entry[0], term.sign);
        try testing.expectEqualStrings(entry[1], term.text);
        try testing.expectEqual(entry[2], term.number());
    }
    try testing.expect(terms.next() == null);
    for ([_][]const u8{ "", " ", "-", "a-b", "a -b", "a- b", "Player/Health.current", "-5" }) |name| try testing.expect(!words.isSum(name));
    for ([_][]const u8{ "a - b", "a / b", "Player/Health.current / Player/Health.max", "1 + 1" }) |name| try testing.expect(words.isSum(name));
}

test "a bar and a condition read a sum as they read a name" {
    var case = try Case.init(&.{
        .{ .name = "ready_at", .value = .{ .number = 1234570 } },
        .{ .name = "cooldown", .value = .{ .number = 12 } },
    });
    defer case.deinit();
    const scope = case.scope();
    var buffer: [64]u8 = undefined;
    try testing.expectEqual(@as(f64, 3), words.single("{item.ready_at - coins}", &scope, &buffer).?.number);
    const conditions = @import("conditions.zig");
    try testing.expect(conditions.met("{item.ready_at - coins} > 0; {item.cooldown / 2} = 6", &scope));
    try testing.expect(!conditions.met("{item.ready_at - coins} > {item.cooldown}", &scope));
}
