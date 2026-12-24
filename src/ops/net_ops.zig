//! **The networking ops** (docs/NETWORKING.md → "The doors"): `net_simulate`
//! runs N sessions of this project through the simulated network in this
//! process and answers whether they stayed in sync — the agent's way to
//! verify netcode with no second machine; `net_status` reads the live
//! session this Session hosts or joined (`Session.net_live`), or answers
//! `NotSupported` when there is none. Hosting and joining are the person's
//! (`zigame net host` / `join`, `Session.netHost` / `netJoin`): they open a
//! socket, which no agent tool does on its own (docs/PRIVACY.md). A game's
//! own `host_game` row or `zigame.net.host` opens one in the person's own
//! play of a trusted project, and in a run the agent started only once the
//! person allows that request (`gameNetwork`, `allow_game_network`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const scripting = @import("../scripting/scripting.zig");
const sim_harness = @import("../net/sim_harness.zig");
const sim_network = @import("../net/sim_network.zig");
const live_mod = @import("../net/live.zig");
const behaviour = @import("../project/behaviour.zig");
const manifest_mod = @import("../project/manifest.zig");
const net_settings = @import("../project/net_settings.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const player_slot = @import("../components/player_slot.zig");
const shot_log = @import("../net/shot_log.zig");
const told_view = @import("../net/told_view.zig");
const answer_budget = @import("../mcp/answer_budget.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const log = @import("../util/log.zig").scoped(.net);
const net_live = @import("../net/live.zig");

/// `get_net_settings`: project.json's `net`, the defaults filled in. Caller
/// frees.
pub fn getSettings(session: *const Session, allocator: Allocator) api.Error![]u8 {
    const bytes = session.project.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = manifest_mod.parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    return parsed.value.netSettings().json(allocator);
}

/// `set_net_settings`: validate the patch against the whole manifest and
/// write it atomically. Refused while a match is live: every peer started
/// on what it read, and the game identity hashes the manifest, so a changed
/// setting is another game from the next match on.
pub fn setSettings(session: *Session, json: []const u8) api.Error!void {
    if (session.net_live != null) {
        log.err("set_net_settings: a match is live; leave it first (every peer plays the settings it started with)", .{});
        return error.PlayInProgress;
    }
    const allocator = session.allocator;
    const patch = net_settings.manifestPatch(allocator, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("set_net_settings: expected any of {{\"tick_rate\": 60, 30, 20 or 15, \"relevance\": metres, \"sight\": true or false, \"bytes_per_second\": a number, \"fair_hits\": true or false, \"cover_ms\": a number, \"rewind_max_ms\": a number}}, null for the default", .{});
            return error.InvalidField;
        },
    };
    defer allocator.free(patch);
    const candidate = session.project.manifestWithPatch(allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer allocator.free(candidate);
    const parsed = manifest_mod.parse(allocator, candidate) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const problem = manifest_mod.diagnose(allocator, candidate) catch null;
            defer if (problem) |found| allocator.free(found.message);
            log.err("set_net_settings: {s}", .{if (problem) |found| found.message else "one of them is out of its range"});
            return error.InvalidField;
        },
    };
    defer parsed.deinit();
    const settings = parsed.value.netSettings();
    session.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
    log.info("network settings saved: lockstep {d} Hz; state sync tells of a thing {d} m off at most (0: everywhere){s}, {d} bytes a second to a client", .{ settings.tick_rate, settings.relevance, if (settings.sight) " and only when it could be seen" else "", settings.bytes_per_second });
}

/// The most simulated seconds one `net_simulate` may ask for (an hour).
pub const max_seconds: f64 = 3600;

