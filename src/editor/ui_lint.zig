//! **The layout lint: pure rules over a UI dump.**
//!
//! Nothing here knows about dvui, a GPU or a frame — the input is a plain
//! `Frame` (a flat, pre-order list of `Widget`s with logical and physical
//! rects) and the output is a list of `Finding`s, each carrying the rule, the
//! source file and line of the widget that broke it, and the numbers that
//! prove it. `ui_dump.zig` produces a `Frame` from a real dvui frame; a test
//! writes one by hand.
//!
//! That split is the point: the rules are exercised against synthetic dumps in
//! `ui_lint_tests.zig` (a passing and a failing one each), so a rule can be
//! trusted before it is ever pointed at the editor, and a finding can be
//! reproduced without a window.
//!
//! **Tolerances.** Everything is measured in LOGICAL pixels with a half-pixel
//! tolerance (`tolerance`), except `snapped`, which measures PHYSICAL pixels at
//! a hundredth (`snap_tolerance`) because that is the scale at which a DPI
//! rounding error becomes a soft edge on screen.
//!
//! **What the rules cannot see** is written down beside each one. Two are worth
//! knowing before reading a finding:
//!
//!  - "clickable" is what the dump can *identify* as clickable — a dvui
//!    `Button` or `TextEntry`, or a widget whose name or tag says so. A hand
//!    rolled click region on a plain box is invisible to `hit_target` until
//!    someone gives it a `.name` or a `.tag`.
//!  - **the glyphs.** Nothing here has a font, so `clipped` — the one rule
//!    about text — works from a width the CALL SITE measured and wrote into the
//!    dump (`ui_dump.noteTextWidth`). It is therefore as wide as the call sites
//!    that opt in, and says nothing at all about the rest. dvui's capture does
//!    record WHAT every label and text layout shows (`Widget.text`), but not
//!    how wide it is, so the text alone never makes a finding.
//!
//! The margin used to be on this list: dvui's capture now records each
//! widget's margin rect (`Widget.margin`), and `elided` reads it rather than
//! estimating it.
const std = @import("std");

/// Half a logical pixel: under this, two edges are the same edge.
pub const tolerance: f32 = 0.5;
/// A hundredth of a physical pixel: the `snapped` rule's tolerance.
pub const snap_tolerance: f32 = 0.01;
/// The layout grid every sibling gap is expected to be a multiple of.
pub const grid_step: f32 = 4;
/// The smallest a clickable thing may be, in logical pixels, on either axis.
pub const min_hit_target: f32 = 24;
/// Anything this thin is a divider, not a box: it is exempt from `grid`.
pub const divider_thickness: f32 = 1.5;

/// A rectangle in whichever space its field says (logical or physical).
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn centerX(self: Rect) f32 {
        return self.x + self.w / 2;
    }

    pub fn centerY(self: Rect) f32 {
        return self.y + self.h / 2;
    }

    pub fn empty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    /// Area the two rectangles share (0 when they only touch).
    pub fn overlapArea(self: Rect, other: Rect) f32 {
        const wide = @min(self.right(), other.right()) - @max(self.x, other.x);
        const tall = @min(self.bottom(), other.bottom()) - @max(self.y, other.y);
        if (wide <= 0 or tall <= 0) return 0;
        return wide * tall;
    }
};

pub const Size = struct {
    w: f32 = 0,
    h: f32 = 0,
};

/// dvui's `Options.Expand`, flattened.
pub const Expand = enum {
    none,
    horizontal,
    vertical,
    both,
    ratio,

    pub fn isHorizontal(self: Expand) bool {
        return self == .horizontal or self == .both or self == .ratio;
    }

    pub fn isVertical(self: Expand) bool {
        return self == .vertical or self == .both or self == .ratio;
    }
};

/// One widget of one frame. Every string is borrowed from whoever built the
/// frame (`ui_dump.Dump` owns them; a test's are literals).
pub const Widget = struct {
    /// dvui's widget id, as a number.
    id: u64 = 0,
    /// Index into `Frame.widgets` of the parent, or null for the root.
    parent: ?usize = null,
    /// How deep in the tree, root = 0.
    depth: u16 = 0,
    /// `Options.name`, or "" — dvui's own widgets set it (`Box`, `Button`,
    /// `Label`, `TextEntry`, `ScrollContainer`, …); ours mostly do not.
    name: []const u8 = "",
    /// `dvui.tag` name, or "".
    tag: []const u8 = "",
    /// The text the widget shows: what a call site recorded (the dump's
    /// registry), else what dvui saw it draw — a label's string, a text
    /// layout's runs, a text entry's content or placeholder (on its text
    /// layout), an icon button's accessibility label. "" for a widget that
    /// shows none, and in a hand-written dump.
    text: []const u8 = "",
    /// How wide that text is in the font the widget draws it in, LOGICAL
    /// pixels — measured by the call site, because a pure rule cannot measure a
    /// glyph (`ui_dump.noteTextWidth`). `0` is "nobody measured", and `clipped`
    /// skips it rather than guessing.
    text_width: f32 = 0,
    /// How TALL that text is, in the same font and the same terms: the line box
    /// plus the insets it is drawn inside (`ui_dump.noteTextBox`). `0` is
    /// "nobody measured". A line box is cut off at the BOTTOM as easily as at
    /// the right — dvui sizes a single-line text entry from the theme's body
    /// font and then caps it, so a field drawn in a bigger font loses its
    /// descenders — and until this existed no rule here could see it.
    text_height: f32 = 0,
    /// Every font size the widget's drawn text was set in (`Font.size`,
    /// logical; a text layout's runs each in their own), as dvui saw it draw
    /// them — what `type_scale_tests.zig` holds to the type scale. Empty for a
    /// widget that draws no letter and in a hand-written dump.
    text_sizes: []const f32 = &.{},
    /// Basename of the file the widget's `@src()` came from.
    src_file: []const u8 = "",
    src_fn: []const u8 = "",
    src_line: u32 = 0,
    /// Logical rects. `border` is the widget including its border and padding,
    /// `content` is what its children get.
    border: Rect = .{},
    content: Rect = .{},
    background_rect: Rect = .{},
    /// The border rect in physical pixels at the frame's scale.
    physical: Rect = .{},
    /// The whole rect the widget was GIVEN, logical, including its margin —
    /// what its parent laid out (dvui's `CapturedWidget.rect_margin`). Null
    /// when the frame did not record one (a hand-written dump), and then
    /// `elided` falls back to estimating the margin.
    margin: ?Rect = null,
    /// What the widget asked for (dvui's `min_sizes`, logical, INCLUDING its
    /// margin), or null when the frame did not record one.
    min_size: ?Size = null,
    /// Whether the call site drew the label as words that stay on one line and
    /// may end in "…" when the row is narrower than they are: a path, a name, a
    /// count line (`theme_dvui.oneLine`). `wordsCut` leaves such a label out
    /// unless its words are a sentence or a button's caption. False in a
    /// hand-written dump and for every other widget.
    may_cut: bool = false,
    expand: Expand = .none,
    gravity_x: f32 = 0,
    gravity_y: f32 = 0,
    /// Which floating window / popup the widget belongs to.
    subwindow: u64 = 0,
    background: bool = false,
    focused: bool = false,
    active: bool = false,
    visible: bool = true,
    /// **The colours dvui resolved for the widget** — the option it was given,
    /// else the theme's — as RGBA. What `contrast_audit.zig` reads to measure
    /// the text-on-surface pairs a frame actually draws. All zero in a
    /// hand-written dump, which the audit reads as "nobody said".
    color_text: [4]u8 = @splat(0),
    color_fill: [4]u8 = @splat(0),

    /// The name a finding calls this widget: its tag, else its dvui name, else
    /// the function its `@src()` came from.
    pub fn label(self: *const Widget) []const u8 {
        if (self.tag.len > 0) return self.tag;
        if (self.name.len > 0) return self.name;
        if (self.src_fn.len > 0) return self.src_fn;
        return "widget";
    }
};

