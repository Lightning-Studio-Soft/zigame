//! **A quest, as a file** (docs/STORY.md → "Quests"):
//! `quests/<name>.quest.json`, whose progress an entity's `Quests` keeps.
//!
//! ```json
//! {
//!   "title": "The way to the harbour",
//!   "text": "The gate is shut after dark. Somebody has the key.",
//!   "when": "met_guard",
//!   "steps": [
//!     { "id": "key", "text": "Find the key", "when": "has_key" },
//!     { "id": "coins", "text": "Pick up three coins", "on": "collect Coin", "times": 3 },
//!     { "id": "gate", "text": "Open the gate", "on": "gate_open", "do": "coins -= 3" },
//!     { "id": "quiet", "text": "Wake nobody", "fail_on": "alarm", "optional": true }
//!   ],
//!   "do": "emit harbour_open"
//! }
//! ```
//!
//! The steps are taken in the file's order, each once the ones before it are
//! done. Everything a step names has to hold; one that names nothing is done by a
//! script or a line of a conversation (`done harbour.key`).
//!
//! What is asked here is asked of the world and of what a `Quests` keeps, never
//! of anything else, so every machine that has both agrees.
const std = @import("std");
const story_json = @import("story_json.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Condition = @import("condition.zig").Condition;
const Deeds = @import("deed.zig").Deeds;

const Allocator = std.mem.Allocator;
const quests_mod = components.quests_mod;
const Quest = quests_mod.Quest;
pub const Diag = story_json.Diag;
pub const ParseError = story_json.Error;

/// The folder quests live in.
pub const folder = "quests";
/// What a quest's file name ends with.
pub const extension = ".quest.json";
/// Largest file read.
pub const max_bytes: usize = 256 * 1024;
pub const max_steps: usize = quests_mod.max_steps;
/// Longest title or step: what a widget holds.
const max_words: usize = components.ui_common.max_text_len;
/// What a step may not be called: `quest.harbour.done` is the quest's own.
const reserved = [_][]const u8{ "off", "on", "done", "failed" };

/// What a row waits for when a variable changes, and a quest does not.
const variable_event = components.event_bus.Kind.variable.eventName();

/// Something that happens, and to whom: `collect Coin`, `death Merchant`,
/// `gate_open`.
pub const Heard = struct {
    /// An event's name: one of the engine's (enter, exit, hit, death, collect,
    /// click, …) or one the game tells itself.
    name: []const u8 = "",
    /// Whom it is about, by name or by tag; anybody when left out.
    whose: []const u8 = "",

    pub const kind_words = "\"collect Coin\" | \"gate_open\"";

    pub fn isEmpty(self: *const Heard) bool {
        return self.name.len == 0;
    }

    pub fn readJson(reader: *story_json.Reader, value: story_json.Value) story_json.Error!Heard {
        const text = std.mem.trim(u8, try reader.readValue([]const u8, value, null), " ");
        const end = std.mem.findScalar(u8, text, ' ') orelse text.len;
        if (end == 0) return reader.refuse("names no event (collect Coin, gate_open)", .{});
        const most = components.event_bus.max_name_len;
        if (end > most) return reader.refuse("\"{s}\" is longer than an event's name can be ({d} letters)", .{ text[0..end], most });
        if (std.mem.eql(u8, text[0..end], variable_event)) return reader.refuse("waits for a variable, which is no event: ask for what it is, \"when\": \"coins >= 3\"", .{});
        return .{ .name = text[0..end], .whose = std.mem.trim(u8, text[end..], " ") };
    }
};

/// One thing to do.
pub const Step = struct {
    /// What a condition, a line and a script call it.
    id: []const u8 = "",
    /// What the tracker says; `@key` for a line in strings.json.
    text: []const u8 = "",
    /// Done when this happened, …
    on: Heard = .{},
    /// … so many times.
    times: u32 = 1,
    /// Done when this holds. With `on`, only what happens while it holds counts.
    when: Condition = .{},
    /// Done when this variable has reached `to`.
    count: []const u8 = "",
    to: ?f64 = null,
    /// What finishing it does.
    do: Deeds = .{},
    /// Failed when this holds, or this happens.
    fail: Condition = .{},
    fail_on: Heard = .{},
    /// Nobody is told of it before it is done, or failed.
    hidden: bool = false,
    /// The quest is done without it, and does not fail with it.
    optional: bool = false,

    pub const ranges = .{ .times = .{ 1, quests_mod.max_times }, .to = .{ -1e9, 1e9 } };
    pub const longest = .{ .text = max_words };
    pub const about = .{
        .id = "what a condition (quest.harbour.key), a line (done harbour.key) and a script call it",
        .text = "what the tracker says; @key for one in strings.json",
        .on = "done when this happened: an event, and whose (a name or a tag)",
        .times = "how often it has to happen",
        .when = "done when this holds; with on, only what happens while it holds counts",
        .count = "done when this variable has reached to",
        .to = "the number count has to reach",
        .do = "what finishing it does",
        .fail = "failed when this holds",
        .fail_on = "failed when this happens",
        .hidden = "the tracker keeps quiet about it until it is done or failed",
        .optional = "the quest is done without it",
    };

    /// Whether anything it names can finish it: else somebody has to say so.
    pub fn isAsked(self: *const Step) bool {
        return !self.on.isEmpty() or !self.when.isEmpty() or self.count.len > 0;
    }

    /// Whether it is only something not to do: it is watched from the start, and
    /// done with the quest.
    pub fn isPromise(self: *const Step) bool {
        return !self.isAsked() and (!self.fail.isEmpty() or !self.fail_on.isEmpty());
    }

    /// Whether the quest waits for it.
    pub fn isNeeded(self: *const Step) bool {
        return !self.optional and !self.isPromise();
    }
};

pub const File = struct {
    note: []const u8 = "",
    title: []const u8 = "",
    text: []const u8 = "",
    /// It starts by itself when this happens, …
    on: Heard = .{},
    /// … or when this holds, for a quest the scene's `Quests` lists.
    when: Condition = .{},
    steps: []const Step = &.{},
    /// Every step is there to do from the start.
    any_order: bool = false,
    /// It can be started again once it is over.
    repeats: bool = false,
    fail: Condition = .{},
    fail_on: Heard = .{},
    do: Deeds = .{},

    pub const required = [_][]const u8{ "title", "steps" };
    pub const longest = .{ .title = max_words, .text = max_words };
    pub const about = .{
        .note = "what it is, in words, for whoever reads the file",
        .title = "what the player reads; @key for one in strings.json",
        .text = "a line more about it, for a screen of the game's own",
        .on = "it starts by itself when this happens, once the scene's Quests lists it",
        .when = "it starts by itself when this holds, once the scene's Quests lists it",
        .steps = "what there is to do, in order",
        .any_order = "every step is there to do from the start",
        .repeats = "it can be started again once it is over",
        .fail = "it is lost when this holds",
        .fail_on = "it is lost when this happens",
        .do = "what finishing it does: coins += 10, emit harbour_open",
    };
};

/// Where a step is.
pub const StepState = enum { off, on, done, failed };

/// A file that was read through.
pub const Plan = struct {
    file: File,
    /// Whether anything that happens matters to it.
    hears: bool,

    /// The step called `id`, or null.
    pub fn find(self: *const Plan, id: []const u8) ?usize {
        if (id.len == 0) return null;
        for (self.file.steps, 0..) |*step, index| if (std.mem.eql(u8, step.id, id)) return index;
        return null;
    }

    /// Where step `index` of `quest` is: `on` when it is there to do now.
    pub fn stateOf(self: *const Plan, quest: *const Quest, index: usize) StepState {
        switch (quest.step(index)) {
            quests_mod.step_done, quests_mod.asked_to_end => return .done,
            quests_mod.step_failed, quests_mod.asked_to_fail => return .failed,
            else => {},
        }
        if (quest.state != .on) return .off;
        const step = &self.file.steps[index];
        if (self.file.any_order or step.isPromise()) return .on;
        // Nothing before it is still waited for.
        for (self.file.steps[0..index], 0..) |*before, earlier| {
            if (before.isNeeded() and quest.step(earlier) != quests_mod.step_done) return .off;
        }
        return .on;
    }

    /// Whether everything the quest waits for is done.
    pub fn isFinished(self: *const Plan, quest: *const Quest) bool {
        for (self.file.steps, 0..) |*step, index| {
            if (step.isNeeded() and quest.step(index) != quests_mod.step_done) return false;
        }
        return true;
    }

    /// How many of the steps it waits for are done, and how many there are.
    pub fn progress(self: *const Plan, quest: *const Quest) [2]usize {
        var steps: [2]usize = .{ 0, 0 };
        for (self.file.steps, 0..) |*step, index| {
            if (!step.isNeeded()) continue;
            steps[1] += 1;
            if (self.stateOf(quest, index) == .done) steps[0] += 1;
        }
        return steps;
    }

    /// How far step `index` has counted, and up to what; null for one that counts
    /// nothing.
    pub fn countOf(self: *const Plan, world: *const World, quest: *const Quest, index: usize) ?[2]f64 {
        const step = &self.file.steps[index];
        const to: f64 = if (step.count.len > 0) step.to.? else if (step.times > 1) @floatFromInt(step.times) else return null;
        if (self.stateOf(quest, index) == .done) return .{ to, to };
        const counted: f64 = if (step.count.len > 0)
            components.variables_mod.getNumber(world, step.count) orelse 0
        else
            @floatFromInt(quest.step(index));
        return .{ @min(counted, to), to };
    }
};

pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) ParseError!Plan {
    const value = try story_json.parseText(arena, text, max_bytes, diag);
    if (value != .object) {
        diag.set("a quest is an object with a title and steps", .{});
        return error.InvalidJson;
    }
    var reader: story_json.Reader = .{ .arena = arena, .diag = diag };
    return resolve(try reader.read(File, value), diag);
}

