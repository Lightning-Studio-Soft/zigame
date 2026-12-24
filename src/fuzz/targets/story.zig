//! Fuzz targets: the three files a story is made of (docs/STORY.md) — a time
//! line, a conversation and a quest. All three come with a project somebody
//! else made, and all three are run by the game, so what parses is played in a
//! small world with the engine's own runners. What must hold then is what the
//! engine promises about any file at all:
//!
//! - a time line leaves the world the same watched, skipped by running and
//!   skipped by a jump, and shows only pictures a camera can take;
//! - a conversation leaves the game's values the same read line by line and
//!   hurried through, with the same answers given;
//! - a quest is where its file has a place for it, and the same twice.
//!
//! What `zigame check` says of each file alone is asked for as well: whatever the file
//! holds, there is an answer.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const components = @import("../../components/mod.zig");
const digest = @import("../../harness/digest.zig");
const math = @import("../../math/vec.zig");
const event_bus = @import("../../components/event_bus.zig");
const story = @import("../../story/story.zig");
const story_check = @import("../../project/story_check.zig");
const ComponentRegistry = @import("../../ecs/component_registry.zig").ComponentRegistry;
const World = @import("../../ecs/world.zig").World;
const Transform = @import("../../math/transform.zig").Transform;
const Table = @import("../../ui/strings.zig").Table;
const Languages = @import("../../ui/languages.zig").Languages;

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const timeline_file = story.timeline_file;
const talk_file = story.talk_file;
const quest_file = story.quest_file;

/// `timelines/<name>.timeline.json` (`story/timeline_file.zig`).
pub const timeline = Target{
    .name = "timeline",
    .format = .json,
    .run = runTimeline,
    .max_input_bytes = 16 * 1024,
    .dictionary = &(wordsOf(&.{
        timeline_file.File,  timeline_file.Shot,   timeline_file.Key,   timeline_file.Clip,  timeline_file.Sound,
        timeline_file.Music, timeline_file.Effect, timeline_file.Event, timeline_file.Shake, timeline_file.Screen,
        timeline_file.Line,  timeline_file.Fade,   timeline_file.Actor, timeline_file.Inner, timeline_file.Talk,
    }) ++ cast_words ++ [_][]const u8{
        "Transform.position",          "Transform.rotation", "Light.intensity", "Camera.fov",
        "Variables.vars.coins.number", "Timeline.time",      "Timeline.speed",  "ParticleEmitter.emitting",
        "game",                        "prefabs/bird.json",  inner_path,        timeline_path,
        "note",                        "smooth",             "step",            "bounce",
    }),
};

/// `talks/<name>.talk.json` (`story/talk_file.zig`).
pub const talk = Target{
    .name = "talk",
    .format = .json,
    .run = runTalk,
    .max_input_bytes = 16 * 1024,
    .dictionary = &(wordsOf(&.{ talk_file.File, talk_file.Speaker, talk_file.Line, talk_file.Choice, timeline_file.Shot }) ++ cast_words ++ phrases),
};

/// `quests/<name>.quest.json` (`story/quest_file.zig`).
pub const quest = Target{
    .name = "quest",
    .format = .json,
    .run = runQuest,
    .max_input_bytes = 16 * 1024,
    .dictionary = &(wordsOf(&.{ quest_file.File, quest_file.Step }) ++ cast_words ++ phrases),
};

const timeline_path = "timelines/t.timeline.json";
const inner_path = "timelines/inner.timeline.json";
const talk_path = "talks/t.talk.json";
const quest_path = "quests/t.quest.json";

/// Who and what the small world has.
const cast_words = [_][]const u8{ "Guard", "Hero", "Gate", "Dust", "Tower", "Bird", "coins", "has_key", "name" };

/// What a condition, a deed and an event are written with.
const phrases = [_][]const u8{
    "coins > 3",  "not has_key", "has_key and coins >= 2", "quest.t",    "quest.t == done", "quest.t.first", "name == Mira",
    "coins += 1", "coins = 0",   "has_key = true",         "start t",    "fail t",          "done t.first",  "emit bell",
    "play t",     "end",         "collect",                "enter Gate", "first",           "((",            "or",
};

/// Every key of these row types.
fn wordsOf(comptime types: []const type) [countOf(types)][]const u8 {
    comptime {
        var words: [countOf(types)][]const u8 = undefined;
        var at = 0;
        for (types) |Row| for (@typeInfo(Row).@"struct".field_names) |name| {
            words[at] = name;
            at += 1;
        };
        return words;
    }
}

