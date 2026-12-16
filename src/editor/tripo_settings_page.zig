//! **Settings → General → Tripo account…** — the person links their own
//! Tripo account here, or with `zigame tripo key set` (the rule → 1,
//! Proposed: "set from Settings or the CLI, never read or set by the agent";
//! docs/ASSETS.md → "Tripo").
//!
//! The page says whether a key is set — never the key, not even a masked
//! piece of it — and where it is kept on this computer (`tripo.json` beside
//! `signing.json`, the person's alone). **Link Tripo** opens a field that
//! shows a dot for every character typed or pasted; **Save key** (or Enter)
//! checks it with `tripo.key.clean` — the CLI's own check, its refusal in its
//! own words — and writes it with `tripo.key.save`. The typed bytes are then
//! wiped (`std.crypto.secureZero`), whether the key was kept or refused, and
//! so are they on Cancel, Back, leaving the page and closing the sheet
//! (`forget`). **Forget the key** deletes the file (`tripo.key.clear`).
//!
//! **Not a capability of the agent**: there is no op, MCP tool or `/`
//! command behind this page (a person-only op must have a `/` door, which
//! would put the key in the chat), and nothing it draws carries the key, so
//! neither a screenshot nor `ui dump` can (`tripo_settings_tests.zig`). The
//! CLI calls the same `tripo.key` functions.
//!
//! A sub-page like Code signing… and Always allowed…: the key's state is read
//! when the sheet opens and after each change (never on the draw path), from
//! `Session.tripo_host.key_file` when the host named one — a test's sandbox —
//! else the person's own file (`tripo.key.defaultPath`, none in a test
//! build). A change is a status-strip notice, never a checkpoint: nothing in
//! the project changed.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const tripo_key = @import("../tripo/key.zig");
const blocking_io = @import("../util/blocking_io.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;

/// What a frame of the page asked the sheet to do.
pub const Outcome = union(enum) {
    none,
    back,
    /// Linked or forgotten; the caption is for the status strip.
    changed: []const u8,
};

/// The tags a test clicks, types into and looks for.
pub const open_tag = "settings.tripo.open";
pub const link_tag = "tripo.link";
pub const field_tag = "tripo.key";
pub const save_tag = "tripo.save";
pub const cancel_tag = "tripo.cancel";
pub const forget_tag = "tripo.forget";
pub const back_tag = "tripo.back";
pub const status_tag = "tripo.status";
pub const message_tag = "tripo.message";

/// What the page knows of the key.
pub const State = enum {
    /// Not read yet (the sheet has not opened).
    unread,
    /// The environment names no config folder: nowhere to keep a key.
    nowhere,
    not_set,
    set,
    /// A file is there that zigame did not write, or that holds no key.
    not_ours,
    /// The file could not be read at all (the message says why).
    unreadable,
};

/// What the line at the top of the page is saying.
pub const MessageKind = enum { none, problem, good };

/// Room for any key `clean` takes, with the white space and line ending a
/// paste brings: a paste longer than this is cut to it, and `clean` then
/// refuses it as too long rather than keeping a piece of it.
const typed_capacity = tripo_key.max_key_len + 8;

pub const Page = struct {
    state: State = .unread,
    /// Where the key is kept on this computer, when anywhere. On the heap,
    /// read with the state.
    path: ?[]u8 = null,
    path_allocator: ?Allocator = null,
    /// The field is open.
    linking: bool = false,
    /// What is typed or pasted into the field: a fixed, writable buffer the
    /// text entry edits in place, wiped by `forget`.
    typed: [typed_capacity]u8 = @splat(0),
    /// The field asks for the keyboard until it has it (dvui applies focus
    /// at the end of a frame).
    focus_pending: bool = false,
    field_focused: bool = false,
    message_kind: MessageKind = .none,
    message_buffer: [320]u8 = @splat(0),
    message_len: usize = 0,
    scroll: dvui.ScrollInfo = .{},

    /// Read the key's state and where it lives (the sheet's `show`, and after
    /// every change). Reads the file to tell, and wipes what it read.
    pub fn show(self: *Page, session: *Session, allocator: Allocator) void {
        self.freePath();
        const path = keyFile(session, allocator) orelse {
            self.state = .nowhere;
            return;
        };
        self.path = path;
        self.path_allocator = allocator;
        self.state = switch (tripo_key.state(allocator, blocking_io.io(), path) catch |err| {
            self.state = .unreadable;
            self.setMessage(.problem, "The key file could not be read ({s}); Link Tripo writes a new one.", .{@errorName(err)});
            return;
        }) {
            .not_set => .not_set,
            .set => .set,
            .not_ours => .not_ours,
        };
    }

    /// Opened from General: the last action's words go, the field is closed.
    pub fn open(self: *Page, session: *Session, allocator: Allocator) void {
        self.forget();
        self.message_len = 0;
        self.message_kind = .none;
        self.show(session, allocator);
    }

    /// **Wipe what was typed** and close the field: after Save (kept or
    /// refused), Cancel and Back, and — through the sheet — when the page is
    /// left or the sheet closes.
    pub fn forget(self: *Page) void {
        std.crypto.secureZero(u8, &self.typed);
        self.linking = false;
        self.focus_pending = false;
        self.field_focused = false;
    }

    /// Wipe, and free what `show` read.
    pub fn deinit(self: *Page) void {
        self.forget();
        self.freePath();
    }

    fn freePath(self: *Page) void {
        if (self.path) |path| if (self.path_allocator) |owner| owner.free(path);
        self.path = null;
        self.path_allocator = null;
    }

    /// The sentence at the top of the page.
    pub fn message(self: *const Page) []const u8 {
        return self.message_buffer[0..self.message_len];
    }

    /// Whether any byte of what was typed is still in the page.
    pub fn holdsTyped(self: *const Page) bool {
        for (self.typed) |byte| if (byte != 0) return true;
        return false;
    }

    fn setMessage(self: *Page, kind: MessageKind, comptime format: []const u8, args: anytype) void {
        self.message_kind = kind;
        const written = std.fmt.bufPrint(&self.message_buffer, format, args) catch blk: {
            var end: usize = self.message_buffer.len;
            while (end > 0 and (self.message_buffer[end - 1] & 0xC0) == 0x80) end -= 1;
            break :blk self.message_buffer[0..end];
        };
        self.message_len = written.len;
        // A sentence starts with a capital (`tripo.key.describe` does not).
        if (written.len > 0) self.message_buffer[0] = std.ascii.toUpper(self.message_buffer[0]);
        self.scroll = .{};
    }

    /// Check and keep what was typed; wipe it whatever happened.
    fn save(self: *Page, session: *Session, allocator: Allocator) ?[]const u8 {
        defer self.wipeTyped();
        const path = self.path orelse {
            self.setMessage(.problem, "This computer names no config folder (APPDATA, XDG_CONFIG_HOME or HOME), so there is nowhere to keep a key.", .{});
            return null;
        };
        const cleaned = tripo_key.clean(std.mem.sliceTo(&self.typed, 0)) catch |err| {
            self.setMessage(.problem, "{s}. Nothing was saved.", .{tripo_key.describe(err)});
            self.focus_pending = true;
            return null;
        };
        tripo_key.save(allocator, blocking_io.io(), path, cleaned) catch |err| {
            self.setMessage(.problem, "The key could not be saved ({s}); nothing changed.", .{@errorName(err)});
            return null;
        };
        self.linking = false;
        self.show(session, allocator);
        self.setMessage(.good, "Linked: the key is saved on this computer.", .{});
        return "Linked Tripo on this computer (the key is yours, never part of the project)";
    }

    /// Wipe the field and leave it open (a refused key is pasted again).
    fn wipeTyped(self: *Page) void {
        std.crypto.secureZero(u8, &self.typed);
    }

    fn clear(self: *Page, session: *Session, allocator: Allocator) ?[]const u8 {
        const path = self.path orelse return null;
        const removed = tripo_key.clear(blocking_io.io(), path) catch |err| {
            self.setMessage(.problem, "The key could not be forgotten ({s}); the file is still there.", .{@errorName(err)});
            return null;
        };
        self.show(session, allocator);
        if (!removed) {
            self.setMessage(.good, "No key was set.", .{});
            return null;
        }
        self.setMessage(.good, "Forgot the key: the file is deleted. Tripo steps need a key again.", .{});
        return "Forgot the Tripo key on this computer";
    }

    pub fn draw(self: *Page, session: *Session, allocator: Allocator, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        var entered = false;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(40)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "tripo.viewport" });
            defer viewport.deinit();
            var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &self.scroll, .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) }, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
            defer scroll.deinit();
            var fields = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .w = layout.snap(theme.space_lg) } });
            defer fields.deinit();

            {
                // The page's title, in the accent like General's sections, on
                // a row of whole-pixel height so the rows under it stay on the
                // physical grid.
                var title = row(@src(), 200, 28);
                defer title.deinit();
                dvui.labelNoFmt(@src(), "Tripo account", .{}, .{ .gravity_y = 0.5, .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = theme.accent } });
            }
            if (self.message_len > 0) words(@src(), 0, self.message(), switch (self.message_kind) {
                .problem => theme.destructive,
                .good => theme.accent,
                .none => chrome.onGlass(.primary),
            }, message_tag);
            // The state and the field first, so the field and what the last
            // Save said are on screen together; the words after.
            {
                var status = row(@src(), 0, 40);
                defer status.deinit();
                fieldLabel("Key");
                dvui.labelNoFmt(@src(), stateWords(self.state), .{}, .{ .gravity_y = 0.5, .expand = .horizontal, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .tag = status_tag });
            }
            if (self.linking) {
                entered = self.keyField();
                words(@src(), 4, "Paste the key from Tripo's site (API keys); it starts with tsk_. Each character shows as a dot.", chrome.onGlass(.weak), null);
            }
            if (self.path) |path| {
                var where_buffer: [96 + std.Io.Dir.max_path_bytes]u8 = undefined;
                const where = std.fmt.bufPrint(&where_buffer, "Kept in {s}, yours alone on this computer: never in a project, never shown again, never given to the agent or a tool.", .{path}) catch "Kept on this computer, yours alone: never in a project, never shown again, never given to the agent or a tool.";
                words(@src(), 2, where, chrome.onGlass(.weak), null);
            } else if (self.state == .nowhere) {
                words(@src(), 3, "This computer names no config folder (APPDATA, XDG_CONFIG_HOME or HOME), so there is nowhere to keep a key.", chrome.onGlass(.primary), null);
            }
            words(@src(), 1, "For models made from your pictures. zigame keeps no account of its own: each paid step runs on your key, and only on your yes.", chrome.onGlass(.weak), null);
        }
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = row(@src(), 1, layout.control_height);
        defer buttons.deinit();
        if (self.linking) {
            if (ds.button(@src(), "Save key").tag(save_tag).variant(.filled).size(.sm).draw() or entered) {
                if (self.save(session, allocator)) |said| outcome = .{ .changed = said };
            }
            if (ds.button(@src(), "Cancel").tag(cancel_tag).size(.sm).draw()) self.forget();
        } else {
            const linked = self.state == .set;
            if (ds.button(@src(), if (linked) "Replace the key" else "Link Tripo").tag(link_tag).disabled(self.path == null).variant(.filled).size(.sm).draw()) {
                self.wipeTyped();
                self.linking = true;
                self.focus_pending = true;
                self.message_len = 0;
                self.message_kind = .none;
            }
            if (ds.button(@src(), "Forget the key").tag(forget_tag).disabled(!(linked or self.state == .not_ours)).size(.sm).draw()) {
                if (self.clear(session, allocator)) |said| outcome = .{ .changed = said };
            }
        }
        ds.spacer(@src());
        if (ds.button(@src(), "Back").tag(back_tag).size(.sm).draw()) {
            self.forget();
            return .back;
        }
        return outcome;
    }

    /// **The key's field**: a dvui text entry over `typed`, in password mode,
    /// so what it draws (and what a screenshot, `ui dump` or the
    /// accessibility tree can read) is one dot per character. Answers whether
    /// Enter was pressed in it.
    fn keyField(self: *Page) bool {
        const theme = ds.tokens.current;
        var line = row(@src(), 2, 40);
        defer line.deinit();
        fieldLabel("API key");
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .tag = field_tag });
        defer cell.deinit();
        var options = ds.textInput(@src(), &self.typed).size(.sm).expand(.horizontal).inputOpts(if (self.field_focused) theme.accent else theme.border_input);
        options.gravity_y = 0.5;
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{
            .text = .{ .buffer = &self.typed },
            .placeholder = "tsk_…",
            .placeholder_color = theme.text_ghost,
            .password_char = "●",
            .focus_border = false,
        }, options);
        if (self.focus_pending) dvui.focusWidget(entry.data().id, null, null);
        // Enter keeps the key — taken in the field's own event loop, because a
        // focused text entry is handed the key first.
        var entered = false;
        for (dvui.events()) |*event| {
            if (!entry.matchEvent(event)) continue;
            if (event.evt == .key) {
                const key = event.evt.key;
                if (key.code == .enter or key.code == .kp_enter) {
                    event.handle(@src(), entry.data());
                    if (key.action == .down) entered = true;
                    continue;
                }
            }
            entry.processEvent(event);
        }
        entry.draw();
        self.field_focused = if (dvui.focusedWidgetId()) |id| id == entry.data().id else false;
        if (self.field_focused) self.focus_pending = false;
        entry.deinit();
        return entered;
    }
};