/// One captured frame.
pub const Frame = struct {
    /// Which pane was dumped ("shell", "chat", "preview", "drawer").
    pane: []const u8 = "",
    /// Physical pixels per logical pixel.
    scale: f32 = 1,
    /// Pre-order (registration order), parents before children.
    widgets: []const Widget = &.{},
};

// ─── Findings ───────────────────────────────────────────────────────────────

pub const Rule = enum {
    centred,
    elided,
    clipped,
    column,
    row_centre,
    hit_target,
    grid,
    contained,
    overlap,
    snapped,
};

pub const rule_count = @typeInfo(Rule).@"enum".field_names.len;

/// `err` is "this is wrong on screen"; `warn` is "this is not on the grid the
/// design system promises". Both are findings; the ratchet counts them alike.
pub const Severity = enum {
    err,
    warn,

    /// The word the report prints.
    pub fn text(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warn => "warning",
        };
    }

    /// Errors sort first.
    pub fn order(self: Severity) u8 {
        return switch (self) {
            .err => 0,
            .warn => 1,
        };
    }
};

/// Which severity a rule reports at.
pub fn severityOf(rule: Rule) Severity {
    return switch (rule) {
        .elided, .clipped, .contained, .overlap, .hit_target => .err,
        .centred, .column, .row_centre, .grid, .snapped => .warn,
    };
}

/// One violation. Strings other than `message` are borrowed from the frame.
pub const Finding = struct {
    rule: Rule,
    severity: Severity,
    src_file: []const u8,
    src_line: u32,
    /// `Widget.label()` of the offender.
    widget: []const u8,
    /// `Widget.label()` of its parent, or "".
    parent: []const u8,
    /// The numbers the message names, in the order it names them.
    measured: [4]f32 = @splat(0),
    measured_len: u8 = 0,
    /// One line, allocated from `Findings.arena`.
    message: []const u8,

    /// Sort key: severity, then file, then line, then rule, then message.
    pub fn before(self: Finding, other: Finding) bool {
        if (self.severity.order() != other.severity.order()) {
            return self.severity.order() < other.severity.order();
        }
        const files = std.mem.order(u8, self.src_file, other.src_file);
        if (files != .eq) return files == .lt;
        if (self.src_line != other.src_line) return self.src_line < other.src_line;
        if (self.rule != other.rule) return @backingInt(self.rule) < @backingInt(other.rule);
        return std.mem.order(u8, self.message, other.message) == .lt;
    }
};

/// What `lint` answers with: the findings and the arena their messages live in.
pub const Findings = struct {
    arena: std.heap.ArenaAllocator,
    items: []Finding,

    pub fn deinit(self: *Findings) void {
        self.arena.deinit();
        self.items = &.{};
    }

    /// How many findings each rule reported.
    pub fn counts(self: *const Findings) [rule_count]u32 {
        var out: [rule_count]u32 = @splat(0);
        for (self.items) |finding| out[@backingInt(finding.rule)] += 1;
        return out;
    }
};

/// Which rules to run, and the knobs a caller may want to move.
pub const Options = struct {
    /// Rules to skip (a caller measuring one thing at a time).
    skip: []const Rule = &.{},
    /// `snapped` only reports above scale 1: at scale 1 a logical pixel IS a
    /// physical one, so the rule would only ever repeat what `grid` says.
    snap_above_scale_one: bool = true,

    /// Whether `rule` is in `skip`.
    pub fn skips(self: Options, rule: Rule) bool {
        for (self.skip) |skipped| {
            if (skipped == rule) return true;
        }
        return false;
    }
};

// ─── The lint ───────────────────────────────────────────────────────────────

/// Run every rule over `frame`. The caller owns the result (`deinit`).
pub fn lint(allocator: std.mem.Allocator, frame: Frame, options: Options) !Findings {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    var tree = try Tree.build(scratch, frame);
    var list: std.ArrayList(Finding) = .empty;

    var runner: Runner = .{ .arena = scratch, .frame = frame, .tree = &tree, .list = &list, .options = options };
    if (!options.skips(.centred)) try runner.centred();
    if (!options.skips(.elided)) try runner.elided();
    if (!options.skips(.clipped)) try runner.clipped();
    if (!options.skips(.column)) try runner.column();
    if (!options.skips(.row_centre)) try runner.rowCentre();
    if (!options.skips(.hit_target)) try runner.hitTarget();
    if (!options.skips(.grid)) try runner.grid();
    if (!options.skips(.contained)) try runner.contained();
    if (!options.skips(.overlap)) try runner.overlap();
    if (!options.skips(.snapped)) try runner.snapped();

    const items = try list.toOwnedSlice(scratch);
    std.mem.sort(Finding, items, {}, lessThan);
    return .{ .arena = arena, .items = items };
}

fn lessThan(_: void, left: Finding, right: Finding) bool {
    return left.before(right);
}

