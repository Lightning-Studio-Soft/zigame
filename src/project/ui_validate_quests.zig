//! **What a screen gets wrong about the quests** (docs/STORY.md → "Names on a
//! screen"): `{quest.titel}`, a quest there is no file of, and a `Bar` that is to
//! show words. `ui_validate_rules.zig` asks for every screen file.
const std = @import("std");
const components = @import("../components/mod.zig");
const quest_name = @import("../story/quest_name.zig");
const story_check = @import("story_check.zig");
const strings_mod = @import("../ui/strings.zig");
const words = @import("../ui/words.zig");
const rules = @import("ui_validate_rules.zig");

const Judge = rules.Judge;
const Error = error{OutOfMemory};

/// The lines `strings.json` has for the words of a screen.
pub fn check(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(components.Text)) |entity| {
        try checkSpoken(judge, judge.nameOf(entity, "a Text"), judge.screen.getComponent(entity, components.Text).?.getTemplate());
    }
    for (judge.screen.entitiesWith(components.Button)) |entity| {
        try checkSpoken(judge, judge.nameOf(entity, "a Button"), judge.screen.getComponent(entity, components.Button).?.getLabel());
    }
}

fn checkSpoken(judge: *Judge, who: []const u8, line: []const u8) Error!void {
    const table = judge.strings orelse return;
    const said = table.lookup(strings_mod.keyOf(line) orelse return) orelse return;
    var visit: Visit = .{ .judge = judge, .who = who };
    components.variables_mod.forEachBinding(said, &visit, Visit.call);
    if (visit.failed) return error.OutOfMemory;
}

const Visit = struct {
    judge: *Judge,
    who: []const u8,
    failed: bool = false,

    fn call(self: *Visit, name: []const u8) void {
        _ = checkName(self.judge, self.who, words.Name.of(name).name) catch {
            self.failed = true;
        };
    }
};

/// Whether `name` asks something of a quest, right or wrong, and what is wrong with it. A
/// variable the game has by that name is the game's own, and right.
pub fn checkName(judge: *Judge, who: []const u8, name: []const u8) Error!bool {
    if (!quest_name.isMeant(name)) return false;
    if (isAbout(judge, name)) _ = try read(judge, who, name);
    return true;
}

/// The same for a `Bar`, which shows a number.
pub fn checkNumber(judge: *Judge, who: []const u8, source: []const u8) Error!bool {
    if (source.len < 3 or source[0] != '{' or source[source.len - 1] != '}') return false;
    const name = source[1 .. source.len - 1];
    if (!isAbout(judge, name)) return false;
    const asked = try read(judge, who, name) orelse return true;
    if (asked.isWords()) try judge.fail("{s} reads \"{{{s}}}\", which is words, not a number", .{ who, name });
    return true;
}

fn isAbout(judge: *const Judge, name: []const u8) bool {
    return quest_name.isMeant(name) and !components.variables_mod.isDeclared(judge.game, name);
}

/// What it asks for; null when it shows nothing, which is told.
fn read(judge: *Judge, who: []const u8, name: []const u8) Error!?quest_name.Asked {
    const asked = quest_name.read(name) orelse {
        try judge.fail("{s} reads \"{{{s}}}\", and a quest has no such name ({s})", .{ who, name, quest_name.known_words });
        return null;
    };
    if (asked.quest == .name and story_check.isUnknown(judge.game, judge.project, .quest, asked.quest.name)) {
        try judge.fail("{s} reads \"{{{s}}}\", and there is no quests/{s}.quest.json", .{ who, name, asked.quest.name });
        return null;
    }
    return asked;
}
