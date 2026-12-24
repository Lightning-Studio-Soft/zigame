//! **What a conversation does, step by step** (docs/STORY.md → "Talk"). Twice in
//! a step of the game, as for a time line:
//!
//!   - `advance`, before physics and before the time lines, one of which may be
//!     waiting for it: what everybody pressed, whether the line is over, and
//!     what the next one does;
//!   - `film`, after everything has moved: the camera, on whoever speaks.
//!
//! Which line is on is in the `Talk`, in the world, so a rollback and a rewind
//! have it too. The file says the rest, and what is here holds files and scratch
//! only.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const Transform = @import("../math/transform.zig").Transform;
const camera_rig = @import("camera_rig.zig");
const cast_mod = @import("timeline_cast.zig");
const clip_track = @import("clip_track.zig");
const ease = @import("ease.zig");
const facts_mod = @import("facts.zig");
const file_mod = @import("talk_file.zig");
const film_stage = @import("film_stage.zig");
const story_cache = @import("story_cache.zig");
const timeline_file = @import("timeline_file.zig");
const timeline_runner = @import("timeline_runner.zig");
const quest_control = @import("quest_control.zig");
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Script = file_mod.Script;
const Goal = file_mod.Goal;
const Shot = timeline_file.Shot;
const View = camera_rig.View;
const Talk = components.Talk;
const talk_mod = components.talk_mod;
const TalkCamera = film_stage.TalkCamera;

/// The events a conversation tells about itself: `zigame.on(name, …)`, a
/// reaction's `custom` event, about the entity with the `Talk`.
pub const start_event = "talk_start";
/// `number` is which line of the file it is, counted from 1.
pub const line_event = "talk_line";
/// `number` is which of the line's answers was given, counted from 1.
pub const choice_event = "talk_choice";
/// `number` is 1 for one that was hurried or stopped.
pub const end_event = "talk_end";

/// Its camera is over a time line's (1000), whose picture it borrows.
pub const camera_priority: i32 = 2000;
/// Seconds the button that hurries it is held before it counts.
pub const hurry_seconds: f32 = 0.6;
/// Nobody answers a question before it could be read: seconds after its words
/// are out in which a press is taken for the one before.
const settle: f64 = 0.25;

/// What one player does this step.
pub const Press = struct {
    accept: bool = false,
    up: bool = false,
    down: bool = false,
    /// Holds the button that hurries it.
    hurry: bool = false,
};

pub const Cache = story_cache.Cache(Script, file_mod);

pub const Runner = struct {
    allocator: Allocator,
    cache: Cache,
    cast: cast_mod.Cast = .{},
    order: std.ArrayList(Entity) = .empty,
    /// What was warned about, once.
    warned: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(allocator: Allocator, root: []const u8) Runner {
        return .{ .allocator = allocator, .cache = .init(allocator, root) };
    }

    pub fn deinit(self: *Runner) void {
        self.cast.deinit(self.allocator);
        self.order.deinit(self.allocator);
        self.warned.deinit(self.allocator);
        self.cache.deinit();
    }

    /// The conversations of `world`, lowest id first.
    fn talks(self: *Runner, world: *const World) []const Entity {
        self.order.clearRetainingCapacity();
        self.order.appendSlice(self.allocator, world.entitiesWith(Talk)) catch return &.{};
        std.mem.sort(Entity, self.order.items, {}, std.sort.asc(Entity));
        return self.order.items;
    }
};

