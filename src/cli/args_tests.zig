const std = @import("std");
const args = @import("args.zig");
const api = @import("../ops/api.zig");
const agent_api = @import("../agent/api.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn parse(list: []const []const u8) args.ParseError!args.Invocation {
    return args.parse(list);
}

test "prefab has CLI list, make, instantiate, apply and revert commands" {
    const list = try parse(&.{ "prefab", "demo", "ls", "--json" });
    try expectEqual(args.Command.prefab, list.command);
    try expectEqual(args.PrefabAction.ls, list.prefab_action.?);
    try expectEqualStrings("demo", list.dir.?);
    try expect(list.json);
    const make = try parse(&.{ "prefab", "demo", "make", "7", "--out", "prefabs/hero.json" });
    try expectEqual(args.PrefabAction.make, make.prefab_action.?);
    try expectEqualStrings("7", make.rest()[0]);
    try expectEqualStrings("prefabs/hero.json", make.out.?);
    const place = try parse(&.{ "prefab", "demo", "instantiate", "prefabs/hero.json", "--at", "1,0,-2", "--parent", "3", "--name", "Rival" });
    try expectEqual(args.PrefabAction.instantiate, place.prefab_action.?);
    try expectEqualStrings("prefabs/hero.json", place.rest()[0]);
    try expectEqual([3]f32{ 1, 0, -2 }, place.at_position.?);
    try expectEqual(@as(?u32, 3), place.parent);
    try expectEqualStrings("Rival", place.name.?);
    try expect(!place.standing);
    try expect((try parse(&.{ "prefab", "demo", "instantiate", "prefabs/hero.json", "--at", "1,0,-2", "--standing" })).standing);
    const revert = try parse(&.{ "prefab", "demo", "revert", "9", "--component", "MeshRenderer", "--field", "material" });
    try expectEqual(args.PrefabAction.revert, revert.prefab_action.?);
    try expectEqualStrings("MeshRenderer", revert.component.?);
    try expectEqualStrings("material", revert.field.?);
    _ = try parse(&.{ "prefab", "demo", "apply", "9" });
    try expectError(error.MissingArgument, parse(&.{ "prefab", "demo", "apply" }));
    try expectError(error.TooManyArguments, parse(&.{ "prefab", "demo", "ls", "extra" }));
    try expectError(error.UnknownPrefabAction, parse(&.{ "prefab", "demo", "unpack", "9" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "prefab", "demo", "instantiate", "prefabs/a.json", "--parent", "x" }));
}

test "zigame add takes a URL alone (the current project) or a directory and a URL, and --rev" {
    const bare = try parse(&.{ "add", "https://example.com/kit.git#v1" });
    try expectEqual(args.Command.add, bare.command);
    try expect(bare.dir == null);
    try expectEqualStrings("https://example.com/kit.git#v1", bare.rest()[0]);
    const placed = try parse(&.{ "add", "game", "zigame:coins", "--rev", "main", "--json" });
    try expectEqualStrings("game", placed.dir.?);
    try expectEqualStrings("zigame:coins", placed.rest()[0]);
    try expectEqualStrings("main", placed.rev.?);
    try expect(placed.json);
    try expectError(error.MissingArgument, parse(&.{"add"}));
    try expectError(error.TooManyArguments, parse(&.{ "add", "game", "url", "extra" }));
    // A revision git would read as an option never gets that far.
    try expectError(error.InvalidOptionValue, parse(&.{ "add", "url", "--rev", "--upload-pack=x" }));
}

test "zigame packages lists, adds, updates and removes, with or without a directory" {
    const listed = try parse(&.{ "packages", "ls" });
    try expectEqual(args.Command.packages, listed.command);
    try expectEqual(args.PackagesAction.ls, listed.packages_action.?);
    try expect(listed.dir == null);
    const updated = try parse(&.{ "packages", "game", "update", "kit", "--rev", "3f2a9c1" });
    try expectEqualStrings("game", updated.dir.?);
    try expectEqual(args.PackagesAction.update, updated.packages_action.?);
    try expectEqualStrings("kit", updated.rest()[0]);
    try expectEqualStrings("3f2a9c1", updated.rev.?);
    const removed = try parse(&.{ "packages", ".", "rm", "kit", "--force" });
    try expect(removed.force);
    _ = try parse(&.{ "packages", ".", "add", "zigame:pickups" });
    try expectError(error.MissingArgument, parse(&.{ "packages", ".", "rm" }));
    try expectError(error.TooManyArguments, parse(&.{ "packages", ".", "ls", "kit" }));
    try expectError(error.UnknownPackagesAction, parse(&.{ "packages", ".", "fetch", "kit" }));
}

test "zigame tool lists the project's tools or runs one with its JSON" {
    const listed = try parse(&.{ "tool", "game", "ls", "--json" });
    try expectEqual(args.Command.tool, listed.command);
    try expectEqualStrings("game", listed.dir.?);
    try expectEqualStrings("ls", listed.rest()[0]);
    const run = try parse(&.{ "tool", "game", "spawn_wave", "{\"count\":3}" });
    try expectEqualStrings("spawn_wave", run.rest()[0]);
    try expectEqualStrings("{\"count\":3}", run.rest()[1]);
    try expectError(error.MissingArgument, parse(&.{ "tool", "game" }));
    try expectError(error.TooManyArguments, parse(&.{ "tool", "game", "a", "{}", "b" }));
}

test "project metadata has CLI read and partial write commands" {
    const read = try parse(&.{ "metadata", "demo", "ls" });
    try expectEqualStrings("demo", read.dir.?);
    const patch = "{\"version\":\"1.2\",\"author\":\"Studio\"}";
    const write = try parse(&.{ "metadata", "demo", "set", patch });
    try expectEqualStrings(patch, write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "metadata", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "metadata", "demo", "ls", "extra" }));
}

test "snap settings have CLI read and partial write commands" {
    const read = try parse(&.{ "snap", "demo", "ls" });
    try expectEqual(args.Command.snap, read.command);
    try expectEqual(args.SnapAction.ls, read.snap_action.?);
    try expectEqualStrings("demo", read.dir.?);
    const patch = "{\"grid\":0.25,\"angle_degrees\":null}";
    const write = try parse(&.{ "snap", "demo", "set", patch });
    try expectEqual(args.SnapAction.set, write.snap_action.?);
    try expectEqualStrings(patch, write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "snap", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "snap", "demo", "ls", "extra" }));
    try expectError(error.UnknownSnapAction, parse(&.{ "snap", "demo", "rm" }));
    // `snapshot` is still its own command, not a prefix of this one.
    try expectEqual(args.Command.snapshot, (try parse(&.{ "snapshot", "demo", "ls" })).command);
}

test "project rendering settings have CLI read and partial write commands" {
    const read = try parse(&.{ "rendering", "demo", "ls" });
    try expectEqualStrings("demo", read.dir.?);
    const patch = "{\"post_process\":{\"exposure\":1.5}}";
    const write = try parse(&.{ "rendering", "demo", "set", patch });
    try expectEqualStrings(patch, write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "rendering", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "rendering", "demo", "ls", "extra" }));
}

test "the frame budget has CLI read and partial write commands" {
    const read = try parse(&.{ "perf", "demo", "ls" });
    try expectEqual(args.Command.perf, read.command);
    try expectEqual(args.PerfAction.ls, read.perf_action.?);
    const patch = "{\"budget_ms\":33.3}";
    const write = try parse(&.{ "perf", "demo", "set", patch });
    try expectEqualStrings(patch, write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "perf", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "perf", "demo", "ls", "extra" }));
    try expectError(error.UnknownPerfAction, parse(&.{ "perf", "demo", "measure" }));
}

test "perf with a project alone asks why it is slow, with a run's own flags" {
    const plain = try parse(&.{ "perf", "demo" });
    try expectEqual(args.Command.perf, plain.command);
    try expectEqual(null, plain.perf_action);
    try expectEqualStrings("demo", plain.dir.?);
    const asked = try parse(&.{ "perf", "demo", "--frames", "120", "--replay", "replays/slow.replay", "--scene", "scenes/town.json", "--render", "1280x720", "--json" });
    try expectEqual(@as(?u32, 120), asked.frames);
    try expectEqualStrings("replays/slow.replay", asked.replay.?);
    try expectEqualStrings("scenes/town.json", asked.scene.?);
    try expectEqual(@as(?u32, 1280), asked.render_width);
    try expect(asked.json);
    try expectEqual(null, asked.frame);
    const opened = try parse(&.{ "perf", "demo", "--replay", "replays/slow.replay", "--frame", "5210" });
    try expectEqual(@as(?u64, 5210), opened.frame);
    try expectError(error.InvalidOptionValue, parse(&.{ "perf", "demo", "--frame", "last" }));
    try expect(!plain.memory);
    const memory = try parse(&.{ "perf", "demo", "--memory", "--frames", "900" });
    try expect(memory.memory);
    try expectEqual(@as(?u32, 900), memory.frames);
    try expectError(error.MissingArgument, parse(&.{"perf"}));
}

test "net simulate, host and join take the action first, then the project, and their flags" {
    const simulate = try parse(&.{ "net", "simulate", "demo", "--peers", "3", "--model", "rollback", "--latency", "150", "--jitter", "20", "--loss", "5", "--seconds", "600", "--seed", "7", "--json" });
    try expectEqual(args.Command.net, simulate.command);
    try expectEqual(args.NetAction.simulate, simulate.net_action.?);
    try expectEqualStrings("demo", simulate.dir.?);
    try expectEqual(@as(u8, 3), simulate.peers.?);
    try expectEqual(api.NetModel.rollback, simulate.net_model.?);
    try expectEqual(@as(u32, 150), simulate.latency_ms.?);
    try expectEqual(@as(u32, 20), simulate.jitter_ms.?);
    try expectEqual(@as(f32, 5), simulate.loss_percent.?);
    try expectEqual(@as(f64, 600), simulate.seconds.?);
    try expectEqual(@as(u64, 7), simulate.seed.?);
    try std.testing.expect(simulate.shots == null);
    const judged = try parse(&.{ "net", "simulate", "demo", "--shots", "12" });
    try expectEqual(@as(u32, 12), judged.shots.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "net", "simulate", "demo", "--shots", "33" }));
    try std.testing.expect(simulate.json);
    try std.testing.expect(!simulate.audible());

    const host = try parse(&.{ "net", "host", "demo", "--port", "5000", "--players", "2", "--delay", "3" });
    try expectEqual(args.NetAction.host, host.net_action.?);
    try expectEqual(@as(u16, 5000), host.port.?);
    try expectEqual(@as(u8, 2), host.players.?);
    try expectEqual(@as(u32, 3), host.delay.?);
    try std.testing.expect(host.audible());
    try expectEqual(@as(?u16, null), host.ws_port);
    // A host that also takes browser (WebSocket) joiners; 0 is any free port.
    const with_ws = try parse(&.{ "net", "host", "demo", "--port", "0", "--ws-port", "0" });
    try expectEqual(@as(u16, 0), with_ws.ws_port.?);
    try expectEqual(@as(u16, 4243), (try parse(&.{ "net", "host", "demo", "--ws-port", "4243" })).ws_port.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "net", "host", "demo", "--ws-port", "70000" }));
    const headless = try parse(&.{ "net", "host", "demo", "--headless", "--seconds", "60" });
    try std.testing.expect(!headless.audible());

    const join = try parse(&.{ "net", "join", "demo", "127.0.0.1:5000", "--model", "lockstep" });
    try expectEqual(args.NetAction.join, join.net_action.?);
    try expectEqualStrings("127.0.0.1:5000", join.rest()[0]);
    // A WebSocket host is joined by its ws:// URL.
    try expectEqualStrings("ws://127.0.0.1:4243", (try parse(&.{ "net", "join", "demo", "ws://127.0.0.1:4243" })).rest()[0]);
    try expectEqual(api.NetModel.lockstep, join.net_model.?);

    try expectError(error.MissingArgument, parse(&.{ "net", "join", "demo" }));
    // An address without its port reaches nobody: refused before anything opens, and told how.
    try expectError(error.MissingPort, parse(&.{ "net", "join", "demo", "192.168.0.20" }));
    try expectError(error.MissingPort, parse(&.{ "net", "join", "demo", "localhost", "--headless" }));
    try std.testing.expect(std.mem.indexOf(u8, args.describeError(error.MissingPort), "`zigame net join . 192.168.0.20:4242`") != null);
    try expectError(error.TooManyArguments, parse(&.{ "net", "host", "demo", "extra" }));
    try expectError(error.UnknownNetAction, parse(&.{ "net", "relay", "demo" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "net", "simulate", "demo", "--peers", "1" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "net", "simulate", "demo", "--loss", "101" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "net", "simulate", "demo", "--model", "snapshot" }));
}

test "net told asks about every player or one, every thing or one, and is not heard" {
    const all = try parse(&.{ "net", "told", "demo" });
    try expectEqual(args.NetAction.told, all.net_action.?);
    try expectEqualStrings("demo", all.dir.?);
    try std.testing.expect(all.player == null and all.entity == null and all.max == null and !all.audible());
    const one = try parse(&.{ "net", "told", "demo", "--player", "2", "--entity", "14", "--max", "5", "--seconds", "3" });
    try expectEqual(@as(u8, 2), one.player.?);
    try expectEqual(@as(u32, 14), one.entity.?);
    try expectEqual(@as(u32, 5), one.max.?);
    try expectEqual(@as(f64, 3), one.seconds.?);
    try expectError(error.TooManyArguments, parse(&.{ "net", "told", "demo", "extra" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "net", "told", "demo", "--player", "17" }));
}

test "serve is net serve: a project, a port, an interface and a player cap, and nothing heard; a bot joins with a seed" {
    const serve = try parse(&.{ "serve", "demo", "--port", "0", "--bind", "127.0.0.1", "--max-players", "16", "--seconds", "1800" });
    try expectEqual(args.Command.net, serve.command);
    try expectEqual(args.NetAction.serve, serve.net_action.?);
    try expectEqualStrings("demo", serve.dir.?);
    try expectEqual(@as(u16, 0), serve.port.?);
    try expectEqualStrings("127.0.0.1", serve.bind.?);
    try expectEqual(@as(u8, 16), serve.max_players.?);
    try expectEqual(@as(f64, 1800), serve.seconds.?);
    try std.testing.expect(!serve.audible());
    const spelled = try parse(&.{ "net", "serve", "demo" });
    try expectEqual(args.NetAction.serve, spelled.net_action.?);
    try std.testing.expect(spelled.bind == null and spelled.max_players == null);
    try expectError(error.MissingArgument, parse(&.{"serve"}));
    try expectError(error.TooManyArguments, parse(&.{ "serve", "demo", "extra" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "serve", "demo", "--max-players", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "serve", "demo", "--max-players", "17" }));

    const bot = try parse(&.{ "net", "join", "demo", "127.0.0.1:4242", "--model", "state_sync", "--headless", "--bot", "--seed", "5" });
    try std.testing.expect(bot.bot and bot.headless);
    try expectEqual(@as(u64, 5), bot.seed.?);
    try expectEqualStrings("127.0.0.1:4242", bot.rest()[0]);
}