fn countOf(comptime types: []const type) usize {
    var count = 0;
    for (types) |Row| count += @typeInfo(Row).@"struct".field_names.len;
    return count;
}

// ─── The small world ─────────────────────────────────────────────────────────

const dt: f32 = 1.0 / 60.0;

/// A guard, a hero, a gate with a lamp, dust, two cameras and the game's own
/// values, with every runner, stepped as the session steps them.
const Stage = struct {
    allocator: Allocator,
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,
    films: story.timeline_runner.Runner,
    talks: story.talk_runner.Runner,
    quests: story.quest_control.Cache,
    owner: u32 = 0,
    dt: f32 = dt,

    fn init(self: *Stage, allocator: Allocator) !void {
        self.* = .{
            .allocator = allocator,
            .world = .init(allocator),
            .registry = try common.builtinRegistry(allocator),
            .bus = .init(allocator),
            .films = .init(allocator, ""),
            .talks = .init(allocator, ""),
            .quests = .init(allocator, ""),
        };
        errdefer self.deinit();
        for ([_][]const u8{ "Guard", "Hero", "Gate", "Dust", "Tower", "Player Camera" }, 0..) |name, index| {
            const entity = try self.world.createNamedEntity(name);
            try self.world.setComponent(entity, Transform, .{ .position = math.vec3(@floatFromInt(index), 0, 2) });
        }
        try self.give("Guard", components.CharacterBody{});
        try self.give("Guard", components.Animator{ .playing = false });
        try self.give("Hero", components.CharacterBody{});
        try self.give("Gate", components.LightComponent{});
        try self.give("Dust", components.ParticleEmitter{});
        try self.give("Tower", components.CameraComponent{ .active = false });
        try self.give("Player Camera", components.CameraComponent{});
        const game = try self.world.createNamedEntity("Game");
        var table: components.Variables = .{};
        table.declare("coins").?.number = 4;
        table.declare("has_key").?.kind = .flag;
        table.declare("name").?.kind = .text;
        try self.world.setComponent(game, components.Variables, table);
        self.owner = try self.world.createNamedEntity("Story");
    }

    fn deinit(self: *Stage) void {
        self.quests.deinit();
        self.talks.deinit();
        self.films.deinit();
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn give(self: *Stage, name: []const u8, component: anytype) !void {
        const entity = components.reactions.findByName(&self.world, name) orelse return error.NobodyThere;
        try self.world.setComponent(entity, @TypeOf(component), component);
    }

    fn step(self: *Stage, presses: story.talk_runner.Press) void {
        self.bus.beginFrame();
        const hooks: story.timeline_runner.Hooks = .{ .ctx = self, .cue = cue, .spawn = spawn };
        const quests: story.quest_runner.Frame = .{ .cache = &self.quests, .world = &self.world, .bus = &self.bus };
        var speech: story.talk_runner.Frame = .{
            .runner = &self.talks,
            .films = &self.films,
            .quests = &self.quests,
            .world = &self.world,
            .bus = &self.bus,
            .hooks = hooks,
            .dt = self.dt,
        };
        speech.presses[0] = presses;
        const film: story.timeline_runner.Frame = .{
            .runner = &self.films,
            .world = &self.world,
            .registry = &self.registry,
            .bus = &self.bus,
            .hooks = hooks,
            .dt = self.dt,
        };
        if (story.quest_runner.isUsed(&self.world)) story.quest_runner.advance(&quests);
        story.talk_runner.advance(&speech);
        story.timeline_runner.advance(&film);
        story.talk_runner.begin(&speech);
        if (story.quest_runner.isUsed(&self.world)) for (self.bus.events()) |event| story.quest_runner.hear(&quests, &event);
        story.timeline_runner.film(&film);
        story.talk_runner.film(&speech);
    }

    fn cue(_: *anyopaque, _: u32, _: story.timeline_runner.Cue) void {}

    /// Any prefab is one entity with another under it.
    fn spawn(ctx: *anyopaque, prefab: []const u8) ?u32 {
        const self: *Stage = @ptrCast(@alignCast(ctx));
        if (!std.mem.startsWith(u8, prefab, "prefabs/")) return null;
        const root = self.world.createNamedEntity("Fresh") catch return null;
        self.world.setComponent(root, Transform, .{}) catch return null;
        const under = self.world.createNamedEntity("Hat") catch return null;
        self.world.setParent(under, root) catch return null;
        return root;
    }

    fn worldDigest(self: *const Stage) u64 {
        return digest.worldDigest(&self.world, &self.registry);
    }

    /// The same world to the last bit; else who is another, and in what.
    fn expectSame(self: *Stage, other: *Stage, comptime what: []const u8) !void {
        if (self.worldDigest() == other.worldDigest()) return;
        std.debug.print("\n{d} entities, and {d}\n", .{ self.world.entityCount(), other.world.entityCount() });
        var walk = self.world.entityIterator();
        while (walk.next()) |entity| for (self.registry.allMetas()) |*meta| {
            const mine = self.world.getComponentByMeta(entity, meta);
            const theirs = if (other.world.isAlive(entity)) other.world.getComponentByMeta(entity, meta) else null;
            if (mine == null and theirs == null) continue;
            if (mine != null and theirs != null and digest.componentDigest(meta, mine.?) == digest.componentDigest(meta, theirs.?)) continue;
            std.debug.print("  {d} {s}: {s} ({}, {})\n", .{ entity, self.world.getName(entity) orelse "", meta.name, mine != null, theirs != null });
        };
        return common.oracle("" ++ what, "", "");
    }

    fn values(self: *const Stage) *const components.Variables {
        for (self.world.entitiesWith(components.Variables)) |entity| return self.world.getComponent(entity, components.Variables).?;
        unreachable; // The stage has one, and no story takes it away.
    }

    /// No picture a camera can't take: numbers that are numbers, a turn that is one.
    fn expectCameras(self: *const Stage) !void {
        for (self.world.entitiesWith(components.CameraComponent)) |entity| {
            const camera = self.world.getComponent(entity, components.CameraComponent).?;
            if (!std.math.isFinite(camera.fov)) return common.oracle("story: a camera's view is no number", self.world.getName(entity) orelse "", "");
            const place = self.world.getComponent(entity, Transform) orelse continue;
            const turn: [4]f32 = place.rotation;
            var size: f32 = 0;
            for (turn) |lane| size += lane * lane;
            if (!(size > 0.98 and size < 1.02)) return common.oracle("story: a camera's turn is none", self.world.getName(entity) orelse "", "");
            for (@as([4]f32, place.position)[0..3]) |lane| {
                if (!std.math.isFinite(lane)) return common.oracle("story: a camera is nowhere", self.world.getName(entity) orelse "", "");
            }
        }
    }
};

// ─── A time line ─────────────────────────────────────────────────────────────

const inner =
    \\{ "length": 1, "shots": [ { "frame": ["Guard"] } ], "keys": [ { "at": 0.5, "entity": "Gate", "field": "Light.intensity", "value": 3 } ],
    \\  "events": [ { "at": 0.25, "event": "inner" } ] }
;

/// How it is gone through.
const Watched = enum { played, run, jumped };

fn runTimeline(allocator: Allocator, input: []const u8) anyerror!void {
    // Refused: nothing to play. What it takes to say so is the target too.
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var diag: timeline_file.Diag = .{};
        const file = try timeline_file.parse(arena_state.allocator(), input, &diag);
        const length = timeline_file.lastMoment(&file);
        if (!(length >= 0 and std.math.isFinite(length))) return common.oracle("timeline: its last moment is none", input, "");
        var deaf: Deaf = .{};
        try story_check.checkFilmKeys(&deaf, timeline_path, &file, &no_strings, &two_languages);
    }
    var played: Stage = undefined;
    try played.init(allocator);
    defer played.deinit();
    try watch(&played, input, .played);
    inline for (.{ Watched.run, Watched.jumped }) |how| {
        var skipped: Stage = undefined;
        try skipped.init(allocator);
        defer skipped.deinit();
        try watch(&skipped, input, how);
        try played.expectSame(&skipped, "timeline: the world is another when it is skipped (" ++ @tagName(how) ++ ")");
    }
}