/// `net_simulate`: the harness on this project, answered as numbers plus the
/// report in JSON and in words (the caller frees with `freeNetSimulateResult`).
pub fn simulate(session: *Session, allocator: Allocator, request: api.NetSimulateRequest) api.Error!api.NetSimulateResult {
    if (request.peers < 2 or request.peers > live_mod.max_players) return fail("net_simulate", std.fmt.comptimePrint("peers is 2 to {d}", .{live_mod.max_players}), error.InvalidField);
    if (request.players > live_mod.max_players) return fail("net_simulate", std.fmt.comptimePrint("players is 0 (one per peer) to {d}", .{live_mod.max_players}), error.InvalidField);
    if (request.model != .state_sync and @max(request.peers, request.players) > live_mod.max_input_players) return fail("net_simulate", live_mod.input_players_sentence, error.InvalidField);
    if (!(request.seconds > 0) or !std.math.isFinite(request.seconds) or request.seconds > max_seconds) return fail("net_simulate", "seconds is more than 0 and at most 3600", error.InvalidField);
    if (request.latency_ms > 2_000) return fail("net_simulate", "latency_ms is at most 2000", error.InvalidField);
    const conditions = sim_network.Conditions{
        .latency_ms = request.latency_ms,
        .jitter_ms = request.jitter_ms,
        .loss_percent = request.loss_percent,
        .duplicate_percent = request.duplicate_percent,
        .reorder_percent = request.reorder_percent,
    };
    conditions.validate() catch |err| return fail("net_simulate", switch (err) {
        error.InvalidPercent => "loss, duplicate and reorder are percentages, 0 to 100",
        error.JitterPastLatency => "jitter cannot be larger than the latency",
    }, error.InvalidField);
    const ticks: u64 = @intFromFloat(@round(request.seconds * 60));
    var report = sim_harness.run(session.host_allocator, session.io, session.project.root, .{
        .peers = request.peers,
        .model = switch (request.model) {
            .lockstep => .lockstep,
            .rollback => .rollback,
            .state_sync => .state_sync,
        },
        .players = request.players,
        .host_idle = request.host_idle,
        .verify_replay = request.model == .state_sync,
        .conditions = conditions,
        .ticks = @max(ticks, 1),
        .shots = @min(request.shots, most_shots),
        .seed = request.seed,
        .digest_interval = request.digest_interval,
        .session_options = .{
            .fonts = .add,
            .native = .off,
            .native_library = if (session.native) |native| native.library_path else null,
            .trusted = session.trusted,
        },
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidPeerCount, error.InvalidConditions => fail("net_simulate", std.fmt.comptimePrint("peers is 2 to {d} ({d} in lockstep and rollback) and the conditions must be a wire", .{ live_mod.max_players, live_mod.max_input_players }), error.InvalidField),
        error.ProjectFailed => fail("net_simulate", "a session could not open the project or load the scene (the log above says why)", error.IoFailed),
        error.JoinFailed => fail("net_simulate", "the simulated peers could not join each other", error.IoFailed),
    };
    defer report.deinit(session.host_allocator);
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    report.writeJson(&json.writer) catch return error.OutOfMemory;
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    report.writeText(&text.writer) catch return error.OutOfMemory;
    const refusal = try allocator.dupe(u8, report.refusal orelse "");
    errdefer allocator.free(refusal);
    const report_json = try json.toOwnedSlice();
    errdefer allocator.free(report_json);
    const report_text = try text.toOwnedSlice();
    errdefer allocator.free(report_text);
    log.info("net simulate: {s}, {d} peers, {d} ticks: {s}", .{ @tagName(report.model), request.peers, report.ticks, if (report.in_sync) "in sync" else "OUT OF SYNC" });
    const clients = syncNumbers(report);
    return .{
        .corrections = clients.corrections,
        .correction_max_cm = clients.correction_max_cm,
        .correction_mean_cm = clients.correction_mean_cm,
        .client_bytes_per_second = clients.bytes_per_second,
        .interpolation_ms = clients.interpolation_ms,
        .stream_mismatches = clients.mismatches,
        .replay_mismatch_tick = report.replay_first_mismatch,
        .actions = clients.actions,
        .cues = clients.cues,
        .hits = if (report.peers.len > 0) hitsOf(report.peers[0].hits) else .{},
        .in_sync = report.in_sync,
        .ticks = report.ticks,
        .digests_compared = report.digests_compared,
        .desync_tick = if (report.desync) |found| found.tick else null,
        .rollbacks = sumRollbacks(report),
        .bytes_per_second = report.bytes_per_second,
        .refusal = refusal,
        .report_json = report_json,
        .report_text = report_text,
    };
}

const SyncNumbers = struct {
    corrections: u64 = 0,
    correction_max_cm: f64 = 0,
    correction_mean_cm: f64 = 0,
    bytes_per_second: f64 = 0,
    interpolation_ms: f64 = 0,
    mismatches: u64 = 0,
    actions: api.NetActions = .{},
    cues: api.NetCues = .{},
};

/// How the host's judge decided, as the doors tell it.
fn hitsOf(tally: shot_log.Tally) api.NetHits {
    return .{ .both = tally.both, .looked_back = tally.looked_back, .covered = tally.covered, .elsewhere = tally.elsewhere };
}

/// State sync's headline numbers over every client (the peers after the host).
fn syncNumbers(report: sim_harness.Report) SyncNumbers {
    var out = SyncNumbers{};
    if (report.model != .state_sync or report.peers.len < 2) return out;
    var weighted: f64 = 0;
    for (report.peers[1..]) |client| {
        out.corrections += client.corrections;
        out.correction_max_cm = @max(out.correction_max_cm, client.correction_max_cm);
        weighted += client.correction_mean_cm * @as(f64, @floatFromInt(client.corrections));
        out.bytes_per_second += client.bytes_received_per_second;
        out.interpolation_ms += client.interpolation_ms;
        out.mismatches += client.entries_mismatched;
        out.actions.started += client.actions_started;
        out.actions.turned_down += client.actions_turned_down;
        out.actions.confirmed += client.actions_confirmed;
        out.actions.refused += client.actions_refused;
        out.cues.shown += client.cues_shown;
        out.cues.matched += client.cues_matched;
        out.cues.late += client.cues_late;
    }
    out.cues.played = report.peers[0].cues_played;
    out.cues.dropped = report.peers[0].cues_dropped;
    out.actions.late = report.peers[0].actions_late;
    out.actions.late_max = report.peers[0].actions_late_max;
    const count: f64 = @floatFromInt(report.peers.len - 1);
    out.bytes_per_second /= count;
    out.interpolation_ms /= count;
    if (out.corrections > 0) out.correction_mean_cm = weighted / @as(f64, @floatFromInt(out.corrections));
    return out;
}

fn sumRollbacks(report: sim_harness.Report) u64 {
    var total: u64 = 0;
    for (report.peers) |peer| total += peer.rollbacks;
    return total;
}

pub fn freeSimulateResult(allocator: Allocator, result: api.NetSimulateResult) void {
    allocator.free(result.refusal);
    allocator.free(result.report_json);
    allocator.free(result.report_text);
}

/// `net_status`: the live session's numbers, or `NotSupported` with none.
pub fn status(session: *Session, allocator: Allocator) api.Error!api.NetStatus {
    const live = session.net_live orelse return fail("net_status", "no network session is live here (zigame net host or join starts one)", error.NotSupported);
    var result = try live.status(allocator);
    const stats = session.actions.stats;
    result.actions = .{
        .started = stats.started,
        .turned_down = stats.turned_down,
        .confirmed = stats.confirmed,
        .refused = stats.refused,
        .late = stats.late,
        .late_max = stats.late_max,
    };
    result.cues = .{ .played = session.cues.played };
    if (live.driver) |*driver| {
        if (driver.syncClient()) |client| {
            const cues = client.cues.stats;
            result.cues = .{ .played = cues.own, .shown = cues.shown, .matched = cues.matched, .late = cues.late };
        }
        if (driver.syncHost()) |ours| result.cues.dropped = ours.cues.stats.dropped;
    }
    return result;
}

pub fn freeStatus(allocator: Allocator, result: api.NetStatus) void {
    for (result.peers) |peer| allocator.free(peer.address);
    allocator.free(result.peers);
    allocator.free(result.address);
    allocator.free(result.ws_address);
    allocator.free(result.note);
}

/// **Host a match on this Session** (the person's: `zigame net host`). Port
/// 0 binds any free one; `net_status` says which.
pub fn host(session: *Session, port: u16, options: live_mod.Options) api.Error!void {
    if (session.net_live != null) return fail("net host", "a network session is already live here", error.NotSupported);
    if (@max(options.expected_players, options.max_players) > live_mod.maxPlayersFor(options.model orelse .lockstep)) return fail("net host", if (options.model == .state_sync)
        std.fmt.comptimePrint("state sync takes at most {d} players", .{live_mod.max_players})
    else
        live_mod.input_players_sentence, error.InvalidField);
    session.net_live = live_mod.Live.hostUdp(session.allocator, session.io, session, port, options) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => fail("net host", "this build has no UDP", error.NotSupported),
        error.BindFailed => fail("net host", "the port (or the WebSocket port) could not be bound (the log above says why)", error.IoFailed),
    };
}