/// The words the Key row shows.
fn stateWords(state: State) []const u8 {
    return switch (state) {
        .unread => "",
        .nowhere => "Nowhere to keep one",
        .not_set => "Not set",
        .set => "Set",
        .not_ours => "A file zigame did not write (Link Tripo replaces it)",
        .unreadable => "Could not be read",
    };
}

/// The line General's Tripo section shows beside the button.
pub fn summary(page: *const Page) []const u8 {
    return switch (page.state) {
        .unread => "",
        .nowhere => "No config folder here",
        .not_set => "Not linked",
        .set => "Linked on this computer",
        .not_ours => "The key file is not zigame's",
        .unreadable => "The key file could not be read",
    };
}

/// The person's key file: the host's (a test's sandbox), else their own
/// beside `signing.json` — the file `tripo_ops` reads. Caller frees.
fn keyFile(session: *Session, allocator: Allocator) ?[]u8 {
    if (session.tripo_host.key_file) |path| return allocator.dupe(u8, path) catch null;
    return tripo_key.defaultPath(allocator);
}

fn row(src: std.builtin.SourceLocation, id_extra: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .id_extra = id_extra, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

/// A field's label: one fixed column, so every value starts on one edge.
fn fieldLabel(title: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(@src(), title, .{}, .{ .id_extra = std.hash.Wyhash.hash(0, title), .gravity_y = 0.5, .min_size_content = .{ .w = layout.snap(label_width) }, .max_size_content = .{ .w = layout.snap(label_width), .h = dvui.max_float_safe }, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) } });
}

/// The label column (Code signing…'s width, so the two pages line up).
const label_width: f32 = 96;

/// Words that wrap to the page's width, packed in the vertical list.
fn words(src: std.builtin.SourceLocation, id_extra: usize, value: []const u8, color: dvui.Color, tag: ?[]const u8) void {
    var layout_words = dvui.textLayout(src, .{ .break_lines = true }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = false,
        .margin = dvui.Rect.all(0),
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = color },
        .tag = tag,
    });
    defer layout_words.deinit();
    layout_words.addText(value, .{});
}

test {
    _ = @import("tripo_settings_tests.zig");
}