/// Go through the whole of it.
fn watch(stage: *Stage, input: []const u8, watched: Watched) !void {
    var diag: timeline_file.Diag = .{};
    try stage.films.cache.put(inner_path, inner, &diag);
    try stage.films.cache.put(timeline_path, input, &diag);
    const plan = try stage.films.cache.load(timeline_path, &diag);
    if (watched == .played) try expectPlan(plan);
    // However long it is, it is over in so many steps.
    stage.dt = @floatCast(@max(dt, plan.length / most_steps));
    var line: components.Timeline = .{ .state = .playing, .skip = if (watched == .jumped) .jump else .run };
    line.setFile(timeline_path);
    try stage.world.setComponent(stage.owner, components.Timeline, line);
    var steps: usize = 0;
    // Each conversation takes a step of its own.
    while (steps < most_steps + 8 + plan.talks.len) : (steps += 1) {
        if (steps == 2 and watched != .played) story.timeline_control.skip(&stage.world, stage.owner);
        stage.step(.{});
        try stage.expectCameras();
        if (stage.world.getComponent(stage.owner, components.Timeline).?.state == .done) break;
    } else return common.oracle("timeline: it is never over", input, "");
    // How it was gone through is the one thing that may differ.
    const over = stage.world.getComponentMut(stage.owner, components.Timeline).?;
    over.skip = .run;
    over.skipping = false;
    // Whoever is made next has the same id.
    _ = try stage.world.createNamedEntity("Next");
}

