//! **What a movement gets wrong** (docs/UI.md -> "Movement"): one that nothing begins, one
//! that nobody can see, and a number that has nowhere to run. `ui_validate_rules.zig` asks
//! for every screen file.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const motion_mod = @import("../components/motion.zig");
const layout = @import("../ui/layout.zig");
const stack = @import("../ui/stack.zig");
const rules = @import("ui_validate_rules.zig");
const tip_rules = @import("ui_validate_tips.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Error = error{OutOfMemory};
const Motion = components.Motion;
const Move = motion_mod.Move;

pub fn check(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(Motion)) |entity| {
        const who = judge.nameOf(entity, "a Motion");
        const kind = layout.kindOf(judge.screen, entity) orelse {
            try judge.warn("{s} has a Motion and is no widget, so there is nothing to move: put it beside the Panel, Text or Button that moves", .{who});
            continue;
        };
        const motion = judge.screen.getComponent(entity, Motion).?;
        if (motion.move_count == 0) try judge.warn("{s} has a Motion with no \"moves\", so it stands still", .{who});
        for (motion.getMoves()) |*move| try checkMove(judge, who, entity, kind, move);
    }
}

fn checkMove(judge: *Judge, who: []const u8, entity: Entity, kind: layout.Kind, move: *const Move) Error!void {
    const row = judge.rowAround(entity);
    if (move.when_len != 0) try judge.checkCondition(who, move.getWhen(), row, null);
    try judge.checkLine(who, move.getOf(), row);
    try checkBeginning(judge, who, entity, kind, move);
    try checkAmount(judge, who, move);
    if (move.kind == .count) return checkCount(judge, who, entity, kind, move);
    if (move.seconds <= 0 and !move.on.isHeld()) {
        try judge.warn("{s} has a {t} that takes 0 seconds, so nobody sees it: \"seconds\": 0.25", .{ who, move.kind });
    }
    if (move.each > 0 and kind != .panel and kind != .list and kind != .screen) {
        try judge.warn("{s} moves what is in it (\"each\"), and there is nothing in a {s}: \"each\" is for a List or a Panel", .{ who, kind.componentName() });
    }
}

/// Whether what it waits for can ever be.
fn checkBeginning(judge: *Judge, who: []const u8, entity: Entity, kind: layout.Kind, move: *const Move) Error!void {
    const in_row = judge.rowAround(entity) != null;
    switch (move.on) {
        .show, .always, .call => {},
        .hide => if (in_row) try judge.warn("{s} has an \"on\": \"hide\" and is in a list's row, and a row is gone at once: put it on the List, for when that goes", .{who}),
        .change, .rise, .fall => {
            if (move.of_len != 0) {
                if (std.mem.indexOfScalar(u8, move.getOf(), '{') == null) {
                    try judge.warn("{s} watches \"{s}\", which never changes: a name goes in braces, \"of\": \"{{{s}}}\"", .{ who, move.getOf(), move.getOf() });
                }
            } else if (!showsSomething(kind, in_row)) {
                try judge.warn("{s} moves on \"{t}\", and a {s} shows nothing that changes: say what to watch, like \"of\": \"{{health}}\"", .{ who, move.on, kind.componentName() });
            }
        },
        .hover => if (!tip_rules.isPointedAt(judge)) try judge.warn("{s} moves on \"hover\", and its screen takes no input, so nothing on it is pointed at", .{who}),
        .focus, .press => if (!in_row and !takesHands(judge, entity)) {
            try judge.warn("{s} moves on \"{t}\", and a {s} is never {s}: put it on the Button itself", .{ who, move.on, kind.componentName(), if (move.on == .focus) "come to with the keys" else "pressed" });
        },
    }
}

/// Whether a widget shows something of its own that can be another than it was.
fn showsSomething(kind: layout.Kind, in_row: bool) bool {
    return switch (kind) {
        .text, .button, .image, .model, .bar, .slider, .toggle, .tabs, .dropdown => true,
        // In a list it stands for its row.
        .panel => in_row,
        else => false,
    };
}

fn takesHands(judge: *const Judge, entity: Entity) bool {
    const world = judge.screen;
    if (stack.takesFocus(world, entity)) return true;
    inline for (.{ components.Tooltip, components.ContextMenu, components.Draggable, components.DropSlot }) |Beside| {
        if (world.hasComponent(entity, Beside)) return true;
    }
    return false;
}

/// How far it goes is `amount` for some and `by` for others.
fn checkAmount(judge: *Judge, who: []const u8, move: *const Move) Error!void {
    const goes_by = move.kind == .slide or move.kind == .shake;
    if (goes_by and move.amount >= 0) {
        try judge.warn("{s} has a {t} with an \"amount\", and how far it goes is \"by\": [right, down], in pixels", .{ who, move.kind });
    }
    if (!goes_by and (move.by[0] != 0 or move.by[1] != 0)) {
        try judge.warn("{s} has a {t} with a \"by\", which is for slide and shake: how much is \"amount\"", .{ who, move.kind });
    }
}

fn checkCount(judge: *Judge, who: []const u8, entity: Entity, kind: layout.Kind, move: *const Move) Error!void {
    switch (move.on) {
        .show, .change, .rise, .fall => {},
        else => try judge.warn("{s} counts on \"{t}\", and a number runs when it is shown and when it changes: \"on\": \"change\"", .{ who, move.on }),
    }
    if (move.each > 0) try judge.warn("{s} counts with \"each\", and the numbers of what is in it are not its own: put a Motion on each Text that counts", .{who});
    const line = switch (kind) {
        .text => judge.screen.getComponent(entity, components.Text).?.getTemplate(),
        .button => judge.screen.getComponent(entity, components.Button).?.getLabel(),
        .bar => return,
        else => return judge.warn("{s} counts, and a {s} has no number that runs: that is for a Text, a Button or a Bar", .{ who, kind.componentName() }),
    };
    // What a line of strings.json says is looked up when it is shown.
    if (std.mem.indexOfAny(u8, line, "{@") == null) {
        try judge.warn("{s} counts, and there is no number in \"{s}\": the name of one goes in braces, like {{gold}}", .{ who, line });
    }
}

test {
    _ = @import("ui_validate_motions_tests.zig");
}
