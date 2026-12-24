//! **`zigame.ui.*` for the lists of a screen** (docs/SCRIPTING.md -> "zigame.ui",
//! docs/UI.md -> "Lists"): the tables behind them, and the rows chosen in them.
//!
//! ```lua
//! zigame.ui.set_items("bag", { { id = "sword", name = "Sword", count = 1 } })
//! zigame.ui.update_item("bag", 1, { count = 2 })
//! zigame.on("ui_activate", function(event) equip(event.item.id) end)
//! ```
//!
//! A row holds numbers, words and true or false, by name. Giving a list its whole
//! table again each time is fine: what is the same stays as it is, and only rows
//! that changed are drawn again.
//!
//! Places count from 1, like everything in Lua, and are places in the TABLE: a list
//! that sorts or hides rows says so for itself (`{index}` is the place shown).
const std = @import("std");
const zlua = @import("zlua");
const data = @import("../ui/data.zig");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;

/// Put the functions into the `zigame.ui` table on top of the stack.
pub fn install(lua: *Lua) void {
    bindings.setFn(lua, "set_items", luaSetItems);
    bindings.setFn(lua, "items", luaItems);
    bindings.setFn(lua, "item", luaItem);
    bindings.setFn(lua, "item_count", luaItemCount);
    bindings.setFn(lua, "find_item", luaFindItem);
    bindings.setFn(lua, "add_item", luaAddItem);
    bindings.setFn(lua, "update_item", luaUpdateItem);
    bindings.setFn(lua, "remove_item", luaRemoveItem);
    bindings.setFn(lua, "clear_items", luaClearItems);
    bindings.setFn(lua, "selected", luaSelected);
    bindings.setFn(lua, "selected_places", luaSelectedPlaces);
    bindings.setFn(lua, "select", luaSelect);
    bindings.setFn(lua, "scroll_to", luaScrollTo);
    bindings.setFn(lua, "value", luaValue);
    bindings.setFn(lua, "set_value", luaSetValue);
    bindings.setFn(lua, "ask", luaAsk);
    bindings.setFn(lua, "carried", luaCarried);
    bindings.setFn(lua, "window", luaWindow);
    bindings.setFn(lua, "set_window", luaSetWindow);
    bindings.setFn(lua, "play", luaPlay);
    bindings.setFn(lua, "language", luaLanguage);
    bindings.setFn(lua, "set_language", luaSetLanguage);
    bindings.setFn(lua, "words", luaWords);
}

/// What a script is told when what it gave is no row: kept until the memory is
/// given back, for raising unwinds past everything.
const Problem = struct {
    buffer: [240]u8 = undefined,
    text: []const u8 = "",

    fn say(self: *Problem, comptime format: []const u8, values: anytype) error{Refused} {
        self.text = std.fmt.bufPrint(&self.buffer, format, values) catch "a row that cannot be read";
        return error.Refused;
    }
};

const ReadError = error{ OutOfMemory, Refused };

/// A Lua table as a row's fields, by name so that the same row reads the same. The
/// words are the table's own: they live as long as it is on the stack.
fn readRow(lua: *Lua, index: i32, arena: std.mem.Allocator, place: usize, problem: *Problem) ReadError![]const data.Field {
    const row = lua.absIndex(index);
    var fields: std.ArrayList(data.Field) = .empty;
    switch (lua.typeOf(row)) {
        .table => {},
        // A list with a gap in it, or no row at all.
        .none, .nil => return problem.say("row {d} is nil; a row is {{ name = \"Sword\", count = 2 }}, or words or a number alone", .{place}),
        else => {
            // A list of plain words or numbers: each is a row's `{item}`.
            try fields.append(arena, .{ .name = "value", .value = try readValue(lua, row, "value", place, problem) });
            return fields.items;
        },
    }
    lua.pushNil();
    while (lua.next(row)) {
        if (lua.typeOf(-2) != .string) return problem.say("row {d}: a row's values have names, like {{ name = \"Sword\", count = 2 }}", .{place});
        const name = lua.toString(-2) catch unreachable;
        if (name.len == 0 or name.len > data.max_name_len) return problem.say("row {d}: a value's name is 1 to {d} letters long", .{ place, data.max_name_len });
        if (fields.items.len == data.max_fields) return problem.say("row {d}: more than {d} values in one row", .{ place, data.max_fields });
        try fields.append(arena, .{ .name = name, .value = try readValue(lua, lua.getTop(), name, place, problem) });
        lua.pop(1);
    }
    std.mem.sortUnstable(data.Field, fields.items, {}, isBefore);
    return fields.items;
}

