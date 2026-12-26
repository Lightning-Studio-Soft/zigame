//! **How a settings page is drawn**: one scrolled body of cards, one row shape
//! for every setting, and one footer where a page has something to apply.
//!
//! A row is the setting's name and its line of help on the left, its control on
//! the right; in a sheet too narrow for both, a wide control goes under its
//! words (`narrow`), and so does any other that leaves them no room for whole
//! words (`least_words`). The words come from `settings_catalog.zig`, which is what
//! the search reads, and a setting the search was asked for is scrolled to and
//! outlined for a moment (`show`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const search_field = @import("search_field.zig");
const drawer = @import("inspect_drawer.zig");
const catalog = @import("settings_catalog.zig");

const Setting = catalog.Setting;

/// A page narrower than this puts a wide control under its words.
const narrow_width: f32 = 440;
/// Words that would get less than this beside a control get the whole row.
const least_words: f32 = 96;
/// A text field's width beside its words, and a number's.
pub const text_width: f32 = 240;
pub const number_width: f32 = 112;

/// How long a setting the search opened stays outlined, in nanoseconds.
const outline_ns: i128 = 1_600_000_000;

/// The page being drawn: set by the sheet before each page (`beginPage`).
var page_width: f32 = 0;
var page_dirty: bool = false;
/// The words about it that its list begins with (`leadWith`).
var page_lead: []const u8 = "";
/// How tall the footer's words were when last drawn: a sentence that wraps
/// makes the footer taller, and the page under it shorter.
var footer_words: f32 = 0;

/// How many frames a page is scrolled to the row it was opened at: its first
/// ones know neither the page's height nor the row's.
pub const settling_frames: u8 = 12;

/// The setting the search opened, and since when it is outlined.
var wanted: ?struct { setting: Setting, since: i128, settling: u8 = settling_frames } = null;

/// The setting the tour points at (null for the first the page draws), whether
/// it was drawn this frame, and where.
var pointed_at: ?struct { setting: ?Setting, settling: u8 = settling_frames, drawn: bool = false, found: ?Pointed = null } = null;

/// What the page shows of the setting `point` named, in physical pixels.
pub const Pointed = struct {
    /// The part of it that is on screen.
    rect: dvui.Rect.Physical,
    /// How tall all of it is, how much of its top the page has scrolled past
    /// (its name's too), and how much the page has room for.
    tall: f32,
    above: f32,
    room: f32,
};

/// The sheet's word to the page it is about to draw: how wide its content is,
/// and whether its draft holds a change that is not applied.
pub fn beginPage(width: f32, dirty: bool) void {
    page_width = width;
    page_dirty = dirty;
    page_lead = "";
    if (pointed_at) |*target| {
        target.drawn = false;
        target.found = null;
    }
    if (wanted) |target| if (dvui.frameTimeNS() - target.since > outline_ns) {
        wanted = null;
    };
}

/// **The words about the page scroll away with it**, in a sheet too short to
/// keep them over it: the page's own list begins with them (`lead`).
pub fn leadWith(text: []const u8) void {
    page_lead = text;
}

/// Those words, where the page's list begins.
pub fn lead() void {
    if (page_lead.len > 0) paragraph(@src(), 0, page_lead, chrome.onGlass(.weak), null);
}

/// What a page keeps free at its right for the scroll bar.
pub fn gutter() f32 {
    return layout.snap(ds.tokens.current.space_md);
}

/// Whether this page is too narrow for a wide control beside its words.
pub fn narrow() bool {
    return page_width < narrow_width;
}

/// How wide this page is, logical pixels, for one with steps of its own.
pub fn pageWidth() f32 {
    return page_width;
}

/// Whether a control `width` wide leaves the words of its row less than `least`.
fn crowds(width: f32, least: f32) bool {
    const theme = ds.tokens.current;
    return page_width - 2 * layout.snap(theme.space_sm) - layout.snap(theme.space_md) - width < least;
}

/// Scroll to `setting` and outline it: the search's answer was pressed.
pub fn show(setting: Setting) void {
    wanted = .{ .setting = setting, .since = dvui.frameTimeNS() };
}