/// The world one step is about.
pub const Frame = struct {
    runner: *Runner,
    /// The time lines': one of them may wait for a conversation.
    films: *timeline_runner.Runner,
    /// The quests' files: what is said may depend on one, or start it.
    quests: *quest_control.Cache,
    world: *World,
    bus: *event_bus.Bus,
    hooks: timeline_runner.Hooks,
    dt: f32,
    /// This machine is a guest in a match its host decides.
    guest: bool = false,
    /// The players there are, a bit each, and what each does.
    here: u32 = 1,
    presses: [talk_mod.max_players]Press = @splat(.{}),

    fn known(self: *const Frame) facts_mod.Known {
        return .{ .world = self.world, .quests = self.quests };
    }

    fn cue(self: *const Frame, owner: Entity, what: timeline_runner.Cue) void {
        self.hooks.cue(self.hooks.ctx, owner, what);
    }

    fn follows(self: *const Frame, entity: Entity) bool {
        return self.guest and self.world.hasComponent(entity, components.Replicated);
    }

    fn who(self: *const Frame, name: []const u8) ?Entity {
        const found = self.runner.cast.find(name) orelse return null;
        return if (self.world.isAlive(found)) found else null;
    }

    fn isHere(self: *const Frame, player: usize) bool {
        return self.here & (@as(u32, 1) << @intCast(player)) != 0;
    }
};

/// Whether the world has a conversation in it, or the camera of one that is gone.
pub fn isUsed(world: *const World) bool {
    return world.entitiesWith(Talk).len > 0 or world.entitiesWith(TalkCamera).len > 0;
}

// ─── Before physics: the words ───────────────────────────────────────────────

pub fn advance(frame: *const Frame) void {
    const asks = whoAsks(frame.runner, frame.world);
    for (frame.runner.talks(frame.world)) |entity| speak(frame, entity, asks == entity);
}

/// **What the time lines came to in this step**: a conversation one of them
/// started says its first words at once, so its picture is there with the shot
/// and whatever else is of that moment, and none is seen before it.
pub fn begin(frame: *const Frame) void {
    const asks = whoAsks(frame.runner, frame.world);
    for (frame.runner.talks(frame.world)) |entity| {
        const talk = frame.world.getComponent(entity, Talk) orelse continue;
        if (talk.state == .on and talk.line < 0 and !frame.follows(entity)) speak(frame, entity, asks == entity);
    }
}

/// The conversation the players answer: the first that is on and is not said in
/// passing. Another that is on waits its turn.
pub fn whoAsks(runner: *Runner, world: *const World) ?Entity {
    var first: ?Entity = null;
    for (world.entitiesWith(Talk)) |entity| {
        if (first != null and entity > first.?) continue;
        const talk = world.getComponent(entity, Talk) orelse continue;
        if (talk.state != .on) continue;
        const script = runner.cache.get(talk.getFile()) orelse continue;
        if (!script.file.aside) first = entity;
    }
    return first;
}

fn speak(frame: *const Frame, entity: Entity, asks: bool) void {
    const world = frame.world;
    const seen = world.getComponent(entity, Talk) orelse return;
    if (seen.state == .off and seen.seen_state == .off) return;
    const script = frame.runner.cache.get(seen.getFile()) orelse {
        // The file is gone or broken: nobody is left waiting for it.
        return close(frame, entity);
    };
    if (seen.state == .off) return close(frame, entity);
    if (seen.state == .leaving) return leave(frame, entity, script);

    frame.runner.cast.gather(frame.runner.allocator, world, entity, &script.names) catch {};
    const signature = std.hash.Wyhash.hash(frame.runner.cache.digestOf(seen.getFile()), seen.getFile());
    if (frame.follows(entity)) follow(frame, entity, script, signature) else lead(frame, entity, script, signature, asks);
    const talk = world.getComponentMut(entity, Talk) orelse return;
    talk.seen_state = talk.state;
    talk.seen_line = talk.line;
    talk.seen_file = signature;
    showClips(frame, entity, script);
}

