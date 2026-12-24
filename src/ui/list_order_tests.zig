//! Which rows a list shows, and in what order: `src/ui/list_order.zig`.
const std = @import("std");
const testing = std.testing;
const data = @import("data.zig");
const words = @import("words.zig");
const conditions = @import("conditions.zig");
const list_order = @import("list_order.zig");

const Sample = struct {
    set: data.Set,
    shown: std.ArrayList(u32) = .empty,

    fn init() !Sample {
        var out = Sample{ .set = data.Set.init(testing.allocator) };
        errdefer out.set.deinit();
        const names = [_]struct { []const u8, ?f64, []const u8 }{
            .{ "Bow", 40, "bow" },
            .{ "Épée", 250, "sword" },
            .{ "axe", 40, "axe" },
            .{ "Dagger", null, "" },
            .{ "Club", -5, "club" },
            .{ "Earring", 1250, "ring" },
        };
        for (names, 0..) |entry, index| {
            try out.set.insert(index, &.{
                .{ .name = "name", .value = .{ .text = entry[0] } },
                .{ .name = "price", .value = if (entry[1]) |price| .{ .number = price } else .none },
                .{ .name = "kind", .value = .{ .text = entry[2] } },
            });
        }
        return out;
    }

    fn deinit(self: *Sample) void {
        self.shown.deinit(testing.allocator);
        self.set.deinit();
    }

    /// The names the list shows, one after the other.
    fn expect(self: *Sample, filter: []const u8, sort: []const u8, wanted: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const scope: words.Scope = .{};
        const ready = try conditions.Filter.of(arena.allocator(), filter, &scope);
        const sorts = list_order.Sorts.of(sort);
        try list_order.arrange(testing.allocator, self.set.rows.items, &ready, sorts.slice(), &self.shown);
        var line: std.ArrayList(u8) = .empty;
        for (self.shown.items) |index| {
            if (line.items.len != 0) try line.append(arena.allocator(), ' ');
            try line.appendSlice(arena.allocator(), self.set.rows.items[index].get("name").text);
        }
        try testing.expectEqualStrings(wanted, line.items);
    }
};

test "a list with no sort keeps the table's order" {
    var sample = try Sample.init();
    defer sample.deinit();
    try sample.expect("", "", "Bow Épée axe Dagger Club Earring");
    try sample.expect("price > 0", "", "Bow Épée axe Earring");
    try sample.expect("name ~ e", "", "Épée axe Dagger Earring");
}

test "a list sorts by a number or by letter, up or down, and nothing comes last" {
    var sample = try Sample.init();
    defer sample.deinit();
    try sample.expect("", "price", "Club Bow axe Épée Earring Dagger");
    try sample.expect("", "-price", "Earring Épée Bow axe Club Dagger");
    try sample.expect("", "name", "axe Bow Club Dagger Earring Épée");
    try sample.expect("", "-name", "Épée Earring Dagger Club Bow axe");
}

test "a second value decides between rows the first leaves equal" {
    var sample = try Sample.init();
    defer sample.deinit();
    try sample.expect("", "price, name", "Club axe Bow Épée Earring Dagger");
    try sample.expect("", "-price, -name", "Earring Épée Bow axe Club Dagger");
    try sample.expect("price != 0", " - , ,name", "axe Bow Club Dagger Earring Épée");
}

test "a sort is one order, whatever it is given" {
    var set = data.Set.init(testing.allocator);
    defer set.deinit();
    var random = std.Random.DefaultPrng.init(3);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const given = try arena.allocator().alloc([]const data.Field, 700);
    for (given) |*fields| {
        const row = try arena.allocator().alloc(data.Field, 2);
        row[0] = .{ .name = "price", .value = .{ .number = @floatFromInt(random.random().uintLessThan(u32, 40)) } };
        row[1] = .{ .name = "weight", .value = .{ .number = random.random().float(f64) - 0.5 } };
        fields.* = row;
    }
    try set.replace(given);
    var shown: std.ArrayList(u32) = .empty;
    defer shown.deinit(testing.allocator);
    const none: conditions.Filter = .{};
    try list_order.arrange(testing.allocator, set.rows.items, &none, list_order.Sorts.of("price,-weight").slice(), &shown);
    try testing.expectEqual(@as(usize, 700), shown.items.len);
    for (shown.items[1..], shown.items[0..699]) |index, before| {
        const here = &set.rows.items[index];
        const last = &set.rows.items[before];
        try testing.expect(last.get("price").number <= here.get("price").number);
        if (last.get("price").number == here.get("price").number) {
            try testing.expect(last.get("weight").number >= here.get("weight").number);
        }
    }
}
