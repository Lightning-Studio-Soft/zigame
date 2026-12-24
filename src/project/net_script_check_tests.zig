//! What a script's words say of it in a networked game: what it does on a
//! player's own machine by itself, what a handler takes from there without a
//! look, which of its own fields it writes, which cues it names.
const std = @import("std");
const net_script_check = @import("net_script_check.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Read `source` and hold what was found against `expected`, a line each:
/// `<line> <what> <name>`, whose it is in brackets, and `own` for what stands in
/// a function of the script's own.
fn expectFound(comptime list: []const u8, source: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const reading = try net_script_check.read(arena.allocator(), source);
    var text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (@field(reading, list)) |found| {
        try text.writer.print("{d}", .{found.line});
        if (@hasField(@TypeOf(found), "what")) try text.writer.print(" {t}", .{found.what});
        if (@hasField(@TypeOf(found), "from")) try text.writer.print(" {t}", .{found.from});
        if (@hasField(@TypeOf(found), "component")) try text.writer.print(" {s}.{s}", .{ found.component, found.field });
        if (@hasField(@TypeOf(found), "name")) try text.writer.print(" {s}", .{found.name});
        if (@hasField(@TypeOf(found), "of") and found.of.by != .nothing) try text.writer.print("({t} {s})", .{ found.of.by, found.of.text });
        if (@hasField(@TypeOf(found), "own") and found.own) try text.writer.writeAll(" own");
        if (@hasField(@TypeOf(found), "sent") and found.sent) try text.writer.writeAll(" sent");
        try text.writer.writeByte('\n');
    }
    try expectEqualStrings(expected, text.written());
}

test "what a callback or a listener changes runs on a player's own machine too" {
    try expectFound("changes",
        \\local SPEED = 4
        \\function on_start(self)
        \\  zigame.world.spawn_prefab("prefabs/sword.json", { x = 1 })
        \\  zigame.on("door:opened", function(event)
        \\    zigame.vars.add("doors", 1)
        \\  end)
        \\  zigame.every(2, function() event.coin:destroy() end)
        \\end
        \\function on_update(self, dt)
        \\  for _, coin in ipairs(zigame.world.find_by_tag("coin")) do
        \\    if near(self, coin) then coin:destroy_tree() end
        \\  end
        \\  while false do repeat zigame.world.destroy(target) until true end
        \\  local hit = zigame.physics.raycast(a, b, 50)
        \\  hit.entity:set("Health", { current = 3 })
        \\  self:set("Transform", { position = p })
        \\  crate:set_position(p) self:set_position(p)
        \\  zigame.world.destroy(self.sword)
        \\end
    ,
        \\3 makes prefabs/sword.json
        \\5 counts doors
        \\7 takes_away 
        \\11 takes_away (tag coin)
        \\13 takes_away 
        \\15 writes Health
        \\17 writes Transform
        \\18 takes_away 
        \\
    );
}

test "what only the host runs, an action's handler and a function of the script's own are left alone" {
    try expectFound("changes",
        \\local function give(who) zigame.vars.add("gold", 1) end
        \\function M.take(coin) coin:destroy() end
        \\function on_start(self)
        \\  zigame.net.on_action("take", function(action)
        \\    action.target:destroy()
        \\    zigame.after(1, function() zigame.vars.add("coins", 1) end)
        \\  end)
        \\  self:destroy()
        \\  zigame.world.destroy(self.id)
        \\end
        \\function on_update(self)
        \\  if zigame.net.is_host() then zigame.world.spawn("Crate") end
        \\  if zigame.net.role() == "host" and ready then coin:destroy() else wait() end
        \\  if not zigame.net.is_host() then show() else zigame.vars.set("wave", 2) end
        \\  if zigame.net.role() ~= "client" then zigame.vars.set("wave", 2) end
        \\  if not zigame.net.is_networked() then zigame.vars.set("wave", 2) end
        \\  if zigame.net.is_host() == false then return end
        \\  zigame.vars.set("wave", 3)
        \\end
    , "");
    // …and what it lets everybody else do is not.
    try expectFound("changes",
        \\function on_update(self)
        \\  if not zigame.net.is_host() then zigame.vars.set("a", 1) end
        \\  if zigame.net.is_host() then calm() else zigame.vars.set("b", 1) end
        \\  if zigame.net.role() == "client" then zigame.vars.set("c", 1) end
        \\  if ghost or zigame.net.is_networked() then zigame.vars.set("d", 1) end
        \\  if not zigame.net.is_host() then return end
        \\end
        \\function on_destroy(self) zigame.vars.set("e", 1) end
    ,
        \\2 counts a
        \\3 counts b
        \\4 counts c
        \\5 counts d
        \\8 counts e
        \\
    );
}

test "a script that asks whose machine it is on knows what it does there" {
    const source =
        \\local function authority() return zigame.net.role() ~= "client" end
        \\local isGuest = function() return not zigame.net.is_host() end
        \\function on_start(self)
        \\  self.rules = zigame.net.role() ~= "client"
        \\  self.mine = self:get("PlayerSlot").slot == zigame.net.local_slot()
        \\end
        \\function on_update(self, dt)
        \\  if self.rules then zigame.vars.add("a", 1) end
        \\  if authority() then zigame.vars.add("b", 1) end
        \\  if isGuest() then zigame.vars.add("c", 1) end
        \\  if zigame.net.local_slot() == 1 then zigame.vars.add("d", 1) else zigame.vars.add("e", 1) end
        \\  if self.mine then
        \\    zigame.world.spawn_prefab("prefabs/arrow.json", at)
        \\    self:set("MeshRenderer", { visible = false })
        \\    zigame.world.find("Hint"):set("Label", { text = "E: open" })
        \\  end
        \\  if ready and not self.mine then return end
        \\  zigame.world.destroy(self.sword)
        \\  self:set("Light", { intensity = 3 })
        \\end
    ;
    inline for (.{ "changes", "prefabs", "written" }) |list| try expectFound(list, source, "");
    // What comes after such a question is asked again.
    try expectFound("changes",
        \\function on_update(self, dt)
        \\  if mine then show() end
        \\  zigame.vars.add("a", 1)
        \\  local mine = zigame.net.local_slot() == 2
        \\  if mine then return end
        \\end
        \\function on_destroy(self) zigame.vars.add("b", 1) end
    , "3 counts a\n7 counts b\n");
}

test "a thing is what the script looked for, by its name or its tag, and nothing when it does not say" {
    try expectFound("changes",
        \\function on_start(self) self.door = zigame.world.find("Door") end
        \\function on_update(self, dt)
        \\  self.door:set("Transform", { position = p })
        \\  zigame.world.find("Lamp"):set("Light", { intensity = 1 })
        \\  for _, coin in ipairs(zigame.world.find_by_tag("coin")) do coin:destroy() end
        \\  local coins = zigame.world.find_by_tag("coin")
        \\  coins[1]:destroy()
        \\  for _, one in ipairs(coins) do zigame.world.destroy(one) end
        \\  local crates = zigame.world.find_in_radius(here, 3, "crate")
        \\  crates[#crates]:set_position(p)
        \\  zigame.world.set_many(crates, "Health", "current", 5)
        \\  zigame.world.destroy(zigame.world.find("Gate"))
        \\  local near = zigame.world.find_in_radius(here, 3)
        \\  near[1]:destroy()
        \\  local lid = self.door:child("Lid")
        \\  lid:destroy()
        \\  local either = zigame.world.find("A") or zigame.world.find("B")
        \\  either:destroy()
        \\  zigame.world.find("Rat " .. number):destroy()
        \\  zigame.world.spawn("Crate", { Replicated = {} })
        \\end
    ,
        \\3 writes Transform(name Door)
        \\4 writes Light(name Lamp)
        \\5 takes_away (tag coin)
        \\7 takes_away (tag coin)
        \\8 takes_away (tag coin)
        \\10 writes Transform(tag crate)
        \\11 writes Health(tag crate)
        \\12 takes_away (name Gate)
        \\14 takes_away 
        \\16 takes_away 
        \\18 takes_away 
        \\19 takes_away 
        \\20 makes Crate sent
        \\
    );
    // Another's field is not the script's own name, nor is the same field of another.
    try expectFound("changes",
        \\function on_start(self)
        \\  local coin = zigame.world.find("Coin")
        \\  self.gate = zigame.world.find("Gate")
        \\  event.coin:destroy()
        \\  gate:destroy()
        \\  event.gate:destroy()
        \\  things(1).gate:destroy()
        \\  list[1].coin:destroy()
        \\  coin:destroy()
        \\  self.gate:destroy()
        \\end
    , "4 takes_away \n5 takes_away \n6 takes_away \n7 takes_away \n8 takes_away \n9 takes_away (name Coin)\n10 takes_away (name Gate)\n");
    // One name for two things is neither.
    try expectFound("changes",
        \\function on_start(self)
        \\  local it = zigame.world.find("Door")
        \\  it:destroy()
        \\  it = event.other
        \\  local a, b = zigame.world.find("A"), zigame.world.find("B")
        \\  b:destroy()
        \\  local gate = zigame.world.find("Gate")
        \\  zigame.on("open", function(gate) gate:destroy() end)
        \\end
    , "3 takes_away \n6 takes_away \n8 takes_away \n");
}

test "whether a script hears the numbers, opens the game to others, and by which model" {
    const Case = struct { source: []const u8, hears: bool = false, hosts: bool = false, whole: bool = false, state_sync: bool = false };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Case{
        .{ .source = "function on_start(self) zigame.on('net_message', function(m) if m.topic == 'coins' then zigame.vars.set('coins', m.data) end end) end", .hears = true },
        .{ .source = "function on_start(self) zigame.on('open', function(m) zigame.vars.set('coins', m.data) end) end" },
        .{ .source = "zigame.net.host(4242, { model = \"lockstep\", players = 4 })", .hosts = true, .whole = true },
        .{ .source = "zigame.net.host() if zigame.net.model() == 'state_sync' then calm() end -- not \"rollback\"", .hosts = true, .state_sync = true },
        .{ .source = "zigame.net.join(address) host(1) print('rollback')", .whole = true },
    }) |case| {
        const reading = try net_script_check.read(arena.allocator(), case.source);
        try expectEqual([4]bool{ case.hears, case.hosts, case.whole, case.state_sync }, [4]bool{ reading.hears_numbers, reading.hosts, reading.names_whole, reading.names_state_sync });
    }
}

test "a line that says it is meant is" {
    try expectFound("changes",
        \\function on_update(self)
        \\  zigame.world.spawn_prefab("prefabs/puff.json") -- net-ok: a puff of dust
        \\  -- net-ok
        \\  leaf:destroy()
        \\  leaf:destroy()
        \\end
    , "5 takes_away \n");
}

test "a number from a player's machine that nothing holds is named, with where it is used first" {
    try expectFound("trusts",
        \\function on_start(self)
        \\  zigame.net.on_action("hit", function(action)
        \\    local victim = zigame.world.find("Guard")
        \\    local health = victim:get("Health").current
        \\    victim:set("Health", { current = health - action.data.damage })
        \\    victim:set("Transform", { position = action.data.at })
        \\  end)
        \\  zigame.net.on_action("shop", function(it)
        \\    local count, price = it.data.count, it.data.price
        \\    local data = it.data
        \\    zigame.vars.add("gold", -price)
        \\    zigame.vars.add("arrows", count)
        \\    self:set("Transform", { position = data.at })
        \\  end)
        \\  zigame.net.on_action("load", function(action) self:set("Health", action.data) end)
        \\  zigame.on("net_message", function(message)
        \\    local score = tonumber(message.data)
        \\    zigame.vars.set("score", score)
        \\  end)
        \\end
    ,
        \\5 action damage
        \\6 action at
        \\11 action price
        \\12 action count
        \\13 action at
        \\15 action 
        \\18 message 
        \\
    );
}

test "a number that is compared, held to a range or looked up is not, nor what is only asked for" {
    try expectFound("trusts",
        \\function on_start(self)
        \\  zigame.net.on_action("a", function(action)
        \\    if action.data.damage > 10 then return false, "too much" end
        \\    zigame.vars.add("wounds", action.data.damage)
        \\    zigame.vars.add("gold", math.min(action.data.gold * 2, 5))
        \\    local item = SHOP[action.data.item]
        \\    if not item then return false end
        \\    local at = action.data.at
        \\    if distance(self, at) > 3 then return false end
        \\    self:set("Transform", { position = at })
        \\    self:set("Label", { text = action.data.words })
        \\    if (action.data.x + 1) // 2 < 4 then self:set("Bar", { value = action.data.x }) end
        \\  end)
        \\  zigame.net.on_action("b", function(action)
        \\    if not allowed(action.data) then return false end
        \\    zigame.vars.add("gold", action.data.gold)
        \\  end)
        \\  if not zigame.net.is_host() then
        \\    zigame.on("net_message", function(message) zigame.vars.set("told", message.data) end)
        \\  end
        \\  zigame.on("net_message", function(message)
        \\    if message.topic == "told" and not zigame.net.is_host() then zigame.vars.set("told", message.data) end
        \\  end)
        \\  zigame.on("net_message", function(message)
        \\    if zigame.net.is_host() then return end
        \\    zigame.vars.set("told", message.data)
        \\  end)
        \\end
    , "");
    // …and what the host hears is not.
    try expectFound("trusts",
        \\function on_start(self)
        \\  zigame.on("net_message", function(message)
        \\    if zigame.net.is_host() then zigame.vars.set("told", message.data) end
        \\  end)
        \\end
    , "3 message \n");
    // Asking whether it is there, or what it is, holds nothing.
    try expectFound("trusts",
        \\function on_start(self)
        \\  zigame.net.on_action("a", function(action)
        \\    if not action.data.gold or type(action.data.gold) ~= "number" or action.data.gold == nil then return false end
        \\    zigame.vars.add("gold", action.data.gold)
        \\  end)
        \\end
    , "4 action gold\n");
}

test "a thing a player's machine names is taken on trust when the handler never looks at it" {
    try expectFound("trusts",
        \\function on_start(self)
        \\  zigame.net.on_action("take", function(action)
        \\    if not action.target then return false end
        \\    action.target:destroy()
        \\    zigame.vars.add("coins", 1)
        \\  end)
        \\  zigame.net.on_action("open", function(action)
        \\    local door = action.target
        \\    zigame.world.destroy(door)
        \\  end)
        \\end
    , "4 target \n9 target \n");
    try expectFound("trusts",
        \\function on_start(self)
        \\  zigame.net.on_action("take", function(action)
        \\    if not action.target:has("Collectible") then return false end
        \\    action.target:destroy()
        \\  end)
        \\  zigame.net.on_action("near", function(action)
        \\    if far(self, action.target) then return false end
        \\    action.target:destroy()
        \\  end)
        \\  zigame.net.on_action("tag", function(action)
        \\    local coin = action.target
        \\    if coin:get("Tag").value ~= "coin" then return false end
        \\    coin:destroy()
        \\  end)
        \\end
    , "");
}

test "the fields of its own entity a script writes, and the cues it names" {
    const source =
        \\function on_update(self, dt)
        \\  self:set("Light", { intensity = 2, color = { r = 1, g = 0 }, range = f({ depth = 3 }) })
        \\  self:set("Transform", place)
        \\  other:set("Light", { intensity = 0 })
        \\  self.child:set("Light", { intensity = 0 })
        \\  self:set("Rope", { length = 3 }) -- net-ok
        \\  zigame.cue("bang", { at = here })
        \\  zigame.cue(name)
        \\  zigame.cue("step_" .. ground)
        \\end
    ;
    try expectFound("written", source, "2 Light.intensity\n2 Light.color\n2 Light.range\n");
    try expectFound("written", "local function hide(self) self:set(\"MeshRenderer\", { visible = false }) end", "1 MeshRenderer.visible own\n");
    try expectFound("cues", source, "7 bang\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expect(!(try net_script_check.read(arena.allocator(), source)).counts);
    try expect((try net_script_check.read(arena.allocator(), "local function f() zigame.vars.set('a', 1) end")).counts);
}

test "the prefabs a script makes things from, and whether it moves or takes away its own entity" {
    const source =
        \\function on_start(self)
        \\  zigame.world.spawn_prefab("prefabs/coin.json", at)
        \\  zigame.world.spawn_prefab("prefabs/" .. kind .. ".json")
        \\  zigame.world.spawn_prefab("prefabs/dust.json") -- net-ok
        \\  if won then zigame.world.spawn_prefab("prefabs/cup.json") end
        \\end
    ;
    try expectFound("prefabs", source, "2 prefabs/coin.json\n5 prefabs/cup.json\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { source: []const u8, moves: bool, leaves: bool };
    for ([_]Case{
        .{ .source = source, .moves = false, .leaves = false },
        .{ .source = "function on_update(self) zigame.physics.move(self.id, way) end", .moves = true, .leaves = false },
        .{ .source = "function on_update(self) zigame.physics.move(other.id, way) hit.entity:destroy() end", .moves = false, .leaves = false },
        .{ .source = "function on_update(self) self:set('Transform', { position = p }) end", .moves = true, .leaves = false },
        .{ .source = "function on_update(self) self:set_position(p) other:set_position(p) end", .moves = true, .leaves = false },
        .{ .source = "function on_update(self) if done then self:destroy() end end", .moves = false, .leaves = true },
        .{ .source = "local function f(self) zigame.world.destroy(self.id) end", .moves = false, .leaves = true },
        .{ .source = "local function f(self) zigame.world.destroy(self) end", .moves = false, .leaves = true },
        .{ .source = "local function f(self) zigame.world.destroy(self.sword) zigame.physics.move(self.sword.id, way) end", .moves = false, .leaves = false },
        .{ .source = "local function f(self) zigame.world.destroy(self:child()) zigame.world.destroy(self[1]) end", .moves = false, .leaves = false },
    }) |case| {
        const reading = try net_script_check.read(arena.allocator(), case.source);
        try expectEqual([2]bool{ case.moves, case.leaves }, [2]bool{ reading.moves, reading.leaves });
    }
}

test "a file that is no script is read to its end" {
    for ([_][]const u8{
        "end end else until ) } ] function",
        "function on_update(",
        "if if if then then else",
        "zigame.net.on_action(\"a\", function(action) local a, b, = action.data",
        "local",
        "repeat until until",
        "zigame.",
        "self:set(\"A\", {",
        ":set(",
        "for",
        "= in :set( ]:destroy( ):destroy(",
        "function on_start(self) zigame.on(\"net_message\", function(m) zigame.vars.set(m.data",
    }) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const reading = try net_script_check.read(arena.allocator(), source);
        try expect(reading.changes.len + reading.trusts.len < 4);
    }
    // Deeper and longer than any Lua: it stops, and it comes back, in a time that
    // grows with the file and not with its square.
    for ([_][]const u8{
        "do ",
        "function() ",
        "if a then ",
        "repeat ",
        "f(function(a) local b = ",
        "self:set(\"A\", { self:set(\"A\", { ",
        "a:destroy() --[[net-ok]] ",
        "--[[net-ok]]\na:destroy()\n",
        "local a, b, c = action.data.a, ",
        "zigame.net.on_action(\"a\", function(action) x(action.data.a) ",
        "zigame.on(\"net_message\", function(m) ",
        "function ",
        "function a.b.c",
        "x = a.b.c.d",
        "x = zigame.world.find(",
        "a = zigame.net.role() ",
    }) |again| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena.allocator(), "function on_update(self)\n");
        while (text.items.len < 1 << 17) try text.appendSlice(arena.allocator(), again);
        const reading = try net_script_check.read(arena.allocator(), text.items);
        try expectEqual(@as(usize, 0), reading.changes.len + reading.written.len);
    }
}
