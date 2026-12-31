//! The ops contract's types for the game systems with ops of their own: procedural planets,
//! fighting frame data, vertex-animation bakes, networking, crowds.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Entity = api.Entity;

// ─── Procedural worlds (Phase 27, docs/PROCGEN.md) ─────────────────────────

/// Which `Planet` or `TerrainVolume` `planet_stats` reads; null is every one.
pub const PlanetStatsRequest = struct {
    entity: ?Entity = null,
};

/// A planet or a flat volume.
pub const PlanetKind = enum { planet, volume };

/// What one procedural world has streamed (`planet_stats`). Fixed strings,
/// so a slice of these is freed with `Session.freePlanetStats` alone.
pub const PlanetStats = struct {
    entity: Entity,
    name: [64]u8 = @splat(0),
    name_len: u8 = 0,
    kind: PlanetKind,
    seed: i32,
    /// A planet's radius; a volume's size.
    radius: f32,
    size: [3]f32,
    max_height: f32,
    /// Leaves wanted, drawn (with stand-ins), cached, pending, cached but
    /// holding no surface.
    wanted: u32,
    visible: u32,
    cached: u32,
    pending: u32,
    empty: u32,
    /// Over the visible chunks.
    triangles: u64,
    vertices: u64,
    /// Visible chunks per level of detail (0 the finest).
    per_level: [9]u32,
    /// Chunk builds since the world was made, and their time in the field's
    /// samples and in the mesher.
    chunk_builds: u32,
    sample_ms: f32,
    mesh_ms: f32,
    /// The edit log's length; the last edit's chunks and time.
    edits: u32,
    last_edit_chunks: u32,
    last_edit_ms: f32,
    /// Hash of the wanted chunks' meshes: the same seed, graph, edits and
    /// camera give the same number on every machine.
    digest: u64,
    /// The finest chunks that stand in the physics world, a static body each:
    /// those under what moves in a game, the one below the camera before it.
    collision_bodies: u32,
    /// The terrain a volume with `cuts_terrain` is set into; null for one that
    /// stands by itself.
    terrain: ?Entity = null,
    /// Scatter instances (foliage, rocks) on the visible chunks.
    scatter_instances: u32 = 0,
    /// Structures placed by rule, and their pieces (docs/PROCGEN.md).
    structures: u32 = 0,
    structure_pieces: u32 = 0,
    /// The planet as one number: chunks, scatter and structures — what the
    /// golden test pins natively and in the browser.
    world_digest: u64 = 0,
    graph: [128]u8 = @splat(0),
    graph_len: u8 = 0,
    edits_path: [128]u8 = @splat(0),
    edits_path_len: u8 = 0,

    pub fn getName(self: *const PlanetStats) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn setName(self: *PlanetStats, text: []const u8) void {
        const len = @min(text.len, self.name.len);
        @memcpy(self.name[0..len], text[0..len]);
        self.name_len = @intCast(len);
    }
    pub fn getGraph(self: *const PlanetStats) []const u8 {
        return self.graph[0..self.graph_len];
    }
    pub fn setGraph(self: *PlanetStats, text: []const u8) void {
        const len = @min(text.len, self.graph.len);
        @memcpy(self.graph[0..len], text[0..len]);
        self.graph_len = @intCast(len);
    }
    pub fn getEdits(self: *const PlanetStats) []const u8 {
        return self.edits_path[0..self.edits_path_len];
    }
    pub fn setEdits(self: *PlanetStats, text: []const u8) void {
        const len = @min(text.len, self.edits_path.len);
        @memcpy(self.edits_path[0..len], text[0..len]);
        self.edits_path_len = @intCast(len);
    }
};

/// Which space a point of a `regenerate_region` or `edit_planet` is in.
pub const PlanetSpace = enum { world, local };

