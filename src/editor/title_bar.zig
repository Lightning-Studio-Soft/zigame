//! The client-side title bar both window states share: the accent dot, the
//! `zigame` wordmark, what is open, right-aligned captions and the window
//! controls. It also re-registers the OS drag strip every settle pass, so the
//! area the user can grab always matches the bar that was drawn.
//!
//! `shell.zig` draws it with the project name and the MCP / agent captions;
//! `welcome.zig` with "Welcome" and none.
//!
//! **On macOS the window controls are the Mac's own**:
//! AppKit draws
//! close, minimise and zoom at the top LEFT of a title bar it has been asked
//! to make invisible (`platform/macos_window.zig`), so this bar draws none of
//! its own and starts to the right of them (`native_window_buttons`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const Context = @import("context.zig").Context;
const layout = @import("layout.zig");
const platform = @import("../platform/window_sdl3.zig");
const shortcuts = @import("shortcuts.zig");
const host_look = @import("host_look.zig");
const window_corners = @import("../gpu/window_corners.zig");

/// One right-aligned readout, drawn as a `ds.pill` — the chrome's unit of
/// "state you are told", as opposed to state you press. `dim` renders it as an
/// off state ("MCP off", "Agent: none"): a neutral wash instead of the accent.
pub const Caption = struct {
    text: []const u8,
    dim: bool = false,
    /// Numbers that change (a port, a model name) go in the mono family so the
    /// pill stops twitching as digits change width.
    mono: bool = false,
    /// A leading glyph, built at the call site because `ds.Source.namedIcon`
    /// wants a comptime name and this struct is filled at runtime.
    icon: ?ds.Source = null,
    /// **A readout you can press** (the agent's, which opens the agent and
    /// model picker): its tag, and where a click is reported. Its rect is a
    /// hole in the drag region, as the window buttons are.
    tag: ?[]const u8 = null,
    clicked: ?*bool = null,
};

/// The rect the pressable caption took this frame (window logical
/// coordinates), for a popover to hang under; null when there was none.
pub var pressable_caption: ?dvui.Rect = null;

/// Height of the bar in logical pixels. On macOS it is the height of AppKit's
/// own compact title bar, which lies (invisible) over this one: the OS's
/// window buttons are centred in THAT, so only an equal height puts them on
/// this bar's centre line.
pub const height: f32 = if (platform.native_window_buttons) 40 else 36;

/// Whether the OS draws close, minimise and zoom (macOS) instead of this bar.
pub const native_window_buttons = platform.native_window_buttons;

/// Where the OS's buttons end, in logical pixels from the window's left edge,
/// until `installChrome` has asked the window (and in a test, which has no
/// window): AppKit's own layout in the compact unified title bar, measured on
/// macOS 26 (close at 12 pt, the three 60 pt wide).
pub const native_buttons_default_extent: f32 = 72;

/// The same, as AppKit last reported it for the real window.
pub var native_buttons_extent: f32 = native_buttons_default_extent;

/// The gap between the OS's buttons and the bar's first glyph.
pub const native_buttons_gap: f32 = 12;

/// How far the bar's TEXT is lifted where the OS's round buttons are its
/// neighbours, in logical pixels. A label is centred by its line box, and in
/// Geist Medium at 13 px the lowercase band of "zigame" sits 1.16 px below
/// that box's middle (the whole ink, i's dot to g's tail, 1.02 px; capitals
/// 0.00 — measured from the font's own tables): beside a circle on the centre
/// line the word reads low, which is what a person saw on the first live
/// look (2026-11-12). One pixel is two physical ones on a Mac's display.
pub const text_optical_lift: f32 = if (native_window_buttons) 1 else 0;

/// The tag on the wordmark, so a test can read where it was put.
pub const wordmark_tag = "chrome.wordmark";