fn isBefore(_: void, left: data.Field, right: data.Field) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn readValue(lua: *Lua, index: i32, name: []const u8, place: usize, problem: *Problem) ReadError!data.Value {
    return switch (lua.typeOf(index)) {
        .number => .{ .number = lua.toNumber(index) catch 0 },
        .string => .{ .text = lua.toString(index) catch "" },
        .boolean => .{ .boolean = lua.toBoolean(index) },
        .none, .nil => .none,
        else => |kind| problem.say("row {d}: \"{s}\" is a {t}; a row holds numbers, words and true or false", .{ place, name, kind }),
    };
}

/// A row as a Lua table: a copy, so changing it changes nothing (`update_item` does).
fn pushRow(lua: *Lua, row: *const data.Row) void {
    const fields = row.fields();
    lua.createTable(0, @intCast(fields.len));
    for (fields) |field| {
        _ = lua.pushString(field.name);
        pushValue(lua, field.value);
        lua.setTable(-3);
    }
}

fn pushValue(lua: *Lua, value: data.Value) void {
    switch (value) {
        .none => lua.pushNil(),
        .number => |number| if (@floor(number) == number and @abs(number) < 1e15) lua.pushInteger(@intFromFloat(number)) else lua.pushNumber(number),
        .text => |text| _ = lua.pushString(text),
        .boolean => |boolean| lua.pushBoolean(boolean),
    }
}

/// The tables of the session, or null in a runtime with none (a unit test).
fn tablesOf(lua: *Lua) ?*data.Store {
    return ScriptRuntime.fromState(lua).ui_tables;
}

/// The table called by argument 1, made when it is not there.
fn openTable(lua: *Lua, what: []const u8) ?*data.Set {
    const store = tablesOf(lua) orelse return null;
    const name = lua.checkString(1);
    return store.open(name) catch |err| switch (err) {
        error.OutOfMemory => bindings.raise(lua, "{s}: out of memory", .{what}),
        error.BadName => bindings.raise(lua, "{s}: \"{s}\" is no name for a table (1 to {d} letters)", .{ what, name, data.max_set_name_len }),
    };
}

/// The place argument `index` names, from 0; null when the table has none there.
fn placeOf(lua: *Lua, index: i32, set: *const data.Set) ?usize {
    const number = lua.checkInteger(index);
    if (number < 1 or number > set.count()) return null;
    return @intCast(number - 1);
}

fn raiseProblem(lua: *Lua, what: []const u8, problem: *const Problem) noreturn {
    bindings.raise(lua, "{s}: {s}", .{ what, problem.text });
}

/// `zigame.ui.set_items(table, rows)`: the whole table; rows with an `id` keep who
/// they are when they move.
fn luaSetItems(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.set_items");
    if (lua.typeOf(2) != .table) bindings.raise(lua, "zigame.ui.set_items: the second argument is a list of rows", .{});
    const set = openTable(lua, "zigame.ui.set_items") orelse return 0;
    var problem = Problem{};
    setItems(lua, set, &problem) catch |err| switch (err) {
        error.Refused => raiseProblem(lua, "zigame.ui.set_items", &problem),
        error.OutOfMemory => bindings.raise(lua, "zigame.ui.set_items: out of memory", .{}),
        error.TooManyRows => bindings.raise(lua, "zigame.ui.set_items: a table holds up to {d} rows", .{data.max_rows}),
        error.NoSuchRow => unreachable,
    };
    return 0;
}