/// **Scroll to `setting` and say where it is** (`pointed`); with none, to the
/// first the page draws. The tour's bubble hangs there and rings it itself.
/// Until `forget`.
pub fn point(setting: ?Setting) void {
    pointed_at = .{ .setting = setting };
}

/// Where that setting is, or null when its page is not up. Read after the sheet
/// drew.
pub fn pointed() ?Pointed {
    return if (pointed_at) |target| target.found else null;
}

/// Forget what `show` and `point` asked for (the sheet closed, another page was
/// picked).
pub fn forget() void {
    wanted = null;
    pointed_at = null;
}

/// Whether the search or the tour has just asked for `setting`: a page that
/// keeps it behind "More" (`Card.more`) opens that.
pub fn asked(setting: Setting) bool {
    if (wanted) |target| if (target.setting == setting and target.settling > 0) return true;
    if (pointed_at) |target| if (target.setting == setting and target.settling > 0) return true;
    return false;
}

/// The setting outlined now, for a test.
pub fn shown() ?Setting {
    return if (wanted) |target| target.setting else null;
}

/// `rect` is where `setting` was drawn, and `named` that with the name over it:
/// scroll it into view, and outline it when it is the one the search opened.
pub fn mark(setting: Setting, rect: dvui.RectScale, named: dvui.RectScale) void {
    const page = dvui.clipGet();
    // Its name comes along where both have room.
    const whole = if (named.r.h <= page.h) named.r else rect.r;
    // "The first the page draws" is that one alone, also while it is out of view.
    if (pointed_at) |*pointing| if (!pointing.drawn and (pointing.setting orelse setting) == setting) {
        pointing.drawn = true;
        const seen = rect.r.intersect(page);
        if (seen.w > 0 and seen.h > 0) pointing.found = .{ .rect = seen, .tall = rect.r.h, .above = @max(0, page.y - whole.y), .room = page.h };
        reach(&pointing.settling, whole, page.h);
    };
    const target = if (wanted) |*live| live else return;
    if (target.setting != setting) return;
    const theme = ds.tokens.current;
    reach(&target.settling, whole, page.h);
    const width = @max(1, @round(1.5 * rect.s));
    rect.r.insetAll(width).stroke(dvui.CornerRect.Physical.round(theme.radius_sm * rect.s), .{
        .thickness = width,
        .color = .{ .color = theme.accent },
    });
    dvui.refresh(null, @src(), null);
}

/// Scroll `whole` into view, on each of the frames the page still settles in,
/// and of one taller than the page its top: dvui leaves a tall one as it is once
/// it fills the page, scrolled past its first lines or not.
pub fn reach(settling: *u8, whole: dvui.Rect.Physical, room: f32) void {
    if (settling.* == 0 or whole.h <= 0) return;
    settling.* -= 1;
    var top = whole;
    top.h = @min(whole.h, room);
    dvui.scrollTo(.{ .screen_rect = top });
}

// ─── The body ───────────────────────────────────────────────────────────────

/// A page's scrolled content.
pub const Body = struct {
    viewport: *dvui.BoxWidget,
    scroll: *dvui.ScrollAreaWidget,
    list: *dvui.BoxWidget,

    pub fn end(self: Body) void {
        self.list.deinit();
        self.scroll.deinit();
        self.viewport.deinit();
    }
};

/// Open the scrolled part of a page, `height` logical pixels tall.
pub fn body(src: std.builtin.SourceLocation, info: *dvui.ScrollInfo, height: f32, tag: ?[]const u8) Body {
    const theme = ds.tokens.current;
    const tall = layout.snapDown(@max(40, height));
    const viewport = dvui.box(src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = tall },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
        .tag = tag,
    });
    // Scrolling subtracts this offset from every row: on whole pixels, or every
    // border under it blurs at 175 %.
    const scroll = dvui.scrollArea(@src(), .{
        .scroll_info = info,
        .frame_viewport = .{ .x = 0, .y = layout.snapDown(info.viewport.y) },
        .vertical_bar = .auto_overlay,
    }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
    // The overlay scroll bar has a gutter of its own, so it never covers a
    // control at a row's right end.
    const list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_lg) }, .{
        .expand = .horizontal,
        .padding = .{ .y = layout.snap(theme.space_2xs), .w = gutter(), .h = layout.snap(theme.space_md) },
    });
    lead();
    return .{ .viewport = viewport, .scroll = scroll, .list = list };
}