fn resolve(file: File, diag: *Diag) ParseError!Plan {
    const steps = file.steps;
    if (file.title.len == 0) return refuse(diag, "title is empty: it is what the player reads", .{});
    if (steps.len == 0) return refuse(diag, "steps is empty: there is nothing to do", .{});
    if (steps.len > max_steps) return refuse(diag, "{d} steps; at most {d}", .{ steps.len, max_steps });
    var needed = false;
    var hears = !file.on.isEmpty() or !file.fail_on.isEmpty();
    for (steps, 0..) |*step, index| {
        if (step.isNeeded()) needed = true;
        if (!step.on.isEmpty() or !step.fail_on.isEmpty()) hears = true;
        if (step.id.len > 0) try checkId(steps[0..index], step.id, index, diag);
        if (step.times > 1 and step.on.isEmpty()) return refuse(diag, "steps[{d}].times counts how often something happened: name it with on", .{index});
        if (step.count.len > 0 and step.to == null) return refuse(diag, "steps[{d}] counts {s} up to nothing: say how many with to", .{ index, step.count });
        if (step.count.len == 0 and step.to != null) return refuse(diag, "steps[{d}].to needs count, the variable that has to reach it", .{index});
        if (step.count.len > 0 and !step.on.isEmpty()) return refuse(diag, "steps[{d}] counts an event (on) and a variable (count): one of them", .{index});
        if (step.isPromise() and step.do.list.len > 0) return refuse(diag, "steps[{d}] only says what fails it, so nothing finishes it: put its do on the quest", .{index});
    }
    if (!needed) return refuse(diag, "every step is optional or only says what fails it: nothing is left to do", .{});
    return .{ .file = file, .hears = hears };
}

fn checkId(before: []const Step, id: []const u8, index: usize, diag: *Diag) ParseError!void {
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return refuse(diag, "steps[{d}].id \"{s}\": letters, digits and _ only, so a condition can name it", .{ index, id });
    }
    for (reserved) |word| {
        if (std.mem.eql(u8, id, word)) return refuse(diag, "steps[{d}].id can't be \"{s}\": that is what a quest itself can be", .{ index, id });
    }
    for (before, 0..) |*other, earlier| {
        if (std.mem.eql(u8, other.id, id)) return refuse(diag, "steps[{d}].id \"{s}\" is steps[{d}]'s already", .{ index, id, earlier });
    }
}

fn refuse(diag: *Diag, comptime format: []const u8, args: anytype) ParseError {
    diag.set(format, args);
    return error.InvalidField;
}

/// The format in words, one line a key.
pub fn describe(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("A quest (quests/<name>.quest.json) has:\n");
    try story_json.describe(writer, File, "  ");
    try writer.writeAll("\nEach row of steps has:\n");
    try story_json.describe(writer, Step, "  ");
}

test {
    _ = @import("quest_file_tests.zig");
}
