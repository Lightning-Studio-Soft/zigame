//! **Settings → Coding agents → each agent's accounts**: every one with how it stands, and
//! what can be done with it: sign in or out, change it, take it out of zigame, add another.
//! The person's own on this computer, for every project (`agent/accounts.zig`); which one a
//! project works with is picked in its chat.
//!
//! How they stand is asked beside the window (`agent/account_look.zig`) when the page opens
//! and after every change. Under an account stands one thing at a time: its form, its
//! sign-in, or the question whether to remove it. A page with more of them than a person
//! reads at a glance has a search over all, whatever agent they are of.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const account_form = @import("account_form.zig");
const account_look = @import("../agent/account_look.zig");
const account_mod = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const agent_api = @import("../agent/api.zig");
const chrome = @import("theme_dvui.zig");
const launch = @import("../agent/launch.zig");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const rows = @import("settings_rows.zig");
const search_field = @import("search_field.zig");
const setup = @import("../agent/setup.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const sign_in_panel = @import("sign_in_panel.zig");
const Ink = account_form.Ink;
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
/// The agent an `Outcome` is about.
pub const Provider = agent_api.Provider;
const Standing = account_look.Standing;
const log = @import("../util/log.zig").scoped(.agent);

/// The buttons of the first rows, in the page's order, and one Add an agent.
pub const sign_in_tags = rowTags("accounts.sign-in");
pub const sign_out_tags = rowTags("accounts.sign-out");
pub const change_tags = rowTags("accounts.change");
pub const remove_tags = rowTags("accounts.remove");
pub const set_up_tags = rowTags("accounts.set-up");
pub const state_tags = rowTags("accounts.state");
pub const remove_yes_tag = "accounts.remove-yes";
pub const remove_no_tag = "accounts.remove-no";
pub const search_tag = "accounts.search";
pub const search_clear_tag = "accounts.search.clear";
pub const add_tags = blk: {
    const providers = std.enums.values(Provider);
    var tags: [providers.len][]const u8 = undefined;
    for (providers, &tags) |provider, *tag| tag.* = "accounts.add-" ++ @tagName(provider);
    break :blk tags;
};

fn rowTags(comptime prefix: []const u8) [12][]const u8 {
    var tags: [12][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}-{d}", .{ prefix, index });
    return tags;
}

fn tagAt(tags: *const [12][]const u8, index: usize) ?[]const u8 {
    return if (index < tags.len) tags[index] else null;
}

/// What stands open under an account, or (with no account) at the end of an agent's list.
const Open = union(enum) {
    nothing,
    form: *account_form.Form,
    panel: *sign_in_panel.Panel,
    remove,
};

pub const Outcome = union(enum) {
    none,
    /// An account was added, changed or taken out, already on disk: words for the strip.
    changed: []const u8,
    /// "Set up": the chat brings its card for this agent (`ChatPane.setUpAgent`).
    set_up: Provider,
};

pub const Section = struct {
    allocator: ?Allocator = null,
    place: accounts.Place = .none,
    found: ?account_look.Standings = null,
    asked: ?*account_look.Asked = null,
    /// Something changed while it looked: once more.
    look_again: bool = false,
    /// `accounts.generation()` when it was asked.
    generation: u32 = 0,
    open: Open = .nothing,
    /// The account it stands under; "" at the end of `open_agent`'s list.
    open_id: [32]u8 = @splat(0),
    open_agent: Provider = .claude,
    /// A test's own computer and folder.
    options: ?setup.Options = null,
    test_place: ?accounts.Place = null,
    /// It does not ask for the keyboard: the page's arrow keys are the settings' own.
    search: search_field.Search = .{ .opening = false },

    /// The page opened: look at them all.
    pub fn show(self: *Section, allocator: Allocator) void {
        self.forget();
        self.search = .{ .opening = false };
        if (self.allocator == null) {
            self.allocator = allocator;
            self.place = self.test_place orelse .ofThisComputer(allocator);
        }
        self.look();
    }

    /// The page is left or the sheet closed: what stands open goes, and what was typed.
    pub fn forget(self: *Section) void {
        switch (self.open) {
            .form => |form| form.destroy(),
            .panel => |panel| panel.destroy(),
            .nothing, .remove => {},
        }
        self.open = .nothing;
    }

    pub fn deinit(self: *Section) void {
        self.forget();
        if (self.asked) |asked| asked.destroy();
        self.asked = null;
        if (self.found) |*found| found.deinit();
        self.found = null;
        if (self.allocator) |allocator| if (self.test_place == null) self.place.deinit(allocator);
        self.allocator = null;
    }

    fn look(self: *Section) void {
        const allocator = self.allocator orelse return;
        // Nothing waits on the frame: the one under way ends first.
        self.look_again = self.asked != null;
        if (self.look_again) return;
        self.generation = accounts.generation();
        // A test names its computer, or none is looked at.
        if (builtin.is_test and self.options == null) return;
        self.asked = account_look.Asked.start(allocator, self.options, self.place) catch |err| blk: {
            log.warn("could not look at the accounts: {s}", .{@errorName(err)});
            break :blk null;
        };
    }

    /// What runs beside the page: a look, a sign-in.
    fn pump(self: *Section) void {
        if (self.asked) |asked| if (asked.isDone()) {
            if (asked.take()) |fresh| {
                if (self.found) |*old| old.deinit();
                self.found = fresh;
            }
            asked.destroy();
            self.asked = null;
            if (self.look_again) self.look();
        } else dvui.refresh(null, @src(), null);
        if (self.open == .panel and self.open.panel.pump()) {
            accounts.noteSignIn();
            self.look();
        }
        // Changed at another door in this window (the setup card's form).
        if (self.asked == null and self.generation != accounts.generation()) self.look();
    }

    /// Draw each agent's card, from card number `first` on. `has_chat` false (the welcome
    /// screen): nobody is there to set one up.
    pub fn draw(self: *Section, first: usize, has_chat: bool) Outcome {
        self.pump();
        var outcome: Outcome = .none;
        if (self.found) |*found| if (found.condition != .fine) {
            rows.paragraph(@src(), 0x700, found.condition.sentence(), ds.tokens.current.destructive, null);
            return .none;
        };
        const all: []const Standing = if (self.found) |*found| found.all else &.{};
        self.search.draw(@src(), all.len, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search accounts" });
        if (self.search.text().len > 0 and !for (all) |*one| {
            if (self.isLeft(one)) break true;
        } else false) search_field.nothing(@src(), "account", self.search.text());
        var row_number: usize = 0;
        for (agent_api.offered_providers, 0..) |provider, index| {
            // An agent none of whose accounts is left goes with them.
            if (self.search.text().len > 0 and !for (all) |*one| {
                if (one.provider == provider and self.isLeft(one)) break true;
            } else false) continue;
            var card = rows.card(@src(), first + index, setup_offers.of(provider).name);
            defer card.end();
            if (index == 0) card.setting = .accounts;
            const from_it = self.drawAgent(&card, provider, &row_number, has_chat);
            if (from_it != .none) outcome = from_it;
        }
        return outcome;
    }

    fn drawAgent(self: *Section, card: *rows.Card, provider: Provider, row_number: *usize, has_chat: bool) Outcome {
        var outcome: Outcome = .none;
        const all: []const Standing = if (self.found) |*found| found.all else &.{};
        if (all.len == 0) card.note(@src(), 0x100, "Looking at this computer…", chrome.onGlass(.weak), null);
        for (all) |*one| {
            if (one.provider != provider or !self.isLeft(one)) continue;
            defer row_number.* += 1;
            if (self.drawAccount(card, one, row_number.*, has_chat)) outcome = .{ .set_up = provider };
            if (self.open != .nothing and self.isOpenUnder(one)) if (self.drawOpen(card, one, row_number.*)) |words| {
                outcome = .{ .changed = words };
            };
        }
        const adding = self.open == .form and self.open_agent == provider and self.open_id[0] == 0;
        if (adding) {
            if (self.drawOpen(card, null, 0x200)) |words| outcome = .{ .changed = words };
        } else if (all.len > 0) {
            const line = card.open(@src(), 0x300);
            defer line.deinit();
            if (ds.button(@src(), "Add account").tag(add_tags[@backingInt(provider)]).idExtra(@backingInt(provider)).variant(.outlined).size(.sm).draw()) self.openForm(.{ .agent = provider }, "", null);
        }
        return outcome;
    }

    /// Whether the search leaves `one`. What stands open under one stays, whatever is typed.
    fn isLeft(self: *const Section, one: *const Standing) bool {
        if (self.open != .nothing and self.isOpenUnder(one)) return true;
        return list_find.matches(self.search.text(), .{
            .name = one.name,
            .group = setup_offers.of(one.provider).name,
            .about = if (one.account) |account| account.folder else "",
        });
    }

    fn isOpenUnder(self: *const Section, one: *const Standing) bool {
        return self.open_agent == one.provider and std.mem.eql(u8, std.mem.sliceTo(&self.open_id, 0), one.id);
    }

    fn openUnder(self: *Section, provider: Provider, id: []const u8, open: Open) void {
        self.forget();
        self.open = open;
        self.open_agent = provider;
        self.open_id = @splat(0);
        const len = @min(id.len, self.open_id.len - 1);
        @memcpy(self.open_id[0..len], id[0..len]);
    }

    /// `id` null: a new account, at the end of the list.
    fn openForm(self: *Section, base: account_mod.Account, besides: []const u8, id: ?[]const u8) void {
        const form = account_form.Form.create(self.allocator.?, base, besides) catch |err| {
            log.err("the account's form did not open: {s}", .{@errorName(err)});
            return;
        };
        self.openUnder(base.agent, id orelse "", .{ .form = form });
    }

    /// True when "Set up" was pressed.
    fn drawAccount(self: *Section, card: *rows.Card, one: *const Standing, number: usize, has_chat: bool) bool {
        var help_buffer: [640]u8 = undefined;
        var line = card.rowAt(@src(), number, null, .{
            .name = one.name,
            .help = helpOf(&help_buffer, one, has_chat),
            .control = .wide,
            .words_tag = tagAt(&state_tags, number),
        });
        defer line.end();
        if (self.open != .nothing and self.isOpenUnder(one)) return false;
        const condition = one.condition;
        var set_up = false;
        // One button of the four is the likely one, and it stands first.
        const own_sign_in = !one.brings_sign_in and one.shares_with.len == 0;
        if (condition == .signed_out and own_sign_in) {
            if (button(@src(), "Sign in", .filled, tagAt(&sign_in_tags, number), number)) self.openPanel(one, false);
        } else if (condition == .ready and own_sign_in) {
            if (button(@src(), "Sign out", .outlined, tagAt(&sign_out_tags, number), number)) self.openPanel(one, true);
        } else if (has_chat and needsSetUp(one)) {
            set_up = button(@src(), "Set up", .outlined, tagAt(&set_up_tags, number), number);
        }
        if (button(@src(), "Change", .outlined, tagAt(&change_tags, number), number)) {
            self.openForm(one.account orelse .{ .id = one.id, .agent = one.provider }, "", one.id);
        }
        if (one.account != null and button(@src(), if (one.isUsual()) "Reset" else "Remove", .ghost, tagAt(&remove_tags, number), number)) self.openUnder(one.provider, one.id, .remove);
        return set_up;
    }

    fn openPanel(self: *Section, one: *const Standing, leaves: bool) void {
        const allocator = self.allocator.?;
        const executable = one.path orelse return;
        var set_up: ?*launch.SetUp = null;
        defer if (set_up) |held| held.release();
        if (one.account != null) {
            // Its secrets are read for this one start.
            var book = accounts.read(allocator, blocking_io.io(), self.place) catch return;
            defer book.deinit();
            const entry = book.find(one.id) orelse return self.look();
            switch (accounts.ready(allocator, blocking_io.io(), self.place, entry) catch return) {
                .set_up => |made| set_up = made,
                .problem => return self.look(),
            }
        }
        const panel = sign_in_panel.Panel.start(allocator, one.provider, one.id, one.name, executable, set_up, leaves) catch |err| {
            log.err("the sign-in did not start: {s}", .{@errorName(err)});
            return;
        };
        self.openUnder(one.provider, one.id, .{ .panel = panel });
    }

    /// What stands open under `one`, or at the end of the list.
    fn drawOpen(self: *Section, card: *rows.Card, one: ?*const Standing, number: usize) ?[]const u8 {
        const box = card.open(@src(), 0x1000 + number);
        defer box.deinit();
        // On the line the names above it start on. The question's words bring that themselves.
        const inset: f32 = if (self.open == .remove) 0 else rows.text_inset;
        var inner = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .expand = .horizontal, .padding = .{ .x = inset, .w = inset } });
        defer inner.deinit();
        const ink: Ink = .sheet();
        switch (self.open) {
            .nothing => {},
            .form => |form| switch (form.draw(ink)) {
                .none => {},
                .cancel => self.forget(),
                .save => if (form.save(self.place)) |id| {
                    self.allocator.?.free(id);
                    const was_there = form.isChange();
                    self.forget();
                    self.look();
                    return if (was_there) "Changed the account" else "Added the account";
                },
            },
            .panel => |panel| switch (panel.draw(ink)) {
                .none => {},
                .close => {
                    self.forget();
                    self.look();
                },
                .form => |way| {
                    const form = way.how.account;
                    self.openForm(.{ .agent = self.open_agent, .name = way.name, .variables = form.variables, .arguments = form.arguments }, form.besides, null);
                },
            },
            .remove => return self.drawRemove(one orelse return null, ink),
        }
        return null;
    }

    fn drawRemove(self: *Section, one: *const Standing, ink: Ink) ?[]const u8 {
        const theme = ds.tokens.current;
        var buffer: [320]u8 = undefined;
        const text = if (one.isUsual())
            std.fmt.bufPrint(&buffer, "Forget what you changed about {s}? It is then as zigame finds it on this computer. Its folder stays as it is.", .{one.name})
        else
            std.fmt.bufPrint(&buffer, "Take {s} out of zigame? Its secrets go, its folder and its conversations stay. A project that works with it asks you which account to use.", .{one.name});
        rows.words(@src(), 0, text catch "", ink.strong, null);
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer line.deinit();
        if (button(@src(), if (one.isUsual()) "Reset it" else "Remove it", .danger, remove_yes_tag, 0)) {
            accounts.remove(self.allocator.?, blocking_io.io(), self.place, one.id) catch |err| return accounts.sentenceOf(err, .fine);
            self.forget();
            self.look();
            return "Removed the account from zigame";
        }
        if (button(@src(), "Keep it", .ghost, remove_no_tag, 0)) self.forget();
        return null;
    }
};

