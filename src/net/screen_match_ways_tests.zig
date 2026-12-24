//! Every way a screen can write into a match (docs/UI.md -> "Values"), one press each on one
//! machine: in lockstep and rollback none may change the game, and under state sync the same
//! press does, which shows that it landed.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const layout = @import("../ui/layout.zig");
const Kit = @import("../ops/screen_test_kit.zig").Kit;
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Driver = @import("driver.zig").Driver;
const allocator = std.testing.allocator;

const panel_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Panel","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"pointer"}}},
    \\{"id":1,"name":"Power","parent":0,"components":{"Slider":{"bind":"power","max":10,"step":1,"anchor":"top_left","pivot":"top_left","offset":[100,20],"size":[300,60]}}},
    \\{"id":2,"name":"Life","parent":0,"components":{"Slider":{"bind":"Crate/Health.current","max":100,"step":1,"anchor":"top_left","pivot":"top_left","offset":[100,120],"size":[300,60]}}},
    \\{"id":3,"name":"Pick","parent":0,"components":{"Dropdown":{"bind":"power","options":[{"label":"Three","value":"3"},{"label":"Seven","value":"7"}],"anchor":"top_left","pivot":"top_left","offset":[600,20],"size":[300,60]}}},
    \\{"id":4,"name":"Tabs","parent":0,"components":{"Tabs":{"bind":"power","tabs":[{"label":"Two","value":"2"},{"label":"Nine","value":"9"}],"anchor":"top_left","pivot":"top_left","offset":[1000,20],"size":[300,60]}}},
    \\{"id":5,"name":"SetField","parent":0,"components":{"Button":{"label":"A","anchor":"top_left","pivot":"top_left","offset":[100,300],"size":[200,60],"reactions":[{"on":"click","do":"set_field","target":"Crate/Health.current","value":"5"}]}}},
    \\{"id":6,"name":"Disable","parent":0,"components":{"Button":{"label":"B","anchor":"top_left","pivot":"top_left","offset":[400,300],"size":[200,60],"reactions":[{"on":"click","do":"disable","target":"Crate/Spinner"}]}}},
    \\{"id":7,"name":"Enable","parent":0,"components":{"Button":{"label":"C","anchor":"top_left","pivot":"top_left","offset":[700,300],"size":[200,60],"reactions":[{"on":"click","do":"enable","target":"Fan/Spinner"}]}}},
    \\{"id":8,"name":"Destroy","parent":0,"components":{"Button":{"label":"D","anchor":"top_left","pivot":"top_left","offset":[1000,300],"size":[200,60],"reactions":[{"on":"click","do":"destroy","target":"Crate"}]}}},
    \\{"id":9,"name":"ShowText","parent":0,"components":{"Button":{"label":"E","anchor":"top_left","pivot":"top_left","offset":[1300,300],"size":[200,60],"reactions":[{"on":"click","do":"show_text","target":"Sign","value":"mine"}]}}},
    \\{"id":10,"name":"SetVariable","parent":0,"components":{"Button":{"label":"F","anchor":"top_left","pivot":"top_left","offset":[100,400],"size":[200,60],"reactions":[{"on":"click","do":"set_variable","target":"power","value":"8"}]}}},
    \\{"id":11,"name":"PlayFilm","parent":0,"components":{"Button":{"label":"G","anchor":"top_left","pivot":"top_left","offset":[400,400],"size":[200,60],"reactions":[{"on":"click","do":"play_timeline","target":"dawn"}]}}},
    \\{"id":12,"name":"StartTalk","parent":0,"components":{"Button":{"label":"H","anchor":"top_left","pivot":"top_left","offset":[700,400],"size":[200,60],"reactions":[{"on":"click","do":"start_talk","target":"gate"}]}}},
    \\{"id":13,"name":"StartQuest","parent":0,"components":{"Button":{"label":"I","anchor":"top_left","pivot":"top_left","offset":[1000,400],"size":[200,60],"reactions":[{"on":"click","do":"start_quest","target":"harbour"}]}}}]}