/// **Serve a match** (the person's: `zigame serve`; docs/NETWORKING.md → "A
/// dedicated server"): a state-sync host with no player of its own on UDP
/// `port` (0 any free one) of the interface `bind`, for 1 … `max_players`
/// joiners who come and go, and with `ws_port` on that WebSocket port of the
/// same interface too, for a browser page (0 any free one). It opens a public
/// socket only when the person runs it, so, like hosting, it is never an MCP
/// tool; `net_status` reads it.
pub fn serve(session: *Session, bind: []const u8, port: u16, ws_port: ?u16, max_players: u8) api.Error!void {
    if (session.net_live != null) return fail("serve", "a network session is already live here", error.NotSupported);
    if (max_players < 1 or max_players > live_mod.max_players) return fail("serve", std.fmt.comptimePrint("--max-players is 1 to {d}", .{live_mod.max_players}), error.InvalidField);
    session.net_live = live_mod.Live.serveUdp(session.allocator, session.io, session, bind, port, .{ .model = .state_sync, .server = true, .expected_players = 1, .max_players = max_players, .ws_port = ws_port }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => fail("serve", "this build has no UDP", error.NotSupported),
        error.BindFailed => fail("serve", "could not bind: --bind takes an IP address of this machine (0.0.0.0 for every interface, 127.0.0.1 for this machine only) and the port (and the WebSocket port) must be free (the log above says why)", error.IoFailed),
    };
}

