const std = @import("std");
const data = @import("data.zig");
const data_json = @import("data_json.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `bytes` as a table, the way a list gets it.
fn tableOf(bytes: []const u8, member: []const u8) !data.Set {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var set = data.Set.init(allocator);
    errdefer set.deinit();
    try set.replace(try data_json.read(arena.allocator(), bytes, member));
    return set;
}

test "a list of objects is a row each, and a value inside a value has a name too" {
    var set = try tableOf(
        \\[
        \\  { "name": "Iron sword", "price": 120, "stats": { "damage": 7.5, "speed": 1 }, "tags": ["iron", "blade"], "sold": false },
        \\  { "name": "Rope", "price": 3, "note": null }
        \\]
    , "");
    defer set.deinit();
    try expectEqual(@as(usize, 2), set.count());
    const sword = &set.rows.items[0];
    try expectEqualStrings("Iron sword", sword.get("name").text);
    try expectEqual(@as(f64, 7.5), sword.get("stats.damage").number);
    try expectEqualStrings("blade", sword.get("tags.2").text);
    try expect(!sword.get("sold").boolean);
    try expect(set.rows.items[1].get("note") == .none);
}

test "a table of tables gives each row its key, and words alone are rows too" {
    var armoury = try tableOf(
        \\{ "sword": { "price": 120 }, "bow": { "price": 80, "id": "longbow" } }
    , "");
    defer armoury.deinit();
    try expectEqual(@as(?usize, 0), armoury.find("sword"));
    try expectEqual(@as(?usize, 1), armoury.find("longbow"));

    var words = try tableOf("[\"north\", \"south\", 3]", "");
    defer words.deinit();
    try expectEqualStrings("south", words.rows.items[1].get("value").text);
    try expectEqual(@as(f64, 3), words.rows.items[2].get("value").number);
}

test "a file's one list is its rows, and a member is asked for by name" {
    var only = try tableOf("{ \"version\": 2, \"items\": [{ \"name\": \"Ada\" }] }", "");
    defer only.deinit();
    try expectEqualStrings("Ada", only.rows.items[0].get("name").text);

    const gear = "{ \"weapons\": [{ \"name\": \"Bow\" }], \"armour\": { \"light\": [{ \"name\": \"Cap\" }, { \"name\": \"Boots\" }] } }";
    var light = try tableOf(gear, "armour.light");
    defer light.deinit();
    try expectEqual(@as(usize, 2), light.count());
    try std.testing.expectError(error.NoMember, tableOf(gear, "shields"));

    const address = data_json.Address.of("data/gear.json#armour.light");
    try expectEqualStrings("data/gear.json", address.path);
    try expectEqualStrings("armour.light", address.member);
    try expect(data_json.isFile("data/gear.json#weapons"));
    try expect(!data_json.isFile("bag"));
    try expect(!data_json.isFile("Player/Inventory.items"));
}

test "a file that is no table says which way it is not" {
    try std.testing.expectError(error.NotJson, tableOf("[1, 2", ""));
    try std.testing.expectError(error.NotJson, tableOf("", ""));
    try std.testing.expectError(error.NoRows, tableOf("42", ""));
    try std.testing.expectError(error.NoRows, tableOf("{ \"name\": \"Ada\" }", ""));
    // An empty file of rows is a table with nothing in it.
    var empty = try tableOf("[]", "");
    defer empty.deinit();
    try expectEqual(@as(usize, 0), empty.count());
    var none = try tableOf("{}", "");
    defer none.deinit();
    try expectEqual(@as(usize, 0), none.count());
    // As deep as a file likes: followed four times, then left out.
    const opens: [200]u8 = @splat('[');
    const closes: [200]u8 = @splat(']');
    var deep = try tableOf(&(opens ++ "1".* ++ closes), "");
    defer deep.deinit();
    try expectEqual(@as(usize, 0), deep.rows.items[0].fields().len);
}