/// The step of the machine that decides: the only one there is, unless this is
/// a guest's. `asks`: what the players press is for this one.
fn lead(frame: *const Frame, entity: Entity, script: *const Script, signature: u64, asks: bool) void {
    const talk = frame.world.getComponentMut(entity, Talk).?;
    const count = script.file.lines.len;
    if (talk.line < 0) {
        const first: usize = @intCast(-1 - @as(i64, talk.line));
        frame.bus.emitNamed(.custom, start_event, entity, 0);
        talk.landed = false;
        makeCamera(frame, script);
        goTo(frame, entity, script, if (first < count) .{ .line = @intCast(first) } else .end);
    } else if (talk.line >= count) {
        // The file has fewer lines than it had.
        finish(frame, entity, script);
    } else if (talk.seen_state != .on or talk.line != talk.seen_line or talk.seen_file != signature) {
        // A load, the game or another reading of the file put it here. The line
        // is said again from its start; what it does was done.
        makeCamera(frame, script);
        talk.openLine();
        say(frame, entity, script);
    } else talk.time += frame.dt;

    // A step may have ended it, or gone on to lines that say nothing.
    const now = frame.world.getComponentMut(entity, Talk) orelse return;
    const line = script.lineOf(now) orelse return;
    now.offered = offeredIn(frame, script, now, line);
    if (now.time == 0 and !isHurried(frame, entity, now)) return;
    if (asks) readHurry(frame, script, now);
    if (isHurried(frame, entity, now)) return hurry(frame, entity, script);
    if (asks) readPresses(frame, script, now, line);
    if (verdict(frame, script, now, line)) |answer| goOn(frame, entity, script, answer);
}

/// The step of a guest: the host says which line is on.
fn follow(frame: *const Frame, entity: Entity, script: *const Script, signature: u64) void {
    const talk = frame.world.getComponentMut(entity, Talk).?;
    if (talk.seen_state == .on and talk.line == talk.seen_line and talk.seen_file == signature) return;
    talk.clip_done = false;
    makeCamera(frame, script);
    // Somebody who joined in the middle of a line does not hear it begin.
    if (talk.time < 0.5) say(frame, entity, script);
}

/// **A guest's conversation is at the line the host is at**, in the host's copy of
/// the file. A line or an answer this machine's own has not is not there to be
/// seen, and the log says so once.
pub fn holdToFile(runner: *Runner, world: *World, entity: Entity) void {
    const seen = world.getComponent(entity, Talk) orelse return;
    const line = seen.current() orelse return;
    const script = runner.cache.get(seen.getFile()) orelse return;
    const lines = script.file.lines;
    const answers: i32 = if (line < lines.len) (@as(i32, 1) << @intCast(lines[line].choices.len)) - 1 else 0;
    if (line < lines.len and seen.offered & ~answers == 0) return;
    const talk = world.getComponentMut(entity, Talk) orelse return;
    talk.offered &= answers;
    if (line >= lines.len) talk.line = -1;
    if (runner.warned.contains(entity)) return;
    runner.warned.put(runner.allocator, entity, {}) catch return;
    log.warn("{s}: the host of the match is at a line or an answer that this copy of it does not have: it is not shown here", .{talk.getFile()});
}

/// The last words are said: the picture is on its way back.
fn leave(frame: *const Frame, entity: Entity, script: *const Script) void {
    const talk = frame.world.getComponentMut(entity, Talk).?;
    talk.seen_state = .leaving;
    if (frame.follows(entity)) return;
    talk.time += frame.dt;
    if (talk.time + 0.5 * @as(f64, frame.dt) < script.file.blend) return;
    talk.state = .off;
    talk.seen_state = .off;
    talk.time = 0;
    talk.filmed = -1;
    talk.landed = true;
}

/// The game took it off, or its file is gone.
fn close(frame: *const Frame, entity: Entity) void {
    const talk = frame.world.getComponentMut(entity, Talk) orelse return;
    const spoke = talk.seen_state == .on;
    talk.landed = talk.seen_state == .leaving;
    if (!frame.follows(entity)) {
        talk.state = .off;
        talk.openLine();
        talk.line = -1;
    }
    talk.seen_state = .off;
    talk.seen_line = -1;
    talk.hurried = false;
    talk.filmed = -1;
    talk.forgetHurry();
    if (!spoke) return;
    frame.cue(entity, .line_over);
    if (!frame.follows(entity)) frame.bus.emitNamed(.custom, end_event, entity, 1);
}

