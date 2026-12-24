//! **The upgrade card** (`/upgrade`): the open project's upgrade to this
//! zigame, tried on a copy and shown before it is taken (docs/PACKAGING.md →
//! "Upgrading a project"). Try it on a copy starts the try off the frame;
//! the card says how far it is, then lists the differences worst first, with
//! Take it, Play it again and Leave it. Every click is one `upgrade_ops.act`,
//! the op `zigame upgrade` and the agent's `upgrade_project` call too. Nothing
//! here downloads, and nothing starts an agent turn.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const upgrade_ops = @import("../ops/upgrade_ops.zig");
const upgrade = @import("../project/upgrade.zig");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");

const Allocator = std.mem.Allocator;

pub const card_tag = "upgrade-card";
pub const try_tag = "upgrade.try";
pub const stop_tag = "upgrade.stop";
pub const take_tag = "upgrade.take";
pub const again_tag = "upgrade.again";
pub const leave_tag = "upgrade.leave";
pub const done_tag = "upgrade.done";
pub const close_tag = "upgrade.close";
/// Everything the card says under its title.
pub const words_tag = "upgrade.words";
/// The rows a report shows; the rest are counted under them.
pub const max_rows = 30;
/// As tall as what is in it (`fittedSheetRect`); past this the list scrolls.
pub const max_height: f32 = 600;
pub const width: f32 = 520;
/// With less room than this a row of three buttons is whole only when they
/// stand closer together.
const narrow_row: f32 = 260;

/// What the pane does after a frame of the card.
pub const Outcome = enum { none, close, taken };