test "network reads and patches project.json's net like the other project settings" {
    const read = try parse(&.{ "network", "demo", "ls" });
    try expectEqual(args.Command.network, read.command);
    try expectEqual(args.NetworkAction.ls, read.network_action.?);
    try expectEqualStrings("demo", read.dir.?);
    const write = try parse(&.{ "network", "demo", "set", "{}" });
    try expectEqual(args.NetworkAction.set, write.network_action.?);
    try expectEqualStrings("{}", write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "network", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "network", "demo", "ls", "extra" }));
    try expectError(error.UnknownNetworkAction, parse(&.{ "network", "demo", "host" }));
}

test "the crowds have a CLI stats command and nothing else (spawning is live state)" {
    const read = try parse(&.{ "crowd", "demo", "stats" });
    try expectEqual(args.Command.crowd, read.command);
    try expectEqual(args.CrowdAction.stats, read.crowd_action.?);
    try expectEqualStrings("demo", read.dir.?);
    try expect(!read.json);
    const machine = try parse(&.{ "crowd", "demo", "stats", "--json" });
    try expect(machine.json);
    try expectError(error.MissingArgument, parse(&.{ "crowd", "demo" }));
    try expectError(error.TooManyArguments, parse(&.{ "crowd", "demo", "stats", "extra" }));
    try expectError(error.UnknownCrowdAction, parse(&.{ "crowd", "demo", "spawn" }));
}

test "net simulate and host take the state_sync model, the slots and the idle host" {
    const simulate = try parse(&.{ "net", "simulate", "demo", "--peers", "3", "--players", "4", "--host-idle", "--model", "state_sync", "--latency", "150" });
    try expectEqual(api.NetModel.state_sync, simulate.net_model.?);
    try expectEqual(@as(u8, 3), simulate.peers.?);
    try expectEqual(@as(u8, 4), simulate.players.?);
    try std.testing.expect(simulate.host_idle);
    try std.testing.expect(!(try parse(&.{ "net", "simulate", "demo" })).host_idle);
    const host = try parse(&.{ "net", "host", "demo", "--model", "state_sync", "--players", "2" });
    try expectEqual(api.NetModel.state_sync, host.net_model.?);
}

test "project audio settings have CLI read and partial bus-map write commands" {
    const read = try parse(&.{ "audio", "demo", "ls" });
    try expectEqualStrings("demo", read.dir.?);
    const patch = "{\"buses\":{\"ambience\":0.25}}";
    const write = try parse(&.{ "audio", "demo", "set", patch });
    try expectEqualStrings(patch, write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "audio", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "audio", "demo", "ls", "extra" }));
}

test "no arguments means an implicit editor on the current directory" {
    const invocation = try parse(&.{});
    try expectEqual(args.Command.editor, invocation.command);
    try expect(invocation.implicit);
    try expect(invocation.dir == null);
}

test "editor takes an optional directory" {
    const bare = try parse(&.{"editor"});
    try expect(!bare.implicit);
    try expect(bare.dir == null);
    try expect(!bare.demo);
    try expect(bare.say == null);
    const with_dir = try parse(&.{ "editor", "games/demo" });
    try expectEqualStrings("games/demo", with_dir.dir.?);
    try expectError(error.TooManyArguments, parse(&.{ "editor", "a", "b" }));
}

test "editor --demo is a flag and --say takes the turn text in both spellings" {
    const demo = try parse(&.{ "editor", "--demo", "games/demo" });
    try expect(demo.demo);
    try expectEqualStrings("games/demo", demo.dir.?);
    const say = try parse(&.{ "editor", "--say", "add a red ball" });
    try expectEqualStrings("add a red ball", say.say.?);
    try expect(say.dir == null);
    const both = try parse(&.{ "--say=make it blue", "--demo" });
    try expect(both.implicit);
    try expect(both.demo);
    try expectEqualStrings("make it blue", both.say.?);
    try expectError(error.MissingOptionValue, parse(&.{ "editor", "--say" }));
}

test "editor --max-turns raises a --say run's cap for that run, and refuses zero or a word" {
    // The baseline run (docs/GAME_QUALITY.md, shortfall 7): both unattended
    // turns ended at the 40-step cap, mid-work. The cap stays — a dogfooding
    // run spends money — and the person raises it for one run.
    const capped = try parse(&.{ "editor", "--say", "make a platformer" });
    try expect(capped.max_turns == null);
    try expectEqual(@as(?u32, args.say_max_turns), args.agentMaxTurns(capped));
    const raised = try parse(&.{ "editor", "--say", "make a platformer", "--max-turns", "200" });
    try expectEqual(@as(?u32, 200), raised.max_turns);
    try expectEqual(@as(?u32, 200), args.agentMaxTurns(raised));
    const spelled = try parse(&.{ "--max-turns=120", "--say=hi" });
    try expectEqual(@as(?u32, 120), args.agentMaxTurns(spelled));
    // A person chatting has no cap unless they ask for one.
    const chatting = try parse(&.{"editor"});
    try expect(args.agentMaxTurns(chatting) == null);
    const asked = try parse(&.{ "editor", "--max-turns", "30" });
    try expectEqual(@as(?u32, 30), args.agentMaxTurns(asked));
    try expectError(error.InvalidOptionValue, parse(&.{ "editor", "--max-turns", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "editor", "--max-turns", "lots" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "editor", "--max-turns", "-5" }));
    try expectError(error.MissingOptionValue, parse(&.{ "editor", "--max-turns" }));
}

test "new parses template and name options in both spellings" {
    const invocation = try parse(&.{ "new", "demo", "--template", "empty", "--name=My Game" });
    try expectEqual(args.Command.new, invocation.command);
    try expectEqualStrings("demo", invocation.dir.?);
    try expectEqual(args.Template.empty, invocation.template);
    try expectEqualStrings("My Game", invocation.name.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "new", "demo", "--template", "nope" }));
    try expectError(error.MissingArgument, parse(&.{"new"}));
}

test "new knows the platformer and top_down_2d templates too" {
    const platformer = try parse(&.{ "new", "demo", "--template", "platformer" });
    try expectEqual(args.Template.platformer, platformer.template);
    const top_down = try parse(&.{ "new", "demo", "--template", "top_down_2d" });
    try expectEqual(args.Template.top_down_2d, top_down.template);
}

test "new --example names one of the finished example games" {
    const forest = try parse(&.{ "new", "demo", "--example", "mushroom_forest" });
    try expectEqual(@as(?args.Example, .mushroom_forest), forest.example);
    const climb = try parse(&.{ "new", "demo", "--example=sky_climb" });
    try expectEqual(@as(?args.Example, .sky_climb), climb.example);
    const fight = try parse(&.{ "new", "demo", "--example", "afterimage" });
    try expectEqual(@as(?args.Example, .afterimage), fight.example);
    const siege = try parse(&.{ "new", "demo", "--example", "swarmfall" });
    try expectEqual(@as(?args.Example, .swarmfall), siege.example);
    const site = try parse(&.{ "new", "demo", "--example", "knockabout" });
    try expectEqual(@as(?args.Example, .knockabout), site.example);
    // A template is not an example, and without the flag there is none.
    try expectError(error.InvalidOptionValue, parse(&.{ "new", "demo", "--example", "platformer" }));
    try expectEqual(@as(?args.Example, null), (try parse(&.{ "new", "demo" })).example);
}

test "the CLI's examples are exactly the ones the binary carries" {
    const templates = @import("../project/templates.zig");
    const names = std.meta.fieldNames(args.Example);
    try expectEqual(templates.examples.len, names.len);
    for (templates.examples, names) |example, name| try expectEqualStrings(example.name, name);
}

test "run takes a directory, the --headless flag and --seconds" {
    const bare = try parse(&.{ "run", "demo" });
    try expectEqual(args.Command.run, bare.command);
    try expectEqualStrings("demo", bare.dir.?);
    try expect(!bare.headless);
    try expect(bare.seconds == null);
    try expectError(error.MissingArgument, parse(&.{"run"}));
    try expectError(error.TooManyArguments, parse(&.{ "run", "demo", "extra" }));
}

test "run --replay --watch plays the recording in the window, and a watched recording is heard" {
    const invocation = try args.parse(&.{ "run", "game", "--replay", "replays/bug.replay", "--watch" });
    try std.testing.expectEqual(args.Command.run, invocation.command);
    try std.testing.expectEqualStrings("replays/bug.replay", invocation.replay.?);
    try std.testing.expect(invocation.watch);
    try std.testing.expect(invocation.audible());
    // A replay re-run headless is still silent.
    const rerun = try args.parse(&.{ "run", "game", "--replay", "replays/bug.replay" });
    try std.testing.expect(!rerun.watch);
    try std.testing.expect(!rerun.audible());
}

test "run --headless is a flag, so --seconds after it still parses" {
    const both = try parse(&.{ "run", "demo", "--headless", "--seconds", "2" });
    try expect(both.headless);
    try expectEqualStrings("demo", both.dir.?);
    try expectEqual(@as(f64, 2), both.seconds.?);

    const fractional = try parse(&.{ "run", ".", "--seconds=0.5" });
    try expect(!fractional.headless);
    try expectEqual(@as(f64, 0.5), fractional.seconds.?);

    try expectError(error.InvalidOptionValue, parse(&.{ "run", ".", "--seconds", "soon" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "run", ".", "--seconds", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "run", ".", "--seconds", "-3" }));
    try expectError(error.MissingOptionValue, parse(&.{ "run", ".", "--seconds" }));
}

test "build takes a directory and optional --out and --name" {
    const bare = try parse(&.{ "build", "games/demo" });
    try expectEqual(args.Command.build, bare.command);
    try expectEqualStrings("games/demo", bare.dir.?);
    try expect(bare.out == null);
    try expect(bare.name == null);

    try expect(!bare.single_file);

    const full = try parse(&.{ "build", "games/demo", "--out", "ship", "--name=My Game" });
    try expectEqualStrings("ship", full.out.?);
    try expectEqualStrings("My Game", full.name.?);

    try expectError(error.MissingArgument, parse(&.{"build"}));
    try expectError(error.TooManyArguments, parse(&.{ "build", "games/demo", "extra" }));
}

test "build --single-file is a flag, so an option after it still parses" {
    const single = try parse(&.{ "build", "games/demo", "--single-file", "--name", "My Game" });
    try expect(single.single_file);
    try expectEqualStrings("games/demo", single.dir.?);
    try expectEqualStrings("My Game", single.name.?);
}

test "build --web is a flag and --wasm names the module; the help names both" {
    const page = try parse(&.{ "build", "games/demo", "--web", "--wasm", "zig-out/web/zigame.wasm", "--name", "My Game" });
    try expect(page.web);
    try expectEqualStrings("zig-out/web/zigame.wasm", page.wasm.?);
    try expectEqualStrings("games/demo", page.dir.?);
    try expectEqualStrings("My Game", page.name.?);
    const bare = try parse(&.{ "build", "games/demo" });
    try expect(!bare.web);
    try expect(bare.wasm == null);
    try expectError(error.MissingOptionValue, parse(&.{ "build", "games/demo", "--wasm" }));

    // Where the usage text can grow (it passed 64 KiB in round charlab-points).
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    try expect(std.mem.indexOf(u8, help.written(), "[--web [--wasm <path>]]") != null);
}

test "screenshot parses size and camera" {
    const invocation = try parse(&.{ "screenshot", ".", "--out", "shot.png", "--size", "640x360", "--camera", "editor" });
    try expectEqualStrings("shot.png", invocation.out.?);
    try expectEqual(@as(u32, 640), invocation.width.?);
    try expectEqual(@as(u32, 360), invocation.height.?);
    try expectEqual(std.meta.stringToEnum(@TypeOf(invocation.camera), "editor").?, invocation.camera);
    try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", "--size", "640" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", "--size", "0x10" }));
    // Anything that is not `game` or `editor` names a saved camera view; the
    // op says whether there is one (`screenshot --camera Tower`).
    const bookmarked = try parse(&.{ "screenshot", ".", "--camera", "Tower" });
    try expectEqualStrings("Tower", bookmarked.camera_bookmark.?);
    const by_slot = try parse(&.{ "screenshot", ".", "--camera", "3" });
    try expectEqualStrings("3", by_slot.camera_bookmark.?);
    try expect(invocation.camera_bookmark == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", "--camera", "" }));
}

test "a language goes with run, screen layout and strings, and is never empty" {
    try expectEqualStrings("de", (try parse(&.{ "run", ".", "--language", "de" })).language.?);
    try expectEqualStrings("long", (try parse(&.{ "screen", ".", "layout", "menu", "--language=long" })).language.?);
    try expectEqualStrings("pt-BR", (try parse(&.{ "strings", ".", "set", "play", "Jogar", "--language", "pt-BR" })).language.?);
    try expect((try parse(&.{ "strings", ".", "ls" })).language == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "strings", ".", "ls", "--language=" }));
}

test "screen check takes a screen or none, and as many windows as it is given" {
    const every = try parse(&.{ "screen", ".", "check" });
    try expectEqual(args.ScreenAction.check, every.screen_action.?);
    try expectEqual(@as(usize, 0), every.rest().len);
    try expectEqual(@as(u8, 0), every.size_count);
    const one = try parse(&.{ "screen", ".", "check", "shop", "--size", "800x600", "--size=1280x720", "--language", "de", "--json" });
    try expectEqualStrings("shop", one.rest()[0]);
    try expectEqual(@as(u8, 2), one.size_count);
    try expectEqual([2]u32{ 800, 600 }, one.sizes[0]);
    try expectEqual([2]u32{ 1280, 720 }, one.sizes[1]);
    try expect(one.json);
    var many: [3 + 17][]const u8 = @splat("--size=800x600");
    many[0..3].* = .{ "screen", ".", "check" };
    try expectEqual(@as(u8, 16), (try parse(many[0..19])).size_count);
    try expectError(error.InvalidOptionValue, parse(&many));
    try expectError(error.InvalidOptionValue, parse(&.{ "screen", ".", "check", "--size", "800x600,1280x720" }));
    try expectError(error.UnknownScreenAction, parse(&.{ "screen", ".", "lint" }));
}