/// Draw the bar. `subject` is what is open (a project name, or "Welcome");
/// pass an empty string for none.
pub fn draw(ctx: *Context, subject: []const u8, captions: []const Caption) void {
    const theme = ds.tokens.current;
    pressable_caption = null;
    var bar = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        // The window controls end the row and bring their own inset; where the
        // OS draws them (at the left) the last pill needs the bar's padding.
        .padding = .{ .x = theme.space_md, .w = if (native_window_buttons) theme.space_md else theme.space_2xs },
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        // ⚠ **Snapped**, and the live drive is the only thing that could catch
        // it: a bare `1` is 1.75 physical pixels at 175 %, so the bar came out
        // 37 logical / 64.75 physical and EVERYTHING under it — the paned, both
        // panes, the checkpoint strip, its buttons — started on a three-quarter
        // pixel. Eight `snapped` findings in the chat column, from one border,
        // invisible to `zigame ui lint` because the harness has no OS window and
        // therefore never draws this bar (2026-09-05).
        .border = ds.paddingEach(0, 0, ds.hairline(ds.pixelScale()), 0),
        .color_border = .{ .color = theme.border_subtle },
    });
    const bar_rect = bar.data().rectScale().r;

    // Room for the OS's own window buttons, which AppKit draws over this bar.
    // Snapped up, so everything after it starts on a physical pixel.
    if (native_window_buttons) {
        const room = layout.snapUp(@max(0, native_buttons_extent + native_buttons_gap - theme.space_md - theme.space_sm));
        var lights = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = room, .h = 0 }, .tag = native_buttons_tag });
        lights.deinit();
    }

    // ⚠ **An `icon_sm` glyph, not an 8 px box.** A centred child lands on a
    // half physical pixel unless its height and its row's share their PARITY:
    // the bar's content is 36 logical = 63 physical at 175 %, and an 8 px dot is
    // 14 — even against odd, so it sat at y = 28.5. `icon_sm` (12 → 21) is odd,
    // which is one of the reasons the editor's icon scale is 12/16/20,
    // and it is also what the approved
    // chrome page draws here.
    ds.icon(@src(), ds.Source.namedIcon("app_mark", ds.icons.circle))
        .style(.accent)
        .size(.sm)
        .gravityY(0.5)
        .draw();
    // A bottom margin of twice the lift: the centred box grows downwards by
    // it, so its text rises by the lift (`text_optical_lift`).
    const lift: dvui.Rect = .{ .h = 2 * text_optical_lift };
    dvui.labelNoFmt(@src(), "zigame", .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_primary },
        .gravity_y = 0.5,
        .margin = lift,
        .tag = wordmark_tag,
    });
    if (subject.len > 0) {
        dvui.labelNoFmt(@src(), "·", .{}, .{ .color_text = .{ .color = theme.text_ghost }, .gravity_y = 0.5, .margin = lift });
        dvui.labelNoFmt(@src(), subject, .{}, .{
            .color_text = .{ .color = theme.text_secondary },
            .gravity_y = 0.5,
            .margin = lift,
        });
    }

    ds.spacer(@src());

    for (captions, 0..) |caption, index| {
        // ⚠ `ds.Pill` has no `gravityY` builder yet, and a pill is FIXED at
        // `chrome_pill_height` (24) inside a 36 px bar — so without this wrapper
        // it sits at the top of the row instead of on its centre line. Listed
        // for the design system; the wrapper is what centres it meanwhile.
        // ⚠ Centred by a snapped MARGIN, not by gravity: a 24 px pill is 42
        // physical at 175 % inside a 63-physical row, and half of the 21 px
        // remainder is a half pixel. Rounding the top margin down puts the pill
        // on the grid and leaves the extra physical pixel underneath, where no
        // edge follows it.
        const inset = layout.snapDown(@max(0, (height - theme.chrome_pill_height) / 2));
        var wrap = dvui.box(@src(), .{}, .{
            .id_extra = index,
            .margin = .{ .y = inset },
        });
        // A pressable caption is the pill inside a borderless button.
        var press: dvui.ButtonWidget = undefined;
        if (caption.tag != null) {
            press.init(@src(), .{}, .{ .id_extra = index, .tag = caption.tag, .padding = .{}, .margin = .{}, .border = .{}, .background = false });
            press.processEvents();
        }
        var readout = ds.pill(@src(), caption.text)
            .tone(if (caption.dim) .neutral else .accent)
            .mono(caption.mono)
            .idExtra(index);
        if (caption.icon) |asset| readout = readout.iconSource(asset);
        readout.draw();
        if (caption.tag != null) {
            if (press.clicked()) if (caption.clicked) |flag| {
                flag.* = true;
            };
            pressable_caption = logicalRect(press.data().rectScale().r);
            press.deinit();
        }
        wrap.deinit();
    }

    // **Settings**: beside the window's own buttons, on every screen that has
    // this bar. What a press does is the screen's (`takeSettingsPress`).
    {
        const wrap = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
        defer wrap.deinit();
        if (ds.iconButton(@src(), "settings", ds.icons.settings).tag(settings_tag).draw()) settings_pressed = true;
        var chord_buffer: [32]u8 = undefined;
        var tip_buffer: [64]u8 = undefined;
        const chord = shortcuts.chordText(&chord_buffer, .toggle_settings);
        ds.tooltip(@src(), wrap.data().borderRectScale().r).text(std.fmt.bufPrint(&tip_buffer, "Settings ({s})", .{chord}) catch "Settings").draw();
    }

    // `space_2xs`, not `space_3xs`: 2 px is off the 4 px grid the lint measures
    // sibling gaps against, and a 28 px control in a 63-physical row centres
    // exactly (63 − 49 = 14), so gravity is right here.
    //
    // **The window controls are the OS decoration's, drawn by us.** The window
    // is borderless (there is no other way to have our own title bar without
    // the OS stacking one above it), so minimise and maximise are
    // `ds.windowChrome`'s; close stays the editor's, because it owns the frame
    // loop and whatever has to be saved first. Each is TAGGED so the rect it
    // just took can be read back and cut out of the drag region below — or a
    // click on close would move the window instead of closing it.
    //
    // On macOS they are the OS's own, at the left: nothing is drawn here and
    // no hole is cut, and AppKit sends their clicks where it always does (its
    // close button arrives as the same quit event `requestClose` pushes).
    if (!native_window_buttons) {
        var controls = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .gravity_y = 0.5 });
        if (ds.iconButton(@src(), "minimize", ds.icons.minus).tag(minimise_tag).draw()) {
            ds.windowChrome.minimise();
        }
        const maximized = ds.windowChrome.maximised();
        const maximise_icon = if (maximized) ds.icons.minimize_2 else ds.icons.square;
        if (ds.iconButton(@src(), "maximize", maximise_icon).tag(maximise_tag).draw()) {
            ds.windowChrome.toggleMaximise();
        }
        if (ds.iconButton(@src(), "close", ds.icons.x).variant(.ghost_danger).tag(close_tag).draw()) {
            ctx.window.requestClose();
        }
        controls.deinit();
    }
    bar.deinit();

    // **The whole declaration, once the row has been laid out.** Resize borders
    // beat the title bar (or a corner drags but never resizes), buttons beat
    // the drag region, everything else stays normal and the widgets under it
    // keep their clicks — that order is `ds.windowChrome.classify`'s, and its
    // own tests hold it. Declare nothing and the resize borders still work, so
    // a frame that misses this never leaves the window stuck at one size.
    declared = if (native_window_buttons) .{
        .drag = logicalRect(bar_rect),
        .button_count = 0,
    } else .{
        .drag = logicalRect(bar_rect),
        .buttons = .{
            taggedRect(minimise_tag),
            taggedRect(maximise_tag),
            taggedRect(close_tag),
        },
    };
    declared.caption = pressable_caption;
    declared.settings = taggedRect(settings_tag);
    if (ctx.settle_pass) ds.windowChrome.declare(declared.regions());
}