/// **Join a match** (the person's: `zigame net join <host:port>`).
pub fn join(session: *Session, address: []const u8, options: live_mod.Options) api.Error!void {
    if (session.net_live != null) return fail("net join", "a network session is already live here", error.NotSupported);
    session.net_live = live_mod.Live.joinUdp(session.allocator, session.io, session, address, options) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => fail("net join", "this build has no UDP", error.NotSupported),
        error.BindFailed => fail("net join", "not an ip:port or a ws://host:port URL, or no connection could be opened (the log above says why)", error.InvalidField),
    };
}

/// Leave the live session, if any, and take the game back to local input.
/// Asked from inside the match's own tick (a script's `zigame.net.leave()`,
/// a `leave_game` row, a `net_message` handler a peer drove), the driver and
/// the Live are on the stack: it is only marked, and `Session.advance`
/// leaves once `Live.advance` has returned.
pub fn leave(session: *Session) void {
    const live = session.net_live orelse return;
    if (live.advancing) {
        live.leave_requested = true;
        return;
    }
    session.net_live = null;
    live.destroy(session);
}

fn fail(what: []const u8, detail: []const u8, err: api.Error) api.Error {
    log.warn("error: {s}: {s}", .{ what, detail });
    return err;
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The `netSimulate` op: `Session.ops()` calls it through the vtable.
pub fn opNetSimulate(ctx: *anyopaque, allocator: Allocator, request: api.NetSimulateRequest) api.Error!api.NetSimulateResult {
    return simulate(from(ctx), allocator, request);
}

/// The `netStatus` op: `Session.ops()` calls it through the vtable.
pub fn opNetStatus(ctx: *anyopaque, allocator: Allocator) api.Error!api.NetStatus {
    return status(from(ctx), allocator);
}

/// Release a `net_simulate` answer.
pub fn freeNetSimulateResult(allocator: Allocator, result: api.NetSimulateResult) void {
    freeSimulateResult(allocator, result);
}

/// What the debug draw's network layers need of this session beside its world.
pub fn netView(session: *const Session) debug_draw.NetView {
    return .{ .settings = session.project.manifest().netSettings(), .shots = &session.actions.shots, .stopped = session.play_state == .stopped };
}

/// The most blows one answer lists: all that are kept.
const most_shots: u32 = shot_log.capacity;

/// `judged_shots`: how the players' last blows came out on this host, each with
/// where its player saw the target and where it stood (docs/NETWORKING.md →
/// "Fair hits"). A client is refused: it judges nobody's.
pub fn opJudgedShots(ctx: *anyopaque, allocator: Allocator, request: api.JudgedShotsRequest) api.Error![]u8 {
    const session = from(ctx);
    if (request.player > player_slot.max_players) return refuseShots("player is a slot, 1 to 16 (0: every player)", error.InvalidField);
    if (request.max < 1 or request.max > most_shots) return refuseShots(std.fmt.comptimePrint("max is 1 to {d} blows", .{most_shots}), error.InvalidField);
    if (!session.project.manifest().netSettings().fair_hits) return refuseShots("this project judges every blow where the host has the players: set net.fair_hits to true in project.json (docs/NETWORKING.md, Fair hits)", error.NotSupported);
    if (session.net_live) |live| {
        if (live.net.role == .client) return refuseShots("this is a client: the host judges, so ask there", error.NotSupported);
    }
    if (session.actions.shots.total == 0 and session.net_live == null) return refuseShots("nobody plays here: host a match, or give net_simulate a number of shots to list", error.NotSupported);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    shot_log.write(&session.actions.shots, &session.world, .{ .slot = request.player, .limit = request.max }, &text.writer) catch return error.OutOfMemory;
    return text.toOwnedSlice();
}

fn refuseShots(detail: []const u8, mapped: api.Error) api.Error {
    log.err("judged_shots: {s}", .{detail});
    return mapped;
}

/// The most things one `who_is_told` answer lists.
const most_told: u32 = 500;

/// `who_is_told`: which player is told of which `Replicated` thing by the host's
/// rules over the world as it is now, and why not of the rest (docs/NETWORKING.md
/// → "Who is told"). A client is refused: its world holds only what it was told.
pub fn opWhoIsTold(ctx: *anyopaque, allocator: Allocator, request: api.WhoIsToldRequest) api.Error![]u8 {
    const session = from(ctx);
    if (request.player > player_slot.max_players) return refuseTold("player is a slot, 1 to 16 (0: every player)", error.InvalidField);
    if (request.max < 1 or request.max > most_told) return refuseTold("max is 1 to 500 things", error.InvalidField);
    if (session.net_live) |live| {
        if (live.net.role == .client) return refuseTold("this is a client: it has only what the host told it, so ask on the host", error.NotSupported);
    }
    if (request.entity) |entity| {
        if (!session.world.isAlive(entity)) return refuseTold("its entity is gone", error.NotFound);
        if (!session.world.hasComponent(entity, components.Replicated)) return refuseTold("the entity has no Replicated: every client has what the scene file has of it, and nothing after that", error.InvalidField);
    }
    if (request.player != 0 and player_slot.playerOf(&session.world, request.player) == null) return refuseTold("nobody in the scene has that PlayerSlot", error.NotFound);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var rules = try told_view.Rules.of(arena.allocator(), &session.world, if (session.play_state == .stopped) null else session.physics, session.project.manifest().netSettings());
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    told_view.write(&rules, .{
        .slot = request.player,
        .entity = request.entity,
        .limit = request.max,
        // Sixteen players and as many reasons are long; a longer list has to be asked for.
        .chars = if (request.max > (api.WhoIsToldRequest{}).max) std.math.maxInt(usize) else answer_budget.rows_chars,
    }, &text.writer) catch return error.OutOfMemory;
    return text.toOwnedSlice();
}

/// The tool says the same sentence (`mcp/tool_args.writeRefusal`).
fn refuseTold(detail: []const u8, mapped: api.Error) api.Error {
    log.err("who_is_told: {s}", .{detail});
    return mapped;
}

/// Release a `net_status` answer.
pub fn freeNetStatus(allocator: Allocator, result: api.NetStatus) void {
    freeStatus(allocator, result);
}

/// **Host a match on this session** over UDP, and WebSocket with
/// `options.ws_port` (the person's door, `zigame net host`; docs/NETWORKING.md → "Playing over the network").
pub fn netHost(self: *Session, port: u16, options: net_live.Options) api.Error!void {
    return host(self, port, options);
}

/// **Serve a match**: a dedicated server on UDP, and on WebSocket with
/// `ws_port` (`zigame serve`).
pub fn netServe(self: *Session, bind: []const u8, port: u16, ws_port: ?u16, max_players: u8) api.Error!void {
    return serve(self, bind, port, ws_port, max_players);
}

/// **Join a match** at `address`: `ip:port` over UDP, or a `ws://` URL
/// over WebSocket (`zigame net join`).
pub fn netJoin(self: *Session, address: []const u8, options: net_live.Options) api.Error!void {
    return join(self, address, options);
}

/// Leave the live session, if any; the game takes local input again.
pub fn netLeave(self: *Session) void {
    leave(self);
}

/// The `getNetSettings` op: `Session.ops()` calls it through the vtable.
pub fn opGetNetSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    return getSettings(from(ctx), allocator);
}

