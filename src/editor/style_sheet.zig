//! **The `/style` sheet**: every art
//! style as a swatch — the same small scene (`art_styles.swatchWorld`: a
//! floor, a hero ball, a crate, a slab and a tree under a noon sun) rendered
//! in it through the session's renderer — so a person picks the look by eye.
//! A click is the `set_art_style` op the CLI and the agent's tool run: the
//! whole game dressed in it as ONE checkpoint, which Undo takes back.
//!
//! A swatch renders the first time the sheet is open, one a frame (no hitch
//! when it opens), and is kept for the pane's life: dvui keys its texture
//! cache on the bytes' pointer, so bytes are never freed and reused under
//! another style's name. With no renderer (a headless host, a test without a
//! device) a swatch is a blank plate and the buttons still work.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const art_styles = @import("../project/art_styles.zig");
const art_style_ops = @import("../ops/art_style_ops.zig");
const components = @import("../components/mod.zig");
const Session = @import("../ops/ops.zig").Session;
const png = @import("../image/png.zig");
const layout = @import("layout.zig");
const thumbnail = @import("thumbnail.zig");
const chrome = @import("theme_dvui.zig");
const log = @import("../util/log.zig").scoped(.editor);

const Allocator = std.mem.Allocator;

/// The sheet's tag (a test finds it by this).
pub const sheet_tag = "style-sheet";
/// The line that says what the last click changed.
pub const result_tag = "style.result";
/// The first swatch, which is always in sight (the tour points at it).
pub const first_tag = thumbTag(choices[0]);
/// A swatch's size in pixels: a 16:9 frame of the swatch scene, the plate's
/// physical size at 200 % so no scale blows it up (`thumbnail.zig`).
pub const thumb_width: u32 = 352;
pub const thumb_height: u32 = 198;
/// The plate a swatch is drawn in, in logical pixels.
const plate_width: f32 = 176;
const plate_height: f32 = 99;
const columns: usize = 3;
/// As wide as three plates with the room between and beside them.
pub const sheet_width: f32 = 596;
/// A sheet lower than this has no room for all its words beside a row of plates.
const low_sheet: f32 = 360;

/// Every choice the sheet offers, in the order it shows them: the styles,
/// then `none`.
pub const choices = blk: {
    var list: [art_styles.looks.len + 1]art_styles.Choice = undefined;
    for (art_styles.looks, 0..) |look, index| list[index] = .{ .style = look.style.? };
    list[list.len - 1] = .none;
    break :blk list;
};

/// The button tag of a choice: `style.toon`, `style.none`.
pub fn buttonTag(comptime choice: art_styles.Choice) []const u8 {
    return "style." ++ comptime choice.name();
}

/// The tag of a choice's picture.
fn thumbTag(comptime choice: art_styles.Choice) []const u8 {
    return "style.thumb." ++ comptime choice.name();
}

pub const Outcome = enum { none, close, changed };