/// Width of the invisible resize border along every edge of the window, in
/// logical pixels. Under 6 it is a fight to grab; over 8 it starts stealing
/// clicks from the content behind it.
pub const resize_margin: f32 = 6;

/// Tags on the three caption buttons, so `draw` can read back the rects it just
/// laid out and cut them out of the drag region.
pub const minimise_tag = "chrome.minimise";
pub const maximise_tag = "chrome.maximise";
pub const close_tag = "chrome.close";
/// The settings button's.
pub const settings_tag = "chrome.settings";

/// Whether the settings button was pressed since this was last asked: the
/// screen under the bar opens its Settings.
pub fn takeSettingsPress() bool {
    defer settings_pressed = false;
    return settings_pressed;
}

var settings_pressed: bool = false;

/// The tag on the room the bar leaves for the OS's window buttons (macOS).
pub const native_buttons_tag = "chrome.native-buttons";

/// **What the last `draw` handed to `ds.windowChrome`**, in dvui logical window
/// coordinates.
///
/// The declaration itself goes into a C hit-test callback with one userdata
/// slot, which nothing can ask afterwards — so the bar writes down what it
/// said, and `chrome_tests.zig` asserts the contract against it (buttons inside
/// the drag region, the drag region the bar minus those buttons) without
/// needing an OS window.
pub var declared: Declared = .{};

