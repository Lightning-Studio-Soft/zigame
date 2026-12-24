//! **The game host's UI dump, and the lint over it** (docs/TESTING.md → "The UI
//! dump and lint", docs/UI.md → "Measuring a screen").
//!
//! The editor's own layout has been measured rather than photographed since
//! Phase 7.5, and a game's screens are measured the same way and by the same
//! rules: `src/editor/ui_lint.zig` is **pure** — a flat list of rectangles in,
//! findings out, no dvui and no GPU anywhere in it — so a laid-out screen turns
//! into the same `Frame` the editor's dvui capture produces and the rules do
//! not know the difference.
//!
//! ⚠ **The import points the wrong way**, and it is deliberate. `ui_lint.zig`
//! lives under `src/editor/` because the editor is where it was written; it
//! imports nothing but `std`, so a core-tier caller may use it, and duplicating
//! ten geometry rules to respect a folder name would be the worse mistake. If
//! the file ever moves to a neutral tier, this is the one import to re-point.
//!
//! **Which rules run.** Four of the ten say something true about a game's
//! screen; the rest are about the editor's property grid and its design system:
//!
//! | rule | why it is here |
//! | --- | --- |
//! | `contained` | a widget outside its panel is off the screen |
//! | `overlap` | two widgets of a row or column sharing pixels is the bug three window sizes exist to catch |
//! | `clipped` | a line that does not fit its box (needs a measurer — below) |
//! | `hit_target` | a button under 24 px is unpressable on a touchscreen and hard anywhere |
//!
//! `centred`, `column`, `row_centre` and `grid` are about the editor's own
//! grid; `elided` needs dvui's `min_sizes`, which a laid-out screen has no
//! equivalent of; `snapped` is answered by construction — `layout.Rect.snapped`
//! rounds every edge before it leaves the layout pass.
//!
//! **Text is measured by whoever laid the screen out** (`layout.Measure`): the
//! dvui host hands in its real font, and a headless caller hands in
//! `layout.syntheticMeasure()`, a fixed advance per byte. That is not a font
//! and does not pretend to be — it is deterministic, which is what a test
//! needs, and it answers "this line cannot fit its box" honestly. Words the
//! layout put in lines itself (a list's rows, a box as big as its text) went by
//! the font they are drawn with, and are judged by that.
//!
//! **What scrolls** may hold more than fits it that way, and no other way. A
//! list's rows come from one template: what is wrong in many of them is one
//! finding, for the row where it is worst.
const std = @import("std");
const button_run = @import("button_run.zig");
const ui_common = @import("../components/ui_common.zig");
const layout_mod = @import("layout.zig");
const value_layout = @import("value_layout.zig");
const ui_lint = @import("../editor/ui_lint.zig");

pub const Node = layout_mod.Node;
pub const Frame = ui_lint.Frame;
pub const Finding = ui_lint.Finding;
pub const Findings = ui_lint.Findings;
pub const Rule = ui_lint.Rule;

/// The rules that mean something for a game's screen (see the header).
pub const rules = [_]Rule{ .contained, .overlap, .clipped, .hit_target };

/// The other six, as `lint` wants them.
pub const skipped = blk: {
    var out: [ui_lint.rule_count - rules.len]Rule = undefined;
    var index: usize = 0;
    for (std.enums.values(Rule)) |rule| {
        var wanted = false;
        for (rules) |kept| {
            if (kept == rule) wanted = true;
        }
        if (wanted) continue;
        out[index] = rule;
        index += 1;
    }
    break :blk out;
};