;
const stories = [_][2][]const u8{
    .{ "timelines/dawn.timeline.json", "{\"length\":9,\"fades\":[{\"at\":0,\"for\":1,\"from\":1,\"to\":0}]}" },
    .{ "talks/gate.talk.json", "{\"aside\":true,\"lines\":[{\"say\":\"Halt!\"}]}" },
    .{ "quests/harbour.quest.json", "{\"title\":\"The harbour\",\"steps\":[{\"text\":\"Go there\",\"on\":\"there\"}]}" },
};
/// What the screen could change of the game, in one number.
fn stateOf(session: *Session) u64 {
    var hash = std.hash.Wyhash.init(0);
    const world = &session.world;
    const power: f64 = components.variables_mod.getNumber(world, "power") orelse -1;
    hash.update(std.mem.asBytes(&power));
    var iter = world.entityIterator();
    var seen: [4]u64 = @splat(0);
    seen[3] = world.entitiesWith(components.Timeline).len + world.entitiesWith(components.Talk).len + world.entitiesWith(components.Quests).len;
    while (iter.next()) |entity| {
        const name = world.getName(entity) orelse continue;
        // Under state sync a machine that is not the host has not every part of them.
        if (std.mem.eql(u8, name, "Crate")) {
            seen[0] = 1;
            if (world.getComponent(entity, components.Health)) |health| seen[0] += @as(u64, @intFromFloat(health.current)) * 2;
            if (world.getComponent(entity, components.Spinner)) |spinner| seen[0] += @intFromBool(spinner.enabled);
        }
        if (std.mem.eql(u8, name, "Fan")) if (world.getComponent(entity, components.Spinner)) |spinner| {
            seen[1] = 1 + @as(u64, @intFromBool(spinner.enabled));
        };
        if (std.mem.eql(u8, name, "Sign")) if (world.getComponent(entity, components.Label)) |label| {
            seen[2] = std.hash.Wyhash.hash(1, label.getText());
        };
    }
    hash.update(std.mem.asBytes(&seen));
    return hash.final();
}

const Hand = struct {
    /// The widget player 2 presses, and how far along it.
    widget: []const u8,
    share: f32 = 0.5,
    is_up: bool = false,
    has_pressed: bool = false,
    has_picked: bool = false,
    found: bool = false,
    before: ?u64 = null,
    changed: bool = false,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Hand = @ptrCast(@alignCast(ctx));
        if (slot != 1 and slot != 2) return;
        session.ui_width = 1920;
        session.ui_height = 1080;
        if (slot == 2) {
            if (tick >= 30 and !self.is_up) {
                self.is_up = true;
                session.ops().showScreen(.{ .name = "panel" }) catch |err| std.debug.print("not shown: {s}\n", .{@errorName(err)});
            }
            const now = stateOf(session);
            if (tick >= 60 and !self.has_pressed) {
                self.has_pressed = true;
                self.before = now;
                self.press(session, false);
            }
            if (tick >= 90 and !self.has_picked and std.mem.eql(u8, self.widget, "Pick")) {
                self.has_picked = true;
                self.press(session, true);
            }
            if (self.before) |before| self.changed = self.changed or now != before;
        }
        _ = session.captureInputFrame(1);
    }

    fn press(self: *Hand, session: *Session, is_option: bool) void {
        var nodes: std.ArrayList(layout.Node) = .empty;
        defer nodes.deinit(allocator);
        session.presentationNodes(1920, 1080, &nodes) catch return;
        for (nodes.items) |node| {
            const is_it = if (is_option)
                node.part == .option and std.mem.eql(u8, node.text, "Seven")
            else if (std.mem.eql(u8, self.widget, "Tabs"))
                node.part == .tab and std.mem.eql(u8, node.text, "Nine")
            else
                node.part == .none and std.mem.eql(u8, node.name, self.widget);
            if (!is_it) continue;
            self.found = true;
            session.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .phase = .press, .frames = 2, .x = node.rect.x + node.rect.w * self.share, .y = node.rect.y + node.rect.h / 2 }) catch {};
            return;
        }
        std.debug.print("{s}: no such node\n", .{if (is_option) "Seven" else self.widget});
        self.found = false;
    }
};

