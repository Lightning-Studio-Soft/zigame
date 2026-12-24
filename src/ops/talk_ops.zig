//! **Conversations in a running game** (docs/STORY.md → "Talk"): the session's
//! end of `story/talk_runner.zig`. The runner says what a conversation does;
//! here is what only the session has: what the players press, and the screen
//! with the words.
//!
//! **The mouse is presses too.** Over an answer it walks the focus there and a
//! click picks it, one press a step, as `ui_up`, `ui_down` and `ui_accept`: so a
//! match sends it as it sends a key, and a replay plays it back.
//!
//! **The screen** is `ui/talk_screen.json` beside the engine's code, in the
//! game's own theme: the conversation's words and answers, the subtitles of a
//! time line and of what is said in passing, and how to skip a film. A game that
//! wants its own lists a screen called `talk`: that one is shown instead, and the
//! widgets it names as the engine's are filled, of any kind (`fill`). Nothing on
//! it is part of the game's state.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const scripting = @import("../scripting/scripting.zig");
const story = @import("../story/story.zig");
const ui = @import("../ui/mod.zig");
const controller_ops = @import("controller_ops.zig");
const engine_screens = @import("engine_screens.zig");
const hands_ops = @import("hands_ops.zig");
const screen_ops = @import("screen_ops.zig");
const story_ops = @import("story_ops.zig");
const story_screen = @import("story_screen.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
const Entity = world_mod.Entity;
const World = world_mod.World;
const Session = ops_mod.Session;
const Talk = components.Talk;
const Timeline = components.Timeline;
const talk_mod = components.talk_mod;
const runner_mod = story.talk_runner;
const Press = runner_mod.Press;
const Parts = story_screen.Parts;
const eval = story.timeline_eval;

/// The screen, as every door names it.
pub const screen_name = "talk";
pub const screen: story_screen.Own = .{ .name = screen_name, .path = "zigame:talk", .json = @embedFile("../ui/talk_screen.json") };
/// The engine's own words on it, and the keys of strings.json that say them in
/// another language. `{keys}` is what is pressed, `{count}` how many.
const go_on: Line = .{ .key = "talk.go_on", .text = "{keys}: go on" };
const waiting: Line = .{ .key = "talk.waiting", .text = "Waiting for {count} more" };
const hold: Line = .{ .key = "talk.hold", .text = "Hold {keys} to skip" };
const Line = struct { key: []const u8, text: []const u8 };

/// Seconds the way to skip a film is shown after somebody pressed something.
const prompt_seconds: f32 = 3;
/// Steps a guest's own choice is shown before the host's word is taken for it.
const ahead_steps: u8 = 45;
/// Steps the mouse waits for a press of its own to arrive.
const patience: u8 = 90;

/// What the session keeps for its conversations, beside the world.
pub const Talking = struct {
    runner: runner_mod.Runner,
    /// What each player does this step.
    presses: [talk_mod.max_players]Press = @splat(.{}),
    pointer: Pointer = .{},
    /// Where this machine's player is among the answers, before the host has
    /// said so, on which line, and for how many steps.
    ahead: ?u8 = null,
    ahead_line: i32 = -1,
    ahead_for: u8 = 0,
    /// Seconds the way to skip a film is still shown.
    prompt: f32 = 0,
    /// Who has the screen up.
    shown: enum { nobody, engine, game } = .nobody,
    /// The colour a name has on it when nobody's own is asked for.
    name_color: Colour = .{},
    /// The words over the picture the last time it was looked, a number for them.
    told: u64 = 0,

    const Colour = struct {
        text: components.ui_common.ColorText = @splat(0),
        len: u8 = 0,
    };

    pub fn init(allocator: Allocator, root: []const u8) Talking {
        return .{ .runner = .init(allocator, root) };
    }

    pub fn deinit(self: *Talking) void {
        self.runner.deinit();
    }

    /// Play, Stop, another scene: the files stay read.
    pub fn reset(self: *Talking) void {
        const runner = self.runner;
        self.* = .{ .runner = runner };
        self.runner.warned.clearRetainingCapacity();
    }
};

/// The mouse over the answers of one line.
const Pointer = struct {
    line: i32 = -1,
    offered: i32 = 0,
    /// The buttons it stands for that are down this step.
    down: Press = .{},
    /// The answer it is over, and whether that one was clicked.
    goal: ?u8 = null,
    clicked: bool = false,
    /// A click with nothing to answer: go on.
    on: bool = false,
    /// Where the presses it has sent lead, and the steps since.
    expected: ?u8 = null,
    waited: u8 = 0,
};

// ─── What the players press ──────────────────────────────────────────────────

/// **At the start of a step**, once the slots' input is in: what every player
/// does about the conversation that asks them. It has the game's own actions
/// meanwhile, as a menu would.
pub fn takeInput(self: *Session, dt: f32) void {
    const talking = &self.stories.talking;
    talking.presses = @splat(.{});
    const entity = runner_mod.whoAsks(&talking.runner, &self.world) orelse {
        talking.pointer = .{};
        talking.ahead = null;
        return;
    };
    self.stories.takes_input = true;
    const talk = self.world.getComponent(entity, Talk).?;
    const script = talking.runner.cache.get(talk.getFile()) orelse return;
    const mine = screen_ops.MenuInput.of(self);
    const match = controller_ops.matchPlayer(self) != null;
    const busy = isMenuUp(self);
    for (&talking.presses, 1..) |*press, slot| {
        const snapshot = self.playerInput(@intCast(slot)) orelse break;
        const own = slot >= mine.first and slot <= mine.last;
        // A menu that is up here has what is pressed here. In a match nobody
        // else knows that it is, so there the press counts for both.
        if (own and busy and !match) continue;
        press.* = .{
            .accept = snapshot.actionPressed("ui_accept"),
            .up = snapshot.actionPressed("ui_up"),
            .down = snapshot.actionPressed("ui_down"),
            .hurry = snapshot.actionHeld("ui_back"),
        };
        if (!own or !press.hurry or !script.file.skip) continue;
        self.stories.skip_held = entity;
        // Held for long enough it was for this, and pauses nothing when it is
        // let go.
        if (talk.held[slot - 1] + 2 * dt >= runner_mod.hurry_seconds) self.stories.pause_waits = null;
    }
    if (self.resimulating) return;
    const player = mine.first - 1;
    const before = talking.pointer.down;
    point(self, entity, player, busy);
    // In a match the frame carries them (`addPointer`), to everybody.
    if (!match and player < talking.presses.len) {
        const press = &talking.presses[player];
        const down = talking.pointer.down;
        if (down.accept and !before.accept) press.accept = true;
        if (down.up and !before.up) press.up = true;
        if (down.down and !before.down) press.down = true;
    }
    lookAhead(self, entity, player);
}

/// The mouse as this machine's player presses it, into the frame a match sends
/// (`input_ops.captureInputPages`). Reads only.
pub fn addPointer(self: *const Session, slot: u8, snapshot: *scripting.InputSnapshot) void {
    if (controller_ops.matchPlayer(self) != slot) return;
    const down = self.stories.talking.pointer.down;
    if (down.accept) snapshot.setAction("ui_accept", true) catch {};
    if (down.up) snapshot.setAction("ui_up", true) catch {};
    if (down.down) snapshot.setAction("ui_down", true) catch {};
}

/// Whether a screen of the game has this machine's input now, the
/// conversation's own aside.
fn isMenuUp(self: *const Session) bool {
    const front = self.screens.front() orelse return false;
    return !std.mem.eql(u8, front.name(), screen_name);
}

/// The answer a player is on, as this machine shows it.
fn focusOf(self: *const Session, talk: *const Talk, player: usize) ?u8 {
    if (self.stories.talking.ahead) |choice| if (talk.isOffered(choice)) return choice;
    return talk.focusOf(player);
}

/// The next step of the mouse: at most one press, and a step with none after it,
/// as a finger would.
fn point(self: *Session, entity: Entity, player: usize, busy: bool) void {
    const talking = &self.stories.talking;
    const pointer = &talking.pointer;
    const talk = self.world.getComponent(entity, Talk) orelse return;
    const was = pointer.down;
    if (pointer.line != talk.line or pointer.offered != talk.offered) pointer.* = .{ .line = talk.line, .offered = talk.offered };
    pointer.down = .{};
    if (busy) {
        pointer.goal = null;
        pointer.on = false;
        return;
    }
    const mouse = screen_ops.Pointer.of(self);
    if (mouse.at != null and (mouse.moved or mouse.click)) {
        const over = answerAt(self, talk, mouse.at.?);
        if (over) |choice| {
            pointer.clicked = mouse.click or (pointer.clicked and pointer.goal == choice);
            pointer.goal = choice;
        } else if (mouse.click and (talk.offered == 0 or !areWordsOut(self, talk))) {
            pointer.on = true;
        }
    }
    const now = focusOf(self, talk, player);
    if (pointer.expected) |choice| {
        pointer.waited +|= 1;
        if (now == choice or pointer.waited > patience) pointer.expected = null;
    }
    if (was.accept or was.up or was.down) return;
    if (pointer.on) {
        pointer.on = false;
        pointer.down.accept = true;
        return;
    }
    const goal = pointer.goal orelse return;
    const focus = pointer.expected orelse now orelse return;
    if (goal != focus) {
        var there = talk.*;
        there.setFocus(player, focus);
        there.moveFocus(player, if (goal < focus) -1 else 1);
        pointer.expected = there.focusOf(player);
        pointer.waited = 0;
        if (goal < focus) pointer.down.up = true else pointer.down.down = true;
        return;
    }
    // Picked only once the game has the focus there: over a network the presses
    // before this one are still on their way.
    if (pointer.expected != null) return;
    if (pointer.clicked) pointer.down.accept = true;
    pointer.clicked = false;
    pointer.goal = null;
}

/// The answer whose button is at a place of the window, or null.
fn answerAt(self: *Session, talk: *const Talk, at: [2]f32) ?u8 {
    const instance = self.screens.find(screen_name) orelse return null;
    // A window over the game that stands there is what is pointed at.
    if (hands_ops.pointedAt(self, at)) |over| if (over != instance) return null;
    const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch return null;
    const hit = ui.navigation.hit(nodes, at[0], at[1]) orelse return null;
    const name = instance.world.getName(hit) orelse return null;
    if (!std.mem.startsWith(u8, name, choice_widget)) return null;
    const number = std.fmt.parseInt(usize, name[choice_widget.len..], 10) catch return null;
    return if (number > 0) offeredAt(talk, number - 1) else null;
}

/// The answer shown in row `row`: the ones that are offered, from the top.
fn offeredAt(talk: *const Talk, row: usize) ?u8 {
    var left = row;
    for (0..talk_mod.max_choices) |choice| {
        if (!talk.isOffered(choice)) continue;
        if (left == 0) return @intCast(choice);
        left -= 1;
    }
    return null;
}

/// A guest sees its own choice move at once. The host's word for it is on its
/// way, and rules from the moment it agrees, or when it has taken too long.
fn lookAhead(self: *Session, entity: Entity, player: usize) void {
    const talking = &self.stories.talking;
    const talk = self.world.getComponent(entity, Talk) orelse return;
    if (!self.net_guest or player >= talking.presses.len or talking.ahead_line != talk.line) talking.ahead = null;
    talking.ahead_line = talk.line;
    if (!self.net_guest or player >= talking.presses.len) return;
    if (talking.ahead) |choice| {
        talking.ahead_for +|= 1;
        if (talk.focusOf(player) == choice or talking.ahead_for > ahead_steps) talking.ahead = null;
    }
    const press = talking.presses[player];
    if (press.up == press.down) return;
    var there = talk.*;
    if (talking.ahead) |choice| there.setFocus(player, choice);
    there.moveFocus(player, if (press.up) -1 else 1);
    talking.ahead = there.focusOf(player);
    talking.ahead_for = 0;
}

/// Somebody here pressed something: how to skip a film is shown for a while.
/// Asked before a film takes the presses.
pub fn noteStir(self: *Session, dt: f32) void {
    const talking = &self.stories.talking;
    talking.prompt = @max(talking.prompt - dt, 0);
    const mine = screen_ops.MenuInput.of(self);
    for (mine.first..@as(usize, mine.last) + 1) |slot| {
        const snapshot = self.playerInput(@intCast(slot)) orelse continue;
        if (snapshot.anyPressed()) talking.prompt = prompt_seconds;
    }
}

// ─── The screen ──────────────────────────────────────────────────────────────

pub const box_widget = "TalkBox";
const choice_widget = "TalkChoice";
/// What an answer stands in on the engine's screen, with room round its words.
const row_widget = "TalkRow";
/// Words that are not to be read yet: they have their room, and are not seen.
const unseen = "#00000000";

/// What there is to show now.
const Said = struct {
    /// The conversation in the box.
    talk: ?Entity = null,
    /// How much of a hold on the skip button is done, 0 to 1, while there is
    /// something to skip.
    skip: ?f32 = null,
    skip_action: []const u8 = "",

    fn any(self: *const Said) bool {
        return self.talk != null or self.skip != null;
    }
};

/// **The screen as it should be now**: up while somebody speaks or a film can be
/// skipped, with this step's words, answers and focus on it.
/// Run before the screens' bindings are resolved, so a line's `{coins}` and
/// `@key` go the way of every other widget's.
pub fn tendScreen(self: *Session) void {
    // Steps run again, or run at once, are not seen.
    if (self.resimulating or self.stories.hurrying) return;
    const talking = &self.stories.talking;
    noteOver(self);
    const said = whatIsSaid(self);
    const up = self.screens.find(screen_name);
    if (!said.any()) {
        if (up) |instance| switch (talking.shown) {
            .engine => screen.takeDown(self),
            .game => fill(self, instance, &said),
            // Nothing was said on it yet: it is the game's, with the words it has.
            .nobody => {},
        };
        talking.shown = .nobody;
        return;
    }
    const instance = up orelse blk: {
        const made = screen.put(self) catch return log.warn("no memory for the talk screen", .{});
        keepColor(self, &made.world);
        talking.shown = .engine;
        break :blk made;
    };
    if (talking.shown == .nobody) talking.shown = .game;
    fill(self, instance, &said);
}

/// **The engine's screen in a world of its own, for measuring** (`zigame screen
/// <p> layout talk`), with somebody asking something on it.
pub fn openScratch(self: *Session) api.Error!*ui.Instance {
    const instance = try screen.scratch(self);
    var parts: Parts = .{ .world = &instance.world };
    parts.say("TalkName", "Gatekeeper");
    parts.say("TalkText", "Nobody goes through here after dark. What is it you want?");
    parts.show(box_widget, true);
    parts.show("TalkChoices", true);
    for ([_][]const u8{ "To see the harbour.", "Nothing. I will come back tomorrow.", "Here is the key." }, 1..) |words, number| {
        var name: [16]u8 = undefined;
        const widget = std.fmt.bufPrint(&name, "{s}{d}", .{ choice_widget, number }) catch unreachable;
        parts.sayIn(widget, words);
        parts.show(widget, true);
        keepRoom(&parts, number - 1, true, true);
        if (number == 1) instance.focus = parts.find(widget) orelse ui.stack.null_entity;
    }
    parts.show("TalkHint", false);
    return instance;
}

/// What a name is coloured with when nobody has a colour of their own.
fn keepColor(self: *Session, world: *World) void {
    const kept = &self.stories.talking.name_color;
    kept.* = .{};
    const text = world.getComponent(engine_screens.find(world, "TalkName") orelse return, components.Text) orelse return;
    kept.* = .{ .text = text.color, .len = text.color_len };
}

/// Everything there is to say now.
fn whatIsSaid(self: *Session) Said {
    const world = &self.world;
    const talking = &self.stories.talking;
    var said: Said = .{};
    const mine = screen_ops.MenuInput.of(self);
    if (runner_mod.whoAsks(&talking.runner, world)) |entity| {
        const talk = world.getComponent(entity, Talk).?;
        const script = talking.runner.cache.get(talk.getFile()).?;
        if (script.lineOf(talk)) |line| {
            const row = &script.file.lines[line];
            if (row.say.len > 0 or talk.offered != 0) said.talk = entity;
            const held = longest(&talk.held, mine) / runner_mod.hurry_seconds;
            if (script.file.skip and held > 0 and hasSay(self, script)) {
                said.skip = @min(held, 1);
                said.skip_action = "ui_back";
            }
        }
    }
    for (world.entitiesWith(Timeline)) |entity| {
        const line = world.getComponent(entity, Timeline) orelse continue;
        if (!line.isOn() or line.skipping) continue;
        if (said.skip != null or !story_ops.maySkip(self, line)) continue;
        const held = if (line.skip_seconds > 0) longest(&line.held, mine) / line.skip_seconds else 0;
        if (held <= 0 and (talking.prompt <= 0 or said.talk != null)) continue;
        said.skip = @min(held, 1);
        said.skip_action = line.getSkipAction();
    }
    return said;
}

/// Words over the picture.
pub const Over = struct {
    words: []const u8,
    who: []const u8 = "",
    /// The speaker's own colour.
    color: ?[3]f32 = null,
    /// Whose words they are.
    entity: Entity,
};

/// **What is said over the picture now**: a time line's line, or what somebody says in
/// passing. A subtitle like any other (`subtitle_ops.zig`), and asked for anew every
/// frame, so a film that was moved, paused or skipped has the words of where it is.
/// None while a conversation has its box: there the words are looked for.
pub fn saidOver(self: *Session) ?Over {
    const world = &self.world;
    if (whatIsSaid(self).talk != null) return null;
    for (world.entitiesWith(Timeline)) |entity| {
        const line = world.getComponent(entity, Timeline) orelse continue;
        if (!line.isOn() or line.skipping) continue;
        const plan = self.stories.runner.cache.get(line.getFile()) orelse continue;
        const row = eval.current(story.timeline_file.Line, plan.lines, line.time) orelse continue;
        if (row.row.text.len > 0) return .{ .words = row.row.text, .who = row.row.who, .entity = entity };
    }
    var found: ?Over = null;
    for (world.entitiesWith(Talk)) |entity| {
        // The first of them that has words.
        if (found) |other| if (entity > other.entity) continue;
        const talk = world.getComponent(entity, Talk) orelse continue;
        if (talk.state != .on) continue;
        const script = self.stories.talking.runner.cache.get(talk.getFile()) orelse continue;
        const line = script.lineOf(talk) orelse continue;
        if (!script.file.aside or script.file.lines[line].say.len == 0) continue;
        const speaker = script.speakerOf(line);
        found = .{ .words = script.file.lines[line].say, .entity = entity };
        if (speaker) |known| {
            found.?.who = known.shownName();
            found.?.color = known.color;
        }
    }
    return found;
}

/// How much of a window's upper or lower edge is behind the box of whoever speaks, in
/// its pixels: other words stand beyond that.
pub fn takenAt(self: *Session, top: bool, width: u32, height: u32) error{OutOfMemory}!f32 {
    const instance = self.screens.find(screen_name) orelse return 0;
    const box = engine_screens.find(&instance.world, box_widget) orelse return 0;
    for (try screen_ops.screenNodes(self, instance, width, height)) |*node| {
        if (node.entity != box) continue;
        const tall: f32 = @floatFromInt(height);
        if ((node.rect.y + node.rect.bottom() < tall) != top) return 0;
        return if (top) node.rect.bottom() else tall - node.rect.y;
    }
    return 0;
}

/// The trace has a row for each of them, as for every subtitle.
fn noteOver(self: *Session) void {
    const talking = &self.stories.talking;
    const over = saidOver(self) orelse {
        talking.told = 0;
        return;
    };
    var hasher = std.hash.Wyhash.init(over.entity);
    hasher.update(over.words);
    // Somebody who says the same again says it anew.
    hasher.update(std.mem.asBytes(&momentOf(self, over.entity)));
    const number = hasher.final() | 1;
    if (talking.told == number) return;
    talking.told = number;
    subtitle_ops.note(self, .{ .text = over.words, .speaker = over.who, .from = .{ .entity = over.entity } });
}

/// Which of its lines an entity is at: when that began, or its number.
fn momentOf(self: *Session, entity: Entity) f64 {
    if (self.world.getComponent(entity, Timeline)) |line| {
        const plan = self.stories.runner.cache.get(line.getFile()) orelse return -1;
        const row = eval.current(story.timeline_file.Line, plan.lines, line.time) orelse return -1;
        return row.on;
    }
    return if (self.world.getComponent(entity, Talk)) |talk| @floatFromInt(talk.line) else -1;
}

/// How long the button has been held by whoever of this machine's players has
/// held it longest.
fn longest(held: []const f32, mine: screen_ops.MenuInput) f32 {
    var most: f32 = 0;
    for (held, 1..) |seconds, slot| if (slot >= mine.first and slot <= mine.last) {
        most = @max(most, seconds);
    };
    return most;
}

/// Whether what is pressed at this machine makes a conversation go on.
fn hasSay(self: *Session, script: *const story.talk_file.Script) bool {
    return script.file.waits_for != .host or story_ops.hasHostsWord(self);
}

fn areWordsOut(self: *Session, talk: *const Talk) bool {
    const script = self.stories.talking.runner.cache.get(talk.getFile()) orelse return true;
    const line = script.lineOf(talk) orelse return true;
    return script.file.lines[line].say.len == 0 or talk.time >= script.file.reveal;
}

/// **The words onto the screen.** The widgets are found by name and may be of
/// any kind, so a game's own screen gives them any look it likes:
///
/// | widget | what it is |
/// | --- | --- |
/// | `TalkBox` | shown while a conversation says something |
/// | `TalkName`, `TalkText` | who says it, and what |
/// | `TalkChoices` | shown while there is something to answer |
/// | `TalkChoice1`…`TalkChoice8` | the answers; the focused one has the focus |
/// | `TalkChoice1Words`… | their words, when they are not on the widget itself |
/// | `TalkTime` | a bar: the time left to answer |
/// | `TalkHint` | what goes on, or who is waited for |
/// | `SkipPrompt`, `SkipText`, `SkipHold` | how to skip, and how much of the hold is done |
fn fill(self: *Session, instance: *ui.Instance, said: *const Said) void {
    var parts: Parts = .{ .world = &instance.world };
    const own = screen.isIt(instance);
    parts.show(box_widget, said.talk != null);
    instance.asks = false;
    if (said.talk) |entity| {
        fillBox(self, instance, &parts, entity, own);
    } else {
        // One by one, for a game's own screen that has no box around them.
        for ([_][]const u8{ "TalkName", "TalkText", "TalkChoices", "TalkTime", "TalkHint" }) |name| parts.show(name, false);
        for (0..talk_mod.max_choices) |row| {
            showRow(&parts, row, false);
            keepRoom(&parts, row, false, false);
        }
    }
    parts.show("SkipPrompt", said.skip != null);
    parts.show("SkipHold", (said.skip orelse 0) > 0);
    if (said.skip) |share| {
        var line: [128]u8 = undefined;
        parts.say("SkipText", wordsOf(self, hold, said.skip_action, 0, &line));
        parts.fillBar("SkipHold", share);
    }
}

fn fillBox(self: *Session, instance: *ui.Instance, parts: *Parts, entity: Entity, own: bool) void {
    const talking = &self.stories.talking;
    const talk = self.world.getComponent(entity, Talk) orelse return;
    const script = talking.runner.cache.get(talk.getFile()) orelse return;
    const line = script.lineOf(talk) orelse return;
    const row = &script.file.lines[line];
    const speaker = script.speakerOf(line);
    const player = screen_ops.MenuInput.of(self).first - 1;

    const name = if (speaker) |known| known.shownName() else "";
    parts.show("TalkName", name.len > 0);
    parts.say("TalkName", name);
    paintName(parts, "TalkName", if (speaker) |known| known.color else null, &talking.name_color);
    parts.show("TalkText", row.say.len > 0);
    parts.say("TalkText", row.say);

    // Answers are there once the words are, so nobody picks one unread. Whose answer
    // does not count reads them, and is on none.
    const out = areWordsOut(self, talk);
    const counts = hasSay(self, script);
    const focus = if (counts) focusOf(self, talk, player) else null;
    if (!counts) instance.setFocus(ui.stack.null_entity);
    var answers: usize = 0;
    for (0..talk_mod.max_choices) |index| {
        const choice: ?u8 = if (offeredAt(talk, index)) |found| (if (found < row.choices.len) found else null) else null;
        showRow(parts, index, choice != null and out);
        var buffer: [16]u8 = undefined;
        const widget = std.fmt.bufPrint(&buffer, "{s}{d}", .{ choice_widget, index + 1 }) catch unreachable;
        parts.sayIn(widget, if (choice) |known| row.choices[known].say else "");
        // The engine's own answers have their place in the box before they are seen:
        // nothing moves when they appear.
        if (own) keepRoom(parts, index, choice != null, out);
        const known = choice orelse continue;
        answers += 1;
        if (focus == known) instance.focus = parts.find(widget) orelse ui.stack.null_entity;
    }
    parts.show("TalkChoices", answers > 0);
    // The mouse picks one while the game has the input: it has to be seen for that.
    instance.asks = answers > 0 and out and counts;
    const left: ?f64 = if (answers > 0) (if (script.stays(line)) |seconds| 1 - talk.time / @max(seconds, 0.001) else null) else null;
    parts.show("TalkTime", left != null);
    parts.fillBar("TalkTime", @floatCast(left orelse 0));

    var line_buffer: [128]u8 = undefined;
    const here = story_ops.playersHere(self);
    const ready: u32 = @bitCast(talk.ready);
    const missing = @popCount(here & ~ready);
    const done = ready & (@as(u32, 1) << @intCast(player)) != 0;
    // Whether it goes on by a press alone.
    const waits = script.stays(line) == null;
    const hint = if (script.file.waits_for == .all and done and missing > 0)
        wordsOf(self, waiting, "", missing, &line_buffer)
    else if (!counts and (answers > 0 or waits))
        wordsOf(self, waiting, "", 1, &line_buffer)
    else if (answers == 0 and waits)
        wordsOf(self, go_on, "ui_accept", 0, &line_buffer)
    else
        "";
    parts.show("TalkHint", hint.len > 0);
    parts.say("TalkHint", hint);
    // The engine's own look: the words come in.
    if (own) fade(self, parts, if (script.file.reveal > 0) @floatCast(@min(talk.time / script.file.reveal, 1)) else 1);
}

/// The words come in: what the theme writes with, less and less see-through.
fn fade(self: *const Session, parts: *Parts, share: f32) void {
    const text = parts.world.getComponentMut(parts.find("TalkText") orelse return, components.Text) orelse return;
    if (share >= 1) {
        text.color_len = 0;
        return;
    }
    const colour = self.theme.color("text", "text");
    var hex: [9]u8 = undefined;
    const alpha = [4]f32{ colour[0], colour[1], colour[2], colour[3] * std.math.clamp(share, 0, 1) };
    components.ui_common.setString(&text.color, &text.color_len, story_screen.hexOf(&hex, &alpha));
}

/// One of the engine's lines, in the game's own language when it says it. `{keys}` is
/// the picture of the button for `action`, on the device the player has in hand
/// (`prompt_ops.zig`).
fn wordsOf(self: *const Session, line: Line, action: []const u8, count: usize, buffer: []u8) []const u8 {
    const template = self.strings.lookup(line.key) orelse line.text;
    var writer: std.Io.Writer = .fixed(buffer);
    var rest = template;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        writer.writeAll(rest[0..open]) catch break;
        rest = rest[open..];
        if (std.mem.startsWith(u8, rest, "{keys}")) {
            if (action.len > 0) writer.print("{{action:{s}}}", .{action}) catch break;
            rest = rest["{keys}".len..];
        } else if (std.mem.startsWith(u8, rest, "{count}")) {
            writer.print("{d}", .{count}) catch break;
            rest = rest["{count}".len..];
        } else {
            writer.writeByte('{') catch break;
            rest = rest[1..];
        }
    }
    writer.writeAll(rest) catch {};
    return writer.buffered();
}