// ─── A card of rows ─────────────────────────────────────────────────────────

/// A titled group of rows.
pub const Card = struct {
    outer: *dvui.BoxWidget,
    surface: *dvui.BoxWidget,
    rows: usize = 0,
    /// The setting the whole card is, for the search to point at.
    setting: ?Setting = null,

    pub fn end(self: *Card) void {
        if (self.setting) |setting| mark(setting, self.surface.data().borderRectScale(), self.outer.data().borderRectScale());
        self.surface.deinit();
        self.outer.deinit();
    }

    /// A row's box, for a row that is not words and a control: the hairline
    /// over it and the padding every row has. The caller ends it.
    pub fn open(self: *Card, src: std.builtin.SourceLocation, id: usize) *dvui.BoxWidget {
        const theme = ds.tokens.current;
        // A group of its own per row: rows with different controls are not one
        // grid (`ui_lint` → column).
        const group = dvui.box(src, .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
            .id_extra = id,
            .expand = .horizontal,
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
        });
        if (self.rows > 0) hairline(group.data().borderRectScale());
        self.rows += 1;
        return group;
    }

    /// Open `setting`'s row; draw its control, then `end()`.
    pub fn row(self: *Card, src: std.builtin.SourceLocation, setting: Setting, options: RowOptions) Row {
        const info = setting.info();
        var filled = options;
        if (filled.name == null) filled.name = info.name;
        if (filled.help == null) filled.help = info.help;
        return self.rowAt(src, @backingInt(setting), setting, filled);
    }

    /// A row that is no setting of the catalog's: one of a list.
    pub fn rowAt(self: *Card, src: std.builtin.SourceLocation, id: usize, setting: ?Setting, options: RowOptions) Row {
        const theme = ds.tokens.current;
        const group = self.open(src, id);
        // How wide the control was when it last stood beside the words.
        const beside = dvui.dataGetPtrDefault(null, group.data().id, "beside", f32, 0);
        const stacked = options.control == .below or (options.control == .wide and narrow()) or crowds(beside.*, options.words_need);
        const line = dvui.box(@src(), .{ .dir = if (stacked) .vertical else .horizontal, .gap = layout.snap(if (stacked) theme.space_sm else theme.space_md) }, .{ .expand = .horizontal });
        var result: Row = .{ .setting = setting, .group = group, .line = line, .cell = undefined, .stacked = stacked, .options = options };
        if (stacked) _ = result.drawWords();
        // The control first, packed from the right, so the words wrap in what
        // it leaves; both centred on whole pixels against last frame's heights.
        const heights = dvui.dataGetPtrDefault(null, line.data().id, "heights", Heights, .{});
        result.cell = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .gravity_x = if (stacked) 0 else 1,
            .expand = if (stacked) .horizontal else .none,
            .margin = .{ .y = if (stacked) 0 else layout.snapDown(@max(0, heights.words - heights.control) / 2) },
        });
        return result;
    }

    /// An on/off setting; `tag` is on the switch's cell. True when it changed.
    pub fn toggle(self: *Card, src: std.builtin.SourceLocation, setting: Setting, tag: []const u8, value: *bool) bool {
        var line = self.row(src, setting, .{});
        const changed = switchCell(tag, value);
        line.end();
        return changed;
    }

    /// A setting typed into a field; `tag` is on the field's cell.
    pub fn field(self: *Card, src: std.builtin.SourceLocation, setting: Setting, tag: []const u8, buffer: []u8, placeholder: []const u8, width: f32) void {
        var line = self.row(src, setting, .{ .control = .wide });
        defer line.end();
        _ = fieldCell(@src(), @backingInt(setting), tag, buffer, .{ .placeholder = placeholder, .width = width, .fill = line.stacked });
    }

    /// A line of words across the card.
    pub fn note(self: *Card, src: std.builtin.SourceLocation, id: usize, text: []const u8, color: dvui.Color, tag: ?[]const u8) void {
        const group = self.open(src, 0x4000 + id);
        defer group.deinit();
        words(@src(), id, text, color, tag);
    }

    /// **A line that opens what only a few people look for**: the caller draws
    /// those rows after it while `is_open` says so.
    pub fn more(self: *Card, src: std.builtin.SourceLocation, id: usize, tag: []const u8, is_open: *bool) void {
        const group = self.open(src, 0x5000 + id);
        defer group.deinit();
        const button = layout.button(@src(), "More", .ghost)
            .expand(.horizontal)
            .gravityX(0)
            .padding(ds.paddingXY(text_inset, 0))
            .iconFirst()
            .tag(tag);
        // Two names: the name is the picture's key in dvui's icon cache.
        const pressed = if (is_open.*)
            button.icon("settings_more_open", ds.icons.chevron_down).draw()
        else
            button.icon("settings_more_shut", ds.icons.chevron_right).draw();
        if (pressed) is_open.* = !is_open.*;
    }

    /// A row that is one button, for the search: the setting's name, where it
    /// is and its help. True when it was pressed. `keys` is not null on the row the
    /// keys are on, and true as they come to it.
    pub fn link(self: *Card, src: std.builtin.SourceLocation, index: usize, setting: Setting, tag: []const u8, keys: ?bool) bool {
        const theme = ds.tokens.current;
        const info = setting.info();
        var button: dvui.ButtonWidget = undefined;
        button.init(src, .{}, .{
            .id_extra = index,
            .expand = .horizontal,
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
            .margin = dvui.Rect.all(0),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.round(layout.snap(theme.radius_md)),
            .background = false,
            .color_fill_hover = .{ .color = theme.surface_3 },
            .color_fill_press = .{ .color = theme.surface_3 },
            .label = .{ .text = info.name },
            .tag = tag,
        });
        defer button.deinit();
        button.processEvents();
        button.drawBackground();
        if (keys) |arrived| search_field.pointAt(button.data(), arrived);
        if (self.rows > 0) hairline(button.data().borderRectScale());
        self.rows += 1;
        const column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer column.deinit();
        chrome.words(@src(), info.name, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .padding = tight });
        var buffer: [256]u8 = undefined;
        const where = std.fmt.bufPrint(&buffer, "{s} · {s}{s}{s}", .{ info.page.group().title(), info.page.title(), if (info.help.len > 0) ". " else "", info.help }) catch info.page.title();
        chrome.words(@src(), where, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) }, .padding = tight });
        return button.clicked();
    }
};

