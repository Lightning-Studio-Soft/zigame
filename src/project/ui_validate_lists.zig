//! **What a list gets wrong by who chooses in it, and by where it stands** (docs/UI.md ->
//! "Lists, grids and tables", "A list in a row"): `ui_validate_rules.zig` asks for every one.
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const layout = @import("../ui/layout.zig");
const list_layout = @import("../ui/list_layout.zig");
const rules = @import("ui_validate_rules.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const List = components.List;
const Error = error{OutOfMemory};

pub fn check(judge: *Judge, entity: Entity, who: []const u8, list: *const List) Error!void {
    const around = list_layout.listAround(judge.screen, entity) orelse return checkChosen(judge, who, list);
    const outer = judge.nameOf(around, "a List");
    if (list_layout.listAround(judge.screen, around) != null) {
        return judge.warn("{s} is in a row of {s}, which is in a list's row itself, so none of its rows is drawn: one list in a row is as deep as it goes", .{ who, outer });
    }
    const pressed = pressedIn(judge, entity, 0) orelse return;
    try judge.warn("{s} can never be pressed, chosen or dragged: {s} is a list in a row of {s}, which is only looked at. Put it in the row itself, beside that list (or \"enabled\": false on one that only shows something)", .{ judge.nameOf(pressed, "a widget"), who, outer });
}

/// A row on `select` in a list where nobody chooses one, which is what a list is unless it
/// says otherwise.
fn checkChosen(judge: *Judge, who: []const u8, list: *const List) Error!void {
    if (list.select != .none) return;
    for (list.reactions[0..@min(list.reaction_count, list.reactions.len)]) |*row| {
        if (row.on != .select) continue;
        return judge.warn("{s} does something on select, and nobody can choose a row of it: \"select\": \"one\", or \"on\": \"activate\" for what a press does at once", .{who});
    }
}

/// The first thing in a list, or the list itself, that somebody would press, choose or drag.
fn pressedIn(judge: *const Judge, entity: Entity, depth: usize) ?Entity {
    if (depth >= layout.max_depth) return null;
    const world = judge.screen;
    if (world.getComponent(entity, List)) |list| if (list.takesPress()) return entity;
    inline for (.{ components.Button, components.Slider, components.Toggle, components.Dropdown, components.TextField }) |Widget| {
        if (world.getComponent(entity, Widget)) |widget| if (widget.enabled) return entity;
    }
    inline for (.{ components.Tabs, components.Draggable, components.DropSlot, components.ContextMenu }) |Widget| {
        if (world.hasComponent(entity, Widget)) return entity;
    }
    if (world.getComponent(entity, components.ModelView)) |view| if (view.turnable) return entity;
    for (world.getChildren(entity) orelse &.{}) |child| if (pressedIn(judge, child, depth + 1)) |found| return found;
    return null;
}

test {
    _ = @import("ui_validate_lists_tests.zig");
}