const Went = struct { in_sync: bool, changed: bool, found: bool };

fn play(model: sim_harness.Model, widget: []const u8, share: f32) !Went {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "match" });
    defer allocator.free(root);
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "Match", .{ .git = false });
        defer project.deinit();
        try project.writeFile("ui/panel.json", panel_json);
        for (stories) |file| try project.writeFile(file[0], file[1]);
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Counts", .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"power\",\"number\":1}]}}" });
        _ = try session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"Health\":{\"max\":100,\"current\":50},\"Spinner\":{\"enabled\":true}}" });
        _ = try session.ops().spawn(.{ .name = "Fan", .components_json = "{\"Transform\":{},\"Spinner\":{\"enabled\":false}}" });
        _ = try session.ops().spawn(.{ .name = "Sign", .components_json = "{\"Label\":{\"text\":\"ours\"}}" });
        try session.ops().saveScene("scenes/main.json");
    }
    var hand = Hand{ .widget = widget, .share = share };
    var report = try sim_harness.run(allocator, std.testing.io, root, .{
        .model = model,
        .ticks = 300,
        .input_rate = 0.2,
        .seed = 7,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .watch = .{ .ctx = &hand, .call = Hand.watch },
    });
    defer report.deinit(allocator);
    try std.testing.expect(report.refusal == null);
    return .{ .in_sync = report.in_sync, .changed = hand.changed, .found = hand.found };
}

/// The widget, how far along it the press is, and whether it can land under state sync too.
const Way = struct { []const u8, f32, bool };
const ways = [_]Way{
    .{ "Power", 0.8, true },
    .{ "Life", 0.8, false },
    .{ "Pick", 0.5, true },
    .{ "Tabs", 0.5, true },
    .{ "SetField", 0.5, false },
    .{ "Disable", 0.5, false },
    .{ "Enable", 0.5, false },
    .{ "Destroy", 0.5, false },
    .{ "ShowText", 0.5, true },
    .{ "SetVariable", 0.5, true },
    // The host starts a match's stories, and a client's own goes in the tick it came.
    .{ "PlayFilm", 0.5, false },
    .{ "StartTalk", 0.5, false },
    .{ "StartQuest", 0.5, false },
};

test "net.screens: the same presses change this machine's game under state sync, so they land" {
    var wrong: usize = 0;
    for (ways) |way| {
        // What a machine that is not the host has no part for has nothing to change.
        if (!way[2]) continue;
        const went = try play(.state_sync, way[0], way[1]);
        if (went.changed and went.found) continue;
        std.debug.print("state_sync {s}: {any}\n", .{ way[0], went });
        wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "net.screens: in lockstep and rollback no widget and no row changes the game" {
    var wrong: usize = 0;
    for ([_]sim_harness.Model{ .lockstep, .rollback }) |model| for (ways) |way| {
        const went = try play(model, way[0], way[1]);
        if (!went.changed and went.found and went.in_sync) continue;
        std.debug.print("{t} {s}: {any}\n", .{ model, way[0], went });
        wrong += 1;
    };
    try std.testing.expectEqual(0, wrong);
}

test "net.screens: when the match is over a widget changes the game again" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Game","components":{"Variables":{"vars":[{"name":"ready","kind":"flag"}]}}}]}
        },
        .{ .path = "ui/panel.json", .text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Panel","components":{"Screen":{"pauses_world":false}}},
        \\{"id":1,"name":"Ready","parent":0,"components":{"Toggle":{"label":"Ready","bind":"ready"}}}]}
        },
    });
    defer kit.deinit();
    try kit.show("panel");
    try kit.step(2);
    kit.session.screen_state.is_shared = true;
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 2);
    try std.testing.expect(!readyOf(kit.session));
    kit.session.useLocalInput();
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 2);
    try std.testing.expect(readyOf(kit.session));
}