pub const UpgradeCard = struct {
    open: bool = false,
    /// Holds `answer` and `problem`; reset at each click.
    arena: ?std.heap.ArenaAllocator = null,
    /// What the op last said about the project's try.
    answer: ?upgrade_ops.Answer = null,
    /// Why the last click was refused, as a sentence.
    problem: ?[]const u8 = null,
    /// Why there is nothing to try, asked at each click (`upgrade_ops.nothingFor`).
    nothing: ?[]const u8 = null,
    /// How far the try under way is, read each frame.
    phase: ?upgrade_ops.Phase = null,
    /// When the op was last asked about a try that another zigame plays, in the
    /// frame's time.
    asked_ns: i128 = 0,

    pub fn deinit(self: *UpgradeCard) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// Open it on the project's try as it is now: none, under way, or
    /// reported.
    pub fn show(self: *UpgradeCard, session: *Session) void {
        self.open = true;
        self.click(session, .{ .action = .report, .detail = true });
    }

    /// One click: `request` to the op. A refusal is kept as the card's
    /// problem, over the try as it then is.
    pub fn click(self: *UpgradeCard, session: *Session, request: api.UpgradeRequest) void {
        if (self.arena) |*arena| _ = arena.reset(.retain_capacity) else self.arena = .init(session.allocator);
        const arena = self.arena.?.allocator();
        self.problem = null;
        const answer = upgrade_ops.act(session, arena, request) catch |err| failed: {
            self.problem = std.fmt.allocPrint(arena, "The upgrade could not {s} ({s}). The log says more.", .{ @tagName(request.action), @errorName(err) }) catch "The upgrade did not answer.";
            break :failed upgrade_ops.Answer{ .state = "none", .note = "" };
        };
        if (std.mem.eql(u8, answer.state, "refused")) {
            self.problem = sentence(arena, answer.note);
            self.answer = upgrade_ops.act(session, arena, .{ .action = .report, .detail = true }) catch answer;
        } else if (std.mem.eql(u8, answer.state, "left")) {
            // Left, there is no try: the card starts over.
            self.answer = upgrade_ops.act(session, arena, .{ .action = .report, .detail = true }) catch answer;
        } else {
            self.answer = answer;
        }
        // Said once, by the first of the two.
        if (self.answer) |*now| now.put_back = now.put_back orelse answer.put_back;
        self.phase = upgrade_ops.progress(session);
        self.nothing = if (std.mem.eql(u8, self.answer.?.state, "none")) upgrade_ops.nothingFor(session, arena, session.engine_versions_host.ours) catch null else null;
    }

    /// A try that runs is followed each frame, and its report read once it ends.
    fn poll(self: *UpgradeCard, session: *Session) void {
        const answer = self.answer orelse return;
        if (!runs(answer)) return;
        self.phase = upgrade_ops.progress(session);
        if (self.phase != null) return;
        // What another zigame does is on the disk: not read each frame.
        const now = dvui.frameTimeNS();
        if (isElsewhere(answer) and now - self.asked_ns < std.time.ns_per_s) return;
        self.asked_ns = now;
        self.click(session, .{ .action = .report, .detail = true });
    }

    pub fn draw(self: *UpgradeCard, session: *Session, scene: ds.GlassSceneHandle, rect: dvui.Rect) Outcome {
        if (self.answer == null) self.show(session);
        self.poll(session);
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src()).rect(rect).scene(scene).tag(card_tag).padding(layout.snap(theme.space_lg)).gap(layout.snap(theme.space_sm)).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);
        var outcome = self.drawContent(session);

        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            if (event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handled = true;
                outcome = .close;
            }
        }
        return outcome;
    }

    fn drawContent(self: *UpgradeCard, session: *Session) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        {
            var header = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.control_height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height } });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Upgrade", .{}, .{ .font = ds.fontMedium(theme.font_size_lg), .gravity_y = 0.5, .padding = dvui.Rect.all(0), .color_text = .{ .color = chrome.onGlass(.primary) } });
            ds.spacer(@src());
            if (ds.iconButton(@src(), close_tag, ds.icons.x).variant(.ghost).tag(close_tag).draw()) outcome = .close;
        }
        var body = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
        defer body.deinit();
        const answer = self.answer orelse upgrade_ops.Answer{ .state = "none", .note = "" };
        // Before the words: their place is taken from the bottom, so in a low
        // window the words scroll and the buttons stay.
        const clicked = self.drawButtons(answer);
        self.drawWords(session, answer);
        // Only now: a click resets the memory the words are drawn from.
        if (clicked) |does| outcome = self.act(session, answer, does);
        return outcome;
    }

    /// The buttons of the page `answer` is on, and what the pressed one does.
    fn drawButtons(self: *UpgradeCard, answer: upgrade_ops.Answer) ?Does {
        const close: Button = .{ .caption = "Close", .tag = done_tag, .variant = .outlined, .does = .close };
        const buttons: []const Button = if (runs(answer))
            (if (isElsewhere(answer)) &.{close} else &.{.{ .caption = "Stop", .tag = stop_tag, .variant = .outlined, .does = .leave }})
        else if (std.mem.eql(u8, answer.state, "reported")) &.{
            .{ .caption = "Leave it", .tag = leave_tag, .variant = .ghost, .does = .leave_and_close },
            .{ .caption = "Play it again", .tag = again_tag, .variant = .outlined, .does = .again },
            .{ .caption = "Take it", .tag = take_tag, .variant = .filled, .does = .take },
        } else if (std.mem.eql(u8, answer.state, "failed")) &.{
            .{ .caption = "Close", .tag = done_tag, .variant = .ghost, .does = .close },
            .{ .caption = "Leave it", .tag = leave_tag, .variant = .outlined, .does = .leave },
            .{ .caption = "Try again", .tag = again_tag, .variant = .filled, .does = .again },
        } else if (std.mem.eql(u8, answer.state, "taken") or self.nothing != null) &.{close} else &.{
            .{ .caption = "Close", .tag = done_tag, .variant = .ghost, .does = .close },
            .{ .caption = "Try it on a copy", .tag = try_tag, .variant = .filled, .does = .start },
        };
        const theme = ds.tokens.current;
        const narrow = dvui.parentGet().data().contentRect().w < narrow_row;
        // At the right and the bottom of the card: what goes on comes last.
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(if (narrow) theme.space_2xs else theme.space_sm) }, .{ .gravity_x = 1, .gravity_y = 1, .margin = .{ .y = layout.snap(theme.space_sm) } });
        defer row.deinit();
        var clicked: ?Does = null;
        for (buttons, 0..) |button, index| {
            if (ds.button(@src(), button.caption).idExtra(index).variant(button.variant).size(.sm).tag(button.tag).draw()) clicked = button.does;
        }
        return clicked;
    }

    /// What the pressed button does, and what the pane does after.
    fn act(self: *UpgradeCard, session: *Session, answer: upgrade_ops.Answer, does: Does) Outcome {
        switch (does) {
            .close => return .close,
            .start => self.click(session, .{ .action = .start }),
            .leave => self.click(session, .{ .action = .leave }),
            .leave_and_close => {
                self.click(session, .{ .action = .leave });
                if (self.problem == null) return .close;
            },
            // Without a copy there is nothing to play again: it begins anew.
            .again => self.click(session, .{ .action = if (answer.copy.len > 0) .again else .start }),
            .take => {
                self.click(session, .{ .action = .take });
                if (self.answer) |now| if (std.mem.eql(u8, now.state, "taken")) return .taken;
            },
        }
        return .none;
    }

    /// What the card says of `answer`, in the room the title and the buttons leave.
    fn drawWords(self: *UpgradeCard, session: *Session, answer: upgrade_ops.Answer) void {
        const theme = ds.tokens.current;
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .tag = words_tag });
        defer column.deinit();
        const arena = self.arena.?.allocator();
        const from = if (answer.from.len > 0) answer.from else session.project.manifest().engine;
        const to = if (answer.to.len > 0) answer.to else session.engine_versions_host.ours;
        const versions = if (std.mem.eql(u8, from, to)) fmt(arena, "zigame {s}", .{to}) else fmt(arena, "zigame {s} → {s}", .{ from, to });
        if (from.len > 0) dvui.labelNoFmt(@src(), versions, .{}, .{ .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .padding = dvui.Rect.all(0) });
        if (answer.put_back) |words| banner(@src(), words, theme.warning);
        if (self.problem) |why| banner(@src(), why, theme.destructive);

        if (runs(answer))
            self.sayRunning(answer)
        else if (std.mem.eql(u8, answer.state, "reported"))
            self.sayReport(answer)
        else if (std.mem.eql(u8, answer.state, "taken"))
            sayTaken(answer)
        else if (std.mem.eql(u8, answer.state, "failed"))
            self.sayFailed(answer)
        else
            self.sayStart(from, to);
    }

    /// No try yet: what one does.
    fn sayStart(self: *UpgradeCard, from: []const u8, to: []const u8) void {
        const arena = self.arena.?.allocator();
        if (self.nothing) |why| return paragraph(@src(), sentence(arena, why), .secondary);
        const played = if (std.mem.eql(u8, from, to))
            "Some of this project is still written the way an older zigame wrote it. A copy is played, written anew and played again,"
        else
            fmt(arena, "A copy of the project is played on zigame {s}, brought forward to {s} and played again,", .{ from, to });
        paragraph(@src(), fmt(arena, "{s} and every difference is listed here, the worst first: how scenes and screens look, tests, replays and speed.", .{played}), .secondary);
        paragraph(@src(), "The project is not touched until you take it, and Undo brings it back. Nothing is downloaded.", .muted);
    }

    fn sayRunning(self: *UpgradeCard, answer: upgrade_ops.Answer) void {
        const arena = self.arena.?.allocator();
        if (isElsewhere(answer)) {
            paragraph(@src(), "Another zigame is trying it on a copy: a second window, or a command line. What it finds is shown here once it is done.", .secondary);
            return paragraph(@src(), "The project is not touched. Stop it where it runs.", .muted);
        }
        const phase = if (self.phase) |known| known.words() else answer.phase;
        paragraph(@src(), sentence(arena, fmt(arena, "trying it on a copy: {s}…", .{phase})), .secondary);
        paragraph(@src(), "The project is not touched. You can close this card; the try goes on, and the card shows it again.", .muted);
    }

    fn sayReport(self: *UpgradeCard, answer: upgrade_ops.Answer) void {
        const arena = self.arena.?.allocator();
        const found = answer.report orelse upgrade.Report{ .from = answer.from, .to = answer.to };
        const real = found.real();
        const summary = if (real > 0)
            fmt(arena, "{d} difference{s}, the worst first.", .{ real, plural(real) })
        else if (found.one_sided)
            fmt(arena, "Nothing failed on zigame {s}.", .{found.to})
        else if (found.compared.missed > 0)
            "No differences in what was compared."
        else
            fmt(arena, "No differences: it plays the same on zigame {s}.", .{found.to});
        paragraph(@src(), summary, .primary);
        const missed = found.compared.missed;
        if (missed > 0) banner(@src(), fmt(arena, "{d} thing{s} could not be compared. The rows \"{s}\" say why.", .{ missed, plural(missed), severityWord(.missed) }), ds.tokens.current.warning);
        if (found.one_sided) banner(@src(), sentence(arena, fmt(arena, "only zigame {s} played it, so nothing is compared with {s}. {s}", .{ found.to, found.from, found.one_sided_reason })), ds.tokens.current.warning);
        const shown = found.differences[0..@min(found.differences.len, max_rows)];
        for (shown, 0..) |difference, index| differenceRow(arena, difference, index);
        if (answer.differences > shown.len) paragraph(@src(), fmt(arena, "And {d} more.", .{answer.differences - shown.len}), .muted);
        if (!found.one_sided) {
            const compared = found.compared;
            paragraph(@src(), fmt(arena, "Compared: {d} picture{s}, {d} screen{s}, {d} test{s}, {d} replay{s}{s}.", .{
                compared.pictures,                            plural(compared.pictures),
                compared.screens,                             plural(compared.screens),
                compared.tests,                               plural(compared.tests),
                compared.replays,                             plural(compared.replays),
                if (compared.bench) " and the bench" else "",
            }), .muted);
        }
        for (found.steps, 0..) |step, index| {
            var names: std.ArrayList(u8) = .empty;
            for (step.changed, 0..) |change, at| names.print(arena, "{s}{s}", .{ if (at > 0) ", " else "", change.path }) catch {};
            numberedParagraph(@src(), index, fmt(arena, "Brought forward {s} → {s}: {s}.", .{ step.from, step.to, if (names.items.len > 0) names.items else "no file changed" }), .muted);
        }
        paragraph(@src(), "Fix what is named in the copy, then play it again: only the copy changes.", .muted);
        // A path, as long as the computer makes it: cut in a narrow card.
        if (answer.copy.len > 0) chrome.oneLine(@src(), answer.copy, .{}, .{ .font = ds.fontMono(ds.tokens.current.font_size_sm), .color_text = .{ .color = chrome.onGlass(.muted) }, .padding = dvui.Rect.all(0), .expand = .horizontal });
    }

    /// It stopped: why, and what became of the project.
    fn sayFailed(self: *UpgradeCard, answer: upgrade_ops.Answer) void {
        banner(@src(), sentence(self.arena.?.allocator(), answer.note), ds.tokens.current.destructive);
        paragraph(@src(), "The project is as it was.", .muted);
    }
};