/// The `setNetSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetNetSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    return setSettings(from(ctx), json);
}

/// **Whether the game itself may open the network here** (docs/PRIVACY.md →
/// "What reaches the network"). A project is a stranger's files and its
/// scripts run in the sandbox even untrusted, so a `host_game` / `join_game`
/// row or `zigame.net.host` / `join` — a bound port, a DNS lookup, datagrams
/// to any address — opens in the person's own play
/// (`Session.interactive_play`) of a project they trusted; in a run the
/// AGENT started (`Session.agent_run`) it waits for the person's yes
/// (`allow_game_network`);
/// and never in an
/// untrusted project, a play test, a replay, a simulation or another
/// headless run, which are never asked about. Leaving is always allowed; the
/// person's `zigame net host` / `join` (`host`, `join`) are their own
/// command and not asked.
pub const GameNetwork = union(enum) {
    /// The person's own play of a trusted project: it opens.
    open,
    /// The agent's run of a trusted project: it waits for the person.
    ask,
    /// Never here: the reason in words, and its short name for the trace.
    refused: struct { why: []const u8, code: []const u8 },
};

pub fn gameNetwork(session: *const Session) GameNetwork {
    if (!session.trusted) return .{ .refused = .{ .code = "untrusted", .why = "the project is not trusted, so its game may not open the network (docs/PRIVACY.md -> \"Trusting a project\")" } };
    if (session.gameflow.scratch) return .{ .refused = .{ .code = "play_test", .why = "a play test or a replay never opens the network" } };
    if (session.agent_run) return .ask;
    if (!session.interactive_play) return .{ .refused = .{ .code = "headless", .why = "only a person's own play opens the network (the editor's preview, zigame run, a packaged game), and the agent's run on their yes; never a test, a replay, a simulation or another headless session" } };
    return .open;
}

/// **Why the game itself may not open the network right now**, or null when
/// it may: `gameNetwork`'s refusal, or that the agent's run waits for the
/// person.
pub fn gameNetworkRefusal(session: *const Session) ?[]const u8 {
    return switch (gameNetwork(session)) {
        .open => null,
        .ask => "the agent started this run, so the game opens the network only on the person's yes (allow_game_network)",
        .refused => |refusal| refusal.why,
    };
}

