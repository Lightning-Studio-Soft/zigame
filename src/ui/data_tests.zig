const std = @import("std");
const data = @import("data.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Field = data.Field;

fn word(name: []const u8, text: []const u8) Field {
    return .{ .name = name, .value = .{ .text = text } };
}

fn number(name: []const u8, value: f64) Field {
    return .{ .name = name, .value = .{ .number = value } };
}

test "a table given again changes only the rows that differ" {
    var set = data.Set.init(allocator);
    defer set.deinit();
    try set.replace(&.{
        &.{ word("name", "Sword"), number("price", 120) },
        &.{ word("name", "Bow"), number("price", 80) },
        &.{ word("name", "Rope"), number("price", 3) },
    });
    const before = set.revision;
    const sword = set.rows.items[0];
    const bow = set.rows.items[1];

    // The same table: nothing moved, not even the table's own revision.
    try set.replace(&.{
        &.{ number("price", 120), word("name", "Sword") },
        &.{ word("name", "Bow"), number("price", 80) },
        &.{ word("name", "Rope"), number("price", 3) },
    });
    try expectEqual(before, set.revision);

    // One price: one row is new, the others are the very same rows.
    try set.replace(&.{
        &.{ word("name", "Sword"), number("price", 120) },
        &.{ word("name", "Bow"), number("price", 75) },
        &.{ word("name", "Rope"), number("price", 3) },
    });
    try expect(set.revision != before);
    try expectEqual(sword.revision, set.rows.items[0].revision);
    try expect(set.rows.items[1].revision != bow.revision);
    try expectEqual(bow.identity, set.rows.items[1].identity);
    try expectEqual(@as(f64, 75), set.rows.items[1].get("price").number);
}

test "a row with an id is the same row wherever it is put" {
    var set = data.Set.init(allocator);
    defer set.deinit();
    try set.replace(&.{
        &.{ word("id", "sword"), number("count", 1) },
        &.{ word("id", "potion"), number("count", 5) },
    });
    const sword = set.rows.items[0];
    // Sorted the other way round, and one row put in front of both.
    try set.replace(&.{
        &.{ word("id", "arrow"), number("count", 40) },
        &.{ word("id", "potion"), number("count", 5) },
        &.{ word("id", "sword"), number("count", 1) },
    });
    try expectEqual(@as(?usize, 2), set.indexOf(sword.identity));
    try expectEqual(sword.revision, set.rows.items[2].revision);
    try expectEqual(@as(?usize, 1), set.find("potion"));
    try expect(set.find("shield") == null);
    // Two rows of one id: both are kept, as two rows.
    try set.replace(&.{
        &.{ word("id", "sword"), number("count", 1) },
        &.{ word("id", "sword"), number("count", 1) },
    });
    try expectEqual(@as(usize, 2), set.count());
    try expect(set.rows.items[0].identity != set.rows.items[1].identity);
    // …and stay those two when they are given again.
    const revision = set.revision;
    try set.replace(&.{
        &.{ word("id", "sword"), number("count", 1) },
        &.{ word("id", "sword"), number("count", 1) },
    });
    try expectEqual(revision, set.revision);
}

test "one value of one row changes, comes and goes" {
    var set = data.Set.init(allocator);
    defer set.deinit();
    try set.insert(0, &.{ word("name", "Sword"), number("price", 120) });
    try set.insert(99, &.{word("name", "Bow")});
    try set.insert(0, &.{word("name", "Rope")});
    try expectEqualStrings("Rope", set.rows.items[0].get("name").text);
    try expectEqualStrings("Bow", set.rows.items[2].get("name").text);

    try set.update(1, &.{ number("price", 99), word("owner", "Ada") });
    const sword = &set.rows.items[1];
    try expectEqual(@as(f64, 99), sword.get("price").number);
    try expectEqualStrings("Sword", sword.get("name").text);
    try expectEqualStrings("Ada", sword.get("owner").text);
    try set.update(1, &.{.{ .name = "owner", .value = .none }});
    try expect(set.rows.items[1].get("owner") == .none);

    // Saying what it already says is no change.
    const revision = set.revision;
    try set.update(1, &.{number("price", 99)});
    try expectEqual(revision, set.revision);

    try set.remove(0);
    try expectEqual(@as(usize, 2), set.count());
    try std.testing.expectError(error.NoSuchRow, set.remove(2));
    try std.testing.expectError(error.NoSuchRow, set.update(7, &.{}));
}

test "values read as a person writes them, and sort as a person sorts them" {
    var buffer: [32]u8 = undefined;
    const cases = [_]struct { value: data.Value, words: []const u8 }{
        .{ .value = .{ .number = 12 }, .words = "12" },
        .{ .value = .{ .number = 0.5 }, .words = "0.5" },
        .{ .value = .{ .boolean = true }, .words = "true" },
        .{ .value = .{ .text = "Ada" }, .words = "Ada" },
        .{ .value = .none, .words = "" },
    };
    for (cases) |case| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try case.value.write(&writer);
        try expectEqualStrings(case.words, writer.buffered());
    }
    try expectEqual(std.math.Order.lt, (data.Value{ .number = 9 }).order(.{ .number = 10 }));
    try expectEqual(std.math.Order.lt, (data.Value{ .text = "apple" }).order(.{ .text = "Banana" }));
    try expectEqual(std.math.Order.lt, (data.Value{ .text = "zebra" }).order(.none));
    try expectEqual(@as(?f64, 12.5), (data.Value{ .text = "12.5" }).asNumber());
    // What somebody may be called is no number, and nor is one past counting.
    for ([_][]const u8{ "Nan", "infinity", "-inf", "1e999", "" }) |text| try expectEqual(@as(?f64, null), (data.Value{ .text = text }).asNumber());
    try expect(!(data.Value{ .number = 0 }).truthy());
    try expectEqual(std.math.Order.lt, (data.Value{ .boolean = false }).order(.{ .number = 1 }));
}