/// Row `row` of the answers, from 0, there or not.
fn showRow(parts: *Parts, row: usize, shown: bool) void {
    var buffer: [16]u8 = undefined;
    parts.show(std.fmt.bufPrint(&buffer, "{s}{d}", .{ choice_widget, row + 1 }) catch unreachable, shown);
}

/// What answer `row` stands in on the engine's screen, there from the first moment of
/// a question. Its words are read once it `is_out`.
fn keepRoom(parts: *Parts, row: usize, shown: bool, is_out: bool) void {
    var buffer: [24]u8 = undefined;
    parts.show(std.fmt.bufPrint(&buffer, "{s}{d}", .{ row_widget, row + 1 }) catch unreachable, shown);
    const words = std.fmt.bufPrint(&buffer, "{s}{d}Words", .{ choice_widget, row + 1 }) catch unreachable;
    parts.paint(words, if (is_out) "" else unseen);
}

/// **The engine's box is as wide as is easy to read**, nearly the whole of a narrow
/// window; it is as tall as what is in it (`fit`), and never one line alone, or it would
/// grow and shrink from one thing said to the next. With answers under it, it does
/// anyway. `wide`: the window, in the screen's own pixels. Before every layout of it
/// (`screen_ops.Window`).
pub fn fit(instance: *ui.Instance, theme: *const ui.Theme, wide: f32) void {
    if (!screen.isIt(instance)) return;
    var parts: Parts = .{ .world = &instance.world };
    const list = parts.get(components.Panel, "TalkChoices") orelse return;
    const asks = list.visible;
    parts.size(box_widget, .{ @min(wide * 0.94, 1344), 0 });
    parts.size("TalkText", .{ 100, if (asks) 0 else 76 });
    // As tall as a button of the theme's, there or not.
    for (0..talk_mod.max_choices) |row| {
        var buffer: [24]u8 = undefined;
        parts.size(std.fmt.bufPrint(&buffer, "{s}{d}", .{ row_widget, row + 1 }) catch unreachable, .{ 100, theme.button_height });
    }
}

/// A name in the colour of whoever has it, else in the one it has on the screen.
fn paintName(parts: *Parts, name: []const u8, colour: ?[3]f32, plain: *const Talking.Colour) void {
    var hex: [9]u8 = undefined;
    parts.paint(name, if (colour) |own| story_screen.hexOf(&hex, &own) else plain.text[0..plain.len]);
}

test {
    _ = @import("talk_ops_tests.zig");
}
