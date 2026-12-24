//! **What a film has over the game's picture** (docs/STORY.md → "The picture"):
//! the dark bars that give it its shape and the colour it fades to, over none of
//! the game's own screens and labels while it has the camera. The bars and the
//! colour are asked of the time lines for every frame anew, and nothing here is
//! part of the game's state: another window, or none, plays the same game.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const eval = @import("../story/timeline_eval.zig");
const talk_runner = @import("../story/talk_runner.zig");
const ui = @import("../ui/mod.zig");
const carry_ops = @import("carry_ops.zig");
const quest_ops = @import("quest_ops.zig");
const story_ops = @import("story_ops.zig");
const talk_ops = @import("talk_ops.zig");

const Session = ops_mod.Session;
const Timeline = components.Timeline;
const Talk = components.Talk;
const Fade = components.scene_loader_mod.Fade;
const Node = ui.layout.Node;

// ─── The game's own screens and labels ───────────────────────────────────────

/// After a step: whether a film has the picture. What the game had on it when it
/// began and leaves the game its input (a HUD, a bag) is not drawn until it is over,
/// and answers nobody; what comes up meanwhile is for it to show.
pub fn settle(self: *Session) void {
    setHidden(self, hasPicture(self));
}

/// Play, Stop or another scene.
pub fn reset(self: *Session) void {
    setHidden(self, false);
}

fn setHidden(self: *Session, hidden: bool) void {
    if (self.stories.hud_hidden == hidden) return;
    self.stories.hud_hidden = hidden;
    // What was in the player's hand goes back to the bag that is not seen any more.
    if (hidden and carry_ops.isCarrying(self)) carry_ops.letGo(self);
    for (self.screens.shown()) |instance| instance.putBehindFilm(hidden and isHud(instance));
}

/// Whether a time line or a conversation films, from its first picture until the
/// players have their own again, and does not want the HUD.
fn hasPicture(self: *Session) bool {
    for (self.world.entitiesWith(Timeline)) |entity| {
        const line = self.world.getComponent(entity, Timeline) orelse continue;
        if (line.pictured < 0 or !story_ops.films(self, line)) continue;
        const plan = self.stories.runner.cache.peek(line.getFile()) orelse continue;
        if (!plan.hud) return true;
    }
    for (self.world.entitiesWith(Talk)) |entity| {
        const talk = self.world.getComponent(entity, Talk) orelse continue;
        if (talk.state == .off or talk.filmed < 0) continue;
        const script = self.stories.talking.runner.cache.peek(talk.getFile()) orelse continue;
        if (script.films() and !script.file.hud) return true;
    }
    return false;
}

/// Whether the quests' tracker is away: with the HUD, and while the players are
/// asked something.
pub fn hidesTracker(self: *Session) bool {
    if (hasPicture(self)) return true;
    const talking = &self.stories.talking.runner;
    const entity = talk_runner.whoAsks(talking, &self.world) orelse return false;
    const talk = self.world.getComponent(entity, Talk) orelse return false;
    const script = talking.cache.peek(talk.getFile()) orelse return false;
    return !script.file.hud;
}

/// A screen the game keeps on the picture: it takes nothing from the player.
fn isHud(instance: *const ui.Instance) bool {
    return !instance.captures_input and !instance.pauses_world;
}

/// Whether this frame has none of the world's `Label`s.
pub fn hidesLabels(self: *const Session) bool {
    return self.stories.hud_hidden and self.play_state != .stopped;
}

/// Where a shown screen is painted while there is a film.
pub const Place = enum { hidden, under, over };

pub fn placeOf(self: *const Session, instance: *const ui.Instance) Place {
    if (!isHud(instance) or isTelling(self, instance.name())) return .over;
    const is_behind = instance.behind_film or std.mem.eql(u8, instance.name(), quest_ops.screen_name);
    return if (self.stories.hud_hidden and is_behind) .hidden else .under;
}

/// Whether a screen is the story's own: who speaks, or one a time line has up.
fn isTelling(self: *const Session, name: []const u8) bool {
    if (std.mem.eql(u8, name, talk_ops.screen_name)) return true;
    for (self.stories.screens.items) |*shown| if (std.mem.eql(u8, shown.slice(), name)) return true;
    return false;
}

// ─── Over the picture ────────────────────────────────────────────────────────

