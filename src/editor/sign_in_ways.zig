//! **The ways into an agent, to choose from** (`agent/ways.zig`): the list the setup card
//! folds open and Settings shows, with only what the program that is there says it takes,
//! and the same in a terminal for whoever would rather type it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_api = @import("../agent/api.zig");
const launch = @import("../agent/launch.zig");
const ways = @import("../agent/ways.zig");
const blocking_io = @import("../util/blocking_io.zig");
const console_card = @import("../agent/console_process.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const Ink = @import("account_form.zig").Ink;

const Allocator = std.mem.Allocator;
const Provider = agent_api.Provider;

pub const list_tag = "sign-in-ways";
pub const terminal_tag = "sign-in-terminal";
pub const copy_terminal_tag = "sign-in-terminal-copy";
pub const code_tag = "sign-in-device-code";
pub const copy_code_tag = "sign-in-device-code-copy";

/// The button of each way, by its id.
pub fn wayTag(comptime id: []const u8) []const u8 {
    return "sign-in-way-" ++ id;
}

fn tagOf(way: *const ways.Way) ?[]const u8 {
    inline for (.{ "plan", "console", "sso", "device", "link", "key", "token", "gateway", "bedrock", "vertex", "cloud" }) |id| {
        if (std.mem.eql(u8, way.id, id)) return comptime wayTag(id);
    }
    return null;
}

/// **What the program's sign-in takes, asked beside the window** (`ways.askHelp`).
pub const Ask = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    thread: ?std.Thread = null,
    provider: Provider,
    executable: []u8,
    set_up: ?*launch.SetUp,
    done: std.atomic.Value(bool) = .init(false),
    help: []u8 = &.{},

    pub fn start(allocator: Allocator, provider: Provider, executable: []const u8, set_up: ?*launch.SetUp) error{ OutOfMemory, NoThread }!*Ask {
        const self = try allocator.create(Ask);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threaded = .init(std.heap.page_allocator, .{}),
            .provider = provider,
            .executable = try allocator.dupe(u8, executable),
            .set_up = set_up,
        };
        errdefer allocator.free(self.executable);
        errdefer self.threaded.deinit();
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return error.NoThread;
        if (set_up) |one| _ = one.retain();
        return self;
    }

    fn run(self: *Ask) void {
        self.help = ways.askHelp(std.heap.page_allocator, self.threaded.io(), self.provider, self.executable, self.set_up) catch &.{};
        self.done.store(true, .release);
    }

    /// Null while it is asked.
    pub fn answer(self: *const Ask) ?[]const u8 {
        return if (self.done.load(.acquire)) self.help else null;
    }

    pub fn destroy(self: *Ask) void {
        if (self.thread) |thread| thread.join();
        std.heap.page_allocator.free(self.help);
        self.threaded.deinit();
        if (self.set_up) |one| one.release();
        self.allocator.free(self.executable);
        self.allocator.destroy(self);
    }
};

/// The ways of `provider`, each with who it is for and its button. `help` null: still asked,
/// and a way that hangs on the answer waits. Answers the click.
pub fn drawList(provider: Provider, help: ?[]const u8, ink: Ink) ?*const ways.Way {
    const theme = ds.tokens.current;
    var click: ?*const ways.Way = null;
    var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_md) }, .{ .expand = .horizontal, .tag = list_tag });
    defer list.deinit();
    for (ways.of(provider), 0..) |*way, index| {
        if (!ways.isTaken(way, help orelse "")) continue;
        var item = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .id_extra = index, .expand = .horizontal });
        defer item.deinit();
        // Its words are the way itself where nothing can be pressed.
        if (way.how == .outside) {
            words(@src(), way.about, ink.weak);
            continue;
        }
        var button = layout.button(@src(), way.name, .outlined).idExtra(index);
        if (tagOf(way)) |tag| button = button.tag(tag);
        if (button.draw()) click = way;
        words(@src(), way.about, ink.weak);
    }
    if (help == null) words(@src(), "One moment: zigame asks the program which others it takes.", ink.weak);
    return click;
}

/// **"In a terminal instead"**: the whole line for this very account, with Copy. Answers a
/// click on that. A secret has no place in it, and it says so.
pub fn drawTerminal(provider: Provider, set_up: ?*const launch.SetUp, args: ?[]const []const u8, ink: Ink) ?[]const u8 {
    const theme = ds.tokens.current;
    const arena = dvui.currentWindow().arena();
    const command = ways.terminalCommand(arena, provider, set_up, args) catch return null;
    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
    defer box.deinit();
    words(@src(), "Or in a terminal instead:", ink.weak);
    theme_dvui.words(@src(), command, .{ .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = ink.strong }, .padding = dvui.Rect.all(0), .tag = terminal_tag });
    if (hasSecret(set_up)) words(@src(), "Set its secret variables there yourself: zigame shows them nowhere.", ink.weak);
    return if (layout.lineButton(@src(), "Copy the command").tag(copy_terminal_tag).draw()) command else null;
}

fn hasSecret(set_up: ?*const launch.SetUp) bool {
    const one = set_up orelse return false;
    for (one.account.variables) |variable| if (variable.secret) return true;
    return false;
}

/// The code to type on the maker's page, large enough to read across a table. Answers a
/// click on Copy.
pub fn drawCode(code: []const u8, ink: Ink) bool {
    const theme = ds.tokens.current;
    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
    defer box.deinit();
    words(@src(), "Open the page on any device and type this code there:", ink.weak);
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
    defer row.deinit();
    theme_dvui.oneLine(@src(), code, .{}, .{ .font = ds.fontMono(theme.font_size_lg), .color_text = .{ .color = ink.strong }, .padding = dvui.Rect.all(0), .gravity_y = 0.5, .tag = code_tag });
    return layout.button(@src(), "Copy the code", .outlined).gravityY(0.5).tag(copy_code_tag).draw();
}

/// Why the sign-in that `process` was ended without an account, when it said so in words
/// that are known; "" when nobody can tell.
pub fn whyNot(process: *console_card.ConsoleProcess, provider: Provider) []const u8 {
    var bytes: [8 * 1024]u8 = undefined;
    var spans: [64]console_card.ConsoleProcess.LineSpan = undefined;
    const copy = process.copyLines(&bytes, &spans);
    for (copy.spans) |span| if (ways.whyNot(provider, bytes[span.start..][0..span.len])) |sentence| return sentence;
    return "";
}

fn words(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color) void {
    theme_dvui.words(src, text, .{ .padding = dvui.Rect.all(0), .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = color } });
}

test {
    _ = @import("sign_in_ways_tests.zig");
}
