//! **Quests in a running game** (docs/STORY.md → "Quests"): the session's end of
//! `story/quest_runner.zig`. It hands the runner each step's events, answers the
//! `{quest.*}` names a screen's words may use, and keeps the tracker up.
//!
//! **The tracker** is `ui/quest_screen.json` beside the engine's code: the tracked
//! quest and what there is to do now, on the right, while nothing else has the
//! players' attention (a menu, a film, a conversation), and for a moment how one
//! ended. A game that lists a screen called `tracker` gets that one instead
//! (`story_screen.zig`), and `"tracker": false` in its `Quests` shows none.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const story = @import("../story/story.zig");
const strings_mod = @import("../ui/strings.zig");
const ui = @import("../ui/mod.zig");
const film_ops = @import("film_ops.zig");
const story_screen = @import("story_screen.zig");
const log = @import("../util/log.zig").scoped(.story);

const Session = ops_mod.Session;
const Parts = story_screen.Parts;
const quests_mod = components.quests_mod;
const variables = components.variables_mod;
const Quest = quests_mod.Quest;
const control = story.quest_control;
const runner_mod = story.quest_runner;
const Plan = story.quest_file.Plan;
const StepState = story.quest_file.StepState;

pub const screen_name = "tracker";
pub const screen: story_screen.Own = .{ .name = screen_name, .path = "zigame:tracker", .json = @embedFile("../ui/quest_screen.json") };

/// Steps the tracker has room for.
const max_rows: usize = 6;
pub const box_widget = "QuestTracker";
const row_widget = "QuestStep";
/// Seconds the tracker tells how a quest ended.
const result_seconds: f32 = 4;
/// Longest text one name stands for.
const max_words: usize = components.ui_common.max_text_len;

/// The engine's own words, and the keys of strings.json that say them in another
/// language.
const Line = struct { key: []const u8, text: []const u8 };
const optional: Line = .{ .key = "quest.optional", .text = "(optional)" };

/// What this machine's tracker keeps, beside the world.
pub const Tracking = struct {
    /// What each quest was when it was last looked at, once it was.
    seen: [quests_mod.capacity]quests_mod.State = @splat(.off),
    has_looked: bool = false,
    /// The one that just ended, and for how long that is still told.
    ended: ?u8 = null,
    left: f32 = 0,
    /// The engine put the screen up, so it takes it down: a game may have its
    /// own up all the time.
    is_ours: bool = false,
};

// ─── The step ────────────────────────────────────────────────────────────────

fn frameOf(self: *Session) runner_mod.Frame {
    return .{ .cache = &self.stories.quests, .world = &self.world, .bus = &self.bus, .guest = self.net_guest };
}

/// Before the conversations and the time lines of a step, the bus open.
pub fn advance(self: *Session) void {
    if (!runner_mod.isUsed(&self.world)) return;
    const frame = frameOf(self);
    runner_mod.advance(&frame);
}

/// One of a step's events is told (`script_ops.noteGameEvent`).
pub fn hear(self: *Session, event: *const event_bus.Event) void {
    if (!runner_mod.isUsed(&self.world)) return;
    const frame = frameOf(self);
    runner_mod.hear(&frame, event);
}

/// Other quests are in the world at once, from a save: nothing ended just now.
pub fn wasLoaded(self: *Session) void {
    self.stories.tracking = .{ .is_ours = self.stories.tracking.is_ours };
}

/// Play, Stop or another scene: the tracker goes, and whatever the quests are
/// then is no news.
pub fn reset(self: *Session) void {
    if (self.stories.tracking.is_ours) _ = self.screens.remove(screen_name);
    self.stories.tracking = .{};
}

fn takeDown(self: *Session) void {
    if (self.stories.tracking.is_ours) screen.takeDown(self);
    self.stories.tracking.is_ours = false;
}

fn planOf(self: *Session, quest: *const Quest) ?*const Plan {
    return control.planOf(&self.stories.quests, quest.getName());
}

// ─── What a screen may say ───────────────────────────────────────────────────

/// What `name` asks of the quests. A variable the game has by that name is the
/// game's, as it was before there were quests.
fn askedOf(self: *const Session, name: []const u8) ?story.quest_name.Asked {
    const asked = story.quest_name.read(name) orelse return null;
    return if (variables.isDeclared(&self.world, name)) null else asked;
}