/// Drop the built chunks of a world in a region (or all of them) so they
/// are generated again.
pub const RegenerateRegionRequest = struct {
    entity: Entity,
    /// The region's centre; null is the whole world.
    center: ?[3]f32 = null,
    /// Metres around the centre.
    radius: f32 = 0,
    space: PlanetSpace = .world,
    /// Build the dropped chunks before answering (the CLI) rather than over
    /// the next frames (the editor).
    now: bool = false,
};

pub const RegenerateResult = struct {
    dropped: u32,
    rebuilt: u32,
    ms: f32,
};

pub const PlanetEditOp = enum { dig, fill, smooth };

pub const PlanetEditShape = enum { sphere, box };

/// One dig, fill or smooth of a `Planet` or `TerrainVolume` (docs/PROCGEN.md
/// -> "Editing").
pub const EditPlanetRequest = struct {
    entity: Entity,
    op: PlanetEditOp = .dig,
    shape: PlanetEditShape = .sphere,
    center: [3]f32,
    /// A sphere's radius, metres (and a box's half extent when none is given).
    radius: f32 = 1,
    half_extents: ?[3]f32 = null,
    space: PlanetSpace = .world,
};

pub const EditPlanetResult = struct {
    /// Chunks remeshed.
    chunks: u32,
    ms: f32,
    /// The edit log's length now.
    edits: u32,
    /// Written to the component's edits file and the scene saved (stopped);
    /// false while playing, when the edit is the running game's.
    saved: bool,
    edits_path: [128]u8 = @splat(0),
    edits_path_len: u8 = 0,
    /// Why an edit that should have been saved was not; empty otherwise.
    problem: [most_problem]u8 = @splat(0),
    problem_len: u8 = 0,

    pub const most_problem = 240;

    pub fn getProblem(self: *const EditPlanetResult) []const u8 {
        return self.problem[0..self.problem_len];
    }
    pub fn setProblem(self: *EditPlanetResult, text: []const u8) void {
        const len = @min(text.len, self.problem.len);
        @memcpy(self.problem[0..len], text[0..len]);
        self.problem_len = @intCast(len);
    }
    pub fn getEditsPath(self: *const EditPlanetResult) []const u8 {
        return self.edits_path[0..self.edits_path_len];
    }
    pub fn setEditsPath(self: *EditPlanetResult, text: []const u8) void {
        const len = @min(text.len, self.edits_path.len);
        @memcpy(self.edits_path[0..len], text[0..len]);
        self.edits_path_len = @intCast(len);
    }
};

/// `fighter_frames`: a moveset's frame data (docs/FIGHTING.md).
pub const FighterFramesRequest = struct {
    /// Project-relative `*.moves.json`.
    path: []const u8,
    /// Only this move; empty lists every move.
    move: []const u8 = "",
};

/// One move's frame data: what the file says and what playing it measured.
pub const MoveFrames = struct {
    name: []const u8,
    /// The command as written (`236P`).
    command: []const u8,
    /// `normal`, `command_normal`, `special`, `super` or `throw`.
    level: []const u8,
    startup: u16,
    active: u16,
    recovery: u16,
    total: u16,
    /// Frame advantage when the first active frame hits, and when it is blocked.
    on_hit: i32,
    on_block: i32,
    damage: u16,
    /// `mid`, `high`, `low` or `unblockable`.
    guard: []const u8,
    measured_startup: u16,
    measured_active: u16,
    measured_recovery: u16,
    measured_total: u16,
    /// Whether the measurement matches the file.
    agrees: bool,
};

pub const FighterFramesResult = struct {
    /// The moveset's own name.
    name: []const u8,
    moves: []MoveFrames,
};

/// `bake_vat`: a model's clips baked to vertex animation, as a crowd with that
/// `model` draws them (docs/SCALE.md -> "Vertex animation"). Writes nothing.
pub const BakeVatRequest = struct {
    /// Project-relative glTF under `assets/`.
    model: []const u8,
    /// Comma-separated clip names; empty bakes every clip in the file.
    clips: []const u8 = "",
    /// Frames a second of clip time (1 ... 120).
    fps: f32 = 30,
};