/// It has come to its end.
fn finish(frame: *const Frame, entity: Entity, script: *const Script) void {
    const talk = frame.world.getComponentMut(entity, Talk) orelse return;
    const hurried = talk.hurried;
    talk.openLine();
    talk.line = -1;
    talk.seen_line = -1;
    talk.hurried = false;
    talk.forgetHurry();
    // With no picture taken there is none to go back from.
    talk.state = if (talk.filmed >= 0 and script.file.blend > 0) .leaving else .off;
    talk.seen_state = talk.state;
    if (talk.state == .off) talk.filmed = -1;
    frame.cue(entity, .line_over);
    frame.bus.emitNamed(.custom, end_event, entity, if (hurried) 1 else 0);
}

/// From the line that is on to the one after it, by the answer that was given.
fn goOn(frame: *const Frame, entity: Entity, script: *const Script, answer: Answer) void {
    const talk = frame.world.getComponentMut(entity, Talk).?;
    const line = script.lineOf(talk) orelse return;
    const choice = answer.choice orelse return goTo(frame, entity, script, script.goals[line]);
    const once = script.choice_onces[line][choice];
    if (once != file_mod.no_once) talk.noteSaid(once);
    frame.bus.emitNamed(.custom, choice_event, entity, @floatFromInt(@as(u32, choice) + 1));
    perform(frame, entity, script.file.lines[line].choices[choice].do);
    goTo(frame, entity, script, script.choice_goals[line][choice]);
}

/// Begin the first line from `goal` on that is to be said, doing what those that
/// say nothing do on the way.
fn goTo(frame: *const Frame, entity: Entity, script: *const Script, start: Goal) void {
    const lines = script.file.lines;
    var goal = start;
    // Every line at most once: more is a ring in which nothing is said.
    for (0..lines.len) |_| {
        const index = switch (goal) {
            .end => return finish(frame, entity, script),
            .line => |index| index,
        };
        const talk = frame.world.getComponentMut(entity, Talk) orelse return;
        const once = script.onces[index];
        const known = frame.known();
        if ((once != file_mod.no_once and talk.wasSaid(once)) or !lines[index].@"if".holds(known.facts())) {
            goal = if (index + 1 < lines.len) .{ .line = index + 1 } else .end;
            continue;
        }
        talk.openLine();
        talk.line = @intCast(index);
        if (once != file_mod.no_once) talk.noteSaid(once);
        frame.cue(entity, .line_over);
        frame.bus.emitNamed(.custom, line_event, entity, @floatFromInt(index + 1));
        perform(frame, entity, lines[index].do);
        const now = frame.world.getComponentMut(entity, Talk) orelse return;
        if (now.state != .on) return;
        now.offered = offeredIn(frame, script, now, index);
        if (now.offered == 0 and script.stays(index) == 0) {
            goal = script.goals[index];
            continue;
        }
        return say(frame, entity, script);
    }
    log.warn("{s}: round and round with nothing said; ended", .{ownFile(frame, entity)});
    finish(frame, entity, script);
}

/// The answers that may be given now, a bit each.
fn offeredIn(frame: *const Frame, script: *const Script, talk: *const Talk, line: usize) i32 {
    var offered: i32 = 0;
    const known = frame.known();
    for (script.file.lines[line].choices, script.choice_onces[line][0..script.file.lines[line].choices.len], 0..) |*choice, once, index| {
        if (once != file_mod.no_once and talk.wasSaid(once)) continue;
        if (!choice.@"if".holds(known.facts())) continue;
        offered |= @as(i32, 1) << @intCast(index);
    }
    return offered;
}

