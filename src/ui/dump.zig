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
//! needs, and it answers "this line cannot fit its box" honestly.
const std = @import("std");
const button_run = @import("button_run.zig");
const layout_mod = @import("layout.zig");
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
    for (nodes, 0..) |node, index| {
        const rect = ui_lint.Rect{ .x = node.rect.x, .y = node.rect.y, .w = node.rect.w, .h = node.rect.h };
        widgets[index] = .{
            .id = node.entity,
            .parent = node.parent,
            .depth = node.depth,
            .name = node.kind.componentName(),
            .tag = node.name,
            .text = node.text,
            .text_width = node.text_width,
            .src_file = screen_file,
            .src_fn = node.name,
            .src_line = 0,
            .border = rect,
            .content = .{ .x = node.content.x, .y = node.content.y, .w = node.content.w, .h = node.content.h },
            .background_rect = rect,
            .physical = rect,
            .visible = true,
        };
    }
    return widgets;
}

/// Lay the rules over one screen's nodes. The caller owns the result
/// (`Findings.deinit`) and must keep `nodes` alive for as long as it reads it.
pub fn lint(
    allocator: std.mem.Allocator,
    nodes: []const Node,
    screen_file: []const u8,
) !Findings {
    const widgets = try frameFrom(allocator, nodes, screen_file);
    defer allocator.free(widgets);
    return ui_lint.lint(allocator, .{
        .pane = screen_file,
        .scale = 1,
        .widgets = widgets,
    }, .{ .skip = &skipped });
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
        if (node.focused) try writer.writeAll(" focus");
        try writer.writeByte('\n');
    }
}

test {
    _ = @import("dump_tests.zig");
}
