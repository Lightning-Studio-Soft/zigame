//! The tables behind a screen's lists, from Lua: `ui_bindings.zig`.
const std = @import("std");
const support = @import("test_support.zig");
const data = @import("../ui/data.zig");

const Harness = support.Harness;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Run `code` once as a script's `on_start`, with a store behind it.
fn run(store: *data.Store, code: []const u8) !void {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    harness.runtime.ui_tables = store;
    try harness.write("scripts/main.lua", code);
    _ = try harness.spawnScript("Main", "scripts/main.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
}

test "scripting.ui: a script gives a list its rows, and changes them one at a time" {
    var store = data.Store.init(std.testing.allocator);
    defer store.deinit();
    try run(&store,
        \\function on_start(self)
        \\  local ui = zigame.ui
        \\  ui.set_items("bag", {
        \\    { id = "sword", name = "Sword", count = 1, worn = true },
        \\    { id = "rope", name = "Rope", count = 3 },
        \\  })
        \\  assert(ui.item_count("bag") == 2)
        \\  assert(ui.item("bag", 1).name == "Sword" and ui.item("bag", 1).worn == true)
        \\  assert(ui.item("bag", 3) == nil and ui.item("sack", 1) == nil)
        \\  assert(ui.find_item("bag", "rope") == 2 and ui.find_item("bag", 3, "count") == 2)
        \\  assert(ui.find_item("bag", "axe") == nil)
        \\  assert(ui.add_item("bag", { id = "axe", name = "Axe" }) == 3)
        \\  assert(ui.add_item("bag", { id = "map", name = "Map" }, 1) == 1)
        \\  assert(ui.update_item("bag", 3, { count = 2 }))
        \\  assert(ui.item("bag", 3).name == "Rope" and ui.item("bag", 3).count == 2)
        \\  assert(ui.remove_item("bag", 2) and not ui.remove_item("bag", 9))
        \\  local names = {}
        \\  for place, item in ipairs(ui.items("bag")) do names[place] = item.name end
        \\  assert(table.concat(names, " ") == "Map Rope Axe", table.concat(names, " "))
        \\end
    );
    const set = store.find("bag").?;
    try expectEqual(@as(usize, 3), set.count());
    try expectEqualStrings("Rope", set.rows.items[1].get("name").text);
    try expectEqual(@as(f64, 2), set.rows.items[1].get("count").number);
}

test "scripting.ui: the same table given again changes nothing, and one row more is one row changed" {
    var store = data.Store.init(std.testing.allocator);
    defer store.deinit();
    try run(&store,
        \\function on_start(self)
        \\  local function rows(count)
        \\    local out = {}
        \\    for index = 1, count do out[index] = { id = index, name = "Thing " .. index, price = index * 1.5 } end
        \\    return out
        \\  end
        \\  zigame.ui.set_items("stock", rows(200))
        \\end
    );
    const set = store.find("stock").?;
    const revision = set.revision;
    const first = set.rows.items[0].identity;
    try run(&store,
        \\function on_start(self)
        \\  local out = {}
        \\  for index = 1, 200 do out[index] = { price = index * 1.5, name = "Thing " .. index, id = index } end
        \\  zigame.ui.set_items("stock", out)
        \\end
    );
    try expectEqual(revision, set.revision);
    try expectEqual(first, set.rows.items[0].identity);
}

test "scripting.ui: words alone are rows, and clearing leaves none" {
    var store = data.Store.init(std.testing.allocator);
    defer store.deinit();
    try run(&store,
        \\function on_start(self)
        \\  zigame.ui.set_items("log", { "Hello", 12, false })
        \\  assert(zigame.ui.item("log", 1).value == "Hello")
        \\  zigame.ui.set_items("gone", { "one" })
        \\  zigame.ui.clear_items("gone")
        \\end
    );
    try expectEqualStrings("Hello", store.find("log").?.rows.items[0].get("value").text);
    try expectEqual(@as(usize, 0), store.find("gone").?.count());
}

test "scripting.ui: a row that cannot be one is refused by its place and the value's name, and nothing leaks" {
    var store = data.Store.init(std.testing.allocator);
    defer store.deinit();
    try run(&store,
        \\function on_start(self)
        \\  local function refused(rows)
        \\    local ok, why = pcall(zigame.ui.set_items, "bag", rows)
        \\    assert(not ok)
        \\    return why
        \\  end
        \\  local why = refused({ { name = "Sword" }, { name = "Rope", tags = {} } })
        \\  assert(why:find("row 2") and why:find('"tags" is a table'), why)
        \\  why = refused({ { "Sword" } })
        \\  assert(why:find("row 1") and why:find("have names"), why)
        \\  why = refused({ { name = "Sword" }, nil, { name = "Rope" } })
        \\  assert(why:find("row 2 is nil"), why)
        \\  assert(not pcall(zigame.ui.set_items, "bag", 5))
        \\  local ok, said = pcall(zigame.ui.add_item, "bag")
        \\  assert(not ok and said:find("row 1 is nil"), said)
        \\end
    );
    if (store.find("bag")) |set| try expectEqual(@as(usize, 0), set.count());
}

test "scripting.ui: a runtime with no screens answers nothing and fails nothing" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/main.lua",
        \\function on_start(self)
        \\  zigame.ui.set_items("bag", { { name = "Sword" } })
        \\  assert(zigame.ui.item_count("bag") == 0)
        \\  assert(zigame.ui.item("bag", 1) == nil)
        \\  assert(zigame.ui.selected("Bag") == nil)
        \\  assert(#zigame.ui.selected_places("Bag") == 0)
        \\  assert(zigame.ui.select("Bag", 1) == false)
        \\end
    );
    _ = try harness.spawnScript("Main", "scripts/main.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
}