fn setItems(lua: *Lua, set: *data.Set, problem: *Problem) (ReadError || data.Set.Error)!void {
    var arena = std.heap.ArenaAllocator.init(ScriptRuntime.fromState(lua).allocator);
    defer arena.deinit();
    const count = lua.lenRaw(2);
    if (count > data.max_rows) return error.TooManyRows;
    const rows = try arena.allocator().alloc([]const data.Field, count);
    for (rows, 1..) |*row, place| {
        _ = lua.getIndexRaw(2, @intCast(place));
        row.* = try readRow(lua, lua.getTop(), arena.allocator(), place, problem);
        // The row's words are the table's: it stays reachable from argument 2.
        lua.pop(1);
    }
    return set.replace(rows);
}

/// `zigame.ui.items(table)`: every row, as a list of copies.
fn luaItems(lua: *Lua) i32 {
    const store = tablesOf(lua);
    const name = lua.checkString(1);
    const set = if (store) |tables| tables.find(name) else null;
    const rows: []const data.Row = if (set) |found| found.rows.items else &.{};
    lua.createTable(@intCast(rows.len), 0);
    for (rows, 1..) |*row, place| {
        pushRow(lua, row);
        lua.setIndex(-2, @intCast(place));
    }
    return 1;
}

/// `zigame.ui.item(table, place)`: one row's copy, or nil.
fn luaItem(lua: *Lua) i32 {
    const store = tablesOf(lua);
    const name = lua.checkString(1);
    if (if (store) |tables| tables.find(name) else null) |set| {
        if (placeOf(lua, 2, set)) |place| {
            pushRow(lua, &set.rows.items[place]);
            return 1;
        }
    }
    lua.pushNil();
    return 1;
}

fn luaItemCount(lua: *Lua) i32 {
    const store = tablesOf(lua);
    const name = lua.checkString(1);
    const set = if (store) |tables| tables.find(name) else null;
    lua.pushInteger(@intCast(if (set) |found| found.count() else 0));
    return 1;
}

/// `zigame.ui.find_item(table, value [, name])`: the place of the first row whose
/// `id` (or `name`) is `value`, or nil.
fn luaFindItem(lua: *Lua) i32 {
    const store = tablesOf(lua);
    const set = (if (store) |tables| tables.find(lua.checkString(1)) else null) orelse {
        lua.pushNil();
        return 1;
    };
    var problem = Problem{};
    const wanted = readValue(lua, 2, "value", 1, &problem) catch raiseProblem(lua, "zigame.ui.find_item", &problem);
    const field = if (lua.isNoneOrNil(3)) data.id_field else lua.checkString(3);
    // Nothing is no row's: not even that of one that has no such value.
    if (wanted != .none) for (set.rows.items, 1..) |*row, place| {
        if (!row.get(field).eql(wanted)) continue;
        lua.pushInteger(@intCast(place));
        return 1;
    };
    lua.pushNil();
    return 1;
}

/// `zigame.ui.add_item(table, row [, place])` -> the place it got: the end, or
/// before the row that is at `place` now.
fn luaAddItem(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.add_item");
    const set = openTable(lua, "zigame.ui.add_item") orelse return 0;
    const place = if (lua.isNoneOrNil(3)) set.count() else placeOf(lua, 3, set) orelse set.count();
    changeRow(lua, set, place, .insert, "zigame.ui.add_item");
    lua.pushInteger(@intCast(place + 1));
    return 1;
}

/// `zigame.ui.update_item(table, place, values)` -> whether there is such a row: the
/// values given are set, the others stay.
fn luaUpdateItem(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.update_item");
    const set = openTable(lua, "zigame.ui.update_item") orelse return 0;
    const place = placeOf(lua, 2, set);
    if (place) |found| {
        lua.pushValue(3);
        lua.replace(2);
        changeRow(lua, set, found, .update, "zigame.ui.update_item");
    }
    lua.pushBoolean(place != null);
    return 1;
}

