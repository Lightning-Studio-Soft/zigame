//! **Settings → Permissions** (docs/PRIVACY.md → "What you always allow") — like Claude Code's
//! `/permissions`: what the agent runs here without asking (**Always
//! allowed**), what it is never allowed to run (**Always denied**: refused with
//! no card, and the agent is told why), each with its scope, when, and a
//! Remove; an **Add** that picks a tool that asks or takes a typed name, for
//! this project or every project; the line naming what always asks whatever
//! the lists say; and **Skip every permission prompt (dangerous)**, off by
//! default, turned on only through a confirmation that says what will run
//! without asking; last, **Turbo mode**'s switch (`permissions_turbo.zig`:
//! the policies with Turn on, the state, a copy of safe). The chat's
//! `/permissions` opens it; General's last section, Permissions, is its door.
//!
//! `zigame permissions <dir> ls|add|deny|rm|reset|bypass` and the `/` commands
//! are the same ops (`list_permissions`, `add_permission`,
//! `remove_permission`, `reset_permissions`, `set_permission_bypass`), none of
//! which is an agent's. Reads the lists when it opens (never on the draw path)
//! and after each change; a change is a notice, not a checkpoint: nothing in
//! the project changed — the answers are the person's, kept outside every
//! project.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const fitText = @import("chat_mentions.zig").fitText;
const chrome = @import("theme_dvui.zig");
const recent = @import("recent.zig");
const catalog = @import("permissions_catalog.zig");
pub const turbo_section = @import("permissions_turbo.zig");
const ops_api = @import("../ops/api.zig");
const permissions = @import("../project/permissions.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;

/// What a frame of the page asked the sheet to do.
pub const Outcome = union(enum) {
    none,
    back,
    /// A list or the switch changed; the caption is for the strip.
    changed: []const u8,
};

/// The tags a test clicks and looks for.
pub const open_tag = "settings.permissions.open";
pub const reset_tag = "permissions.reset";
pub const back_tag = "permissions.back";
pub const message_tag = "permissions.message";
pub const field_tag = "permissions.add.name";
pub const all_projects_tag = "permissions.add.all-projects";
pub const allow_tag = "permissions.add.allow";
pub const deny_tag = "permissions.add.deny";
/// "Skip every prompt…": opens the confirmation (off), never turns it on.
pub const bypass_tag = "permissions.bypass";
/// The confirmation's own "Skip every prompt" and Cancel.
pub const bypass_confirm_tag = "permissions.bypass.confirm";
pub const bypass_cancel_tag = "permissions.bypass.cancel";
/// "Turn off", while every prompt is skipped.
pub const bypass_off_tag = "permissions.bypass.off";
/// The box the page scrolls in: its rect is what of the page is on screen.
pub const viewport_tag = "permissions.viewport";
/// Rows drawn at most per list; the rest are counted (`zigame permissions ls` lists all).
pub const max_rows: usize = 12;
/// Each Always allowed row's Remove button, by row.
pub const remove_tags = rowTags("permissions.remove");
/// Each Always denied row's Remove button, by row.
pub const remove_denied_tags = rowTags("permissions.remove-denied");
/// Suggestions under Add's field: catalog names that match what is typed.
pub const max_suggestions: usize = 6;
pub const suggestion_tags = blk: {
    var tags: [max_suggestions][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("permissions.add.pick-{d}", .{index});
    break :blk tags;
};

fn rowTags(comptime prefix: []const u8) [max_rows][]const u8 {
    var tags: [max_rows][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}-{d}", .{ prefix, index });
    return tags;
}

/// Longest tool name a row keeps (`project/permissions.max_tool_name`).
const max_tool_bytes: usize = 128;

/// One remembered answer, in the page's own storage (the sheet is a field of
/// the preview pane, and a draw must not allocate).
pub const Row = struct {
    tool: [max_tool_bytes]u8 = undefined,
    tool_len: usize = 0,
    /// A project tool: its answer is for its tools file as it was then.
    project_tool: bool = false,
    at: i64 = 0,
    /// For every project, not only this one.
    all_projects: bool = false,

    pub fn name(self: *const Row) []const u8 {
        return self.tool[0..self.tool_len];
    }

    fn set(self: *Row, tool: []const u8) void {
        self.tool_len = @min(tool.len, max_tool_bytes);
        @memcpy(self.tool[0..self.tool_len], tool[0..self.tool_len]);
    }
};

pub const Page = struct {
    /// The rows `show` read, at most `max_rows` of each list. On the heap,
    /// allocated when the lists are read (never on the draw path) and freed
    /// by the next read and by `deinit`: the page lives inside the preview
    /// pane, whose size every test fixture that holds one on the stack pays
    /// for. `rows_storage` holds both; `rows` and `denied_rows` slice it.
    rows_storage: []Row = &.{},
    rows: []Row = &.{},
    denied_rows: []Row = &.{},
    rows_allocator: ?Allocator = null,
    /// How many each list holds (past `max_rows` too).
    total: usize = 0,
    denied_total: usize = 0,
    /// The store is a file on this computer (false: none — an Always allow
    /// lasts one session).
    kept: bool = true,
    /// The lists could be read.
    read_ok: bool = false,
    /// The person's switch in the store, and whether this project is trusted
    /// (the switch is honoured only then).
    bypass: bool = false,
    trusted: bool = true,
    /// The confirmation is open (Skip every prompt… was pressed).
    confirming: bool = false,
    /// Add's field (a typed name, or a suggestion's).
    typed: [max_tool_bytes]u8 = @splat(0),
    /// The field held the keyboard last frame (its border is the accent then).
    field_focused: bool = false,
    all_projects: bool = false,
    message_text: [160]u8 = @splat(0),
    message_len: usize = 0,
    message_is_problem: bool = false,
    scroll: dvui.ScrollInfo = .{},
    /// **Turbo mode**, the page's last section (`permissions_turbo.zig`):
    /// the policies with Turn on, the state, and a copy of safe.
    turbo: turbo_section.Section = .{},

    /// Free the rows and the Turbo policies.
    pub fn deinit(self: *Page) void {
        if (self.rows_allocator) |owner| owner.free(self.rows_storage);
        self.rows_storage = &.{};
        self.rows = &.{};
        self.denied_rows = &.{};
        self.rows_allocator = null;
        self.turbo.deinit();
    }

    /// Read the lists the page shows, and the Turbo policies (on open, and
    /// after every change).
    pub fn show(self: *Page, session: *Session, allocator: Allocator) void {
        self.deinit();
        self.turbo.read(allocator, session.io);
        self.read_ok = false;
        self.total = 0;
        self.denied_total = 0;
        var listed = session.ops().listPermissions(allocator) catch {
            self.setMessage(true, "The permissions could not be read.", .{});
            return;
        };
        defer listed.deinit();
        const allowed_count = @min(listed.tools.len, max_rows);
        const denied_count = @min(listed.denied.len, max_rows);
        const storage = allocator.alloc(Row, allowed_count + denied_count) catch {
            self.setMessage(true, "The permissions could not be read.", .{});
            return;
        };
        self.rows_storage = storage;
        self.rows = storage[0..allowed_count];
        self.denied_rows = storage[allowed_count..];
        self.rows_allocator = allocator;
        self.read_ok = true;
        self.kept = listed.file.len > 0;
        self.total = listed.tools.len;
        self.denied_total = listed.denied.len;
        self.bypass = listed.bypass;
        self.trusted = listed.trusted;
        for (self.rows, listed.tools[0..allowed_count]) |*entry, tool| {
            entry.* = .{ .project_tool = tool.digest.len > 0, .at = tool.allowed_at, .all_projects = tool.all_projects };
            entry.set(tool.tool);
        }
        for (self.denied_rows, listed.denied[0..denied_count]) |*entry, tool| {
            entry.* = .{ .at = tool.denied_at, .all_projects = tool.all_projects };
            entry.set(tool.tool);
        }
    }

    /// Opened fresh: the last action's words, a half-typed Add, an open
    /// confirmation and what Turbo mode's section last said go.
    pub fn open(self: *Page, session: *Session, allocator: Allocator) void {
        self.message_len = 0;
        self.confirming = false;
        self.typed = @splat(0);
        self.all_projects = false;
        self.turbo.forget();
        self.show(session, allocator);
    }

    /// Every Always allowed row this frame shows.
    pub fn slice(self: *const Page) []const Row {
        return self.rows;
    }

    /// Every Always denied row this frame shows.
    pub fn deniedSlice(self: *const Page) []const Row {
        return self.denied_rows;
    }

    /// Every prompt is skipped here: the switch is on in a trusted project.
    pub fn skipping(self: *const Page) bool {
        return self.bypass and self.trusted;
    }

    /// The line under the lists: what the last click did, or why it did not.
    pub fn message(self: *const Page) []const u8 {
        return self.message_text[0..self.message_len];
    }

    /// What Add's field holds, trimmed.
    pub fn typedName(self: *const Page) []const u8 {
        return std.mem.trim(u8, std.mem.sliceTo(&self.typed, 0), " \t");
    }

    /// Put a name in Add's field (a suggestion's click; a test).
    pub fn setTyped(self: *Page, name: []const u8) void {
        self.typed = @splat(0);
        const length = @min(name.len, self.typed.len - 1);
        @memcpy(self.typed[0..length], name[0..length]);
    }

    fn setMessage(self: *Page, problem: bool, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.message_text, format, args) catch self.message_text[0..0];
        self.message_len = text.len;
        self.message_is_problem = problem;
    }

    fn remove(self: *Page, session: *Session, allocator: Allocator, entry: *const Row, kind: ops_api.PermissionKind) ?[]const u8 {
        var name_buffer: [max_tool_bytes]u8 = undefined;
        const name = name_buffer[0..entry.tool_len];
        @memcpy(name, entry.name());
        const all_projects = entry.all_projects;
        const removed = session.ops().removePermission(.{ .tool = name, .kind = kind, .all_projects = all_projects }) catch {
            self.setMessage(true, "{s} could not be removed; the log says why.", .{name});
            return null;
        };
        self.show(session, allocator);
        if (!removed) {
            self.setMessage(false, "{s} was already asking again.", .{name});
            return null;
        }
        self.setMessage(false, "{s} asks again, from its next call.", .{name});
        return self.message();
    }

    fn add(self: *Page, session: *Session, allocator: Allocator, kind: ops_api.PermissionKind) ?[]const u8 {
        var name_buffer: [max_tool_bytes]u8 = undefined;
        const typed = self.typedName();
        if (typed.len == 0) {
            self.setMessage(true, "Pick a tool or type its name first.", .{});
            return null;
        }
        const name = name_buffer[0..typed.len];
        @memcpy(name, typed);
        const where: []const u8 = if (self.all_projects) "in every project" else "in this project";
        const verb: []const u8 = if (kind == .allow) "allowed" else "denied";
        const added = session.ops().addPermission(.{ .tool = name, .kind = kind, .all_projects = self.all_projects }) catch {
            self.setMessage(true, "{s} could not be added; the log says why.", .{name});
            return null;
        };
        switch (added) {
            .refused => {
                if (std.mem.startsWith(u8, name, permissions.project_tool_prefix)) {
                    self.setMessage(true, "{s}: a project tool is allowed on its own card.", .{name});
                } else self.setMessage(true, "{s} always asks: it cannot be on a list.", .{name});
                return null;
            },
            .already => {
                self.setMessage(false, "{s} already was always {s} {s}.", .{ name, verb, where });
                return null;
            },
            .added => {},
        }
        self.show(session, allocator);
        self.typed = @splat(0);
        self.setMessage(false, "{s}: always {s} {s}.", .{ name, verb, where });
        return self.message();
    }

    fn reset(self: *Page, session: *Session, allocator: Allocator) ?[]const u8 {
        const count = session.ops().resetPermissions() catch {
            self.setMessage(true, "The list could not be cleared; the log says why.", .{});
            return null;
        };
        self.show(session, allocator);
        self.setMessage(false, "Every tool allowed here asks again ({d} forgotten).", .{count});
        return self.message();
    }

    fn setBypass(self: *Page, session: *Session, allocator: Allocator, on: bool) ?[]const u8 {
        self.confirming = false;
        const answer = session.ops().setPermissionBypass(on) catch {
            self.setMessage(true, "The switch could not be saved; the log says why.", .{});
            return null;
        };
        self.show(session, allocator);
        switch (answer) {
            .untrusted => {
                self.setMessage(true, "Not trusted on this computer: trust the project first.", .{});
                return null;
            },
            .on => self.setMessage(false, "Every permission prompt is skipped here now.", .{}),
            .off => self.setMessage(false, "Every permission prompt asks again here.", .{}),
        }
        return self.message();
    }

    pub fn draw(self: *Page, session: *Session, allocator: Allocator, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        var clicked: ?struct { list: ops_api.PermissionKind, index: usize } = null;
        var add_kind: ?ops_api.PermissionKind = null;
        var bypass_to: ?bool = null;
        var turbo_click: ?turbo_section.Click = null;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = viewport_tag });
            defer viewport.deinit();
            var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &self.scroll, .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) }, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
            defer scroll.deinit();
            var list = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .w = layout.snap(theme.space_lg) } });
            defer list.deinit();

            heading(@src(), 200, "Permissions");
            words(@src(), 0, "What the agent runs here without asking you, and what it may never run, whichever CLI asks. Kept for you on this computer, never in the project.", chrome.onGlass(.weak));
            if (self.read_ok and !self.kept) {
                words(@src(), 1, "This computer names no config folder, so nothing is kept: an Always allow lasts one editor session.", chrome.onGlass(.primary));
            }
            if (self.skipping()) {
                words(@src(), 2, "Every permission prompt is skipped in this project: the agent runs everything without asking, except what you always deny.", theme.destructive);
            }

            heading(@src(), 201, "Always allowed");
            if (self.read_ok and self.kept and self.rows.len == 0) {
                words(@src(), 3, "Nothing yet. Always allow on the chat's approval card adds a tool here, and so does Add below.", chrome.onGlass(.primary));
            }
            const now = recent.nowSeconds(session.io);
            for (self.rows, 0..) |*entry, index| {
                if (drawRow(entry, index, now, remove_tags[index])) clicked = .{ .list = .allow, .index = index };
            }
            if (self.total > self.rows.len) more(@src(), 4, self.total - self.rows.len);
            for (self.rows) |*entry| {
                if (!entry.project_tool) continue;
                words(@src(), 5, "A project tool (project_…) is allowed for its tools file as it was then: edit the file and it asks again.", chrome.onGlass(.weak));
                break;
            }

            heading(@src(), 202, "Always denied");
            if (self.read_ok and self.denied_rows.len == 0) {
                words(@src(), 6, "Nothing. A tool you deny is refused with no card, even while every prompt is skipped, and the agent is told why.", chrome.onGlass(.primary));
            }
            for (self.denied_rows, 0..) |*entry, index| {
                if (drawRow(entry, max_rows + index, now, remove_denied_tags[index])) clicked = .{ .list = .deny, .index = index };
            }
            if (self.denied_total > self.denied_rows.len) more(@src(), 7, self.denied_total - self.denied_rows.len);

            heading(@src(), 203, "Add");
            add_kind = self.drawAdd();
            words(@src(), 8, "Always asks, whatever these lists say: the plan card, the agent's questions to you, and the card that trusts a project. An Explain or plan turn changes nothing.", chrome.onGlass(.weak));

            heading(@src(), 204, "Skip every permission prompt (dangerous)");
            bypass_to = self.drawBypass();

            turbo_click = self.turbo.draw(session.project.root);
        }
        {
            var status = row(@src(), 100, 28);
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.message_len > 0) self.message() else "A Remove or an Add counts from the agent's next call.", .{ .ellipsize = true }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (self.message_len > 0 and self.message_is_problem) theme.destructive else chrome.onGlass(.weak) },
                .tag = if (self.message_len > 0) message_tag else null,
            });
        }
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = row(@src(), 101, layout.control_height);
        defer buttons.deinit();
        if (ds.button(@src(), "Ask again for everything").tag(reset_tag).disabled(!self.read_ok or self.total == 0).size(.sm).draw()) {
            if (self.reset(session, allocator)) |said| outcome = .{ .changed = said };
        }
        ds.spacer(@src());
        if (ds.button(@src(), "Back").tag(back_tag).size(.sm).draw()) return .back;
        if (clicked) |hit| {
            const entry = if (hit.list == .allow) &self.rows[hit.index] else &self.denied_rows[hit.index];
            if (self.remove(session, allocator, entry, hit.list)) |said| outcome = .{ .changed = said };
        }
        if (add_kind) |kind| {
            if (self.add(session, allocator, kind)) |said| outcome = .{ .changed = said };
        }
        if (bypass_to) |on| {
            if (self.setBypass(session, allocator, on)) |said| outcome = .{ .changed = said };
        }
        // Turn on and Turn off are asked of the chat (the shell's hand-over);
        // a copy of safe is a file of the person's, a notice for the strip.
        if (turbo_click) |click| {
            if (self.turbo.act(allocator, session.io, click)) |said| outcome = .{ .changed = said };
        }
        return outcome;
    }

    /// Add's field, its suggestions, "Every project", Allow and Deny.
    /// Answers which button was pressed.
    fn drawAdd(self: *Page) ?ops_api.PermissionKind {
        const theme = ds.tokens.current;
        var pressed: ?ops_api.PermissionKind = null;
        {
            // Each kind of row in its own group: a field with two buttons, the
            // suggestions and a checkbox are not one property table
            // (`ui_lint` → column).
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = row(@src(), 300, layout.control_height);
            defer line.deinit();
            if (self.nameField()) pressed = .allow;
            if (ds.button(@src(), "Allow").tag(allow_tag).size(.sm).gravityY(0.5).disabled(self.typedName().len == 0).draw()) pressed = .allow;
            if (ds.button(@src(), "Deny").tag(deny_tag).size(.sm).gravityY(0.5).disabled(self.typedName().len == 0).draw()) pressed = .deny;
        }
        {
            // The catalog's names that hold what is typed, two to a row in two
            // equal columns; a click fills the field. Empty: the first few
            // (the shell, the web).
            var picks: [max_suggestions][]const u8 = undefined;
            var count: usize = 0;
            const typed = self.typedName();
            for (catalog.tools) |name| {
                if (count == max_suggestions) break;
                if (std.mem.eql(u8, name, typed)) continue;
                if (typed.len > 0 and !containsIgnoreCase(name, typed)) continue;
                picks[count] = name;
                count += 1;
            }
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            const gap = layout.snap(theme.space_sm);
            var index: usize = 0;
            while (index < count) : (index += 2) {
                var line = row(@src(), 310 + index, layout.control_height);
                defer line.deinit();
                const half = layout.snapDown(@max(0, (line.data().contentRect().w - gap) / 2));
                for (index..@min(index + 2, count)) |at| {
                    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = at, .gravity_y = 0.5, .min_size_content = .{ .w = half }, .max_size_content = .{ .w = half, .h = dvui.max_float_safe } });
                    defer cell.deinit();
                    if (ds.button(@src(), picks[at]).idExtra(at).tag(suggestion_tags[at]).variant(.outlined).size(.sm).expand(.horizontal).gravityY(0.5).draw()) self.setTyped(picks[at]);
                }
            }
        }
        {
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = row(@src(), 330, layout.control_height);
            defer line.deinit();
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = 0, .h = layout.control_height }, .gravity_y = 0.5, .tag = all_projects_tag });
            _ = ds.checkbox(@src(), &self.all_projects).size(.sm).label("For every project").draw();
            cell.deinit();
        }
        return pressed;
    }

    /// **Add's field**: a dvui text entry over `typed` with the design
    /// system's look, no margin so it fills its row exactly (the text
    /// entry's default margin made it 20 px tall in a 28 px row). Answers
    /// whether Enter was pressed in it — a focused entry is handed the key
    /// first, so it is taken in the field's own event loop.
    fn nameField(self: *Page) bool {
        const theme = ds.tokens.current;
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = field_tag });
        defer cell.deinit();
        var options = ds.textInput(@src(), &self.typed).size(.sm).expand(.horizontal).inputOpts(if (self.field_focused) theme.accent else theme.border_input);
        options.gravity_y = 0.5;
        options.margin = .{};
        options.expand = .horizontal;
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{
            .text = .{ .buffer = &self.typed },
            .placeholder = "A tool's name: Bash, run_lua…",
            .placeholder_color = theme.text_ghost,
            .focus_border = false,
        }, options);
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
        entry.deinit();
        return entered;
    }

    /// The switch: off, a button that opens the confirmation; the
    /// confirmation, what will run without asking with Skip and Cancel; on, a
    /// Turn off. Answers what the person chose.
    fn drawBypass(self: *Page) ?bool {
        const theme = ds.tokens.current;
        if (self.skipping()) {
            words(@src(), 20, "On. Shell commands, file edits, downloads, the network, spending credits and publishing run without asking here.", theme.destructive);
            var line = row(@src(), 400, layout.control_height);
            defer line.deinit();
            if (ds.button(@src(), "Turn off").tag(bypass_off_tag).variant(.danger).size(.sm).gravityY(0.5).draw()) return false;
            return null;
        }
        if (!self.trusted) {
            words(@src(), 21, "Off. This project is not trusted on this computer, so prompts cannot be skipped in it: trust it first (General > Privacy).", chrome.onGlass(.primary));
            return null;
        }
        if (!self.confirming) {
            words(@src(), 22, "Off. On, the agent runs everything here without asking you: only what you always deny is still refused.", chrome.onGlass(.primary));
            var line = row(@src(), 401, layout.control_height);
            defer line.deinit();
            if (ds.button(@src(), "Skip every prompt…").tag(bypass_tag).variant(.outlined).size(.sm).gravityY(0.5).disabled(!self.read_ok or !self.kept).draw()) self.confirming = true;
            return null;
        }
        // No gap: a sentence's height is not on the 4 px grid, so a gap after
        // one is not either at 175 % (`ui_lint` → grid).
        var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.dangerWash() },
            .border = dvui.Rect.all(layout.snap(theme.border_width)),
            .color_border = .{ .color = theme.destructive },
            .corners = dvui.CornerRect.all(theme.radius_md),
            .padding = dvui.Rect.all(layout.snap(theme.space_sm)),
        });
        defer panel.deinit();
        words(@src(), 23, "Skip every permission prompt in this project?", theme.onDangerSoft());
        words(@src(), 24, permissions.bypass_warning, chrome.onGlass(.primary));
        words(@src(), 25, "It stays on for you in this project until you turn it off; the chat says so while it is on.", chrome.onGlass(.weak));
        var line = row(@src(), 402, layout.control_height);
        defer line.deinit();
        ds.spacer(@src());
        if (ds.button(@src(), "Cancel").tag(bypass_cancel_tag).size(.sm).gravityY(0.5).draw()) {
            self.confirming = false;
            self.setMessage(false, "Nothing changed: every prompt still asks.", .{});
        }
        if (ds.button(@src(), "Skip every prompt").tag(bypass_confirm_tag).variant(.danger).size(.sm).gravityY(0.5).draw()) return true;
        return null;
    }
};