pub const StyleSheet = struct {
    open: bool = false,
    /// Each choice's swatch as PNG bytes, rendered once (see the file comment).
    thumbs: [choices.len]?[]u8 = @splat(null),
    /// A swatch that could not render is not tried again.
    failed: [choices.len]bool = @splat(false),
    /// The style `project.json` names, as last read.
    wearing: ?art_styles.Style = null,
    /// The project's settings revision `wearing` was read at.
    seen_revision: u32 = 0,
    /// What the last click did, in a sentence.
    result: [200]u8 = @splat(0),
    result_len: usize = 0,
    problem: []const u8 = "",

    /// Free the swatches.
    pub fn deinit(self: *StyleSheet, allocator: Allocator) void {
        for (&self.thumbs) |*thumb| {
            if (thumb.*) |bytes| allocator.free(bytes);
            thumb.* = null;
        }
    }

    /// Open it on the style the project wears now.
    pub fn show(self: *StyleSheet, session: *Session) void {
        self.open = true;
        self.problem = "";
        self.result_len = 0;
        self.refresh(session);
    }

    fn refresh(self: *StyleSheet, session: *Session) void {
        self.wearing = art_style_ops.current(session);
        self.seen_revision = session.settingsRevision();
    }

    /// **Never a stale mark**: a hand edit of `project.json`, the agent's
    /// `set_art_style` or an undo moves the settings revision, and the mark
    /// follows.
    fn follow(self: *StyleSheet, session: *Session) void {
        if (session.settingsRevision() != self.seen_revision) self.refresh(session);
    }

    /// Render the next swatch not yet made; false when there is none left to
    /// try. One a frame.
    pub fn renderNext(self: *StyleSheet, session: *Session, allocator: Allocator) bool {
        for (choices, 0..) |choice, index| {
            if (self.thumbs[index] != null or self.failed[index]) continue;
            self.thumbs[index] = renderSwatch(session, allocator, choice) catch |err| {
                if (err != error.NoRenderer) log.debug("style swatch {s}: {s}", .{ choice.name(), @errorName(err) });
                self.failed[index] = true;
                return true;
            };
            return true;
        }
        return false;
    }

    /// Whether every swatch has rendered (or failed for good).
    pub fn swatchesDone(self: *const StyleSheet) bool {
        for (self.thumbs, self.failed) |thumb, failed| {
            if (thumb == null and !failed) return false;
        }
        return true;
    }

    /// Dress the game in `choice` through the op; true when it ran.
    fn pick(self: *StyleSheet, session: *Session, allocator: Allocator, choice: art_styles.Choice) bool {
        const answer = session.ops().setArtStyle(allocator, .{ .style = choice.name() }) catch {
            self.problem = "The style could not be applied (see the log).";
            return false;
        };
        defer allocator.free(answer);
        self.problem = "";
        self.result_len = summarize(&self.result, choice, answer).len;
        self.refresh(session);
        return true;
    }

    pub fn draw(self: *StyleSheet, session: *Session, allocator: Allocator, scene: ds.GlassSceneHandle, rect: dvui.Rect) Outcome {
        self.follow(session);
        if (!self.swatchesDone()) {
            _ = self.renderNext(session, allocator);
            dvui.refresh(null, @src(), null);
        }
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src()).rect(rect).scene(scene).tag(sheet_tag).padding(layout.snap(theme.space_lg)).gap(layout.snap(theme.space_sm)).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);
        var outcome: Outcome = .none;
        {
            var header = rowBox(@src(), 0, layout.control_height);
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Art style", .{}, .{ .font = ds.fontMedium(theme.font_size_lg), .color_text = .{ .color = chrome.onGlass(.primary) }, .gravity_y = 0.5 });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_style", ds.icons.x).variant(.ghost).draw()) return .close;
        }
        const words = if (self.wearing) |style| art_styles.look(.{ .style = style }).summary else "No art style yet: every mesh draws its own material. Pick one to dress the whole game; Undo takes it back.";
        const low = rect.h < low_sheet;
        if (!low or self.result_len > 0 or self.problem.len > 0) {
            // Under the swatches, but placed first, from the bottom: the
            // swatches scroll and this stays. In a low window only what a click
            // did stays, and what the style is scrolls with the swatches.
            var below = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .gravity_y = 1 });
            defer below.deinit();
            if (!low) chrome.words(@src(), words, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) } });
            if (self.result_len > 0) {
                chrome.words(@src(), self.result[0..self.result_len], .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .tag = result_tag });
            }
            if (self.problem.len > 0) chrome.words(@src(), self.problem, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.destructive } });
        }
        {
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var all = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
            defer all.deinit();
            {
                var grid = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
                    .expand = .horizontal,
                    .padding = .{ .x = layout.snap(layout.text_inset), .w = layout.snap(theme.space_md) },
                });
                defer grid.deinit();
                const fitting = columnsIn(rect.w);
                var row: ?*dvui.BoxWidget = null;
                defer if (row) |last| last.deinit();
                inline for (0..choices.len) |index| {
                    if (index % fitting == 0) {
                        if (row) |last| last.deinit();
                        row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .expand = .horizontal });
                    }
                    if (self.card(session, allocator, index)) outcome = .changed;
                }
            }
            if (low) chrome.words(@src(), words, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) } });
        }
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            if (event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handled = true;
                return .close;
            }
        }
        return outcome;
    }

    /// The columns of plates a sheet `width` wide has room for: the area they
    /// are in scrolls up and down, not sideways.
    fn columnsIn(width: f32) usize {
        const theme = ds.tokens.current;
        const gap = layout.snap(theme.space_sm);
        const room = width - 2 * layout.snap(theme.space_lg) - layout.snap(layout.text_inset) - layout.snap(theme.space_md);
        const fitting: usize = @intFromFloat(@max(1, @floor((room + gap) / (layout.snap(plate_width) + gap))));
        return @min(columns, fitting);
    }

    /// One swatch: its picture on a plate, its name on the button that picks
    /// it (filled for the style the project wears). True when it was picked.
    fn card(self: *StyleSheet, session: *Session, allocator: Allocator, comptime index: usize) bool {
        const choice = choices[index];
        const theme = ds.tokens.current;
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .min_size_content = .{ .w = layout.snap(plate_width) }, .max_size_content = .{ .w = layout.snap(plate_width), .h = dvui.max_float_safe } });
        defer column.deinit();
        {
            var plate = dvui.box(@src(), .{}, .{
                .id_extra = index,
                .min_size_content = .{ .w = layout.snap(plate_width), .h = layout.snap(plate_height) },
                .max_size_content = .{ .w = layout.snap(plate_width), .h = layout.snap(plate_height) },
                .background = true,
                .color_fill = .{ .color = theme.surface_2 },
                .corners = dvui.CornerRect.round(theme.radius_sm),
                .tag = comptime thumbTag(choice),
            });
            defer plate.deinit();
            if (self.thumbs[index]) |picture| {
                _ = thumbnail.draw(@src(), picture, .{ .w = layout.snap(plate_width), .h = layout.snap(plate_height) }, .{
                    .id_extra = index,
                    .corners = dvui.CornerRect.round(theme.radius_sm),
                });
            }
        }
        const label = switch (choice) {
            .none => art_styles.none_look.label,
            .style => |style| art_styles.look(.{ .style = style }).label,
        };
        const worn = switch (choice) {
            .none => self.wearing == null,
            .style => |style| self.wearing == style,
        };
        const clicked = ds.button(@src(), label).idExtra(index).tag(comptime buttonTag(choice)).variant(if (worn) .filled else .outlined).size(.sm).expand(.horizontal).draw();
        if (!clicked or worn) return false;
        return self.pick(session, allocator, choice);
    }
};