/// One baked clip.
pub const BakedClip = struct {
    name: []const u8,
    /// Its first frame among all the baked frames, and how many it has.
    first: u32,
    frames: u32,
    /// Seconds.
    duration: f32,
};

pub const BakeVatResult = struct {
    vertices: u32,
    triangles: u32,
    /// Every clip's frames together.
    frames: u32,
    fps: f32,
    /// What the GPU holds for them.
    bytes: u64,
    clips: []BakedClip,
    /// The box every baked frame fits in, in the model's frame.
    bounds_min: [3]f32,
    bounds_max: [3]f32,
    /// How long the bake took.
    ms: f64,
};

// ─── Networking (docs/NETWORKING.md) ─────────────────────────────────────────

/// The sync model a networked game runs (docs/NETWORKING.md): lockstep,
/// rollback, or host-authoritative state sync (`net/state_sync.zig`).
pub const NetModel = enum { lockstep, rollback, state_sync };

/// `net_simulate`: N sessions of this project through the simulated network.
pub const NetSimulateRequest = struct {
    /// Peers in the game, 2 … 8 (one session each, in this process).
    peers: u8 = 2,
    model: NetModel = .lockstep,
    /// The wire: one-way latency, its jitter, and the loss, duplication and
    /// reordering as percentages.
    latency_ms: u32 = 0,
    jitter_ms: u32 = 0,
    loss_percent: f32 = 0,
    duplicate_percent: f32 = 0,
    reorder_percent: f32 = 0,
    /// Simulated seconds to run (60 ticks each), at most 3600.
    seconds: f64 = 60,
    /// Seeds the network's randomness and every slot's input script.
    seed: u64 = 1,
    /// Ticks between two state-digest exchanges.
    digest_interval: u32 = 60,
    /// Player slots in the match (state sync: the slots past the peers are
    /// the game's bots); 0 is one per peer.
    players: u8 = 0,
    /// State sync: the host's own slot presses nothing, so a bot plays it.
    host_idle: bool = false,
    /// State sync with `net.fair_hits`: the host's last judged blows to list in
    /// the report, 32 at most.
    shots: u32 = 0,
};

/// What `net_simulate` found. Free with `Session.freeNetSimulateResult`.
pub const NetSimulateResult = struct {
    /// No desync, every peer at the last tick, every final digest the same.
    in_sync: bool,
    ticks: u64,
    /// Digest pairs the peers compared.
    digests_compared: u64,
    /// The first tick two peers disagreed on, when they did.
    desync_tick: ?u64,
    /// Rollbacks over every peer (0 in lockstep).
    rollbacks: u64,
    /// Average outgoing bandwidth per peer.
    bytes_per_second: f64,
    /// What of the run rollback could not save (a simulation that outgrew its memory); "" otherwise.
    refusal: []const u8,
    /// The whole report as JSON and as words (`net/sim_harness.Report`).
    report_json: []const u8,
    report_text: []const u8,
    // ── state sync ──
    /// The clients' corrections of their own players: how many, the largest
    /// and the mean, in centimetres.
    corrections: u64 = 0,
    correction_max_cm: f64 = 0,
    correction_mean_cm: f64 = 0,
    /// The mean bytes a second the host sent each client.
    client_bytes_per_second: f64 = 0,
    /// How far behind the newest snapshot the clients drew the others, ms.
    interpolation_ms: f64 = 0,
    /// Snapshot entries a client rebuilt that were not what the host sent
    /// (0: every client's view is the host's, bit for bit).
    stream_mismatches: u64 = 0,
    /// The first tick a fresh Session re-running the host's frames disagreed
    /// with the host's digest, if any.
    replay_mismatch_tick: ?u64 = null,
    /// What the clients' players started, and what the host said.
    actions: NetActions = .{},
    /// What the host's game played for the eye and the ear, and what came of
    /// it on the clients.
    cues: NetCues = .{},
    /// How the host judged the clients' blows (`net.fair_hits`).
    hits: NetHits = .{},
};