test "play-look takes the project and a word for each moment, a size, a sheet and where the pictures go" {
    const plain = try parse(&.{ "play-look", ".", "90 up:hold", "25 jump" });
    try expectEqual(args.Command.play_look, plain.command);
    try expectEqualStrings(".", plain.dir.?);
    try expectEqual(@as(usize, 2), plain.rest().len);
    try expectEqualStrings("90 up:hold", plain.rest()[0]);
    try std.testing.expect(!plain.sheet and !plain.json);
    const all = try parse(&.{ "play-look", "game", "30", "--size", "320x180", "--sheet", "--out", "shots/run", "--json" });
    try std.testing.expect(all.sheet and all.json);
    try expectEqual(@as(u32, 320), all.width.?);
    try expectEqualStrings("shots/run", all.out.?);
    // A project with nothing to play is a mistake, not an empty run.
    try expectError(error.MissingArgument, parse(&.{ "play-look", "." }));
}

test "screenshot --debug names the debug-draw layers over the picture" {
    const plain = try parse(&.{ "screenshot", "." });
    // Not given: the op draws what the session has on (nothing, in a CLI).
    try expect(plain.debug_draw == null);
    const some = try parse(&.{ "screenshot", ".", "--debug", "colliders,triggers" });
    try expect(some.debug_draw.?.colliders and some.debug_draw.?.triggers);
    try expectEqual(@as(usize, 2), some.debug_draw.?.count());
    const every = try parse(&.{ "screenshot", ".", "--debug=all" });
    try expectEqual(@import("../debug_draw/toggles.zig").layer_count, every.debug_draw.?.count());
    const none = try parse(&.{ "screenshot", ".", "--debug", "none" });
    try expect(!none.debug_draw.?.any());
    // A word that is not a layer is refused, not ignored.
    try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", "--debug", "coliders" }));
}

test "screenshot --view names the view of what the picture costs" {
    const plain = try parse(&.{ "screenshot", "." });
    try expectEqual(.none, plain.debug_view);
    const lights = try parse(&.{ "screenshot", ".", "--view", "lights" });
    try expectEqual(.lights, lights.debug_view);
    try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", "--view", "wireframe" }));
}

test "screenshot --path-traced follows light's paths, as many as it says" {
    const plain = try parse(&.{ "screenshot", "." });
    try expect(plain.path_traced == null);
    const asked = try parse(&.{ "screenshot", ".", "--path-traced", "--size", "64x48" });
    try expectEqual(api.PathTraced.default_samples, asked.path_traced.?.samples);
    try expectEqual(@as(?u32, 64), asked.width);
    const many = try parse(&.{ "screenshot", ".", "--path-traced=1024" });
    try expectEqual(@as(u32, 1024), many.path_traced.?.samples);
    // As the options that have to have a value take it.
    const apart = try parse(&.{ "screenshot", ".", "--path-traced", "64", "--size", "80x48" });
    try expectEqual(@as(u32, 64), apart.path_traced.?.samples);
    try expectEqual(@as(?u32, 80), apart.width);
    // Before the folder, a number is the folder.
    const folder = try parse(&.{ "screenshot", "--path-traced", "64" });
    try expectEqualStrings("64", folder.dir.?);
    for ([_][]const u8{ "0", "16385", "-5", "lots" }) |wrong| {
        var buffer: [32]u8 = undefined;
        const joined = try std.fmt.bufPrint(&buffer, "--path-traced={s}", .{wrong});
        try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", joined }));
    }
    try expectError(error.InvalidOptionValue, parse(&.{ "screenshot", ".", "--path-traced", "0" }));
    // What a person reads then names it, and what it takes.
    const most = std.fmt.comptimePrint("--path-traced=1..{d}", .{api.PathTraced.most_samples});
    try expect(std.mem.indexOf(u8, args.describeError(error.InvalidOptionValue), most) != null);
}

test "camera bookmarks have CLI list, set and remove commands" {
    const read = try parse(&.{ "camera", "demo", "ls", "--json" });
    try expectEqual(args.Command.camera, read.command);
    try expectEqual(args.CameraAction.ls, read.camera_action.?);
    try expect(read.json);
    const request = "{\"slot\":2,\"position\":[0,10,20],\"look_at\":[0,0,0]}";
    const write = try parse(&.{ "camera", "demo", "set", request });
    try expectEqualStrings(request, write.rest()[0]);
    const remove = try parse(&.{ "camera", "demo", "rm", "Tower" });
    try expectEqual(args.CameraAction.rm, remove.camera_action.?);
    try expectEqualStrings("Tower", remove.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "camera", "demo", "rm" }));
    try expectError(error.TooManyArguments, parse(&.{ "camera", "demo", "ls", "extra" }));
    try expectError(error.UnknownCameraAction, parse(&.{ "camera", "demo", "go", "2" }));
}

test "tag colours have CLI list and set commands" {
    const read = try parse(&.{ "tags", "demo", "ls", "--json" });
    try expectEqual(args.Command.tags, read.command);
    try expectEqual(args.TagsAction.ls, read.tags_action.?);
    try expect(read.json);
    const write = try parse(&.{ "tags", "demo", "set", "enemy", "red" });
    try expectEqual(args.TagsAction.set, write.tags_action.?);
    try expectEqualStrings("enemy", write.rest()[0]);
    try expectEqualStrings("red", write.rest()[1]);
    try expectError(error.MissingArgument, parse(&.{ "tags", "demo", "set", "enemy" }));
    try expectError(error.TooManyArguments, parse(&.{ "tags", "demo", "ls", "extra" }));
    try expectError(error.UnknownTagsAction, parse(&.{ "tags", "demo", "paint", "enemy" }));
}

test "what the person always allows has CLI ls, rm and reset (D33)" {
    const read = try parse(&.{ "permissions", "demo", "ls", "--json" });
    try expectEqual(args.Command.permissions, read.command);
    try expectEqual(args.PermissionsAction.ls, read.permissions_action.?);
    try expect(read.json);
    const remove = try parse(&.{ "permissions", "demo", "rm", "run_lua" });
    try expectEqual(args.PermissionsAction.rm, remove.permissions_action.?);
    try expectEqualStrings("run_lua", remove.rest()[0]);
    const reset = try parse(&.{ "permissions", "demo", "reset" });
    try expectEqual(args.PermissionsAction.reset, reset.permissions_action.?);
    try expectError(error.MissingArgument, parse(&.{ "permissions", "demo", "rm" }));
    try expectError(error.TooManyArguments, parse(&.{ "permissions", "demo", "reset", "everything" }));
    try expectError(error.UnknownPermissionsAction, parse(&.{ "permissions", "demo", "grant", "destroy" }));
    // `--help` names the three and says where the list lives.
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    try expect(std.mem.indexOf(u8, help.written(), "zigame permissions <dir> ls [--json] | add <tool> | deny <tool> | rm <tool> [--all-projects] | reset | bypass on|off") != null);
}

test "eval takes a directory and one expression, and its help is the tool's" {
    const invocation = try parse(&.{ "eval", "demo", "Enemy.Transform.position.y" });
    try expectEqual(args.Command.eval, invocation.command);
    try expectEqualStrings("demo", invocation.dir.?);
    try expectEqualStrings("Enemy.Transform.position.y", invocation.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "eval", "demo" }));
    try expectError(error.TooManyArguments, parse(&.{ "eval", "demo", "Player", "extra" }));
}

test "sound takes a clip and the mixer options" {
    const invocation = try parse(&.{ "sound", "demo", "assets/coin.wav", "--volume", "0.5", "--pitch=1.5", "--bus", "ui", "--seconds", "1" });
    try expectEqual(args.Command.sound, invocation.command);
    try expectEqualStrings("demo", invocation.dir.?);
    try expectEqualStrings("assets/coin.wav", invocation.rest()[0]);
    try expectEqual(@as(f32, 0.5), invocation.volume.?);
    try expectEqual(@as(f32, 1.5), invocation.pitch.?);
    try expectEqualStrings("ui", invocation.bus.?);
    try expectEqual(@as(f64, 1), invocation.seconds.?);

    // Nothing named means the op's own defaults, not the CLI's copies of them.
    const bare = try parse(&.{ "sound", "demo", "assets/coin.wav" });
    try expect(bare.volume == null);
    try expect(bare.pitch == null);
    try expect(bare.bus == null);
    try expect(bare.seconds == null);

    try expectError(error.MissingArgument, parse(&.{ "sound", "demo" }));
    try expectError(error.TooManyArguments, parse(&.{ "sound", "demo", "a.wav", "b.wav" }));
    // Silence is a legal volume; a pitch of 0 is not a speed.
    try expectEqual(@as(f32, 0), (try parse(&.{ "sound", "demo", "a.wav", "--volume", "0" })).volume.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "sound", "demo", "a.wav", "--volume", "-1" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "sound", "demo", "a.wav", "--pitch", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "sound", "demo", "a.wav", "--pitch", "loud" }));
}

test "scene actions check their arity" {
    const ls = try parse(&.{ "scene", "demo", "ls" });
    try expectEqual(args.SceneAction.ls, ls.scene_action.?);
    try expectEqual(@as(usize, 0), ls.rest().len);

    const spawn = try parse(&.{ "scene", "demo", "spawn", "Ball", "{\"Transform\":{}}" });
    try expectEqual(args.SceneAction.spawn, spawn.scene_action.?);
    try expectEqualStrings("Ball", spawn.rest()[0]);
    try expectEqualStrings("{\"Transform\":{}}", spawn.rest()[1]);

    const set = try parse(&.{ "scene", "demo", "set", "3", "Transform", "{}" });
    try expectEqual(@as(usize, 3), set.rest().len);

    const rename = try parse(&.{ "scene", "demo", "rename", "3", "Ball" });
    try expectEqual(args.SceneAction.rename, rename.scene_action.?);
    try expectEqualStrings("3", rename.rest()[0]);
    try expectEqualStrings("Ball", rename.rest()[1]);
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "rename", "3" }));
    try expectError(error.TooManyArguments, parse(&.{ "scene", "demo", "rename", "3", "Ball", "extra" }));

    try expectError(error.MissingArgument, parse(&.{ "scene", "demo" }));
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "get" }));
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "set", "3", "Transform" }));
    try expectError(error.TooManyArguments, parse(&.{ "scene", "demo", "ls", "extra" }));
    try expectError(error.UnknownSceneAction, parse(&.{ "scene", "demo", "list" }));
}

test "scene ragdoll takes only flags: where, under what, and a name" {
    const doll = try parse(&.{ "scene", "demo", "ragdoll", "--at", "1,0,2", "--parent", "4", "--name", "Dummy" });
    try expectEqual(args.SceneAction.ragdoll, doll.scene_action.?);
    try expectEqual([3]f32{ 1, 0, 2 }, doll.at_position.?);
    try expectEqual(@as(u32, 4), doll.parent.?);
    try expectEqualStrings("Dummy", doll.name.?);
    try expectEqual(args.SceneAction.ragdoll, (try parse(&.{ "scene", "demo", "ragdoll" })).scene_action.?);
    try expectError(error.TooManyArguments, parse(&.{ "scene", "demo", "ragdoll", "extra" }));
}

test "scene break takes one entity, and scene pose an entity, a pose and the dials as flags" {
    const shatter = try parse(&.{ "scene", "demo", "break", "12" });
    try expectEqual(args.SceneAction.@"break", shatter.scene_action.?);
    try expectEqualStrings("12", shatter.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "break" }));
    try expectError(error.TooManyArguments, parse(&.{ "scene", "demo", "break", "12", "13" }));

    const pose = try parse(&.{ "scene", "demo", "pose", "4", "{\"ForearmLeft\":90}", "--strength", "0.5", "--balance", "2", "--limp" });
    try expectEqual(args.SceneAction.pose, pose.scene_action.?);
    try expectEqualStrings("{\"ForearmLeft\":90}", pose.rest()[1]);
    try expectEqual(@as(?f32, 0.5), pose.strength);
    try expectEqual(@as(?f32, 2), pose.balance);
    try expect(pose.limp and !pose.recover);
    const recover = try parse(&.{ "scene", "demo", "pose", "4", "--recover" });
    try expect(recover.recover and recover.strength == null);
    // A dial is 0 to 2.
    try expectError(error.InvalidOptionValue, parse(&.{ "scene", "demo", "pose", "4", "--strength", "3" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "scene", "demo", "pose", "4", "--balance", "-1" }));
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "pose" }));
}

test "scene reparent takes an optional --index for the sibling position" {
    const plain = try parse(&.{ "scene", "demo", "reparent", "5", "2" });
    try expectEqual(args.SceneAction.reparent, plain.scene_action.?);
    try expectEqual(@as(?u32, null), plain.index);
    const first = try parse(&.{ "scene", "demo", "reparent", "5", "2", "--index", "0" });
    try expectEqual(@as(?u32, 0), first.index);
    const rooted = try parse(&.{ "scene", "demo", "reparent", "5", "none", "--index=3", "--local" });
    try expectEqual(@as(?u32, 3), rooted.index);
    try expect(rooted.local);
    try expectError(error.InvalidOptionValue, parse(&.{ "scene", "demo", "reparent", "5", "2", "--index", "-1" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "scene", "demo", "reparent", "5", "2", "--index", "top" }));
}

test "mcp and schema" {
    const mcp = try parse(&.{ "mcp", "demo", "--port", "5123" });
    try expectEqual(@as(u16, 5123), mcp.port.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "mcp", "demo", "--port", "70000" }));

    const schema = try parse(&.{ "schema", "demo", "Transform" });
    try expectEqualStrings("Transform", schema.rest()[0]);
    const whole = try parse(&.{ "schema", "demo" });
    try expectEqual(@as(usize, 0), whole.rest().len);
}

test "how-to takes a project and one question, and --detail" {
    const asked = try parse(&.{ "how-to", "demo", "make a door open", "--detail" });
    try expectEqual(args.Command.how_to, asked.command);
    try expectEqualStrings("make a door open", asked.rest()[0]);
    try expect(asked.detail);
    try expect(!(try parse(&.{ "how-to", "demo", "Door" })).detail);
    try expectError(error.MissingArgument, parse(&.{ "how-to", "demo" }));
}

