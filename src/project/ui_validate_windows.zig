//! **What a player's window gets wrong** (docs/UI.md -> "Windows a player arranges"): one
//! with nothing to take it by, one that something else puts in its place, and one whose
//! place cannot be kept. `ui_validate_rules.zig` asks for every screen file.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const bindings = @import("../ui/bindings.zig");
const strings_mod = @import("../ui/strings.zig");
const menu_rules = @import("ui_validate_menus.zig");
const rules = @import("ui_validate_rules.zig");
const tip_rules = @import("ui_validate_tips.zig");
const value_rules = @import("ui_validate_values.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Error = error{OutOfMemory};
const Window = components.Window;

pub fn check(judge: *Judge) Error!void {
    const all = judge.screen.entitiesWith(Window);
    for (all) |entity| try checkWindow(judge, entity);
    // A place is kept by the names of the screen and of the window.
    for (all, 0..) |entity, index| {
        const name = judge.screen.getName(entity) orelse continue;
        for (all[0..index]) |other| {
            if (!std.mem.eql(u8, judge.screen.getName(other) orelse "", name)) continue;
            if (keeps(judge, entity) and keeps(judge, other)) try judge.warn("two Windows are called {s}, so where the player put one of them is forgotten: give each a name of its own", .{name});
            break;
        }
    }
}

fn keeps(judge: *const Judge, entity: Entity) bool {
    return judge.screen.getComponent(entity, Window).?.keeps;
}

fn checkWindow(judge: *Judge, entity: Entity) Error!void {
    const window = judge.screen.getComponent(entity, Window).?;
    const who = judge.nameOf(entity, "a Window");
    if (!judge.screen.hasComponent(entity, components.Panel)) {
        return judge.warn("{s} has a Window and no Panel, and the Panel is the box it moves: put both on one entity", .{who});
    }
    try checkWords(judge, who, window, entity);
    try checkPlace(judge, who, window, entity);
    try checkSizes(judge, who, window);
}

fn checkWords(judge: *Judge, who: []const u8, window: *const Window, entity: Entity) Error!void {
    const title = window.getTitle();
    if (strings_mod.keyOf(title)) |key| if (judge.strings) |table| if (table.lookup(key) == null) {
        try judge.fail("{s} shows \"{s}\", and {s} has no \"{s}\"", .{ who, title, strings_mod.file_name, key });
    };
    try judge.checkLine(who, title, judge.rowAround(entity));
    if (!std.mem.eql(u8, window.getStyle(), "window")) try value_rules.checkStyle(judge, who, window.getStyle(), &.{ "title", "button", "grip" }, entity);
    const handle = window.getHandle();
    if (handle.len != 0) {
        const found = bindings.findByName(judge.screen, handle);
        if (found == null or !menu_rules.isIn(judge, found.?, entity)) {
            try judge.warn("{s} is moved by \"{s}\", and nothing in it is called that", .{ who, handle });
        }
    }
    if (title.len != 0) return;
    if (window.moves and handle.len == 0) {
        try judge.warn("{s} moves and has nothing to take it by: a \"title\", or the name of a widget in it as its \"handle\"", .{who});
    } else if (window.moves or window.resizes) {
        try judge.warn("{s} has no \"title\", so nobody can move it with keys or a pad: its bar is where the focus takes it", .{who});
    }
    if (window.locks) try judge.warn("{s} has a lock and no \"title\", and the lock is a button in the title's bar", .{who});
}

fn checkPlace(judge: *Judge, who: []const u8, window: *const Window, entity: Entity) Error!void {
    if (!tip_rules.isPointedAt(judge)) {
        try judge.warn("{s} has a Window, and its screen takes no input, so nobody can move it: \"interactive\": \"focus\" with captures_input and pauses_world off is a window over the running game", .{who});
    }
    const box = judge.screen.getComponent(entity, components.Panel).?;
    if ((box.width_mode == .fill or (box.width_mode == .percent and box.size[0] >= 100)) and (box.height_mode == .fill or (box.height_mode == .percent and box.size[1] >= 100))) {
        try judge.warn("{s} is a Window as big as the whole screen, so there is nowhere to move it: give its Panel a \"size\" in pixels (\"width_mode\": \"pixels\", \"height_mode\": \"pixels\")", .{who});
    }
    if (judge.rowAround(entity) != null) {
        return judge.warn("{s} has a Window and is in a list's row, which stays where the list has it: put the Window on a Panel around the list", .{who});
    }
    if (judge.screen.getParent(entity)) |around| {
        const panel = judge.screen.getComponent(around, components.Panel);
        if (panel != null and panel.?.layout != .absolute) {
            try judge.warn("{s} has a Window and stands in {s}, a {t} that keeps its room when it is moved away: put it straight under the screen", .{ who, judge.nameOf(around, "another Panel"), panel.?.layout });
        }
    }
    if (!window.keeps) return;
    if (judge.screen.getName(entity) == null) {
        try judge.warn("a Window has no name, and where the player put it is kept by its name: give its entity one, or turn \"keeps\" off", .{});
    }
}

fn checkSizes(judge: *Judge, who: []const u8, window: *const Window) Error!void {
    const leasts: [4]f32 = window.min_size;
    const mosts: [4]f32 = window.max_size;
    for ([_][]const u8{ "wide", "tall" }, leasts[0..2], mosts[0..2]) |way, least, most| {
        if (most > 0 and least > most) try judge.warn("{s} is at least {d} and at most {d} pixels {s}: min_size is the smaller one", .{ who, least, most, way });
    }
    if (!window.resizes and (window.max_size[0] > 0 or window.max_size[1] > 0)) {
        try judge.warn("{s} has a max_size and \"resizes\" is off, so its Panel's own size is what it has", .{who});
    }
}

test {
    _ = @import("ui_validate_windows_tests.zig");
}