const Change = enum { insert, update };

/// Argument 2 as the row at `place`.
fn changeRow(lua: *Lua, set: *data.Set, place: usize, change: Change, what: []const u8) void {
    var problem = Problem{};
    changeRowOf(lua, set, place, change, &problem) catch |err| switch (err) {
        error.Refused => raiseProblem(lua, what, &problem),
        error.OutOfMemory => bindings.raise(lua, "{s}: out of memory", .{what}),
        error.TooManyRows => bindings.raise(lua, "{s}: a table holds up to {d} rows", .{ what, data.max_rows }),
        error.NoSuchRow => {},
    };
}

fn changeRowOf(lua: *Lua, set: *data.Set, place: usize, change: Change, problem: *Problem) (ReadError || data.Set.Error)!void {
    var arena = std.heap.ArenaAllocator.init(ScriptRuntime.fromState(lua).allocator);
    defer arena.deinit();
    const fields = try readRow(lua, 2, arena.allocator(), place + 1, problem);
    switch (change) {
        .insert => try set.insert(place, fields),
        .update => try set.update(place, fields),
    }
}

fn luaRemoveItem(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.remove_item");
    const set = openTable(lua, "zigame.ui.remove_item") orelse return 0;
    const place = placeOf(lua, 2, set);
    if (place) |found| set.remove(found) catch |err| switch (err) {
        error.OutOfMemory => bindings.raise(lua, "zigame.ui.remove_item: out of memory", .{}),
        error.TooManyRows, error.NoSuchRow => {},
    };
    lua.pushBoolean(place != null);
    return 1;
}

fn luaClearItems(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.clear_items");
    if (openTable(lua, "zigame.ui.clear_items")) |set| set.clear();
    return 0;
}

/// The list widget the first arguments name (`[screen,] list`), and which argument
/// comes after it. A screen is only named when a second word follows.
fn listArguments(lua: *Lua) struct { screen: []const u8, list: []const u8, next: i32 } {
    const has_screen = lua.typeOf(2) == .string;
    return .{
        .screen = if (has_screen) lua.checkString(1) else "",
        .list = lua.checkString(if (has_screen) 2 else 1),
        .next = if (has_screen) 3 else 2,
    };
}

/// `zigame.ui.selected([screen,] list)` -> the chosen row and its place in the
/// table; nil when none is. Of several, the one chosen first.
fn luaSelected(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const given = listArguments(lua);
    const hook = self.ui_lists_hook orelse return pushNothing(lua);
    var places: [1]usize = undefined;
    const chosen = hook.selected(hook.ctx, given.screen, given.list, &places) orelse return pushNothing(lua);
    if (chosen.count == 0) return pushNothing(lua);
    pushRow(lua, &chosen.set.rows.items[places[0]]);
    lua.pushInteger(@intCast(places[0] + 1));
    return 2;
}

fn pushNothing(lua: *Lua) i32 {
    lua.pushNil();
    return 1;
}

/// `zigame.ui.selected_places([screen,] list)` -> the places of every chosen row.
fn luaSelectedPlaces(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const given = listArguments(lua);
    var few: [256]usize = undefined;
    const hook = self.ui_lists_hook orelse return pushPlaces(lua, &.{});
    const chosen = hook.selected(hook.ctx, given.screen, given.list, &few) orelse return pushPlaces(lua, &.{});
    if (chosen.count <= few.len) return pushPlaces(lua, few[0..chosen.count]);
    const many = self.allocator.alloc(usize, chosen.count) catch bindings.raise(lua, "zigame.ui.selected_places: out of memory", .{});
    defer self.allocator.free(many);
    _ = hook.selected(hook.ctx, given.screen, given.list, many);
    return pushPlaces(lua, many);
}