test "checkpoint takes a project and one summary, and the picture that shows it" {
    const made = try parse(&.{ "checkpoint", "demo", "a door that opens", "--picture", ".zigame/screenshots/door.png", "--json" });
    try expectEqual(args.Command.checkpoint, made.command);
    try expectEqualStrings("demo", made.dir.?);
    try expectEqualStrings("a door that opens", made.rest()[0]);
    try expectEqualStrings(".zigame/screenshots/door.png", made.picture.?);
    try expect(made.json);
    try expect((try parse(&.{ "checkpoint", "demo", "a door" })).picture == null);
    try expectError(error.MissingArgument, parse(&.{ "checkpoint", "demo" }));
    try expectError(error.TooManyArguments, parse(&.{ "checkpoint", "demo", "a", "door" }));
}

test "capture as one video that says how far it is" {
    const made = try parse(&.{ "capture", "demo", "--replay", "replays/run.replay", "--out", "run.mp4", "--progress" });
    try expect(made.progress);
    try expectEqualStrings("run.mp4", made.out.?);
    try expect(!(try parse(&.{ "capture", "demo" })).progress);
}

test "undo takes exactly a project directory" {
    const undo = try parse(&.{ "undo", "demo" });
    try expectEqual(args.Command.undo, undo.command);
    try expectEqualStrings("demo", undo.dir.?);
    try expectError(error.MissingArgument, parse(&.{"undo"}));
    try expectError(error.TooManyArguments, parse(&.{ "undo", "demo", "HEAD~2" }));
}

test "help and version win anywhere; unknown things are errors" {
    try expectEqual(args.Command.help, (try parse(&.{ "check", "demo", "--help" })).command);
    try expectEqual(args.Command.help, (try parse(&.{"-h"})).command);
    try expectEqual(args.Command.version, (try parse(&.{"--version"})).command);
    try expectError(error.UnknownCommand, parse(&.{"frobnicate"}));
    try expectError(error.UnknownOption, parse(&.{ "check", "demo", "--loud", "yes" }));
    try expectError(error.MissingOptionValue, parse(&.{ "check", "demo", "--out" }));
}

test "usage lists every command with a description" {
    // The usage text grows with every subcommand (past 48 KiB once the
    // showcase phases' net, planet, blender, capture and fighter commands
    // landed together), so it is written where it can grow.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try args.usage(&out.writer);
    const text = out.written();
    inline for (.{ "zigame new", "zigame check", "zigame screenshot", "zigame sound", "zigame scene", "zigame mcp", "zigame schema", "zigame run", "zigame build", "zigame undo", "zigame update-check", "zigame screen", "zigame theme", "zigame strings", "zigame signing" }) |needle| {
        try expect(std.mem.indexOf(u8, text, needle) != null);
    }
    // The `check` and `sound` lines reuse their MCP tools' descriptions.
    try expect(std.mem.indexOf(u8, text, args.toolDescription("check")) != null);
    try expect(std.mem.indexOf(u8, text, args.toolDescription("play_sound")) != null);
}

test "signing takes no directory: ls, set with one JSON object, or test" {
    // The setup is the person's, per machine: there is no project to name.
    const listed = try parse(&.{ "signing", "ls", "--json" });
    try expectEqual(args.Command.signing, listed.command);
    try expectEqual(args.SigningAction.ls, listed.signing_action.?);
    try expect(listed.json);
    try expect(listed.dir == null);
    const set = try parse(&.{ "signing", "set", "{\"windows\":{\"thumbprint\":\"00\"}}" });
    try expectEqual(args.SigningAction.set, set.signing_action.?);
    try expectEqualStrings("{\"windows\":{\"thumbprint\":\"00\"}}", set.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "signing", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "signing", "ls", "extra" }));
    // `test` signs a scratch program with the setup (2026-09-27).
    const tested = try parse(&.{ "signing", "test", "--json" });
    try expectEqual(args.SigningAction.@"test", tested.signing_action.?);
    try expect(tested.json);
    try expectError(error.TooManyArguments, parse(&.{ "signing", "test", "extra" }));
    // …and the publish workflow signs on GitHub with --sign.
    const signed = try parse(&.{ "publish-workflow", ".", "--sign" });
    try expectEqual(args.Command.publish_workflow, signed.command);
    try expect(signed.sign);
    try expect(!(try parse(&.{ "publish-workflow", "." })).sign);
    try expectError(error.UnknownSigningAction, parse(&.{ "signing", "rm" }));
    try expectError(error.MissingArgument, parse(&.{"signing"}));
}

test "build --mac-app, --targz and --installer are flags that stack" {
    const all = try parse(&.{ "build", "games/demo", "--mac-app", "--targz", "--installer", "--deb", "--name", "My Game" });
    try expect(all.mac_app);
    try expect(all.targz);
    try expect(all.installer);
    try expect(all.deb);
    try expectEqualStrings("My Game", all.name.?);
    const bare = try parse(&.{ "build", "games/demo" });
    try expect(!bare.mac_app and !bare.targz and !bare.installer and !bare.deb);
}

test "build --update takes a base URL, and --new-update-key is a flag" {
    const with_update = try parse(&.{ "build", "games/demo", "--update", "https://x.dev/mygame", "--name", "My Game" });
    try expectEqualStrings("https://x.dev/mygame", with_update.update_url.?);
    try expectEqualStrings("My Game", with_update.name.?);
    try expect(!with_update.new_update_key);

    const new_key = try parse(&.{ "build", "games/demo", "--new-update-key" });
    try expect(new_key.new_update_key);
    try expect(new_key.update_url == null);

    // The flag, not the option, so a name after it still parses.
    const both = try parse(&.{ "build", "games/demo", "--new-update-key", "--name", "My Game" });
    try expect(both.new_update_key);
    try expectEqualStrings("My Game", both.name.?);

    const bare = try parse(&.{ "build", "games/demo" });
    try expect(bare.update_url == null);
    try expect(!bare.new_update_key);
}

test "build --target names a packaging platform and nothing else" {
    const linux = try parse(&.{ "build", "games/demo", "--target", "linux-x86_64", "--targz" });
    try expectEqual(@import("../package/runtimes.zig").Target.linux_x86_64, linux.target.?);
    try expect(linux.targz);
    const mac = try parse(&.{ "build", "games/demo", "--target=macos-aarch64" });
    try expectEqual(@import("../package/runtimes.zig").Target.macos_aarch64, mac.target.?);
    try expect((try parse(&.{ "build", "games/demo" })).target == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "build", "games/demo", "--target", "linux-x64" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "build", "games/demo", "--target", "linux" }));
}

test "runtimes lists by default and fetches one target or all" {
    const bare = try parse(&.{"runtimes"});
    try expectEqual(args.Command.runtimes, bare.command);
    try expectEqual(args.RuntimesAction.ls, bare.runtimes_action.?);
    try expect(bare.dir == null);
    const listed = try parse(&.{ "runtimes", "ls", "--json" });
    try expectEqual(args.RuntimesAction.ls, listed.runtimes_action.?);
    try expect(listed.json);
    const fetched = try parse(&.{ "runtimes", "fetch", "linux-x86_64" });
    try expectEqual(args.RuntimesAction.fetch, fetched.runtimes_action.?);
    try expectEqualStrings("linux-x86_64", fetched.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "runtimes", "fetch" }));
    const pinned = try parse(&.{ "runtimes", "pin", "v0.1.0", "--out", "src/package/runtimes/0.1.0.json" });
    try expectEqual(args.RuntimesAction.pin, pinned.runtimes_action.?);
    try expectEqualStrings("v0.1.0", pinned.rest()[0]);
    try expectEqualStrings("src/package/runtimes/0.1.0.json", pinned.out.?);
    try expectError(error.MissingArgument, parse(&.{ "runtimes", "pin" }));
    try expectError(error.TooManyArguments, parse(&.{ "runtimes", "ls", "extra" }));
    try expectError(error.UnknownRuntimesAction, parse(&.{ "runtimes", "download" }));
}

test "runtimes bundle wraps this zigame in the downloads of its platform, into --out" {
    const bundled = try parse(&.{ "runtimes", "bundle", "--out", "dist/downloads" });
    try expectEqual(args.Command.runtimes, bundled.command);
    try expectEqual(args.RuntimesAction.bundle, bundled.runtimes_action.?);
    try expectEqualStrings("dist/downloads", bundled.out.?);
    const bare = try parse(&.{ "runtimes", "bundle" });
    try expect(bare.out == null and bare.signed == null);
    const again = try parse(&.{ "runtimes", "bundle", "--signed", "files/zigame", "--out", "files" });
    try expectEqualStrings("files/zigame", again.signed.?);
    try expectError(error.TooManyArguments, parse(&.{ "runtimes", "bundle", "macos-aarch64" }));
}

test "a Finder launch's process serial number is not an argument: the bare app opens" {
    // macOS still hands `-psn_0_<n>` to an app the first time it opens after
    // Gatekeeper's question; a refused argument would close the editor (or a
    // packaged game) at once, before its window.
    const launched = try parse(&.{"-psn_0_4567"});
    try expectEqual(args.Command.editor, launched.command);
    try expect(launched.implicit);
    try expectEqual(@as(usize, 0), launched.positional_count);
}

test "every command the help names is one the parser knows" {
    // A name with a hyphen is mapped by hand (`commandFromName`): one left out
    // stands in the help and answers "unknown command".
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    var lines = std.mem.splitScalar(u8, help.written(), '\n');
    var named: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  zigame ")) continue;
        var words = std.mem.tokenizeAny(u8, line["  zigame ".len..], " |");
        const name = words.next() orelse continue;
        if (name[0] == '[' or name[0] == '<' or name[0] == '-') continue;
        named += 1;
        _ = parse(&.{name}) catch |err| if (err == error.UnknownCommand) {
            std.debug.print("the help names \"zigame {s}\", an unknown command\n", .{name});
            return err;
        };
    }
    try expect(named > 50);
}

test "publish-workflow takes a directory, checked --targets and --force" {
    const bare = try parse(&.{ "publish-workflow", "games/demo" });
    try expectEqual(args.Command.publish_workflow, bare.command);
    try expectEqualStrings("games/demo", bare.dir.?);
    try expect(bare.targets == null and !bare.force);
    const picked = try parse(&.{ "publish-workflow", "games/demo", "--targets", "linux-x86_64,macos-aarch64", "--force", "--json" });
    try expectEqualStrings("linux-x86_64,macos-aarch64", picked.targets.?);
    try expect(picked.force and picked.json);
    try expectError(error.InvalidOptionValue, parse(&.{ "publish-workflow", "games/demo", "--targets", "linux-x86_64,beos" }));
    try expectError(error.MissingArgument, parse(&.{"publish-workflow"}));
    try expectError(error.UnknownCommand, parse(&.{ "publish_workflow", "games/demo" }));
}

test "agent-files takes exactly a directory, and the help names it with its tool's words" {
    // The door `zigame check`'s stale-guide warning names
    // (docs/PROJECT_FORMAT.md -> "The agent guide").
    const invocation = try parse(&.{ "agent-files", "games/demo" });
    try expectEqualStrings("agent_files", @tagName(invocation.command));
    try expectEqualStrings("games/demo", invocation.dir.?);
    try expect((try parse(&.{ "agent-files", "games/demo", "--json" })).json);
    try expectError(error.MissingArgument, parse(&.{"agent-files"}));
    try expectError(error.TooManyArguments, parse(&.{ "agent-files", "games/demo", "extra" }));
    try expectError(error.UnknownCommand, parse(&.{ "agent_files", "games/demo" }));

    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    const line = std.mem.indexOf(u8, help.written(), "zigame agent-files <dir> [--json]") orelse return error.HelpLineMissing;
    try expect(std.mem.indexOf(u8, help.written()[line..], "Regenerate the project's agent guide") != null);
}

test "update-check takes exactly a directory" {
    const invocation = try parse(&.{ "update-check", "dist/My Game" });
    try expectEqual(args.Command.update_check, invocation.command);
    try expectEqualStrings("dist/My Game", invocation.dir.?);
    try expectError(error.MissingArgument, parse(&.{"update-check"}));
    try expectError(error.TooManyArguments, parse(&.{ "update-check", "dist/My Game", "extra" }));
}

test "editor --agent takes one of the providers the editor offers, and the help calls none untested" {
    for (std.enums.values(agent_api.Provider)) |provider| {
        const name = @tagName(provider);
        const chosen = try parse(&.{ "editor", "games/demo", "--agent", name });
        try expectEqualStrings(name, chosen.agent.?);
        const model = try parse(&.{ "agent-model", "games/demo", "--agent", name });
        try expectEqualStrings(name, model.agent.?);
    }
    const none = try parse(&.{ "editor", "games/demo" });
    try expect(none.agent == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "editor", "games/demo", "--agent", "cursor" }));
    // The help offers them all alike.
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    try expectEqual(@as(usize, 2), std.mem.count(u8, help.written(), "[--agent " ++ comptime agent_api.offeredNames("", "|") ++ "]"));
    try expect(std.mem.indexOf(u8, help.written(), "untested") == null);
}

// ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────────────

test "history takes an optional directory and a limit" {
    const here = try parse(&.{"history"});
    try expectEqual(args.Command.history, here.command);
    try expect(here.dir == null);
    try expect(!here.json);

    const named = try parse(&.{ "history", "games/demo", "--json", "--limit", "5" });
    try expectEqualStrings("games/demo", named.dir.?);
    try expect(named.json);
    try expectEqual(@as(usize, 5), named.limit.?);

    try expectError(error.TooManyArguments, parse(&.{ "history", "a", "b" }));
}

test "start-history takes an optional directory" {
    const here = try parse(&.{"start-history"});
    try expectEqual(args.Command.start_history, here.command);
    try expect(here.dir == null);
    const named = try parse(&.{ "start-history", "games/demo", "--json" });
    try expectEqualStrings("games/demo", named.dir.?);
    try expect(named.json);
    try expectError(error.TooManyArguments, parse(&.{ "start-history", "a", "b" }));
    try expectError(error.UnknownCommand, parse(&.{"start_history"}));
}