/// A row's two lines, on whole pixels so the rows under it stay on the grid.
const two_lines: f32 = 40;

/// One remembered answer: its name over its scope and when, and a Remove.
/// Answers whether Remove was pressed.
///
/// Two lines, so the name has the row's width less Remove's: with scope and
/// when in lanes beside it, a 480 px sheet left a tool's name eight
/// characters ("build_na…"). Each part has a width set here, so Remove lines
/// up row after row whatever the texts are (`ui_lint` → column); a name
/// longer than its room is cut with "…" (a label asks for its whole text).
fn drawRow(entry: *const Row, index: usize, now: i64, tag: []const u8) bool {
    const theme = ds.tokens.current;
    const gap = layout.snap(theme.space_sm);
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layout.control_height) } });
    defer line.deinit();
    const name_font = ds.fontMono(theme.font_size_sm);
    const meta_font = ds.font(theme.font_size_sm);
    const label_pad: f32 = 12; // dvui's label padding, both sides
    // The button's own face and padding (`ds.button` .sm), with a little to spare.
    const remove_room = ds.fontBold(theme.font_size_sm).textSize("Remove").w + 2 * layout.snap(theme.space_md) + layout.snap(theme.space_xs);
    const text_w = layout.snapDown(@max(0, line.data().contentRect().w - remove_room - 2 * gap - label_pad));
    {
        var text = dvui.box(@src(), .{ .dir = .vertical }, .{ .gravity_y = 0.5, .min_size_content = .{ .w = text_w + label_pad, .h = layout.snap(two_lines) }, .max_size_content = .{ .w = text_w + label_pad, .h = dvui.max_float_safe } });
        defer text.deinit();
        var name_buffer: [max_tool_bytes + 8]u8 = undefined;
        dvui.labelNoFmt(@src(), fitText(name_font, entry.name(), text_w, &name_buffer), .{}, .{
            .padding = .{ .x = label_pad / 2, .y = layout.snap(theme.space_2xs), .w = label_pad / 2, .h = 0 },
            .font = name_font,
            .color_text = .{ .color = chrome.onGlass(.primary) },
        });
        var age_buffer: [48]u8 = undefined;
        var meta_buffer: [96]u8 = undefined;
        const meta = std.fmt.bufPrint(&meta_buffer, "{s} · {s}", .{ if (entry.all_projects) "every project" else "this project", recent.describeAge(&age_buffer, entry.at, now) }) catch "";
        var fitted_buffer: [104]u8 = undefined;
        dvui.labelNoFmt(@src(), fitText(meta_font, meta, text_w, &fitted_buffer), .{}, .{
            .padding = .{ .x = label_pad / 2, .y = 0, .w = label_pad / 2, .h = layout.snap(theme.space_2xs) },
            .font = meta_font,
            .color_text = .{ .color = chrome.onGlass(.weak) },
        });
    }
    ds.spacer(@src());
    return ds.button(@src(), "Remove").size(.sm).idExtra(index).tag(tag).gravityY(0.5).draw();
}