pub const Declared = struct {
    drag: dvui.Rect = .{},
    buttons: [3]dvui.Rect = @splat(.{}),
    /// How many of `buttons` the bar drew: three, or none where the OS draws
    /// the window's buttons itself.
    button_count: usize = 3,
    resize_margin: f32 = resize_margin,
    /// The pressable caption's rect (`Caption.tag`): one more hole.
    caption: ?dvui.Rect = null,
    /// The settings button's rect: a hole on every system.
    settings: ?dvui.Rect = null,
    /// `buttons`, `caption` and `settings` together, as `regions` hands them
    /// over.
    holes: [5]dvui.Rect = @splat(.{}),

    /// The regions as `ds.windowChrome` wants them.
    pub fn regions(self: *Declared) ds.windowChrome.Regions {
        @memcpy(self.holes[0..self.button_count], self.buttons[0..self.button_count]);
        var count = self.button_count;
        for ([_]?dvui.Rect{ self.caption, self.settings }) |hole| {
            self.holes[count] = hole orelse continue;
            count += 1;
        }
        return .{ .drag = self.drag, .buttons = self.holes[0..count], .resize_margin = self.resize_margin };
    }
};

/// **Give the borderless window back what the OS decoration used to do.**
///
/// The editor makes its own SDL window (`platform/window_sdl3.zig`) rather than
/// going through the design system's `App` runner, so nothing has installed the
/// hit test for it. Installing is idempotent — `ds.windowChrome.install`
/// replaces whatever `SDL_SetWindowHitTest` held — but it also resets the
/// declared regions, so it happens once and every later frame only refreshes
/// the size (the resize borders are measured from the far edges, and a window
/// that has been resized since the last frame would put them in the wrong
/// place).
pub fn installChrome(window: *platform.Window) void {
    if (!ds.windowChrome.current().active) {
        ds.windowChrome.install(window.handle, true);
        // A borderless window on Windows loses the OS rounded corners; DWM is
        // asked for them back, looked up at run time rather than linked.
        ds.windowChrome.applyNativeCorners(window.handle);
        // COSMIC draws its own edge round a window with the radius it is told:
        // the frame's where the corners outside it are transparent, none
        // where they are square (`edgeFor`).
        window.setCompositorCornerRadius(if (window.transparent) @intFromFloat(@round(ds.tokens.current.radius_window)) else 0);
    }
    ds.windowChrome.refreshSize(window.handle);
    // macOS: the title bar stays invisible, its buttons are shown (photo mode
    // hides them through `hideNativeButtons`), and the bar leaves the room
    // AppKit really gave them, in this window's logical pixels.
    if (native_window_buttons) {
        window.refreshNativeTitleBar(true);
        // In the Mac's full screen the buttons are off the window (they come
        // down with the menu bar), so the bar starts at its own padding.
        if (window.nativeFullscreen()) {
            native_buttons_extent = 0;
        } else if (window.nativeButtons()) |lights| {
            const points_to_logical = window.pixelsPerWindowUnit() / dvui.windowRectScale().s;
            native_buttons_extent = lights.right * points_to_logical;
            if (native_buttons == null) {
                // Once, for the live check: the numbers a screenshot would show.
                std.log.scoped(.editor).info("window buttons: the Mac's own, x {d:.1}..{d:.1} pt, y {d:.1}..{d:.1} pt (centre {d:.1}) in a {d:.1} pt title bar; this bar is {d:.1} pt (centre {d:.1}){s}", .{
                    lights.left,                           lights.right,
                    lights.top,                            lights.bottom,
                    lights.centreY(),                      lights.title_bar_height,
                    height / points_to_logical,            height / points_to_logical / 2,
                    if (lights.hidden) ", hidden" else "",
                });
            }
            native_buttons = lights;
        } else {
            native_buttons_extent = native_buttons_default_extent;
        }
    }
}

/// What AppKit last said of its window buttons, in window units (points);
/// `installChrome` logs it the first time.
pub var native_buttons: ?platform.NativeButtons = null;

/// macOS: hide the OS's window buttons while the bar is not drawn (photo
/// mode), or they would float over the picture. Nothing elsewhere.
pub fn hideNativeButtons(window: *platform.Window) void {
    if (native_window_buttons) window.refreshNativeTitleBar(false);
}

/// **How the window's outermost box meets the desktop** (docs/RENDERING.md →
/// "The window's corners").
pub const Edge = enum {
    /// The design system's frame with its round corners. Outside the arcs the
    /// window shows nothing (a transparent surface, `platform.Window.transparent`),
    /// or the OS rounds the window itself (Windows' DWM).
    round,
    /// The same frame with square corners: a window whose surface cannot be
    /// transparent (X11, or a swapchain with no premultiplied alpha), where
    /// round ones would sit inside a square of the window's fill.
    square,
    /// No frame: the OS draws the window's edge (macOS), or the window fills
    /// the screen (maximized, full screen) and has no edge to draw.
    none,
};