/// Turn a laid-out screen into the frame the rules read. Every string is
/// borrowed from the nodes (and so from the screen's world), so the frame is
/// valid exactly as long as they are.
///
/// The mapping, which is what makes a finding readable:
///
/// - `tag` is the ENTITY's name, so `Finding.widget` says `QuitButton`;
/// - `name` is the COMPONENT's, so `hit_target` recognises a `Button`;
/// - `src_file` is the screen's file and `src_fn` the entity's name, so a
///   finding points at `ui/title.json` rather than at a Zig line.
pub fn frameFrom(
    allocator: std.mem.Allocator,
    nodes: []const Node,
    screen_file: []const u8,
) std.mem.Allocator.Error![]ui_lint.Widget {
    const widgets = try allocator.alloc(ui_lint.Widget, nodes.len);
    for (nodes, 0..) |*node, index| {
        const rect = ui_lint.Rect{ .x = node.rect.x, .y = node.rect.y, .w = node.rect.w, .h = node.rect.h };
        const words = wordsOf(node);
        widgets[index] = .{
            .id = node.entity,
            .parent = node.parent,
            .depth = node.depth,
            .name = if (isPressed(node)) "Button" else node.kind.componentName(),
            .tag = node.name,
            .text = node.text,
            .text_width = words[0],
            .text_height = words[1],
            .src_file = screen_file,
            .src_fn = node.name,
            .src_line = 0,
            .border = rect,
            .content = .{ .x = node.content.x, .y = node.content.y, .w = node.content.w, .h = node.content.h },
            .background_rect = rect,
            .physical = rect,
            // What is on its way out is only looked at.
            .visible = !node.leaves,
        };
    }
    for (nodes, widgets) |*node, *widget| {
        const parent = node.parent orelse continue;
        // The caret and the marks of a text go where it scrolls to in its field, and
        // a bar stands beside what it scrolls.
        const scroll = switch (node.part) {
            .chosen, .underline, .caret, .scroll_track, .scroll_thumb => .both,
            else => nodes[parent].scroll,
        };
        reachTo(&widgets[parent].content, widget.border, scroll);
    }
    return widgets;
}

/// How wide and tall a node's words are, 0 where nobody knows or where they scroll:
/// the width when they were only measured, and what is said of a row that is not
/// there.
pub fn wordsOf(node: *const Node) [2]f32 {
    if (std.mem.indexOf(u8, node.text, "{item") != null) return .{ 0, 0 };
    if (node.words_apart) return .{ node.text_width, node.text_height };
    if (node.runs.len == 0) return .{ node.text_width, 0 };
    if (node.cut > 0 and isLabel(node)) return .{ node.content.w + node.cut, 0 };
    var wide: f32 = 0;
    for (node.runs) |run| wide = @max(wide, run.w);
    // From the first line's top to the last one's letters: the air under the last
    // line may be past the box, and nobody sees it.
    const tall = node.runs[node.runs.len - 1].y - node.runs[0].y + node.text_size;
    return .{ if (node.scroll.isHorizontal()) 0 else wide, if (node.scroll.isVertical()) 0 else tall };
}

/// Whether a finger has to hit it, which the lint tells by a name of the editor's.
fn isPressed(node: *const Node) bool {
    return switch (node.kind) {
        .slider, .dropdown, .field => true,
        .model => node.focusable,
        // A link in a line of words is as high as the line.
        .part => node.focusable and node.part != .link,
        else => false,
    };
}

/// Whether its words are what a person goes by, so that a cut one is a fault: the author
/// of a `Text` asked for the ellipsis, and a cell of a table may be long.
fn isLabel(node: *const Node) bool {
    return switch (node.kind) {
        .toggle, .dropdown => true,
        .part => node.part == .tab or node.part == .option or node.part == .title_bar,
        else => false,
    };
}

/// Make `content` as long as what it scrolls to.
fn reachTo(content: *ui_lint.Rect, inner: ui_lint.Rect, scroll: ui_common.ScrollMode) void {
    if (scroll.isVertical()) {
        const bottom = @max(content.bottom(), inner.bottom());
        content.y = @min(content.y, inner.y);
        content.h = bottom - content.y;
    }
    if (scroll.isHorizontal()) {
        const right = @max(content.right(), inner.right());
        content.x = @min(content.x, inner.x);
        content.w = right - content.x;
    }
}

/// Lay the rules over one screen's nodes. The caller owns the result
/// (`Findings.deinit`) and must keep `nodes` alive for as long as it reads it.
pub fn lint(
    allocator: std.mem.Allocator,
    nodes: []const Node,
    screen_file: []const u8,
) !Findings {
    var findings = try lintNodes(allocator, nodes, screen_file);
    errdefer findings.deinit();
    try foldRows(&findings, nodes);
    return findings;
}

