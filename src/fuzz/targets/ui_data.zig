//! Fuzz target: a JSON file as a list's rows (`ui/data_json.zig`): a project's
//! `data/shop.json`. What loads becomes a table, is filtered, sorted and written
//! out the way a list shows it, and is then given a second time: the same rows
//! again are nothing new.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const conditions = @import("../../ui/conditions.zig");
const data = @import("../../ui/data.zig");
const data_json = @import("../../ui/data_json.zig");
const list_order = @import("../../ui/list_order.zig");
const words = @import("../../ui/words.zig");

const Allocator = std.mem.Allocator;

pub const target = fuzz.Target{
    .name = "ui_data",
    .format = .json,
    .run = runData,
    .dictionary = &.{ "id", "name", "price", "items", "weapons", "value" },
};

fn runData(allocator: Allocator, input: []const u8) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rows = data_json.read(arena.allocator(), input, "") catch |err| switch (err) {
        error.NoRows => try data_json.read(arena.allocator(), input, "weapons.2"),
        else => return err,
    };
    var set = data.Set.init(allocator);
    defer set.deinit();
    try set.replace(rows);
    if (set.count() != rows.len) return common.oracle("ui_data: the table has not the file's rows", "", "");

    const revision = set.revision;
    try set.replace(rows);
    if (set.revision != revision) return common.oracle("ui_data: the same rows given again count as new", input, "");

    const filter = try conditions.Filter.of(arena.allocator(), "a; price >= 1; name != sword", &.{});
    const sorts = list_order.Sorts.of("-price, name, id");
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(allocator);
    try list_order.arrange(allocator, set.rows.items, &filter, sorts.slice(), &order);
    var everything: std.ArrayList(u32) = .empty;
    defer everything.deinit(allocator);
    try list_order.arrange(allocator, set.rows.items, &.{}, sorts.slice(), &everything);
    if (everything.items.len != rows.len or order.items.len > rows.len) return common.oracle("ui_data: a sort lost a row", input, "");

    for (everything.items, 0..) |place, index| {
        var buffer: [128]u8 = undefined;
        const scope = words.Scope{ .row = &set.rows.items[place], .index = index };
        const line = words.into(&buffer, "{index}. {item.name} {item.price:,.2} {item.value:k} {item.id:clock} {item}", &scope);
        if (std.unicode.utf8ValidateSlice(input) and !std.unicode.utf8ValidateSlice(line)) return common.oracle("ui_data: a line was cut inside a letter", input, line);
    }
}