/// How the blows of a state-sync match came out on the host, in a project with
/// `net.fair_hits` (docs/NETWORKING.md → "Fair hits").
pub const NetHits = struct {
    /// On the target where its player saw it and where it stood.
    both: u64 = 0,
    /// Only where its player saw it: a hit, for the host looked back.
    looked_back: u64 = 0,
    /// Only where its player saw it, and it had been behind cover too long: no
    /// hit.
    covered: u64 = 0,
    /// Only where the host had it, which its player did not see: no hit.
    elsewhere: u64 = 0,
};

/// What players started in a state-sync match (docs/NETWORKING.md →
/// "Predicted actions"): a client counts its own player's, the host its
/// clients'.
pub const NetActions = struct {
    /// Shown at once on a client; run at once for the host's own player.
    started: u64 = 0,
    /// Refused by the starter's own machine: nobody else heard of them.
    turned_down: u64 = 0,
    /// The host's word on a client's.
    confirmed: u64 = 0,
    refused: u64 = 0,
    /// Those a lost packet delayed on the way to the host, and the most ticks
    /// one was.
    late: u64 = 0,
    late_max: u64 = 0,
};

/// Effects, sounds and clips played in a state-sync match (docs/NETWORKING.md
/// → "Cues").
pub const NetCues = struct {
    /// By the machine's own game: the host's, or a client's own player's.
    played: u64 = 0,
    /// The host's that a client played.
    shown: u64 = 0,
    /// The host's that a client had played by itself, and not again.
    matched: u64 = 0,
    /// The host's that came too late to be played.
    late: u64 = 0,
    /// The host's that one of its clients was never sent, counted once a
    /// client: more at once than half a second's messages hold.
    dropped: u64 = 0,
};

/// `judged_shots`: how a host's players' last blows came out (docs/NETWORKING.md
/// → "Fair hits").
pub const JudgedShotsRequest = struct {
    /// One player's slot; 0: every player's.
    player: u8 = 0,
    /// Blows listed at most, the newest first, 1 to 32.
    max: u32 = 10,
};

