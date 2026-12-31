//! **One frame of the editor's UI, as numbers.**
//!
//! The agent building editor UI should read measurements, not screenshots: a
//! screenshot says "something is off", a dump says *which widget, at which
//! source line, is 6.5 px too far left*. This file turns one real dvui frame
//! into a `ui_lint.Frame` — every widget's id, parent, source line, border and
//! content rects (logical AND physical), min size, gravity, expand and flags —
//! and writes it either as an indented tree (what a person or an agent reads)
//! or as JSON (what a tool reads).
//!
//! **Where the numbers come from.** dvui's own frame capture
//! (`dvui.debug.captureFrame` → `WidgetData.register` → `Debug.CapturedWidget`)
//! records most of it. Four things it does not record are filled in from
//! zigame's side, all of them readable only INSIDE a frame:
//!
//!  - **`min_size`** — `dvui.Window.min_sizes`, keyed by widget id: what the
//!    widget asked for this frame. Without it the `elided` rule cannot exist.
//!  - **tags** — `dvui.Window.tags`, inverted to id → name, so a widget a test
//!    already aims at by tag is named by that tag in the dump.
//!  - **text widths** — `textFor`, a small registry a call site may fill
//!    (`ui_dump.noteTextWidth` / `noteTextBox`) with the text AND how big it
//!    is in its own font, which is what the `clipped` rule reads.
//!  - **one-line labels** — the ids `theme_dvui.oneLine` drew while the frame
//!    was captured (`Widget.may_cut`): words that may end in "…", which
//!    `ui_lint.wordsCut` leaves out unless they are a sentence or a caption.
//!
//! **The margin and the text come from dvui** (since the 2026-09-24 pin): the
//! capture records each widget's margin rect (`rect_margin`, the rect its
//! parent gave it) beside the border, background and content rects, and the
//! text it draws (`label`: a label's string, a text layout's runs — so a text
//! entry's content or placeholder — or an accessibility `label.text`). A
//! registry entry wins over dvui's text, because it may carry a width.
//!
//! **The doors** (docs/TESTING.md → "The UI dump and lint"):
//!
//! ```
//! zigame ui dump <project> [--pane …] [--scale …] [--format tree|json]
//! zigame ui lint <project> [--pane …] [--scale …] [--json]
//! zigame ui shots <project> [--scale …]
//! /ui-dump                      in the chat, at the editor's real scale
//! harness.dumpUi(body, writer, format) / harness.lintUi(body, allocator)
//! ```
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const appearance = @import("appearance.zig");
const ui_lint = @import("ui_lint.zig");
const theme_dvui = @import("theme_dvui.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const chat_pane_mod = @import("chat_pane.zig");
const welcome_mod = @import("welcome.zig");
const context_mod = @import("context.zig");
const window_keys = @import("window_keys.zig");
const tour_mod = @import("tour.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const closing_question = @import("closing_question.zig");
const lane_views_demo = @import("lane_views_demo.zig");
const state_graph_demo = @import("state_graph_demo.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const title_bar = @import("title_bar.zig");
const host_look = @import("host_look.zig");
const ops_mod = @import("../ops/ops.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log_buffer = @import("../ops/log_buffer.zig");

const Harness = harness_mod.Harness;
const Session = ops_mod.Session;
const PreviewPane = preview_pane_mod.PreviewPane;
const ChatPane = chat_pane_mod.ChatPane;
const Shell = @import("shell.zig").Shell;
/// What a capture can fail with beyond the allocator's own errors: the frame
/// dvui was asked to record never happened (nothing armed it, or the window
/// that drew it was not the primary one).
pub const Error = error{NoCapture};

/// How `write` renders a dump.
pub const Format = enum { tree, json };

/// Which part of the shell a dump is about. Every pane is drawn in the SAME
/// frame (the shell's own layout); the pane only selects which subtree is kept,
/// by the source file its root widget came from — no pane needs a `.name` added
/// for this to work.
pub const Pane = enum {
    shell,
    chat,
    preview,
    drawer,
    /// **The welcome sheet** — the one pane that is not part of the shell: it
    /// is what the window shows BEFORE a project is open,
    /// so it is drawn on its own rather than as a subtree of the
    /// two-pane frame (`Run.open` builds a `WelcomeScene` for it).
    welcome,
    /// **The first-launch tour's bubble** over the shell,
    /// on its first step: the shell is drawn exactly as for
    /// `.shell` and the tour is started, so the dump is the bubble's subtree
    /// and the ratchet holds it like any pane.
    tour,
    /// **The lane views**: the preview with three
    /// pretend lanes (`lane_views_demo.uiDumpViews`), so the grid, its labels
    /// and its pictures are measured with no worker running.
    views,
    /// **The state graph sheet** over the shell, on a machine made by hand
    /// (`state_graph_demo.zig`: eight states on two layers, caught mid
    /// cross-fade), so its boxes, pills and band are measured with no project
    /// behind them.
    graph,

    /// The file the pane's outermost widget is created in, or null for the
    /// whole frame.
    pub fn sourceFile(self: Pane) ?[]const u8 {
        return switch (self) {
            .shell => null,
            .chat => "chat_pane.zig",
            .preview => "preview_pane.zig",
            .drawer => "inspect_drawer.zig",
            // The sheet's own root box, not the whole capture: dvui registers
            // its window root inside `Window.begin`, before the harness has
            // said how big the target is, so that widget's rect is the hidden
            // 64x64 SDL window's and a crop to it is meaningless (`Run.shot`).
            .welcome => "welcome.zig",
            .tour => "tour.zig",
            .views => "lane_views.zig",
            .graph => "state_graph_sheet.zig",
        };
    }

    /// Whether this pane is drawn instead of the two-pane shell.
    pub fn isSheet(self: Pane) bool {
        return self == .welcome;
    }
};

/// A captured frame plus the memory its strings live in.
pub const Dump = struct {
    arena: std.heap.ArenaAllocator,
    frame: ui_lint.Frame,

    pub fn deinit(self: *Dump) void {
        self.arena.deinit();
        self.frame = .{};
    }

    /// Lint this dump. The caller owns the findings.
    pub fn lint(self: *const Dump, allocator: std.mem.Allocator, options: ui_lint.Options) !ui_lint.Findings {
        return ui_lint.lint(allocator, self.frame, options);
    }
};

// ─── The text registry ──────────────────────────────────────────────────────

/// Widget text a call site chose to record, so a dump can show it. Fixed size
/// and process-global: it is a debugging aid, and one that must never allocate
/// inside a frame. Nothing in the editor fills it today (every lint rule is
/// written to work without text); it exists so a call site CAN, one line at a
/// time, without waiting on a dvui pin bump.
var text_registry: [256]struct { id: u64 = 0, text: [48]u8 = @splat(0), len: u8 = 0, width: f32 = 0, height: f32 = 0 } = @splat(.{});
var text_count: usize = 0;

/// Remember what a widget shows. Call it right after the widget draws, with the
/// same id (`widget.data().id.asU64()`).
pub fn noteText(id: u64, text: []const u8) void {
    noteTextBox(id, text, 0, 0);
}

/// …and how wide that text is, in LOGICAL pixels, **in the font the widget
/// draws it in**. The width is what makes a text rule possible at all: the lint
/// is pure arithmetic over a dump and cannot measure a glyph, so the call site —
/// which has the font in its hand — measures once and writes the answer down.
///
/// A width of 0 means "not measured"; `ui_lint.clipped` skips those rather than
/// guessing.
///
///   const font = options.fontGet();
///   ui_dump.noteTextWidth(entry.data().id.asU64(), shown, font.textSize(shown).w);
pub fn noteTextWidth(id: u64, text: []const u8, width: f32) void {
    noteTextBox(id, text, width, 0);
}

/// **The whole box the text needs**, width and height, in the font the widget
/// draws it in and measured OF THAT WIDGET'S CONTENT RECT — so an inset the
/// widget hands to a child is part of the number, because dvui's capture cannot
/// see one (docs/TESTING.md → "the glyphs").
///
/// The height half exists because a line box can be cut off at the BOTTOM and
/// every rule here was about width. dvui sizes a single-line `TextEntryWidget`
/// from `Options.min_sizeM(…, 1)`, which is measured with the THEME's body font
/// and then capped (`max_size_content = min_size_content`), while the caller's
/// own `.font` arrives in the same `override` — too late to change the box. The
/// welcome sheet's folder field was a 14.30 px line box drawn in a 16.90 px
/// font, so the descenders of `C:\games\MyGame` were sliced off and every rule
/// in `ui_lint.zig` called the layout perfect (2026-09-06).
///
/// Either number may be 0 for "not measured"; `ui_lint.clipped` skips those.
///
///   const box = options.fontGet().textSize(shown);
///   ui_dump.noteTextBox(entry.data().id.asU64(), shown, box.w + 2 * pad_x, box.h + 2 * pad_y);
pub fn noteTextBox(id: u64, text: []const u8, width: f32, height: f32) void {
    // ⚠ **Overwrite, never append twice for one widget.** This is called from
    // a DRAW, so it runs every frame the field is on screen; appending would
    // fill 256 slots in a couple of seconds, stop recording, and then answer
    // every lookup with the oldest value it ever saw. Keyed by id, the registry
    // is bounded by the number of fields the editor draws.
    var row = for (text_registry[0..text_count]) |*existing| {
        if (existing.id == id) break existing;
    } else blk: {
        if (text_count == text_registry.len) return;
        const fresh = &text_registry[text_count];
        text_count += 1;
        break :blk fresh;
    };
    row.id = id;
    const length = @min(text.len, row.text.len);
    @memcpy(row.text[0..length], text[0..length]);
    row.len = @intCast(length);
    row.width = width;
    row.height = height;
}

/// Forget every recorded text, and every label `theme_dvui.oneLine` marked as
/// one that may be cut (a dump starts from empty registries).
pub fn clearText() void {
    text_count = 0;
    theme_dvui.clearOneLines();
}

fn textFor(id: u64) []const u8 {
    for (text_registry[0..text_count]) |*row| {
        if (row.id == id) return row.text[0..row.len];
    }
    return "";
}

fn textWidthFor(id: u64) f32 {
    for (text_registry[0..text_count]) |*row| {
        if (row.id == id) return row.width;
    }
    return 0;
}

fn textHeightFor(id: u64) f32 {
    for (text_registry[0..text_count]) |*row| {
        if (row.id == id) return row.height;
    }
    return 0;
}

// ─── Capture ────────────────────────────────────────────────────────────────

/// What `captureAfterDraw` may be narrowed by.
pub const CaptureOptions = struct {
    /// Which pane the dump is about (its name goes in the header; its source
    /// file selects the subtree).
    pane: Pane = .shell,
    /// Physical pixels per logical pixel of the frame being read.
    scale: f32 = 1,
};

/// Read the frame dvui has just built. **Call between `body.draw()` and
/// `Harness.close()`**: the widget list is complete once the panes have drawn,
/// and `min_sizes`/`tags` may only be read while a window is current.
///
/// The caller must have armed the capture before the frame began
/// (`dvui.debug.captureFrame()`); `captureUi` does the whole dance.
pub fn captureAfterDraw(
    allocator: std.mem.Allocator,
    window: *dvui.Window,
    options: CaptureOptions,
) !Dump {
    const captured = dvui.debug.lastCapture() orelse return error.NoCapture;
    return build(allocator, window, captured.widgets.items, options);
}

fn build(
    allocator: std.mem.Allocator,
    window: *dvui.Window,
    nodes: []const dvui.Debug.CapturedWidget,
    options: CaptureOptions,
) !Dump {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    const scale = if (options.scale > 0) options.scale else 1;

    // id → position in `nodes`, so a parent can be found by id.
    var positions: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer positions.deinit(scratch);
    try positions.ensureTotalCapacity(scratch, @intCast(nodes.len + 1));
    for (nodes, 0..) |node, index| {
        const key = node.id.asU64();
        if (!positions.contains(key)) positions.putAssumeCapacity(key, index);
    }

    // Tags, inverted: dvui keys them by name, a dump wants them by widget.
    var tags: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    defer tags.deinit(scratch);
    var tag_iterator = window.tags.iterator();
    while (tag_iterator.next()) |entry| {
        try tags.put(scratch, entry.value_ptr.id.asU64(), entry.key_ptr.*);
    }

    var widgets = try scratch.alloc(ui_lint.Widget, nodes.len);
    for (nodes, 0..) |node, index| {
        const id = node.id.asU64();
        const parent_id = node.parent_id.asU64();
        const parent: ?usize = if (parent_id == id) null else positions.get(parent_id);
        const depth: u16 = if (parent) |slot| widgets[slot].depth + 1 else 0;
        widgets[index] = .{
            .id = id,
            .parent = parent,
            .depth = depth,
            .name = if (node.name) |name| try scratch.dupe(u8, name) else "",
            .tag = if (tags.get(id)) |name| try scratch.dupe(u8, name) else "",
            // A call site's own record wins (it may carry a width); else what
            // dvui saw the widget draw.
            .text = try scratch.dupe(u8, if (textFor(id).len > 0) textFor(id) else node.label orelse ""),
            .text_width = textWidthFor(id),
            .text_height = textHeightFor(id),
            .text_sizes = try scratch.dupe(f32, node.textSizes()),
            .src_file = std.fs.path.basename(node.src_file),
            .src_fn = node.src_fn,
            .src_line = node.src_line,
            .border = toLogical(node.rect_border, scale),
            .margin = toLogical(node.rect_margin, scale),
            .content = toLogical(node.rect_content, scale),
            .background_rect = toLogical(node.rect_background, scale),
            .physical = .{
                .x = node.rect_border.x,
                .y = node.rect_border.y,
                .w = node.rect_border.w,
                .h = node.rect_border.h,
            },
            .min_size = if (dvui.minSizeGet(node.id)) |size| .{ .w = size.w, .h = size.h } else null,
            .may_cut = theme_dvui.drewOneLine(id),
            .expand = expandOf(node.expand),
            .gravity_x = node.gravity.x,
            .gravity_y = node.gravity.y,
            .subwindow = node.subwindow_id.asU64(),
            .background = node.background,
            .focused = node.focused,
            .active = node.active,
            .visible = node.visible,
            .color_text = .{ node.color_text.r, node.color_text.g, node.color_text.b, node.color_text.a },
            .color_fill = .{ node.color_fill.r, node.color_fill.g, node.color_fill.b, node.color_fill.a },
        };
        // ⚠ **The window root's captured rect is stale.** dvui registers it
        // inside `Window.begin`, from whatever the backend last reported — for
        // the pane harness that is the hidden 64x64 SDL window, and the real
        // size is assigned right afterwards (`pane_test_harness.open`). Left
        // alone, every top-level box "overflows its parent" by the width of the
        // window and `contained` reports the shell itself. The window's rect IS
        // `rect_pixels` by definition (`Window.windowRectScale`), so say so.
        if (parent == null) {
            const real = window.rect_pixels;
            widgets[index].physical = .{ .x = real.x, .y = real.y, .w = real.w, .h = real.h };
            widgets[index].border = toLogical(real, scale);
            widgets[index].margin = widgets[index].border;
            widgets[index].content = widgets[index].border;
            widgets[index].background_rect = widgets[index].border;
        }
    }

    if (options.pane.sourceFile()) |file| widgets = try subtree(scratch, widgets, file);

    return .{
        .arena = arena,
        .frame = .{ .pane = @tagName(options.pane), .scale = scale, .widgets = widgets },
    };
}

fn toLogical(rect: dvui.Rect.Physical, scale: f32) ui_lint.Rect {
    return .{ .x = rect.x / scale, .y = rect.y / scale, .w = rect.w / scale, .h = rect.h / scale };
}

fn expandOf(expand: dvui.Options.Expand) ui_lint.Expand {
    return switch (expand) {
        .none => .none,
        .horizontal => .horizontal,
        .vertical => .vertical,
        .both => .both,
        .ratio => .ratio,
    };
}

/// The subtree rooted at the first widget whose source file is `file`, with the
/// parent indexes and depths rebased. Answers the whole list when no widget
/// matches, so `--pane chat` on a frame that drew no chat is an empty dump
/// rather than a lie.
fn subtree(allocator: std.mem.Allocator, widgets: []ui_lint.Widget, file: []const u8) ![]ui_lint.Widget {
    var root: ?usize = null;
    for (widgets, 0..) |widget, index| {
        if (std.mem.eql(u8, widget.src_file, file)) {
            root = index;
            break;
        }
    }
    const start = root orelse return widgets[0..0];

    const keep = try allocator.alloc(bool, widgets.len);
    defer allocator.free(keep);
    @memset(keep, false);
    keep[start] = true;
    // Pre-order: a parent always comes before its children, so one pass marks
    // every descendant.
    for (widgets, 0..) |widget, index| {
        if (index <= start) continue;
        if (widget.parent) |parent| keep[index] = keep[parent];
    }

    const mapping = try allocator.alloc(usize, widgets.len);
    defer allocator.free(mapping);
    var kept: usize = 0;
    for (keep, 0..) |wanted, index| {
        if (!wanted) continue;
        mapping[index] = kept;
        kept += 1;
    }
    const out = try allocator.alloc(ui_lint.Widget, kept);
    const base_depth = widgets[start].depth;
    var slot: usize = 0;
    for (keep, 0..) |wanted, index| {
        if (!wanted) continue;
        out[slot] = widgets[index];
        out[slot].depth -= base_depth;
        out[slot].parent = if (index == start) null else mapping[widgets[index].parent.?];
        slot += 1;
    }
    return out;
}

// ─── Writing ────────────────────────────────────────────────────────────────

/// Write a dump in either form.
pub fn write(dump: *const Dump, writer: *std.Io.Writer, format: Format) std.Io.Writer.Error!void {
    return switch (format) {
        .tree => writeTree(dump, writer),
        .json => writeJson(dump, writer),
    };
}

/// **The tree.** One line per widget, dense on purpose:
///
/// ```
/// <depth> <indent><label> <fn>@<file>:<line> [m=<margin>] b=<border> [c=<content>] [min=…] [g=…] [e=…] <fav> ["text" [px=…]] [p=…]
/// ```
///
/// `m`, `b` and `c` are LOGICAL pixels (x,y,w,h) to two decimals; `p` is the
/// border rect in PHYSICAL pixels and is printed only when the scale is not 1
/// (at 1 they are the same numbers). `m` — the rect the widget was given,
/// margin included — is omitted when the widget has no margin, `c` when the
/// content rect equals the border rect, `min` when the widget asked for
/// nothing, `g` when the gravity is the default 0,0 and `e` when it does not
/// expand. The flags are `f`ocused, `a`ctive, `v`isible, with `-` for each one
/// that is off. The quoted text is what the widget shows, when it shows any,
/// and `px=` the font sizes it was drawn in (logical; one per size a text
/// layout's runs used); `one-line` marks a label drawn through
/// `theme_dvui.oneLine`, the one kind `ui_lint.wordsCut` lets end in "…".
pub fn writeTree(dump: *const Dump, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const frame = dump.frame;
    try writer.print(
        "# zigame ui dump — pane={s} scale={d:.2} widgets={d}\n",
        .{ frame.pane, frame.scale, frame.widgets.len },
    );
    try writer.writeAll(
        "# depth label fn@file:line m=margin b=border(logical x,y,w,h) c=content min=w,h g=gx,gy e=expand fav \"text\" px=font sizes one-line p=border(physical)\n",
    );
    const show_physical = @abs(frame.scale - 1) > 0.001;
    for (frame.widgets) |widget| {
        try writer.print("{d:>2} ", .{widget.depth});
        var indent: u16 = 0;
        while (indent < widget.depth) : (indent += 1) try writer.writeByte(' ');
        if (widget.tag.len > 0) {
            try writer.print("#{s} ", .{widget.tag});
        } else if (widget.name.len > 0) {
            try writer.print("{s} ", .{widget.name});
        } else {
            try writer.writeAll("· ");
        }
        try writer.print("{s}@{s}:{d}", .{ widget.src_fn, widget.src_file, widget.src_line });
        if (widget.margin) |margin| {
            if (!sameRect(margin, widget.border)) {
                try writer.print(" m={d:.2},{d:.2},{d:.2},{d:.2}", .{ margin.x, margin.y, margin.w, margin.h });
            }
        }
        try writer.print(" b={d:.2},{d:.2},{d:.2},{d:.2}", .{
            widget.border.x,
            widget.border.y,
            widget.border.w,
            widget.border.h,
        });
        if (!sameRect(widget.border, widget.content)) {
            try writer.print(" c={d:.2},{d:.2},{d:.2},{d:.2}", .{
                widget.content.x,
                widget.content.y,
                widget.content.w,
                widget.content.h,
            });
        }
        if (widget.min_size) |size| {
            if (size.w != 0 or size.h != 0) try writer.print(" min={d:.2},{d:.2}", .{ size.w, size.h });
        }
        if (widget.gravity_x != 0 or widget.gravity_y != 0) {
            try writer.print(" g={d:.2},{d:.2}", .{ widget.gravity_x, widget.gravity_y });
        }
        if (widget.expand != .none) try writer.print(" e={s}", .{@tagName(widget.expand)});
        if (widget.background) try writer.writeAll(" bg");
        try writer.print(" {s}{s}{s}", .{
            if (widget.focused) "f" else "-",
            if (widget.active) "a" else "-",
            if (widget.visible) "v" else "-",
        });
        if (widget.text.len > 0) {
            try writer.print(" \"{s}\"", .{widget.text});
            if (widget.text_width > 0) try writer.print(" tw={d:.2}", .{widget.text_width});
            if (widget.text_height > 0) try writer.print(" th={d:.2}", .{widget.text_height});
            for (widget.text_sizes, 0..) |size, position| {
                try writer.print("{s}{d}", .{ if (position == 0) " px=" else ",", size });
            }
            if (widget.may_cut) try writer.writeAll(" one-line");
        }
        if (show_physical) {
            try writer.print(" p={d:.2},{d:.2},{d:.2},{d:.2}", .{
                widget.physical.x,
                widget.physical.y,
                widget.physical.w,
                widget.physical.h,
            });
        }
        try writer.writeByte('\n');
    }
}

fn sameRect(left: ui_lint.Rect, right: ui_lint.Rect) bool {
    return @abs(left.x - right.x) < 0.005 and @abs(left.y - right.y) < 0.005 and
        @abs(left.w - right.w) < 0.005 and @abs(left.h - right.h) < 0.005;
}

/// **The JSON.** dvui's own shape (a nested tree with `children`), augmented
/// with `tag`, `text`, `min_size`, the logical rects (`margin` — the rect the
/// widget was given, margin included, or null when the frame did not record
/// one — `border`, `content`, `background_rect`) and the depth, and
/// `"may_cut":true` on a label drawn through `theme_dvui.oneLine`.
pub fn writeJson(dump: *const Dump, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const frame = dump.frame;
    try writer.print("{{\"pane\":{f},\"scale\":{d:.4},\"count\":{d},\"widgets\":[", .{
        std.json.fmt(frame.pane, .{}),
        frame.scale,
        frame.widgets.len,
    });
    var written: usize = 0;
    for (frame.widgets, 0..) |widget, index| {
        if (widget.parent != null) continue;
        if (written != 0) try writer.writeByte(',');
        try writeJsonNode(frame, index, writer);
        written += 1;
    }
    try writer.writeAll("]}");
}

fn writeJsonNode(frame: ui_lint.Frame, index: usize, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const widget = frame.widgets[index];
    try writer.print(
        "{{\"id\":{d},\"depth\":{d},\"name\":{f},\"tag\":{f},\"text\":{f},\"src\":{{\"file\":{f},\"fn\":{f},\"line\":{d}}}",
        .{
            widget.id,
            widget.depth,
            std.json.fmt(widget.name, .{}),
            std.json.fmt(widget.tag, .{}),
            std.json.fmt(widget.text, .{}),
            std.json.fmt(widget.src_file, .{}),
            std.json.fmt(widget.src_fn, .{}),
            widget.src_line,
        },
    );
    if (widget.margin) |margin| {
        try writeJsonRect(writer, "margin", margin);
    } else {
        try writer.writeAll(",\"margin\":null");
    }
    try writeJsonRect(writer, "border", widget.border);
    try writeJsonRect(writer, "content", widget.content);
    // `background_rect`, not `background`: the boolean below already owns that
    // name, and a duplicate key is valid to some JSON readers (Python keeps the
    // last) and an error to others — Zig's parser refuses it outright.
    try writeJsonRect(writer, "background_rect", widget.background_rect);
    try writeJsonRect(writer, "physical", widget.physical);
    if (widget.min_size) |size| {
        try writer.print(",\"min_size\":{{\"w\":{d:.2},\"h\":{d:.2}}}", .{ size.w, size.h });
    } else {
        try writer.writeAll(",\"min_size\":null");
    }
    try writer.print(
        ",\"expand\":\"{s}\",\"gravity\":{{\"x\":{d:.2},\"y\":{d:.2}}},\"subwindow\":{d},\"background\":{},\"focused\":{},\"active\":{},\"visible\":{}",
        .{
            @tagName(widget.expand),
            widget.gravity_x,
            widget.gravity_y,
            widget.subwindow,
            widget.background,
            widget.focused,
            widget.active,
            widget.visible,
        },
    );
    try writer.print(",\"color_text\":\"#{x:0>2}{x:0>2}{x:0>2}{x:0>2}\",\"color_fill\":\"#{x:0>2}{x:0>2}{x:0>2}{x:0>2}\"", .{
        widget.color_text[0], widget.color_text[1], widget.color_text[2], widget.color_text[3],
        widget.color_fill[0], widget.color_fill[1], widget.color_fill[2], widget.color_fill[3],
    });
    if (widget.text_sizes.len > 0) {
        try writer.writeAll(",\"text_sizes\":[");
        for (widget.text_sizes, 0..) |size, position| {
            if (position != 0) try writer.writeByte(',');
            try writer.print("{d}", .{size});
        }
        try writer.writeByte(']');
    }
    if (widget.may_cut) try writer.writeAll(",\"may_cut\":true");
    try writer.writeAll(",\"children\":[");
    var written: usize = 0;
    for (frame.widgets, 0..) |child, child_index| {
        if (child.parent != index) continue;
        if (written != 0) try writer.writeByte(',');
        try writeJsonNode(frame, child_index, writer);
        written += 1;
    }
    try writer.writeAll("]}");
}

fn writeJsonRect(writer: *std.Io.Writer, name: []const u8, rect: ui_lint.Rect) std.Io.Writer.Error!void {
    try writer.print(",\"{s}\":{{\"x\":{d:.2},\"y\":{d:.2},\"w\":{d:.2},\"h\":{d:.2}}}", .{
        name,
        rect.x,
        rect.y,
        rect.w,
        rect.h,
    });
}

// ─── The harness doors ──────────────────────────────────────────────────────

/// Draw one more frame of `body` with dvui's capture armed and read it back.
/// The frame is drawn as any other, so the caller should have settled first.
///
/// ⚠ **`dvui.debug` is a process-global that only a PRIMARY window may drive**
/// (`Window.begin`: `if (self.is_primary) dvui.debug.reset(gpa)`), and the
/// harness's window is deliberately not one — `gpu/hud_dvui.zig` clears the
/// flag so a HUD overlay drawn beside the editor's real window cannot reset the
/// editor's debug state. Without the flip below the capture is armed, nothing
/// records into it, and the dump comes back `error.NoCapture`. So the flag is
/// raised for exactly this one frame and put back afterwards; `Debug.deinit` is
/// a primary window's job and stays the primary window's job.
pub fn captureUi(
    allocator: std.mem.Allocator,
    harness: *Harness,
    body: anytype,
    options: CaptureOptions,
) !Dump {
    const window = harness.window();
    const was_primary = window.is_primary;
    window.is_primary = true;
    defer window.is_primary = was_primary;
    dvui.debug.captureFrame();
    defer releaseCaptures(window.gpa);
    // The dump is of ONE frame, so the text registry is of one frame too: a
    // width left over from a field that has since been retyped, resized or
    // scrolled away is exactly the kind of number `clipped` must not report.
    clearText();
    try harness.open();
    body.draw();
    var dump = captureAfterDraw(allocator, window, .{
        .pane = options.pane,
        .scale = if (options.scale > 0) options.scale else harness.naturalScale(),
    }) catch |err| {
        harness.close() catch {};
        return err;
    };
    errdefer dump.deinit();
    try harness.close();
    return dump;
}

/// Drop every captured frame AND the list that held them. `clearCaptures`
/// alone keeps the `frames` array's capacity, which only a primary window's
/// `Debug.deinit` would ever free â and the harness's window is not one, so a
/// dump would leak 192 bytes per run and a test allocator would say so.
fn releaseCaptures(gpa: std.mem.Allocator) void {
    dvui.debug.clearCaptures(gpa);
    dvui.debug.frames.deinit(gpa);
    dvui.debug.frames = .empty;
}

/// `captureUi` + `write`.
pub fn dumpUi(
    harness: *Harness,
    body: anytype,
    writer: *std.Io.Writer,
    format: Format,
    options: CaptureOptions,
) !void {
    var dump = try captureUi(harness.allocator, harness, body, options);
    defer dump.deinit();
    try write(&dump, writer, format);
}

/// `captureUi` + `ui_lint.lint`. The caller owns the findings AND needs the
/// frame to print them, so the dump comes back too.
/// What `lintUi` answers with. **Named**, not anonymous: two functions that
/// each spell `struct { dump: Dump, findings: Findings }` declare two
/// unrelated types, so `Harness.lintUi` could not return what this one gave it
/// and nothing could call either (found 2026-09-05, the first test that tried).
pub const LintResult = struct {
    dump: Dump,
    findings: ui_lint.Findings,
};

pub fn lintUi(
    allocator: std.mem.Allocator,
    harness: *Harness,
    body: anytype,
    options: CaptureOptions,
) !LintResult {
    var dump = try captureUi(allocator, harness, body, options);
    errdefer dump.deinit();
    const findings = try dump.lint(allocator, .{});
    return .{ .dump = dump, .findings = findings };
}

// ─── The scene the panes are drawn in ───────────────────────────────────────

/// The shell's layout over a real `Session`, exactly as `gate7_tests.zig` lays
/// it out and for the same reason: a pane measured outside the frame it lives
/// in is measured in a window it never has.
pub const Scene = struct {
    allocator: std.mem.Allocator,
    session: *Session,
    preview: PreviewPane,
    chat: ChatPane,
    ctx: context_mod.Context,
    ratio: f32 = split_ratio,
    now: f64 = 1.0,
    /// Between two pictures of the window. A slow computer owes the game more
    /// than one step in it.
    frame_seconds: f64 = Session.fixed_dt,
    /// **Render the 3-D scene into the preview's texture**, the way
    /// `Shell.renderPreview` does between the settle and the visible pass. Off
    /// by default: most fixtures want the cheap "preparing preview…"
    /// placeholder, and a real render in the picture makes a fixture depend on
    /// the GPU driver as well as on the layout. Turned on for the one fixture
    /// that has to show the floating chrome OVER something
    /// (`tests/ui/drawer_live@1.75.png`).
    live_preview: bool = false,
    /// **The same, from the GAME's own camera** — which is what a 2-D project
    /// is about: a top-down scene is framed by its orthographic camera, and its
    /// HUD `Label`s land where the player sees them rather than where an editor
    /// fly camera happens to be looking. Implies `live_preview`.
    ///
    /// It exists so a test can ask about the picture the PLAYER gets:
    /// `chrome_tests.zig` renders the top-down template through it and probes
    /// the corner where `Pickups: 0 / 3` is drawn.
    live_preview_2d: bool = false,
    /// With `.when_drawn` a frame that the harness only measures (`Harness.drawn`) keeps the picture it has, once
    /// there is one of the pane's size: where the GPU is the CPU, the world costs far more than the layout. For a
    /// test that asks nothing of the renderer in between.
    renders: enum { every_frame, when_drawn } = .every_frame,
    harness: *const Harness,
    /// **Claim the `.window` chords at the top of the frame**, as
    /// `shell.Shell.draw` does (`window_keys.claim`), so a test can press
    /// `Ctrl+P`, `Ctrl+.` or `Ctrl+F5` through this scene. Off by default: a
    /// dump never presses a key, and a test written against a scene that
    /// ignored those chords keeps the behaviour it was written against.
    claim_window_keys: bool = false,
    /// **Which of the editor's two passes `draw` is**, for a test that drives
    /// the real loop's frame (`game.zig`): the layout pass, then the world's
    /// step and the picture's render, then the visible pass. `.only` is one
    /// pass that does it all, which is what every dump draws.
    pass: enum { only, settle, visible } = .only,
    /// **The title bar over the panes**, with a port and an agent of its own,
    /// for a picture of the whole window. Off for a dump, whose panes are
    /// measured from the window's edge.
    title_bar: bool = false,
    /// **The first-launch tour**, drawn over both panes after them exactly as
    /// `shell.Shell.draw` does, with `/tour` and the F1 button starting it.
    /// Closed unless a test (or `Pane.tour`) starts it.
    tour: tour_mod.Tour = .{},
    /// What the shell writes into `editor.json` when a tour ends
    /// (`tour.remember`), kept here so a scenario can read it.
    tour_done: bool = false,
    /// **Open the sheets the chat asked for**, as `Shell.update` does between
    /// frames (`Shell.handOverSheets`), so `/settings` typed into the composer
    /// opens `/settings`. Off by default, like the chords above.
    hand_over: bool = false,
    /// A close that could not save, and its dialog over the frame, as the
    /// shell's.
    closing: closing_question.Question = .{},

    /// The chat column's share of the width, as the shell's default.
    pub const split_ratio: f32 = 0.30;

    /// Build both panes over `session` (which the caller owns and keeps alive),
    /// on the heap, where they are made and stay: `destroy` ends them. **There
    /// is no `init` that returns a `Scene`:** it is half a megabyte, and in a
    /// Debug build each call that hands one back keeps a copy of its own on the
    /// stack, which took a test ten megabytes and more.
    pub fn create(allocator: std.mem.Allocator, harness: *Harness, session: *Session) !*Scene {
        const self = try allocator.create(Scene);
        errdefer allocator.destroy(self);
        try self.initInPlace(allocator, harness, session);
        return self;
    }

    pub fn destroy(self: *Scene) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    /// `create` for a scene that has its place already: written straight to
    /// where it stays (`PreviewPane.initInPlace` says why). `deinit` ends it.
    pub fn initInPlace(self: *Scene, allocator: std.mem.Allocator, harness: *Harness, session: *Session) !void {
        self.* = .{
            .allocator = allocator,
            .harness = harness,
            .session = session,
            .preview = undefined,
            .chat = try ChatPane.initDemo(allocator, session),
            .ctx = .{
                // Never dereferenced here: the two calls that would are camera
                // gestures, and a dump makes none (`gate7_tests.zig` says the
                // same).
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
        self.preview.initInPlace(
            allocator,
            harness.device.device,
            harness.device.queue,
            harness.device.instance,
            &harness.overlay.renderer,
            session,
        );
    }

    pub fn deinit(self: *Scene) void {
        self.preview.deinit();
        self.chat.deinit();
    }

    /// Open the inspect drawer on one entity, so `--pane drawer` has fields to
    /// measure rather than an empty panel. The first NAMED entity of the scene:
    /// the world iterates in load order, so on a template project that is the
    /// same entity every run.
    pub fn openDrawer(self: *Scene) void {
        self.preview.drawer.state.open = true;
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            if (self.session.world.getName(entity) == null) continue;
            self.preview.drawer.state.selection.set(entity);
            return;
        }
    }

    /// The shell's frame, minus the title bar (which needs an OS window).
    ///
    /// The window frame IS drawn (`title_bar.windowRoot`, as `shell.Shell.draw`
    /// does): it is two hairlines and a padding, so every edge inside both
    /// panes is measured from it — a dump without it measures a layout the
    /// editor does not have. Always focused: the OS focus flag is the one
    /// thing a headless frame cannot know, and the unfocused state differs only
    /// in the inner ring's alpha, which moves no edge. Its edge is the one a
    /// restored window gets on the system pictured (`title_bar.edgeFor`): none
    /// on macOS, where the OS draws it.
    pub fn draw(self: *Scene) void {
        const Window = struct {
            scene: *Scene,
            pub fn draw(window: @This()) void {
                window.scene.drawWindow();
            }
        };
        self.closing.over(Window{ .scene = self });
    }

    fn rendersNow(self: *const Scene) bool {
        if (!self.live_preview and !self.live_preview_2d) return false;
        if (self.renders == .every_frame or self.harness.drawn) return true;
        const target = self.preview.scene.target orelse return true;
        const place = self.preview.content_rect orelse return true;
        return @as(f32, @floatFromInt(target.width)) != @round(place.w) or @as(f32, @floatFromInt(target.height)) != @round(place.h);
    }

    fn drawWindow(self: *Scene) void {
        // Before the frame, like the editor's own loop: the preview reads the
        // rect its LAST draw measured, so the first frames still show the
        // placeholder and the picture appears once the target exists.
        if (self.live_preview_2d) self.preview.scene.active_camera = .game;
        if (self.pass != .only) self.ctx.settle_pass = self.pass == .settle;
        const draws_world = self.rendersNow();
        switch (self.pass) {
            .settle => {},
            // In the one pass the picture comes before the steps (`endFrame`).
            .only => if (draws_world) self.preview.renderScene(&self.ctx) catch {},
            .visible => if (draws_world) self.preview.drawFrame(&self.ctx) catch {} else self.preview.endFrame(),
        }
        var root = title_bar.windowRoot(@src(), true, title_bar.edgeFor(host_look.system, true, false));
        if (self.claim_window_keys) window_keys.claim(&self.ctx, &self.chat, &self.preview, root.data());
        // Photo mode (F11; docs/RENDERING.md → "Capture"), as `Shell.draw`
        // draws it: the picture alone at the window's size — no chat, no
        // split — and the window chords above still run, so F11 brings the
        // panes back.
        if (self.preview.photo_mode) {
            self.preview.draw(&self.ctx);
            root.deinit();
            self.endFrame();
            return;
        }
        self.tour.claimKeys(&self.ctx, self.preview.keepsKeys(&self.ctx));
        if (self.title_bar) self.drawTitleBar();
        // The SAME snapping the real shell lays itself out with
        // (`shell.Shell.draw`): a dump of a layout the editor does not have
        // measures the wrong thing, and the pane boundary is the number every
        // edge in both panes is built on.
        // …and the same CLAMP: both panes keep their minimum width
        // (`Shell.clampRatio`), which a 1400-pixel window never tests and a
        // bigger interface does — 30 % of a 933-logical-pixel editor at 150 %
        // is a 280-pixel chat, narrower than the shell ever draws it.
        const total = root.data().contentRect().w;
        self.ratio = layout.snapSplitRatio(Shell.clampRatio(split_ratio, total), total, Shell.handle_size, dvui.windowNaturalScale());
        var panes = dvui.paned(@src(), .{
            .direction = .horizontal,
            .collapsed_size = 0,
            .split_ratio = &self.ratio,
            .handle_size = Shell.handle_size,
        }, .{ .expand = .both, .background = false });
        self.ctx.composer_empty = self.chat.composerIsEmpty() and !self.tour.caret_lent;
        if (panes.showFirst()) self.chat.draw(&self.ctx);
        if (panes.showSecond()) self.preview.draw(&self.ctx);
        const panes_rect = panes.data().rectScale().r;
        panes.deinit();
        // The tour over both panes, then the keyboard's focus ring
        // (`Shell.draw`'s order).
        self.tour.draw(tour_mod.Anchors.read(panes_rect, self.preview.viewport_rect));
        _ = tour_mod.remember(&self.tour, &self.tour_done);
        keyboard_focus.drawRing();
        root.deinit();

        // What `Shell.update` does between two frames, where no window is
        // current: what asks dvui for something there does it in the next one.
        const window = dvui.current_window;
        dvui.current_window = null;
        if (self.hand_over) Shell.handOverSheets(&self.chat, &self.preview);
        self.tour.follow(&self.chat, &self.preview);
        dvui.current_window = window;
        self.endFrame();
    }

    fn drawTitleBar(self: *Scene) void {
        var agent_clicked = false;
        // As `Shell.agentCaption` says it where none runs.
        const none_runs = switch (self.chat.mode) {
            .live => |agent| agent.status != .starting and agent.status != .ready,
            .demo => false,
        };
        title_bar.draw(&self.ctx, self.session.project.manifest().name, &.{
            .{ .text = "MCP :4141", .mono = true },
            .{
                .text = if (none_runs) "Agent: none" else "Claude · Opus",
                .dim = none_runs,
                .icon = ds.Source.namedIcon("bot", ds.icons.bot),
                .tag = chat_model_picker.caption_tag,
                .clicked = &agent_clicked,
            },
        });
        // As `Shell.drawTitleBar` answers them.
        if (agent_clicked) self.chat.toggleAgentPicker(title_bar.pressable_caption);
        if (title_bar.takeSettingsPress()) self.preview.toggleSettings();
    }

    /// The editor's own frame loop (`game.runEditorWith`): one frame of
    /// wall time folded into the session, so the time controls a test
    /// presses run a quarter (or four times) the steps, as they do live.
    fn endFrame(self: *Scene) void {
        // The world steps between the two passes, never after the second.
        if (self.pass == .visible) return;
        _ = self.preview.advanceFrame(self.frame_seconds);
        if (self.pass == .only) self.preview.endFrame();
        self.now += self.frame_seconds;
        self.ctx.now = self.now;
    }
};

/// **The welcome sheet as a measurable body** (`Pane.welcome`): the window
/// before any project is open. It is not a subtree of the shell — the two panes
/// do not exist yet — so it is a body of its own.
///
/// ⚠ **Sandboxed on purpose.** The real sheet reads this user's recent-project
/// list and fills its Location field with this machine's projects folder, so a
/// dump of the real one would differ on every machine and a committed fixture
/// could never match. It is pointed at a recent file that cannot exist and
/// given a fixed location, and the title bar is left out exactly as `Scene`
/// leaves it out (the harness has no OS window).
pub const WelcomeScene = struct {
    sheet: welcome_mod.Welcome,
    ctx: context_mod.Context,

    /// The Location field's contents in a dump. A literal, not this machine's
    /// projects folder: a fixture must be the same picture everywhere.
    pub const fixed_location = "~/zigame";
    /// The home `~` stands for: a literal, not this machine's, and long on
    /// purpose. A test runner's own home is long enough to wrap a line that
    /// names it, so a dump that read the real one measured a different sheet
    /// on every machine; this one is longer than any line the sheet has room
    /// for, at every scale (the welcome cards test checks that it is).
    pub const fixed_home = "/home/a-long-folder-name-the-home-sits-under/a-second-long-folder-under-it/a-third-long-folder-under-that/a-fourth-for-a-runner-that-nests-its-homes-deeply/one-more-past-that/player";
    /// A recent-list file that does not exist, so the list is empty and the
    /// "Recent projects" card shows its own empty state.
    pub const no_recent_file = "\x00none";
    /// The version the header names in a dump: a literal, not this build's, so
    /// a release's version bump never moves a fixture.
    pub const fixed_version = "1.0.0";

    pub fn init(allocator: std.mem.Allocator) WelcomeScene {
        var sheet = welcome_mod.Welcome.init(allocator, blocking_io.io(), .{
            .create = .{ .git = false },
            .recent_file = no_recent_file,
            .location = fixed_location,
            .home = fixed_home,
            // The page with the most on it. The first page of somebody who has opened
            // nothing is one button (`welcome_first_tests.zig` measures it).
            .page = .new_project,
        });
        sheet.shown_version = fixed_version;
        return .{
            .sheet = sheet,
            .ctx = .{
                // Never dereferenced: `drawSheet` is passed `false` for the
                // title bar, and the only other use is the folder picker, which
                // needs a click to reach.
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
    }

    pub fn deinit(self: *WelcomeScene) void {
        self.sheet.deinit();
    }

    pub fn draw(self: *WelcomeScene) void {
        self.sheet.drawSheet(&self.ctx, false);
    }
};

/// Everything `zigame ui …` needs for one pane at one scale: a harness, a
/// session and a settled scene. The caller owns the session.
pub const Run = struct {
    harness: Harness,
    /// On the heap: a run is handed on by value, and its two panes are half a
    /// megabyte.
    scene: *Scene,
    /// The body drawn instead of `scene` when the pane is a sheet
    /// (`Pane.isSheet`). Null for the four shell panes.
    welcome: ?WelcomeScene = null,
    /// The machine the `graph` pane's sheet shows (`state_graph_demo.zig`).
    graph_demo: ?*state_graph_demo.Shown = null,
    pane: Pane,

    /// Settling frames before anything is measured. dvui's layout is two-pass
    /// (a widget's rect is its min size from the PREVIOUS frame), the drawer
    /// slides out over `slide_seconds`, and the preview's first frames build
    /// its scene — twenty-four frames is past all three.
    pub const settle_frames: usize = 24;

    /// `scale` is physical pixels per logical pixel. The LOGICAL window stays
    /// `window_width x window_height` at every scale — the editor is the same
    /// size, the pixel grid under it is finer — so the dump at 1.0 and the dump
    /// at 1.75 describe the same layout and can be compared line by line.
    /// Which of the editor's two layouts to measure. **The preview's toolbar
    /// only exists while the pointer is over the picture** (`drawOverlay` fades
    /// it out `overlay_linger_seconds` after the pointer leaves), so a
    /// resting dump measures fourteen widgets and says nothing about the eight
    /// buttons a person spends the session looking at.
    pub const State = enum { rest, hover };

    /// Everything a run may be asked to measure besides the pane.
    pub const Options = struct {
        /// The DISPLAY's scale: physical pixels per logical pixel before the
        /// person's interface size. The render target is the logical window
        /// times this.
        scale: f32 = 1,
        /// **The interface size on top of it**, per cent
        /// (`appearance.zig`, Settings → Appearance). The target
        /// stays the same number of physical pixels — the person's window did
        /// not change — so a bigger interface is a SMALLER logical window:
        /// 1400 × 860 at 150 % is 933 × 573, which is what has to still lay
        /// out.
        ui_scale_percent: u16 = appearance.default_ui_scale_percent,
        /// Which palette the panes draw with.
        theme: appearance.Theme = .standard,
        state: State = .rest,
        /// **The game's picture in the preview** (`Scene.live_preview`): the
        /// scene rendered into the preview's texture every frame, as the
        /// running editor does, instead of "preparing preview…". Off by
        /// default, as for every fixture; on for a picture of anything that
        /// sits over the game's picture (`zigame ui shots --live`). It is set
        /// before the run settles, which outlasts the preview's resize
        /// debounce, so the first frame a caller captures has the picture.
        live_preview: bool = false,
        /// The window, in logical pixels.
        window: [2]u32 = .{ window_width, window_height },
    };

    pub fn open(
        allocator: std.mem.Allocator,
        session: *Session,
        pane: Pane,
        scale: f32,
        state: State,
    ) !Run {
        return openWith(allocator, session, pane, .{ .scale = scale, .state = state });
    }

    /// `open`, with the interface size and the theme as well.
    pub fn openWith(
        allocator: std.mem.Allocator,
        session: *Session,
        pane: Pane,
        options: Options,
    ) !Run {
        const scale = options.scale;
        const state = options.state;
        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(options.window[0])) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(options.window[1])) * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = scale;
        // What `game.runEditorWith` does between frames with the person's
        // `editor.json` (`appearance.apply`); the harness folds the content
        // scale into its natural scale the way `Window.begin` does.
        harness.window().content_scale = appearance.factor(options.ui_scale_percent);
        if (options.theme != .standard) appearance.installTheme(harness.window(), options.theme);
        errdefer if (options.theme != .standard) restoreStandardTheme();
        // A dump and a fixture must be the same on a busy machine as on an idle
        // one, and dvui's animations run on the wall clock.
        harness.fixed_clock = true;
        // ⚠ **The log ring is process-global and the status strip draws it.**
        // Run after any test that logged an error and the preview's strip reads
        // "3 errors" in red where it read "no errors" in grey - different
        // pixels, possibly a different width, from something that has nothing
        // to do with this pane. Start from an empty ring.
        log_buffer.clear();
        const scene = try Scene.create(allocator, &harness, session);
        errdefer scene.destroy();
        scene.live_preview = options.live_preview;
        if (pane == .drawer) scene.openDrawer();
        if (pane == .tour) scene.tour.start();
        if (pane == .views) scene.preview.lane_views = try lane_views_demo.uiDumpViews(allocator, session.io, session.project.root);
        var run: Run = .{
            .harness = harness,
            .scene = scene,
            .welcome = if (pane.isSheet()) WelcomeScene.init(allocator) else null,
            .pane = pane,
        };
        errdefer if (run.graph_demo) |shown| shown.destroy(allocator);
        if (pane == .graph) try run.openGraphDemo();
        try run.settle(settle_frames);
        if (state == .hover) {
            try run.hoverPreview();
            try run.settle(settle_frames);
        }
        return run;
    }

    /// **Open the state graph sheet on the demo machine**
    /// (`state_graph_demo.zig`), made the first time and kept until `deinit`:
    /// the `graph` pane, and a sweep that opens every sheet in turn.
    pub fn openGraphDemo(self: *Run) !void {
        if (self.graph_demo == null) self.graph_demo = try state_graph_demo.Shown.create(self.scene.allocator);
        self.scene.preview.openStateGraph(null);
        self.scene.preview.state_graph_sheet.fixed = self.graph_demo.?.fixed();
    }

    /// The body this run draws: the sheet when the pane is one, the shell
    /// otherwise. One function so `settle`, `capture` and `shot` can never
    /// disagree about which of them it is.
    fn body(self: *Run) Body {
        if (self.welcome) |*sheet| return .{ .welcome = sheet };
        return .{ .shell = self.scene };
    }

    /// A pointer to whichever body is being measured.
    const Body = union(enum) {
        shell: *Scene,
        welcome: *WelcomeScene,

        pub fn draw(self: Body) void {
            switch (self) {
                inline else => |live| live.draw(),
            }
        }
    };

    /// Park the pointer in the middle of the preview and leave it there, so the
    /// overlay bar is drawn (and stays drawn: the fade counts from the last
    /// pointer event, and the harness's clock only moves when a frame does).
    fn hoverPreview(self: *Run) !void {
        const rect = self.scene.preview.content_rect orelse return;
        if (rect.w <= 0 or rect.h <= 0) return;
        try self.harness.open();
        try self.harness.moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.scene.draw();
        try self.harness.close();
    }

    pub fn deinit(self: *Run) void {
        const allocator = self.scene.allocator;
        if (self.welcome) |*sheet| sheet.deinit();
        self.scene.destroy();
        // After the scene: its sheet points into the demo until then.
        if (self.graph_demo) |shown| shown.destroy(allocator);
        // The design system's tokens are a process global: a high-contrast run
        // must not leave the next test drawing in its palette.
        if (appearance.installed()) |theme| {
            if (theme != .standard) restoreStandardTheme();
        }
        self.harness.deinit();
    }

    /// Draw this run's body once, inside a frame the caller opened — for a
    /// test that injects its own events (the keyboard walk).
    pub fn drawBody(self: *Run) void {
        self.body().draw();
    }

    pub fn settle(self: *Run, frames: usize) !void {
        const drawn = self.body();
        for (0..frames) |_| {
            try self.harness.open();
            drawn.draw();
            try self.harness.close();
        }
    }

    pub fn capture(self: *Run, allocator: std.mem.Allocator) !Dump {
        var drawn = self.body();
        return captureUi(allocator, &self.harness, &drawn, .{
            .pane = self.pane,
            .scale = self.harness.naturalScale(),
        });
    }

    /// The pane as pixels: one captured frame, read back and **cropped to the
    /// pane's own rect**. Cropping is the difference between a fixture and a
    /// screenshot — an uncropped "chat" shot is the whole shell, so it fails
    /// whenever the preview changes and says nothing about the chat.
    ///
    /// The crop comes from the same capture the dump does, so the picture and
    /// the numbers are the same frame.
    pub fn shot(self: *Run, allocator: std.mem.Allocator) !Shot {
        const drawn = self.harness.drawn;
        defer self.harness.drawn = drawn;
        const live = self.body();
        try self.harness.drawPicture(live);
        var dump = try self.capture(allocator);
        defer dump.deinit();
        const full = try self.harness.readback(allocator);
        errdefer allocator.free(full);
        // The whole window for the shell, and NOT its root widget's rect: dvui
        // registers the window root inside `Window.begin`, before the harness
        // has told it how big the target is, so the root's captured rect is the
        // hidden 64x64 SDL window's. Every other pane's root is a widget the
        // panes themselves drew, and its rect is real.
        if (self.pane == .shell or dump.frame.widgets.len == 0) {
            return .{ .pixels = full, .width = self.harness.width, .height = self.harness.height };
        }
        const rect = dump.frame.widgets[0].physical;
        const cropped = try crop(allocator, full, self.harness.width, self.harness.height, rect);
        allocator.free(full);
        return cropped;
    }
};

/// A rendered pane: tightly packed RGBA8, rows top to bottom.
pub const Shot = struct {
    pixels: []u8,
    width: u32,
    height: u32,

    /// What the picture comparison takes (`image/compare.zig`).
    pub fn picture(self: Shot) @import("../image/compare.zig").Picture {
        return .{ .pixels = self.pixels, .width = self.width, .height = self.height };
    }

    pub fn deinit(self: *Shot, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

/// Cut `rect` (physical pixels) out of a full-window readback, clamped to it.
pub fn crop(
    allocator: std.mem.Allocator,
    pixels: []const u8,
    width: u32,
    height: u32,
    rect: ui_lint.Rect,
) !Shot {
    const left: u32 = @intFromFloat(@max(0, @floor(rect.x)));
    const top: u32 = @intFromFloat(@max(0, @floor(rect.y)));
    const right: u32 = @min(width, @as(u32, @intFromFloat(@max(0, @ceil(rect.right())))));
    const bottom: u32 = @min(height, @as(u32, @intFromFloat(@max(0, @ceil(rect.bottom())))));
    if (right <= left or bottom <= top) {
        return .{ .pixels = try allocator.dupe(u8, pixels), .width = width, .height = height };
    }
    const out_width = right - left;
    const out_height = bottom - top;
    const out = try allocator.alloc(u8, @as(usize, out_width) * out_height * 4);
    var row: u32 = 0;
    while (row < out_height) : (row += 1) {
        const source = (@as(usize, top + row) * width + left) * 4;
        @memcpy(out[@as(usize, row) * out_width * 4 ..][0 .. out_width * 4], pixels[source..][0 .. out_width * 4]);
    }
    return .{ .pixels = out, .width = out_width, .height = out_height };
}

/// The window a headless pane run is measured in, in LOGICAL pixels — the same
/// numbers `gate7_tests.zig` drives the panes at, so the two agree about where
/// everything is. The render target is this times the scale.
pub const window_width: u32 = 1400;
pub const window_height: u32 = 860;

/// The scales every pane is dumped, linted and photographed at: 1 (the number
/// the layout is written in) and 1.75 (a person's display).
pub const scales = [_]f32{ 1.0, 1.75 };

/// How many finding CLASSES `/ui-dump` names in its chat note before it says
/// "and N more". Enough to act on, short enough to stay one card.
const note_findings: usize = 12;

/// `<pane>@<scale>` — the key a baseline entry and a fixture file are named by.
pub fn keyFor(buffer: []u8, pane: Pane, scale: f32) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}@{d:.2}", .{ @tagName(pane), scale }) catch buffer[0..0];
}

/// `<pane>@<scale>x<interface>` — the key of a run at an interface size other
/// than 100 % (`shell@1.75x1.25`); exactly `keyFor` at 100 %, so every key the
/// baseline already has keeps its name.
pub fn keyForSized(buffer: []u8, pane: Pane, scale: f32, ui_scale_percent: u16) []const u8 {
    if (ui_scale_percent == appearance.default_ui_scale_percent) return keyFor(buffer, pane, scale);
    return std.fmt.bufPrint(buffer, "{s}@{d:.2}x{d:.2}", .{ @tagName(pane), scale, appearance.factor(ui_scale_percent) }) catch buffer[0..0];
}

/// **The interface sizes every pane is also linted at** (Phase 16,
/// "Accessibility"): 150 % on a 1.0 display — the biggest logical squeeze a
/// person at 1.0 is likely to pick, 933 × 573 logical — and 125 % on the
/// 1.75 display, where the natural scale becomes 2.1875 and every
/// edge has to land on a pixel grid no display ships with.
pub const sized_runs = [_]SizedRun{
    .{ .scale = 1.0, .ui_scale_percent = 150 },
    .{ .scale = 1.75, .ui_scale_percent = 125 },
};

/// One display scale with one interface size on top of it.
pub const SizedRun = struct { scale: f32, ui_scale_percent: u16 };

/// Put the standard palette back after a run drew in another one.
fn restoreStandardTheme() void {
    ds.init(appearance.tokensFor(.standard));
    appearance.forget();
}

// ─── Fixtures ───────────────────────────────────────────────────────────────

/// Write a rendered pane as a PNG, making the folder if it is not there.
pub fn writeShot(allocator: std.mem.Allocator, image: Shot, path: []const u8) !void {
    const bytes = try png.encodeRgba(allocator, image.width, image.height, image.pixels);
    defer allocator.free(bytes);
    if (std.fs.path.dirname(path)) |parent| {
        std.Io.Dir.cwd().createDirPath(blocking_io.io(), parent) catch {};
    }
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
}

// ─── The live editor's `/ui-dump` ───────────────────────────────────────────

/// `/ui-dump` in the chat: arm dvui's capture, and write the dump out two
/// frames later at the editor's REAL scale.
///
/// Two frames, not one: dvui fills the capture during the frame AFTER the one
/// that armed it, and the list is only complete once that frame has ended. So
/// the read happens at the top of the next frame, where `min_sizes` and `tags`
/// still hold the captured frame's values (dvui's tracking maps drop an entry
/// only after a frame that did not use it).
pub const LiveDump = struct {
    /// Which capture we are waiting for, or null when idle.
    waiting_for: ?u64 = null,
    /// How many dumps this session has written (the file name's number).
    written: u32 = 0,

    /// Where a dump lands inside a project.
    pub const directory = ".zigame/ui";

    pub fn arm(self: *LiveDump) void {
        dvui.debug.captureFrame();
        // Same reason as `captureUi`: the frame about to be recorded writes its
        // own texts, and nothing older belongs in the dump.
        clearText();
        self.waiting_for = dvui.debug.capture_seq + 1;
    }

    /// Call once at the top of a frame. Writes `frame-<n>.tree` and
    /// `frame-<n>.json` under `<project>/.zigame/ui` and answers the note to
    /// show, or null while nothing is pending. The note is allocated from
    /// `allocator`.
    pub fn poll(
        self: *LiveDump,
        allocator: std.mem.Allocator,
        window: *dvui.Window,
        project_root: []const u8,
    ) !?[]u8 {
        const wanted = self.waiting_for orelse return null;
        // ⚠ **Not while the capture is still being filled.** `poll` runs at the
        // top of the chat pane's draw, which is INSIDE the frame dvui is
        // recording: `lastCapture()` already exists and already carries the
        // wanted index, but it holds only the handful of widgets registered
        // before this pane — so reading it here writes a dump of the shell's
        // outermost two boxes and nothing else. `capturing` is true exactly
        // between `Window.begin` and `endRendering` of the captured frame.
        if (dvui.debug.capturing) return null;
        const captured = dvui.debug.lastCapture() orelse return null;
        if (captured.index < wanted) return null;
        self.waiting_for = null;
        defer releaseCaptures(window.gpa);

        const scale = window.natural_scale;
        var dump = try build(allocator, window, captured.widgets.items, .{ .pane = .shell, .scale = scale });
        defer dump.deinit();

        self.written += 1;
        var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const folder = try std.fmt.bufPrint(&name_buffer, "{s}/{s}", .{ project_root, directory });
        std.Io.Dir.cwd().createDirPath(blocking_io.io(), folder) catch {};

        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();

        var tree_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tree_path = try std.fmt.bufPrint(&tree_path_buffer, "{s}/frame-{d}.tree", .{ folder, self.written });
        try writeToFile(allocator, tree_path, &dump, .tree);
        var json_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const json_path = try std.fmt.bufPrint(&json_path_buffer, "{s}/frame-{d}.json", .{ folder, self.written });
        try writeToFile(allocator, json_path, &dump, .json);

        // **Name the findings, do not just count them.** A live frame is the one
        // thing a headless dump cannot produce — the real DPI, the real window
        // size, the title bar that needs an OS window — so it routinely reports
        // findings `zigame ui lint` never sees, and "24 lint findings" with no
        // list is a number nobody can act on (seen on the live drive at 175 %:
        // 24 live against the headless shell's 6). The classes go in the note;
        // the whole list is in the `.tree` beside it.
        var note: std.Io.Writer.Allocating = .init(allocator);
        errdefer note.deinit();
        const writer = &note.writer;
        try writer.print(
            "{d} widgets at scale {d:.2} → {s}/frame-{d}.tree (+ .json); {d} lint finding{s}.",
            .{
                dump.frame.widgets.len,
                scale,
                directory,
                self.written,
                findings.items.len,
                if (findings.items.len == 1) "" else "s",
            },
        );
        if (findings.items.len > 0) {
            const classes = try ui_lint.summarise(allocator, &findings);
            defer allocator.free(classes);
            const shown = @min(classes.len, note_findings);
            for (classes[0..shown]) |entry| {
                try writer.print("\n  {s}:{d} {s} ({s} x{d})", .{
                    entry.file,
                    entry.line,
                    entry.rule,
                    entry.widget,
                    entry.count,
                });
            }
            if (classes.len > shown) try writer.print("\n  …and {d} more class(es)", .{classes.len - shown});
        }
        return try note.toOwnedSlice();
    }
};

fn writeToFile(allocator: std.mem.Allocator, path: []const u8, dump: *const Dump, format: Format) !void {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try write(dump, &buffer.writer, format);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = buffer.written() });
}

test {
    _ = @import("ui_dump_tests.zig");
    _ = @import("ui_lint_gate_tests.zig");
    _ = @import("ui_shots_tests.zig");
}