const most_steps = 40;

/// What every reader of a plan counts on.
fn expectPlan(plan: *const story.timeline_plan.Plan) !void {
    inline for (.{ "shots", "clips", "sounds", "music", "effects", "events", "shakes", "screens", "lines", "fades", "actors", "talks" }) |list| {
        var before: f64 = 0;
        for (@field(plan, list)) |*placed| {
            if (!(placed.on >= before)) return common.oracle("timeline: a row is out of its order", list, "");
            if (!(placed.until >= placed.on)) return common.oracle("timeline: a row is over before it starts", list, "");
            before = placed.on;
        }
    }
    for (0..most_steps + 1) |index| {
        const time = plan.length * @as(f64, @floatFromInt(index)) / most_steps;
        const cover = story.timeline_eval.coverAt(plan, time);
        if (!(cover.amount >= 0 and cover.amount <= 1)) return common.oracle("timeline: the picture is covered more than whole", "", "");
        const bars = story.timeline_eval.barsAt(plan, time);
        if (!(bars >= 0 and std.math.isFinite(bars))) return common.oracle("timeline: the bars have no shape", "", "");
        for (plan.tracks) |*track| {
            const value = story.timeline_eval.valueAt(track, time, false) orelse continue;
            switch (value) {
                .number => |number| if (!std.math.isFinite(number)) return common.oracle("timeline: a key's value is no number", track.field, ""),
                .lanes => |lanes| for (lanes.values[0..lanes.count]) |lane| {
                    if (!std.math.isFinite(lane)) return common.oracle("timeline: a key's value is no number", track.field, "");
                },
                .flag, .text => {},
            }
        }
    }
}

// ─── A conversation ──────────────────────────────────────────────────────────

fn runTalk(allocator: Allocator, input: []const u8) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: talk_file.Diag = .{};
    const script = try talk_file.parse(arena, input, &diag);
    for (script.file.lines, 0..) |*line, index| {
        if (script.goals[index] == .line and script.goals[index].line >= script.file.lines.len) return common.oracle("talk: a line leads out of the file", line.id, "");
        if (line.id.len > 0 and script.find(line.id) == null) return common.oracle("talk: a line is not found by its own name", line.id, "");
        _ = script.speakerOf(index);
        _ = script.listenerOf(index);
        if (script.stays(index)) |seconds| if (!(seconds >= 0 and std.math.isFinite(seconds))) return common.oracle("talk: a line stays for no time there is", line.id, "");
    }
    // As `zigame check` walks it.
    var deaf: Deaf = .{};
    try story_check.checkWays(arena, &deaf, talk_path, &script);
    try story_check.checkTalkKeys(&deaf, talk_path, &script, &no_strings, &two_languages);

    const read = try speak(allocator, input, false);
    const hurried = try speak(allocator, input, true);
    // One that goes round for ever is somewhere else each time.
    if (!read.over or !hurried.over) return;
    if (!std.meta.eql(read.values, hurried.values)) return common.oracle("talk: the game's values are others when it is hurried", input, "");
}

/// A game that has none of its lines in `strings.json`, and speaks another language too.
const no_strings: Table = .{ .allocator = std.heap.page_allocator };
const two_languages: Languages = .{ .count = 1 };

/// Somebody `zigame check` can tell what it finds.
const Deaf = struct {
    pub fn add(_: *Deaf, _: anytype, _: ?[]const u8, _: ?u32, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        var buffer: [1024]u8 = undefined;
        _ = std.fmt.bufPrint(&buffer, format, args) catch {};
    }
};

