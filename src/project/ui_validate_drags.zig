//! **What dragging gets wrong** (docs/UI.md -> "Drag and drop"): a thing no slot takes, a
//! slot nothing comes to, a table a drop cannot change, and a `{drag.…}` nothing has.
//! `ui_validate_rules.zig` asks for every screen file.
//!
//! A thing that goes back where it was looks the same whatever the reason, so the reason is
//! said here.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const data_json = @import("../ui/data_json.zig");
const data_source = @import("../ui/data_source.zig");
const words = @import("../ui/words.zig");
const menu_rules = @import("ui_validate_menus.zig");
const rules = @import("ui_validate_rules.zig");
const tip_rules = @import("ui_validate_tips.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Error = error{OutOfMemory};
const Draggable = components.Draggable;
const DropSlot = components.DropSlot;
const List = components.List;

/// The largest screen file that is looked through for things and slots.
const max_searched_bytes: usize = 8 << 20;

/// What the project's other screens have: a thing goes from one to another.
pub const Elsewhere = struct { things: bool = false, slots: bool = false };

pub fn check(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(Draggable)) |entity| try checkThing(judge, entity);
    for (judge.screen.entitiesWith(DropSlot)) |entity| try checkSlot(judge, entity);
}

fn checkThing(judge: *Judge, entity: Entity) Error!void {
    const thing = judge.screen.getComponent(entity, Draggable).?;
    const who = judge.nameOf(entity, "a Draggable");
    const around = judge.rowAround(entity);
    const row = judge.lists.getPtr(entity) orelse around;
    try judge.checkCondition(who, thing.getWhen(), row, null);
    try judge.checkLine(who, thing.getValue(), row);
    try checkReach(judge, who, entity, "a Draggable");
    if (around != null and !judge.screen.hasComponent(entity, List)) {
        try judge.warn("{s} is in a list's row and has a Draggable, so a drop changes no table: put the Draggable beside the List, for each of its rows", .{who});
    }
    if (thing.away == .clear) if (componentTable(judge, entity)) |items| {
        try judge.warn("{s} has \"away\": \"clear\", and its rows are {s}, which only the game changes: a row with \"on\": \"discard\", or zigame.on(\"ui_discard\"), does it", .{ who, items });
    };
    if (judge.screen.entitiesWith(DropSlot).len != 0 or (try elsewhere(judge)).slots) return;
    if (thing.away == .clear or waitsFor(judge, entity, .discard) or try judge.isSpokenOf("ui_discard")) return;
    try judge.warn("{s} can be dragged, and no screen has a DropSlot that takes anything", .{who});
}

fn checkSlot(judge: *Judge, entity: Entity) Error!void {
    const slot = judge.screen.getComponent(entity, DropSlot).?;
    const who = judge.nameOf(entity, "a DropSlot");
    const row = judge.lists.getPtr(entity) orelse judge.rowAround(entity);
    try judge.checkCondition(who, slot.getAccepts(), row, null);
    try judge.checkLine(who, slot.getMost(), row);
    try checkReach(judge, who, entity, "a DropSlot");
    if (judge.screen.entitiesWith(Draggable).len == 0 and !(try elsewhere(judge)).things) {
        try judge.warn("{s} is a place to put things, and no screen has a Draggable that can be taken", .{who});
    }
    const is_list = judge.screen.hasComponent(entity, List);
    if (!is_list) {
        if (slot.keeps_len != 0 or slot.adds_len != 0 or slot.most_len != 0 or slot.does == .move or slot.does == .copy) {
            try judge.warn("{s} is no List, so it has no row to change: does, keeps, adds and most are for the rows of a list, and here a drop is only told", .{who});
        }
    } else {
        if (slot.most_len != 0 and slot.adds_len == 0) try judge.warn("{s} has most and no adds, which is the value it counts: \"adds\": \"count\"", .{who});
        if (slot.adds_len != 0 and (slot.does == .move or slot.does == .none)) {
            try judge.warn("{s} adds up \"{s}\" and does {t}: only swap and copy add equal rows up", .{ who, slot.getAdds(), slot.does });
        }
        if (row) |known| {
            var kept = std.mem.tokenizeAny(u8, slot.getKeeps(), ", ");
            while (kept.next()) |name| try judge.checkValue(who, name, known);
            if (slot.adds_len != 0) try judge.checkValue(who, slot.getAdds(), known);
        }
        if (slot.does != .none) if (componentTable(judge, entity)) |items| {
            try judge.warn("{s} does {t} with its rows, and they are {s}, which only the game changes: \"does\": \"none\", and a script does it on ui_drop", .{ who, slot.does, items });
        };
    }
    // What is only told has to be heard.
    if (is_list and slot.does != .none) return;
    if (waitsFor(judge, entity, .drop) or try judge.isSpokenOf("ui_drop")) return;
    try judge.warn("{s} takes things and nothing comes of it: a row with \"on\": \"drop\", or in a script zigame.on(\"ui_drop\", function(event) if event.widget == \"{s}\" then ... end end)", .{ who, who });
}

