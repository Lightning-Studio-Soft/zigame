//! **What a menu and a question get wrong** (docs/UI.md -> "Menus and questions"): a line
//! that says nothing or that nothing waits for, and an answer nobody hears.
//! `ui_validate_rules.zig` asks for every screen file.
//!
//! A menu opens and closes whether or not anything comes of it, so a word that is spelt
//! in two ways is only seen when a player asks why nothing was sold.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const event_bus = @import("../components/event_bus.zig");
const field_access = @import("../ecs/field_access.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const words = @import("../ui/words.zig");
const rules = @import("ui_validate_rules.zig");
const tip_rules = @import("ui_validate_tips.zig");
const value_rules = @import("ui_validate_values.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Error = error{OutOfMemory};
const ContextMenu = components.ContextMenu;
const Reaction = components.Reaction;

/// The most parents a widget has.
const max_depth: usize = 64;

pub fn check(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(ContextMenu)) |entity| try checkMenu(judge, entity);
    // The game's own dialog for a question (`ops/question_ops.zig`).
    if (!std.mem.eql(u8, judge.screenName(), "ask")) return;
    for ([_][]const u8{ "Yes", "No" }) |name| {
        if (!hasButton(judge, name)) try judge.warn("this is the dialog the game asks its questions with, and it has no Button called {s}, so nobody can answer that (it shows {{ask.question}}, {{ask.title}}, {{ask.yes}} and {{ask.no}})", .{name});
    }
}

fn hasButton(judge: *const Judge, name: []const u8) bool {
    for (judge.screen.entitiesWith(components.Button)) |entity| {
        if (std.mem.eql(u8, judge.screen.getName(entity) orelse continue, name)) return true;
    }
    return false;
}

fn checkMenu(judge: *Judge, entity: Entity) Error!void {
    const menu = judge.screen.getComponent(entity, ContextMenu).?;
    const who = judge.nameOf(entity, "a ContextMenu");
    // On a list it is of each of its rows.
    const about = tip_rules.About{ .row = judge.lists.getPtr(entity) orelse judge.rowAround(entity) };
    const outer = judge.about;
    judge.about = &about;
    defer judge.about = outer;

    if (menu.option_count == 0) try judge.warn("{s} has a ContextMenu with no options, so nothing opens: {{\"label\": \"Sell\", \"value\": \"sell\"}} is one", .{who});
    try value_rules.checkStyle(judge, who, menu.getStyle(), &.{ "option", "title" }, entity);
    try judge.checkLine(who, menu.getTitle(), about.row);
    for (menu.getOptions(), 1..) |*option, place| {
        const label = option.getLabel();
        if (label.len == 0 and option.icon_len == 0) try judge.warn("{s}: line {d} of its menu says nothing: label is what it says", .{ who, place });
        try judge.checkLine(who, label, about.row);
        if (option.value_len != 0) {
            try judge.checkLine(who, option.getValue(), about.row);
        } else if (words.hasValues(label) or std.mem.startsWith(u8, label, "@")) {
            try judge.warn("{s}: \"{s}\" is called by its words when it is taken, and those change: give the line a value", .{ who, label });
        }
        if (option.getValue().len > event_bus.max_name_len and !words.hasValues(option.getValue())) {
            try judge.warn("{s}: \"{s}\" is more than the {d} letters a row's event holds, so only zigame.on(\"ui_menu\") can tell it from others", .{ who, option.getValue(), event_bus.max_name_len });
        }
        try judge.checkCondition(who, option.getWhen(), about.row, null);
        if (option.when_len == 0 and option.effect != .show) {
            try judge.warn("{s}: \"{s}\" has effect {t} and no when, which is what it goes by", .{ who, label, option.effect });
        }
        const icon = option.getIcon();
        if (words.hasValues(icon)) {
            try judge.checkEach(who, .picture, icon, entity);
        } else if (icon.len != 0 and !judge.project.exists(icon)) {
            try judge.fail("{s} shows \"{s}\", which is not in the project", .{ who, icon });
        }
    }
    if (!tip_rules.isPointedAt(judge)) {
        try judge.warn("{s} has a ContextMenu that never opens: its screen takes no input (interactive is none and captures_input is off)", .{who});
    }
    if (!tip_rules.isWidget(judge, entity)) try judge.warn("{s} has a ContextMenu and is no widget, so nobody can point at it", .{who});
}

/// A row about a menu or a question: what it waits for can come, and what it asks is
/// heard.
pub fn checkRow(judge: *Judge, who: []const u8, entity: Entity, row: *const Reaction) Error!void {
    const event = row.getEvent();
    switch (row.on) {
        .menu => if (!hasLine(judge, entity, event)) {
            if (event.len == 0) return judge.warn("{s} waits for a menu, and there is no ContextMenu on it or in it", .{who});
            try judge.warn("{s} waits for \"{s}\" of a menu, and no ContextMenu on it or in it has a line of that value", .{ who, event });
        },
        .yes, .no => if (!isAsked(judge, entity, event)) {
            if (event.len == 0) return judge.warn("{s} waits for an answer, and nothing on it or in it asks (\"do\": \"ask\")", .{who});
            try judge.warn("{s} waits for the answer to \"{s}\", and nothing on it or in it asks that: an ask row's target is what the question is called", .{ who, event });
        },
        else => {},
    }
    if (row.do != .ask or isAnswerHeard(judge, entity, row.getTarget())) return;
    for ([_]event_bus.Kind{ .yes, .no }) |answer| if (try judge.isSpokenOf(answer.screenEventName().?)) return;
    const name = if (row.target_len == 0) "leave" else row.getTarget();
    try judge.warn("{s} asks \"{s}\", and nothing hears the answer: a row beside it with \"on\": \"yes\"{s}{s}{s}, or in a script zigame.on(\"ui_yes\", function(event) if event.value == \"{s}\" then ... end end)", .{
        who,                                                                                       row.getValue(),
        if (row.target_len == 0) " (and a target to call the question by)" else ", \"event\": \"", row.getTarget(),
        if (row.target_len == 0) "" else "\"",                                                     name,
    });
}

/// Whether a menu on `entity` or in it has a line of that value; empty is any line.
fn hasLine(judge: *const Judge, entity: Entity, value: []const u8) bool {
    for (judge.screen.entitiesWith(ContextMenu)) |other| {
        if (!isIn(judge, other, entity)) continue;
        if (value.len == 0) return true;
        for (judge.screen.getComponent(other, ContextMenu).?.getOptions()) |*option| {
            const given = option.getValue();
            // What it is called may be known when the game runs.
            if (words.hasValues(given) or std.mem.eql(u8, clipped(given), value)) return true;
        }
    }
    return false;
}

fn clipped(name: []const u8) []const u8 {
    return name[0..@min(name.len, event_bus.max_name_len)];
}

pub fn isIn(judge: *const Judge, entity: Entity, outer: Entity) bool {
    var at = entity;
    for (0..max_depth) |_| {
        if (at == outer) return true;
        at = judge.screen.getParent(at) orelse return false;
    }
    return false;
}

/// Whether a row on `entity` or in it asks a question of that name; empty is any.
fn isAsked(judge: *const Judge, entity: Entity, name: []const u8) bool {
    var rows = Rows{ .judge = judge };
    while (rows.next()) |found| {
        if (found.row.do != .ask or !isIn(judge, found.entity, entity)) continue;
        const called = found.row.getTarget();
        if (name.len == 0 or words.hasValues(called) or std.mem.eql(u8, clipped(called), name)) return true;
    }
    return false;
}

/// Whether a row on `entity` or on what it is in waits for the answer to `name`.
fn isAnswerHeard(judge: *const Judge, entity: Entity, name: []const u8) bool {
    var rows = Rows{ .judge = judge };
    while (rows.next()) |found| {
        if ((found.row.on != .yes and found.row.on != .no) or !isIn(judge, entity, found.entity)) continue;
        const waits_for = found.row.getEvent();
        if (waits_for.len == 0 or words.hasValues(name) or std.mem.eql(u8, clipped(name), waits_for)) return true;
    }
    return false;
}

/// Every reaction row of the screen, whichever component carries it.
pub const Rows = struct {
    judge: *const Judge,
    meta: usize = 0,
    entity: usize = 0,
    row: usize = 0,

    const Found = struct { entity: Entity, row: Reaction };

    pub fn next(self: *Rows) ?Found {
        const metas = self.judge.registry.allMetas();
        while (self.meta < metas.len) {
            const meta: *const component_meta.ComponentMeta = &metas[self.meta];
            if (self.nextOf(meta)) |found| return found;
            self.meta += 1;
            self.entity = 0;
            self.row = 0;
        }
        return null;
    }

    fn nextOf(self: *Rows, meta: *const component_meta.ComponentMeta) ?Found {
        const table = meta.rowTable(components.reactions.table_name) orelse return null;
        if (table.stride != @sizeOf(Reaction)) return null;
        const store = self.judge.screen.getStore(meta.type_id) orelse return null;
        const entities = store.entities();
        while (self.entity < entities.len) {
            const entity = entities[self.entity];
            if (self.judge.screen.getComponentByMeta(entity, meta)) |ptr| if (self.row < field_access.rowCount(ptr, table)) {
                var found = Found{ .entity = entity, .row = .{} };
                @memcpy(std.mem.asBytes(&found.row), field_access.rowPtr(ptr, table, self.row)[0..@sizeOf(Reaction)]);
                self.row += 1;
                return found;
            };
            self.entity += 1;
            self.row = 0;
        }
        return null;
    }
};

test {
    _ = @import("ui_validate_menus_tests.zig");
}
