//! **Keyboard-only navigation across the editor's panels** (Phase 16,
//! "Accessibility and privacy").
//!
//! Inside one panel, dvui already does the work: every button, chip, checkbox
//! and text field registers a tab stop (`dvui.tabIndexSet`), Tab and Shift+Tab
//! walk them in the order they were drawn, the arrows move to the nearest stop
//! in their direction, and Enter or Space press a focused button. What dvui
//! cannot do is leave the panel: its tab order is per SUBWINDOW, and the
//! inspect drawer and every sheet over the picture are floating subwindows of
//! their own. A person without a pointer could never get into one — or, once a
//! sheet they were in closed, out of the dead subwindow it left behind.
//!
//! This file is those two missing moves:
//!
//!  - **`cycle`** — `F6` / `Shift+F6` (the key every desktop app uses to move
//!    between panes): the next panel, in the order they are stacked, that drew
//!    a tab stop last frame. The base window (the chat, the tool bar, the
//!    picture, the status strip) is always one of them. The keyboard lands where
//!    it last was in that panel, or on its first control.
//!  - **`recover`** — at the top of every frame: when the focused subwindow is
//!    gone (Esc closed the sheet, the drawer slid away), the base window gets
//!    the keyboard back, with whatever it had focused before.
//!
//! Both run from `window_keys.claim`, before any widget draws. The third
//! piece runs after every widget has drawn:
//!
//!  - **`drawRing`** — the focus ring, painted by the editor on whatever the
//!    keyboard is on, in the panel it is in. dvui's own buttons draw a ring;
//!    the design system's checkbox, radio, switch, slider and tabs show focus
//!    as a 10 % state layer and its composer as a 60 %-alpha border (2.0:1
//!    against its rest border), which a person navigating by keys cannot
//!    find. One ring for every stop, in the theme's focus colour (the accent:
//!    7.3–10.8:1 on every surface of both palettes), drawn only while the last
//!    input was a key (`ds.focusVisible`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");

/// Which way `F6` moves.
pub const Direction = enum { next, previous };

/// More panels than the editor ever stacks at once.
const max_panels = 32;

/// **Move the keyboard to the next (or previous) panel that has a control.**
/// `event_num` is the key event's, so any later key events in the same frame
/// go to the new panel.
pub fn cycle(direction: Direction, event_num: ?u16) void {
    const window = dvui.currentWindow();
    var panels: [max_panels]dvui.Id = undefined;
    const count = panelsWithStops(window, &panels);
    if (count == 0) return;
    var at: ?usize = null;
    for (panels[0..count], 0..) |id, index| {
        if (id == window.subwindows.focused_id) at = index;
    }
    const next: usize = switch (direction) {
        .next => if (at) |index| (index + 1) % count else 0,
        .previous => if (at) |index| (index + count - 1) % count else count - 1,
    };
    const target = panels[next];
    dvui.focusSubwindow(target, event_num);
    const panel = window.subwindows.get(target) orelse return;
    if (panel.focused_widget_id != null) return;
    if (firstStop(window, target)) |first| dvui.focusWidget(first, target, event_num);
}

/// **Hand the keyboard back to the base window when its panel is gone.** A
/// sheet closed while it had focus leaves `focused_id` naming a subwindow
/// nobody draws any more, and dvui then routes every key to nothing — Tab
/// included, so the keyboard was dead until somebody clicked.
pub fn recover() void {
    const window = dvui.currentWindow();
    if (window.subwindows.focused() != null) return;
    dvui.focusSubwindow(window.data().id, null);
}

/// **Paint the keyboard's focus ring**, on the focused stop of the focused
/// panel, over everything that panel drew. Call once a frame, after every
/// widget has drawn (the end of `Shell.draw`, of the welcome sheet, of a test
/// scene): the rect is this frame's (`Window.tab_index`), so a stop that
/// scrolled into view this frame is ringed where it now is.
pub fn drawRing() void {
    if (!ds.focusVisible()) return;
    const window = dvui.currentWindow();
    const panel = window.subwindows.focused() orelse return;
    const focused = panel.focused_widget_id orelse return;
    const stop = ringStop(window.tab_index.items, panel.id, focused) orelse return;
    const rect = stop.rect orelse return;
    const scale = dvui.windowNaturalScale();
    const theme = ds.tokens.current;
    const clip = ringClip(rect, stop.clip, window.rect_pixels) orelse return;
    // Into the PANEL's own layer, after its content: a ring drawn in the base
    // window would sit under the drawer or the sheet the stop is on.
    const previous = dvui.subwindowCurrentSet(panel.id, null);
    defer _ = dvui.subwindowCurrentSet(previous.id, previous.rect);
    const previous_clip = dvui.clipGet();
    dvui.clipSet(clip);
    defer dvui.clipSet(previous_clip);
    rect.stroke(dvui.CornerRect.Physical.all(theme.radius_sm * scale), .{
        .thickness = ring_thickness * scale,
        .color = .{ .color = dvui.themeGet().focus },
        .closed = true,
        .after = true,
    });
}