/// The line between two rows, on a whole pixel.
fn hairline(area: dvui.RectScale) void {
    const theme = ds.tokens.current;
    const inset = @round(theme.space_md * area.s);
    const line: dvui.Rect.Physical = .{ .x = area.r.x + inset, .y = @round(area.r.y), .w = @max(0, area.r.w - 2 * inset), .h = 1 };
    line.fill(.{}, .{ .color = .{ .color = theme.border_subtle } });
}

const Heights = struct { words: f32 = 0, control: f32 = 0 };

pub const RowOptions = struct {
    /// The words instead of the catalog's.
    name: ?[]const u8 = null,
    help: ?[]const u8 = null,
    /// A `.wide` control goes under the words on a narrow page, a `.below` one
    /// always (a path, a certificate's name).
    control: enum { small, wide, below } = .small,
    /// The least its words may get beside the control; with less, they get the
    /// whole row and the control stands under them.
    words_need: f32 = least_words,
    /// The name's colour, when it says something is wrong.
    name_color: ?dvui.Color = null,
    /// The name is a path or a person's own words: one line, cut with "…".
    name_is_path: bool = false,
    /// The name is spelled like code (a tool's name): the mono face.
    name_mono: bool = false,
    /// A tag on the words.
    words_tag: ?[]const u8 = null,
};