test "net.screens: what a menu's rows do as it closes stays out of a match as well" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Game","components":{"Variables":{"vars":[{"name":"ready","kind":"flag"}]}}}]}
        },
        .{ .path = "ui/panel.json", .text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Panel","components":{"Screen":{"pauses_world":false,
        \\"reactions":[{"on":"custom","event":"screen_hidden","do":"set_variable","target":"ready","value":"true"}]}}}]}
        },
    });
    defer kit.deinit();
    try kit.show("panel");
    try kit.step(2);
    kit.session.screen_state.is_shared = true;
    try kit.session.ops().hideScreen(.{ .name = "panel" });
    try std.testing.expect(!readyOf(kit.session));
    kit.session.useLocalInput();
    try kit.show("panel");
    try kit.step(2);
    try kit.session.ops().hideScreen(.{ .name = "panel" });
    try std.testing.expect(readyOf(kit.session));
}

const shop_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Shop","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"pointer"}}},
    \\{"id":1,"name":"Buy","parent":0,"components":{"Button":{"label":"Buy","anchor":"top_left","pivot":"top_left","offset":[100,20],"size":[300,60]}}}]}
;
const buyer_lua =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  zigame.net.on_action("buy", function(action)
    \\    local purse = zigame.world.find("Purse" .. self.slot)
    \\    purse:set("Health", { current = purse:get("Health").current - action.data.price })
    \\  end)
    \\  zigame.on("ui_click", function(event)
    \\    if event.widget == "Buy" then zigame.net.act("buy", nil, { price = 10 }) end
    \\  end)
    \\end
;

/// Player 2 presses "Buy" on a client, and later the host's own player does.
const Buyers = struct {
    hands: [2]Hand = @splat(.{ .widget = "Buy" }),
    /// What each of the two machines shows in both purses.
    purses: [2][2]f32 = @splat(@splat(0)),
    /// What the client's own purse showed in the tick its action began.
    at_once: ?f32 = null,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Buyers = @ptrCast(@alignCast(ctx));
        if (slot != 1 and slot != 2) return;
        const machine = slot - 1;
        const hand = &self.hands[machine];
        session.ui_width = 1920;
        session.ui_height = 1080;
        if (tick >= 30 and !hand.is_up) {
            hand.is_up = true;
            session.ops().showScreen(.{ .name = "shop" }) catch |err| std.debug.print("not shown: {s}\n", .{@errorName(err)});
        }
        const when: u64 = if (slot == 2) 60 else 150;
        if (tick >= when and !hand.has_pressed) {
            hand.has_pressed = true;
            hand.press(session, false);
        }
        _ = session.captureInputFrame(1);
        for (&self.purses[machine], [_][]const u8{ "Purse1", "Purse2" }) |*purse, name| {
            var iter = session.world.entityIterator();
            while (iter.next()) |entity| {
                if (!std.mem.eql(u8, session.world.getName(entity) orelse continue, name)) continue;
                if (session.world.getComponent(entity, components.Health)) |health| purse.* = health.current;
            }
        }
        if (slot == 2 and self.at_once == null and session.actions.stats.started != 0) self.at_once = self.purses[machine][1];
    }
};

test "net.screens: where the host decides, a script that hears a button starts an action, and it is done once for its player" {
    const purse = "{\"Transform\":{},\"Health\":{\"current\":100,\"max\":100},\"Replicated\":{\"fields\":\"Health.current\"}}";
    var project = try test_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = &.{ .{ .name = "Purse1", .json = purse }, .{ .name = "Purse2", .json = purse } },
        .files = &.{ .{ "scripts/player.lua", buyer_lua }, .{ "ui/shop.json", shop_json } },
    });
    defer project.deinit();
    var buyers = Buyers{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .ticks = 300,
        .seed = 7,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .watch = .{ .ctx = &buyers, .call = Buyers.watch },
    });
    defer report.deinit(allocator);
    try std.testing.expect(report.refusal == null);
    try std.testing.expect(buyers.hands[0].found and buyers.hands[1].found);
    // Paid on the client's own screen in the tick it began, once, and by nobody else's press.
    try std.testing.expectEqual(@as(?f32, 90), buyers.at_once);
    for (buyers.purses) |shown| try std.testing.expectEqual([2]f32{ 90, 90 }, shown);
}

fn readyOf(session: *Session) bool {
    return components.variables_mod.tableConst(&session.world).?.get("ready").?.flag;
}