/// Nobody drags anything on a screen that takes no input, or what is not there to be seen.
fn checkReach(judge: *Judge, who: []const u8, entity: Entity, what: []const u8) Error!void {
    if (!tip_rules.isPointedAt(judge)) {
        try judge.warn("{s} has {s}, and its screen takes no input (interactive is none and captures_input is off)", .{ who, what });
    }
    if (!tip_rules.isWidget(judge, entity)) try judge.warn("{s} has {s} and is no widget, so nobody can point at it", .{ who, what });
}

/// What the rows of a list on `entity` are when they are a component's: nothing else
/// writes those.
fn componentTable(judge: *const Judge, entity: Entity) ?[]const u8 {
    const list = judge.screen.getComponent(entity, List) orelse return null;
    const items = list.getItems();
    if (items.len == 0 or data_json.isFile(items) or data_source.Address.of(items) == null) return null;
    return items;
}

/// A row that waits for a drag: what it waits for can come.
pub fn checkRow(judge: *Judge, who: []const u8, entity: Entity, row: *const components.Reaction) Error!void {
    switch (row.on) {
        .drag, .discard => if (!hasIn(Draggable, judge, entity)) {
            try judge.warn("{s} waits for \"{t}\", and there is no Draggable on it or in it", .{ who, row.on });
        },
        .drop, .refuse => if (!hasIn(DropSlot, judge, entity)) {
            try judge.warn("{s} waits for \"{t}\", and there is no DropSlot on it or in it", .{ who, row.on });
        },
        else => {},
    }
}

fn hasIn(comptime Component: type, judge: *const Judge, entity: Entity) bool {
    for (judge.screen.entitiesWith(Component)) |other| if (menu_rules.isIn(judge, other, entity)) return true;
    return false;
}

/// Whether a row on `entity`, or on what it is in, runs on `kind`.
fn waitsFor(judge: *const Judge, entity: Entity, kind: components.reactions.Kind) bool {
    var all = menu_rules.Rows{ .judge = judge };
    while (all.next()) |found| if (found.row.on == kind and menu_rules.isIn(judge, entity, found.entity)) return true;
    return false;
}

/// `{drag.name}`: true when the name was one of these, said anything about or not.
pub fn checkName(judge: *Judge, who: []const u8, name: []const u8) Error!bool {
    if (!std.mem.startsWith(u8, name, words.drag_prefix)) return false;
    const asked = name[words.drag_prefix.len..];
    const others = try elsewhere(judge);
    const things = judge.screen.entitiesWith(Draggable);
    if (things.len == 0 and !others.things) {
        try judge.warn("{s} shows {{{s}}}, and no screen has a Draggable that can be taken", .{ who, name });
        return true;
    }
    if (others.things) return true;
    var known: std.StringArrayHashMapUnmanaged(void) = .empty;
    for ([_][]const u8{ "list", "value" }) |own| try known.put(judge.arena, own, {});
    for (things) |entity| {
        // A thing that is no row has a name and nothing else.
        if (!judge.screen.hasComponent(entity, List)) continue;
        const rows = judge.lists.getPtr(entity) orelse return true;
        const names = rows.names orelse return true;
        for (names.keys()) |value| try known.put(judge.arena, value, {});
    }
    if (known.contains(asked)) return true;
    var text: std.ArrayList(u8) = .empty;
    const names = known.keys();
    for (names[0..@min(names.len, 12)], 0..) |candidate, index| try text.print(judge.arena, "{s}{s}", .{ if (index == 0) "" else ", ", candidate });
    try judge.warn("{s} shows {{{s}}}, and nothing that can be dragged has a \"{s}\" (there are: {s}{s})", .{ who, name, asked, text.items, if (names.len > 12) ", ..." else "" });
    return true;
}

/// Whether another screen has something to take or a place to put it, by its file's words.
fn elsewhere(judge: *Judge) Error!Elsewhere {
    if (judge.elsewhere) |found| return found;
    var out = Elsewhere{};
    const files = try @import("scene_files.zig").listFiles(judge.arena, judge.project, "ui", ".json");
    for (files) |file| {
        if (std.mem.eql(u8, file, judge.path)) continue;
        const bytes = judge.project.readFile(judge.arena, file, max_searched_bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        if (std.mem.indexOf(u8, bytes, "\"Draggable\"") != null) out.things = true;
        if (std.mem.indexOf(u8, bytes, "\"DropSlot\"") != null) out.slots = true;
    }
    judge.elsewhere = out;
    return out;
}

test {
    _ = @import("ui_validate_drags_tests.zig");
}