/// What a press of a button does.
const Does = enum { close, start, leave, leave_and_close, again, take };
const Button = struct { caption: []const u8, tag: []const u8, variant: ds.tokens.Variant, does: Does };

fn sayTaken(answer: upgrade_ops.Answer) void {
    var buffer: [256]u8 = undefined;
    const said = std.fmt.bufPrint(&buffer, "The project runs on zigame {s} now, as one checkpoint. Undo brings back {s}.", .{ answer.to, answer.from }) catch "The project runs on the new zigame now, as one checkpoint.";
    paragraph(@src(), said, .primary);
}

fn runs(answer: upgrade_ops.Answer) bool {
    return std.mem.eql(u8, answer.state, "started") or std.mem.eql(u8, answer.state, "running");
}

/// Whether another zigame plays the try.
fn isElsewhere(answer: upgrade_ops.Answer) bool {
    return std.mem.eql(u8, answer.phase, upgrade_ops.played_elsewhere);
}

/// One difference, as one paragraph that wraps: its severity in its colour,
/// then what it is about and what changed. One paragraph, not a pill beside
/// words, so every row's words start on the card's one text column.
fn differenceRow(arena: Allocator, difference: upgrade.Difference, index: usize) void {
    const theme = ds.tokens.current;
    const bad = difference.severity == .broken or difference.severity == .diverged;
    const font = ds.font(theme.font_size_md);
    var words = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .expand = .horizontal, .background = false, .margin = dvui.Rect.all(0), .padding = dvui.Rect.all(0), .font = font, .id_extra = index });
    defer words.deinit();
    words.addText(severityWord(difference.severity), .{ .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = if (bad) theme.destructive else chrome.onGlass(.primary) } });
    words.addText("  ", .{});
    const about = kindWord(difference.kind);
    words.addText(sentence(arena, fmt(arena, "{s}{s}{s}: {s}", .{ about, if (about.len > 0) " " else "", difference.name, difference.what })), .{ .color_text = .{ .color = chrome.onGlass(.secondary) } });
}

