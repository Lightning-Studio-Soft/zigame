//! **A time line in pictures** (docs/STORY.md → "Seeing one"): `timeline_strip`,
//! behind `zigame timeline <project> strip` and the agent's tool. It plays the time
//! line from its start in a session of its own, in the scene that has it, and takes
//! a picture at each of the moments asked for: what a player would have on the
//! screen then, with the bars, the words and the fades. The game that is open is not
//! touched, and nobody's progress is.
//!
//! Every picture is told in words as well: which shot it is, from where, and who is
//! in it, where and how tall. Then what the game heard while it played, so an event
//! nobody listens to or a script that fails is found here and not by a player.
//!
//! Whoever watches reads along: a line that waits is gone past when it has been up as
//! long as it takes to read, and a question gets the first answer there is.
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const ops_mod = @import("ops.zig");
const story_ops = @import("story_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const timeline_ops = @import("timeline_ops.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const serialization = @import("../scene/serialization.zig");
const world_label = @import("../ui/world_label.zig");
const asset_path = @import("../assets/asset_path.zig");
const png = @import("../image/png.zig");
const math = @import("../math/vec.zig");
const story = @import("../story/story.zig");
const events_mod = @import("../harness/events.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Session = ops_mod.Session;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Timeline = components.Timeline;
const Talk = components.Talk;
const Answer = timeline_ops.Answer;
const Held = timeline_ops.Held;
const Fail = timeline_ops.Fail;
const Plan = story.timeline_plan.Plan;
const Player = @import("../project/story_players.zig").Player;
const control = story.timeline_control;
const talk_control = story.talk_control;
const eval = story.timeline_eval;

/// Where a strip goes when nobody says: beside the other pictures the engine makes
/// for whoever works on the project.
const folder = ".zigame/timelines";
/// Most pictures the shots ask for by themselves with two for each.
const pairs_until: usize = 6;
/// Pictures of a time line without shots.
const usual_pictures: usize = 8;
/// Steps a conversation inside it may take, over what the time line itself does.
const talk_seconds: f64 = 120;
/// Rows of one thing among what was heard: from the next on they are counted.
const most_alike: usize = 3;
/// Most of the time line's people named for one picture.
const most_named: usize = 4;
/// Characters the pictures have together, and one of them at the least.
const pictures_chars: usize = 2_400;
const picture_chars: usize = 100;
/// Most of a shot's name.
const name_chars: usize = 40;

pub fn opTimelineStrip(ctx: *anyopaque, allocator: Allocator, request: api.TimelineStripRequest) api.Error!api.TimelineAnswer {
    return timeline_ops.answer(ctx, allocator, request, strip);
}

fn strip(self: *Answer, request: *const api.TimelineStripRequest) Fail!void {
    const session = self.session;
    const held = try timeline_ops.read(self, request.name);
    self.path = held.path;
    const plan = held.plan orelse return self.refuse("{s} does not read: {s}", .{ held.path, held.why });
    if (request.pictures) {
        if (session.renderer == null) return self.refuse("there is nothing here to draw with", .{});
        if (@min(request.width, request.height) < 16 or @max(request.width, request.height) > api.max_strip_side) {
            return self.refuse("a picture is 16 to {d} pixels on a side", .{api.max_strip_side});
        }
    }
    const target: Target = if (request.pictures) try targetOf(self, request, &held) else .{};
    const moments = if (request.pictures) try momentsOf(self, request, plan) else &.{};
    const players = try timeline_ops.playersOf(self);

    try self.out.print("{s}: ", .{held.path});
    try story.timeline_tell.summary(self.out, held.file.?, plan.length);
    try self.out.writeAll("\n");
    const runner = try openRunner(self);
    defer runner.deinit();
    const entity = try begin(self, runner, players, held.path);
    if (request.pictures) {
        runner.ui_width = request.width;
        runner.ui_height = request.height;
    }
    var show: Show = .{
        .answer = self,
        .request = request,
        .held = &held,
        .plan = plan,
        .runner = runner,
        .entity = entity,
        .seen = runner.event_log.total,
    };
    try show.play(moments);
    try show.tellEnd();
    try timeline_ops.tellWrong(self, players, held.path);
    if (show.tiles.items.len > 0) try write(self, &target, request, show.tiles.items);
}

// ─── The session that plays it ───────────────────────────────────────────────

/// A second session on the project, with this one's library and trust: never a
/// fresh build of the project's own code.
fn openRunner(self: *Answer) Fail!*Session {
    const session = self.session;
    const runner = Session.openWith(session.host_allocator, session.io, session.project.root, .{
        .native = .off,
        .native_library = if (session.native) |native| native.library_path else null,
        .trusted = session.trusted,
        .fonts = .add,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.refuse("the project could not be opened a second time ({s})", .{@errorName(err)}),
    };
    runner.event_log.sink = session.event_log.sink;
    // What it earns is forgotten.
    _ = gameflow_ops.beginScratch(runner);
    return runner;
}

/// Load the scene that has the time line at `path` and set it to play: the open one
/// as it is now, saved or not, unless only another one has it.
fn begin(self: *Answer, runner: *Session, players: []const Player, path: []const u8) Fail!Entity {
    const session = self.session;
    const saved = session.scene_path orelse "";
    const elsewhere: ?[]const u8 = if (control.find(&session.world, path) != null) null else for (players) |*player| {
        if (std.mem.eql(u8, player.file, path) and std.mem.startsWith(u8, player.place, "scenes/")) break player.place;
    } else null;
    if (elsewhere) |scene| {
        runner.ops().loadScene(scene) catch |err| return failed(self, err, scene);
        try self.out.print("in {s}\n", .{scene});
    } else {
        // What Play began with, while the game runs.
        const text = if (session.play_state != .stopped and session.snapshot != null)
            session.snapshot.?
        else
            session.ops().sceneJson(self.arena) catch |err| return failed(self, err, saved);
        var diag: serialization.Diag = .{};
        const scene = if (saved.len > 0) saved else session.project.manifest().default_scene;
        runner.loadSceneText(scene, text, &diag) catch |err| return failed(self, err, scene);
    }
    runner.ops().setPlayState(.playing) catch |err| return failed(self, err, "the scene");
    const world = &runner.world;
    const entity = control.find(world, path) orelse control.findOrMake(world, path) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NameTooLong => self.refuse("\"{s}\" is too long for a time line's name", .{path}),
    };
    // What else begins with the scene would lie over it.
    for (world.entitiesWith(Timeline)) |other| if (other != entity) control.stop(world, other);
    for (world.entitiesWith(Talk)) |other| talk_control.stop(world, other);
    const line = world.getComponentMut(entity, Timeline).?;
    line.speed = 1;
    line.loop = false;
    line.hold = false;
    line.state = .stopped;
    control.play(world, entity, .{ .from = 0 });
    return entity;
}

fn failed(self: *Answer, err: anyerror, scene: []const u8) Fail {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return self.refuse("{s} does not load ({s}): `zigame check` says why", .{ if (scene.len > 0) scene else "the open scene", @errorName(err) });
}

// ─── Which moments ───────────────────────────────────────────────────────────

/// When to take a picture, in seconds, in order.
fn momentsOf(self: *Answer, request: *const api.TimelineStripRequest, plan: *const Plan) Fail![]const f64 {
    var found: std.ArrayList(f64) = .empty;
    if (request.at.len > 0) {
        for (request.at) |seconds| {
            if (!std.math.isFinite(seconds) or seconds < 0 or seconds > plan.length) return self.refuse("the time line is {d:.2} s long: there is no picture at {d} s", .{ plan.length, seconds });
            try found.append(self.arena, seconds);
        }
    } else if (request.count > 0 or plan.shots.len == 0) {
        const count: usize = if (request.count > 0) request.count else usual_pictures;
        if (count > api.max_strip_pictures) return self.refuse("{d} pictures; {d} are the most", .{ count, api.max_strip_pictures });
        for (0..count) |index| {
            try found.append(self.arena, plan.length * (@as(f64, @floatFromInt(index)) + 0.5) / @as(f64, @floatFromInt(count)));
        }
    } else try shotMoments(self, plan, &found);
    if (found.items.len > api.max_strip_pictures) return self.refuse("{d} pictures; {d} are the most", .{ found.items.len, api.max_strip_pictures });
    std.mem.sort(f64, found.items, {}, std.sort.asc(f64));
    return found.items;
}

/// A shot as it begins, or while its first words are on the screen when it has some,
/// and as it ends; with many of them, each once. Never while the picture is dark,
/// unless it is all the time.
fn shotMoments(self: *Answer, plan: *const Plan, found: *std.ArrayList(f64)) Fail!void {
    const shots = plan.shots[0..@min(plan.shots.len, api.max_strip_pictures)];
    for (shots, 0..) |*shot, index| {
        const until = @min(if (index + 1 < plan.shots.len) plan.shots[index + 1].on else plan.length, plan.length);
        // Where it has come to rest.
        const from = @min(shot.on + shot.row.blend, until);
        const span = until - from;
        const spoken = wordsBetween(plan, from, until);
        if (shot.row.isGame() or shots.len > pairs_until) {
            try found.append(self.arena, lit(plan, spoken orelse from + span * 0.6, from, until));
        } else {
            const first = lit(plan, spoken orelse from + @min(0.1, span / 4), from, until);
            try found.append(self.arena, first);
            if (span > 0.8 and until - first > 0.6) try found.append(self.arena, lit(plan, until - 0.1, from, until));
        }
    }
    if (shots.len < plan.shots.len) try self.out.print("the first {d} of {d} shots: at or count for others\n", .{ shots.len, plan.shots.len });
}

/// The middle of the first words said from `from` to `until`.
fn wordsBetween(plan: *const Plan, from: f64, until: f64) ?f64 {
    for (plan.lines) |*line| {
        const middle = (line.on + line.until) / 2;
        if (middle >= from and middle < until) return middle;
    }
    return null;
}

/// The moment nearest to `wanted`, from `from` to `until`, at which the picture is not
/// covered.
fn lit(plan: *const Plan, wanted: f64, from: f64, until: f64) f64 {
    const parts = 40;
    var best = wanted;
    var least = eval.coverAt(plan, wanted).amount;
    if (least < 0.25) return wanted;
    var distance = std.math.inf(f64);
    for (0..parts) |part| {
        const time = from + (until - from) * @as(f64, @floatFromInt(part)) / parts;
        const amount = eval.coverAt(plan, time).amount;
        const is_better = if (amount < 0.25) least >= 0.25 or @abs(time - wanted) < distance else amount < least;
        if (!is_better) continue;
        best = time;
        least = amount;
        distance = @abs(time - wanted);
    }
    return best;
}

// ─── Playing it ──────────────────────────────────────────────────────────────

const Show = struct {
    answer: *Answer,
    request: *const api.TimelineStripRequest,
    held: *const Held,
    plan: *const Plan,
    runner: *Session,
    entity: Entity,
    tiles: std.ArrayList(asset_render_ops.Tile) = .empty,
    /// What the game heard, a line each, and how often each thing was.
    heard: std.ArrayList([]const u8) = .empty,
    alike: std.StringArrayHashMapUnmanaged(Alike) = .empty,
    /// How many events the trace had when they were last read.
    seen: u64,
    /// The time line's words that were on when last looked at, and which line of a
    /// conversation was said last.
    spoken: ?*const story.timeline_plan.Placed(story.timeline_file.Line) = null,
    said: usize = 0,
    /// Characters the words of one picture may take.
    share: usize = 0,
    /// Seconds on the clock when last looked at.
    time: f64 = 0,
    steps: usize = 0,
    ended: Ended = .going,

    const Ended = enum { going, over, gone };

    /// One thing that was heard.
    const Alike = struct {
        count: usize = 0,
        /// The step it was heard in last.
        step: usize = 0,
        /// There was more of it than has a line of its own.
        more: bool = false,
        /// Its name, when it is a variable that changed.
        variable: []const u8 = "",
    };

    /// Play it to its end, and take the pictures on the way.
    fn play(self: *Show, moments: []const f64) Fail!void {
        const most: usize = @intFromFloat((self.plan.length + if (self.plan.talks.len > 0) talk_seconds else 5) / Session.fixed_dt);
        self.share = @max(pictures_chars / @max(moments.len, 1), picture_chars);
        var next: usize = 0;
        while (self.steps < most and self.ended == .going) {
            // One that waits for a picture sees the world this step left.
            self.runner.ops().step(1) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.answer.refuse("the game stopped at {d:.2} s ({s})", .{ self.time, @errorName(err) });
            };
            self.steps += 1;
            if (self.runner.world.getComponent(self.entity, Timeline)) |line| {
                self.time = line.time;
                if (!line.isOn()) self.ended = .over;
            } else self.ended = .gone;
            try self.read();
            try self.listen();
            while (next < moments.len and self.time + 0.5 * Session.fixed_dt >= moments[next]) : (next += 1) try self.take(next + 1);
            readAlong(self.runner);
        }
    }

    /// One picture, and what is in it.
    fn take(self: *Show, number: usize) Fail!void {
        const out = self.answer.out;
        const runner = self.runner;
        const request = self.request;
        runner.resolveBindings();
        const session = self.answer.session;
        const pixels = session.renderer.?.renderSession(self.answer.arena, runner, .game, request.width, request.height) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.answer.refuse("the picture at {d:.2} s could not be drawn ({s})", .{ self.time, picture_errors.words(err) });
        };
        const shot = self.shotOn();
        const name = if (shot) |on| story.shot_words.shortOf(on.row.name, name_chars) else "";
        try self.tiles.append(self.answer.arena, .{
            .pixels = pixels,
            .label = try std.fmt.allocPrint(self.answer.arena, "{d}{s}{s}", .{ number, if (name.len > 0) " " else "", name }),
        });
        const start = out.buffered().len;
        try out.print("{d}: {d:.2} s, ", .{ number, self.time });
        if (shot) |on| {
            if (on.row.isGame()) {
                try out.writeAll("the player's camera");
            } else if (name.len > 0) try out.print("\"{s}\"", .{name}) else try out.print("the shot at {d:.2} s", .{on.on});
        } else try out.writeAll("the player's camera");
        const camera = world_label.activeCamera(&runner.world);
        if (camera) |view| {
            // As the file would say it, wherever the world is by now.
            const place = floating_origin.driftOf(&runner.world).written(.{ view.position[0], view.position[1], view.position[2] });
            try out.print(" from {d:.1}, {d:.1}, {d:.1}", .{ tenth(place[0]), tenth(place[1]), tenth(place[2]) });
        } else try out.writeAll(", and the scene has no camera");
        const cover = eval.coverAt(self.plan, self.time);
        if (cover.amount > 0.02) try out.print(", {d:.0} % covered", .{cover.amount * 100});
        if (camera) |view| try self.tellWho(&view, self.share -| (out.buffered().len - start));
        try out.writeAll("\n");
    }

    /// As it is told, with no −0.0.
    fn tenth(value: f32) f32 {
        const near = @round(value * 10) / 10;
        return if (near == 0) 0 else near;
    }

    /// The shot whose picture it is, or null while the picture is the player's.
    fn shotOn(self: *const Show) ?*const story.timeline_plan.Placed(story.timeline_file.Shot) {
        var on: ?*const story.timeline_plan.Placed(story.timeline_file.Shot) = null;
        for (self.plan.shots) |*shot| if (shot.on <= self.time and self.time < shot.until) {
            on = shot;
        };
        return on;
    }

    /// Whom of the time line's people and things the picture has, where and how tall, in
    /// about `room` characters.
    fn tellWho(self: *Show, camera: *const world_label.CameraView, room: usize) Fail!void {
        const arena = self.answer.arena;
        const out = self.answer.out;
        const world = &self.runner.world;
        const aspect = @as(f32, @floatFromInt(self.request.width)) / @as(f32, @floatFromInt(self.request.height));
        const seen_by = camera.viewProjection(aspect);
        var cast: story.timeline_cast.Cast = .{};
        try cast.gather(arena, world, self.entity, &self.plan.names);
        var told: usize = 0;
        var more: usize = 0;
        var spent: usize = 0;
        for (self.plan.names.list.keys()) |name| {
            const entity = cast.find(name) orelse continue;
            const body = story.timeline_cast.bodyOf(world, entity, story_ops.boundsLookup(self.runner));
            if (body.height <= 0) continue;
            const low = onScreen(seen_by, math.vec3(body.position[0], body.feet, body.position[2])) orelse continue;
            const high = onScreen(seen_by, math.vec3(body.position[0], body.feet + body.height, body.position[2])) orelse continue;
            // Its middle line crosses the picture.
            if (@abs(low[0] + high[0]) > 2 or @max(low[1], high[1]) < -1 or @min(low[1], high[1]) > 1) continue;
            const across = (low[0] + high[0]) / 2;
            const who = try std.fmt.allocPrint(arena, "{s} {s} {s} ({d:.0} % tall)", .{
                if (told == 0) "; in it" else ",",
                name,
                if (across < -0.3) "left" else if (across > 0.3) "right" else "middle",
                @abs(high[1] - low[1]) * 50,
            });
            if (more > 0 or told == most_named or spent + who.len > room) {
                more += 1;
                continue;
            }
            spent += who.len;
            told += 1;
            try out.writeAll(who);
        }
        if (more > 0) try out.print("{s} {d}{s}", .{ if (told == 0) "; in it" else " and", more, if (told == 0) " it names" else " more" });
        const is_ours = if (self.shotOn()) |on| !on.row.isGame() else false;
        if (told + more == 0 and is_ours and self.plan.names.count() > 0) try out.writeAll("; nobody it names is in it");
    }

    // ─── What was heard ──────────────────────────────────────────────────────

    /// The time line's own words, as they come on.
    fn read(self: *Show) Fail!void {
        const on = eval.current(story.timeline_file.Line, self.plan.lines, self.time);
        defer self.spoken = on;
        const line = on orelse return;
        if (line == self.spoken) return;
        const words = try self.quoted(line.row.who, line.row.text);
        try self.heard.append(self.answer.arena, try std.fmt.allocPrint(self.answer.arena, "{d:.2} s {s}, to {d:.2} s", .{ self.time, words, line.until }));
    }

    /// `Guard: "Halt!"`, in the game's language.
    fn quoted(self: *Show, who: []const u8, words: []const u8) error{OutOfMemory}![]const u8 {
        const strings = &self.runner.strings;
        return std.fmt.allocPrint(self.answer.arena, "{s}{s}\"{s}\"", .{ strings.resolve(who), if (who.len > 0) ": " else "", strings.resolve(words) });
    }

    /// The words of a conversation behind one of its events: the line that is said, or
    /// the answer that is given. Null for a line without any.
    fn conversed(self: *Show, talks: Entity, event: []const u8, number: usize) error{OutOfMemory}!?Said {
        const is_line = std.mem.eql(u8, event, story.talk_runner.line_event);
        if (is_line) self.said = number;
        const talk = self.runner.world.getComponent(talks, Talk) orelse return null;
        const script = self.runner.stories.talking.runner.cache.get(talk.getFile()) orelse return null;
        if (self.said == 0 or self.said > script.file.lines.len or number == 0) return null;
        const line = &script.file.lines[self.said - 1];
        if (is_line) {
            if (line.say.len == 0) return null;
            const speaker = script.speakerOf(self.said - 1);
            return .{ .about = try self.quoted(if (speaker) |known| known.shownName() else "", line.say) };
        }
        if (number > line.choices.len) return null;
        return .{ .about = try std.fmt.allocPrint(self.answer.arena, "answered {s}", .{try self.quoted("", line.choices[number - 1].say)}) };
    }

    /// Read what the last step told.
    fn listen(self: *Show) Fail!void {
        const trace = &self.runner.event_log;
        var buffer: [48]events_mod.Record = undefined;
        const fresh: usize = @intCast(@min(trace.total - @min(self.seen, trace.total), buffer.len));
        self.seen = trace.total;
        for (trace.collect(.{ .max = fresh }, &buffer)) |*record| {
            const said = try self.wordsOf(record) orelse continue;
            const entry = try self.alike.getOrPutValue(self.answer.arena, said.about, .{ .variable = said.variable });
            const alike = entry.value_ptr;
            // A clock that a script writes is no news in every step.
            const goes_on = said.variable.len > 0 and alike.count > 0 and self.steps - alike.step <= 2;
            alike.count += 1;
            alike.step = self.steps;
            if (goes_on or alike.count > most_alike) {
                alike.more = true;
                continue;
            }
            try self.heard.append(self.answer.arena, try std.fmt.allocPrint(self.answer.arena, "{d:.2} s {s}{s}", .{ self.time, said.about, said.how }));
        }
    }

    /// What happened, and how much of it or to whom: two that are about the same are
    /// one thing that happened twice.
    const Said = struct { about: []const u8, how: []const u8 = "", variable: []const u8 = "" };

    /// One row of the trace as somebody says it: `Gate: sound assets/sfx/gate.wav`.
    /// Null for what a time line is not about.
    fn wordsOf(self: *Show, record: *const events_mod.Record) Fail!?Said {
        const arena = self.answer.arena;
        const about: []const u8 = switch (record.kind) {
            .script_event => "event",
            .audio_play => "sound",
            .variable_changed => "variable",
            .script_error => "script error",
            .scene_load => "scene",
            .nan_guard => "no number",
            else => return null,
        };
        const name = record.entityName();
        const lead = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ name, if (name.len > 0) ": " else "", about });
        if (record.kind == .script_error) if (self.runner.script_errors.getLastOrNull()) |failure| {
            return .{ .about = try std.fmt.allocPrint(arena, "{s} {s}", .{ lead, try failure.format(arena) }) };
        };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, record.detail(), .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A long one is cut.
            else => std.json.Value.null,
        };
        const what = if (parsed == .object) switch (record.kind) {
            .script_event => parsed.object.get("event"),
            .audio_play => parsed.object.get("clip"),
            .variable_changed => parsed.object.get("name"),
            else => null,
        } else null;
        if (what == null or what.? != .string) return .{ .about = try std.fmt.allocPrint(arena, "{s} {s}", .{ lead, record.detail() }) };
        // What a script sends is there twice: as it was sent, and then as it was heard.
        if (record.kind == .script_event and parsed.object.count() == 1) return null;
        var how: Writer.Allocating = .init(arena);
        if (parsed.object.get("screen")) |screen| if (screen == .string) try how.writer.print(" {s}", .{screen.string});
        const amount = story.story_json.numberOf(parsed.object.get("value") orelse .null) orelse 0;
        if (record.kind == .script_event) for ([_][]const u8{ story.talk_runner.line_event, story.talk_runner.choice_event }) |event| {
            if (std.mem.eql(u8, what.?.string, event)) return self.conversed(record.entity, event, @intFromFloat(std.math.clamp(amount, 0, 1000)));
        };
        const told = try std.fmt.allocPrint(arena, "{s} {s}", .{ lead, what.?.string });
        if (record.kind == .variable_changed) {
            const value = try self.valueOf(what.?.string, amount);
            return .{ .about = told, .how = try std.fmt.allocPrint(arena, " = {s}", .{value}), .variable = what.?.string };
        }
        if (amount != 0) try how.writer.print(" {d}", .{amount});
        if (parsed.object.get("other")) |other| if (other == .integer) if (std.math.cast(Entity, other.integer)) |entity| {
            // Its own is the one it is told of.
            const whom = self.runner.world.getName(entity) orelse "";
            if (whom.len > 0 and !std.mem.eql(u8, whom, name)) try how.writer.print(" with {s}", .{whom});
        };
        return .{ .about = told, .how = how.written() };
    }

    /// What a variable holds: `number`, or its word, of which the trace may have none.
    fn valueOf(self: *Show, name: []const u8, number: f64) error{OutOfMemory}![]const u8 {
        const arena = self.answer.arena;
        if (self.variable(name)) |held| if (held.kind == .text) return std.fmt.allocPrint(arena, "\"{s}\"", .{held.getText()});
        // A sum of steps is not told to its last bit.
        return std.fmt.allocPrint(arena, "{d}", .{if (@abs(number) < 1e9) @round(number * 1000) / 1000 else number});
    }

    fn variable(self: *Show, name: []const u8) ?*const components.variables_mod.Variable {
        const table = components.variables_mod.tableConst(&self.runner.world) orelse return null;
        return table.get(name);
    }

    /// What there was more of than has a line of its own. Of a variable that is what it
    /// came to: one that goes on changing has one row in the trace, and no count.
    fn tellMore(self: *Show, about: []const u8, alike: *const Alike) error{OutOfMemory}![]const u8 {
        const arena = self.answer.arena;
        if (alike.variable.len == 0) return std.fmt.allocPrint(arena, "{s}: {d} times in all", .{ about, alike.count });
        const number = components.variables_mod.getNumber(&self.runner.world, alike.variable) orelse
            return std.fmt.allocPrint(arena, "{s} went on changing", .{about});
        return std.fmt.allocPrint(arena, "{s} went on to {s}", .{ about, try self.valueOf(alike.variable, number) });
    }

    /// What was heard, and how it ended.
    fn tellEnd(self: *Show) Fail!void {
        const out = self.answer.out;
        for (self.alike.keys(), self.alike.values()) |about, *alike| {
            if (alike.more) try self.heard.append(self.answer.arena, try self.tellMore(about, alike));
        }
        if (self.heard.items.len > 0) try out.writeAll("heard:\n");
        const most = self.answer.room(500);
        var spent: usize = 0;
        for (self.heard.items, 0..) |line, index| {
            spent += line.len + 3;
            if (spent > most) {
                try out.print("  and {d} more\n", .{self.heard.items.len - index});
                break;
            }
            try out.print("  {s}\n", .{line});
        }
        switch (self.ended) {
            .over => {
                try out.print("over at {d:.2} s", .{self.time});
                const taken = @as(f64, @floatFromInt(self.steps)) * Session.fixed_dt;
                if (taken > self.time + 0.5) try out.print(", {d:.1} s of the game with the conversations", .{taken});
                if (self.plan.shots.len > 0) try out.writeAll(if (self.plan.handsBack()) "; the picture went back to the player" else "; it cuts back to the player's camera, with no shot that gives it back (\"camera\": \"game\")");
                try out.writeAll("\n");
            },
            .going => try out.print("it was still going after {d:.0} s of the game, at {d:.2} s on its clock\n", .{ @as(f64, @floatFromInt(self.steps)) * Session.fixed_dt, self.time }),
            .gone => try out.print("another scene took its place at {d:.2} s\n", .{self.time}),
        }
    }
};

