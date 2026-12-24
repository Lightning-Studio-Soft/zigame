//! `zigame.timeline` from Lua: every call writes the `Timeline` the runner
//! reads, a name works like an entity, and a mistake is an error in words.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Timeline = core.components.Timeline;
const State = core.components.timeline_mod.State;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a script plays, pauses, seeks and skips a time line by its name" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var files: support.StoryFiles = .init(harness.root());
    defer files.deinit();
    var diag: core.story.timeline_file.Diag = .{};
    try files.timelines.put("timelines/intro.timeline.json",
        \\{ "length": 8, "shots": [ { "at": 0, "name": "yard", "position": [0, 1, 5] }, { "at": 5, "name": "close", "position": [0, 1, 2] } ] }
    , &diag);
    harness.runtime.story_hook = files.hook();
    try harness.write("scripts/film.lua",
        \\local frame = 0
        \\function on_update(self)
        \\  frame = frame + 1
        \\  local timeline = zigame.timeline
        \\  if frame == 1 then
        \\    assert(timeline.state("intro") == nil and not timeline.playing("intro"))
        \\    local film = timeline.play("intro", { speed = 2, loop = true })
        \\    assert(film.id == zigame.world.find("intro").id)
        \\    assert(timeline.state(film) == "playing" and timeline.time(film) == 0)
        \\    assert(timeline.length("intro") == 8)
        \\  elseif frame == 2 then
        \\    timeline.pause("intro")
        \\    assert(timeline.playing("intro"))
        \\    timeline.seek("intro", "close")
        \\    local state, shot = timeline.state("intro")
        \\    assert(state == "paused" and shot == "close" and timeline.time("intro") == 5)
        \\    timeline.resume("intro")
        \\    timeline.seek("intro", 1.5)
        \\  elseif frame == 3 then
        \\    timeline.skip("intro")
        \\  elseif frame == 4 then
        \\    timeline.stop("intro")
        \\    assert(not timeline.playing("intro"))
        \\    timeline.play("intro", { from = "close", loop = false })
        \\  end
        \\end
        \\
    );
    _ = try harness.spawnScript("Script", "scripts/film.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const film = core.story.timeline_control.find(&harness.world, "intro").?;
    const line = harness.world.getComponent(film, Timeline).?;
    try expect(line.speed == 2 and line.loop);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(line.state == State.playing and line.time == 1.5);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(line.skipping);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(line.state == State.playing and line.time == 5 and !line.loop and !line.skipping);
}

test "a mistake with a time line is an error that says what is wrong" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var files: support.StoryFiles = .init(harness.root());
    defer files.deinit();
    var diag: core.story.timeline_file.Diag = .{};
    try files.timelines.put("timelines/intro.timeline.json", "{ \"length\": 1 }", &diag);
    harness.runtime.story_hook = files.hook();
    try harness.write("scripts/wrong.lua",
        \\function on_start(self)
        \\  self.state.said = {}
        \\  local function try(what, ...)
        \\    local fine, message = pcall(what, ...)
        \\    assert(not fine)
        \\    table.insert(self.state.said, message)
        \\  end
        \\  try(zigame.timeline.pause, "nothing")
        \\  try(zigame.timeline.pause, self)
        \\  zigame.timeline.play("intro")
        \\  try(zigame.timeline.seek, "intro", "nowhere")
        \\  try(zigame.timeline.seek, "intro", -1)
        \\  try(zigame.timeline.seek, "intro", 0 / 0)
        \\  try(zigame.timeline.seek, "intro", {})
        \\  self.state.text = table.concat(self.state.said, "|")
        \\end
        \\
    );
    const entity = try harness.spawnScript("Script", "scripts/wrong.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    const instance = for (harness.runtime.instances.items) |one| {
        if (one.entity == entity) break one;
    } else return error.NoInstance;
    harness.runtime.pushRef(instance.self_ref);
    _ = lua.getField(-1, "state");
    _ = lua.getField(-1, "text");
    const said = try lua.toString(-1);
    for ([_][]const u8{
        "no time line called \"nothing\"",
        "has no Timeline",
        "no shot is called \"nowhere\"",
        "a moment is 0 seconds or more",
        "a moment is a number of seconds, or a shot's name",
    }) |words| {
        if (std.mem.indexOf(u8, said, words) == null) {
            std.debug.print("said: {s}\nwanted: {s}\n", .{ said, words });
            return error.NotSaid;
        }
    }
}