test "zigame trail takes a project and reads the edit trail after --since, as text or --json" {
    const plain = try parse(&.{ "trail", "games/demo" });
    try expectEqual(args.Command.trail, plain.command);
    try expectEqualStrings("games/demo", plain.dir.?);
    try expect(plain.since == null);

    const paged = try parse(&.{ "trail", "games/demo", "--since", "12", "--json" });
    try expectEqual(@as(u64, 12), paged.since.?);
    try expect(paged.json);

    try expectError(error.MissingArgument, parse(&.{"trail"}));
    try expectError(error.TooManyArguments, parse(&.{ "trail", "a", "b" }));
}

test "rollback leaves both choices unset, which is what makes the runner refuse" {
    const bare = try parse(&.{ "rollback", "games/demo", "ffa9c72" });
    try expectEqual(args.Command.rollback, bare.command);
    try expectEqualStrings("games/demo", bare.dir.?);
    try expectEqualStrings("ffa9c72", bare.rest()[0]);
    // Nothing is assumed: a plan that deletes a file has no answer here, so
    // `runRollback` prints it and exits `exit_usage` instead of guessing.
    try expect(bare.deleted_choice == null);
    try expect(bare.dirty_choice == null);
    try expect(!bare.latest);
}

test "the four rollback flags map onto the two choices" {
    const deleting = try parse(&.{ "rollback", "games/demo", "ffa9c72", "--delete", "--save-first" });
    try expectEqual(args.Command.rollback, deleting.command);
    try expectEqual(@as(?api.DeletedChoice, .delete), deleting.deleted_choice);
    try expectEqual(@as(?api.DirtyChoice, .save_first), deleting.dirty_choice);

    const keeping = try parse(&.{ "rollback", "games/demo", "ffa9c72", "--keep-aside", "--discard" });
    try expectEqual(@as(?api.DeletedChoice, .keep_aside), keeping.deleted_choice);
    try expectEqual(@as(?api.DirtyChoice, .discard), keeping.dirty_choice);
}

test "rollback needs an id or --latest, never both" {
    try expectError(error.MissingArgument, parse(&.{ "rollback", "games/demo" }));
    const latest = try parse(&.{ "rollback", "games/demo", "--latest", "--delete" });
    try expect(latest.latest);
    try expectEqual(@as(usize, 0), latest.rest().len);
    try expectError(error.TooManyArguments, parse(&.{ "rollback", "games/demo", "ffa9c72", "--latest" }));
    try expectError(error.MissingArgument, parse(&.{"rollback"}));
}

test "bare version prints the engine version and version with arguments is the history command" {
    const engine = try parse(&.{"version"});
    try expectEqual(args.Command.version, engine.command);

    const listed = try parse(&.{ "version", "list" });
    try expectEqual(args.Command.version_history, listed.command);
    try expectEqual(args.VersionAction.list, listed.version_action.?);
    try expect(listed.dir == null);

    const saved = try parse(&.{ "version", "games/demo", "save", "Before the boss fight", "--at", "ffa9c72" });
    try expectEqual(args.VersionAction.save, saved.version_action.?);
    try expectEqualStrings("games/demo", saved.dir.?);
    try expectEqualStrings("Before the boss fight", saved.rest()[0]);
    try expectEqualStrings("ffa9c72", saved.at.?);

    try expectError(error.UnknownVersionAction, parse(&.{ "version", "games/demo", "publish" }));
    try expectError(error.MissingArgument, parse(&.{ "version", "games/demo", "save" }));
}

test "fork actions take their arguments, with or without a directory" {
    const made = try parse(&.{ "fork", "new", "Boss fight", "--from", "ffa9c72" });
    try expectEqual(args.Command.fork, made.command);
    try expectEqual(args.ForkAction.new, made.fork_action.?);
    try expect(made.dir == null);
    try expectEqualStrings("Boss fight", made.rest()[0]);
    try expectEqualStrings("ffa9c72", made.from.?);

    const listed = try parse(&.{ "fork", "games/demo", "list", "--json" });
    try expectEqual(args.ForkAction.list, listed.fork_action.?);
    try expectEqualStrings("games/demo", listed.dir.?);
    try expect(listed.json);

    const switched = try parse(&.{ "fork", "games/demo", "switch", "boss-fight", "--keep-aside", "--discard" });
    try expectEqual(args.ForkAction.@"switch", switched.fork_action.?);
    try expectEqualStrings("boss-fight", switched.rest()[0]);
    try expectEqual(@as(?api.DeletedChoice, .keep_aside), switched.deleted_choice);

    const compared = try parse(&.{ "fork", "games/demo", "compare", "HEAD~3", "HEAD" });
    try expectEqual(args.ForkAction.compare, compared.fork_action.?);
    try expectEqualStrings("HEAD~3", compared.rest()[0]);
    try expectEqualStrings("HEAD", compared.rest()[1]);

    try expectError(error.MissingArgument, parse(&.{ "fork", "compare", "HEAD" }));
    try expectError(error.UnknownForkAction, parse(&.{ "fork", "games/demo", "merge" }));
    try expectError(error.MissingArgument, parse(&.{"fork"}));
}

test "aside lists, restores and deletes" {
    try expectError(error.MissingArgument, parse(&.{"aside"}));

    const here = try parse(&.{ "aside", "list" });
    try expectEqual(args.Command.aside, here.command);
    try expectEqual(args.AsideAction.list, here.aside_action.?);
    try expect(here.dir == null);
    try expect((try parse(&.{ "aside", "list", "--json" })).json);

    const restored = try parse(&.{ "aside", "games/demo", "restore", "ffa9c72" });
    try expectEqual(args.AsideAction.restore, restored.aside_action.?);
    try expectEqualStrings("games/demo", restored.dir.?);
    try expectEqualStrings("ffa9c72", restored.rest()[0]);

    const deleted = try parse(&.{ "aside", "games/demo", "delete", "ffa9c72" });
    try expectEqual(args.AsideAction.delete, deleted.aside_action.?);
    try expectEqualStrings("ffa9c72", deleted.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "aside", "games/demo", "delete" }));
    try expectError(error.TooManyArguments, parse(&.{ "aside", "games/demo", "delete", "ffa9c72", "e1b2c3d" }));

    try expectError(error.UnknownAsideAction, parse(&.{ "aside", "games/demo", "burn" }));
}

test "ui dump, lint and shots take the action first, then the project" {
    const dumped = try parse(&.{ "ui", "dump", "games/demo" });
    try expectEqual(args.Command.ui, dumped.command);
    try expectEqual(args.UiAction.dump, dumped.ui_action.?);
    try expectEqualStrings("games/demo", dumped.dir.?);
    // Nothing said: the runner picks the whole shell at scale 1, and `shots`
    // picks every pane at every scale.
    try expect(dumped.pane == null);
    try expect(dumped.scale == null);
    try expectEqual(args.UiFormat.tree, dumped.format);

    const linted = try parse(&.{ "ui", "lint", ".", "--pane", "drawer", "--scale", "1.75", "--json" });
    try expectEqual(args.UiAction.lint, linted.ui_action.?);
    try expectEqual(args.UiPane.drawer, linted.pane.?);
    try expectEqual(@as(f32, 1.75), linted.scale.?);
    try expect(linted.json);

    const shot = try parse(&.{ "ui", "shots", ".", "--pane", "chat", "--out", "tests/ui" });
    try expectEqual(args.UiAction.shots, shot.ui_action.?);
    try expectEqualStrings("tests/ui", shot.out.?);

    // `--baseline <file>`: findings the file already knows about are not
    // failures, so the editor's own layout can be gated while the design
    // system's findings are still on the list.
    const ratcheted = try parse(&.{ "ui", "lint", ".", "--baseline", "tests/ui/lint-baseline.json" });
    try expectEqualStrings("tests/ui/lint-baseline.json", ratcheted.baseline.?);
    try expect(dumped.baseline == null);

    try expectError(error.UnknownUiAction, parse(&.{ "ui", "measure", "." }));
    try expectError(error.MissingArgument, parse(&.{ "ui", "dump" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "ui", "dump", ".", "--pane", "sidebar" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "ui", "dump", ".", "--scale", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "ui", "dump", ".", "--format", "yaml" }));

    // Phase 16: the person's interface size on top of the display, and the
    // editor's palette.
    try expect(dumped.ui_scale == null);
    try expectEqual(args.UiTheme.standard, dumped.ui_theme);
    const sized = try parse(&.{ "ui", "lint", ".", "--scale", "1.75", "--ui-scale", "1.25", "--theme", "high-contrast" });
    try expectEqual(@as(f32, 1.25), sized.ui_scale.?);
    try expectEqual(args.UiTheme.high_contrast, sized.ui_theme);
    try expectEqual(args.UiTheme.high_contrast, (try parse(&.{ "ui", "dump", ".", "--theme", "high_contrast" })).ui_theme);
    try expectError(error.InvalidOptionValue, parse(&.{ "ui", "dump", ".", "--ui-scale", "3" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "ui", "dump", ".", "--ui-scale", "0.5" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "ui", "dump", ".", "--theme", "neon" }));

    // `--live`: the preview draws the scene, as the running editor does,
    // instead of "preparing preview…" — what a screenshot of anything over
    // the game's picture needs.
    const live = try parse(&.{ "ui", "shots", ".", "--pane", "preview", "--live" });
    try expect(live.ui_live);
    try expectEqual(args.UiPane.preview, live.pane.?);
    try expect(!dumped.ui_live);
}

test "window settings have a CLI read and partial JSON write" {
    const run = try parse(&.{ "run", "game", "--size", "800x600" });
    try expectEqual(@as(u32, 800), run.width.?);
    try expectEqual(@as(u32, 600), run.height.?);
    const listed = try parse(&.{ "window", ".", "ls" });
    try expectEqual(args.Command.window, listed.command);
    try expectEqual(args.WindowAction.ls, listed.window_action.?);
    const changed = try parse(&.{ "window", "game", "set", "{\"width\":800,\"vsync\":false}" });
    try expectEqualStrings("game", changed.dir.?);
    try expectEqualStrings("{\"width\":800,\"vsync\":false}", changed.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "window", ".", "set" }));
    try expectError(error.UnknownWindowAction, parse(&.{ "window", ".", "resize" }));
}

test "project physics settings have CLI read and partial JSON write commands" {
    const read = try parse(&.{ "physics", "game", "ls" });
    try expectEqual(args.Command.physics, read.command);
    try expectEqual(args.PhysicsAction.ls, read.physics_action.?);
    const write = try parse(&.{ "physics", "game", "set", "{\"gravity\":[0,-3,0]}" });
    try expectEqualStrings("{\"gravity\":[0,-3,0]}", write.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "physics", "game", "set" }));
    try expectError(error.UnknownPhysicsAction, parse(&.{ "physics", "game", "resize" }));
}

test "vars reads and writes the game's variables, and docs prints the component table" {
    const listed = try parse(&.{ "vars", ".", "ls", "--json" });
    try expectEqual(args.Command.vars, listed.command);
    try expectEqual(args.VarsAction.ls, listed.vars_action.?);
    try expectEqualStrings(".", listed.dir.?);
    try expect(listed.json);

    const written = try parse(&.{ "vars", "game", "set", "coins", "10" });
    try expectEqual(args.VarsAction.set, written.vars_action.?);
    try expectEqualStrings("coins", written.rest()[0]);
    try expectEqualStrings("10", written.rest()[1]);

    const added = try parse(&.{ "vars", "game", "add", "coins", "-1" });
    try expectEqual(args.VarsAction.add, added.vars_action.?);

    try expectError(error.UnknownVarsAction, parse(&.{ "vars", ".", "increment", "coins", "1" }));
    try expectError(error.MissingArgument, parse(&.{ "vars", "." }));
    try expectError(error.MissingArgument, parse(&.{ "vars", ".", "set", "coins" }));
    try expectError(error.TooManyArguments, parse(&.{ "vars", ".", "ls", "extra" }));

    // `docs` takes no project: the table is the ENGINE's documentation.
    const docs = try parse(&.{ "docs", "components" });
    try expectEqual(args.Command.docs, docs.command);
    try expectEqual(args.DocsWhat.components, docs.docs_what.?);
    try expect(docs.dir == null);
    const written_docs = try parse(&.{ "docs", "components", "--out", "docs/PROJECT_FORMAT.md" });
    try expectEqualStrings("docs/PROJECT_FORMAT.md", written_docs.out.?);
    try expectEqual(args.DocsWhat.effects, (try parse(&.{ "docs", "effects" })).docs_what.?);
    try expectEqual(args.DocsWhat.features, (try parse(&.{ "docs", "features" })).docs_what.?);
    try expectError(error.UnknownDocsWhat, parse(&.{ "docs", "everything" }));
    try expectError(error.MissingArgument, parse(&.{"docs"}));
}

test "bench and run take --chrome-trace, and the harness flags still parse around it" {
    const bench = try parse(&.{ "bench", "demo", "--frames", "120", "--chrome-trace", "perf/bench.json", "--json" });
    try expectEqual(args.Command.bench, bench.command);
    try expectEqualStrings("demo", bench.dir.?);
    try expectEqualStrings("perf/bench.json", bench.chrome_trace.?);
    try expectEqual(@as(u32, 120), bench.frames.?);
    try expect(bench.json);

    const run = try parse(&.{ "run", "demo", "--headless", "--seconds", "2", "--chrome-trace=C:\traces\run.json", "--trace", "t.jsonl" });
    try expectEqualStrings("C:\traces\run.json", run.chrome_trace.?);
    try expectEqualStrings("t.jsonl", run.trace.?);
    try expect(run.headless);

    try expect((try parse(&.{ "bench", "demo" })).chrome_trace == null);
    try expectError(error.MissingOptionValue, parse(&.{ "bench", "demo", "--chrome-trace" }));
}

test "bench --render takes a size to render every frame at, and refuses a size no window has" {
    const bench = try parse(&.{ "bench", "demo", "--scene", "scenes/scale.json", "--render", "1920x1080", "--json" });
    try expectEqual(@as(u32, 1920), bench.render_width.?);
    try expectEqual(@as(u32, 1080), bench.render_height.?);
    try expectEqualStrings("scenes/scale.json", bench.scene.?);
    try expect((try parse(&.{ "bench", "demo" })).render_width == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "bench", "demo", "--render", "0x1080" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "bench", "demo", "--render", "1920" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "bench", "demo", "--render", "99999x10" }));
    try expectError(error.MissingOptionValue, parse(&.{ "bench", "demo", "--render" }));
}