/// A host with no project of its own judges nobody.
pub fn judgedShotsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: JudgedShotsRequest) api.Error![]u8 {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

/// `who_is_told`: what the host's rules tell of what to whom, as the world is
/// now (docs/NETWORKING.md → "Who is told").
pub const WhoIsToldRequest = struct {
    /// One player's slot; 0: every player of the scene.
    player: u8 = 0,
    /// One `Replicated` thing; null: those that are kept from someone.
    entity: ?Entity = null,
    /// Things listed at most, 1 to 500.
    max: u32 = 20,
};

/// A host with no project of its own answers nobody.
pub fn whoIsToldUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: WhoIsToldRequest) api.Error![]u8 {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

/// One peer of a live session, as `net_status` lists it.
pub const NetPeerStatus = struct {
    peer: u8,
    slot: u8,
    address: []const u8,
    rtt_ms: f32,
    /// How the peer is connected: `udp`, `ws` (WebSocket: a browser page
    /// or a `ws://` joiner), `provider` or `sim` (the simulated network). Static text.
    transport: []const u8,
};

/// `net_status`: the live session this Session hosts or joined. Free with
/// `Session.freeNetStatus`.
pub const NetStatus = struct {
    /// `host` or `client`.
    role: []const u8,
    /// `lockstep`, `rollback` or `state_sync`; empty on a joiner that named
    /// none until the host's welcome names it.
    model: []const u8,
    /// This machine's address on the wire (what a joiner is told).
    address: []const u8,
    /// A host's WebSocket address (`ws://ip:port`, what a page joins) when
    /// it takes WebSocket joiners (`--ws-port`); empty otherwise.
    ws_address: []const u8,
    /// The match has started (the driver runs).
    started: bool,
    /// Ticking has ended: a peer left, the host is gone, the join was refused.
    stopped: bool,
    local_slot: u8,
    /// Players in the session now, and how many the match needs / has.
    players: u8,
    expected_players: u8,
    tick: u64,
    rtt_ms: f32,
    /// The input delay in ticks.
    delay: u32,
    rollbacks: u64,
    resimulated: u64,
    stalls: u64,
    waits: u64,
    bytes_sent: u64,
    bytes_received: u64,
    desync_tick: ?u64,
    /// The last thing that happened, in a few words.
    note: []const u8,
    peers: []const NetPeerStatus,
    // ── state sync ──
    /// A client: corrections of its own player, the largest and the mean, cm.
    corrections: u64 = 0,
    correction_max_cm: f64 = 0,
    correction_mean_cm: f64 = 0,
    /// A client: how far behind the newest snapshot it draws the others, ms.
    interpolation_ms: f64 = 0,
    /// Snapshots sent (the host, to every client) or received (a client).
    snapshots: u64 = 0,
    /// Relevance (docs/NETWORKING.md → "Who is told"): the replicated entities
    /// a client has — the host: the mean over its clients and the most any
    /// one has; a client: its own.
    relevant: u32 = 0,
    relevant_max: u32 = 0,
    /// The host: lag-compensated queries that looked into the past
    /// (docs/NETWORKING.md → "Lag compensation"), and their mean a second.
    rewinds: u64 = 0,
    rewinds_per_second: f64 = 0,
    actions: NetActions = .{},
    cues: NetCues = .{},
    hits: NetHits = .{},
    // ── a dedicated server (`zigame serve`) ──
    /// A host with no player of its own (`local_slot` 0).
    server: bool = false,
    /// The slots the session hands out.
    max_players: u8 = 0,
    /// Bytes a second sent and received since the match started, every link.
    sent_per_second: f64 = 0,
    received_per_second: f64 = 0,
    /// A server's tick time, µs: the median and the 99th percentile over its
    /// last 3,600 ticks (a minute), and the longest since it started.
    tick_p50_us: u32 = 0,
    tick_p99_us: u32 = 0,
    tick_max_us: u32 = 0,
};

/// `allow_game_network`: whether the game's waiting request opened, and the
/// sentence for the agent — what opened, or why nothing did. Free with
/// `Session.freeGameNetworkAnswer`.
pub const GameNetworkAnswer = struct {
    opened: bool,
    text: []const u8,
};

/// A host that runs no game has no request waiting (the stub).
pub fn allowGameNetworkUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: []const u8) api.Error!GameNetworkAnswer {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

// ─── Crowds (docs/SCALE.md) ─────────────────────────────

/// One crowd's numbers (`crowd_stats`).
pub const CrowdStat = struct {
    entity: Entity,
    name: []const u8,
    alive: u32,
    capacity: u32,
    /// Units spawned and units that died over the crowd's life.
    spawned: u64,
    deaths: u64,
    /// Simulation steps run.
    ticks: u64,
    field_cells: u32,
    field_rebuilds: u32,
    /// Mean milliseconds per step of each phase, in `crowd_phase_names` order.
    phase_ms: [5]f64,
    /// The last step's milliseconds.
    last_tick_ms: f64,
};

/// The phases `CrowdStat.phase_ms` is indexed by.
pub const crowd_phase_names = [_][]const u8{ "field", "hash", "steer", "reap", "total" };

/// `crowd_stats`: every crowd in the open scene. Free with `Session.freeCrowdStats`.
pub const CrowdStats = struct {
    /// Threads the crowds tick on, the owner thread counted.
    threads: u32,
    crowds: []const CrowdStat,
};

// ─── Cloth (real-time XPBD garments) ───────────────────────────────────────

/// One cloth garment's diagnostics (`cloth_stats`).
pub const ClothStat = struct {
    entity: Entity,
    name: []const u8,
    preset: []const u8,
    layer: u8,
    particles: u32,
    triangles: u32,
    substeps: u32,
    body_contacts: u32,
    self_contacts: u32,
    layer_contacts: u32,
    max_body_penetration: f32,
    max_chord_penetration: f32,
    max_self_penetration: f32,
    mean_fold_angle: f32,
    last_tick_ms: f64,
    ticks: u64,
};

/// `cloth_stats`: every cloth garment in the open scene. Free with `Session.freeClothStats`.
pub const ClothStats = struct {
    cloths: []const ClothStat,
};

/// `animation_states`: one character's animation state machine
/// (docs/RENDERING.md → "State machines").
pub const AnimationStatesRequest = struct {
    /// The entity carrying the `AnimationStates`.
    entity: Entity,
    /// List the transitions taken in the last this many frames (the
    /// character keeps its last 8 whatever this is).
    frames: u32 = 120,
};

/// Where one layer's machine is (`animation_states`).
pub const AnimationStateRow = struct {
    /// "" for the `Animator`, else an `AnimationLayers` row's name.
    layer: []const u8 = "",
    state: []const u8 = "",
    /// The clip or blend tree that state plays.
    clip: []const u8 = "",
    /// Seconds in that state.
    time: f32 = 0,
    /// The state the running transition is leaving; "" when none runs.
    from: []const u8 = "",
    /// How far the running transition has come, 0 to 1 (1 when none runs).
    fade: f32 = 1,
    /// False for a layer the machine has not entered yet (the game has not
    /// played): `state` is where it will start.
    started: bool = true,
};

/// One parameter's value on a character (`animation_states`).
pub const AnimationStateParameter = struct {
    name: []const u8 = "",
    /// "float", "int", "bool", "trigger", or "undeclared" for one the
    /// character sets and the machine does not have.
    kind: []const u8 = "",
    value: f32 = 0,
    /// Whether the character set it (else it is the machine's default).
    set: bool = false,
};

/// One transition a character's machine took (`animation_states`).
pub const AnimationStateTaken = struct {
    /// The character's machine frame when it was taken.
    frame: u32 = 0,
    frames_ago: u32 = 0,
    layer: []const u8 = "",
    from: []const u8 = "",
    to: []const u8 = "",
    /// The transition's `when` as the machine file has it now.
    when: []const u8 = "",
};

/// `animation_states`'s answer. Free with `Session.freeAnimationStates`.
pub const AnimationStatesReport = struct {
    entity: Entity,
    name: []const u8 = "",
    /// The machine file (`AnimationStates.machine`).
    machine: []const u8 = "",
    /// False when the file cannot be read: `zigame check` says why.
    loaded: bool = false,
    /// Frames the machine has run on this character.
    frame: u32 = 0,
    rows: []const AnimationStateRow = &.{},
    parameters: []const AnimationStateParameter = &.{},
    /// The newest first.
    taken: []const AnimationStateTaken = &.{},
    /// Transitions kept but older than `frames`, left out.
    older: u32 = 0,
};

/// `animation_graph`: an animation state machine drawn as a graph, to a PNG
/// (docs/EDITOR.md → "The state graph"). Exactly one of `entity` and `file`.
pub const AnimationGraphRequest = struct {
    /// A character with an `AnimationStates`: its machine, lit where it is.
    entity: ?Entity = null,
    /// A machine file (`assets/animations/x.states.json`), as it starts.
    file: ?[]const u8 = null,
    /// Where the PNG goes. Inside the project and a `.png` unless
    /// `allow_outside_project`; null is `.zigame/graphs/<name>.png`.
    out: ?[]const u8 = null,
    /// The command line's own `--out`: any path the person names.
    allow_outside_project: bool = false,
    /// Physical pixels per logical pixel: 1, 1.75 or 2 as a display has it.
    scale: f32 = 1,
};

/// What `animation_graph` drew. `path` and `machine` are the caller's to free
/// (`Session.freeAnimationGraph`).
pub const AnimationGraphResult = struct {
    /// Project-relative when inside the project, else as asked.
    path: []const u8 = "",
    machine: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    states: u32 = 0,
    transitions: u32 = 0,
    /// Boxes, pills and arrows that overlap: 0 is what the layout promises.
    overlaps: u32 = 0,
    /// Transitions not drawn (a name the machine has no state for, or across
    /// layers: `zigame check` says which).
    unshown: u32 = 0,
    /// The state each layer is in, "Walk · Arms: Attack → Rest 40%" (the
    /// inspector's State line); "" for a file.
    where: []const u8 = "",
};

// ─── Limb IK (docs/RENDERING.md -> "Limb IK") ─────────────────────────────

/// One limb of a `LimbIk` and what the last tick measured (`limb_stats`).
pub const LimbStat = struct {
    entity: Entity,
    /// The entity's name, or "".
    name: []const u8,
    /// The limb's own name, or "".
    limb: []const u8,
    bone: []const u8,
    /// `free`, `reach` or `find`.
    mode: []const u8,
    /// Where it was told to go, in the world.
    target: [3]f32,
    /// Where it is held or going, in the world.
    goal: [3]f32,
    planted: bool,
    stepping: bool,
    /// How much of the IK shows, 0 to 1.
    shown: f32,
    /// The goal's distance from the chain's first joint over the chain's
    /// length: over 1 is out of reach.
    reach: f32,
    /// Metres from the palm or sole to its goal.
    gap: f32,
    /// Millimetres the planted contact slid in the last tick.
    drift_mm: f32,
    /// Degrees between the palm or sole and the surface; null with no surface.
    palm: ?f32,
    /// Metres from the contact to the surface under it; null with none found.
    surface: ?f32,
    /// Fingers that touch.
    touching: u8,
    /// `find` hit a surface.
    found: bool,
    /// A bone it names is not in the model: it does nothing.
    missing: bool,
};

/// `limb_stats`: every limb in the open world. Free with `Session.freeLimbStats`.
pub const LimbStats = struct {
    /// Whether the game is running: stopped, nothing is measured.
    playing: bool,
    limbs: []const LimbStat,
};

/// `crowd_spawn`: units into a crowd, in a disc on the ground.
pub const CrowdSpawnRequest = struct {
    /// The entity carrying the `Crowd`.
    entity: Entity,
    count: u32 = 1,
    /// The disc's centre; null is the crowd entity's own position.
    position: ?[3]f32 = null,
    /// The disc's radius in metres; 0 puts every unit on the point.
    radius: f32 = 0,
};

pub const CrowdSpawnResult = struct {
    /// How many fit under the crowd's capacity.
    spawned: u32,
    alive: u32,
};

/// `crowd_damage`: hurt or kill every unit within a radius of a point.
pub const CrowdDamageRequest = struct {
    entity: Entity,
    position: [3]f32,
    radius: f32,
    /// Health taken from each unit; 0 kills outright.
    amount: f32 = 0,
};

pub const CrowdDamageResult = struct {
    /// Units in the radius.
    affected: u32,
    /// Units that died of it (a `crowd_death` trace row each, capped).
    killed: u32,
    alive: u32,
};

/// `crowd_query`: the units within a radius of a point.
pub const CrowdQueryRequest = struct {
    entity: Entity,
    position: [3]f32,
    radius: f32,
    /// Most units answered with their rows (the count is always whole).
    max: u32 = 32,
};

/// One unit, as a query answers it.
pub const CrowdUnit = struct {
    id: u32,
    x: f32,
    y: f32,
    z: f32,
    health: f32,
};

/// Free with `Session.freeCrowdQuery`.
pub const CrowdQueryResult = struct {
    /// Units in the radius.
    count: u32,
    /// The first `max` of them, in row order.
    units: []const CrowdUnit,
};