/// **A game's request to open the network**, as the person is asked about
/// it: what it opens, in the words the agent passes to `allow_game_network`
/// unchanged (`text`), and the options the game gave, which are what opens.
pub const GameRequest = struct {
    verb: Verb,
    /// `host`: the UDP port (0 binds any free one).
    port: u16 = 0,
    address_buffer: [max_address_len]u8 = undefined,
    address_len: u8 = 0,
    options: live_mod.Options = .{},

    pub const Verb = enum { host, join };
    /// The longest `host:port` a game may ask to join: a DNS name, an IPv4
    /// or a bracketed IPv6 address with its port.
    pub const max_address_len = 64;
    pub const max_text_len = "join ".len + max_address_len;

    pub fn hosting(port: u16, options: live_mod.Options) GameRequest {
        return .{ .verb = .host, .port = port, .options = options };
    }

    /// Null for an address the person could not be shown as it is: empty,
    /// too long, or with anything but letters, digits and `.:-[]` — so a
    /// card or a CLI's prompt shows exactly what would be reached and no
    /// game can draw other words on it.
    pub fn joining(target: []const u8, options: live_mod.Options) ?GameRequest {
        if (target.len == 0 or target.len > max_address_len) return null;
        for (target) |byte| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', ':', '-', '[', ']' => {},
            else => return null,
        };
        var request: GameRequest = .{ .verb = .join, .address_len = @intCast(target.len), .options = options };
        @memcpy(request.address_buffer[0..target.len], target);
        return request;
    }

    pub fn address(self: *const GameRequest) []const u8 {
        return self.address_buffer[0..self.address_len];
    }

    /// "join 127.0.0.1:4242" or "host 4242".
    pub fn text(self: *const GameRequest, buffer: *[max_text_len]u8) []const u8 {
        return switch (self.verb) {
            .host => std.fmt.bufPrint(buffer, "host {d}", .{self.port}) catch unreachable,
            .join => std.fmt.bufPrint(buffer, "join {s}", .{self.address()}) catch unreachable,
        };
    }

    /// What the person is asked: "host a match on UDP port 4242" or "join the
    /// match at 127.0.0.1:4242".
    pub fn describe(self: *const GameRequest, buffer: []u8) []const u8 {
        return switch (self.verb) {
            .host => if (self.port == 0)
                std.fmt.bufPrint(buffer, "host a match on a free UDP port", .{}) catch buffer[0..0]
            else
                std.fmt.bufPrint(buffer, "host a match on UDP port {d}", .{self.port}) catch buffer[0..0],
            .join => std.fmt.bufPrint(buffer, "join the match at {s}", .{self.address()}) catch buffer[0..0],
        };
    }
};

/// Open what `request` names: the person's `host` / `join`. The game asked,
/// so its menus go on while the match does not run (`online_menus`).
fn openRequest(session: *Session, request: *const GameRequest) api.Error!void {
    try switch (request.verb) {
        .host => host(session, request.port, request.options),
        .join => join(session, request.address(), request.options),
    };
    session.net_live.?.keeps_menus = behaviour.of(session.project.manifest()).online_menus;
}

/// **Whether the world waits for a match** the game opened itself: the host
/// has not answered, the players are not all in, the join was refused, or it
/// is over. `Session.advance` runs the ticks then, with the world held as
/// behind a screen that pauses it (docs/NETWORKING.md -> "A game's own menus").
pub fn holdsWorld(session: *const Session) bool {
    const live = session.net_live orelse return false;
    return live.keeps_menus and !live.isRunning();
}

/// **The one door for the game's own requests** (`door` names it in the
/// log: `host_game`, `zigame.net.join`, …): opened, kept for the person's
/// answer, or refused — each written to the log and the `net_request` trace.
fn gameOpens(session: *Session, request: GameRequest, door: []const u8) bool {
    var buffer: [GameRequest.max_text_len]u8 = undefined;
    const words = request.text(&buffer);
    switch (gameNetwork(session)) {
        .open => {
            openRequest(session, &request) catch |err| {
                log.warn("{s} {s} failed: {s}", .{ door, words, @errorName(err) });
                traceRequest(session, words, "\"answer\":\"failed\"");
                return false;
            };
            traceRequest(session, words, "\"answer\":\"opened\"");
            return true;
        },
        .ask => {
            session.net_ask = request;
            log.warn("{s}: the game asks to {s} in the agent's run; nothing opened. It opens only on the person's yes: call allow_game_network with {{\"request\":\"{s}\"}}", .{ door, words, words });
            traceRequest(session, words, "\"answer\":\"asks the person\",\"call\":\"allow_game_network\"");
            return false;
        },
        .refused => |refusal| {
            log.warn("{s} {s} refused: {s}", .{ door, words, refusal.why });
            var why: [48]u8 = undefined;
            traceRequest(session, words, std.fmt.bufPrint(&why, "\"answer\":\"refused\",\"why\":\"{s}\"", .{refusal.code}) catch "\"answer\":\"refused\"");
            return false;
        },
    }
}

