//! **Signing in to one account, or out of it**, from Settings: the maker's program runs with
//! that account's set-up, its page, its code and its other ways stand here, and at the end
//! the program is asked who it knows. What the chat's agent does meanwhile is untouched.
//!
//! `pump` asks what runs once a frame and draws nothing; `draw` draws, and its clicks count
//! after it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_api = @import("../agent/api.zig");
const agent_sign_in = @import("agent_sign_in.zig");
const launch = @import("../agent/launch.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const ways = @import("../agent/ways.zig");
const chat_pane = @import("chat_pane.zig");
const console_card = @import("../agent/console_process.zig");
const layout = @import("layout.zig");
const sign_in_ways = @import("sign_in_ways.zig");
const theme_dvui = @import("theme_dvui.zig");
const Ink = @import("account_form.zig").Ink;

const Allocator = std.mem.Allocator;
const Provider = agent_api.Provider;
const LinkRecorder = chat_pane.LinkRecorder;
const log = @import("../util/log.zig").scoped(.agent);

pub const panel_tag = "sign-in-panel";
pub const link_tag = "sign-in-panel-link";
pub const open_link_tag = "sign-in-panel-open-link";
pub const copy_link_tag = "sign-in-panel-copy-link";
pub const code_tag = "sign-in-panel-code";
pub const send_code_tag = "sign-in-panel-send-code";
pub const key_tag = "sign-in-panel-key";
pub const send_key_tag = "sign-in-panel-send-key";
pub const others_tag = "sign-in-panel-others";
pub const close_tag = "sign-in-panel-close";
pub const again_tag = "sign-in-panel-again";
pub const said_tag = "sign-in-panel-said";

pub const Outcome = union(enum) {
    none,
    /// It is over, or given up: the panel goes, and the account is looked at again.
    close,
    /// This way is an account of its own: its form.
    form: *const ways.Way,
};

/// How it ended.
const End = enum {
    signed_in,
    /// It was to sign in, and the program knows nobody.
    no_account,
    signed_out,
    /// It was to sign out, and the program still knows somebody.
    still_in,
};

const Step = union(enum) {
    /// Nothing runs: which way?
    choose,
    /// A field for what this way asks for.
    key: *const ways.Way,
    running,
    /// It ended: who does the program know now?
    asking,
    ended: End,
};

pub const Panel = struct {
    allocator: Allocator,
    provider: Provider,
    /// The account's, for whoever draws this under it.
    id: [32]u8 = @splat(0),
    name: []u8,
    executable: []u8,
    set_up: ?*launch.SetUp,
    leaves: bool,
    step: Step = .choose,
    others: bool = false,
    /// What runs, or ran last, and whether a key went with it.
    args: []const []const u8 = &.{},
    keyed: bool = false,
    process: ?*console_card.ConsoleProcess = null,
    probe: ?*console_card.Probe = null,
    ask: ?*sign_in_ways.Ask = null,
    /// Why it did not work; static.
    why: []const u8 = "",
    code: [1024]u8 = @splat(0),
    key: [4096]u8 = @splat(0),
    /// A test's, in place of the browser and the clipboard.
    recorder: ?*LinkRecorder = null,

    /// Begin: a sign-in the way the program goes by itself, or (`leaves`) the sign-out. The
    /// caller's to `destroy`.
    pub fn start(allocator: Allocator, provider: Provider, id: []const u8, name: []const u8, executable: []const u8, set_up: ?*launch.SetUp, leaves: bool) Allocator.Error!*Panel {
        const self = try allocator.create(Panel);
        errdefer allocator.destroy(self);
        const kept_name = try allocator.dupe(u8, name);
        errdefer allocator.free(kept_name);
        self.* = .{ .allocator = allocator, .provider = provider, .name = kept_name, .executable = try allocator.dupe(u8, executable), .set_up = if (set_up) |one| one.retain() else null, .leaves = leaves };
        const len = @min(id.len, self.id.len - 1);
        @memcpy(self.id[0..len], id[0..len]);
        const args = if (leaves) ways.signOut(provider) else ways.plainSignIn(provider);
        if (args) |given| self.run(given, null) else self.others = true;
        return self;
    }

    pub fn destroy(self: *Panel) void {
        self.drop();
        if (self.ask) |ask| ask.destroy();
        if (self.set_up) |one| one.release();
        std.crypto.secureZero(u8, &self.key);
        std.crypto.secureZero(u8, &self.code);
        self.allocator.free(self.name);
        self.allocator.free(self.executable);
        self.allocator.destroy(self);
    }

    pub fn isOf(self: *const Panel, id: []const u8) bool {
        return std.mem.eql(u8, std.mem.sliceTo(&self.id, 0), id);
    }

    fn drop(self: *Panel) void {
        if (self.process) |process| process.destroy();
        self.process = null;
        if (self.probe) |probe| probe.destroy();
        self.probe = null;
    }

    fn run(self: *Panel, args: []const []const u8, key: ?[]const u8) void {
        self.drop();
        std.crypto.secureZero(u8, &self.code);
        self.args = args;
        self.keyed = key != null;
        self.others = false;
        self.why = "";
        self.process = agent_sign_in.start(self.allocator, self.provider, self.executable, self.set_up, args, key) catch |err| {
            log.err("the sign-in did not start: {s}", .{@errorName(err)});
            self.why = "Its program did not start.";
            self.step = .{ .ended = if (self.leaves) .still_in else .no_account };
            return;
        };
        self.step = .running;
    }

    /// Once a frame. True when the account changed.
    pub fn pump(self: *Panel) bool {
        if (self.step == .running) if (self.process) |process| if (process.snapshotStatus().status != .running) {
            self.why = sign_in_ways.whyNot(process, self.provider);
            self.step = .asking;
            self.probe = console_card.Probe.start(self.allocator, self.provider, self.executable, self.set_up) catch |err| blk: {
                log.warn("could not ask the agent's sign-in status: {s}", .{@errorName(err)});
                self.step = .{ .ended = if (self.leaves) .still_in else .no_account };
                break :blk null;
            };
        };
        if (self.step == .asking) if (self.probe) |probe| if (probe.poll()) |answer| {
            probe.destroy();
            self.probe = null;
            const well = if (self.process) |process| process.snapshotStatus().exit_code == 0 else false;
            self.step = .{
                .ended = if (self.leaves)
                    // One that can't be asked is believed when it ended well.
                    (if (answer == .signed_in or (answer == .unknown and !well)) .still_in else .signed_out)
                    // Both: a login that ran out leaves credentials behind that still say "signed in".
                else if (well and answer != .signed_out) .signed_in else .no_account,
            };
            return true;
        };
        return false;
    }

    pub fn draw(self: *Panel, ink: Ink) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .tag = panel_tag });
        defer frame.deinit();
        switch (self.step) {
            .choose => {},
            .key => |way| self.drawKey(way, ink),
            .running => if (self.leaves) say(@src(), "Signing out…", ink.weak, null) else self.drawRunning(ink),
            .asking => say(@src(), "One moment: zigame asks its program who it knows.", ink.weak, null),
            .ended => |end| self.drawEnd(end, ink),
        }
        if (self.step == .running or self.step == .asking or (self.others and self.ask != null and self.ask.?.answer() == null)) dvui.refresh(null, @src(), null);
        if (!self.leaves) {
            if (!self.others and self.step != .asking and !self.isIn() and layout.foldButton(@src(), "Other ways to sign in", false).tag(others_tag).draw()) self.others = true;
            if (self.others) if (self.drawOthers(ink)) |way| {
                outcome = .{ .form = way };
            };
        }
        const over = self.step == .ended;
        if (layout.lineButton(@src(), if (over) "Close" else "Cancel").tag(close_tag).draw()) outcome = .close;
        return outcome;
    }

    fn isIn(self: *const Panel) bool {
        return self.step == .ended and self.step.ended == .signed_in;
    }

    fn drawOthers(self: *Panel, ink: Ink) ?*const ways.Way {
        if (self.ask == null) self.ask = sign_in_ways.Ask.start(self.allocator, self.provider, self.executable, self.set_up) catch null;
        const way = sign_in_ways.drawList(self.provider, if (self.ask) |ask| ask.answer() else "", ink) orelse return null;
        switch (way.how) {
            .browser, .device => |args| self.run(args, null),
            .key => {
                self.drop();
                self.others = false;
                self.step = .{ .key = way };
            },
            .account => return way,
            .outside => {},
        }
        return null;
    }

    fn drawRunning(self: *Panel, ink: Ink) void {
        const theme = ds.tokens.current;
        const process = self.process.?;
        var buffer: [320]u8 = undefined;
        say(@src(), std.fmt.bufPrint(&buffer, "Go on in your browser: sign in there with the account you want {s} to be, and say yes to {s}.", .{ self.name, setup_offers.of(self.provider).name }) catch "", ink.strong, null);
        var code_buffer: [ways.max_code_len]u8 = undefined;
        const device_code = process.codeText(&code_buffer);
        if (device_code.len > 0 and sign_in_ways.drawCode(device_code, ink)) self.goTo(device_code, true);
        var link_buffer: [console_card.max_link_bytes]u8 = undefined;
        const link = process.linkText(&link_buffer);
        if (link.len > 0) {
            theme_dvui.words(@src(), link, .{ .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = ink.weak }, .padding = dvui.Rect.all(0), .tag = link_tag });
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
            defer row.deinit();
            if (layout.button(@src(), "Open the page", .outlined).tag(open_link_tag).draw()) self.goTo(link, false);
            if (layout.button(@src(), "Copy", .ghost).tag(copy_link_tag).draw()) self.goTo(link, true);
        }
        if (device_code.len == 0 and process.acceptsInput()) {
            say(@src(), "If the browser shows a code, paste it here:", ink.weak, null);
            if (self.field(@src(), &self.code, code_tag, send_code_tag, "Paste the code", "Send", false)) {
                const code = std.mem.trim(u8, std.mem.sliceTo(&self.code, 0), " \t\r\n");
                if (code.len > 0) process.sendLine(code) catch |err| log.warn("the code did not reach the sign-in: {s}", .{@errorName(err)});
                std.crypto.secureZero(u8, &self.code);
            }
        }
        if (sign_in_ways.drawTerminal(self.provider, self.set_up, self.args, ink)) |command| self.goTo(command, true);
    }

    fn drawKey(self: *Panel, way: *const ways.Way, ink: Ink) void {
        var buffer: [320]u8 = undefined;
        say(@src(), std.fmt.bufPrint(&buffer, "zigame hands it to {s}, which keeps it; zigame does not.", .{setup_offers.of(self.provider).name}) catch "", ink.weak, null);
        if (!self.field(@src(), &self.key, key_tag, send_key_tag, way.how.key.label, "Use it", true)) return;
        const key = std.mem.trim(u8, std.mem.sliceTo(&self.key, 0), " \t\r\n");
        if (key.len > 0) self.run(way.how.key.args, key);
        std.crypto.secureZero(u8, &self.key);
    }

    fn drawEnd(self: *Panel, end: End, ink: Ink) void {
        var buffer: [480]u8 = undefined;
        const theme = ds.tokens.current;
        const text = switch (end) {
            .signed_in => std.fmt.bufPrint(&buffer, "{s} is signed in.", .{self.name}),
            .signed_out => std.fmt.bufPrint(&buffer, "{s} is signed out.", .{self.name}),
            .still_in => std.fmt.bufPrint(&buffer, "{s} is still signed in. {s}", .{ self.name, if (self.why.len > 0) self.why else if (ways.signOut(self.provider) == null) ways.gemini_sign_out else ways.stillSignedIn(self.set_up) }),
            .no_account => if (self.why.len > 0) std.fmt.bufPrint(&buffer, "{s}", .{self.why}) else std.fmt.bufPrint(&buffer, "The sign-in ended before {s} knew your account. Your browser may still show where it stopped.", .{setup_offers.of(self.provider).name}),
        } catch "";
        say(@src(), text, if (end == .no_account or end == .still_in) theme.destructive else ink.strong, said_tag);
        switch (end) {
            .no_account => if (layout.button(@src(), "Sign in again", .filled).tag(again_tag).draw()) {
                // The key is gone from here: it is asked for once more.
                if (self.keyed or self.args.len == 0) self.others = true else self.run(self.args, null);
            },
            .still_in => if (sign_in_ways.drawTerminal(self.provider, self.set_up, ways.signOut(self.provider), ink)) |command| self.goTo(command, true),
            .signed_in, .signed_out => {},
        }
    }

    /// A field and its button, in a box of their own: they need no common edge with the
    /// panel's other rows. True when either sends it.
    fn field(self: *Panel, src: std.builtin.SourceLocation, buffer: []u8, tag: []const u8, button_tag: []const u8, placeholder: []const u8, label: []const u8, hidden: bool) bool {
        _ = self;
        const theme = ds.tokens.current;
        var group = dvui.box(src, .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer group.deinit();
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer line.deinit();
        var cell = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = tag });
        const entry = ds.textInput(@src(), buffer).size(.sm).password(hidden).placeholder(placeholder).expand(.horizontal).draw();
        cell.deinit();
        return layout.button(@src(), label, .filled).gravityY(0.5).tag(button_tag).draw() or entry.enter_pressed;
    }

    /// Open the maker's page, or copy a text: a test's recorder in place of both.
    fn goTo(self: *Panel, text: []const u8, copy: bool) void {
        if (self.recorder) |recorder| {
            if (copy) LinkRecorder.keep(&recorder.copied_buffer, &recorder.copied_len, text) else LinkRecorder.keep(&recorder.opened_buffer, &recorder.opened_len, text);
            return;
        }
        if (copy or !dvui.openURL(.{ .url = text })) dvui.clipboardTextSet(text);
    }
};

fn say(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color, tag: ?[]const u8) void {
    theme_dvui.words(src, text, .{ .padding = dvui.Rect.all(0), .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = color }, .tag = tag });
}
test {
    _ = @import("sign_in_panel_tests.zig");
}