/// An open row: its control is drawn into it.
pub const Row = struct {
    setting: ?Setting,
    group: *dvui.BoxWidget,
    line: *dvui.BoxWidget,
    cell: *dvui.BoxWidget,
    stacked: bool,
    options: RowOptions,

    pub fn end(self: *Row) void {
        const id = self.line.data().id;
        const cell_id = self.cell.data().id;
        const cell_margin = self.cell.data().options.marginGet().y;
        self.cell.deinit();
        if (!self.stacked) if (dvui.minSizeGet(cell_id)) |size| {
            const beside = dvui.dataGetPtrDefault(null, self.group.data().id, "beside", f32, 0);
            const need = self.options.words_need;
            if (crowds(size.w, need) != crowds(beside.*, need)) dvui.refresh(null, @src(), id);
            beside.* = size.w;
        };
        const control = naturalHeight(cell_id, cell_margin);
        const words_tall = if (self.stacked) 0 else self.drawWords();
        const heights = dvui.dataGetPtrDefault(null, id, "heights", Heights, .{});
        if (@abs(heights.control - control) > 0.01 or @abs(heights.words - words_tall) > 0.01) dvui.refresh(null, @src(), id);
        heights.* = .{ .control = control, .words = words_tall };
        self.line.deinit();
        if (self.setting) |setting| mark(setting, self.group.data().borderRectScale(), self.group.data().borderRectScale());
        self.group.deinit();
    }

    /// **A few values side by side** as the row's control, the `chosen` one
    /// filled. On a page too narrow for all of them, those without room stand on
    /// a line under the others: what the page's edge cuts off cannot be pressed.
    /// The one that was pressed, the chosen one too, or null.
    pub fn choose(self: *Row, labels: []const []const u8, tags: []const []const u8, chosen: ?usize) ?usize {
        const theme = ds.tokens.current;
        const gap = layout.snap(theme.space_sm);
        // Beside its words the row gives the values what they ask for, and on
        // its first frame a box does not know its width yet.
        const given = if (self.stacked) self.cell.data().contentRect().w else 0;
        const room = if (given > 0) given else dvui.max_float_safe;
        var pressed: ?usize = null;
        const lines = dvui.box(@src(), .{ .dir = .vertical, .gap = gap }, .{});
        defer lines.deinit();
        var from: usize = 0;
        while (from < labels.len) {
            const count = sideBySide(labels[from..], room, gap);
            const line = dvui.box(@src(), .{}, .{ .id_extra = from });
            defer line.deinit();
            // One group of values, not a row of a table over the next one.
            const side = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{});
            defer side.deinit();
            for (labels[from..][0..count], tags[from..][0..count], from..) |label, tag, index| {
                const on = chosen == index;
                // Only the ones that are not chosen have a border: with as much
                // more padding the chosen one is as wide, and a choice moves none.
                const around = layout.snap(theme.space_md) + if (on) ds.border(theme.border_width).x else 0;
                const value = ds.button(@src(), label).idExtra(index).tag(tag).size(.sm).variant(if (on) .filled else .outlined);
                if (value.padding(ds.paddingXY(around, 0)).draw()) pressed = index;
            }
            from += count;
        }
        return pressed;
    }

    /// **A few buttons that each do something else** as the row's control: beside
    /// each other, or one under the other on a page too narrow for all of them.
    /// `labels` are the ones that are drawn into it; the caller ends it.
    pub fn several(self: *Row, labels: []const []const u8) *dvui.BoxWidget {
        const gap = layout.snap(ds.tokens.current.space_sm);
        const given = if (self.stacked) self.cell.data().contentRect().w else 0;
        const fits = given <= 0 or sideBySide(labels, given, gap) == labels.len;
        return dvui.box(@src(), .{ .dir = if (fits) .horizontal else .vertical, .gap = gap }, .{});
    }

    /// The name over its help. Answers how tall they ask to be.
    fn drawWords(self: *Row) f32 {
        const theme = ds.tokens.current;
        const heights = dvui.dataGetPtrDefault(null, self.line.data().id, "heights", Heights, .{});
        const margin = if (self.stacked) 0 else layout.snapDown(@max(0, heights.control - heights.words) / 2);
        var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = self.options.words_tag, .margin = .{ .y = margin } });
        const column_id = column.data().id;
        const name = self.options.name orelse "";
        const color = self.options.name_color orelse chrome.onGlass(.primary);
        if (self.options.name_is_path) {
            // A folder's path: the row's button stays, the path gives way.
            chrome.oneLine(@src(), name, .{}, .{ .expand = .horizontal, .font = if (self.options.name_mono) ds.fontMono(theme.font_size_sm) else ds.font(theme.font_size_md), .color_text = .{ .color = color }, .padding = tight });
        } else if (name.len > 0) chrome.words(@src(), name, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = color }, .padding = tight });
        const help = self.options.help orelse "";
        if (help.len > 0) chrome.words(@src(), help, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) }, .padding = tight });
        column.deinit();
        return naturalHeight(column_id, margin);
    }
};