const Spoken = struct { over: bool, values: u64 };

fn speak(allocator: Allocator, input: []const u8, hurried: bool) !Spoken {
    var stage: Stage = undefined;
    try stage.init(allocator);
    defer stage.deinit();
    var diag: talk_file.Diag = .{};
    try stage.talks.cache.put(talk_path, input, &diag);
    try stage.quests.put(quest_path, a_quest, &diag);
    var state: components.Talk = .{ .state = .on };
    state.setFile(talk_path);
    try stage.world.setComponent(stage.owner, components.Talk, state);
    // A step is long enough for the words of a line to be out.
    stage.dt = 0.5;
    var asked: u8 = 0;
    for (0..160) |_| {
        const now = stage.world.getComponent(stage.owner, components.Talk).?;
        if (now.state == .off) break;
        if (hurried) story.talk_control.hurry(&stage.world, stage.owner);
        // The answers are the same both ways: the first, the second, the first.
        stage.step(.{ .accept = true, .down = !hurried and asked % 2 == 1 });
        try stage.expectCameras();
        asked +%= 1;
    }
    const over = stage.world.getComponent(stage.owner, components.Talk).?.state == .off;
    return .{ .over = over, .values = std.hash.Wyhash.hash(0, std.mem.asBytes(stage.values())) };
}

const a_quest = "{ \"title\": \"T\", \"steps\": [ { \"id\": \"first\", \"text\": \"One\" }, { \"text\": \"Two\", \"count\": \"coins\", \"to\": 9 } ] }";

// ─── A quest ─────────────────────────────────────────────────────────────────

fn runQuest(allocator: Allocator, input: []const u8) anyerror!void {
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var diag: quest_file.Diag = .{};
        const plan = try quest_file.parse(arena_state.allocator(), input, &diag);
        var deaf: Deaf = .{};
        try story_check.checkQuestKeys(&deaf, quest_path, &plan, &no_strings, &two_languages);
    }
    const first = try pursue(allocator, input);
    const second = try pursue(allocator, input);
    if (first != second) return common.oracle("quest: the same game twice is not the same", input, "");
}

/// The world after a while with the quest in it, everything it can hear said.
fn pursue(allocator: Allocator, input: []const u8) !u64 {
    var stage: Stage = undefined;
    try stage.init(allocator);
    defer stage.deinit();
    var diag: quest_file.Diag = .{};
    try stage.quests.put(quest_path, input, &diag);
    try story.quest_control.start(&stage.world, "t", false);
    const plan = story.quest_control.planOf(&stage.quests, "t") orelse return common.oracle("quest: it was read and is not there", input, "");
    for (0..24) |round| {
        stage.step(.{});
        const entity = components.quests_mod.owner(&stage.world) orelse return common.oracle("quest: nobody has it", input, "");
        const list = stage.world.getComponent(entity, components.Quests).?;
        for (list.all()) |*row| {
            const own = if (std.mem.eql(u8, row.getName(), "t")) plan else continue;
            const progress = own.progress(row);
            if (progress[0] > progress[1]) return common.oracle("quest: more is done than there is", input, "");
            for (own.file.steps, 0..) |_, index| {
                _ = own.stateOf(row, index);
                const count = own.countOf(&stage.world, row, index) orelse continue;
                if (!std.math.isFinite(count[0]) or !std.math.isFinite(count[1])) return common.oracle("quest: a count is no number", input, "");
            }
        }
        // The game goes on: a coin, a key, and one of its events after another.
        _ = components.variables_mod.addNumber(&stage.world, "coins", 1);
        const kinds = [_]event_bus.Kind{ .collect, .death, .enter, .timer, .hit, .custom };
        var event: event_bus.Event = .{ .kind = kinds[round % kinds.len], .source = 3, .other = 2 };
        if (event.kind == .custom) event.setName("bell");
        const frame: story.quest_runner.Frame = .{ .cache = &stage.quests, .world = &stage.world, .bus = &stage.bus };
        story.quest_runner.hear(&frame, &event);
        for (plan.file.steps) |*step| if (!step.on.isEmpty()) {
            var named: event_bus.Event = .{ .kind = .custom, .source = 1 };
            named.setName(step.on.name);
            story.quest_runner.hear(&frame, &named);
        };
    }
    return stage.worldDigest();
}