/// One `net_request` row: the request's words (plain characters only,
/// `GameRequest.joining`) and `fields`, JSON members.
fn traceRequest(session: *Session, words: []const u8, fields: []const u8) void {
    session.event_log.recordFmt(.net_request, null, "", "{{\"request\":\"{s}\",{s}}}", .{ words, fields });
}

/// Perform a `host_game` / `join_game` / `leave_game` reaction request raised by
/// a UI menu button or scene reaction row.
pub fn performNetRequest(session: *Session, request: components.reactions.NetRequest) void {
    switch (request.verb) {
        .none => {},
        .leave => leave(session),
        .host => {
            const port = std.fmt.parseInt(u16, request.getTarget(), 10) catch 4242;
            _ = gameOpens(session, GameRequest.hosting(port, hostGameOptions(request.getValue())), "host_game");
        },
        .join => {
            const addr = request.getTarget();
            if (addr.len == 0) return;
            const wanted = GameRequest.joining(addr, .{ .model = joinModel("join_game", request.getValue()) }) orelse {
                log.warn("join_game refused: its address is not a host:port of at most 64 letters, digits and .:-[]", .{});
                return;
            };
            _ = gameOpens(session, wanted, "join_game");
        },
    }
}

/// **`allow_game_network`: the person's yes to the request the game made in
/// the agent's run** (docs/NETWORKING.md → "When the agent's run asks"). The
/// tool asks the person before it runs (`requires_user_interaction`: the
/// editor's approval card, a terminal CLI's own prompt), and opens exactly
/// the request waiting (`Session.net_ask`), once, with the game's own
/// options — `request` must be its words unchanged ("join 127.0.0.1:4242",
/// "host 4242"), so no call opens anything the game did not ask for. Every
/// refusal is an answer in words, never an error.
pub fn allowGameNetwork(session: *Session, allocator: Allocator, request_text: []const u8) api.Error!api.GameNetworkAnswer {
    if (!session.trusted) return refuseAllow(allocator, "Nothing opened: the project is not trusted, so its game never opens the network and nobody is asked (docs/PRIVACY.md -> \"Trusting a project\").", .{});
    const waiting = session.net_ask orelse return refuseAllow(allocator, "Nothing opened: the game is not waiting to open the network in this run (a run that stopped takes its request with it). Play or step until the game's own code asks to host or join; the log and the events trace (kind net_request) name the request to pass here unchanged.", .{});
    var buffer: [GameRequest.max_text_len]u8 = undefined;
    const words = waiting.text(&buffer);
    const asked = std.mem.trim(u8, request_text, " \t\r\n");
    if (!std.mem.eql(u8, asked, words)) return refuseAllow(allocator, "Nothing opened: the game asked to {s}, not \"{s}\". Pass its request unchanged: {{\"request\":\"{s}\"}}.", .{ words, asked[0..@min(asked.len, 80)], words });
    switch (gameNetwork(session)) {
        .ask => {},
        .open, .refused => return refuseAllow(allocator, "Nothing opened: this is no longer the agent's run its game asked in.", .{}),
    }
    if (session.net_live != null) return refuseAllow(allocator, "Nothing opened: a match is already live here (net_status reads it).", .{});
    session.net_ask = null;
    var plain: [96]u8 = undefined;
    const what = waiting.describe(&plain);
    openRequest(session, &waiting) catch |err| {
        traceRequest(session, words, "\"answer\":\"failed\"");
        return refuseAllow(allocator, "The person allowed it, but the game could not {s}: {s} (the log says why).", .{ what, @errorName(err) });
    };
    traceRequest(session, words, "\"answer\":\"opened\",\"allowed\":true");
    log.info("allow_game_network: the person allowed the game to {s} in the agent's run", .{what});
    return .{ .opened = true, .text = try std.fmt.allocPrint(allocator, "Opened with the person's yes: the game is set to {s}, as its own code asked. net_status reads the match; leave_game, zigame.net.leave() or Stop ends it.", .{what}) };
}

fn refuseAllow(allocator: Allocator, comptime format: []const u8, args: anytype) api.Error!api.GameNetworkAnswer {
    return .{ .opened = false, .text = try std.fmt.allocPrint(allocator, format, args) };
}

/// The `allowGameNetwork` op: `Session.ops()` calls it through the vtable.
pub fn opAllowGameNetwork(ctx: *anyopaque, allocator: Allocator, request: []const u8) api.Error!api.GameNetworkAnswer {
    return allowGameNetwork(from(ctx), allocator, request);
}

/// Release an `allow_game_network` answer.
pub fn freeGameNetworkAnswer(allocator: Allocator, answer: api.GameNetworkAnswer) void {
    allocator.free(answer.text);
}

