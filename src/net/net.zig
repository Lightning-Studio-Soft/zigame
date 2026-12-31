//! **Networking** (docs/NETWORKING.md): the pieces a
//! multiplayer game is built from, bottom up, every one of them in the core
//! tier and driven by a clock the caller advances, so the whole stack runs
//! in a test with no second machine.
//!
//! | file | what |
//! | --- | --- |
//! | `transport.zig` | datagrams to a peer address behind one interface: `SimNetwork` (a loopback, or latency / jitter / loss / duplication / reordering / a bandwidth cap from one seed), `Udp` |
//! | `sim_network.zig` | the simulated network itself |
//! | `udp.zig` | the UDP transport: a bound socket and its reader thread |
//! | `channel.zig` | messages over datagrams: unreliable and reliable-ordered, acks, resends, the protocol version and game identity in every header |
//! | `input_frame.zig` | one player's input for one tick, its map's own size (`Shape`): pages of 64 digital actions as bits and 8 axis actions quantised, as many as the map needs; state sync's fixed encoding, a bit per digital action and two bytes per axis |
//! | `input_wire.zig` | lockstep's input message: a peer's acks for every slot and the frames a link has not acknowledged, run-length and delta coded |
//! | `input_links.zig` | the input links lockstep and rollback share: what each peer acknowledged, the message a link is owed (its frames repeated until acknowledged, the host re-encoding per client), the frame store |
//! | `state_snapshot.zig` | a Session's simulation state as bytes and back: the world, the counters, every slot's input, the scripts |
//! | `session.zig` | who is in the game: host/join, peer ids and slots, keepalive and the tick estimate, timeouts, the host's relay |
//! | `lockstep.zig` | every slot's frame for tick T+delay exchanged, a tick simulated when all are here, stalls, a digest exchange with the first diverging tick |
//! | `rollback.zig` | local frames at once, remote ones predicted, a save every tick, roll back and re-simulate on a wrong guess, wait frames, an adaptive delay, confirmed digests |
//! | `driver.zig` | one peer's netcode a frame at a time — the model, the saves, the one frame loop the harness and a live session share |
//! | `sim_harness.zig` | N Sessions on one project through the simulated network, in either model, with scripted inputs: the agent's verification tool and the gate's engine |
//! | `quantize.zig` | quantisation and the bit stream: positions to the millimetre, smallest-three rotations, bounded floats, varints |
//! | `replication.zig` | what a `Replicated` entity sends, from the registry's field descriptions: layouts, records, deltas against a baseline, applying a record (blended) to a world |
//! | `state_sync.zig` | host-authoritative state sync: snapshots by priority to each client, interpolation and extrapolation of the others, the own player predicted and corrected (`state_sync_host.zig`, `state_sync_client.zig`) |
//! | `roster.zig` | what appears and what goes, told to one client: a stream over the reliable messages, packed against what it was told before |
//! | `description.zig`, `host_roster.zig`, `client_roster.zig` | what is told of one thing, its parts included; what the host holds for what a client has; a client's things, there when the picture gets to them |
//! | `cues.zig`, `host_cues.zig`, `client_cues.zig` | an effect, a sound or an animation in a few bytes: on the wire, who is sent it, and when it plays |
//! | `actions.zig` | what a player starts, numbered, on the wire: run at once on the player's machine, once on the host, confirmed or refused (`ops/action_ops.zig` runs them) |
//! | `client_actions.zig`, `host_actions.zig` | the two ends of it: what a client shows before it is decided and takes back when it is refused; what the host runs, each once, in the tick it was started in |
//! | `done_once.zig` | a gun, plate, lever or coin that a rule of the host's works and an action asks for: done by whichever is first, once |
//! | `shelf.zig` | the components a client's world does without, for a handler to find |
//! | `live.zig` | a live session on a Session: host/join over UDP (or any transport), the match started when everyone is in, `Session.advance` runs the frames |
//! | `game_id.zig` | which game a peer plays: the manifest (its `name` left out) and the open scene, so two copies of one example meet |
const std = @import("std");

pub const transport = @import("transport.zig");
pub const sim_network = @import("sim_network.zig");
pub const udp = @import("udp.zig");
pub const channel = @import("channel.zig");
pub const input_frame = @import("input_frame.zig");
pub const input_wire = @import("input_wire.zig");
pub const input_links = @import("input_links.zig");
pub const state_snapshot = @import("state_snapshot.zig");
pub const quantize = @import("quantize.zig");
pub const replication = @import("replication.zig");
pub const state_sync = @import("state_sync.zig");
pub const actions = @import("actions.zig");
pub const about = @import("about.zig");
pub const session = @import("session.zig");
pub const lockstep = @import("lockstep.zig");
pub const rollback = @import("rollback.zig");
pub const sim_harness = @import("sim_harness.zig");
pub const driver = @import("driver.zig");
pub const live = @import("live.zig");
pub const game_id = @import("game_id.zig");
pub const lan_discovery = @import("lan_discovery.zig");

pub const Transport = transport.Transport;
/// A datagram service supplied by the game.
pub const Provider = transport.Provider;
pub const Address = transport.Address;
pub const SimNetwork = sim_network.SimNetwork;
pub const Conditions = sim_network.Conditions;
pub const Udp = udp.Udp;
pub const Channel = channel.Channel;
pub const InputFrame = input_frame.InputFrame;
pub const StateSnapshot = state_snapshot.StateSnapshot;
pub const NetSession = session.NetSession;
pub const Lockstep = lockstep.Lockstep;
pub const Rollback = rollback.Rollback;
pub const SimReport = sim_harness.Report;
pub const Driver = driver.Driver;
pub const Live = live.Live;

test {
    std.testing.refAllDecls(@This());
    _ = transport;
    _ = sim_network;
    _ = udp;
    _ = channel;
    _ = input_frame;
    _ = input_wire;
    _ = input_links;
    _ = state_snapshot;
    _ = quantize;
    _ = replication;
    _ = state_sync;
    _ = actions;
    _ = about;
    _ = session;
    _ = lockstep;
    _ = rollback;
    _ = sim_harness;
    _ = driver;
    _ = live;
    _ = game_id;
    _ = lan_discovery;
    _ = @import("ragdoll_flips_tests.zig");
    _ = @import("ragdoll_gate_tests.zig");
    _ = @import("ragdoll_hit_tests.zig");
    _ = @import("ragdoll_respawn_tests.zig");
    _ = @import("ragdoll_sync_tests.zig");
    _ = @import("ragdoll_told_of_tests.zig");
    _ = @import("upgrades_tests.zig");
    _ = @import("walked_by_clip_tests.zig");
    _ = @import("review_net_tests.zig");
    _ = @import("ground_worlds_tests.zig");
}