/// Push a list of places, which a script counts from 1.
fn pushPlaces(lua: *Lua, places: []const usize) i32 {
    lua.createTable(@intCast(places.len), 0);
    for (places, 1..) |place, index| {
        lua.pushInteger(@intCast(place + 1));
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.ui.select([screen,] list, place)` -> whether there is such a row; nil for
/// `place` lets go of every row.
fn luaSelect(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.select");
    return withPlace(lua, .select);
}

/// `zigame.ui.scroll_to([screen,] list, place)` -> whether there is such a row.
fn luaScrollTo(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.scroll_to");
    return withPlace(lua, .scroll);
}

/// `zigame.ui.value([screen,] widget)` -> what a slider, a tick box, tabs, a drop-down
/// or a text field holds; nil for no such widget.
fn luaValue(lua: *Lua) i32 {
    const given = widgetArguments(lua, 1);
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook orelse {
        lua.pushNil();
        return 1;
    };
    var buffer: [data.max_text_len]u8 = undefined;
    pushValue(lua, hook.value(hook.ctx, given.screen, given.widget, &buffer) orelse .none);
    return 1;
}

/// `zigame.ui.set_value([screen,] widget, value)` -> whether it was taken.
fn luaSetValue(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.set_value");
    const given = widgetArguments(lua, 2);
    const value: data.Value = switch (lua.typeOf(given.next)) {
        .number => .{ .number = lua.toNumber(given.next) catch 0 },
        .string => .{ .text = lua.toString(given.next) catch "" },
        .boolean => .{ .boolean = lua.toBoolean(given.next) },
        else => |kind| bindings.raise(lua, "zigame.ui.set_value: a value is a number, words or true and false, not a {t}", .{kind}),
    };
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.setValue(hook.ctx, given.screen, given.widget, value));
    return 1;
}

/// `zigame.ui.ask(question [, { title, yes, no, focus, pauses }], function(yes) … end)`
/// -> a handle that takes the question back; nil when it is not asked.
fn luaAsk(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.ask");
    const self = ScriptRuntime.fromState(lua);
    const owner = bindings.currentInstance(self, lua);
    var asked = Asked{ .question = lua.checkString(1) };
    const has_options = lua.typeOf(2) == .table;
    if (has_options) readOptions(lua, 2, &asked);
    const place: i32 = if (has_options) 3 else 2;
    if (lua.typeOf(place) != .function) bindings.raise(lua, "zigame.ui.ask(question, function(yes) ... end): the last thing given is the function that is told the answer", .{});
    const hook = self.ui_lists_hook orelse return pushNothing(lua);
    lua.pushValue(place);
    const fn_ref = lua.ref(zlua.registry_index);
    const id = self.addAnswer(owner, fn_ref) catch {
        self.dropRef(fn_ref);
        bindings.raise(lua, "zigame.ui.ask: out of memory", .{});
    };
    const kept = hook.ask(hook.ctx, &asked, id);
    if (kept != id) _ = self.cancelHandle(id);
    bindings.pushHandle(self, lua, kept orelse return pushNothing(lua));
    return 1;
}

/// The words of a question, as they stand in the script's table.
fn readOptions(lua: *Lua, index: i32, asked: *Asked) void {
    inline for (.{ "title", "yes", "no" }) |name| {
        switch (lua.getField(index, name)) {
            .nil => {},
            // (The table holds the words, so they stay when they leave the stack.)
            .string => @field(asked, name) = lua.toString(-1) catch "",
            else => |kind| bindings.raise(lua, "zigame.ui.ask: {s} is words, not a {t}", .{ name, kind }),
        }
        lua.pop(1);
    }
    if (lua.getField(index, "focus") == .string) {
        const word = lua.toString(-1) catch "";
        if (!std.ascii.eqlIgnoreCase(word, "yes") and !std.ascii.eqlIgnoreCase(word, "no")) bindings.raise(lua, "zigame.ui.ask: focus is \"yes\" or \"no\", not \"{s}\"", .{word});
        asked.starts_yes = std.ascii.eqlIgnoreCase(word, "yes");
    }
    lua.pop(1);
    if (lua.getField(index, "pauses") == .boolean) asked.pauses = lua.toBoolean(-1);
    lua.pop(1);
}

const WidgetArguments = struct { screen: []const u8 = "", widget: []const u8, next: i32 };

/// `[screen,] widget, …`: a screen is named when there is one argument more than the
/// `least` the function takes.
fn widgetArguments(lua: *Lua, least: i32) WidgetArguments {
    if (lua.getTop() <= least) return .{ .widget = lua.checkString(1), .next = 2 };
    return .{ .screen = lua.checkString(1), .widget = lua.checkString(2), .next = 3 };
}

fn withPlace(lua: *Lua, what: ListsHook.Verb) i32 {
    const self = ScriptRuntime.fromState(lua);
    const given = listArguments(lua);
    // A place no table can have is as one that is not there.
    const place: ?usize = if (lua.isNoneOrNil(given.next)) null else std.math.cast(usize, lua.checkInteger(given.next)) orelse 0;
    const hook = self.ui_lists_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.act(hook.ctx, what, given.screen, given.list, if (place) |number| (if (number == 0) std.math.maxInt(usize) else number - 1) else null));
    return 1;
}

/// The rows chosen in a list: how many, and the table they are in.
pub const Chosen = struct { set: *const data.Set, count: usize };

/// What the shown screens answer about their lists and what their widgets hold; the
/// session's.
pub const ListsHook = struct {
    ctx: *anyopaque,
    /// The places, in its table, of the rows chosen in a list; null for no such
    /// list. An empty `screen` is the front one.
    selected: *const fn (ctx: *anyopaque, screen: []const u8, list: []const u8, places: []usize) ?Chosen,
    act: *const fn (ctx: *anyopaque, verb: Verb, screen: []const u8, list: []const u8, place: ?usize) bool,
    /// What a widget holds, its words in `buffer`; null when there is none.
    value: *const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, buffer: []u8) ?data.Value,
    setValue: *const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, value: data.Value) bool,
    /// Asks the player; `id` is the function's that is told. The id of the one that will
    /// be told, which is an older one when the same script waits for the same question
    /// already; null when it is not asked.
    ask: *const fn (ctx: *anyopaque, asked: *const Asked, id: u32) ?u32,
    /// What the player drags now, or null.
    carried: *const fn (ctx: *anyopaque) ?Dragged,
    /// Where a window of a screen that is up is now, or null.
    window: *const fn (ctx: *anyopaque, screen: []const u8, name: []const u8) ?WindowBox,
    /// Put it somewhere, or with null back where its file has it.
    setWindow: *const fn (ctx: *anyopaque, screen: []const u8, name: []const u8, place: ?WindowPlace) bool,
    /// Begin the movements of a widget that wait for a script.
    play: *const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8) bool,
    /// The language the game speaks to this player, and another one for them.
    language: *const fn (ctx: *anyopaque) Spoken,
    setLanguage: *const fn (ctx: *anyopaque, tag: []const u8) bool,
    /// The line of a key of `strings.json` in that language, in `buffer`.
    words: *const fn (ctx: *anyopaque, key: []const u8, values: []const data.Field, buffer: []u8) []const u8,

    pub const Verb = enum { select, scroll };
};

/// A language: `de`, and what it calls itself.
pub const Spoken = struct { tag: []const u8, name: []const u8 };

/// What `zigame.ui.ask` asks.
pub const Asked = struct {
    question: []const u8,
    title: []const u8 = "",
    yes: []const u8 = "",
    no: []const u8 = "",
    /// Yes has the focus when it comes up.
    starts_yes: bool = false,
    /// The game stands still until it is answered.
    pauses: bool = true,
};

/// Where a player's window is, pixels at 1080p from the left and top of the screen.
pub const WindowBox = struct {
    at: [2]f32,
    size: [2]f32,
    is_locked: bool,
};

/// Where it is to go: what is null stays as it is.
pub const WindowPlace = struct {
    at: [2]?f32 = .{ null, null },
    size: [2]?f32 = .{ null, null },
    is_locked: ?bool = null,
};

/// What happened on a screen, for `zigame.on("ui_click", …)`.
pub const Happening = struct {
    /// `ui_click`, `ui_select`…
    event: []const u8,
    screen: []const u8,
    widget: []const u8,
    /// The list row it happened in, and its place in the table from 0.
    row: ?*const data.Row = null,
    place: usize = 0,
    /// What the widget it happened to holds: the words of a field, a slider's number.
    value: data.Value = .none,
    /// What was dragged, when it is about that.
    drag: ?Dragged = null,
};

/// What is in the hand: `event.drag`, and what `zigame.ui.carried()` answers.
pub const Dragged = struct {
    /// The row it is, and the place that had in its table from 0; null for a widget that is
    /// no row.
    item: ?*const data.Row = null,
    place: usize = 0,
    /// The table's name.
    list: []const u8 = "",
    value: data.Value = .none,
    screen: []const u8 = "",
    widget: []const u8 = "",
};

/// Push what is in the hand: `{ list, row, item, value, screen, widget }`.
fn pushDragged(lua: *Lua, dragged: *const Dragged) void {
    lua.createTable(0, 6);
    _ = lua.pushString(dragged.list);
    lua.setField(-2, "list");
    _ = lua.pushString(dragged.screen);
    lua.setField(-2, "screen");
    _ = lua.pushString(dragged.widget);
    lua.setField(-2, "widget");
    pushValue(lua, dragged.value);
    lua.setField(-2, "value");
    const item = dragged.item orelse return;
    lua.pushInteger(@intCast(dragged.place + 1));
    lua.setField(-2, "row");
    pushRow(lua, item);
    lua.setField(-2, "item");
}

/// `zigame.ui.carried()` -> what the player drags now, or nil.
fn luaCarried(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.ui_lists_hook orelse return pushNothing(lua);
    const dragged = hook.carried(hook.ctx) orelse return pushNothing(lua);
    pushDragged(lua, &dragged);
    return 1;
}

/// `zigame.ui.play([screen,] widget)` -> whether anything of it waits for that.
fn luaPlay(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.play");
    const has_screen = !lua.isNoneOrNil(2);
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook;
    lua.pushBoolean(if (hook) |found| found.play(found.ctx, screen, widget) else false);
    return 1;
}

/// `zigame.ui.language()` -> `"de"`, `"Deutsch"`: what the game speaks to this player.
fn luaLanguage(lua: *Lua) i32 {
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook orelse return pushNothing(lua);
    const spoken = hook.language(hook.ctx);
    _ = lua.pushString(spoken.tag);
    _ = lua.pushString(spoken.name);
    return 2;
}

/// `zigame.ui.set_language(tag)` -> whether the game speaks it. `""` is what the player's
/// machine asks for.
fn luaSetLanguage(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.set_language");
    const tag = lua.checkString(1);
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook;
    lua.pushBoolean(if (hook) |found| found.setLanguage(found.ctx, tag) else false);
    return 1;
}

/// The longest line `zigame.ui.words` answers with.
const max_words = 4096;

/// `zigame.ui.words(key, values)` -> the line of `strings.json` in the player's language,
/// each `{name}` in it the value `values` has by that name.
fn luaWords(lua: *Lua) i32 {
    const key = lua.checkString(1);
    var problem = Problem{};
    var buffer: [max_words]u8 = undefined;
    const said = wordsOf(lua, key, &problem, &buffer) catch |err| switch (err) {
        error.Refused => raiseProblem(lua, "zigame.ui.words", &problem),
        error.OutOfMemory => bindings.raise(lua, "zigame.ui.words: out of memory", .{}),
    };
    _ = lua.pushString(said);
    return 1;
}

fn wordsOf(lua: *Lua, key: []const u8, problem: *Problem, buffer: []u8) ReadError![]const u8 {
    const runtime = ScriptRuntime.fromState(lua);
    const hook = runtime.ui_lists_hook orelse return key;
    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();
    const values = switch (lua.typeOf(2)) {
        .none, .nil => &.{},
        .table => try readRow(lua, 2, arena.allocator(), 1, problem),
        else => |kind| return problem.say("the values are a table like {{ name = \"Sword\" }}, not a {t}", .{kind}),
    };
    return hook.words(hook.ctx, if (std.mem.startsWith(u8, key, "@")) key[1..] else key, values, buffer);
}

/// The four numbers a script says a window's place with.
const box_names = [_][:0]const u8{ "x", "y", "w", "h" };

/// `zigame.ui.window(screen, name)` -> `{ x, y, w, h, locked }`, or nil when the screen is
/// not up or has no such window.
fn luaWindow(lua: *Lua) i32 {
    const screen = lua.checkString(1);
    const name = lua.checkString(2);
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook orelse return pushNothing(lua);
    const found = hook.window(hook.ctx, screen, name) orelse return pushNothing(lua);
    lua.createTable(0, box_names.len + 1);
    for (box_names, [_]f32{ found.at[0], found.at[1], found.size[0], found.size[1] }) |field, number| {
        lua.pushNumber(number);
        lua.setField(-2, field);
    }
    lua.pushBoolean(found.is_locked);
    lua.setField(-2, "locked");
    return 1;
}

/// `zigame.ui.set_window(screen, name, { x, y, w, h, locked })` -> whether there is one. What
/// is left out stays; no table at all puts it back where its file has it.
fn luaSetWindow(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.ui.set_window");
    const screen = lua.checkString(1);
    const name = lua.checkString(2);
    var wanted: ?WindowPlace = null;
    switch (lua.typeOf(3)) {
        .none, .nil => {},
        .table => wanted = readPlace(lua, 3),
        else => |kind| bindings.raise(lua, "zigame.ui.set_window(screen, name, place): a place is {{ x = 0, y = 0, w = 400, h = 300, locked = false }}, or nil for where the file has it, not a {t}", .{kind}),
    }
    const hook = ScriptRuntime.fromState(lua).ui_lists_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.setWindow(hook.ctx, screen, name, wanted));
    return 1;
}

fn readPlace(lua: *Lua, index: i32) WindowPlace {
    var out = WindowPlace{};
    for (box_names, 0..) |field, place| {
        defer lua.pop(1);
        const number: f32 = switch (lua.getField(index, field)) {
            .nil => continue,
            .number => @floatCast(lua.toNumber(-1) catch 0),
            else => |kind| bindings.raise(lua, "zigame.ui.set_window: {s} is a number of pixels at 1080p, not a {t}", .{ field, kind }),
        };
        if (!std.math.isFinite(number)) bindings.raise(lua, "zigame.ui.set_window: {s} is not a number that can be drawn", .{field});
        (if (place < 2) &out.at[place] else &out.size[place - 2]).* = number;
    }
    if (lua.getField(index, "locked") == .boolean) out.is_locked = lua.toBoolean(-1);
    lua.pop(1);
    return out;
}

/// Push the table a `ui_…` event carries: `{ screen, widget, row, item }`, and `value`
/// from a widget that holds one.
pub fn pushHappening(lua: *Lua, happening: *const Happening) void {
    lua.createTable(0, 4);
    _ = lua.pushString(happening.screen);
    lua.setField(-2, "screen");
    _ = lua.pushString(happening.widget);
    lua.setField(-2, "widget");
    if (happening.value != .none) {
        pushValue(lua, happening.value);
        lua.setField(-2, "value");
    }
    if (happening.drag) |*dragged| {
        pushDragged(lua, dragged);
        lua.setField(-2, "drag");
    }
    const row = happening.row orelse return;
    lua.pushInteger(@intCast(happening.place + 1));
    lua.setField(-2, "row");
    pushRow(lua, row);
    lua.setField(-2, "item");
}

test {
    _ = @import("ui_bindings_tests.zig");
}