/// What a difference is about, before its name; none where the name says it
/// ("frame time", "memory").
pub fn kindWord(kind: upgrade.Kind) []const u8 {
    return switch (kind) {
        .@"test" => "test",
        .save => "saved game",
        .replay => "replay",
        .picture => "scene",
        .screen => "screen",
        .speed, .memory => "",
        .file => "file",
        .engine => "engine",
    };
}

pub fn severityWord(severity: upgrade.Severity) []const u8 {
    return switch (severity) {
        .broken => "Broken",
        .diverged => "Diverged",
        .looks => "Looks different",
        .slower => "Slower",
        .missed => "Not compared",
        .note => "Note",
    };
}

fn paragraph(src: std.builtin.SourceLocation, text: []const u8, style: ds.LabelStyle) void {
    numberedParagraph(src, 0, text, style);
}

/// The `index`th paragraph of a loop.
fn numberedParagraph(src: std.builtin.SourceLocation, index: usize, text: []const u8, style: ds.LabelStyle) void {
    chrome.words(src, text, .{ .id_extra = index, .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = chrome.onGlass(style) }, .padding = dvui.Rect.all(0) });
}

/// Words on a tint of `tint`, edged with it: a refusal, or a side that
/// could not play.
fn banner(src: std.builtin.SourceLocation, text: []const u8, tint: dvui.Color) void {
    const theme = ds.tokens.current;
    var box = dvui.box(src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.statusWash(tint) },
        .color_border = .{ .color = tint },
        .border = ds.border(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = dvui.Rect.all(layout.snap(theme.space_sm)),
    });
    defer box.deinit();
    chrome.words(@src(), text, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .padding = dvui.Rect.all(0) });
}

fn fmt(arena: Allocator, comptime format: []const u8, values: anytype) []const u8 {
    return std.fmt.allocPrint(arena, format, values) catch "";
}

/// The op's words, made a sentence of their own: a capital and a full stop.
fn sentence(arena: Allocator, words: []const u8) []const u8 {
    if (words.len == 0) return words;
    const ends = std.mem.endsWith(u8, words, ".") or std.mem.endsWith(u8, words, "…");
    const text = std.fmt.allocPrint(arena, "{s}{s}", .{ words, if (ends) "" else "." }) catch return words;
    text[0] = std.ascii.toUpper(text[0]);
    return text;
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

test {
    _ = @import("upgrade_card_tests.zig");
}