/// The edge of a window drawn for `system`: `transparent` as its surface is,
/// `fills_screen` while it is maximized or full screen.
pub fn edgeFor(system: host_look.System, transparent: bool, fills_screen: bool) Edge {
    if (system == .macos or fills_screen) return .none;
    if (system == .linux and !transparent) return .square;
    return .round;
}

/// `window`'s edge this frame.
pub fn edgeOf(window: *platform.Window) Edge {
    return edgeFor(host_look.system, window.transparent, window.isMaximized() or window.isFullscreen());
}

/// What the editor clears its window to before the frame is drawn: nothing on
/// a transparent surface (the root covers all of it but the corners outside
/// a round frame's arcs), else the page.
pub fn pageColor(transparent: bool) dvui.Color {
    if (transparent) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    return ds.tokens.current.surface_0;
}

/// **The window's rounded outline** for the pass that cuts a round-cornered
/// window's corners (`gpu/window_corners.zig`): a `frame_width` x `frame_height`
/// frame in physical pixels, drawn at `scale` and `focused` by `windowRoot`,
/// and the colours of its two rings, premultiplied, the inner one over the page.
pub fn cornerShape(frame_width: u32, frame_height: u32, scale: f32, focused: bool) window_corners.Corners.Shape {
    const theme = ds.tokens.current;
    const outer = theme.border_outer orelse dvui.Color.black;
    const outer_alpha = @as(f32, @floatFromInt(outer.a)) / 255.0;
    const page = theme.surface_0;
    const inner_alpha = @as(f32, @floatFromInt(if (focused) theme.border_inner_alpha else theme.border_inner_alpha_unfocused)) / 255.0;
    const outer_rgb = [3]u8{ outer.r, outer.g, outer.b };
    const page_rgb = [3]u8{ page.r, page.g, page.b };
    var shape: window_corners.Corners.Shape = .{
        .width = frame_width,
        .height = frame_height,
        .radius = theme.radius_window * scale,
        // `ds.windowFrame`'s rings: one hairline each, whole physical pixels.
        .band = @max(1, @round(scale)),
        .outer = .{ 0, 0, 0, outer_alpha },
        .inner = .{ 0, 0, 0, 1 },
    };
    for (outer_rgb, page_rgb, 0..) |outer_channel, page_channel, i| {
        shape.outer[i] = @as(f32, @floatFromInt(outer_channel)) / 255.0 * outer_alpha;
        // A white ring over the opaque page.
        shape.inner[i] = @as(f32, @floatFromInt(page_channel)) / 255.0 * (1 - inner_alpha) + inner_alpha;
    }
    return shape;
}

/// **The window's outermost box**, for its `edge` (`edgeOf`; a test passes
/// one). Round or square, it is the design system's frame: the double hairline
/// (a near-black outer ring against the desktop, a white ~10 % inner ring that
/// lifts the app off it; the inner ring dims when the OS takes focus away),
/// which the app has to draw because no one else will. With no edge it is the
/// window's fill and nothing else: on macOS the OS decorates the window — its
/// own edge, shadow and corners — and `ds.windowFrame` there would be a second
/// edge inside the first, its two hairlines pushing the bar 2 pt down, off the
/// centre line of AppKit's buttons (measured on the first screenshot,
/// 2026-11-12: the buttons centred at 20.0 pt, the bar's text at 22.0); a
/// maximized or full-screen window meets the screen's edges, not the desktop.
/// `deinit()` it when done.
pub fn windowRoot(src: std.builtin.SourceLocation, focused: bool, edge: Edge) *dvui.BoxWidget {
    return switch (edge) {
        .round => ds.windowFrame(src).focused(focused).draw(),
        .square => ds.windowFrame(src).focused(focused).radius(0).draw(),
        .none => dvui.box(src, .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = ds.tokens.current.surface_0 },
        }),
    };
}

/// Physical → dvui logical window coordinates, which is what `declare` wants.
fn logicalRect(physical: dvui.Rect.Physical) dvui.Rect {
    return dvui.windowRectScale().rectFromPhysical(physical);
}

/// A tagged widget's rect in logical window coordinates, or an empty rect if it
/// has not been drawn yet.
fn taggedRect(name: []const u8) dvui.Rect {
    const found = dvui.tagGet(name) orelse return .{};
    return logicalRect(found.rect);
}

test {
    _ = @import("settings_button_tests.zig");
    _ = @import("window_corners_tests.zig");
}