test "a table refuses a row past its most, and a store keeps its tables by name" {
    var store = data.Store.init(allocator);
    defer store.deinit();
    const bag = try store.open("bag");
    try bag.insert(0, &.{word("name", "Sword")});
    try expectEqual(bag, try store.open("bag"));
    try expect(store.find("chat") == null);
    _ = try store.open("chat");
    try expect(store.drop("chat"));
    try expect(!store.drop("chat"));
    try std.testing.expectError(error.BadName, store.open(""));
    const long_name: [data.max_set_name_len + 1]u8 = @splat('n');
    try std.testing.expectError(error.BadName, store.open(&long_name));

    const many = try allocator.alloc([]const Field, data.max_rows + 1);
    defer allocator.free(many);
    @memset(many, &.{});
    try std.testing.expectError(error.TooManyRows, bag.replace(many));
    try expectEqual(@as(usize, 1), bag.count());
}

test "a row built out of anything keeps to its limits" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var builder = data.RowBuilder{ .arena = arena.allocator() };
    const long_text: [data.max_text_len - 1]u8 = @splat('x');
    try builder.add("name", .{ .text = long_text ++ "é" });
    try expectEqual(@as(usize, data.max_text_len - 1), builder.fields.items[0].value.text.len);
    const long_name: [data.max_name_len + 1]u8 = @splat('n');
    try builder.add(&long_name, .{ .number = 1 });
    try builder.add("", .{ .number = 1 });
    try builder.add("bad", .{ .number = std.math.nan(f64) });
    try expectEqual(@as(f64, 0), builder.fields.items[1].value.number);
    try expectEqual(@as(usize, 2), builder.fields.items.len);
    // The last word on a name wins.
    try builder.add("name", .{ .text = "again" });
    try expectEqualStrings("again", builder.fields.items[0].value.text);
    for (0..200) |index| {
        try builder.add(try std.fmt.allocPrint(arena.allocator(), "f{d}", .{index}), .{ .number = 1 });
    }
    try expectEqual(data.max_fields, builder.fields.items.len);
    try expect(try builder.joined(long_name[0..60], "long") == null);
    try expectEqualStrings("stats.damage", (try builder.joined("stats", "damage")).?);
}

test "ui.data: a number kept in 32 bits is the one a person wrote, and any other is as it was" {
    for ([_]f64{ 0.7, 0.1, 12.35, 1234.567, 0.00012, -3.3, 99999.9 }) |meant| {
        try std.testing.expectEqual(meant, data.tidy(@as(f32, @floatCast(meant))));
    }
    // Whole ones, halves, and one that needs all of its 64 bits.
    for ([_]f64{ 0, 3, -7, 0.5, 0.125, 1e20, 0.1 + 0.2, std.math.pi }) |whole| try std.testing.expectEqual(whole, data.tidy(whole));
    try std.testing.expect(std.math.isNan(data.tidy(std.math.nan(f64))));
    try std.testing.expect(std.math.isInf(data.tidy(std.math.inf(f64))));
}

test "tables that are put back have the rows there were, and nothing that came since is taken for one of them" {
    var store = data.Store.init(allocator);
    defer store.deinit();
    const things = try store.open("things");
    try things.replace(&.{ &.{ word("name", "Lamp"), number("price", 12) }, &.{word("name", "Rope")} });
    _ = try store.open("empty");
    const rope = things.rows.items[1].identity;
    var before = try store.copy();
    defer before.deinit();

    try things.remove(0);
    try things.insert(1, &.{word("name", "Axe")});
    const axe = things.rows.items[1].identity;
    const later = things.revision;
    _ = try store.open("never");
    try expect(store.drop("empty"));
    store.putBack(&before);

    const back = store.find("things").?;
    try expectEqual(@as(usize, 2), back.count());
    try expectEqualStrings("Lamp", back.rows.items[0].get("name").text);
    try expectEqual(@as(f64, 12), back.rows.items[0].get("price").number);
    try expectEqual(rope, back.rows.items[1].identity);
    try expect(store.find("never") == null and store.find("empty") != null);
    // A number that another state of the table had is that one's for good.
    try expect(back.revision > later);
    try back.insert(2, &.{word("name", "Oil")});
    try expect(back.rows.items[2].identity != axe);
}