/// **The text `{quest.<x>}` shows**, in `buffer`; null for a name that is no
/// quest's. Nothing to say reads as empty.
pub fn bindingText(self: *Session, name: []const u8, buffer: []u8) ?[]const u8 {
    const asked = askedOf(self, name) orelse return null;
    const quest = questOf(self, &asked) orelse return "";
    const plan = planOf(self, quest) orelse return "";
    switch (asked.what) {
        .title => return wordsOf(self, plan.file.title, buffer),
        .text => return wordsOf(self, plan.file.text, buffer),
        .state => return stateWords(self, @tagName(control.stateOf(quest)), buffer),
        .progress => {
            const steps = plan.progress(quest);
            return std.fmt.bufPrint(buffer, "{d}/{d}", .{ steps[0], steps[1] }) catch "";
        },
        .step => |step| {
            const index = (if (step.place) |place| shownAt(plan, quest, place) else current(plan, quest)) orelse return "";
            const row = &plan.file.steps[index];
            if (step.what == .words) return wordsOf(self, row.text, buffer);
            if (step.what == .state) return stateWords(self, @tagName(plan.stateOf(quest, index)), buffer);
            const count = plan.countOf(&self.world, quest, index) orelse return "";
            var writer: std.Io.Writer = .fixed(buffer);
            if (step.what != .to) variables.formatNumber(&writer, count[0]) catch {};
            if (step.what == .progress) writer.writeByte('/') catch {};
            if (step.what != .count) variables.formatNumber(&writer, count[1]) catch {};
            return writer.buffered();
        },
    }
}

/// The same as a number, for a `Bar`: how much of it is done, 0 to 1; a `count`
/// and a `to` as they are.
pub fn bindingNumber(self: *Session, name: []const u8) ?f64 {
    const asked = askedOf(self, name) orelse return null;
    const quest = questOf(self, &asked) orelse return 0;
    const plan = planOf(self, quest) orelse return 0;
    switch (asked.what) {
        .title, .text, .state => return 0,
        .progress => {
            const steps = plan.progress(quest);
            return @as(f64, @floatFromInt(steps[0])) / @as(f64, @floatFromInt(@max(steps[1], 1)));
        },
        .step => |step| {
            const index = (if (step.place) |place| shownAt(plan, quest, place) else current(plan, quest)) orelse return 0;
            const count = plan.countOf(&self.world, quest, index) orelse
                return if (plan.stateOf(quest, index) == .done) 1 else 0;
            return switch (step.what) {
                .count => count[0],
                .to => count[1],
                .words, .state, .progress => if (count[1] > 0) count[0] / count[1] else 0,
            };
        },
    }
}

fn questOf(self: *Session, asked: *const story.quest_name.Asked) ?*const Quest {
    const quests = quests_mod.table(&self.world) orelse return null;
    const index = switch (asked.quest) {
        .tracked => quests.find(quests.getTracked()),
        .row => |row| if (row < quests.all().len) row else null,
        .name => |name| quests.find(name),
    } orelse return null;
    return &quests.quests[index];
}

/// Words of a quest's file: a line of strings.json for `@key`, with the game's
/// variables in it.
fn wordsOf(self: *Session, text: []const u8, buffer: []u8) []const u8 {
    return variables.resolve(&self.world, lineOf(self, text), buffer);
}

fn lineOf(self: *const Session, text: []const u8) []const u8 {
    const key = strings_mod.keyOf(text) orelse return text;
    return self.strings.lookup(key) orelse text;
}

/// `done`, or what strings.json says for `quest.done`.
fn stateWords(self: *const Session, word: []const u8, buffer: []u8) []const u8 {
    const key = std.fmt.bufPrint(buffer, story.facts.quest_word ++ "{s}", .{word}) catch return word;
    return self.strings.lookup(key) orelse word;
}

/// Whether a screen says anything of a step: nothing before it is come to, and
/// nothing of a hidden one before it is over.
fn isShown(plan: *const Plan, quest: *const Quest, index: usize) bool {
    const step = &plan.file.steps[index];
    if (step.text.len == 0) return false;
    return switch (plan.stateOf(quest, index)) {
        .off => false,
        .on => !step.hidden,
        .done, .failed => true,
    };
}

fn shownAt(plan: *const Plan, quest: *const Quest, place: usize) ?usize {
    var left = place;
    for (0..plan.file.steps.len) |index| {
        if (!isShown(plan, quest, index)) continue;
        if (left == 0) return index;
        left -= 1;
    }
    return null;
}

/// The first step there is to do: something to do before something not to do.
fn current(plan: *const Plan, quest: *const Quest) ?usize {
    var promise: ?usize = null;
    for (plan.file.steps, 0..) |*step, index| {
        if (!isShown(plan, quest, index) or plan.stateOf(quest, index) != .on) continue;
        if (!step.isPromise()) return index;
        if (promise == null) promise = index;
    }
    return promise;
}