/// **A `host_game` row's match** from its value `"model,players"` (state sync
/// and two players by default). The players are the cap: a row's host never
/// admits anyone after the start (drop-in is `zigame.net.host`'s
/// `max_players`, docs/NETWORKING.md).
pub fn hostGameOptions(value: []const u8) live_mod.Options {
    var model: live_mod.Model = .state_sync;
    var expected: u8 = 2;
    if (value.len != 0) {
        var iter = std.mem.splitScalar(u8, value, ',');
        if (iter.next()) |model_text| {
            if (parseModel(std.mem.trim(u8, model_text, " \t"))) |parsed| model = parsed;
        }
        if (iter.next()) |players_text| {
            expected = std.fmt.parseInt(u8, std.mem.trim(u8, players_text, " \t"), 10) catch expected;
        }
    }
    return .{ .model = model, .expected_players = @max(expected, 1), .max_players = @max(expected, 1) };
}

/// **The model a join asks for**: none (empty) plays the host's, which its
/// welcome names, so a row or a script never carries the wrong one. A name
/// this build does not know plays the host's too, and the log says so (its
/// text is not echoed: it is the game's).
fn joinModel(door: []const u8, text: []const u8) ?live_mod.Model {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    return parseModel(trimmed) orelse {
        log.warn("{s}: its model is not lockstep, rollback or state_sync; it plays the host's", .{door});
        return null;
    };
}

fn parseModel(text: []const u8) ?live_mod.Model {
    if (std.mem.eql(u8, text, "lockstep")) return .lockstep;
    if (std.mem.eql(u8, text, "rollback")) return .rollback;
    if (std.mem.eql(u8, text, "state_sync")) return .state_sync;
    return null;
}

/// `zigame.net.*` Lua hook: read live network session summary.
pub fn scriptNetInfo(ctx: *anyopaque) scripting.ScriptRuntime.NetInfo {
    const self = from(ctx);
    const live = self.net_live orelse return .{};
    return .{
        .state = if (live.refused) .refused else if (live.stopped) .stopped else if (live.running) .playing else if (live.net.joining) .joining else .waiting,
        .note = live.noteText(),
        .networked = true,
        .is_host = live.net.role == .host,
        .started = live.running,
        .local_slot = if (live.net.local_slot >= 1) live.net.local_slot else 1,
        .players = live.net.playerCount(),
        .rtt_ms = live.net.worstRttMs(),
        .model = if (live.syncModel()) |known| @tagName(known) else "",
    };
}

/// `zigame.net.players()` Lua hook: fill joined remote peers.
pub fn scriptNetPeers(ctx: *anyopaque, out: []scripting.ScriptRuntime.NetPeerRow) usize {
    const self = from(ctx);
    const live = self.net_live orelse return 0;
    var count: usize = 0;
    for (live.net.peers.items) |*peer| {
        if (!peer.joined or count >= out.len) continue;
        out[count] = .{
            .peer = peer.id,
            .slot = peer.slot,
            .rtt_ms = if (peer.pongs > 0) peer.rtt_ms else peer.channel.rtt_ms,
        };
        count += 1;
    }
    return count;
}

/// `zigame.net.send` / `broadcast` Lua hook (`target_slot == 0` broadcasts).
pub fn scriptNetSend(ctx: *anyopaque, target_slot: u8, topic: []const u8, data: []const u8) bool {
    const self = from(ctx);
    const live = self.net_live orelse return false;
    live.net.sendCustom(target_slot, topic, data) catch return false;
    return true;
}

/// `zigame.net.host(port, opts)` Lua hook: true once hosting (in the
/// agent's run, false while the request waits for the person).
pub fn scriptNetHost(ctx: *anyopaque, port: u16, model_text: []const u8, expected: u8, max_players: u8) bool {
    const model = parseModel(model_text) orelse .state_sync;
    return gameOpens(from(ctx), GameRequest.hosting(port, .{
        .model = model,
        .expected_players = @max(expected, 1),
        .max_players = max_players,
    }), "zigame.net.host");
}

/// `zigame.net.join(address, opts)` Lua hook: true once joining (in the
/// agent's run, false while the request waits for the person).
pub fn scriptNetJoin(ctx: *anyopaque, address: []const u8, model_text: []const u8) bool {
    const wanted = GameRequest.joining(address, .{ .model = joinModel("zigame.net.join", model_text) }) orelse {
        log.warn("zigame.net.join refused: its address is not a host:port of at most 64 letters, digits and .:-[]", .{});
        return false;
    };
    return gameOpens(from(ctx), wanted, "zigame.net.join");
}

/// `zigame.net.leave()` Lua hook.
pub fn scriptNetLeave(ctx: *anyopaque) void {
    leave(from(ctx));
}