/// Children of every widget, computed once (the rules ask for them constantly).
const Tree = struct {
    /// `children[offsets[i]..offsets[i + 1]]` are widget `i`'s children.
    offsets: []usize,
    children: []usize,

    fn build(allocator: std.mem.Allocator, frame: Frame) !Tree {
        const count = frame.widgets.len;
        const offsets = try allocator.alloc(usize, count + 1);
        @memset(offsets, 0);
        for (frame.widgets) |widget| {
            if (widget.parent) |parent| {
                if (parent < count) offsets[parent + 1] += 1;
            }
        }
        var total: usize = 0;
        for (offsets) |*slot| {
            total += slot.*;
            slot.* = total;
        }
        const children = try allocator.alloc(usize, total);
        var filled = try allocator.alloc(usize, count);
        defer allocator.free(filled);
        @memset(filled, 0);
        for (frame.widgets, 0..) |widget, index| {
            const parent = widget.parent orelse continue;
            if (parent >= count) continue;
            children[offsets[parent] + filled[parent]] = index;
            filled[parent] += 1;
        }
        return .{ .offsets = offsets, .children = children };
    }

    fn childrenOf(self: *const Tree, index: usize) []const usize {
        if (index + 1 >= self.offsets.len) return &.{};
        return self.children[self.offsets[index]..self.offsets[index + 1]];
    }
};

/// Which way a container laid its children out.
pub const Orientation = enum { horizontal, vertical, stacked, single, empty };

/// Infer the direction of a container from where its children ended up: dvui's
/// capture records no `dir`, and the arrangement is what the rules are about
/// anyway.
///
/// A row is children whose origins advance to the right, whose vertical spans
/// meet, and which overlap by less than half the narrower one — that last
/// clause is what keeps `overlap` alive: two siblings 5 px into each other are
/// still a row (and a finding), while two boxes drawn on top of each other are
/// `stacked` and every geometric rule leaves them alone. A column is the same
/// downwards.
/// How far apart two rows' heights may be and still be read as rows of one
/// grid. Three is loose enough for a two-line row beside a one-line one and
/// tight enough to keep a title bar and a pane apart.
pub const row_height_ratio: f32 = 3;

/// True when every row is within `row_height_ratio` of the shortest — the test
/// for "these are the same kind of row".
pub fn comparableHeights(widgets: []const Widget, rows: []const usize) bool {
    var shortest: f32 = std.math.floatMax(f32);
    var tallest: f32 = 0;
    for (rows) |row| {
        const height = widgets[row].border.h;
        if (height <= 0) return false;
        shortest = @min(shortest, height);
        tallest = @max(tallest, height);
    }
    return tallest <= shortest * row_height_ratio;
}

pub fn orientationOf(widgets: []const Widget, children: []const usize) Orientation {
    if (children.len == 0) return .empty;
    if (children.len == 1) return .single;
    var horizontal = true;
    var vertical = true;
    var advance_x: f32 = 0;
    var advance_y: f32 = 0;
    var index: usize = 1;
    while (index < children.len) : (index += 1) {
        const previous = widgets[children[index - 1]].border;
        const current = widgets[children[index]].border;
        const shared_x = @min(previous.right(), current.right()) - @max(previous.x, current.x);
        const shared_y = @min(previous.bottom(), current.bottom()) - @max(previous.y, current.y);
        if (current.x <= previous.x + tolerance) horizontal = false;
        if (shared_y <= 0) horizontal = false;
        if (shared_x > 0.5 * @min(previous.w, current.w)) horizontal = false;
        if (current.y <= previous.y + tolerance) vertical = false;
        if (shared_x <= 0) vertical = false;
        if (shared_y > 0.5 * @min(previous.h, current.h)) vertical = false;
        advance_x += current.x - previous.x;
        advance_y += current.y - previous.y;
    }
    if (horizontal and vertical) return if (advance_x >= advance_y) .horizontal else .vertical;
    if (horizontal) return .horizontal;
    if (vertical) return .vertical;
    return .stacked;
}