fn perform(frame: *const Frame, entity: Entity, deeds: @import("deed.zig").Deeds) void {
    if (deeds.list.len == 0) return;
    // The file's name is copied: a deed may give the world another `Talk`.
    var buffer: [talk_mod.path_capacity]u8 = undefined;
    const path = ownFile(frame, entity);
    @memcpy(buffer[0..path.len], path);
    const doer: facts_mod.Doer = .{ .world = frame.world, .bus = frame.bus, .quests = frame.quests, .entity = entity, .file = buffer[0..path.len] };
    doer.perform(deeds.list);
}

fn ownFile(frame: *const Frame, entity: Entity) []const u8 {
    const talk = frame.world.getComponent(entity, Talk) orelse return "";
    return talk.getFile();
}

/// Let the line be heard.
fn say(frame: *const Frame, entity: Entity, script: *const Script) void {
    const talk = frame.world.getComponent(entity, Talk) orelse return;
    const line = script.lineOf(talk) orelse return;
    const row = &script.file.lines[line];
    if (row.voice.len == 0 or isHurried(frame, entity, talk)) return;
    const speaker = script.speakerOf(line);
    frame.cue(entity, .{ .sound = .{
        .file = row.voice,
        .volume = row.volume,
        .pitch = 1,
        .bus = .voice,
        .from = if (speaker) |known| (if (known.entity.len > 0) frame.who(known.entity) else null) else null,
        .talk = true,
    } });
}

// ─── What the players do ─────────────────────────────────────────────────────

/// Why a line is over: an answer, or only that everybody is done with it.
const Answer = struct { choice: ?u8 = null };

fn readPresses(frame: *const Frame, script: *const Script, talk: *Talk, line: usize) void {
    const words_out = if (script.file.lines[line].say.len > 0) script.file.reveal else 0;
    var hastened = false;
    for (&talk.picked, &frame.presses, 0..) |*picked, *press, player| {
        const bit = @as(i32, 1) << @intCast(player);
        if (!frame.isHere(player)) {
            // Somebody who left is not waited for.
            talk.ready &= ~bit;
            picked.* = talk_mod.no_pick;
            continue;
        }
        if (press.up) talk.moveFocus(player, -1);
        if (press.down) talk.moveFocus(player, 1);
        if (press.up or press.down or (talk.offered != 0 and !talk.isOffered(picked.*))) {
            // Nothing answered yet, thinking again, or that answer is gone.
            talk.ready &= ~bit;
            picked.* = talk_mod.no_pick;
        }
        if (!press.accept) continue;
        if (talk.time < words_out) {
            hastened = true;
            continue;
        }
        if (talk.offered != 0) {
            if (talk.time < words_out + settle) continue;
            picked.* = talk.focusOf(player) orelse continue;
        }
        talk.ready |= bit;
    }
    // The first press shows the words that are still coming.
    if (hastened) talk.time = words_out;
}

/// Whether the line is over, and with which answer.
fn verdict(frame: *const Frame, script: *const Script, talk: *const Talk, line: usize) ?Answer {
    const here: i32 = @bitCast(frame.here);
    const host = components.timeline_mod.hostOf(frame.here);
    const done = talk.ready & here;
    const over = switch (script.file.waits_for) {
        .any => done != 0,
        .all => here != 0 and done == here,
        .host => @as(u32, @bitCast(done)) & host != 0,
    };
    if (over) {
        if (talk.offered == 0) return .{};
        return .{ .choice = switch (script.file.waits_for) {
            .any, .all => mostPicked(talk),
            .host => talk.picked[@ctz(host)],
        } };
    }
    const stays = script.stays(line) orelse return null;
    // Too late to answer: the line goes where it goes by itself.
    return if (talk.time + 0.5 * @as(f64, frame.dt) >= stays) .{} else null;
}