test "bench takes a baseline file, a run count and a reason, and refuses a run count out of range" {
    const bench = try parse(&.{ "bench", "demo", "--compare", "--baseline", "D:/perf/platformer.json", "--runs", "3", "--write-baseline", "--reason", "driver update" });
    try expect(bench.compare);
    try expect(bench.write_baseline);
    try expectEqualStrings("D:/perf/platformer.json", bench.baseline.?);
    try expectEqual(@as(u32, 3), bench.runs.?);
    try expectEqualStrings("driver update", bench.reason.?);
    try expect((try parse(&.{ "bench", "demo" })).runs == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "bench", "demo", "--runs", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "bench", "demo", "--runs", "21" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "bench", "demo", "--runs", "many" }));
}

test "rumble takes the motors, a duration and a pad, all checked on the way in" {
    const invocation = try parse(&.{ "rumble", "demo", "--low", "0.8", "--high=0.2", "--seconds", "0.5", "--pad", "2", "--json" });
    try expectEqual(args.Command.rumble, invocation.command);
    try expectEqualStrings("demo", invocation.dir.?);
    try expectEqual(@as(f32, 0.8), invocation.low.?);
    try expectEqual(@as(f32, 0.2), invocation.high.?);
    try expectEqual(@as(f64, 0.5), invocation.seconds.?);
    try expectEqual(@as(u8, 2), invocation.pad.?);
    try expect(invocation.json);

    // Nothing named is the op's own defaults and player 1.
    const bare = try parse(&.{ "rumble", "demo" });
    try expect(bare.low == null and bare.high == null and bare.seconds == null and bare.pad == null);

    try expectError(error.MissingArgument, parse(&.{"rumble"}));
    const named = try parse(&.{ "rumble", "demo", "hit", "--strength", "0.5", "--left", "0.2", "--right=1" });
    try expectEqualStrings("hit", named.pattern.?);
    try expectEqual([3]?f32{ 0.5, 0.2, 1 }, .{ named.strength, named.left, named.right });
    try expectError(error.TooManyArguments, parse(&.{ "rumble", "demo", "hit", "hard" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "rumble", "demo", "--right", "2" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "rumble", "demo", "--low", "1.5" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "rumble", "demo", "--high", "-0.1" }));
    // Pads are counted from 1, like players.
    try expectError(error.InvalidOptionValue, parse(&.{ "rumble", "demo", "--pad", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "rumble", "demo", "--pad", "9" }));
}

test "rumble --player is whose controllers, and input says how many people play and lists the controllers" {
    try expectEqual(@as(?u8, 2), (try parse(&.{ "rumble", "demo", "--player", "2" })).player);
    try expectError(error.InvalidOptionValue, parse(&.{ "rumble", "demo", "--player", "0" }));
    const players = try parse(&.{ "input", "demo", "players", "2" });
    try expectEqual(args.InputAction.players, players.input_action.?);
    try expectEqualStrings("2", players.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "input", "demo", "players" }));
    const listed = try parse(&.{ "input", "demo", "controllers", "--json" });
    try expectEqual(args.InputAction.controllers, listed.input_action.?);
    try expect(listed.json);
    try expectError(error.TooManyArguments, parse(&.{ "input", "demo", "controllers", "1" }));
}

test "input hands takes off or up to four prefixes, and input join_actions default or up to eight names" {
    const hands = try parse(&.{ "input", "demo", "hands", "p1_", "p2_=Arrows" });
    try expectEqual(args.InputAction.hands, hands.input_action.?);
    try expectEqual(@as(usize, 2), hands.rest().len);
    try expectEqualStrings("p2_=Arrows", hands.rest()[1]);
    try expectError(error.MissingArgument, parse(&.{ "input", "demo", "hands" }));
    try expectError(error.TooManyArguments, parse(&.{ "input", "demo", "hands", "a_", "b_", "c_", "d_", "e_" }));
    const joins = try parse(&.{ "input", "demo", "join_actions", "ui_accept", "light" });
    try expectEqual(args.InputAction.join_actions, joins.input_action.?);
    try expectEqualStrings("light", joins.rest()[1]);
    try expectError(error.MissingArgument, parse(&.{ "input", "demo", "join_actions" }));
}

test "input haptics takes one word, the switch's new state" {
    const off = try parse(&.{ "input", "demo", "haptics", "off" });
    try expectEqual(args.InputAction.haptics, off.input_action.?);
    try expectEqualStrings("off", off.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "input", "demo", "haptics" }));
    try expectError(error.TooManyArguments, parse(&.{ "input", "demo", "haptics", "off", "now" }));
}

test "environment has CLI read, field patch and preset commands" {
    const read = try parse(&.{ "environment", "demo", "ls" });
    try expectEqual(args.Command.environment, read.command);
    try expectEqual(args.EnvironmentAction.ls, read.environment_action.?);
    try expectEqualStrings("demo", read.dir.?);
    const patch = "{\"fog\":\"linear\",\"fog_end\":60}";
    const write = try parse(&.{ "environment", "demo", "set", patch });
    try expectEqual(args.EnvironmentAction.set, write.environment_action.?);
    try expectEqualStrings(patch, write.rest()[0]);
    const sunset = try parse(&.{ "environment", "demo", "preset", "sunset" });
    try expectEqual(args.EnvironmentAction.preset, sunset.environment_action.?);
    try expectEqualStrings("sunset", sunset.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "environment", "demo", "preset" }));
    try expectError(error.TooManyArguments, parse(&.{ "environment", "demo", "ls", "extra" }));
    try expectError(error.UnknownEnvironmentAction, parse(&.{ "environment", "demo", "rm" }));
}

test "weather has CLI read and change commands, and --in the seconds a change takes" {
    try expectEqual(args.WeatherAction.ls, (try parse(&.{ "weather", "demo", "ls" })).weather_action.?);
    const rain = try parse(&.{ "weather", "demo", "set", "rain", "--in", "12.5" });
    try expectEqual(args.Command.weather, rain.command);
    try expectEqual(args.WeatherAction.set, rain.weather_action.?);
    try expectEqualStrings("rain", rain.rest()[0]);
    try expectEqual(@as(?f64, 12.5), rain.in_seconds);
    // At once is a time like any other.
    try expectEqual(@as(?f64, 0), (try parse(&.{ "weather", "demo", "set", "snow", "--in", "0" })).in_seconds);
    for ([_][]const u8{ "-1", "3601", "nan", "soon" }) |bad| {
        try expectError(error.InvalidOptionValue, parse(&.{ "weather", "demo", "set", "snow", "--in", bad }));
    }
    try expectError(error.MissingArgument, parse(&.{ "weather", "demo", "set" }));
    try expectError(error.TooManyArguments, parse(&.{ "weather", "demo", "ls", "extra" }));
    try expectError(error.SecondsWithoutWeather, parse(&.{ "weather", "demo", "ls", "--in", "5" }));
    try expectError(error.UnknownWeatherAction, parse(&.{ "weather", "demo", "rain" }));
}

test "scenes manages the scene files: every action checks its arity, and delete keeps its --force" {
    const listed = try parse(&.{ "scenes", "demo", "ls", "--json" });
    try expectEqual(args.Command.scenes, listed.command);
    try expectEqual(args.ScenesAction.ls, listed.scenes_action.?);
    try expect(listed.json);
    const made = try parse(&.{ "scenes", "demo", "new", "scenes/level3.json" });
    try expectEqualStrings("scenes/level3.json", made.rest()[0]);
    const copied = try parse(&.{ "scenes", "demo", "duplicate", "scenes/level1.json", "scenes/level2.json" });
    try expectEqualStrings("scenes/level2.json", copied.rest()[1]);
    const moved = try parse(&.{ "scenes", "demo", "rename", "scenes/a.json", "scenes/b.json" });
    try expectEqual(args.ScenesAction.rename, moved.scenes_action.?);
    try expectEqual(args.ScenesAction.start, (try parse(&.{ "scenes", "demo", "start", "scenes/b.json" })).scenes_action.?);
    const removed = try parse(&.{ "scenes", "demo", "rm", "scenes/b.json", "--force" });
    try expect(removed.force);
    try expectError(error.MissingArgument, parse(&.{ "scenes", "demo", "duplicate", "scenes/a.json" }));
    try expectError(error.TooManyArguments, parse(&.{ "scenes", "demo", "ls", "extra" }));
    try expectError(error.UnknownScenesAction, parse(&.{ "scenes", "demo", "load", "scenes/a.json" }));
    // `scene` (the entities) is still its own command.
    try expectEqual(args.Command.scene, (try parse(&.{ "scene", "demo", "ls" })).command);
}

test "asset add takes --kind hdri for a sky panorama" {
    const added = try parse(&.{ "asset", "game", "add", "dusk.hdr", "--kind", "hdri", "--at", "0,0,0" });
    try expectEqual(args.Command.asset, added.command);
    try expectEqual(api.AssetKindChoice.hdri, added.asset_kind.?);
    try expectEqualStrings("dusk.hdr", added.rest()[0]);
}

test "asset add takes several sources and a kit's flags; fetch takes a URL; credit takes a path or --refresh" {
    // A kit: several sources, where they land, which kinds, its credit.
    const kit = try parse(&.{ "asset", "game", "add", "kit.zip", "sounds/", "a.png", "b.png", "c.png", "d.png", "e.png", "--into", "kenney", "--kinds", "model,texture", "--within", "Models/GLB format", "--license", "CC0", "--author", "Kenney", "--source", "https://kenney.nl", "--fit-height", "0.5" });
    try expectEqual(args.AssetAction.add, kit.asset_action.?);
    try expectEqual(@as(usize, 7), kit.rest().len);
    try expectEqualStrings("kenney", kit.into.?);
    try expectEqualStrings("model,texture", kit.kinds.?);
    try expectEqualStrings("Models/GLB format", kit.within.?);
    try expectEqualStrings("CC0", kit.license.?);
    try expectEqualStrings("Kenney", kit.author.?);
    try expectEqualStrings("https://kenney.nl", kit.source.?);
    try expectEqual(@as(f32, 0.5), kit.fit_height.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "asset", "game", "add", "fox.glb", "--fit-height", "0" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "asset", "game", "add", "kit.zip", "--into", "" }));

    const fetch = try parse(&.{ "asset", "game", "fetch", "https://example.org/kit.zip", "--kinds", "model" });
    try expectEqual(args.AssetAction.fetch, fetch.asset_action.?);
    try expectEqualStrings("https://example.org/kit.zip", fetch.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "asset", "game", "fetch" }));
    try expectError(error.TooManyArguments, parse(&.{ "asset", "game", "fetch", "https://a/x.zip", "https://b/y.zip" }));

    const credit = try parse(&.{ "asset", "game", "credit", "assets/models/fox.glb", "--licence", "CC-BY-4.0", "--attribution", "\"Fox\" by PixelMannen", "--title", "Fox" });
    try expectEqual(args.AssetAction.credit, credit.asset_action.?);
    try expectEqualStrings("CC-BY-4.0", credit.license.?);
    try expectEqualStrings("Fox", credit.title.?);
    const refresh = try parse(&.{ "asset", "game", "credit", "--refresh" });
    try expect(refresh.refresh and refresh.rest().len == 0);
    const remove = try parse(&.{ "asset", "game", "credit", "assets/kit/", "--remove" });
    try expect(remove.remove);
}

test "a command a person hears opens the sound device; run --headless, run --replay and the rest do not" {
    // `run` in a window is the game with a person in front of it.
    try expect((try parse(&.{ "run", "game" })).audible());
    try expect((try parse(&.{ "run", "game", "--seconds", "2" })).audible());
    try expect((try parse(&.{ "run", "game", "--record", "out.replay" })).audible());
    // `sound`'s only job is to be heard.
    try expect((try parse(&.{ "sound", "game", "assets/coin.wav" })).audible());
    // Headless: nobody is listening, and a replay is a re-run to be compared.
    try expect(!(try parse(&.{ "run", "game", "--headless" })).audible());
    try expect(!(try parse(&.{ "run", "game", "--replay", "bug.replay" })).audible());
    try expect(!(try parse(&.{ "run", "game", "--replay", "bug.replay", "--digest" })).audible());
    for ([_][]const []const u8{
        &.{ "test", "game" },
        &.{ "bench", "game" },
        &.{ "screenshot", "game" },
        &.{ "mcp", "game" },
        &.{ "check", "game" },
        &.{ "replay", "game", "ls" },
        &.{ "scene", "game", "ls" },
    }) |line| {
        try expect(!(try parse(line)).audible());
    }
}

test "parseWords reads flags and positionals with no command, the parser the editor's / commands share" {
    // `/instantiate prefabs/crate.json --at 1,0,2 --standing` in the chat is
    // these words: the same flags, the same checks, no command and no directory.
    const words = try args.parseWords(&.{ "prefabs/crate.json", "--at", "1,0,2", "--standing", "--parent=3" });
    try expectEqual(args.Command.editor, words.command);
    try expect(words.dir == null);
    try expectEqual(@as(usize, 1), words.positional_count);
    try expectEqualStrings("prefabs/crate.json", words.positionals[0]);
    try expectEqual([3]f32{ 1, 0, 2 }, words.at_position.?);
    try expect(words.standing);
    try expectEqual(@as(?u32, 3), words.parent);
    // A word that is not a flag stays a word, even one the CLI calls a command.
    const plain = try args.parseWords(&.{ "scene", "Big Cube" });
    try expectEqual(@as(usize, 2), plain.positional_count);
    try expect(plain.scene_action == null);
    try expectEqual(args.Command.help, (try args.parseWords(&.{ "x", "--help" })).command);
    try expectError(error.InvalidOptionValue, args.parseWords(&.{ "--at", "1,0" }));
    try expectError(error.MissingOptionValue, args.parseWords(&.{"--parent"}));
    try expectError(error.UnknownOption, args.parseWords(&.{ "--bogus", "1" }));
    // `parse` is the same words plus the command: nothing it read changed.
    const full = try args.parse(&.{ "prefab", "demo", "instantiate", "prefabs/crate.json", "--at", "1,0,2", "--standing" });
    try expectEqual(words.at_position.?, full.at_position.?);
    try expectEqual(args.PrefabAction.instantiate, full.prefab_action.?);
}