/// The rules, sharing one arena and one output list.
const Runner = struct {
    arena: std.mem.Allocator,
    frame: Frame,
    tree: *Tree,
    list: *std.ArrayList(Finding),
    options: Options,

    fn widgets(self: *const Runner) []const Widget {
        return self.frame.widgets;
    }

    fn add(
        self: *Runner,
        rule: Rule,
        index: usize,
        measured: []const f32,
        comptime format: []const u8,
        arguments: anytype,
    ) !void {
        const widget = &self.widgets()[index];
        const parent: []const u8 = if (widget.parent) |parent|
            self.widgets()[parent].label()
        else
            "";
        var finding: Finding = .{
            .rule = rule,
            .severity = severityOf(rule),
            .src_file = widget.src_file,
            .src_line = widget.src_line,
            .widget = widget.label(),
            .parent = parent,
            .message = try std.fmt.allocPrint(self.arena, format, arguments),
        };
        finding.measured_len = @intCast(@min(measured.len, finding.measured.len));
        for (measured[0..finding.measured_len], 0..) |number, slot| finding.measured[slot] = number;
        try self.list.append(self.arena, finding);
    }

    /// **centred** — a lone leaf child of a filled box, button or chip sits in
    /// the middle of it, on both axes. This is the icon-in-a-square rule: an
    /// icon with `gravity_y = 0.5` and no `gravity_x` is vertically centred and
    /// hard left, which reads as a wobble in every toolbar it is in.
    fn centred(self: *Runner) !void {
        for (self.widgets(), 0..) |parent, index| {
            if (!isFilledContainer(&parent)) continue;
            const children = self.tree.childrenOf(index);
            if (children.len != 1) continue;
            const child_index = children[0];
            if (self.tree.childrenOf(child_index).len != 0) continue;
            const child = self.widgets()[child_index];
            if (!child.visible or child.border.empty()) continue;
            if (!child.expand.isHorizontal()) {
                const delta = child.border.centerX() - parent.content.centerX();
                if (@abs(delta) > tolerance) {
                    try self.add(.centred, child_index, &.{ delta, child.border.centerX(), parent.content.centerX() }, "off centre by {d:.2} px horizontally in {s} ({d:.2} vs {d:.2})", .{ delta, parent.label(), child.border.centerX(), parent.content.centerX() });
                }
            }
            if (!child.expand.isVertical()) {
                const delta = child.border.centerY() - parent.content.centerY();
                if (@abs(delta) > tolerance) {
                    try self.add(.centred, child_index, &.{ delta, child.border.centerY(), parent.content.centerY() }, "off centre by {d:.2} px vertically in {s} ({d:.2} vs {d:.2})", .{ delta, parent.label(), child.border.centerY(), parent.content.centerY() });
                }
            }
        }
    }

    /// **elided** — a leaf asked for more room than it was given, so whatever it
    /// draws is cut off. dvui hands us `min_size` (what the widget wanted,
    /// including its margin) and the margin rect (what it got, including it),
    /// so the cut is the difference of the two.
    ///
    /// A frame with no margin rect (a hand-written dump) falls back to the old
    /// ESTIMATE: the margin read off the vertical axis, where a single-line
    /// widget is never squeezed. That guess is wrong both ways — a margin on
    /// one axis only is "cut off", and vertical squeeze is taken for margin and
    /// hides that much of a real cut — which is why dvui records the rect now.
    fn elided(self: *Runner) !void {
        for (self.widgets(), 0..) |widget, index| {
            if (self.tree.childrenOf(index).len != 0) continue;
            if (!widget.visible) continue;
            const wanted = widget.min_size orelse continue;
            if (wanted.w <= 0 and wanted.h <= 0) continue;
            const margin = if (widget.margin) |given|
                @max(0, given.w - widget.border.w)
            else
                @max(0, wanted.h - widget.border.h);
            if (!widget.expand.isHorizontal()) {
                const overflow = wanted.w - widget.border.w - margin;
                if (overflow > tolerance) {
                    try self.add(.elided, index, &.{ overflow, wanted.w, widget.border.w, margin }, "wants {d:.2} px but has {d:.2} ({d:.2} px cut off, margin {s} {d:.2})", .{ wanted.w, widget.border.w, overflow, if (widget.margin != null) "measured at" else "estimated at", margin });
                }
            }
        }
    }

    /// **clipped** — a widget that told us what it shows does not have room to
    /// show it: the text is wider, or its line box taller, at its own font,
    /// than the content rect it is drawn in. **Both axes**, one finding each.
    ///
    /// The height half was added 2026-09-06 for the report that the
    /// welcome sheet's folder placeholder was "cut off on the bottom". dvui
    /// sizes a single-line `TextEntryWidget` from `min_sizeM(…, 1)` measured in
    /// the THEME's body font and then caps it (`max_size_content =
    /// min_size_content`); the caller's own `.font` arrives in the same
    /// `override`, too late to move the box. `C:\games\MyGame` needed 16.90 px
    /// of line box and was given 14.30, so 2.60 px of every descender was gone
    /// — and every rule in this file called the layout perfect.
    ///
    /// This is `elided`'s twin for the one case `elided` structurally cannot
    /// see. `elided` compares what a widget ASKED for (`min_size`) with what it
    /// got, so a control that asks for a fixed width is by definition never
    /// elided however long its text — which is exactly what a number box with a
    /// constant width is. The Spinner's Speed box asked for 68 logical px,
    /// got a share of the row after the slider had expanded into it, and drew
    /// `45` as `4⁝` while every rule in this file said the layout was perfect
    /// (`tests/ui/drawer_end@1.75.png`, 2026-09-05).
    ///
    /// **What it cannot see:** anything nobody measured. The dump has no text
    /// and no text width unless a call site recorded them
    /// (`ui_dump.noteTextWidth`), because a pure rule has no font — so this
    /// rule is as wide as the call sites that opt in, and silent everywhere
    /// else. That is deliberate: a guess about a glyph is worse than a gap.
    fn clipped(self: *Runner) !void {
        for (self.widgets(), 0..) |widget, index| {
            if (widget.text.len == 0) continue;
            if (!widget.visible or widget.content.empty()) continue;
            if (widget.text_width > 0) {
                const overflow = widget.text_width - widget.content.w;
                if (overflow > tolerance) {
                    try self.add(
                        .clipped,
                        index,
                        &.{ overflow, widget.text_width, widget.content.w },
                        "shows \"{s}\", which needs {d:.2} px of width in a {d:.2} px box ({d:.2} px cut off on the right)",
                        .{ widget.text, widget.text_width, widget.content.w, overflow },
                    );
                }
            }
            if (widget.text_height > 0) {
                const overflow = widget.text_height - widget.content.h;
                if (overflow > tolerance) {
                    try self.add(
                        .clipped,
                        index,
                        &.{ overflow, widget.text_height, widget.content.h },
                        "shows \"{s}\", whose line box needs {d:.2} px of height in a {d:.2} px box ({d:.2} px cut off at the bottom)",
                        .{ widget.text, widget.text_height, widget.content.h, overflow },
                    );
                }
            }
        }
    }

    /// **column** — inside one container, every row's first value widget shares
    /// a left edge, and lane captions with the same index share an x. A row is
    /// a child laid out horizontally with at least two children of its own;
    /// the majority edge is the column, and the rows outside it are the
    /// findings.
    fn column(self: *Runner) !void {
        var rows: std.ArrayList(usize) = .empty;
        defer rows.deinit(self.arena);
        for (0..self.widgets().len) |index| {
            rows.clearRetainingCapacity();
            for (self.tree.childrenOf(index)) |child| {
                const grandchildren = self.tree.childrenOf(child);
                if (grandchildren.len < 2) continue;
                if (orientationOf(self.widgets(), grandchildren) != .horizontal) continue;
                if (!self.widgets()[child].visible) continue;
                try rows.append(self.arena, child);
            }
            if (rows.items.len < 2) continue;
            // Rows that are side by side are not a column of rows — the vec3
            // lanes are three rows in a line, and their fields are SUPPOSED to
            // start at three different x. Only a stack has a column.
            if (orientationOf(self.widgets(), rows.items) != .vertical) continue;
            // ⚠ **And rows of one grid are the same KIND of row.** "A container
            // with two or more children side by side" is also what the window's
            // title bar is, and what a `dvui.paned` is, so the shell's root read
            // as a two-row grid and the rule asked the PREVIEW PANE's left edge
            // to line up with the wordmark's. Found by the live `/ui-dump` at
            // 175 % (`preview_pane.zig:524 column`, 2026-09-05) and invisible to
            // a headless dump, which draws no title bar. A property row is
            // within a small factor of its neighbours' height; a caption row and
            // a whole pane are thirty times apart.
            if (!comparableHeights(self.widgets(), rows.items)) continue;
            try self.columnLane(rows.items, 1, "value column");

            // Lanes: rows of the SAME shape should agree lane by lane.
            const shape = self.tree.childrenOf(rows.items[0]).len;
            if (shape < 3) continue;
            var same_shape = true;
            for (rows.items) |row| {
                if (self.tree.childrenOf(row).len != shape) same_shape = false;
            }
            if (!same_shape) continue;
            var lane: usize = 2;
            while (lane < shape) : (lane += 1) {
                try self.columnLane(rows.items, lane, "lane");
            }
        }
    }

    /// One column of one set of rows: cluster the left edges, and report every
    /// row outside the biggest cluster.
    fn columnLane(self: *Runner, rows: []const usize, lane: usize, what: []const u8) !void {
        var reference: f32 = 0;
        var best: usize = 0;
        for (rows) |candidate_row| {
            const candidate_children = self.tree.childrenOf(candidate_row);
            if (lane >= candidate_children.len) continue;
            const candidate = self.widgets()[candidate_children[lane]].border.x;
            var agree: usize = 0;
            for (rows) |other_row| {
                const other_children = self.tree.childrenOf(other_row);
                if (lane >= other_children.len) continue;
                if (@abs(self.widgets()[other_children[lane]].border.x - candidate) <= tolerance) agree += 1;
            }
            if (agree > best) {
                best = agree;
                reference = candidate;
            }
        }
        if (best == 0) return;
        for (rows) |row| {
            const children = self.tree.childrenOf(row);
            if (lane >= children.len) continue;
            const child_index = children[lane];
            const edge = self.widgets()[child_index].border.x;
            const delta = edge - reference;
            if (@abs(delta) <= tolerance) continue;
            try self.add(.column, child_index, &.{ delta, edge, reference }, "{s} {d} starts at {d:.2}, {d:.2} off the column at {d:.2}", .{ what, lane, edge, delta, reference });
        }
    }

    /// **row_centre** — every child of a horizontal row that does not fill the
    /// row's height sits on the row's centre line. This is the "label one pixel
    /// above its field" rule.
    fn rowCentre(self: *Runner) !void {
        for (0..self.widgets().len) |index| {
            const children = self.tree.childrenOf(index);
            if (children.len < 2) continue;
            if (orientationOf(self.widgets(), children) != .horizontal) continue;
            const row = self.widgets()[index];
            if (row.content.empty()) continue;
            for (children) |child_index| {
                const child = self.widgets()[child_index];
                if (!child.visible or child.border.empty()) continue;
                if (child.border.h >= row.content.h - tolerance) continue;
                const delta = child.border.centerY() - row.content.centerY();
                if (@abs(delta) <= tolerance) continue;
                try self.add(.row_centre, child_index, &.{ delta, child.border.centerY(), row.content.centerY() }, "sits {d:.2} px off the row's centre line ({d:.2} vs {d:.2})", .{ delta, child.border.centerY(), row.content.centerY() });
            }
        }
    }

    /// **hit_target** — anything the dump can tell is clickable is at least
    /// `min_hit_target` logical pixels on both axes.
    fn hitTarget(self: *Runner) !void {
        for (self.widgets(), 0..) |widget, index| {
            if (!isClickable(&widget)) continue;
            if (!widget.visible or widget.border.empty()) continue;
            const narrow = widget.border.w < min_hit_target - tolerance;
            const short = widget.border.h < min_hit_target - tolerance;
            if (!narrow and !short) continue;
            try self.add(.hit_target, index, &.{ widget.border.w, widget.border.h, min_hit_target }, "is {d:.2} x {d:.2}, under the {d:.0} px hit target", .{ widget.border.w, widget.border.h, min_hit_target });
        }
    }

    /// **grid** — the gap between two siblings is a multiple of `grid_step`.
    /// A one-pixel divider is exempt (it is a line, not a box on the grid), and
    /// a negative gap is `overlap`'s business.
    fn grid(self: *Runner) !void {
        for (0..self.widgets().len) |index| {
            const children = self.tree.childrenOf(index);
            if (children.len < 2) continue;
            const direction = orientationOf(self.widgets(), children);
            if (direction != .horizontal and direction != .vertical) continue;
            var step: usize = 1;
            while (step < children.len) : (step += 1) {
                const previous = self.widgets()[children[step - 1]];
                const current = self.widgets()[children[step]];
                if (!previous.visible or !current.visible) continue;
                const gap = if (direction == .horizontal)
                    current.border.x - previous.border.right()
                else
                    current.border.y - previous.border.bottom();
                if (gap < 0) continue;
                const thin = if (direction == .horizontal)
                    previous.border.w <= divider_thickness or current.border.w <= divider_thickness
                else
                    previous.border.h <= divider_thickness or current.border.h <= divider_thickness;
                if (thin) continue;
                const nearest = @round(gap / grid_step) * grid_step;
                if (@abs(gap - nearest) <= tolerance) continue;
                try self.add(.grid, children[step], &.{ gap, nearest }, "sits {d:.2} px after {s}, off the {d:.0} px grid (nearest {d:.0})", .{ gap, previous.label(), grid_step, nearest });
            }
        }
    }

    /// **contained** — a child's border rect is inside its parent's content
    /// rect. Scroll containers and floating windows are exempt by name
    /// (`scroll_parent_names`), and anything under a scroll container is only
    /// checked ACROSS the scroll: a row below the fold is scrolled, a row wider
    /// than the panel is a bug.
    fn contained(self: *Runner) !void {
        for (self.widgets(), 0..) |widget, index| {
            const parent_index = widget.parent orelse continue;
            if (parent_index >= self.widgets().len) continue;
            const parent = self.widgets()[parent_index];
            if (widget.subwindow != parent.subwindow) continue;
            if (isScrollParent(&parent)) continue;
            if (self.opensPopup(index)) continue;
            if (!widget.visible or widget.border.empty() or parent.content.empty()) continue;
            const scrolled = self.insideScroll(index);
            const left = parent.content.x - widget.border.x;
            const right = widget.border.right() - parent.content.right();
            const top = parent.content.y - widget.border.y;
            const bottom = widget.border.bottom() - parent.content.bottom();
            const across = @max(left, right);
            const along = @max(top, bottom);
            const worst = if (scrolled) across else @max(across, along);
            if (worst <= tolerance) continue;
            try self.add(.contained, index, &.{ worst, widget.border.x, widget.border.right(), parent.content.right() }, "overflows {s} by {d:.2} px ({d:.2}..{d:.2} outside {d:.2}..{d:.2})", .{ parent.label(), worst, widget.border.x, widget.border.right(), parent.content.x, parent.content.right() });
        }
    }

    /// **A popup: a widget dvui places against the WINDOW**, never inside
    /// its parent — a context or dropdown menu opens at the pointer and is
    /// pushed back inside the window. It is recognised by what it does, since
    /// dvui gives a `FloatingMenu` no name in the capture: it opens its own
    /// subwindow (its children live in a subwindow keyed by its id), and it is
    /// not a panel the editor placed itself (a `ds.glass` panel is a
    /// `Floating` widget, and stays checked). `isPopupName` says which.
    fn opensPopup(self: *const Runner, index: usize) bool {
        const widget = self.widgets()[index];
        if (!isPopupName(widget.name)) return false;
        if (widget.id == 0 or widget.subwindow == widget.id) return false;
        for (self.tree.childrenOf(index)) |child| {
            if (self.widgets()[child].subwindow == widget.id) return true;
        }
        return false;
    }

    /// True when any ancestor is a scroll container.
    fn insideScroll(self: *const Runner, index: usize) bool {
        var walk = self.widgets()[index].parent;
        var guard: usize = 0;
        while (walk) |parent_index| : (guard += 1) {
            if (guard > 64 or parent_index >= self.widgets().len) return false;
            const parent = self.widgets()[parent_index];
            if (isScrollParent(&parent)) return true;
            walk = parent.parent;
        }
        return false;
    }

    /// **overlap** — two siblings of a row or a column do not share pixels.
    fn overlap(self: *Runner) !void {
        for (0..self.widgets().len) |index| {
            const children = self.tree.childrenOf(index);
            if (children.len < 2) continue;
            const direction = orientationOf(self.widgets(), children);
            if (direction != .horizontal and direction != .vertical) continue;
            var step: usize = 1;
            while (step < children.len) : (step += 1) {
                const previous = self.widgets()[children[step - 1]];
                const current = self.widgets()[children[step]];
                if (!previous.visible or !current.visible) continue;
                const area = previous.border.overlapArea(current.border);
                if (area <= 0.25) continue;
                try self.add(.overlap, children[step], &.{ area, current.border.x, previous.border.right() }, "overlaps {s} by {d:.2} square px (starts at {d:.2}, which ends at {d:.2})", .{ previous.label(), area, current.border.x, previous.border.right() });
            }
        }
    }

    /// **snapped** — at a fractional scale, everything that draws a visible edge
    /// lands on a whole physical pixel. A border half a pixel off is a grey
    /// line instead of a black one, and that is most of what "blurry at 175 %"
    /// means.
    fn snapped(self: *Runner) !void {
        if (self.options.snap_above_scale_one and self.frame.scale <= 1 + snap_tolerance) return;
        for (self.widgets(), 0..) |widget, index| {
            if (!drawsAnEdge(&widget, self.tree.childrenOf(index).len)) continue;
            if (!widget.visible or widget.physical.empty()) continue;
            const edges = [_]f32{
                widget.physical.x,
                widget.physical.y,
                widget.physical.right(),
                widget.physical.bottom(),
            };
            const names = [_][]const u8{ "left", "top", "right", "bottom" };
            for (edges, names) |edge, name| {
                const off = edge - @round(edge);
                if (@abs(off) <= snap_tolerance) continue;
                try self.add(.snapped, index, &.{ off, edge }, "{s} edge is at {d:.3} physical px, {d:.3} off the pixel", .{ name, edge, off });
                break;
            }
        }
    }
};