/// The answer most players gave; as many for two of them, the one of the first
/// player who gave either.
fn mostPicked(talk: *const Talk) ?u8 {
    var votes: [talk_mod.max_choices]u8 = @splat(0);
    for (talk.picked) |picked| if (picked != talk_mod.no_pick) {
        votes[picked] += 1;
    };
    const most = std.mem.max(u8, &votes);
    for (talk.picked) |picked| if (picked != talk_mod.no_pick and votes[picked] == most) return picked;
    return null;
}

/// Whoever holds the button long enough wants it to go on to the next answer.
fn readHurry(frame: *const Frame, script: *const Script, talk: *Talk) void {
    if (!script.file.skip or talk.hurried) return;
    for (&talk.held, &frame.presses, 0..) |*held, *press, player| {
        if (!frame.isHere(player) or !press.hurry) {
            held.* = 0;
            continue;
        }
        held.* += frame.dt;
        if (held.* + frame.dt / 2 >= hurry_seconds) talk.asked |= @as(u32, 1) << @intCast(player);
    }
    talk.hurried = switch (script.file.waits_for) {
        .any => talk.asked & frame.here != 0,
        .all => talk.asked & frame.here == frame.here,
        .host => talk.asked & components.timeline_mod.hostOf(frame.here) != 0,
    };
}

/// Whether it goes by at once: asked for, or the time line that waits for it is
/// being skipped.
fn isHurried(frame: *const Frame, entity: Entity, talk: *const Talk) bool {
    return talk.hurried or timeline_runner.isRushed(frame.films, frame.world, entity);
}

/// On to the next answer to give, everything on the way done and nothing of it
/// heard. An answer is not given for anybody.
fn hurry(frame: *const Frame, entity: Entity, script: *const Script) void {
    if (frame.world.getComponentMut(entity, Talk)) |talk| talk.hurried = true;
    for (0..script.file.lines.len + 1) |passed| {
        const talk = frame.world.getComponentMut(entity, Talk) orelse return;
        if (talk.state != .on) return;
        if (talk.offered != 0) {
            talk.hurried = false;
            talk.forgetHurry();
            timeline_runner.endRush(frame.films, frame.world, entity);
            // This one is heard, unless it was on already.
            if (passed > 0) say(frame, entity, script);
            return;
        }
        goOn(frame, entity, script, .{});
    }
    // One that goes round, with nobody asked anything.
    finish(frame, entity, script);
}

// ─── What the speakers do ────────────────────────────────────────────────────

/// Whoever speaks plays the clip they speak with, and everybody else the one
/// they listen with. Unless it is said in passing, nobody walks off meanwhile.
fn showClips(frame: *const Frame, entity: Entity, script: *const Script) void {
    const talk = frame.world.getComponentMut(entity, Talk) orelse return;
    const line = script.lineOf(talk) orelse return;
    const row = &script.file.lines[line];
    for (script.file.speakers, 0..) |*speaker, index| {
        if (speaker.entity.len == 0) continue;
        const actor = frame.who(speaker.entity) orelse continue;
        if (talk.state == .on and !script.file.aside) frame.cue(entity, .{ .speaks = actor });
        const speaks = if (script.who[line]) |who| who == index else false;
        if (speaks and row.clip.len > 0 and !talk.clip_done) {
            if (!clip_track.hasEnded(frame.world, actor, row.clip)) {
                clip_track.act(frame.world, actor, row.clip, false);
                continue;
            }
            talk.clip_done = true;
        }
        const clip = if (speaks and speaker.speaking.len > 0) speaker.speaking else speaker.listening;
        if (clip.len > 0) clip_track.act(frame.world, actor, clip, true);
    }
}

// ─── After everything moved: the picture ─────────────────────────────────────

/// The camera conversations share, made with the first that films.
fn makeCamera(frame: *const Frame, script: *const Script) void {
    if (!script.films() or cameraOf(frame.world) != null) return;
    const world = frame.world;
    const camera = world.createNamedEntity("Talk Camera") catch return;
    world.setComponent(camera, TalkCamera, .{}) catch return world.destroyEntity(camera);
    putAway(world, camera, false);
}

