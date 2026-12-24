//! **Whose tooltip is up, and when** (docs/UI.md -> "Tooltips"): the widget the pointer
//! is on, or the one with the focus, whichever of them moved last. It comes after its
//! wait, and at once when another one has just gone; pinned it stays, and what is in it
//! can be pressed.
const std = @import("std");
const components = @import("../components/mod.zig");
const interact = @import("interact.zig");
const layout = @import("layout.zig");
const tips_mod = @import("tips.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");
const World = @import("../ecs/world.zig").World;

const Node = layout.Node;
const Spot = view_mod.Spot;
const About = tips_mod.About;
const Tooltip = components.Tooltip;

/// The longest one waits, in seconds.
const max_delay: f32 = 60;

pub const Watch = struct {
    view: *view_mod.View,
    world: *const World,
    nodes: []const Node,
    input: *const interact.Input,
    /// Where the focus is among the nodes.
    focus: ?usize,

    /// One frame. Where the focus goes because of it; null leaves it where it is.
    pub fn step(self: *const Watch) error{OutOfMemory}!?Spot {
        const tips = &self.view.tips;
        const input = self.input;
        self.sweep();
        if (input.pointer_moved or input.click) tips.by = .pointer;
        if (hasWalked(input)) tips.by = .keys;
        var about: ?About = switch (tips.by) {
            .nobody => null,
            .pointer => self.pointedAt(),
            .keys => self.focused(),
        };
        // Whoever drags something has seen it.
        switch (self.view.hold.kind) {
            .none, .press => {},
            else => about = null,
        }
        if (try tips.follow(self.view.allocator, about, self.asked(about))) self.view.touch();
        if (input.pin_click) try self.pinPointed();
        return if (input.pin) self.pinFocused() else null;
    }

    fn asked(self: *const Watch, about: ?About) tips_mod.Tips.Asked {
        const found = about orelse return .{ .wait = 0 };
        const tooltip = self.world.getComponent(found.spot.entity, Tooltip) orelse return .{ .wait = 0 };
        const seconds = std.math.clamp(if (std.math.isNan(tooltip.delay)) 0 else tooltip.delay, 0, max_delay);
        return .{ .wait = @intFromFloat(@round(seconds * 60)), .at = self.place(), .moves = tooltip.side == .pointer };
    }

    /// Where the pointer is, for what is of the pointer, in pixels at 1080p.
    fn place(self: *const Watch) ?[2]f32 {
        if (self.view.tips.by != .pointer) return null;
        const at = self.input.pointer orelse return null;
        return .{ at[0] / self.input.scale, at[1] / self.input.scale };
    }

    /// Those whose row has gone go too.
    fn sweep(self: *const Watch) void {
        const tips = &self.view.tips;
        var index = tips.pinned.items.len;
        while (index > 0) {
            index -= 1;
            if (!tips.pinned.items[index].is_empty) continue;
            tips.unpin(self.view.allocator, index);
            self.view.touch();
        }
    }

    // ─── Whose ───────────────────────────────────────────────────────────────

    /// What is asked about by where the pointer is: the topmost thing there that says
    /// something of itself. A box says nothing of what is behind it.
    fn pointedAt(self: *const Watch) ?About {
        const at = self.input.pointer orelse return null;
        var index = self.nodes.len;
        while (index > 0) {
            index -= 1;
            const node = &self.nodes[index];
            if (node.is_ghost or node.kind == .screen or !node.isUnder(at[0], at[1])) continue;
            if (self.aboutOf(index)) |about| return about;
            if (interact.isBox(node)) return null;
        }
        return null;
    }

    /// The same of what has the focus; for a row that says nothing itself, the first
    /// thing in it that does.
    fn focused(self: *const Watch) ?About {
        if (!self.input.walks) return null;
        const start = self.focus orelse return null;
        if (self.aboutOf(start)) |about| return about;
        for (self.nodes[start + 1 ..], start + 1..) |*node, index| {
            if (node.depth <= self.nodes[start].depth) return null;
            if (self.aboutOf(index)) |about| return about;
        }
        return null;
    }

    /// The nearest `Tooltip` of a node and of what it is in.
    fn aboutOf(self: *const Watch, start: usize) ?About {
        var around: ?usize = start;
        while (around) |index| : (around = self.nodes[index].parent) {
            const node = &self.nodes[index];
            // In a tooltip's own box only the links say more.
            if (node.part == .tip or (node.part == .words and node.over)) return null;
            if (!self.world.isAlive(node.entity) or !self.world.hasComponent(node.entity, Tooltip)) continue;
            // A scroll bar, the titles of a table, a list with nothing in it.
            if (node.row >= view_mod.first_piece or (node.kind == .list and node.row == 0)) return null;
            const is_of_links = self.asksForLink(self.world.getComponent(node.entity, Tooltip).?);
            if (node.part == .link and is_of_links)
                return .{ .spot = .{ .entity = node.entity, .row = node.row, .piece = node.piece }, .link = node.leads_to };
            // Then the words round the links say nothing, and in a tooltip's own box
            // only links ever do.
            if (is_of_links or (node.over and node.kind == .part and node.part != .row)) return null;
            return .{ .spot = .{ .entity = node.entity, .row = node.row } };
        }
        return null;
    }

    /// Whether a `Tooltip` is of the links of its words, one by one, and not of all of
    /// them: something in it says `{link}`.
    fn asksForLink(self: *const Watch, tooltip: *const Tooltip) bool {
        for ([_][]const u8{ tooltip.getText(), tooltip.getWhere(), tooltip.getCompareWhere() }) |line| {
            if (saysLink(line)) return true;
        }
        if (tooltip.template_len == 0) return false;
        const template = tips_mod.panelNamed(self.world, tooltip.getTemplate()) orelse return false;
        return self.isLinkIn(template, 0);
    }

    fn isLinkIn(self: *const Watch, entity: layout.Entity, depth: usize) bool {
        if (depth >= layout.max_depth) return false;
        var found = false;
        view_mod.forEachLine(self.world, entity, &found, struct {
            fn call(out: *bool, line: []const u8) void {
                if (saysLink(line)) out.* = true;
            }
        }.call);
        if (found) return true;
        for (self.world.getChildren(entity) orelse return false) |child| if (self.isLinkIn(child, depth + 1)) return true;
        return false;
    }

    // ─── Pinning ─────────────────────────────────────────────────────────────

    /// A press on something that only says something of itself: at once, then pinned,
    /// then not any more.
    pub fn explain(self: *const Watch, index: usize) error{OutOfMemory}!void {
        const tips = &self.view.tips;
        if (!self.input.click) tips.by = .keys;
        const about = self.aboutOf(index) orelse return;
        const is_up = if (tips.live) |*live| tips.is_up and live.isAbout(about) else false;
        if (is_up or tips.pinnedAbout(about) != null) return self.pin(about);
        try tips.show(self.view.allocator, about, self.place());
        self.view.touch();
    }

    /// It stays; the one that has stayed goes.
    fn pin(self: *const Watch, about: About) error{OutOfMemory}!void {
        const tips = &self.view.tips;
        if (tips.pinnedAbout(about)) |index| {
            tips.unpin(self.view.allocator, index);
        } else {
            const tooltip = self.world.getComponent(about.spot.entity, Tooltip) orelse return;
            if (!tooltip.pin) return;
            try tips.show(self.view.allocator, about, self.place());
            _ = try tips.pin(self.view.allocator);
        }
        self.view.touch();
    }

    /// The pointer's middle button: on a widget or a link it pins, anywhere else on a
    /// pinned one it takes that down.
    fn pinPointed(self: *const Watch) error{OutOfMemory}!void {
        if (self.pointedAt()) |about| return self.pin(about);
        const at = self.input.pointer orelse return;
        const tips = &self.view.tips;
        var index = self.nodes.len;
        while (index > 0) {
            index -= 1;
            const node = &self.nodes[index];
            if (!node.over) return;
            if (node.is_ghost or !node.isUnder(at[0], at[1])) continue;
            tips.unpin(self.view.allocator, tips.pinnedWith(node.row) orelse continue);
            return self.view.touch();
        }
    }

    /// The same with the keys or a pad, which also go into a pinned one that has
    /// something to press, and out of it again.
    fn pinFocused(self: *const Watch) error{OutOfMemory}!?Spot {
        const tips = &self.view.tips;
        if (tips.is_up) {
            const live = &tips.live.?;
            try self.pin(.{ .spot = live.spot, .link = live.link });
            return null;
        }
        if (self.focus) |index| if (tips.pinnedWith(self.nodes[index].row)) |held| return tips.pinned.items[held].spot;
        const about = self.focused() orelse return null;
        if (tips.pinnedAbout(about)) |held| if (self.firstIn(held)) |spot| return spot;
        try self.pin(about);
        return null;
    }

    /// The first thing in a pinned one that can have the focus.
    fn firstIn(self: *const Watch, held: usize) ?Spot {
        for (self.nodes) |*node| {
            if (!node.over or !node.focusable) continue;
            if (self.view.tips.pinnedWith(node.row) != held) continue;
            return .{ .entity = node.entity, .row = node.row, .piece = node.piece };
        }
        return null;
    }
};

fn saysLink(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "{" ++ words.link_name) != null;
}

fn hasWalked(input: *const interact.Input) bool {
    return input.up or input.down or input.left or input.right or input.page != 0 or input.edge != 0 or input.tab != 0;
}

test {
    _ = @import("tip_input_tests.zig");
}