/// Names of the widgets that legitimately hold children outside their content
/// rect. A frame whose scroll area is not one of these reports its rows as
/// overflowing, which is a signal in itself.
pub const scroll_parent_names = [_][]const u8{
    "ScrollAreaWidget",
    "ScrollAreaWidget vbox",
    "ScrollContainer",
    "ScrollBar",
    "Paned",
    "FloatingWindow",
    "Tooltip",
    "MenuWidget",
    "Virtual Parent",
};

/// **The names a popup is captured under**: dvui registers a `FloatingMenu`
/// with no name at all (its `WidgetData` is built without its defaults), a
/// floating window and a tooltip with theirs. A popup is placed against the
/// window, never inside its parent, and dvui records it in its PARENT's
/// subwindow (its children are in its own) — so without this `contained`
/// judged a row menu by the tree list it was opened from, and a menu taller
/// than eight rows "overflowed" the list (the tree's row menu with its tag
/// swatches, 2026-09-24). What is INSIDE a popup is still checked.
pub const popup_names = [_][]const u8{ "", "FloatingMenu", "FloatingWindow", "FloatingTooltip" };

fn isPopupName(name: []const u8) bool {
    for (popup_names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn isScrollParent(widget: *const Widget) bool {
    for (scroll_parent_names) |name| {
        if (std.mem.eql(u8, widget.name, name)) return true;
    }
    return std.mem.indexOf(u8, widget.name, "Scroll") != null;
}

/// A parent that draws a filled shape behind exactly what it holds.
fn isFilledContainer(widget: *const Widget) bool {
    if (std.mem.eql(u8, widget.name, "Button")) return true;
    if (isScrollParent(widget)) return false;
    return widget.background;
}

/// Words that mark a widget as clickable when they appear in its name or tag.
pub const clickable_words = [_][]const u8{ "button", "checkbox", "chip", "toggle", "switch", "radio", "tab" };

/// **Whether the dump can identify `widget` as something a person clicks**: a
/// dvui `Button` or `TextEntry`, or a widget whose name or tag carries one of
/// `clickable_words`. The `hit_target` rule reads it, and so does the keyboard
/// walk (`keyboard_nav_tests.zig`): every widget this answers true for has to
/// be reachable by keys as well as by the pointer.
pub fn isClickable(widget: *const Widget) bool {
    if (std.mem.eql(u8, widget.name, "Button")) return true;
    if (std.mem.eql(u8, widget.name, "TextEntry")) return true;
    for (clickable_words) |word| {
        if (containsIgnoreCase(widget.name, word)) return true;
        if (containsIgnoreCase(widget.tag, word)) return true;
    }
    return false;
}

/// **How much of a label's words are cut off**, logical pixels: what the label
/// asked for less what it was given, both with their margins — the part a dvui
/// label replaces with "…" at its edge. 0 for a widget that is not a label, or
/// in a frame that did not record both sizes.
///
/// `elided` reports this for a label that keeps its own width. A label that
/// EXPANDS across its row is left out of every rule here, because a row may
/// squeeze one on purpose (a path, a branch name, a meta line in a list row);
/// `wordsCut` reports it unless its call site said so (`theme_dvui.oneLine`).
pub fn labelCut(widget: *const Widget) f32 {
    if (!std.mem.eql(u8, widget.name, "Label")) return 0;
    const wanted = widget.min_size orelse return 0;
    const given = widget.margin orelse return 0;
    return @max(0, wanted.w - given.w);
}

/// **How much of a label's words are cut off with "…"**, logical pixels:
/// `labelCut` past `tolerance`, for every label but one its call site drew as
/// words that stay on one line (`theme_dvui.oneLine`, `Widget.may_cut`: a
/// path, a name, a count line). A dvui label never wraps, so words that need
/// more than the row has belong in a text layout (`theme_dvui.words`), and a
/// button whose caption does not fit needs a row that gives it its width. A
/// sentence (`isSentence`) and a button's caption (`insideButton`) are
/// reported even when so marked.
///
/// Until 2026-12-11 only those two were reported at all, so an explanation
/// with no full stop at its end — the conflict sheet's note, cut to "…both
/// sides' changes every…" — passed every check. Not a rule of the lint (the
/// baseline would only grow): the type-scale sweep (`type_scale_tests.zig`)
/// and every blessed surface (`input_sheet_tests.blessTagged`) hold it to
/// zero.
pub fn wordsCut(widgets: []const Widget, widget: *const Widget) f32 {
    const cut = labelCut(widget);
    if (cut <= tolerance) return 0;
    if (isSentence(widget.text) or insideButton(widgets, widget)) return cut;
    if (widget.may_cut) return 0;
    return cut;
}

/// How many times the size of its letters a column has to be for dvui to break
/// its lines between words (`TextLayoutWidget`): ten letters M of the editor's
/// font.
const between_words = 8.7;

/// **Whether a paragraph is left to break inside its words** ("net/work"): it
/// wraps in a column too narrow for dvui to look for a space. `theme_dvui.words`
/// makes the lines of such a column itself, so they are in the text. As
/// `wordsCut` it is no rule of the lint: the tests of the narrow places hold it
/// to none.
pub fn wordsBroken(widget: *const Widget) bool {
    if (!std.mem.eql(u8, widget.name, "TextLayout") or widget.text.len == 0 or widget.text_sizes.len == 0) return false;
    const wanted = widget.min_size orelse return false;
    const given = widget.margin orelse return false;
    if (wanted.w <= given.w + tolerance or widget.content.w > between_words * widget.text_sizes[0]) return false;
    return std.mem.indexOfScalar(u8, widget.text, '\n') == null;
}

/// Words that end a sentence: more than one word, and a full stop, a question
/// or an exclamation at the end. An explanation is written so; a name, a path,
/// a key or a meta line is not.
pub fn isSentence(text: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, text, " ");
    if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, ' ') == null) return false;
    return switch (trimmed[trimmed.len - 1]) {
        '.', '!', '?' => true,
        else => false,
    };
}