fn cameraOf(world: *const World) ?Entity {
    const cameras = world.entitiesWith(TalkCamera);
    return if (cameras.len > 0) cameras[0] else null;
}

/// Off, and as it was made: what it last saw is nobody's business. `cut` says
/// that the picture jumps to what comes after it.
fn putAway(world: *World, camera: Entity, cut: bool) void {
    world.setComponent(camera, Transform, .{}) catch {};
    world.setComponent(camera, components.CameraComponent, .{ .active = false }) catch {};
    film_stage.rest(world, camera, cut);
    if (world.getComponentMut(camera, TalkCamera)) |mark| mark.talk = world_mod.null_entity;
}

/// Take the picture of the conversation that has the camera: the first that is
/// on, else the one on its way out.
pub fn film(frame: *const Frame) void {
    const world = frame.world;
    const camera = cameraOf(world) orelse return;
    const filming = whoFilms(frame);
    const was = world.getComponent(camera, TalkCamera).?.talk;
    if (filming) |entity| {
        if (picture(frame, entity, camera, if (was == entity) world_mod.null_entity else was)) {
            if (world.getComponentMut(camera, TalkCamera)) |mark| mark.talk = entity;
            return;
        }
    }
    if (was == world_mod.null_entity) return;
    // One that left in its own time ended on the player's own picture.
    const landed = if (world.getComponent(was, Talk)) |talk| talk.landed else false;
    putAway(world, camera, !landed);
    if (!landed) frame.cue(camera, .cut);
}

fn whoFilms(frame: *const Frame) ?Entity {
    var leaving: ?Entity = null;
    for (frame.runner.talks(frame.world)) |entity| {
        const talk = frame.world.getComponent(entity, Talk) orelse continue;
        if (talk.state == .off) continue;
        const script = frame.runner.cache.get(talk.getFile()) orelse continue;
        if (!script.films()) continue;
        if (talk.state == .on) return entity;
        if (leaving == null and talk.filmed >= 0) leaving = entity;
    }
    return leaving;
}