/// **Ring `rect` for the stop `widget`**, once it has registered: a field that is
/// drawn around its words has one edge, not a second one inside it.
pub fn ringAround(widget: dvui.Id, rect: dvui.Rect.Physical) void {
    for (dvui.currentWindow().tab_index.items) |*stop| {
        if (stop.widgetId == widget) stop.rect = rect;
    }
}

/// **Where the ring may draw**, from the stop's rect and the clip it was
/// registered under (its scroll area's viewport). Fully inside that clip: the
/// whole window, so the ring's stroke (which straddles the rect's edge) is
/// never shaved where the stop touches its container. Partly scrolled out:
/// the registered clip, cutting the ring where the viewport ends. Entirely
/// outside it: null — a button scrolled out of the chat rings nothing over the
/// header above it (the clean-account live gate, 2026-09-27).
pub fn ringClip(rect: dvui.Rect.Physical, registered: ?dvui.Rect.Physical, window: dvui.Rect.Physical) ?dvui.Rect.Physical {
    const clip = registered orelse return window;
    const inside = rect.x >= clip.x and rect.y >= clip.y and
        rect.x + rect.w <= clip.x + clip.w and rect.y + rect.h <= clip.y + clip.h;
    if (inside) return window;
    const visible = rect.intersect(clip);
    if (visible.w <= 0 or visible.h <= 0) return null;
    const bounded = clip.intersect(window);
    if (bounded.w <= 0 or bounded.h <= 0) return null;
    return bounded;
}

/// The ring's width, logical pixels — dvui's own focus border's.
pub const ring_thickness: f32 = 2;

/// The rect the stop `widget` in `subwindow` registered this frame, if it
/// registered one.
pub fn ringRect(stops: []const dvui.TabIndex, subwindow: dvui.Id, widget: dvui.Id) ?dvui.Rect.Physical {
    const stop = ringStop(stops, subwindow, widget) orelse return null;
    return stop.rect;
}

/// The stop `widget` in `subwindow` registered this frame, with its rect and
/// the clip it was registered under — null when it registered no usable rect.
pub fn ringStop(stops: []const dvui.TabIndex, subwindow: dvui.Id, widget: dvui.Id) ?dvui.TabIndex {
    for (stops) |stop| {
        if (stop.windowId != subwindow or stop.widgetId != widget) continue;
        const rect = stop.rect orelse return null;
        if (rect.w <= 0 or rect.h <= 0) return null;
        return stop;
    }
    return null;
}

/// Whether the keyboard is in a floating panel (the drawer, a sheet, a menu)
/// rather than the base window.
pub fn inFloatingPanel() bool {
    const window = dvui.currentWindow();
    const focused = window.subwindows.focused() orelse return false;
    return focused.id != window.data().id;
}

/// Whether the keyboard is in the panel whose subwindow is `id`.
pub fn inPanel(id: dvui.Id) bool {
    return dvui.currentWindow().subwindows.focused_id == id;
}

/// The subwindows, bottom to top, that registered at least one tab stop last
/// frame — the base window first. Fills `out`, answers how many.
fn panelsWithStops(window: *dvui.Window, out: *[max_panels]dvui.Id) usize {
    var count: usize = 0;
    for (window.subwindows.stack.items) |panel| {
        if (count == out.len) break;
        const is_base = panel.id == window.data().id;
        if (!is_base and !hasStop(window, panel.id)) continue;
        out[count] = panel.id;
        count += 1;
    }
    return count;
}

fn hasStop(window: *dvui.Window, subwindow: dvui.Id) bool {
    for (window.tab_index_prev.items) |stop| {
        if (stop.windowId == subwindow and !stop.in_focus_group and !stop.tab_group) return true;
    }
    return false;
}

/// The stop Tab would reach first in `subwindow`: the lowest tab index, the
/// earliest drawn among equals.
fn firstStop(window: *dvui.Window, subwindow: dvui.Id) ?dvui.Id {
    var best: ?dvui.TabIndex = null;
    for (window.tab_index_prev.items) |stop| {
        if (stop.windowId != subwindow or stop.in_focus_group or stop.tab_group) continue;
        if (best == null or stop.tabIndex < best.?.tabIndex) best = stop;
    }
    return if (best) |found| found.widgetId else null;
}