/// Whether `widget` is drawn inside a dvui `Button`: its caption.
pub fn insideButton(widgets: []const Widget, widget: *const Widget) bool {
    var at = widget.parent;
    while (at) |index| {
        if (std.mem.eql(u8, widgets[index].name, "Button")) return true;
        at = widgets[index].parent;
    }
    return false;
}

/// Whether a widget draws an edge a person can see out of place: a filled or
/// bordered box, a divider, or an unnamed leaf (which is what an icon is once
/// dvui has captured it — `IconWidget` sets no `Options.name`).
fn drawsAnEdge(widget: *const Widget, child_count: usize) bool {
    if (widget.background) return true;
    if (widget.border.w <= divider_thickness or widget.border.h <= divider_thickness) return true;
    return child_count == 0 and widget.name.len == 0;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        var same = true;
        for (needle, 0..) |wanted, offset| {
            if (std.ascii.toLower(haystack[start + offset]) != std.ascii.toLower(wanted)) {
                same = false;
                break;
            }
        }
        if (same) return true;
    }
    return false;
}

// ─── Reports ────────────────────────────────────────────────────────────────

/// One line per finding, then a count per rule. The line is
/// `file:line: severity: rule: message` — the shape a compiler prints, so an
/// editor can jump to it.
pub fn writeReport(findings: *const Findings, frame: Frame, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (findings.items) |finding| {
        try writer.print("{s}:{d}: {s}: {s}: {s} {s}\n", .{
            finding.src_file,
            finding.src_line,
            finding.severity.text(),
            @tagName(finding.rule),
            finding.widget,
            finding.message,
        });
    }
    const counts = findings.counts();
    try writer.print("\n{s} at scale {d:.2}: {d} finding{s} over {d} widgets\n", .{
        frame.pane,
        frame.scale,
        findings.items.len,
        if (findings.items.len == 1) "" else "s",
        frame.widgets.len,
    });
    for (std.meta.tags(Rule), counts) |rule, count| {
        if (count == 0) continue;
        try writer.print("  {s:<11} {d}\n", .{ @tagName(rule), count });
    }
}

