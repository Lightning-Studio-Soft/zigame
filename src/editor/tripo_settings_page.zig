//! **Settings → Art tools → Tripo** — the person links their own
//! Tripo account here, or with `zigame tripo key set` (the rule → 1,
//! Proposed: "set from Settings or the CLI, never read or set by the agent";
//! docs/ASSETS.md → "Tripo").
//!
//! The page says whether a key is set — never the key, not even a masked
//! piece of it — and where it is kept on this computer (`tripo.json` beside
//! `signing.json`, the person's alone). **Connect Tripo** opens a field that
//! shows a dot for every character typed or pasted; **Save key** (or Enter)
//! checks it with `tripo.key.clean` — the CLI's own check, its refusal in its
//! own words — and writes it with `tripo.key.save`. The typed bytes are then
//! wiped (`std.crypto.secureZero`), whether the key was kept or refused, and
//! so are they on Cancel, leaving the page and closing the sheet
//! (`forget`). **Forget the key** deletes the file (`tripo.key.clear`).
//!
//! **Not a capability of the agent**: there is no op, MCP tool or `/`
//! command behind this page (a person-only op must have a `/` door, which
//! would put the key in the chat), and nothing it draws carries the key, so
//! neither a screenshot nor `ui dump` can (`tripo_settings_tests.zig`). The
//! CLI calls the same `tripo.key` functions.
//!
//! The key's state is read
//! when the sheet opens and after each change (never on the draw path), from
//! `Session.tripo_host.key_file` when the host named one — a test's sandbox —
//! else the person's own file (`tripo.key.defaultPath`, none in a test
//! build). A change is a status-strip notice, never a checkpoint: nothing in
//! the project changed.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const chrome = @import("theme_dvui.zig");
const rows = @import("settings_rows.zig");
const Setting = @import("settings_catalog.zig").Setting;
const tripo_key = @import("../tripo/key.zig");
const blocking_io = @import("../util/blocking_io.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;

/// The tags a test clicks, types into and looks for.
pub const open_tag = "settings.tripo.open";
pub const link_tag = "tripo.link";
pub const field_tag = "tripo.key";
pub const save_tag = "tripo.save";
pub const cancel_tag = "tripo.cancel";
pub const forget_tag = "tripo.forget";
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
            self.setMessage(.problem, "The key file could not be read ({s}); Connect Tripo writes a new one.", .{@errorName(err)});
            return;
        }) {
            .not_set => .not_set,
            .set => .set,
            .not_ours => .not_ours,
        };
    }

    /// Opened: the last action's words go, the field is closed.
    pub fn open(self: *Page, session: *Session, allocator: Allocator) void {
        self.forget();
        self.message_len = 0;
        self.message_kind = .none;
        self.show(session, allocator);
    }

    /// **Wipe what was typed** and close the field: after Save (kept or
    /// refused), Cancel, and — through the sheet — when the page is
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
        self.setMessage(.good, "Connected: the key is saved on this computer.", .{});
        return "Connected Tripo on this computer (the key is yours, never part of the project)";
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

    /// **Open the key's field**, with the keyboard in it: the card's button, and
    /// the tour's "Connect Tripo". Nothing where there is no place for a key.
    pub fn link(self: *Page) void {
        if (self.path == null) return;
        self.wipeTyped();
        self.linking = true;
        self.focus_pending = true;
        self.message_len = 0;
        self.message_kind = .none;
    }

    /// **The account's card** on the Art tools page: connected or not, the
    /// field while a key is typed, and the buttons. Answers the strip's words
    /// when the key changed.
    pub fn drawCard(self: *Page, session: *Session, allocator: Allocator) ?[]const u8 {
        const theme = ds.tokens.current;
        const info = Setting.tripo.info();
        const weak = chrome.onGlass(.weak);
        var said: ?[]const u8 = null;
        var card = rows.card(@src(), 1, "Tripo");
        defer card.end();
        card.setting = .tripo;
        {
            var line = card.rowAt(@src(), 0, null, .{ .name = info.name, .help = summary(self), .control = .wide, .words_tag = status_tag });
            defer line.end();
            if (!self.linking) {
                const linked = self.state == .set;
                if (linked or self.state == .not_ours) {
                    if (ds.button(@src(), "Forget the key").tag(forget_tag).variant(.outlined).size(.sm).draw()) said = self.clear(session, allocator);
                }
                if (ds.button(@src(), if (linked) "Replace the key" else "Connect Tripo").tag(link_tag).disabled(self.path == null).variant(if (linked) .outlined else .filled).size(.sm).draw()) self.link();
            }
        }
        if (self.linking) {
            // Outside: https://www.tripo3d.ai/help/credit/how-do-credits-work, checked 2026-12-22
            var line = card.rowAt(@src(), 1, null, .{ .name = "API key", .help = "Paste the key from Tripo's developer platform (API keys); it starts with tsk_. It spends the credits you have there, not those of a plan on Tripo's website. Each character shows as a dot.", .control = .below });
            defer line.end();
            const entered = self.keyField();
            if (ds.button(@src(), "Cancel").tag(cancel_tag).variant(.ghost).size(.sm).gravityY(0.5).draw()) self.forget();
            if (ds.button(@src(), "Save key").tag(save_tag).variant(.filled).size(.sm).gravityY(0.5).draw() or entered) said = self.save(session, allocator);
        }
        if (self.message_len > 0) card.note(@src(), 0, self.message(), switch (self.message_kind) {
            .problem => theme.destructive,
            .good => theme.accent,
            .none => chrome.onGlass(.primary),
        }, message_tag);
        if (self.path) |path| {
            var where_buffer: [96 + std.Io.Dir.max_path_bytes]u8 = undefined;
            const where = std.fmt.bufPrint(&where_buffer, "Kept in {s}, yours alone on this computer: never in a project, never shown again, never given to the agent or a tool.", .{path}) catch "Kept on this computer, yours alone: never in a project, never given to the agent.";
            card.note(@src(), 2, where, weak, null);
        } else if (self.state == .nowhere) {
            card.note(@src(), 3, "This computer names no config folder (APPDATA, XDG_CONFIG_HOME or HOME), so there is nowhere to keep a key.", chrome.onGlass(.primary), null);
        }
        card.note(@src(), 1, "For models made from your pictures. zigame keeps no account of its own: each paid step runs on your key, and only on your yes.", weak, null);
        return said;
    }

    /// **The key's field**: a dvui text entry over `typed`, in password mode,
    /// so what it draws (and what a screenshot, `ui dump` or the
    /// accessibility tree can read) is one dot per character. Answers whether
    /// Enter was pressed in it.
    fn keyField(self: *Page) bool {
        const theme = ds.tokens.current;
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = field_tag });
        defer cell.deinit();
        var options = ds.textInput(@src(), &self.typed).size(.sm).expand(.horizontal).inputOpts(if (self.field_focused) theme.accent else theme.border_input);
        options.gravity_y = 0.5;
        options.margin = .{};
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{
            .text = .{ .buffer = &self.typed },
            .placeholder = "tsk_…",
            .placeholder_color = theme.text_ghost,
            .password_char = "●",
            .focus_border = false,
        }, options);
        if (self.focus_pending) {
            // The sheet first: after the tour the window behind it has the
            // keyboard.
            dvui.focusSubwindow(dvui.subwindowCurrentId(), null);
            dvui.focusWidget(entry.data().id, null, null);
        }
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

/// Whether the account is connected, in words: the line under its name.
pub fn summary(page: *const Page) []const u8 {
    return switch (page.state) {
        .unread => "",
        .nowhere => "No config folder here",
        .not_set => "Not connected",
        .set => "Connected on this computer",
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

test {
    _ = @import("tripo_settings_tests.zig");
}