/// What a film puts over the picture, for one frame of one window.
pub const Over = struct {
    /// Two bars at most, above and below or left and right, and the colour.
    buffer: [3]Node = undefined,
    count: usize = 0,
    /// Whether any film is there, with something over the picture or not.
    is_on: bool = false,

    pub fn nodes(self: *const Over) []const Node {
        return self.buffer[0..self.count];
    }

    fn add(self: *Over, name: []const u8, rect: ui.layout.Rect, color: [4]f32) void {
        if (rect.w < 1 or rect.h < 1 or color[3] <= 0) return;
        self.buffer[self.count] = .{ .kind = .screen, .name = name, .rect = rect, .dim = color[3], .color = color };
        self.count += 1;
    }
};

/// The bars, and the film's colour over them and the picture. Under whoever
/// speaks, the film's own screens and every menu: words on black are read, and a
/// game paused in the dark shows its menu.
pub fn over(self: *const Session, width: u32, height: u32) Over {
    var out: Over = .{ .is_on = hidesLabels(self) };
    if (self.play_state == .stopped) return out;
    const wide: f32 = @floatFromInt(width);
    const high: f32 = @floatFromInt(height);
    if (width == 0 or height == 0) return out;
    const bars = barsIn(self, wide, high);
    const black = [4]f32{ 0, 0, 0, 1 };
    out.add("film bar", .{ .x = 0, .y = 0, .w = wide, .h = bars.rows }, black);
    out.add("film bar", .{ .x = 0, .y = high - bars.rows, .w = wide, .h = bars.rows }, black);
    out.add("film bar", .{ .x = 0, .y = 0, .w = bars.columns, .h = high }, black);
    out.add("film bar", .{ .x = wide - bars.columns, .y = 0, .w = bars.columns, .h = high }, black);
    const fade = colour(self);
    const alpha = std.math.clamp(fade.alpha, 0, 1);
    out.add("film fade", .{ .x = 0, .y = 0, .w = wide, .h = high }, .{ fade.color[0], fade.color[1], fade.color[2], alpha });
    out.is_on = out.is_on or out.count > 0;
    return out;
}

/// How thick the bars of a window are, above and below the picture or at its
/// sides: those of the time line that has them furthest in.
const Bars = struct { rows: f32 = 0, columns: f32 = 0 };

fn barsIn(self: *const Session, wide: f32, high: f32) Bars {
    if (self.play_state == .stopped or !(wide >= 1 and high >= 1)) return .{};
    const most = maskOf(self);
    if (wide < high * most.shape) return .{ .rows = @round((high - wide / most.shape) * 0.5 * most.share) };
    return .{ .columns = @round((wide - high * most.shape) * 0.5 * most.share) };
}

/// How much of a window is dark below the picture, in its pixels: where the words
/// of a film go.
pub fn barBelow(self: *const Session, width: u32, height: u32) f32 {
    return barsIn(self, @floatFromInt(width), @floatFromInt(height)).rows;
}

/// The shape a film gives its picture, and how far its bars are in.
const Mask = struct { shape: f32 = 1, share: f32 = 0 };

fn maskOf(self: *const Session) Mask {
    var most: Mask = .{};
    for (self.world.entitiesWith(Timeline)) |entity| {
        const line = self.world.getComponent(entity, Timeline) orelse continue;
        if (!line.isOn()) continue;
        const plan = self.stories.runner.cache.peek(line.getFile()) orelse continue;
        const share = eval.barsAt(plan, line.time);
        if (share > most.share) most = .{ .shape = plan.bars.?, .share = share };
    }
    return most;
}

/// The colour over the picture: the darkest of what the time lines ask for, and of a
/// flash as much as whoever looks wants to see.
pub fn colour(self: *const Session) Fade {
    var most: Fade = .{};
    for (self.world.entitiesWith(Timeline)) |entity| {
        const line = self.world.getComponent(entity, Timeline) orelse continue;
        if (!line.isOn()) continue;
        const plan = self.stories.runner.cache.peek(line.getFile()) orelse continue;
        var asked = eval.coverAt(plan, line.time);
        if (self.world.viewer.flash < 1 and eval.isFlashAt(plan, line.time)) asked.amount *= @max(self.world.viewer.flash, 0);
        if (asked.amount > most.alpha) most = .{ .alpha = asked.amount, .color = .{ asked.color[0], asked.color[1], asked.color[2], 1 } };
    }
    return most;
}

/// Black over everything, screens too, while the rest of a skipped time line is
/// played, and no longer: a menu that comes up in it, or a mistake that pauses
/// the game there, is there to be seen.
pub fn curtain(self: *const Session) Fade {
    return if (self.play_state == .playing and story_ops.isHurried(self)) .{ .alpha = 1 } else .{};
}

test {
    _ = @import("film_ops_tests.zig");
}