/// The swatch scene in `choice`, rendered and encoded. `error.NoRenderer`
/// when the session has none.
pub fn renderSwatch(session: *Session, allocator: Allocator, choice: art_styles.Choice) ![]u8 {
    const renderer = session.renderer orelse return error.NoRenderer;
    var world = try art_styles.swatchWorld(allocator);
    defer world.deinit();
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, choice, null, &report);
    // `none` is the plain picture whatever the project's own fallback says:
    // a camera's PostProcess, even off, overrides the fallback.
    const camera = world.entitiesWith(components.CameraComponent)[0];
    if (!world.hasComponent(camera, components.PostProcess)) try world.setComponent(camera, components.PostProcess, .{ .enabled = false });
    const pixels = try renderer.render(allocator, &world, .game, thumb_width, thumb_height, 0);
    defer allocator.free(pixels);
    return png.encodeRgba(allocator, thumb_width, thumb_height, pixels);
}

/// One sentence from a `set_art_style` answer: what changed, and Undo.
fn summarize(buffer: []u8, choice: art_styles.Choice, answer: []const u8) []const u8 {
    const fallback = std.fmt.bufPrint(buffer, "{s} applied. Undo takes it back.", .{choice.name()}) catch return "";
    var scratch: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), answer, .{}) catch return fallback;
    if (parsed != .object) return fallback;
    const root = parsed.object;
    const label = if (root.get("label")) |value| (if (value == .string) value.string else choice.name()) else choice.name();
    const changed = if (root.get("changed")) |value| value == .bool and value.bool else false;
    if (!changed) return std.fmt.bufPrint(buffer, "{s}: already the project's look; nothing changed.", .{label}) catch fallback;
    const surfaces = countOf(root, "surfaces");
    const outlines = countOf(root, "outlines");
    const levels = if (root.get("other_scenes")) |value| (if (value == .array) value.array.items.len else 0) else 0;
    return std.fmt.bufPrint(buffer, "{s}: {d} surfaces and {d} outlines changed, {d} other scenes restyled. Undo takes it back.", .{ label, surfaces, outlines, levels }) catch fallback;
}

fn countOf(root: std.json.ObjectMap, field: []const u8) i64 {
    const counts = root.get(field) orelse return 0;
    if (counts != .object) return 0;
    var total: i64 = 0;
    inline for (.{ "set", "added", "removed" }) |name| {
        if (counts.object.get(name)) |value| {
            if (value == .integer) total += value.integer;
        }
    }
    return total;
}

fn rowBox(src: std.builtin.SourceLocation, index: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

test {
    _ = @import("style_sheet_tests.zig");
}