test "fighter frames takes a moveset and an optional move" {
    const all = try parse(&.{ "fighter", "demo", "frames", "assets/fighters/rei.moves.json", "--json" });
    try expectEqual(args.Command.fighter, all.command);
    try expectEqual(args.FighterAction.frames, all.fighter_action.?);
    try expectEqualStrings("demo", all.dir.?);
    try expectEqualStrings("assets/fighters/rei.moves.json", all.positionals[all.rest_start]);
    try expect(all.json);
    try expect(all.move == null);
    const one = try parse(&.{ "fighter", "demo", "frames", "assets/fighters/rei.moves.json", "--move", "5L" });
    try expectEqualStrings("5L", one.move.?);
    try expectError(error.UnknownFighterAction, parse(&.{ "fighter", "demo", "moves", "x.moves.json" }));
    try expectError(error.MissingArgument, parse(&.{ "fighter", "demo", "frames" }));
}

test "vat takes a model, an optional clip list and a rate" {
    const all = try parse(&.{ "vat", "demo", "assets/fox.glb", "--json" });
    try expectEqual(args.Command.vat, all.command);
    try expectEqualStrings("demo", all.dir.?);
    try expectEqualStrings("assets/fox.glb", all.positionals[all.rest_start]);
    try expect(all.json);
    try expect(all.clips == null);
    const two = try parse(&.{ "vat", "demo", "assets/fox.glb", "--clips", "Walk,Survey", "--fps", "24" });
    try expectEqualStrings("Walk,Survey", two.clips.?);
    try expectEqual(@as(u32, 24), two.fps.?);
    try expectError(error.MissingArgument, parse(&.{ "vat", "demo" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "vat", "demo", "assets/fox.glb", "--clips", "" }));
}

test "drive names the driver file, then one tool and its words (D45)" {
    const status = try parse(&.{ "drive", "/tmp/zd.json", "status" });
    try expectEqual(args.Command.drive, status.command);
    try expectEqualStrings("/tmp/zd.json", status.drive_file.?);
    try expectEqual(args.DriveAction.status, status.drive_action.?);
    try expect(status.dir == null);
    const transcript = try parse(&.{ "drive", "zd.json", "transcript", "--since", "12", "--detail" });
    try expectEqual(args.DriveAction.transcript, transcript.drive_action.?);
    try expectEqual(@as(?u64, 12), transcript.since);
    try expect(transcript.detail);
    // A sentence typed without quotes is still one message.
    const send = try parse(&.{ "drive", "zd.json", "send", "make", "the", "coin", "spin" });
    try expectEqual(args.DriveAction.send, send.drive_action.?);
    try expectEqual(@as(usize, 4), send.rest().len);
    try expectEqualStrings("make", send.rest()[0]);
    const answer = try parse(&.{ "drive", "zd.json", "answer", "[\"One level\"]" });
    try expectEqualStrings("[\"One level\"]", answer.rest()[0]);
    const decide = try parse(&.{ "drive", "zd.json", "decide", "deny", "not", "that" });
    try expectEqual(args.DriveAction.decide, decide.drive_action.?);
    try expectEqual(@as(usize, 3), decide.rest().len);
    _ = try parse(&.{ "drive", "zd.json", "stop" });
    _ = try parse(&.{ "drive", "zd.json", "capture", "/tmp/editor.png" });
    try expectError(error.MissingArgument, parse(&.{ "drive", "zd.json" }));
    try expectError(error.MissingArgument, parse(&.{ "drive", "zd.json", "send" }));
    try expectError(error.MissingArgument, parse(&.{ "drive", "zd.json", "capture" }));
    try expectError(error.TooManyArguments, parse(&.{ "drive", "zd.json", "status", "now" }));
    try expectError(error.TooManyArguments, parse(&.{ "drive", "zd.json", "answer", "[1]", "[2]" }));
    try expectError(error.UnknownDriveAction, parse(&.{ "drive", "zd.json", "approve" }));
}

test "editor --driver names the file its driver's port and token go to (D45)" {
    const opened = try parse(&.{ "editor", "game", "--driver", "/tmp/zd.json" });
    try expectEqual(args.Command.editor, opened.command);
    try expectEqualStrings("/tmp/zd.json", opened.driver.?);
    // Nothing listens without it.
    try expect((try parse(&.{ "editor", "game" })).driver == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "editor", "game", "--driver", "" }));
}

test "cloth stats parses project dir and --json flag" {
    const plain = try parse(&.{ "cloth", "demo", "stats" });
    try expectEqual(args.Command.cloth, plain.command);
    try expectEqualStrings("demo", plain.dir.?);
    try expectEqual(args.ClothAction.stats, plain.cloth_action.?);
    try expect(!plain.json);
    const as_json = try parse(&.{ "cloth", "demo", "stats", "--json" });
    try expect(as_json.json);
    try expectError(error.MissingArgument, parse(&.{ "cloth", "demo" }));
    try expectError(error.UnknownClothAction, parse(&.{ "cloth", "demo", "reset" }));
    try expectError(error.TooManyArguments, parse(&.{ "cloth", "demo", "stats", "extra" }));
}

test "body make and show parse the model, --mass, --force and --json, and asset render its --body" {
    const plain = try parse(&.{ "body", "demo", "make", "assets/hero.glb" });
    try expectEqual(args.Command.body, plain.command);
    try expectEqualStrings("demo", plain.dir.?);
    try expectEqual(args.BodyAction.make, plain.body_action.?);
    try expectEqualStrings("assets/hero.glb", plain.rest()[0]);
    try expect(plain.mass == null and !plain.force and !plain.json);
    const again = try parse(&.{ "body", "demo", "make", "assets/hero.glb", "--mass", "82.5", "--force", "--json" });
    try expectEqual(@as(?f32, 82.5), again.mass);
    try expect(again.force and again.json);
    try expectEqual(args.BodyAction.show, (try parse(&.{ "body", "demo", "show", "assets/hero.glb" })).body_action.?);
    try expectError(error.MissingArgument, parse(&.{ "body", "demo", "make" }));
    try expectError(error.UnknownBodyAction, parse(&.{ "body", "demo", "fit", "assets/hero.glb" }));
    try expectError(error.TooManyArguments, parse(&.{ "body", "demo", "show", "assets/hero.glb", "extra" }));
    for ([_][]const u8{ "0", "-4", "nan", "heavy" }) |mass| {
        try expectError(error.InvalidOptionValue, parse(&.{ "body", "demo", "make", "assets/hero.glb", "--mass", mass }));
    }
    try expect((try parse(&.{ "asset", "demo", "render", "assets/hero.glb", "--body" })).with_body);
    try expect(!(try parse(&.{ "asset", "demo", "render", "assets/hero.glb" })).with_body);
}

test "asset render takes a clip by its name, how many pictures and the views" {
    const strip = try parse(&.{ "asset", "demo", "render", "assets/hero.glb", "--clip", "Get up back", "--frames", "12", "--views", "left" });
    try std.testing.expectEqualStrings("Get up back", strip.clip.?);
    try expectEqual(@as(?u32, 12), strip.frames);
    try std.testing.expectEqualStrings("left", strip.views.?);
    try expect((try parse(&.{ "asset", "demo", "render", "assets/hero.glb" })).clip == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "asset", "demo", "render", "assets/hero.glb", "--clip", "" }));
}

test "animation states parses the project, the entity, --frames and --json" {
    const plain = try parse(&.{ "animation", "demo", "states", "3" });
    try expectEqual(args.Command.animation, plain.command);
    try expectEqualStrings("demo", plain.dir.?);
    try expectEqual(args.AnimationAction.states, plain.animation_action.?);
    try expectEqualStrings("3", plain.rest()[0]);
    try expect(plain.frames == null and !plain.json);
    const played = try parse(&.{ "animation", "demo", "states", "3", "--frames", "120", "--json" });
    try expectEqual(@as(u32, 120), played.frames.?);
    try expect(played.json);
    try expectError(error.MissingArgument, parse(&.{ "animation", "demo" }));
    try expectError(error.MissingArgument, parse(&.{ "animation", "demo", "states" }));
    try expectError(error.UnknownAnimationAction, parse(&.{ "animation", "demo", "clips", "3" }));
    try expectError(error.TooManyArguments, parse(&.{ "animation", "demo", "states", "3", "4" }));
}

test "check-creature accepts a model or an entity and asks for review questions" {
    const by_file = try parse(&.{ "check-creature", ".", "assets/fox.glb", "--questions", "--json" });
    try expectEqual(args.Command.check_creature, by_file.command);
    try expect(by_file.questions and by_file.json);
    try expectEqualStrings("assets/fox.glb", by_file.rest()[0]);
    const by_entity = try parse(&.{ "check-creature", ".", "--entity", "7" });
    try expectEqual(7, by_entity.entity.?);
    try expectError(error.MissingArgument, parse(&.{ "check-creature", "." }));
    try expectError(error.TooManyArguments, parse(&.{ "check-creature", ".", "assets/fox.glb", "--entity", "7" }));
}

test "nav parses report and route, and only metres that make sense" {
    const report = try parse(&.{ "nav", "demo", "report", "--at", "1,0,-2", "--radius", "12", "--floor", "-3", "--out", "map.png", "--entity", "7" });
    try expectEqual(args.Command.nav, report.command);
    try expectEqual(args.NavAction.report, report.nav_action.?);
    try expectEqualStrings("demo", report.dir.?);
    try expectEqual([3]f32{ 1, 0, -2 }, report.at_position.?);
    try expectEqual(@as(f32, -3), report.nav.floor.?);
    const route = try parse(&.{ "nav", "demo", "route", "3", "-6,0,2", "--jump-far", "2.5", "--jump-up", "0", "--drop", "4", "--height", "1.2" });
    try expectEqual(args.NavAction.route, route.nav_action.?);
    try expectEqualStrings("-6,0,2", route.rest()[1]);
    try std.testing.expectEqualDeep(args.NavOptions{ .height = 1.2, .jump_far = 2.5, .jump_up = 0, .drop = 4 }, route.nav);
    try expectError(error.UnknownNavAction, parse(&.{ "nav", "demo", "walk" }));
    try expectError(error.MissingArgument, parse(&.{ "nav", "demo", "route", "3" }));
    try expectError(error.TooManyArguments, parse(&.{ "nav", "demo", "report", "3" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "nav", "demo", "route", "3", "4", "--drop", "-1" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "nav", "demo", "route", "3", "4", "--jump-far", "nan" }));
}

test "limbs parses the project dir, --seconds and --json, and nothing more" {
    const plain = try parse(&.{ "limbs", "demo" });
    try expectEqual(args.Command.limbs, plain.command);
    try expectEqualStrings("demo", plain.dir.?);
    try expect(plain.seconds == null and !plain.json);
    const played = try parse(&.{ "limbs", "demo", "--seconds", "2", "--json" });
    try expectEqual(@as(f64, 2), played.seconds.?);
    try expect(played.json);
    try expectError(error.MissingArgument, parse(&.{"limbs"}));
    try expectError(error.TooManyArguments, parse(&.{ "limbs", "demo", "extra" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "limbs", "demo", "--seconds", "0" }));
}

test "ragdolls parses the project dir, --seconds and --json, and nothing more" {
    const played = try parse(&.{ "ragdolls", "demo", "--seconds", "2", "--json" });
    try expectEqual(args.Command.ragdolls, played.command);
    try expectEqualStrings("demo", played.dir.?);
    try expect(played.seconds.? == 2 and played.json);
    try expectError(error.MissingArgument, parse(&.{"ragdolls"}));
    try expectError(error.TooManyArguments, parse(&.{ "ragdolls", "demo", "extra" }));
    try expectError(error.InvalidOptionValue, parse(&.{ "ragdolls", "demo", "--seconds", "0" }));
}

test "D49: permissions add, deny and bypass take --all-projects where it means something, and the editor takes --dangerously-skip-permissions" {
    const added = try parse(&.{ "permissions", "demo", "add", "Bash", "--all-projects" });
    try expectEqual(args.PermissionsAction.add, added.permissions_action.?);
    try expectEqualStrings("Bash", added.rest()[0]);
    try expect(added.all_projects);
    const denied = try parse(&.{ "permissions", "demo", "deny", "run_lua" });
    try expectEqual(args.PermissionsAction.deny, denied.permissions_action.?);
    try expect(!denied.all_projects);
    const on = try parse(&.{ "permissions", "demo", "bypass", "on" });
    try expectEqual(args.PermissionsAction.bypass, on.permissions_action.?);
    try expectEqualStrings("on", on.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "permissions", "demo", "bypass" }));
    try expectError(error.MissingArgument, parse(&.{ "permissions", "demo", "deny" }));
    const editor = try parse(&.{ "editor", "demo", "--dangerously-skip-permissions" });
    try expect(editor.dangerously_skip_permissions);
    try expect(!(try parse(&.{ "editor", "demo" })).dangerously_skip_permissions);
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    try expect(std.mem.indexOf(u8, help.written(), "bypass on|off") != null);
    try expect(std.mem.indexOf(u8, help.written(), "--dangerously-skip-permissions") != null);
}

test "Turbo: the editor takes --turbo <policy>, and the help names it" {
    const editor = try parse(&.{ "editor", "demo", "--turbo", "night" });
    try expectEqualStrings("night", editor.turbo.?);
    try expectEqualStrings("safe", (try parse(&.{ "editor", "--turbo", "safe", "demo" })).turbo.?);
    try expect((try parse(&.{ "editor", "demo" })).turbo == null);
    try expectError(error.InvalidOptionValue, parse(&.{ "editor", "demo", "--turbo", "" }));
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try args.usage(&help.writer);
    try expect(std.mem.indexOf(u8, help.written(), "[--turbo POLICY]") != null);
}

test "Turbo: zigame turbo ls | check <policy> | log [run-id]" {
    try expect((try parse(&.{ "turbo", "ls" })).turbo_action.? == .ls);
    const checked = try parse(&.{ "turbo", "check", "night" });
    try expect(checked.turbo_action.? == .check);
    try expectEqualStrings("night", checked.rest()[0]);
    try expect((try parse(&.{ "turbo", "log" })).turbo_action.? == .log);
    try expectEqualStrings("20261210-141502-game", (try parse(&.{ "turbo", "log", "20261210-141502-game" })).rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "turbo", "check" }));
    try expectError(error.MissingArgument, parse(&.{"turbo"}));
    try expectError(error.TooManyArguments, parse(&.{ "turbo", "ls", "extra" }));
    try expectError(error.UnknownTurboAction, parse(&.{ "turbo", "on", "night" }));
    // `new <name>`: a copy of safe to edit.
    const made = try parse(&.{ "turbo", "new", "night" });
    try expect(made.turbo_action.? == .new);
    try expectEqualStrings("night", made.rest()[0]);
    try expectError(error.MissingArgument, parse(&.{ "turbo", "new" }));
}