fn button(src: std.builtin.SourceLocation, label: []const u8, variant: ds.tokens.Variant, tag: ?[]const u8, id: usize) bool {
    var made = ds.button(src, label).idExtra(id).variant(variant).size(.sm);
    if (tag) |text| made = made.tag(text);
    return made.draw();
}

/// Whether its program is what is wrong, which the setup card in the chat puts right.
fn needsSetUp(one: *const Standing) bool {
    const condition = one.condition orelse return false;
    return one.isUsual() and switch (condition) {
        .missing, .too_old, .does_not_start, .no_answer => true,
        .ready, .signed_out => false,
    };
}

/// The line under an account's name: how it stands, and what is its own.
pub fn helpOf(buffer: []u8, one: *const Standing, has_chat: bool) []const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    const state = one.words();
    if (one.condition != null and state.len > 0) {
        out.print("{c}{s}", .{ std.ascii.toUpper(state[0]), state[1..] }) catch {};
        if (one.version) |version| out.print(", {s}", .{version}) catch {};
        out.writeAll(".") catch {};
        // On the welcome screen there is no "Set up" beside it.
        if (!has_chat and needsSetUp(one)) out.writeAll(" Open a project to set it up.") catch {};
    } else out.writeAll(state) catch {};
    if (one.account) |account| {
        if (account.folder.len > 0) out.print(" Folder {s}.", .{account.folder}) catch {};
        // Signing in or out would be the other's too: those buttons are there alone.
        // Whoever brings a key pays with that, whatever the sign-in in the folder.
        if (one.shares_with.len > 0) out.print(" Same folder{s} as {s}.", .{ if (account_mod.bringsPayer(account)) "" else " and sign-in", one.shares_with }) catch {};
        if (account.program.len > 0) out.print(" Program {s}.", .{account.program}) catch {};
        if (account.variables.len > 0) {
            out.writeAll(" Sets ") catch {};
            for (account.variables, 0..) |variable, index| out.print("{s}{s}", .{ if (index > 0) ", " else "", variable.name }) catch {};
            out.writeAll(".") catch {};
        }
    }
    return out.buffered();
}

test {
    _ = @import("accounts_settings_tests.zig");
}