/// One conversation's picture; false when it has none to show. `before` is the
/// conversation that had the camera until now, when it was another.
fn picture(frame: *const Frame, entity: Entity, camera: Entity, before: Entity) bool {
    const world = frame.world;
    const script = frame.runner.cache.get(world.getComponent(entity, Talk).?.getFile()) orelse return false;
    frame.runner.cast.gather(frame.runner.allocator, world, entity, &script.names) catch {};
    const under = film_stage.cameraUnder(world);
    const below: ?View = if (under) |known| film_stage.viewOf(world, known) else null;
    const flat = if (below) |home| home.flat > 0 else false;
    const talk = world.getComponentMut(entity, Talk).?;
    const blend = script.file.blend;

    if (talk.state == .leaving) {
        const home = below orelse return false;
        const away = camera_rig.blend(viewFrom(talk.picture), home, @floatCast(ease.apply(.smooth, talk.time / blend)));
        film_stage.take(world, camera, away, camera_priority, .goes_on) catch return false;
        return true;
    }

    const line = script.lineOf(talk) orelse return false;
    const set: film_stage.Set = .{
        .world = world,
        .cast = &frame.runner.cast,
        .models = frame.hooks.models,
        .ctx = frame.hooks.ctx,
        .wall = frame.hooks.wall,
        .face = frame.hooks.face,
        // In the middle of a film with bars it is seen between them too.
        .bars = if (below) |home| (if (home.film > 0 and home.shape != camera_rig.default_shape) home.shape else null) else null,
    };
    var own: OwnShot = .{};
    const shot = shotOf(frame, script, line, flat, &own) orelse {
        // Nobody to look at: the picture stays what it is.
        if (talk.filmed < 0) return false;
        film_stage.take(world, camera, viewFrom(talk.picture), camera_priority, .goes_on) catch return false;
        return true;
    };
    const wanted = camera_rig.view(shot, talk.time, set.stage(), @intCast(line));

    var cut = false;
    const comes_on = talk.filmed < 0 and before == world_mod.null_entity;
    if (talk.filmed < 0) {
        talk.filmed = 0;
        talk.glide = 0;
        talk.filmed_line = @intCast(line);
        cut = blend == 0 or below == null;
        if (before != world_mod.null_entity) {
            // From the other one's picture, not from the player's.
            if (film_stage.viewOf(world, camera)) |last| talk.from = pictureOf(last);
            talk.filmed = @floatCast(blend);
            talk.glide = @floatCast(blend);
            talk.glided = 0;
            cut = blend == 0;
        }
    } else if (talk.filmed_line != talk.line) {
        talk.filmed_line = @intCast(line);
        talk.from = talk.own;
        talk.glide = @floatCast(shot.blend);
        talk.glided = 0;
        // The same speaker again is the same picture.
        cut = talk.glide == 0 and !isNear(wanted, viewFrom(talk.own));
    }
    var view = wanted;
    if (talk.glided < talk.glide) view = camera_rig.blend(viewFrom(talk.from), view, @floatCast(ease.apply(shot.ease, talk.glided / talk.glide)));
    talk.own = pictureOf(view);
    if (below) |home| {
        if (talk.filmed < blend) view = camera_rig.blend(home, view, @floatCast(ease.apply(.smooth, talk.filmed / blend)));
    }
    talk.picture = pictureOf(view);
    talk.filmed += frame.dt;
    talk.glided += frame.dt;
    if (cut) frame.cue(camera, .cut) else if (comes_on) frame.cue(camera, .comes_on);
    film_stage.take(world, camera, view, camera_priority, if (cut) .cuts else if (comes_on) .comes_on else .goes_on) catch return false;
    return true;
}

/// A shot the conversation finds by itself.
const OwnShot = struct { shot: Shot = .{}, frame: [1][]const u8 = .{""} };

/// The picture of a line: its own, or whoever speaks, over the shoulder of whom
/// they speak to. The one who comes first in `speakers` is always seen from the
/// same side of the two, so nobody changes places when the other one speaks.
fn shotOf(frame: *const Frame, script: *const Script, line: usize, flat: bool, own: *OwnShot) ?*const Shot {
    if (script.file.lines[line].shot) |*shot| return shot;
    const speaker = script.speakerOf(line) orelse return null;
    if (flat or speaker.entity.len == 0 or frame.who(speaker.entity) == null) return null;
    own.frame = .{speaker.entity};
    own.shot = .{ .frame = &own.frame, .size = .medium, .side = 20 };
    if (script.listenerOf(line)) |listener| {
        if (frame.who(listener.entity) != null) {
            own.shot.over = listener.entity;
            own.shot.side = if (script.who[line].? < script.to[line].?) 1 else -1;
        }
    }
    return &own.shot;
}

/// Whether nobody would see the picture jump from one to the other.
fn isNear(one: View, other: View) bool {
    var apart: f32 = 0;
    var turned: f32 = 0;
    for (one.position, other.position) |here, there| apart += (there - here) * (there - here);
    for (one.rotation, other.rotation) |here, there| turned += here * there;
    return apart < 0.04 * 0.04 and @abs(turned) > 0.9999 and @abs(one.fov - other.fov) < 0.5;
}

fn viewFrom(kept: talk_mod.Picture) View {
    var view: View = .{};
    inline for (@typeInfo(View).@"struct".field_names) |name| @field(view, name) = @field(kept, name);
    return view;
}

fn pictureOf(view: View) talk_mod.Picture {
    var kept: talk_mod.Picture = .{};
    inline for (@typeInfo(View).@"struct".field_names) |name| @field(kept, name) = @field(view, name);
    return kept;
}

test {
    _ = @import("talk_runner_tests.zig");
}
