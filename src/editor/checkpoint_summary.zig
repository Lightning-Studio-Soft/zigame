//! **"What changed" on a checkpoint card**.
//!
//! "Turn 3 · 2 files changed" is a count a person cannot check. Under every
//! checkpoint row the chat draws — an agent turn's, the Keep card's — and on
//! every `/history` row that is opened, this puts the change in words
//! ("Added Ball · changed Ground's Collider · new script bounce.lua") and a list
//! that opens under it, one line per change.
//!
//! Two halves: `compute` asks the `compare` op for the two revisions with
//! `summary_only` (the diff and one `show` per side of each changed scene — no
//! sizes, no captions, docs/HISTORY.md → "Compare") and turns the answer into a
//! `change_summary.Summary`; `draw` / `drawList` put that on screen. Nothing
//! here writes anything.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const change_summary = @import("../history/change_summary.zig");

const log = @import("../util/log.zig").scoped(.history);

pub const Summary = change_summary.Summary;

/// The newest checkpoint row's "N changes" toggle, so a test presses the real
/// button (`pane_test_harness.moveToTag`). A tag may appear once a frame.
pub const toggle_tag = "checkpoint-changes-toggle";

/// "What changed" from `base` to `commit`, every string in `arena`. `base`
/// empty means "the commit before it" (`<commit>^`). Best effort: a project
/// with no history, a first commit, or a git that refuses answers an empty
/// summary and the row is drawn exactly as it always was.
pub fn compute(ops: api.Ops, allocator: std.mem.Allocator, arena: std.mem.Allocator, base: []const u8, commit: []const u8) Summary {
    if (commit.len == 0) return .{};
    var parent_buffer: [80]u8 = undefined;
    const from = if (base.len > 0) base else std.fmt.bufPrint(&parent_buffer, "{s}^", .{commit}) catch return .{};
    if (std.mem.eql(u8, from, commit)) return .{};
    const comparison = ops.compare(allocator, .{ .a = from, .b = commit, .summary_only = true }) catch |err| retry: {
        // The project's first commit has no parent: everything in it was
        // added, which is a compare against the empty tree (sha-1 repositories;
        // a sha-256 one keeps the plain row).
        if (err == error.NotFound and base.len == 0) {
            if (ops.compare(allocator, .{ .a = empty_tree, .b = commit, .summary_only = true })) |first| break :retry first else |_| {}
        }
        log.info("what changed in {s}: not read ({s})", .{ commit[0..@min(commit.len, 7)], @errorName(err) });
        return .{};
    };
    defer comparison.deinit();
    return change_summary.fromComparison(arena, comparison) catch .{};
}

/// git's empty tree (sha-1): what a first commit is compared against.
pub const empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

/// The line under a checkpoint row — the headline and its **N changes**
/// toggle — and, while `expanded`, the list. `tagged` puts `toggle_tag` on the
/// toggle (the newest row only). Nothing at all for an empty summary.
pub fn draw(src: std.builtin.SourceLocation, changes: Summary, expanded: *bool, id_extra: usize, tagged: bool) void {
    if (changes.isEmpty()) return;
    const theme = ds.tokens.current;
    var block = dvui.box(src, .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
    });
    defer block.deinit();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer row.deinit();
        dvui.labelNoFmt(@src(), changes.headline, .{ .ellipsize = true }, .{
            .color_text = .{ .color = theme.text_secondary },
            .font = ds.font(theme.font_size_md),
            .padding = ds.paddingXY(theme.space_2xs, 0),
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        var label_buffer: [32]u8 = undefined;
        const count = changes.count();
        const label = if (expanded.*) "Hide" else std.fmt.bufPrint(&label_buffer, "{d} change{s}", .{ count, if (count == 1) "" else "s" }) catch "Changes";
        var button = ds.button(@src(), label)
            .variant(.ghost)
            .size(.sm)
            .padding(ds.paddingXY(theme.space_sm, 0))
            .icon("checkpoint_changes", if (expanded.*) ds.icons.chevron_down else ds.icons.chevron_right)
            .iconFirst();
        if (tagged) button = button.tag(toggle_tag);
        if (button.draw()) expanded.* = !expanded.*;
    }
    if (expanded.*) drawLines(changes);
}

/// The headline and the whole list, with no toggle — a `/history` row that
/// was opened with its own **What changed** button.
pub fn drawList(src: std.builtin.SourceLocation, changes: Summary, id_extra: usize) void {
    const theme = ds.tokens.current;
    var block = dvui.box(src, .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
    });
    defer block.deinit();
    if (changes.isEmpty()) {
        dvui.labelNoFmt(@src(), "Nothing in the project changed here.", .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
        });
        return;
    }
    dvui.labelNoFmt(@src(), changes.headline, .{ .ellipsize = true }, .{
        .color_text = .{ .color = theme.text_secondary },
        .font = ds.font(theme.font_size_md),
        .expand = .horizontal,
    });
    drawLines(changes);
}

/// One mono line per change, stacked with no gap (a list, not a column of
/// controls), then how many the list left out.
fn drawLines(changes: Summary) void {
    const theme = ds.tokens.current;
    var lines = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{ .expand = .horizontal });
    defer lines.deinit();
    for (changes.lines, 0..) |line, order| {
        dvui.labelNoFmt(@src(), line.text, .{ .ellipsize = true }, .{
            .id_extra = order,
            .color_text = .{ .color = theme.text_secondary },
            .font = ds.fontMono(theme.font_size_sm),
            .expand = .horizontal,
            .padding = ds.paddingXY(theme.space_2xs, 0),
            .margin = dvui.Rect.all(0),
        });
    }
    if (changes.more > 0) {
        var more_buffer: [96]u8 = undefined;
        const more = std.fmt.bufPrint(&more_buffer, "and {d} more — Compare shows every one", .{changes.more}) catch "and more";
        dvui.labelNoFmt(@src(), more, .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
            .padding = ds.paddingXY(theme.space_2xs, 0),
        });
    }
}

test {
    _ = @import("checkpoint_summary_tests.zig");
}