// ─── The tracker ─────────────────────────────────────────────────────────────

/// **The tracker as it should be now**, before the screens' bindings are resolved,
/// so a step's `{coins}` goes the way of every other widget's.
pub fn tendScreen(self: *Session, dt: f32) void {
    // Steps run again, or run at once, are not seen.
    if (self.resimulating or self.stories.hurrying) return;
    const tracking = &self.stories.tracking;
    if (!runner_mod.isUsed(&self.world) and !tracking.is_ours) return;
    look(self);
    if (tracking.ended != null) {
        tracking.left -= dt;
        if (tracking.left <= 0) tracking.ended = null;
    }

    const up = self.screens.find(screen_name);
    const quest = wanted(self) orelse {
        if (tracking.is_ours) return takeDown(self);
        const instance = up orelse return;
        var parts: Parts = .{ .world = &instance.world };
        parts.show(box_widget, false);
        return;
    };
    const instance = up orelse blk: {
        const made = screen.put(self) catch return log.warn("no memory for the quests' tracker", .{});
        tracking.is_ours = true;
        break :blk made;
    };
    fill(self, instance, quest, tracking.ended != null);
}

/// Which of them ended since it was last looked.
fn look(self: *Session) void {
    const tracking = &self.stories.tracking;
    const quests = quests_mod.table(&self.world);
    for (&tracking.seen, 0..) |*seen, index| {
        const now: quests_mod.State = if (quests != null and index < quests.?.all().len) quests.?.quests[index].state else .off;
        if (tracking.has_looked and seen.* == .on and (now == .done or now == .failed)) {
            tracking.ended = @intCast(index);
            tracking.left = result_seconds;
        } else if (tracking.ended) |ended| {
            // A rollback took its end back, or it began again.
            if (ended == index and now != .done and now != .failed) tracking.ended = null;
        }
        seen.* = now;
    }
    tracking.has_looked = true;
}

/// The quest the tracker is about now: the one that just ended, else the tracked
/// one while it is on. None while something else is looked at.
fn wanted(self: *Session) ?*const Quest {
    const quests = quests_mod.table(&self.world) orelse return null;
    if (!quests.tracker or film_ops.hidesTracker(self)) return null;
    for (self.screens.shown()) |instance| {
        if (instance.captures_input and !std.mem.eql(u8, instance.name(), screen_name)) return null;
    }
    const index = if (self.stories.tracking.ended) |ended| ended else quests.find(quests.getTracked()) orelse return null;
    if (index >= quests.all().len) return null;
    const quest = &quests.quests[index];
    if (quest.state != .on and self.stories.tracking.ended == null) return null;
    return if (planOf(self, quest) != null) quest else null;
}

/// The widgets the engine fills, and what with (docs/STORY.md → "The tracker").
fn fill(self: *Session, instance: *ui.Instance, quest: *const Quest, over: bool) void {
    const plan = planOf(self, quest).?;
    var parts: Parts = .{ .world = &instance.world };
    parts.show(box_widget, true);
    if (screen.isIt(instance)) seeThrough(self, &parts);
    parts.say("QuestTitle", plan.file.title);
    var buffer: [max_words + 1]u8 = undefined;
    parts.show("QuestResult", over);
    if (over) {
        const word = stateWords(self, @tagName(quest.state), &buffer);
        parts.say("QuestResult", if (std.mem.eql(u8, word, "done")) "Done" else if (std.mem.eql(u8, word, "failed")) "Failed" else word);
        if (screen.isIt(instance)) parts.paint("QuestResult", if (quest.state == .done) "accent" else "danger");
    }
    var steps: [max_rows]usize = undefined;
    const count = pick(plan, quest, &steps);
    for (0..max_rows) |row| {
        var name_buffer: [32]u8 = undefined;
        const widget = std.fmt.bufPrint(&name_buffer, "{s}{d}", .{ row_widget, row + 1 }) catch unreachable;
        parts.show(widget, row < count);
        if (row >= count) continue;
        fillRow(self, &parts, widget, plan, quest, steps[row], screen.isIt(instance));
    }
}

/// The game is seen through the engine's box, a little, unless the theme says how
/// the box looks.
fn seeThrough(self: *const Session, parts: *Parts) void {
    if (self.theme.style("quest") != null) return;
    const box = parts.world.getComponentMut(parts.find(box_widget) orelse return, components.Panel) orelse return;
    const surface = self.theme.color("surface", "surface");
    var buffer: [9]u8 = undefined;
    components.ui_common.setString(&box.color, &box.color_len, story_screen.hexOf(&buffer, &.{ surface[0], surface[1], surface[2], surface[3] * 0.84 }));
}