/// The same as JSON: `{"pane":…,"scale":…,"findings":[…],"counts":{…}}`.
pub fn writeReportJson(findings: *const Findings, frame: Frame, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{{\"pane\":{f},\"scale\":{d:.4},\"widgets\":{d},\"findings\":[", .{
        std.json.fmt(frame.pane, .{}),
        frame.scale,
        frame.widgets.len,
    });
    for (findings.items, 0..) |finding, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print(
            "{{\"rule\":\"{s}\",\"severity\":\"{s}\",\"file\":{f},\"line\":{d},\"widget\":{f},\"parent\":{f},\"measured\":[",
            .{
                @tagName(finding.rule),
                @tagName(finding.severity),
                std.json.fmt(finding.src_file, .{}),
                finding.src_line,
                std.json.fmt(finding.widget, .{}),
                std.json.fmt(finding.parent, .{}),
            },
        );
        for (finding.measured[0..finding.measured_len], 0..) |number, slot| {
            if (slot != 0) try writer.writeByte(',');
            try writer.print("{d:.4}", .{number});
        }
        try writer.print("],\"message\":{f}}}", .{std.json.fmt(finding.message, .{})});
    }
    try writer.writeAll("],\"counts\":{");
    const counts = findings.counts();
    var written: usize = 0;
    for (std.meta.tags(Rule), counts) |rule, count| {
        if (count == 0) continue;
        if (written != 0) try writer.writeByte(',');
        try writer.print("\"{s}\":{d}", .{ @tagName(rule), count });
        written += 1;
    }
    try writer.writeAll("}}");
}