/// Whether `haystack` holds `needle`, ASCII letters in either case.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

fn more(src: std.builtin.SourceLocation, id_extra: usize, count: usize) void {
    var more_buffer: [96]u8 = undefined;
    words(src, id_extra, std.fmt.bufPrint(&more_buffer, "and {d} more (`zigame permissions . ls` lists them all)", .{count}) catch "and more", chrome.onGlass(.weak));
}

/// A section's title, in the accent like General's sections, on a row of
/// whole-pixel height so the rows under it stay on the physical grid.
pub fn heading(src: std.builtin.SourceLocation, id_extra: usize, title: []const u8) void {
    const theme = ds.tokens.current;
    var line = row(src, id_extra, 28);
    defer line.deinit();
    dvui.labelNoFmt(@src(), title, .{}, .{ .id_extra = id_extra, .gravity_y = 0.5, .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = theme.accent } });
}

/// The line General's Permissions section shows beside its button.
pub fn summary(buffer: []u8, page: *const Page) []const u8 {
    if (!page.read_ok) return "";
    if (page.skipping()) return "Every prompt skipped";
    if (!page.kept) return "Kept for one session only";
    if (page.total == 0 and page.denied_total == 0) return "Nothing yet";
    return std.fmt.bufPrint(buffer, "{d} allowed · {d} denied", .{ page.total, page.denied_total }) catch "";
}

pub fn row(src: std.builtin.SourceLocation, id_extra: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .id_extra = id_extra, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

/// Words that wrap to the page's width (dvui's label padding, so they start
/// on the sheet's text column).
pub fn words(src: std.builtin.SourceLocation, id_extra: usize, value: []const u8, color: dvui.Color) void {
    var layout_words = dvui.textLayout(src, .{ .break_lines = true }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = false,
        .margin = dvui.Rect.all(0),
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = color },
    });
    defer layout_words.deinit();
    layout_words.addText(value, .{});
}

test {
    _ = @import("permissions_settings_tests.zig");
    _ = @import("permissions_catalog.zig");
    _ = @import("permissions_turbo.zig");
}