/// The same with every row of a list for itself, and `src_line` the place of the node
/// that is meant: a screen's file has no lines to point at.
pub fn lintNodes(allocator: std.mem.Allocator, nodes: []const Node, screen_file: []const u8) !Findings {
    const widgets = try frameFrom(allocator, nodes, screen_file);
    defer allocator.free(widgets);
    for (widgets, 0..) |*widget, index| widget.src_line = @intCast(index);
    var findings = try ui_lint.lint(allocator, .{
        .pane = screen_file,
        .scale = 1,
        .widgets = widgets,
    }, .{ .skip = &skipped });
    var count: usize = 0;
    for (findings.items) |finding| {
        const node = &nodes[finding.src_line];
        // The knob of a switch, by the name of its widget: the widget is what is pressed.
        if (finding.rule == .hit_target and node.kind == .part and !node.focusable) continue;
        // The pieces of a rich text: that it does not fit is said once, of the text. A
        // window's title and its corner stand round what is in it.
        if (finding.rule == .contained and (node.part == .title_bar or node.part == .window_grip)) continue;
        if (finding.rule == .contained) if (node.parent) |parent| if (nodes[parent].words_apart) continue;
        findings.items[count] = finding;
        count += 1;
    }
    findings.items = findings.items[0..count];
    return findings;
}

/// The same thing wrong in many rows of a list, said once.
fn foldRows(findings: *Findings, nodes: []const Node) std.mem.Allocator.Error!void {
    const arena = findings.arena.allocator();
    const Same = struct { rule: Rule, entity: layout_mod.Entity, part: layout_mod.Part };
    const Place = struct { at: usize, rows: usize };
    var places: std.AutoArrayHashMapUnmanaged(Same, Place) = .empty;
    const items = findings.items;
    var count: usize = 0;
    for (items) |finding| {
        const node = &nodes[finding.src_line];
        if (node.isInRow()) {
            const same = try places.getOrPut(arena, .{ .rule = finding.rule, .entity = node.entity, .part = node.part });
            if (same.found_existing) {
                same.value_ptr.rows += 1;
                const held = &items[same.value_ptr.at];
                if (finding.measured[0] > held.measured[0]) held.* = finding;
                continue;
            }
            same.value_ptr.* = .{ .at = count, .rows = 1 };
        }
        items[count] = finding;
        count += 1;
    }
    for (places.values()) |place| {
        const held = &items[place.at];
        const row = nodes[held.src_line].row_index + 1;
        held.message = if (place.rows == 1)
            try std.fmt.allocPrint(arena, "{s}, in row {d}", .{ held.message, row })
        else
            try std.fmt.allocPrint(arena, "{s}, in row {d} and {d} more", .{ held.message, row, place.rows - 1 });
    }
    findings.items = items[0..count];
    for (findings.items) |*finding| finding.src_line = 0;
    std.mem.sort(Finding, findings.items, {}, isBefore);
}

fn isBefore(_: void, left: Finding, right: Finding) bool {
    return left.before(right);
}

/// One widget per line, the way `zigame ui dump` prints the editor's: the
/// entity, what it is, where it is, and what it shows.
pub fn write(nodes: []const Node, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (nodes) |node| {
        try writer.splatByteAll(' ', node.depth * 2);
        try writer.print("{s} {s} b={d:.2},{d:.2},{d:.2},{d:.2}", .{
            node.kind.componentName(),
            node.name,
            node.rect.x,
            node.rect.y,
            node.rect.w,
            node.rect.h,
        });
        // A button drawn in it by its name: `Press [Space] to jump`.
        var words: [512]u8 = undefined;
        if (node.text.len != 0) try writer.print(" \"{s}\"", .{button_run.plain(node.text, .{}, &words)});
        if (node.kind == .bar) try writer.print(" fill={d:.3}", .{node.fill});
        if (value_layout.isOne(node.kind)) try writer.print(" value={d}", .{node.value});
        if (node.model) |look| try writer.print(" model=\"{s}\" turn={d}", .{ look.name(), node.value });
        if (node.focused) try writer.writeAll(" focus");
        try writer.writeByte('\n');
    }
}

test {
    _ = @import("dump_tests.zig");
}