// ─── The ratchet ────────────────────────────────────────────────────────────

/// One line of `tests/ui/lint-baseline.json`: a finding **class**, not a
/// finding. Two findings from the same rule at the same source line on the same
/// widget are the same class, counted.
pub const BaselineEntry = struct {
    rule: []const u8,
    file: []const u8,
    line: u32,
    widget: []const u8,
    count: u32,

    pub fn sameClass(self: BaselineEntry, other: BaselineEntry) bool {
        return std.mem.eql(u8, self.rule, other.rule) and
            std.mem.eql(u8, self.file, other.file) and
            self.line == other.line and
            std.mem.eql(u8, self.widget, other.widget);
    }

    /// Sort key: file, line, rule, widget — the order the file is written in.
    pub fn before(self: BaselineEntry, other: BaselineEntry) bool {
        const files = std.mem.order(u8, self.file, other.file);
        if (files != .eq) return files == .lt;
        if (self.line != other.line) return self.line < other.line;
        const rules = std.mem.order(u8, self.rule, other.rule);
        if (rules != .eq) return rules == .lt;
        return std.mem.order(u8, self.widget, other.widget) == .lt;
    }
};

/// Collapse findings into baseline entries, sorted. Allocated from `allocator`
/// (the strings are borrowed from the findings).
pub fn summarise(allocator: std.mem.Allocator, findings: *const Findings) ![]BaselineEntry {
    var list: std.ArrayList(BaselineEntry) = .empty;
    errdefer list.deinit(allocator);
    for (findings.items) |finding| {
        const entry: BaselineEntry = .{
            .rule = @tagName(finding.rule),
            .file = finding.src_file,
            .line = finding.src_line,
            .widget = finding.widget,
            .count = 1,
        };
        var merged = false;
        for (list.items) |*existing| {
            if (existing.sameClass(entry)) {
                existing.count += 1;
                merged = true;
                break;
            }
        }
        if (!merged) try list.append(allocator, entry);
    }
    const items = try list.toOwnedSlice(allocator);
    std.mem.sort(BaselineEntry, items, {}, entryLessThan);
    return items;
}

fn entryLessThan(_: void, left: BaselineEntry, right: BaselineEntry) bool {
    return left.before(right);
}

/// How a measured set of entries differs from the baseline.
pub const Drift = struct {
    /// Classes the baseline does not have, or has fewer of: the UI got worse.
    added: []const BaselineEntry,
    /// Classes the baseline has and the run does not, or has more of: the UI
    /// got better and the baseline must be edited down.
    gone: []const BaselineEntry,

    pub fn clean(self: Drift) bool {
        return self.added.len == 0 and self.gone.len == 0;
    }
};

/// Compare `measured` against `baseline`. Both sides are reported with the
/// COUNT they should have, so a failure message is copy-pasteable into the
/// baseline file. Allocated from `allocator`.
pub fn compareBaseline(
    allocator: std.mem.Allocator,
    measured: []const BaselineEntry,
    baseline: []const BaselineEntry,
) !Drift {
    var added: std.ArrayList(BaselineEntry) = .empty;
    var gone: std.ArrayList(BaselineEntry) = .empty;
    for (measured) |entry| {
        const known = findClass(baseline, entry);
        if (known == null or known.?.count < entry.count) {
            var row = entry;
            row.count = entry.count - (if (known) |value| value.count else 0);
            try added.append(allocator, row);
        }
    }
    for (baseline) |entry| {
        const found = findClass(measured, entry);
        if (found == null or found.?.count < entry.count) {
            var row = entry;
            row.count = entry.count - (if (found) |value| value.count else 0);
            try gone.append(allocator, row);
        }
    }
    return .{ .added = try added.toOwnedSlice(allocator), .gone = try gone.toOwnedSlice(allocator) };
}

fn findClass(list: []const BaselineEntry, wanted: BaselineEntry) ?BaselineEntry {
    for (list) |entry| {
        if (entry.sameClass(wanted)) return entry;
    }
    return null;
}

/// Write entries as the baseline file's array body (one object per line, no
/// enclosing brackets — `writeBaseline` adds those).
pub fn writeEntries(entries: []const BaselineEntry, writer: *std.Io.Writer, indent: []const u8) std.Io.Writer.Error!void {
    for (entries, 0..) |entry, index| {
        try writer.print("{s}{{\"rule\":\"{s}\",\"file\":{f},\"line\":{d},\"widget\":{f},\"count\":{d}}}", .{
            indent,
            entry.rule,
            std.json.fmt(entry.file, .{}),
            entry.line,
            std.json.fmt(entry.widget, .{}),
            entry.count,
        });
        if (index + 1 != entries.len) try writer.writeByte(',');
        try writer.writeByte('\n');
    }
}

/// Parse one pane's array out of a baseline document. The document is
/// `{"panes":{"<pane>@<scale>":[entry, …]}}`; an unknown key answers null so a
/// new pane can be added to the gate before its baseline exists.
pub fn parseBaseline(
    allocator: std.mem.Allocator,
    document: []const u8,
    key: []const u8,
) !?[]BaselineEntry {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, document, .{});
    defer parsed.deinit();
    const panes = parsed.value.object.get("panes") orelse return null;
    const rows = panes.object.get(key) orelse return null;
    var list: std.ArrayList(BaselineEntry) = .empty;
    errdefer list.deinit(allocator);
    for (rows.array.items) |row| {
        try list.append(allocator, .{
            .rule = try allocator.dupe(u8, row.object.get("rule").?.string),
            .file = try allocator.dupe(u8, row.object.get("file").?.string),
            .line = @intCast(row.object.get("line").?.integer),
            .widget = try allocator.dupe(u8, row.object.get("widget").?.string),
            .count = @intCast(row.object.get("count").?.integer),
        });
    }
    const items = try list.toOwnedSlice(allocator);
    std.mem.sort(BaselineEntry, items, {}, entryLessThan);
    return items;
}

/// Free what `parseBaseline` allocated.
pub fn freeBaseline(allocator: std.mem.Allocator, entries: []BaselineEntry) void {
    for (entries) |entry| {
        allocator.free(entry.rule);
        allocator.free(entry.file);
        allocator.free(entry.widget);
    }
    allocator.free(entries);
}

test {
    _ = @import("ui_lint_tests.zig");
}