fn fillRow(self: *Session, parts: *Parts, widget: []const u8, plan: *const Plan, quest: *const Quest, index: usize, own: bool) void {
    const step = &plan.file.steps[index];
    const state = plan.stateOf(quest, index);
    var buffer: [max_words + 1]u8 = undefined;
    const words = lineOf(self, step.text);
    parts.sayIn(widget, if (step.optional and state == .on)
        std.fmt.bufPrint(&buffer, "{s} {s}", .{ words, self.strings.lookup(optional.key) orelse optional.text }) catch words
    else
        words);
    var name_buffer: [32]u8 = undefined;
    inline for (.{ .{ "On", StepState.on }, .{ "Done", StepState.done }, .{ "Failed", StepState.failed } }) |mark| {
        parts.show(std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ widget, mark[0] }) catch unreachable, state == mark[1]);
    }
    const counter = std.fmt.bufPrint(&name_buffer, "{s}Count", .{widget}) catch unreachable;
    const far = if (state == .on) plan.countOf(&self.world, quest, index) else null;
    parts.show(counter, far != null);
    if (far) |count| {
        var count_buffer: [48]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&count_buffer);
        variables.formatNumber(&writer, count[0]) catch {};
        writer.writeByte('/') catch {};
        variables.formatNumber(&writer, count[1]) catch {};
        parts.say(counter, writer.buffered());
    }
    if (!own) return;
    // What is over steps back.
    const own_words = std.fmt.bufPrint(&name_buffer, "{s}Words", .{widget}) catch unreachable;
    parts.paint(own_words, if (state == .on) "" else "muted");
}

/// The steps there is room for, in the file's order: what there is to do, and as
/// many of the last that are over as still fit.
fn pick(plan: *const Plan, quest: *const Quest, out: *[max_rows]usize) usize {
    var taken: [story.quest_file.max_steps]bool = @splat(false);
    var count: usize = 0;
    for (0..plan.file.steps.len) |index| {
        if (count == max_rows) break;
        if (!isShown(plan, quest, index) or plan.stateOf(quest, index) != .on) continue;
        taken[index] = true;
        count += 1;
    }
    var index = plan.file.steps.len;
    while (index > 0 and count < max_rows) {
        index -= 1;
        if (taken[index] or !isShown(plan, quest, index)) continue;
        taken[index] = true;
        count += 1;
    }
    var at: usize = 0;
    for (taken, 0..) |is_taken, step| {
        if (!is_taken) continue;
        out[at] = step;
        at += 1;
    }
    return at;
}

/// **The engine's tracker is no wider than half a narrow window**, and as tall as what
/// is in it. `wide`: the window, in the screen's own pixels. Before every layout of it
/// (`screen_ops.Window`).
pub fn fit(instance: *ui.Instance, wide: f32) void {
    if (!screen.isIt(instance)) return;
    var parts: Parts = .{ .world = &instance.world };
    parts.size(box_widget, .{ @min(wide * 0.55, 420), 0 });
}

/// The engine's tracker with a quest in it, for measuring (`zigame screen <p>
/// layout tracker`).
pub fn openScratch(self: *Session) api.Error!*ui.Instance {
    const instance = try screen.scratch(self);
    var parts: Parts = .{ .world = &instance.world };
    parts.show(box_widget, true);
    parts.say("QuestTitle", "The way to the harbour");
    const rows = [_]struct { words: []const u8, count: []const u8 = "", done: bool = false }{
        .{ .words = "Find the key to the gate", .done = true },
        .{ .words = "Pick up three of the coins somebody lost by the well", .count = "1/3" },
        .{ .words = "Wake nobody (optional)" },
    };
    for (rows, 1..) |row, number| {
        var buffer: [32]u8 = undefined;
        const widget = std.fmt.bufPrint(&buffer, "{s}{d}", .{ row_widget, number }) catch unreachable;
        parts.show(widget, true);
        parts.sayIn(widget, row.words);
        var part: [32]u8 = undefined;
        parts.show(std.fmt.bufPrint(&part, "{s}On", .{widget}) catch unreachable, !row.done);
        parts.show(std.fmt.bufPrint(&part, "{s}Done", .{widget}) catch unreachable, row.done);
        const counter = std.fmt.bufPrint(&part, "{s}Count", .{widget}) catch unreachable;
        parts.show(counter, row.count.len > 0);
        parts.say(counter, row.count);
    }
    return instance;
}

test {
    _ = @import("quest_ops_tests.zig");
}