test "theme fonts lists the faces a game can name, and fonts add copies bundled ones in" {
    const listed = try parse(&.{ "theme", "demo", "fonts", "--json" });
    try expectEqual(args.Command.theme, listed.command);
    try expectEqual(args.ThemeAction.fonts, listed.theme_action.?);
    try expect(listed.json);
    try expectEqual(@as(usize, 0), listed.rest().len);
    const added = try parse(&.{ "theme", "demo", "fonts", "add", "Monoton", "Press Start 2P" });
    try expectEqual(args.ThemeAction.fonts, added.theme_action.?);
    try expectEqualStrings("add", added.rest()[0]);
    try expectEqualStrings("Press Start 2P", added.rest()[2]);
    try expectError(error.UnknownThemeAction, parse(&.{ "theme", "demo", "font" }));
}

test "agent-model takes a directory, an optional model and --effort" {
    const shown = try parse(&.{ "agent-model", "games/demo" });
    try expect(shown.command == .agent_model);
    try expectEqualStrings("games/demo", shown.dir.?);
    try expect(shown.rest().len == 0 and shown.effort == null);
    const picked = try parse(&.{ "agent-model", "games/demo", "sonnet", "--effort", "high", "--agent", "claude" });
    try expectEqualStrings("sonnet", picked.rest()[0]);
    try expectEqualStrings("high", picked.effort.?);
    try expectEqualStrings("claude", picked.agent.?);
    try expectError(error.MissingArgument, parse(&.{"agent-model"}));
    try expectError(error.TooManyArguments, parse(&.{ "agent-model", "games/demo", "sonnet", "high" }));
}

test "update check takes no directory and asks GitHub now; anything else is refused" {
    const checked = try parse(&.{ "update", "check", "--json" });
    try expectEqual(args.Command.update, checked.command);
    try expectEqual(args.UpdateAction.check, checked.update_action.?);
    try expect(checked.json);
    try expect(checked.dir == null);
    try expectError(error.MissingArgument, parse(&.{"update"}));
    try expectError(error.UnknownUpdateAction, parse(&.{ "update", "install" }));
    try expectError(error.TooManyArguments, parse(&.{ "update", "check", "extra" }));
    // The older `update-check <dir>` (a packaged game's updater) is its own command.
    try expectEqual(args.Command.update_check, (try parse(&.{ "update-check", "." })).command);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try args.usage(&out.writer);
    try expect(std.mem.indexOf(u8, out.written(), "zigame update check") != null);
}

test "update apply and rollback take nothing; the helper takes its folder; new-key and sign take their files" {
    try expectEqual(args.UpdateAction.apply, (try parse(&.{ "update", "apply" })).update_action.?);
    try expectEqual(args.UpdateAction.rollback, (try parse(&.{ "update", "rollback" })).update_action.?);
    try expectError(error.TooManyArguments, parse(&.{ "update", "apply", "1.2.0" }));
    const helper = try parse(&.{ "update", "finish-msi", "C:\\zigame", "start" });
    try expectEqual(args.UpdateAction.@"finish-msi", helper.update_action.?);
    try expectEqualStrings("start", helper.rest()[1]);
    const reopening = try parse(&.{ "update", "finish-msi", "C:\\zigame", "start", "C:\\games\\jumper" });
    try expectEqualStrings("C:\\games\\jumper", reopening.rest()[2]);
    try expectError(error.MissingArgument, parse(&.{ "update", "finish-msi" }));
    try expectEqual(args.UpdateAction.@"new-key", (try parse(&.{ "update", "new-key", "/keys/zigame.secret" })).update_action.?);
    const signing = try parse(&.{ "update", "sign", "downloads", "1.2.0", "/keys/zigame.secret" });
    try expectEqual(args.UpdateAction.sign, signing.update_action.?);
    try expectEqualStrings("1.2.0", signing.rest()[1]);
    try expectError(error.MissingArgument, parse(&.{ "update", "sign", "downloads", "1.2.0" }));
    const listing = try parse(&.{ "update", "sign-engines", "pins", "out", "/keys/zigame.secret" });
    try expectEqual(args.UpdateAction.@"sign-engines", listing.update_action.?);
    try expectEqualStrings("/keys/zigame.secret", listing.rest()[2]);
    try expectError(error.MissingArgument, parse(&.{ "update", "sign-engines", "pins", "out" }));
    try expectEqual(null, listing.replaced);
    const replacing = try parse(&.{ "update", "sign-engines", "pins", "out", "/keys/zigame.secret", "--replaced", "1.0.1/macos-aarch64,1.0.2/windows-x86_64" });
    try expectEqualStrings("1.0.1/macos-aarch64,1.0.2/windows-x86_64", replacing.replaced.?);
    try expectEqualStrings("/keys/zigame.secret", replacing.rest()[2]);
    for ([_][]const u8{ "1.0.1", "1.0.1/amiga", "latest/macos-aarch64" }) |wrong|
        try expectError(error.InvalidOptionValue, parse(&.{ "update", "sign-engines", "pins", "out", "/keys/zigame.secret", "--replaced", wrong }));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try args.usage(&out.writer);
    for ([_][]const u8{ "zigame update apply", "zigame update rollback", "zigame update new-key", "zigame update sign ", "zigame update sign-engines" }) |syntax| {
        try expect(std.mem.indexOf(u8, out.written(), syntax) != null);
    }
}

test "update channel prints the channel, or takes stable or pre-release" {
    const shown = try parse(&.{ "update", "channel" });
    try expectEqual(args.UpdateAction.channel, shown.update_action.?);
    try expectEqual(@as(usize, 0), shown.rest().len);
    const chosen = try parse(&.{ "update", "channel", "pre-release" });
    try expectEqualStrings("pre-release", chosen.rest()[0]);
    try expect(chosen.dir == null);
    try expectError(error.TooManyArguments, parse(&.{ "update", "channel", "stable", "extra" }));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try args.usage(&out.writer);
    try expect(std.mem.indexOf(u8, out.written(), "zigame update channel [stable|pre-release]") != null);
}

test "timeline reads, changes and shows a scene on a time line, with seconds as plain words" {
    const shown = try parse(&.{ "timeline", "demo", "show", "intro", "2.5", "--from", "12", "--detail" });
    try expectEqual(args.Command.timeline, shown.command);
    try expectEqual(args.TimelineAction.show, shown.timeline_action.?);
    try expectEqualStrings("demo", shown.dir.?);
    try expectEqual(@as(usize, 2), shown.rest().len);
    try expectEqualStrings("2.5", shown.rest()[1]);
    try expectEqualStrings("12", shown.from.?);
    try expect(shown.detail);
    // A value below zero is a value, not an option.
    const set = try parse(&.{ "timeline", "demo", "set", "intro", "keys[3].value", "-5", "keys.4.at", "2" });
    try expectEqual(@as(usize, 5), set.rest().len);
    try expectEqualStrings("-5", set.rest()[2]);
    const strip = try parse(&.{ "timeline", "demo", "strip", "intro", "0", "1.5", "--size", "320x180", "--out", "s.png", "--frames", "6" });
    try expectEqual(@as(usize, 3), strip.rest().len);
    try expectEqual(@as(u32, 320), strip.width.?);
    try expectEqual(@as(u32, 6), strip.frames.?);

    try expectError(error.MissingArgument, parse(&.{ "timeline", "demo" }));
    try expectError(error.UnknownTimelineAction, parse(&.{ "timeline", "demo", "list" }));
    for ([_][]const []const u8{ &.{"show"}, &.{ "shots", "intro" }, &.{ "set", "intro", "length" }, &.{ "add", "intro", "keys" }, &.{ "rm", "intro" }, &.{"strip"}, &.{"play"} }) |words| {
        const line = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{ "timeline", "demo" }, words });
        defer std.testing.allocator.free(line);
        try expectError(error.MissingArgument, parse(line));
    }
    for ([_][]const []const u8{ &.{ "ls", "intro" }, &.{ "fields", "shots", "keys" }, &.{ "play", "intro", "2" } }) |words| {
        const line = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{ "timeline", "demo" }, words });
        defer std.testing.allocator.free(line);
        try expectError(error.TooManyArguments, parse(line));
    }
}

test "asset borrow parses the two models and its corrections" {
    const plain = try parse(&.{ "asset", "demo", "borrow", "assets/a.glb" });
    try expectEqual(args.AssetAction.borrow, plain.asset_action.?);
    try expect(plain.stride == null and plain.feet == null and plain.hands == null and !plain.remove);
    const whole = try parse(&.{ "asset", "demo", "borrow", "assets/a.glb", "assets/b.glb", "--clips", "{\"Walk\":\"walk\"}", "--bones", "{\"Tail1\":\"\"}", "--turns", "{\"Arm\":[0,0,6]}", "--stride", "0.5", "--feet", "off", "--hands", "on", "--detail", "--json" });
    try expectEqualStrings("assets/b.glb", whole.rest()[1]);
    try expectEqualStrings("{\"Walk\":\"walk\"}", whole.clips.?);
    try expectEqualStrings("{\"Tail1\":\"\"}", whole.bones.?);
    try expectEqualStrings("{\"Arm\":[0,0,6]}", whole.turns.?);
    try expectEqual(@as(?f32, 0.5), whole.stride);
    try expect(whole.feet.? == false and whole.hands.? == true and whole.detail and whole.json);
    try expectError(error.MissingArgument, parse(&.{ "asset", "demo", "borrow" }));
    try expectError(error.TooManyArguments, parse(&.{ "asset", "demo", "borrow", "a", "b", "c" }));
    for ([_][]const u8{ "-1", "far", "nan" }) |stride| try expectError(error.InvalidOptionValue, parse(&.{ "asset", "demo", "borrow", "a", "--stride", stride }));
    try expectError(error.InvalidOptionValue, parse(&.{ "asset", "demo", "borrow", "a", "--feet", "yes" }));
}

test "scene bones parses the entity, its bones, and what they are to do" {
    const plain = try parse(&.{ "scene", "demo", "bones", "4" });
    try expectEqual(args.SceneAction.bones, plain.scene_action.?);
    try expect(plain.rest().len == 1 and !plain.release and plain.limb == null and plain.ease == null and plain.save_as == null and !plain.json);
    const whole = try parse(&.{ "scene", "demo", "bones", "4", "{\"Head\":[0,20,0]}", "--release", "--limb", "LeftHand", "--to", "ik", "--ease", "0.5", "--save-as", "Look left", "--detail", "--json" });
    try expectEqualStrings("{\"Head\":[0,20,0]}", whole.rest()[1]);
    try expect(whole.release and whole.detail and whole.json);
    try expectEqualStrings("LeftHand", whole.limb.?);
    try expectEqualStrings("ik", whole.to.?);
    try expectEqual(@as(?f32, 0.5), whole.ease);
    try expectEqualStrings("Look left", whole.save_as.?);
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "bones" }));
    try expectError(error.TooManyArguments, parse(&.{ "scene", "demo", "bones", "4", "{}", "{}" }));
    for ([_][]const u8{ "-1", "61", "nan", "soon" }) |ease| {
        try expectError(error.InvalidOptionValue, parse(&.{ "scene", "demo", "bones", "4", "--ease", ease }));
    }
}

test "scene shapes parses the entity, its shapes, and what they are to do" {
    const plain = try parse(&.{ "scene", "demo", "shapes", "4" });
    try expectEqual(args.SceneAction.shapes, plain.scene_action.?);
    try expect(plain.rest().len == 1 and !plain.only and plain.instead == null and plain.filter == null and !plain.detail);
    const whole = try parse(&.{ "scene", "demo", "shapes", "4", "{\"Smile\":0.5}", "--only", "--instead", "on", "--filter", "brow", "--detail", "--json" });
    try expectEqualStrings("{\"Smile\":0.5}", whole.rest()[1]);
    try expect(whole.only and whole.instead.? and whole.detail and whole.json);
    try expectEqualStrings("brow", whole.filter.?);
    try expectError(error.InvalidOptionValue, parse(&.{ "scene", "demo", "shapes", "4", "--instead", "maybe" }));
    try expectError(error.MissingArgument, parse(&.{ "scene", "demo", "shapes" }));
}

test "a line nobody can read is answered with what is wrong, how its command is written, and no more" {
    const Typed = struct { words: []const []const u8, says: []const []const u8, never: []const u8 };
    for ([_]Typed{
        .{ .words = &.{ "net", "join", "demo", "192.168.0.20" }, .says = &.{ "zigame: net join needs the host's port", "\n  zigame net join <dir> <host:port" }, .never = "  zigame net host" },
        .{ .words = &.{ "prefab", "demo", "apply" }, .says = &.{ "zigame: missing argument\n", "\n  zigame prefab <dir> apply <id>\n" }, .never = "zigame prefab <dir> ls" },
        // Not one of its words: all of them.
        .{ .words = &.{ "net", "relay", "demo" }, .says = &.{ "zigame: net action must be", "\n  zigame net host <dir>", "\n  zigame net join <dir>" }, .never = "zigame scene" },
        .{ .words = &.{ "--agnet", "claude" }, .says = &.{ "zigame: unknown option\n", "\n  zigame [editor] [dir]" }, .never = "zigame new" },
        .{ .words = &.{"publsih"}, .says = &.{"zigame: unknown command\n"}, .never = "\n  zigame " },
    }) |typed| {
        var said: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer said.deinit();
        if (parse(typed.words)) |_| return error.TestUnexpectedResult else |err| try args.writeMistake(&said.writer, typed.words, err);
        errdefer std.debug.print("{s}\n", .{said.written()});
        try expect(std.mem.startsWith(u8, said.written(), typed.says[0]));
        for (typed.says) |part| try expect(std.mem.indexOf(u8, said.written(), part) != null);
        try expect(std.mem.indexOf(u8, said.written(), typed.never) == null);
        try expect(std.mem.endsWith(u8, said.written(), "`zigame --help` lists every command.\n"));
    }
    // Whichever command it is, what is wrong stays in a window of 24 lines.
    for (args.usage_lines) |line| {
        var words = std.mem.tokenizeAny(u8, line.syntax["zigame ".len..], " []");
        var said: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer said.deinit();
        try args.writeMistake(&said.writer, &.{words.next().?}, error.UnknownOption);
        errdefer std.debug.print("{s}\n", .{said.written()});
        try expect(std.mem.indexOf(u8, said.written(), "\n  zigame ") != null);
        try expect(std.mem.count(u8, said.written(), "\n") < 24);
    }
}
