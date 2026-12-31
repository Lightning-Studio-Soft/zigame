//! **A live networked session on a real Session** (docs/NETWORKING.md →
//! "Playing over the network"): what `zigame net host` and `zigame net join`
//! put on a `Session` — a `NetSession` over a transport (UDP live; the
//! simulated network in the tests), the shared `Driver` once the match has
//! started, and the frame loop a host calls once per display frame through
//! `Session.advance`. The local machine's own input is what its keyboard,
//! controllers and injections put into **slot 1's snapshot**; it goes out as
//! the frame of whatever slot the host assigned this peer.
//!
//! The host starts the match when `expected_players` have joined; a client
//! ticks nothing until the host's `start`. A peer leaving or the host going
//! away ends the ticking (`stopped`), never the game window — the person
//! reads `net_status` (or the pill) and decides.
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const harness = @import("../harness/harness.zig");
const transport_mod = @import("transport.zig");
const udp_mod = @import("udp.zig");
const ws_mod = @import("ws.zig");
const ws_handshake = @import("ws_handshake.zig");
const session_mod = @import("session.zig");
const channel_mod = @import("channel.zig");
const about_mod = @import("about.zig");
const turned_away = @import("turned_away.zig");
const driver_mod = @import("driver.zig");
const lockstep_mod = @import("lockstep.zig");
const game_id = @import("game_id.zig");
const edit_sync_mod = @import("../procgen/edit_sync.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const ragdoll_mod = @import("../components/ragdoll.zig");
const components = @import("../components/mod.zig");
const server_mod = @import("server.zig");
const bot_mod = @import("bot.zig");
const input_frame_mod = @import("input_frame.zig");
const listen_address = @import("../util/listen_address.zig");

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Transport = transport_mod.Transport;
const Address = transport_mod.Address;
const NetSession = session_mod.NetSession;
const Driver = driver_mod.Driver;
pub const Model = driver_mod.Model;

/// How often a side whose frame waits for seconds says that it is there
/// (`Live.stillHere`): it sends nothing else, and one of these may be lost.
pub const still_here_ms: u64 = 250;
/// For how long it says so at the most. A driver that is not done by then may
/// never be, and the others wait for nobody for ever.
pub const still_here_most_ms: u64 = 60_000;

/// Ticks one display frame may run at most, so a stall on the host's side
/// does not become a burst afterwards.
pub const max_ticks_per_frame: u32 = 4;
/// A digest line in the log every this many ticks (five seconds).
pub const digest_log_ticks: u64 = 300;
/// A join with no answer this long says so. Nobody is there, a firewall is in
/// between, or the host's copy of the game is another one, made with a zigame
/// before 1.1.0: that one drops the join without a word, where a later one
/// says which version it has (`session.answerOther`).
pub const no_answer_ms: f64 = 10_000;
/// What the log adds, for the people who make the game, when two copies of it
/// cannot play together.
const copies_hint = "every side needs the same project.json (its name aside), the same open scene and the same zigame";

/// `turned_away.Told`'s number for a joiner on another sync model, past every
/// `about_mod.Other.answer`.
const another_model = std.math.maxInt(u8);
/// Custom messages handed to the scripts in one frame at most; the rest wait
/// for the next (session.zig's `InboxLimit` bounds how many can wait), so
/// a lobby's backlog never lands in Lua all at once.
pub const max_custom_per_frame: u32 = 64;

/// The most players a state-sync match takes (a session's slots).
pub const max_players: u8 = session_mod.max_peers;
/// The most a lockstep or rollback match takes: their input message speaks
/// of eight slots (`input_wire.max_slots`).
pub const max_input_players: u8 = @intCast(lockstep_mod.max_players);
/// What a door says when a lockstep or rollback match asks for more.
pub const input_players_sentence = std.fmt.comptimePrint("lockstep and rollback take at most {d} players (their input message speaks of {d} slots); state sync takes up to {d}", .{ max_input_players, max_input_players, max_players });

/// The most players a match of `model` takes.
pub fn maxPlayersFor(model: Model) u8 {
    return if (model == .state_sync) max_players else max_input_players;
}

/// A model byte from the wire (`session.wireModel`), or null for 0 and any
/// byte this build does not know.
pub fn modelFromWire(code: u8) ?Model {
    return switch (code) {
        1 => .lockstep,
        2 => .rollback,
        3 => .state_sync,
        else => null,
    };
}

pub const Role = session_mod.Role;

pub const Options = struct {
    /// The sync model. A host plays this one (null: lockstep). A joiner that
    /// names one says so in its hello and a host on another refuses it; a
    /// joiner that names none (null) plays the host's, which the host's
    /// welcome names — so a join line or link need not carry it.
    model: ?Model = null,
    /// Host: start once this many players (the host included) have joined.
    expected_players: u8 = 2,
    /// Host: maximum players allowed in the lobby (0 = `expected_players`).
    /// Setting `max_players > expected_players` lets late joiners enter a running
    /// `state_sync` match after it starts.
    max_players: u8 = 0,
    /// Lockstep: the input delay in its ticks; null picks one from the
    /// host's measured RTT at start. The HOST's is the match's (it travels
    /// with `start`); a client's is not used. Rollback: null follows the RTT
    /// throughout.
    input_delay: ?u32 = null,
    digest_interval: u32 = lockstep_mod.default_digest_interval,
    /// State sync's knobs (`input_delay` above wins when set).
    sync: @import("state_sync.zig").Options = .{},
    /// Host: also take WebSocket joiners (a browser page, or a `ws://` join)
    /// on this TCP port, 0 for any free one; null takes UDP joiners only.
    ws_port: ?u16 = null,
    /// Host: **a dedicated server** (`server.zig`): state sync with no
    /// player of its own, started at once, every slot 1 … `max_players` a
    /// joiner's, players dropping in and out.
    server: bool = false,
    /// Join: play as a bot, a random walk over the input map from this seed
    /// (`bot.zig`), instead of this machine's keys and pads.
    bot_seed: ?u64 = null,
};

pub const CreateError = error{
    OutOfMemory,
    /// The address could not be parsed, or the socket could not bind.
    BindFailed,
    /// This build has no UDP (single-threaded).
    Unavailable,
};

pub const Live = struct {
    allocator: Allocator,
    io: std.Io,
    /// The UDP socket when this side opened one (destroyed with the driver).
    udp: ?*udp_mod.Udp,
    /// The WebSocket transport when this side opened one (a host's listener
    /// with `ws_port`, a joiner's connection); destroyed here.
    ws: ?*ws_mod.Ws = null,
    /// A host's mux over `udp` and `ws` (freed here).
    mux: ?*transport_mod.Mux = null,
    net: NetSession,
    options: Options,
    driver: ?Driver = null,
    /// Procgen world edit sync, one for each `Planet` and `TerrainVolume` of the open
    /// scenes, the lowest entity id first: voxel digs stay ordered across peers.
    edits: std.ArrayList(edit_sync_mod.EditSync) = .empty,
    /// The registry's revision when `edits` was last made from it.
    edit_revision: u32 = 0,
    /// Real milliseconds since creation (`advance` accumulates them).
    now_ms: f64 = 0,
    /// When `stillHere` last said so, by its caller's clock.
    still_here_at: ?u64 = null,
    /// When it first did since the last `advance`, by the same clock.
    halted_at: ?u64 = null,
    /// Fixed steps owed to real time, in ticks.
    ticks_owed: f64 = 0,
    /// The match has started and the driver is running.
    running: bool = false,
    /// Ticking has ended: a peer left, the host is gone, or the join was refused.
    stopped: bool = false,
    /// The host refused the join (`noteText` says why).
    refused: bool = false,
    /// While this match does not run, the game's menus go on and its world
    /// waits: what a match the game itself opened does (`net_ops.holdsWorld`).
    keeps_menus: bool = false,
    /// Inside `advance`: the driver, the net session and this Live are on the
    /// stack, under the tick that runs the scripts and the reaction rows.
    advancing: bool = false,
    /// A leave asked while `advancing` (`zigame.net.leave()`, a `leave_game`
    /// row, a peer's message handler): `Session.advance` performs it once
    /// `advance` has returned (`net_ops.leave`), never under the driver.
    leave_requested: bool = false,
    /// Stop ended the run this match belongs to (`play_ops.opSetPlayState`).
    run_ended: bool = false,
    /// Why, in a few words, for the status.
    note: [about_mod.max_words]u8 = @splat(0),
    note_len: u8 = 0,
    /// The joiners this host was told it turned away.
    turned_away: turned_away.Told = .{},
    /// The desync line was logged (once).
    desync_said: bool = false,
    /// The no-answer line was logged (once).
    no_answer_said: bool = false,
    /// The tick of the last digest line, and the digest it named.
    last_logged: u64 = 0,
    logged_digest: u64 = 0,
    /// When the match started (`now_ms`) and the bytes sent by then, for the
    /// log's bytes a second.
    started_ms: f64 = 0,
    started_bytes: u64 = 0,
    started_received: u64 = 0,
    /// A dedicated server's slots and tick times (`Options.server`).
    server: ?*server_mod.Server = null,
    /// A bot's hands (`Options.bot_seed`).
    bot: ?bot_mod.Walk = null,
    /// What the bot holds, and this slot's frame: as many pages as the
    /// map's frames have (`localFrame`).
    walked: input_frame_mod.Frames(1) = .{},
    local: input_frame_mod.Frames(1) = .{},

    /// Host on `transport` (the caller keeps the transport alive; `udp` is
    /// destroyed here when given). A provider, alone or in a Mux, is polled
    /// here and closed after goodbye. Its storage belongs to the caller.
    pub fn host(allocator: Allocator, io: std.Io, session: *Session, transport: Transport, udp: ?*udp_mod.Udp, options: Options) error{OutOfMemory}!*Live {
        const self = try allocator.create(Live);
        errdefer allocator.destroy(self);
        // `net_ops.host` refuses more in words; a caller past it is held to it.
        // A server is state sync whatever the caller said.
        const model: Model = if (options.server) .state_sync else options.model orelse .lockstep;
        const asked = @max(options.max_players, @max(options.expected_players, 1));
        const cap = @min(asked, maxPlayersFor(model));
        if (cap < asked) log.warn("net: {s}: hosting for {d}", .{ input_players_sentence, cap });
        self.* = .{
            .allocator = allocator,
            .io = io,
            .udp = udp,
            .net = if (options.server) NetSession.serve(allocator, transport, gameId(session), cap) else NetSession.host(allocator, transport, gameId(session), cap),
            .options = options,
        };
        self.options.model = model;
        if (options.server) self.server = try server_mod.Server.create(allocator);
        // A joiner on another model is turned away at its hello; one that
        // names none is told this one in its welcome.
        self.net.model = session_mod.wireModel(model);
        self.net.about = .of(session.project.manifest());
        return self;
    }

    /// Join the host at `address` over `transport`. For a provider use this
    /// end's handle for the host. Lifetime is the same as for `host`.
    pub fn join(allocator: Allocator, io: std.Io, session: *Session, transport: Transport, udp: ?*udp_mod.Udp, address: Address, options: Options) error{OutOfMemory}!*Live {
        const self = try allocator.create(Live);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .udp = udp,
            .net = try NetSession.join(allocator, transport, gameId(session), address),
            .options = options,
            .bot = if (options.bot_seed) |seed| bot_mod.Walk.init(seed, bot_mod.default_rate) else null,
        };
        // The hello names it, and a host on another model refuses the join;
        // naming none (0), this side plays the host's.
        self.net.model = if (options.model) |model| session_mod.wireModel(model) else 0;
        self.net.about = .of(session.project.manifest());
        return self;
    }

    /// The sync model this side plays: a host's always; a joiner's once it
    /// named one or the host's welcome named the host's (null before).
    pub fn syncModel(self: *const Live) ?Model {
        return self.options.model;
    }

    /// `syncModel` in words: its name, or "the host's model" while a joiner
    /// that named none waits for the welcome.
    pub fn modelText(self: *const Live) []const u8 {
        return if (self.options.model) |known| @tagName(known) else "the host's model";
    }

    /// Host on a UDP port of this machine (0 for any free one), and with
    /// `options.ws_port` on a WebSocket port too: both kinds of joiner come
    /// into the one match through a `transport.Mux`.
    pub fn hostUdp(allocator: Allocator, io: std.Io, session: *Session, port: u16, options: Options) CreateError!*Live {
        const self = try hostOn(allocator, io, session, listen_address.forMatch(port, builtin.is_test), options);
        const at = self.udp.?.localAddress();
        if (self.wsAddress()) |ws_at| {
            log.info("net: hosting on {f} and ws://{f} ({s}, {d} players)", .{ at, ws_at, self.modelText(), options.expected_players });
        } else {
            log.info("net: hosting on {f} ({s}, {d} players)", .{ at, self.modelText(), options.expected_players });
        }
        return self;
    }

    /// **A dedicated server** on UDP `port` of the interface `bind` (an IP
    /// literal: `0.0.0.0` every one, `127.0.0.1` this machine only), for
    /// `max_players` joiners (`Options.server`), and with `options.ws_port`
    /// on that WebSocket port of the same interface too (a page joins there).
    pub fn serveUdp(allocator: Allocator, io: std.Io, session: *Session, bind: []const u8, port: u16, options: Options) CreateError!*Live {
        const at = std.Io.net.IpAddress.parse(bind, port) catch return error.BindFailed;
        var serving = options;
        serving.server = true;
        return hostOn(allocator, io, session, at, serving);
    }

    /// Host on UDP at `at`, and with `options.ws_port` on that WebSocket
    /// port of the same interface, the two through one `transport.Mux`.
    fn hostOn(allocator: Allocator, io: std.Io, session: *Session, at: std.Io.net.IpAddress, options: Options) CreateError!*Live {
        const socket = udp_mod.Udp.bind(allocator, at) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unavailable => return error.Unavailable,
            else => return error.BindFailed,
        };
        errdefer socket.destroy();
        const ws_port = options.ws_port orelse return host(allocator, io, session, socket.transport(), socket, options);
        var ws_at = at;
        ws_at.setPort(ws_port);
        const listener = ws_mod.Ws.listen(allocator, ws_at) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unavailable => return error.Unavailable,
            else => return error.BindFailed,
        };
        errdefer listener.destroy();
        const mux = try allocator.create(transport_mod.Mux);
        errdefer allocator.destroy(mux);
        mux.* = .init(&.{ socket.transport(), listener.transport() });
        const self = try host(allocator, io, session, mux.transport(), socket, options);
        self.ws = listener;
        self.mux = mux;
        return self;
    }

    /// Resolve `"ip:port"`, `"[ipv6]:port"`, `"localhost:port"`, or `"hostname:port"`.
    pub fn resolveAddress(io: std.Io, host_text: []const u8) error{BindFailed}!std.Io.net.IpAddress {
        if (std.Io.net.IpAddress.parseLiteral(host_text)) |literal| return literal else |_| {}
        const colon = std.mem.lastIndexOfScalar(u8, host_text, ':') orelse return error.BindFailed;
        const host_part = host_text[0..colon];
        const port_part = host_text[colon + 1 ..];
        if (host_part.len == 0 or port_part.len == 0) return error.BindFailed;
        const port = std.fmt.parseInt(u16, port_part, 10) catch return error.BindFailed;
        if (std.ascii.eqlIgnoreCase(host_part, "localhost")) {
            return .{ .ip4 = .loopback(port) };
        }
        if (comptime builtin.cpu.arch.isWasm()) return error.BindFailed;
        const host_name = std.Io.net.HostName.init(host_part) catch return error.BindFailed;
        var results_buf: [16]std.Io.net.HostName.LookupResult = undefined;
        var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&results_buf);
        host_name.lookup(io, &queue, .{ .port = port }) catch return error.BindFailed;
        var fallback_ip6: ?std.Io.net.IpAddress = null;
        while (queue.getOne(io)) |item| {
            switch (item) {
                .address => |addr| switch (addr) {
                    .ip4 => return addr,
                    .ip6 => if (fallback_ip6 == null) {
                        fallback_ip6 = addr;
                    },
                },
                .canonical_name => {},
            }
        } else |_| {}
        return fallback_ip6 orelse error.BindFailed;
    }

    /// Join the host at `host_text`: `ip:port` or `hostname:port` over UDP,
    /// or a `ws://host:port[/path]` URL over WebSocket (`joinWs`).
    pub fn joinUdp(allocator: Allocator, io: std.Io, session: *Session, host_text: []const u8, options: Options) CreateError!*Live {
        if (ws_handshake.isWebSocketUrl(host_text)) return joinWs(allocator, io, session, host_text, options);
        const address = try resolveAddress(io, host_text);
        const socket = udp_mod.Udp.bind(allocator, listen_address.forMatch(0, builtin.is_test)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unavailable => return error.Unavailable,
            else => return error.BindFailed,
        };
        errdefer socket.destroy();
        const self = try join(allocator, io, session, socket.transport(), socket, .{ .ip = address }, options);
        log.info("net: joining {s} ({s})", .{ host_text, self.modelText() });
        return self;
    }

    /// Join the host at a `ws://` URL over WebSocket. `wss://` is the
    /// browser's, through a proxy that ends the TLS: natively, join the
    /// host's own `ws://` address.
    pub fn joinWs(allocator: Allocator, io: std.Io, session: *Session, url_text: []const u8, options: Options) CreateError!*Live {
        const url = ws_handshake.parseUrl(url_text) catch {
            log.warn("net: {s} is not a ws://host:port URL", .{url_text});
            return error.BindFailed;
        };
        if (url.secure) {
            log.warn("net: wss:// is for a browser page behind a TLS proxy; natively, join the host's ws:// address", .{});
            return error.BindFailed;
        }
        var text: [300]u8 = undefined;
        const host_port = (if (std.mem.indexOfScalar(u8, url.host, ':') != null)
            std.fmt.bufPrint(&text, "[{s}]:{d}", .{ url.host, url.port })
        else
            std.fmt.bufPrint(&text, "{s}:{d}", .{ url.host, url.port })) catch return error.BindFailed;
        const address = try resolveAddress(io, host_port);
        const socket = ws_mod.Ws.connect(allocator, address, url.authority, url.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unavailable => return error.Unavailable,
            else => return error.BindFailed,
        };
        errdefer socket.destroy();
        const self = try join(allocator, io, session, socket.transport(), null, .{ .ws = address }, options);
        self.ws = socket;
        log.info("net: joining {s} over WebSocket ({s})", .{ url_text, self.modelText() });
        return self;
    }

    /// **What this machine's slot presses in this tick**: the bot's walk, or
    /// the keys and pads through the map, as many pages as the map's frames
    /// have (sized again only when the map changes them). Read once a tick
    /// that real time owes, a wait included, so a tap and a hold are as long
    /// on a fast screen as on a slow one; the last one again without a tick.
    fn localFrame(self: *Live, session: *Session, run_tick: bool) []const input_frame_mod.InputFrame {
        const pages = input_frame_mod.Shape.of(&session.input_map).network().pages();
        if (self.local.pages != pages) {
            self.walked.widen(self.allocator, pages) catch {};
            self.local.widen(self.allocator, pages) catch {};
        }
        const local = self.local.at(0);
        if (!run_tick) return local;
        if (self.bot) |*walk| {
            const walked = self.walked.at(0);
            walk.step(&session.input_map, walked);
            @memcpy(local[0..@min(local.len, walked.len)], walked[0..@min(local.len, walked.len)]);
        } else session.captureInputPages(1, local);
        return local;
    }

    /// Leave the session and free everything. `session` is the one driven.
    pub fn destroy(self: *Live, session: *Session) void {
        self.net.leave(self.netNow());
        self.net.transport.close();
        self.dropEdits();
        self.edits.deinit(self.allocator);
        if (self.driver) |*driver| driver.deinit(session);
        if (self.server) |server| server.destroy();
        session.useLocalInput();
        ragdoll_mod.leaveAll(&session.world);
        self.net.deinit();
        if (self.udp) |socket| socket.destroy();
        if (self.ws) |socket| socket.destroy();
        if (self.mux) |mux| self.allocator.destroy(mux);
        self.walked.deinit();
        self.local.deinit();
        self.allocator.destroy(self);
    }

    /// The game's identity on the wire (`game_id.zig`: the manifest without
    /// its name, and the open scene).
    fn gameId(session: *Session) u64 {
        return game_id.compute(session.allocator, session.io, session.project.root, session.scene_path orelse session.project.defaultScenePath());
    }

    fn say(self: *Live, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.note, format, args) catch &self.note;
        self.note_len = @intCast(text.len);
    }

    /// What the status says about the state, in a few words. A player reads
    /// them (a page, the editor, a game's own screen through
    /// `zigame.net.note()`).
    pub fn noteText(self: *const Live) []const u8 {
        return self.note[0..self.note_len];
    }

    /// What the people who make the game should know of a match that runs, for
    /// the status alone: no player can do anything about it.
    fn makersNote(self: *const Live) ?[]const u8 {
        if (self.stopped) return null;
        const driver = if (self.driver) |*running| running else return null;
        // A rollback match some tick of which could not be saved.
        if (driver.refusal().len > 0) return driver.refusal();
        // State sync, with more in the game than its host keeps apart.
        return driver.leftOver();
    }

    /// The net session's clock: this match's milliseconds, from 1. Its
    /// timers take 0 for "never", and a page's first frame is 0 s long: from
    /// 0, that frame's hello did not count as sent, and the next frame sent a
    /// second one, which the host refused as already joined. Whoever asks the
    /// session to send between two frames passes this too: by any other clock
    /// it takes a player just heard for one long gone.
    pub fn netNow(self: *const Live) u64 {
        return 1 + @as(u64, @intFromFloat(@max(self.now_ms, 0)));
    }

    /// **A frame of this side waits for seconds** (a graphics driver that is
    /// slow, docs/RENDERING.md -> "Spikes"), and whoever waits calls this again
    /// and again: the others hear every `still_here_ms` that it is there, or
    /// they would drop it for its silence. The match itself stands still, its
    /// clock too, so `real_ms` is one that goes on.
    pub fn stillHere(self: *Live, real_ms: u64) void {
        const halted_at = self.halted_at orelse real_ms;
        self.halted_at = halted_at;
        if (real_ms -| halted_at >= still_here_most_ms) return;
        if (self.still_here_at) |last| if (real_ms -| last < still_here_ms) return;
        self.still_here_at = real_ms;
        self.net.stillHere();
    }

    /// **One display frame** (`Session.advance` calls it when a live session
    /// is on): pump the wire, settle the handshake, then run the ticks real
    /// time owes through the driver. Answers the ticks run.
    pub fn advance(self: *Live, session: *Session, real_seconds: f64) u32 {
        // What still arrives would put the match into the scene that is open
        // again. A program that stops for a file changed on disk plays by now,
        // and a level the match itself loaded is no Stop.
        if (self.run_ended and session.play_state == .stopped) {
            log.info("net: the game was stopped, so this side leaves the match", .{});
            self.leave_requested = true;
            return 0;
        }
        self.run_ended = false;
        self.halted_at = null;
        self.advancing = true;
        defer self.advancing = false;
        self.now_ms += real_seconds * 1000;
        const now_ms = self.netNow();
        self.net.setTick(if (self.driver) |*driver| driver.nextTick() else 0);
        // A script can flush edits again within this frame. Only the
        // frame boundary polls the provider and fills its bounded queue.
        self.net.transport.poll();
        self.net.update(now_ms) catch |err| {
            log.warn("net: update failed ({s})", .{@errorName(err)});
        };
        self.ensureEditSync(session);
        if (self.server) |server| {
            // Before a leave is heard of: that clears its slot in this world.
            if (self.driver) |*driver| server.follow(session, driver, &self.net) catch |err| log.warn("net: server: {s}", .{@errorName(err)});
        }
        self.settle(session, now_ms);
        self.pumpSideChannels(session, now_ms);
        if (self.net.joining and !self.no_answer_said and self.now_ms >= no_answer_ms) {
            self.no_answer_said = true;
            log.warn("net: no answer from the host after {d:.0} s: is it running and reachable (a firewall?), and is its copy of the game as new as this one? One made with a zigame before 1.1.0 that is not the same as this one cannot say so; " ++ copies_hint, .{no_answer_ms / 1000});
            self.say("no answer from the host: it is off, out of reach, or has an older version of the game (ask them to update it)", .{});
        }
        if (!self.running or self.stopped) {
            self.ticks_owed = 0;
            return 0;
        }
        const driver = &(self.driver orelse return 0);
        self.ticks_owed += real_seconds * 60.0;
        var ran: u32 = 0;
        var frames: u32 = 0;
        // Every frame runs the driver's loop at least once (the wire and the
        // bookkeeping), and one tick per 1/60 s owed, capped.
        while (frames == 0 or (self.ticks_owed >= 1.0 and frames < max_ticks_per_frame)) : (frames += 1) {
            const run_tick = self.ticks_owed >= 1.0 and session.play_state != .stopped;
            const local = self.localFrame(session, run_tick);
            const began = if (self.server != null) std.Io.Timestamp.now(self.io, .awake).nanoseconds else 0;
            const stepped = driver.frameWith(session, local, run_tick) catch |err| {
                log.warn("net: frame failed ({s})", .{@errorName(err)});
                return ran;
            };
            if (run_tick) self.ticks_owed -= 1.0;
            if (stepped) {
                if (self.server) |server| {
                    const took = std.Io.Timestamp.now(self.io, .awake).nanoseconds - began;
                    server.afterTick(session, @intCast(@divTrunc(@max(took, 0), std.time.ns_per_us))) catch |err| log.warn("net: server: {s}", .{@errorName(err)});
                }
                ran += 1;
                self.logDigest(session, driver);
            }
            if (!run_tick) break;
            // The tick asked to leave: no further tick runs on this match.
            if (self.leave_requested) break;
        }
        if (self.ticks_owed > max_ticks_per_frame) self.ticks_owed = max_ticks_per_frame;
        if (driver.desync()) |found| {
            if (!self.desync_said) {
                self.desync_said = true;
                log.warn("net: DESYNC at tick {d}: mine {x:0>16}, player {d} says {x:0>16}", .{ found.tick, found.mine, found.peer, found.theirs });
                if (self.otherEngine()) |engines| {
                    log.warn("net: this side runs zigame {s} and another one {f}: the same game can play out differently on two of them; run the older side on the newer one", .{ engines.mine, engines.theirs });
                    self.say("desync at tick {d}: this side runs zigame {s} and another one {f}: update the older one", .{ found.tick, engines.mine, engines.theirs });
                } else {
                    self.say("desync at tick {d}", .{found.tick});
                }
            }
        }
        return ran;
    }

    /// **A line every five seconds of ticks**, so two terminals side by side
    /// show the same digest at the same tick (the live drive's evidence): the
    /// state at a whole multiple of `digest_log_ticks` and at no other (until
    /// 2026-10-02 a frame of several steps logged at 302, a digest the other
    /// side never printed), with no guess in it. A rollback match says it a few
    /// ticks later, when that is certain.
    fn logDigest(self: *Live, session: *Session, driver: *const Driver) void {
        const next = driver.nextTick();
        const tick = next - next % digest_log_ticks;
        if (tick == 0 or tick == self.last_logged) return;
        const digest = driver.settledDigest(session, tick) orelse return;
        self.last_logged = tick;
        self.logged_digest = digest;
        const stats = driver.stats();
        if (driver.syncModel() == .state_sync) {
            // A client's world is a view (its digest is not the host's): its
            // line says how well it predicts instead.
            log.info("net: tick {d} digest {x:0>16} (state sync: {d} snapshots, {d} late inputs, corrections {d} max {d:.2} cm mean {d:.2} cm, interpolation {d:.0} ms, rtt {d:.0} ms)", .{ tick, digest, stats.sync.snapshots_sent + stats.sync.snapshots_received, stats.sync.late_inputs, stats.sync.corrections, stats.sync.correction_max_cm, stats.sync.correctionMeanCm(), stats.sync.interpolationMs(), self.net.worstRttMs() });
        } else {
            log.info("net: tick {d} digest {x:0>16} ({d} rollbacks, {d} stalls, rtt {d:.0} ms, {d:.0} bytes/s sent)", .{ tick, digest, stats.rollbacks, stats.stalls, self.net.worstRttMs(), self.bytesPerSecond() });
        }
    }

    /// Lazily attach an `EditSync` (state sync only) to each of the scene's worlds
    /// (`Planet`, `TerrainVolume`), the lowest entity id first.
    pub fn ensureEditSync(self: *Live, session: *Session) void {
        procgen_ops.syncInstancesForNet(session);
        // Only state sync orders edits through the host. Under lockstep and
        // rollback every side's script makes the edit on its own tick, so
        // nothing goes on the wire (docs/NETWORKING.md).
        if (self.options.model != .state_sync) return;
        const registry = &session.procgen.registry;
        if (registry.revision == self.edit_revision and !self.isAnyAnew(session)) return;
        var worlds: std.ArrayList(edit_sync_mod.EditSync) = .empty;
        // Without the memory, none for now and another try on the next frame: the old ones
        // may be of worlds that are gone, and one left out would be taken for another.
        worlds.ensureTotalCapacity(self.allocator, registry.count()) catch return self.dropEdits();
        self.edit_revision = registry.revision;
        var it = registry.iterator();
        while (it.next()) |entry| {
            const instance = entry.*;
            var world = edit_sync_mod.EditSync.init(
                self.allocator,
                &self.net,
                edit_sync_mod.shapeOf(&instance.world),
                edit_sync_mod.ChunkWorldSink.of(&instance.world),
            );
            world.local = instance.entity;
            world.serial = instance.serial;
            world.is_anew = true;
            world.entity = self.numberOnHost(world.local);
            world.resets = instance.world.log_resets;
            // Still the very world an old one was made on: any other one, and one made anew for
            // its entity, has another serial, even where it took the freed one's address.
            for (self.edits.items) |*old| {
                if (old.serial != world.serial) continue;
                old.is_anew = old.is_anew or old.entity != world.entity or old.resets != world.resets;
                old.entity = world.entity;
                old.resets = world.resets;
                std.mem.swap(edit_sync_mod.EditSync, old, &world);
            }
            worlds.appendAssumeCapacity(world);
        }
        self.nameWorlds(session, worlds.items);
        self.dropEdits();
        self.edits.deinit(self.allocator);
        self.edits = worlds;
    }

    /// Whether the log of a world that is known here was put back since (a level started
    /// again, a save loaded), or the host has it under another number (it took over what a
    /// player's action had made).
    fn isAnyAnew(self: *Live, session: *Session) bool {
        for (self.edits.items) |*world| {
            const instance = session.procgen.registry.get(world.local) orelse continue;
            if (world.resets != instance.world.log_resets or world.entity != self.numberOnHost(world.local)) return true;
        }
        return false;
    }

    fn dropEdits(self: *Live) void {
        for (self.edits.items) |*world| world.deinit();
        self.edits.clearRetainingCapacity();
    }

    /// What each world's messages say of it beside its number and shape.
    fn nameWorlds(_: *const Live, session: *Session, worlds: []edit_sync_mod.EditSync) void {
        // The same order on every side: a hash map's is not.
        std.mem.sort(edit_sync_mod.EditSync, worlds, {}, isLowerWorld);
        for (worlds, 0..) |*world, index| {
            const was_alone = world.alone;
            world.alone = !session.world.hasComponent(world.local, components.Replicated);
            for (worlds, 0..) |*other, place| {
                if (place != index and other.shape == world.shape) world.alone = false;
            }
            // While there was another like it, what was said of it may have reached nobody.
            if (world.alone and !was_alone) world.is_anew = true;
        }
    }

    fn isLowerWorld(_: void, left: edit_sync_mod.EditSync, right: edit_sync_mod.EditSync) bool {
        return left.entity < right.entity;
    }

    /// The number the host has for `entity`. A client that had the number of a thing the
    /// host sent for something of its own gave that thing another.
    fn numberOnHost(self: *Live, entity: api.Entity) api.Entity {
        const driver = if (self.driver) |*driver| driver else return entity;
        const client = driver.syncClient() orelse return entity;
        return client.numberOnHost(entity);
    }

    /// What orders the edits of `entity`'s world, or null when they stay on this side.
    pub fn editsOf(self: *Live, entity: api.Entity) ?*edit_sync_mod.EditSync {
        for (self.edits.items) |*world| {
            if (world.local == entity) return world;
        }
        return null;
    }

    /// Pump custom game messages (`zigame.on("net_message")`) and procgen `EditSync`.
    fn pumpSideChannels(self: *Live, session: *Session, now_ms: u64) void {
        if (self.edits.items.len > 0) {
            edit_sync_mod.pumpWorlds(self.edits.items, now_ms) catch {};
            var changed = false;
            for (self.edits.items) |*world| {
                if (!world.isChanged()) continue;
                const instance = session.procgen.registry.get(world.local) orelse continue;
                instance.edits_dirty = true;
                changed = true;
            }
            if (changed) procgen_ops.syncPhysicsForNet(session);
        } else {
            // No world here takes edits: what a peer sent for one is dropped,
            // never kept for a reader that will not come.
            while (self.net.nextEditMessage()) |_| {}
        }
        // Wait until the first simulation tick has run `on_start` so early RPCs
        // from faster peers are not dropped before scripts subscribe to `"net_message"`.
        if (self.running and session.frame > 0) {
            if (session.scripts) |scripts| {
                var handed: u32 = 0;
                while (handed < max_custom_per_frame) : (handed += 1) {
                    const msg = self.net.nextCustomMessage() orelse break;
                    if (msg.bytes.len < 3) continue;
                    const topic_len: usize = msg.bytes[2];
                    if (3 + topic_len > msg.bytes.len) continue;
                    const topic = msg.bytes[3 .. 3 + topic_len];
                    const data = msg.bytes[3 + topic_len ..];
                    scripts.queueNetMessage(msg.slot, msg.peer, topic, data);
                }
            } else {
                // No scripts, no reader.
                while (self.net.nextCustomMessage()) |_| {}
            }
        }
    }

    /// The handshake's events: the host starts when everyone is in, a client
    /// starts on the host's word, and a leave ends the ticking (or drops a single
    /// link on a running `state_sync` host).
    fn settle(self: *Live, session: *Session, now_ms: u64) void {
        while (self.net.nextEvent()) |event| {
            for (self.edits.items) |*world| world.handleEvent(event) catch {};
            switch (event) {
                .joined => |joined| {
                    if (self.options.model == null) {
                        // Named none: the host's, as its welcome names it.
                        self.options.model = modelFromWire(self.net.host_model);
                        log.info("net: joined as player {d} of {d}; the host plays {s}", .{ joined.slot, joined.players, self.modelText() });
                        // A state-sync world takes the host's edits from now,
                        // this frame's included.
                        self.ensureEditSync(session);
                    } else {
                        log.info("net: joined as player {d} of {d}", .{ joined.slot, joined.players });
                    }
                    // Who joins is sent every log unasked.
                    for (self.edits.items) |*world| world.is_anew = false;
                    self.tellEngines("the host", 1);
                    self.say("joined as player {d}", .{joined.slot});
                },
                .peer_joined => |peer| {
                    log.info("net: player {d} joined (peer {d})", .{ peer.slot, peer.peer });
                    self.tellEngines("that player", peer.peer);
                    self.say("player {d} joined", .{peer.slot});
                    if (self.server) |server| server.joined(peer.slot);
                    // Admit late joiners into a running `state_sync` host.
                    if (self.driver) |*driver| {
                        if (driver.syncHost()) |sync_host| {
                            sync_host.addLatePeer(session, peer.peer, peer.slot) catch {};
                        }
                    }
                },
                .peer_left => |left| {
                    // A drop-in match plays on when a player leaves: the host drops
                    // its link, a client goes on unless it lost the host (`start`
                    // told it the match is drop-in, `NetSession.match_drop_in`).
                    const plays_on = if (self.net.role == .host) self.dropIn() else self.net.match_drop_in and left.reason != .host_lost;
                    if (plays_on) {
                        if (self.driver) |*driver| {
                            if (driver.syncHost()) |sync_host| sync_host.removePeer(left.peer);
                        }
                        if (self.server) |server| server.left(session, left.slot);
                        log.info("net: player {d} left ({s}); match continues", .{ left.slot, @tagName(left.reason) });
                        self.say("player {d} left", .{left.slot});
                    } else {
                        log.warn("net: player {d} left ({s}); the match stops here", .{ left.slot, @tagName(left.reason) });
                        switch (left.reason) {
                            .bye => self.say("player {d} left", .{left.slot}),
                            .timeout => self.say("player {d} stopped answering", .{left.slot}),
                            .host_lost => self.say("the host left or stopped answering", .{}),
                        }
                        self.stopped = true;
                    }
                },
                .refused => |reason| {
                    self.refused = true;
                    self.stopped = true;
                    if (reason == .wrong_model) {
                        const theirs = session_mod.modelName(self.net.refused_model);
                        const mine = self.modelText();
                        log.warn("net: the host refused the join: it plays {s}, and this joined as {s} (join without --model and it plays the host's; a page, from the link without &model=)", .{ theirs, mine });
                        self.say("the host plays {s}, and this joined as {s}", .{ theirs, mine });
                    } else if (session_mod.refusesTheCopy(reason)) {
                        var buffer: [about_mod.max_words]u8 = undefined;
                        const words = about_mod.joinerWords(&buffer, &self.net.about, .{
                            .about = if (self.net.refused_about) |*theirs| theirs else null,
                            .newer = self.net.refused_version > channel_mod.protocol_version,
                            .other_game = reason == .other_game,
                        });
                        log.warn("net: the host refused the join: {s} ({s})", .{ words, copies_hint });
                        self.say("{s}", .{words});
                    } else {
                        log.warn("net: the host refused the join: {s}", .{session_mod.refuseText(reason)});
                        self.say("{s}", .{session_mod.refuseText(reason)});
                    }
                },
                .turned_away => |away| {
                    // Nothing of it was kept; the match goes on as it was.
                    if (away.version != 0) {
                        const joiner: about_mod.Other = .{
                            .about = if (away.about) |*theirs| theirs else null,
                            .newer = away.version > channel_mod.protocol_version,
                            .other_game = away.other_game,
                        };
                        if (!self.turned_away.tells(away.address, joiner.answer(&self.net.about), now_ms)) continue;
                        var buffer: [about_mod.max_words]u8 = undefined;
                        const words = about_mod.hostWords(&buffer, &self.net.about, joiner);
                        log.warn("net: turned away a joiner at {f}: {s} ({s})", .{ away.address, words, copies_hint });
                        self.say("{s}", .{words});
                    } else if (self.turned_away.tells(away.address, another_model, now_ms)) {
                        log.warn("net: turned away a joiner at {f}: it joined as {s}, and this match is {s}", .{ away.address, session_mod.modelName(away.model), self.modelText() });
                        self.say("turned away a {s} joiner", .{session_mod.modelName(away.model)});
                    }
                },
                .started => |started| self.start(session, started.players),
            }
        }
        if (self.net.role == .host and !self.net.started and (self.server != null or self.net.playerCount() >= self.options.expected_players)) {
            // What every side's model is made from travels with `start`.
            self.net.match_delay = if (self.options.input_delay) |ticks| @intCast(@min(ticks, std.math.maxInt(u8))) else 0;
            self.net.match_rtt_ms = @intFromFloat(std.math.clamp(@round(self.net.worstRttMs()), 0, std.math.maxInt(u16)));
            self.net.match_drop_in = self.dropIn();
            self.net.match_digest_interval = @intCast(@min(self.options.digest_interval, std.math.maxInt(u16)));
            self.io.random(std.mem.asBytes(&self.net.match_luck));
            self.net.start(now_ms) catch |err| log.warn("net: could not start ({s})", .{@errorName(err)});
        }
    }

    /// Say once, as `who` comes in, that its copy runs on another zigame than
    /// this one: the game is the same, so the two play together, and what
    /// differs between them would show as a desync.
    fn tellEngines(self: *Live, who: []const u8, peer_id: u8) void {
        const peer = self.net.peerById(peer_id) orelse return;
        const engines = about_mod.enginesDiffer(&self.net.about, if (peer.about) |*theirs| theirs else null) orelse return;
        log.info("net: {s} runs zigame {f}, and this side {s}: the same game, so they play together; should they drift apart (a desync), run both on the newer one", .{ who, engines.theirs, engines.mine });
    }

    /// The two zigames of a match that runs on more than one; null when every
    /// side runs this one, as far as it said.
    fn otherEngine(self: *const Live) ?about_mod.Versions {
        for (self.net.peers.items) |*peer| {
            const theirs = if (peer.about) |*said| said else continue;
            if (about_mod.enginesDiffer(&self.net.about, theirs)) |engines| return engines;
        }
        return null;
    }

    fn start(self: *Live, session: *Session, players: u8) void {
        if (self.driver != null) return;
        const model = self.options.model orelse {
            // A joiner that named none plays the host's, which every host's
            // welcome names; a host that named none leaves nothing to play.
            log.warn("net: the host started the match without naming its sync model; join with --model lockstep, rollback or state_sync", .{});
            self.say("the host named no sync model", .{});
            self.stopped = true;
            return;
        };
        // Lockstep runs on the host's numbers (`NetSession.match_delay`,
        // `match_rtt_ms`), so every side picks the same delay and starts with
        // the same empty frames; the other models follow their own link.
        const lockstep = model == .lockstep;
        const rtt: f32 = if (lockstep) @floatFromInt(self.net.match_rtt_ms) else self.net.worstRttMs();
        const delay: ?u32 = if (!lockstep) self.options.input_delay else if (self.net.match_delay != 0) self.net.match_delay else null;
        if (lockstep and self.net.role == .client and self.options.input_delay != null and self.options.input_delay != delay) {
            log.info("net: the host chose this match's delay; --delay {d} is not used in lockstep", .{self.options.input_delay.?});
        }
        const latency_ms: u32 = @intFromFloat(@max(rtt / 2, 0));
        // Every side compares digests at the host's ticks (`start` carries
        // them; a host before protocol 5 sent none, 0).
        const digest_interval: u32 = if (self.net.role == .client and self.net.match_digest_interval != 0) self.net.match_digest_interval else self.options.digest_interval;
        self.driver = Driver.initWith(self.allocator, self.io, &self.net, model, self.net.local_slot, players, delay, latency_ms, @max(latency_ms / 4, 5), digest_interval, self.options.sync) catch {
            log.warn("net: out of memory starting the match", .{});
            self.say("out of memory", .{});
            self.stopped = true;
            return;
        };
        self.running = true;
        self.started_ms = self.now_ms;
        self.started_bytes = self.net.stats.bytes_sent;
        self.started_received = self.net.stats.bytes_received;
        if (self.server) |server| server.begin(session, &self.driver.?) catch {
            log.warn("net: out of memory starting the server", .{});
            self.say("out of memory", .{});
            self.stopped = true;
            return;
        };
        // From the first tick the game takes the frames and nothing else.
        session.setNetworkInputs(&.{});
        var rate_buffer: [16]u8 = undefined;
        const rate = if (lockstep) std.fmt.bufPrint(&rate_buffer, " at {d} Hz", .{session.project.manifest().netSettings().tick_rate}) catch "" else "";
        log.info("net: match started: {d} players, {s}{s}, slot {d}, rtt {d:.0} ms", .{ players, @tagName(model), rate, self.net.local_slot, rtt });
        self.say("playing: {d} players", .{players});
    }

    /// What this side has sent a second since the match started (every link).
    pub fn bytesPerSecond(self: *const Live) f64 {
        const seconds = (self.now_ms - self.started_ms) / 1000;
        if (!self.running or seconds <= 0) return 0;
        return @as(f64, @floatFromInt(self.net.stats.bytes_sent -| self.started_bytes)) / seconds;
    }

    /// What this side has received a second since the match started.
    pub fn receivedPerSecond(self: *const Live) f64 {
        const seconds = (self.now_ms - self.started_ms) / 1000;
        if (!self.running or seconds <= 0) return 0;
        return @as(f64, @floatFromInt(self.net.stats.bytes_received -| self.started_received)) / seconds;
    }

    /// The host admits players after the start and plays on when one leaves
    /// (state sync with `max_players > expected_players`).
    fn dropIn(self: *const Live) bool {
        if (self.server != null) return true;
        return self.options.model == .state_sync and self.options.max_players > self.options.expected_players;
    }

    /// A host's WebSocket address for a joiner on this machine (`ws_port`),
    /// or null when it takes UDP joiners only.
    pub fn wsAddress(self: *const Live) ?std.Io.net.IpAddress {
        if (self.mux == null) return null;
        const listener = self.ws orelse return null;
        return listener.localAddress();
    }

    /// Whether the match is running (ticks go through the driver).
    pub fn isRunning(self: *const Live) bool {
        return self.running and !self.stopped;
    }

    /// The live numbers, for `net_status` (strings are `allocator`'s).
    pub fn status(self: *const Live, allocator: Allocator) error{OutOfMemory}!api.NetStatus {
        const stats: driver_mod.Stats = if (self.driver) |*driver| driver.stats() else .{};
        var peers = try allocator.alloc(api.NetPeerStatus, self.net.peers.items.len);
        errdefer allocator.free(peers);
        var count: usize = 0;
        errdefer for (peers[0..count]) |peer| allocator.free(peer.address);
        for (self.net.peers.items) |*peer| {
            if (!peer.joined) continue;
            peers[count] = .{
                .peer = peer.id,
                .slot = peer.slot,
                .address = try std.fmt.allocPrint(allocator, "{f}", .{peer.address}),
                .rtt_ms = if (peer.pongs > 0) peer.rtt_ms else peer.channel.rtt_ms,
                .transport = switch (peer.address) {
                    .ip => "udp",
                    .ws => "ws",
                    .hub => "sim",
                    .provider => "provider",
                },
            };
            count += 1;
        }
        peers = try allocator.realloc(peers, count);
        const desync = if (self.driver) |*driver| driver.desync() else null;
        const address = try std.fmt.allocPrint(allocator, "{f}", .{self.net.transport.address()});
        errdefer allocator.free(address);
        const ws_address = if (self.wsAddress()) |at| try std.fmt.allocPrint(allocator, "ws://{f}", .{at}) else try allocator.dupe(u8, "");
        errdefer allocator.free(ws_address);
        return .{
            .role = @tagName(self.net.role),
            .model = if (self.options.model) |known| @tagName(known) else "",
            .address = address,
            .ws_address = ws_address,
            .started = self.running,
            .stopped = self.stopped,
            .local_slot = self.net.local_slot,
            .players = self.net.playerCount(),
            .expected_players = if (self.driver) |*driver| driver.players else self.options.expected_players,
            .tick = if (self.driver) |*driver| driver.nextTick() else 0,
            .rtt_ms = self.net.worstRttMs(),
            .delay = stats.delay,
            .rollbacks = stats.rollbacks,
            .resimulated = stats.resimulated,
            .stalls = stats.stalls,
            .waits = stats.waits,
            .bytes_sent = self.net.stats.bytes_sent,
            .bytes_received = self.net.stats.bytes_received,
            .desync_tick = if (desync) |found| found.tick else null,
            .note = try allocator.dupe(u8, self.makersNote() orelse self.noteText()),
            .peers = peers,
            .corrections = stats.sync.corrections,
            .correction_max_cm = stats.sync.correction_max_cm,
            .correction_mean_cm = stats.sync.correctionMeanCm(),
            .interpolation_ms = stats.sync.interpolationMs(),
            .snapshots = stats.sync.snapshots_sent + stats.sync.snapshots_received,
            .relevant = stats.sync.relevant,
            .relevant_max = @max(stats.sync.relevant_max, stats.sync.relevant),
            .rewinds = stats.sync.rewinds,
            .rewinds_per_second = stats.sync.rewindsPerSecond(stats.ticks),
            .hits = .{ .both = stats.sync.hits.both, .looked_back = stats.sync.hits.looked_back, .covered = stats.sync.hits.covered, .elsewhere = stats.sync.hits.elsewhere },
            .server = self.server != null,
            .max_players = self.net.max_players,
            .sent_per_second = self.bytesPerSecond(),
            .received_per_second = self.receivedPerSecond(),
            .tick_p50_us = if (self.server) |server| server.ticks.percentile(50) else 0,
            .tick_p99_us = if (self.server) |server| server.ticks.percentile(99) else 0,
            .tick_max_us = if (self.server) |server| server.ticks.max_us else 0,
        };
    }
};

test {
    _ = @import("turned_away_tests.zig");
    _ = @import("live_tests.zig");
    _ = @import("ws_live_tests.zig");
    _ = @import("loopback_tests.zig");
    _ = @import("action_net_tests.zig");
}