/// How many of `labels`, from the first on, stand side by side in `room` as the
/// values of a row (`Row.choose`).
fn sideBySide(labels: []const []const u8, room: f32, gap: f32) usize {
    var used: f32 = 0;
    for (labels, 0..) |label, index| {
        used += buttonWidth(label);
        if (index > 0) used += gap;
        // The first has no other place to go.
        if (index > 0 and used > room + 0.01) return index;
    }
    return labels.len;
}

/// How wide a small button with `label` is, logical pixels.
pub fn buttonWidth(label: []const u8) f32 {
    const theme = ds.tokens.current;
    const around = 2 * (layout.snap(theme.space_md) + ds.border(theme.border_width).x);
    // The font of the design system's small button.
    return layout.snapUp(ds.fontBold(theme.font_size_sm).textSize(label).w) + around;
}

/// How tall a closed box asks to be, without its margin. Not the rect it was
/// given: that is laid out from the last frame's margin, so centring by it moved
/// the margin again, and a control bounced around its line for ten frames.
fn naturalHeight(id: dvui.Id, margin: f32) f32 {
    const size = dvui.minSizeGet(id) orelse return 0;
    return @max(0, size.h - margin);
}

/// A row's words start on the row's own padding, with no more of their own.
const tight: dvui.Rect = .{ .x = text_inset, .w = text_inset };

pub const text_inset = layout.text_inset;

/// The one line every word of a page starts on: its title, what it is for, the
/// headings and, inside a card, the names of its settings.
pub fn textColumn() f32 {
    return layout.snap(ds.tokens.current.space_sm) + text_inset;
}

/// Open a card, under `title` when it has one.
pub fn card(src: std.builtin.SourceLocation, id: usize, title: ?[]const u8) Card {
    const theme = ds.tokens.current;
    const outer = dvui.box(src, .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = id, .expand = .horizontal });
    if (title) |text| heading(text);
    const surface = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = cardFill() },
        .corners = dvui.CornerRect.round(layout.snap(theme.radius_md)),
    });
    return .{ .outer = outer, .surface = surface };
}

/// A card's title: on one line, or wrapped on a page too narrow for all of it.
fn heading(text: []const u8) void {
    const options: dvui.Options = .{
        .font = ds.fontMedium(ds.tokens.current.font_size_md),
        .color_text = .{ .color = chrome.onGlass(.primary) },
        .padding = .{ .x = textColumn() },
    };
    if (options.fontGet().textSize(text).w > page_width - textColumn()) return chrome.words(@src(), text, options);
    dvui.labelNoFmt(@src(), text, .{}, options);
}

/// A card's fill on the sheet's glass: a step up from it, not a panel of its own.
pub fn cardFill() dvui.Color {
    return ds.tokens.current.surface_2;
}

// ─── Controls ───────────────────────────────────────────────────────────────

/// A switch in a cell a test can aim at. True when it changed.
pub fn switchCell(tag: []const u8, value: *bool) bool {
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .tag = tag });
    defer cell.deinit();
    return ds.toggle(@src(), value).size(.sm).draw();
}

/// How a field is drawn in its row.
pub const FieldOptions = struct {
    placeholder: []const u8 = "",
    /// Its width beside its words, logical pixels.
    width: f32 = text_width,
    /// As wide as its row instead.
    fill: bool = false,
    font: ?dvui.Font = null,
};

/// A text field in a cell of its own a test can aim at. True on Enter.
pub fn fieldCell(src: std.builtin.SourceLocation, id: usize, tag: ?[]const u8, buffer: []u8, options: FieldOptions) bool {
    const across = layout.snap(@min(options.width, @max(80, page_width / 2)));
    // The field keeps a margin over and under it (`drawer.textFieldEx`).
    const down = layout.snap(layout.control_height) + 2 * layout.snap(4);
    var cell = dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = id,
        .expand = if (options.fill) .horizontal else .none,
        .min_size_content = .{ .w = if (options.fill) 0 else across, .h = down },
        .max_size_content = .{ .w = if (options.fill) dvui.max_float_safe else across, .h = down },
        .tag = tag,
    });
    defer cell.deinit();
    return drawer.textFieldEx(@src(), field_ids + id, buffer, .{ .fill_cell = true, .flush_cell = true, .placeholder = options.placeholder, .font = options.font }).enter_pressed;
}

