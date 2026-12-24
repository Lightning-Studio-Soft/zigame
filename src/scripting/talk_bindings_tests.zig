//! `zigame.talk` from Lua: every call writes the `Talk` the runner reads, a
//! name works like an entity, and a mistake is an error in words.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Talk = core.components.Talk;
const talk_mod = core.components.talk_mod;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const gate =
    \\{ "speakers": [ { "id": "guard", "name": "Gatekeeper" } ],
    \\  "lines": [ { "who": "guard", "say": "Halt!" },
    \\    { "id": "ask", "who": "guard", "say": "The key?", "choices": [ { "say": "Here." }, { "say": "What key?" }, { "say": "Not yet." } ] } ] }
;

test "a script starts a conversation by its name, reads what is said, answers it and ends it" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var files: support.StoryFiles = .init(harness.root());
    defer files.deinit();
    var diag: core.story.talk_file.Diag = .{};
    try files.talks.put("talks/gate.talk.json", gate, &diag);
    harness.runtime.story_hook = files.hook();
    try harness.write("scripts/talk.lua",
        \\local frame = 0
        \\function on_update(self)
        \\  frame = frame + 1
        \\  local talk = zigame.talk
        \\  if frame == 1 then
        \\    assert(not talk.speaking() and talk.now() == nil and not talk.speaking("gate"))
        \\    local guard = talk.start("gate")
        \\    assert(guard.id == zigame.world.find("gate").id)
        \\    assert(talk.speaking() and talk.speaking("gate") and talk.speaking(guard))
        \\    assert(talk.now() == nil)
        \\  elseif frame == 2 then
        \\    local now = talk.now()
        \\    assert(now.entity.id == zigame.world.find("gate").id and now.file == "talks/gate.talk.json")
        \\    assert(now.line == 2 and now.id == "ask" and now.who == "guard" and now.name == "Gatekeeper")
        \\    assert(now.text == "The key?" and now.time == 1.5)
        \\    assert(#now.choices == 2 and now.choices[1].number == 1 and now.choices[2].number == 3)
        \\    assert(now.choices[2].text == "Not yet.")
        \\    assert(not talk.answer("gate", 2))
        \\    assert(talk.answer("gate", 3, 2))
        \\  elseif frame == 3 then
        \\    talk.start("gate")
        \\    assert(talk.now().line == 2)
        \\    talk.start("gate", { from = "ask" })
        \\    talk.hurry()
        \\  elseif frame == 4 then
        \\    talk.stop()
        \\    assert(not talk.speaking())
        \\    talk.stop()
        \\  end
        \\end
        \\
    );
    _ = try harness.spawnScript("Script", "scripts/talk.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const speaking = core.story.talk_control.find(&harness.world, "gate").?;
    const talk = harness.world.getComponent(speaking, Talk).?;
    try expect(talk.state == .on and talk.line == -1);
    // As the runner would have it: the second line is asked, with two answers.
    {
        const on = harness.world.getComponentMut(speaking, Talk).?;
        on.line = 1;
        on.time = 1.5;
        on.offered = 0b101;
    }
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(i32, 0b10), talk.ready);
    try expectEqual(@as(u8, 2), talk.picked[1]);
    try expectEqual(talk_mod.no_pick, talk.picked[0]);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(talk.line == -2 and talk.hurried);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(talk_mod.State.off, talk.state);
}

test "a mistake with a conversation is an error that says what is wrong" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var files: support.StoryFiles = .init(harness.root());
    defer files.deinit();
    var diag: core.story.talk_file.Diag = .{};
    try files.talks.put("talks/gate.talk.json", gate, &diag);
    harness.runtime.story_hook = files.hook();
    try harness.write("scripts/wrong.lua",
        \\function on_start(self)
        \\  self.state.said = {}
        \\  local function try(what, ...)
        \\    local fine, message = pcall(what, ...)
        \\    assert(not fine)
        \\    table.insert(self.state.said, message)
        \\  end
        \\  try(zigame.talk.answer, nil, 1)
        \\  try(zigame.talk.answer, "nobody", 1)
        \\  try(zigame.talk.answer, self, 1)
        \\  zigame.talk.start("gate")
        \\  try(zigame.talk.start, "gate", { from = "nowhere" })
        \\  try(zigame.talk.answer, "gate", 0)
        \\  try(zigame.talk.answer, "gate", {})
        \\  try(zigame.talk.answer, "gate", 1, 99)
        \\  try(zigame.talk.start, string.rep("a", 200))
        \\  zigame.talk.stop("nobody")
        \\  zigame.talk.hurry("nobody")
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
        "nobody speaks",
        "no conversation called \"nobody\"",
        "has no Talk",
        "no line is called \"nowhere\"",
        "an answer is a number from 1 to 8",
        "an answer is a number from 1",
        "a player is a number from 1 to 16",
        "is not a conversation's name",
    }) |words| {
        if (std.mem.indexOf(u8, said, words) == null) {
            std.debug.print("said: {s}\nwanted: {s}\n", .{ said, words });
            return error.NotSaid;
        }
    }
}