/// Where a point of the world is in the picture, −1 to 1 each way, or null behind the
/// camera.
fn onScreen(seen_by: math.Mat, point: math.Vec) ?[2]f32 {
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), seen_by);
    if (clip[3] <= 0) return null;
    return .{ clip[0] / clip[3], clip[1] / clip[3] };
}

/// What somebody does who reads along (see the file comment).
fn readAlong(runner: *Session) void {
    const world = &runner.world;
    const talking = &runner.stories.talking.runner;
    const entity = story.talk_runner.whoAsks(talking, world) orelse return;
    const talk = world.getComponent(entity, Talk) orelse return;
    const script = talking.cache.get(talk.getFile()) orelse return;
    const line = script.lineOf(talk) orelse return;
    const stays = script.stays(line);
    if (stays != null and talk.offered == 0) return;
    const reading = story.timeline_file.readingTime(script.file.lines[line].say);
    if (talk.time < if (stays) |seconds| @min(reading, seconds / 2) else reading) return;
    _ = talk_control.answer(world, entity, 0, talk.focusOf(0));
}

// ─── The picture's file ──────────────────────────────────────────────────────

const Target = struct {
    /// As the answer calls it, and where it is.
    shown: []const u8 = "",
    absolute: []const u8 = "",
};

fn targetOf(self: *Answer, request: *const api.TimelineStripRequest, held: *const Held) Fail!Target {
    const shown = if (request.out.len > 0) request.out else try std.fmt.allocPrint(self.arena, folder ++ "/{s}.png", .{held.name()});
    if (!std.ascii.endsWithIgnoreCase(shown, ".png")) return self.refuse("the picture's path ends in .png ({s})", .{shown});
    if (request.allow_outside_project and std.fs.path.isAbsolute(shown)) return .{ .shown = shown, .absolute = shown };
    if (asset_path.escapesProject(shown)) return self.refuse("{s} is outside the project", .{shown});
    const absolute = self.session.project.resolveForWrite(self.arena, shown) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return self.refuse("{s} is outside the project", .{shown}),
    };
    return .{ .shown = shown, .absolute = absolute };
}

/// Put the pictures on one sheet and write it.
fn write(self: *Answer, target: *const Target, request: *const api.TimelineStripRequest, tiles: []const asset_render_ops.Tile) Fail!void {
    const sheet = try asset_render_ops.composeSheet(self.arena, tiles, request.width, request.height, asset_render_ops.sheet_max_side);
    const file = png.encodeRgba(self.arena, sheet.width, sheet.height, sheet.pixels) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.refuse("the picture could not be made ({s})", .{@errorName(err)}),
    };
    const io = self.session.io;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(target.absolute)) |parent| cwd.createDirPath(io, parent) catch |err| return self.refuse("{s} could not be written ({s})", .{ target.shown, @errorName(err) });
    cwd.writeFile(io, .{ .sub_path = target.absolute, .data = file }) catch |err| return self.refuse("{s} could not be written ({s})", .{ target.shown, @errorName(err) });
    self.picture = target.shown;
    self.width = sheet.width;
    self.height = sheet.height;
}

test {
    _ = @import("timeline_strip_ops_tests.zig");
}