/// `textFieldEx` keeps a field's focus by its number alone: the settings' are
/// their own range.
const field_ids: usize = 0x7000;

/// A paragraph straight on the page, outside its cards.
pub fn paragraph(src: std.builtin.SourceLocation, id: usize, text: []const u8, color: dvui.Color, tag: ?[]const u8) void {
    chrome.words(src, text, .{ .id_extra = id, .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = color }, .padding = .{ .x = textColumn(), .w = text_inset }, .tag = tag });
}

/// A paragraph in a card, or in a box with a padding of its own.
pub fn words(src: std.builtin.SourceLocation, id: usize, text: []const u8, color: dvui.Color, tag: ?[]const u8) void {
    chrome.words(src, text, .{ .id_extra = id, .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = color }, .padding = tight, .tag = tag });
}

// ─── The footer ─────────────────────────────────────────────────────────────

/// What a page's footer takes from its height.
pub fn footerHeight() f32 {
    const theme = ds.tokens.current;
    const button = layout.snap(layout.control_height);
    const text = layout.snapUp(footer_words);
    return layout.snap(theme.space_md) + if (narrow()) button + text else @max(button, text);
}

/// An open footer: draw its buttons, then `end()`.
pub const Footer = struct {
    outer: *dvui.BoxWidget,
    buttons: *dvui.BoxWidget,
    text: []const u8,
    problem: bool,
    tag: ?[]const u8,

    pub fn end(self: Footer) void {
        self.buttons.deinit();
        if (!narrow()) self.say();
        self.outer.deinit();
    }

    fn say(self: Footer) void {
        if (self.text.len == 0) {
            if (footer_words != 0) dvui.refresh(null, @src(), self.outer.data().id);
            footer_words = 0;
            return;
        }
        const theme = ds.tokens.current;
        const cell = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = if (narrow()) 0 else 0.5 });
        const id = cell.data().id;
        defer {
            cell.deinit();
            // What the words ask for at the width they had, for the next frame.
            const tall = if (dvui.minSizeGet(id)) |size| size.h else 0;
            if (@abs(tall - footer_words) > 0.5) dvui.refresh(null, @src(), id);
            footer_words = tall;
        }
        chrome.words(@src(), self.text, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = if (self.problem) theme.destructive else chrome.onGlass(.weak) },
            .padding = .{ .x = textColumn(), .w = text_inset },
            .tag = self.tag,
        });
    }
};

/// The bottom of a page that applies its draft: what is wrong with it
/// (`problem`, tagged), or that it is not applied yet, beside its buttons.
pub fn footer(src: std.builtin.SourceLocation, problem: []const u8, problem_tag: ?[]const u8) Footer {
    const wrong = problem.len > 0;
    return footerSaying(src, if (wrong) problem else if (page_dirty) "Not applied yet." else "", wrong, if (wrong) problem_tag else null);
}

/// A footer with words of its own beside its buttons.
pub fn footerSaying(src: std.builtin.SourceLocation, text: []const u8, problem: bool, tag: ?[]const u8) Footer {
    const theme = ds.tokens.current;
    const tall = footerHeight();
    const outer = dvui.box(src, .{ .dir = if (narrow()) .vertical else .horizontal, .gap = if (narrow()) 0 else layout.snap(theme.space_md) }, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = tall - layout.snap(theme.space_md) },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = tall - layout.snap(theme.space_md) },
        // Its buttons end where the cards above them do.
        .padding = .{ .y = layout.snap(theme.space_md), .w = gutter() },
    });
    var result: Footer = .{
        .outer = outer,
        .buttons = undefined,
        .text = text,
        .problem = problem,
        .tag = tag,
    };
    if (narrow()) result.say();
    result.buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .gravity_x = 1 });
    return result;
}

/// A page's main button: filled once there is something to apply.
pub fn applyButton(src: std.builtin.SourceLocation, text: []const u8, tag: []const u8, enabled: bool) bool {
    return ds.button(src, text).tag(tag).disabled(!enabled).variant(if (page_dirty) .filled else .outlined).size(.sm).draw();
}
