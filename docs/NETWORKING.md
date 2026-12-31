# Networking

The networking **core**: player slots, a transport, channels, sessions, three sync models —
lockstep, rollback and host-authoritative **state sync** with the `Replicated` component — and the
way an agent verifies netcode without a second machine. What is not here yet is the last section.

Everything here is the **core tier** (`zig build test` runs all of it) and is driven by a
clock the caller advances, so ten simulated minutes of two peers at 150 ms cost the ticks,
not the minutes.

```
src/net/
├── transport.zig     one interface: send a datagram to an address, receive the next one, never block
│   ├── sim_network   N endpoints in one process; latency, jitter, loss, duplication, reordering, a bandwidth cap — from ONE seed
│   ├── udp           a bound std.Io.net socket with a reader thread and a fixed ring
│   ├── ws            WebSocket: a listener taking joiners or one connection to a host (ws_frame, ws_handshake)
│   └── Mux           several transports as one: a host's UDP socket and WebSocket listener
├── channel.zig       messages over datagrams: unreliable, reliable-ordered; acks, resends, the protocol version + game identity
├── session.zig       who is in the game: host/join, peer ids and player slots, pings, timeouts, the host's relay
├── about.zig         what two copies say of themselves when they meet: which is older, in words ("Two versions that meet")
├── input_frame.zig   one player's tick in its input map's own size: pages of 64 digital and 8 axis actions
├── input_wire.zig    the input message, lockstep's and rollback's: acks for every slot + the frames a link lacks, run-length coded
├── input_links.zig   what both models share of it: each peer's acks, the message a link is owed, the host re-encoding per client
├── lockstep.zig      the frames for tick T+delay exchanged; a tick runs when everyone's is here
├── rollback.zig      local at once, remote predicted, a save a tick, roll back and re-simulate, wait frames
├── state_snapshot.zig  a Session's simulation state as bytes (ecs/world_snapshot.zig + scripting/snapshot.zig)
├── quantize.zig + replication.zig + state_sync*.zig   state sync (below)
├── actions.zig, client_actions.zig, host_actions.zig, done_once.zig, shelf.zig   predicted actions, on top of state sync
├── cues.zig, client_cues.zig, host_cues.zig   what a moment looks and sounds like, told once in a few bytes
├── scene_clock.zig   the host's clock on a client: its tide, its waves and its clouds are where the host's are
├── arena/            a small game to copy: four players, doors, coins, crates, barrels, guns and two skills
├── driver.zig        one peer's frame loop — the same code in the harness and live
├── sim_harness.zig   N Sessions of one project on the simulated wire: `net_simulate` and the gate
└── live.zig          a live match on a Session over UDP and WebSocket: `zigame net host` / `join`
```

## Players

A `Session` has **sixteen player slots** (`scripting/input.max_players`; a match in lockstep
or rollback takes eight, the most their input message speaks of), each its own action
state fed from the project's one input map (docs/PROJECT_FORMAT.md → "Input map"). Slot 1 is
what `zigame.input` has always read, so every existing game, test and replay is unchanged;
slots 2 … 16 are `zigame.input.player(n)`, a table with the same `action`, `pressed`,
`released`, `axis` and `down` (`p.pressed("jump")` and `p:pressed("jump")` both work). The
`PlayerSlot` component (`slot`, 1 … 16) marks the entity a slot drives, so a script reads its
own player generically:

```lua
function on_start(self) self.state.slot = self:get("PlayerSlot").slot end
function on_update(self, dt)
  local input = zigame.input.player(self.state.slot)
  zigame.physics.move(self, { x = input.axis("Horizontal") * 5, y = 0, z = 0 })
end
```

The doors carry the slot too: `inject_input` takes `player` (1 by default; 0 or 17 is
`InvalidField`), a `.replay` row writes `"player"` only when it is not 1 (so a one-player
recording is the file it always was, and an old file reads as player 1), the `replay` op
routes each row back to its slot, and a play test drives one with `t.player(2).press("right",
0.5)` (docs/TESTING.md). In a match a host's keyboard, controllers and injections feed **slot 1
of its own session**; over the network that machine's frames are sent as whatever slot the
host assigned it. Outside one, a game with several people at the machine gives each controller
its own slot (docs/PROJECT_FORMAT.md → "Gamepads").

## Input frames

A networked tick takes its input as **frames**, one per slot (`net/input_frame.zig`): the
map's digital actions as bits and its axis actions quantised to 16 bits, both in the map's
own declaration order. A map holds any number of actions (docs/PROJECT_FORMAT.md → "Input
map"), so a frame is its map's own size
(`input_frame.Shape`): one **page** of 64 digital and 8 axis actions for an ordinary game, as
many pages as a bigger map needs, sized when the match starts and never per frame. State sync
sends a frame in the map's own bytes, a bit for each digital action and two for each axis
action: 11 bytes for a game's 20 actions (4 of them axes), 24 for 64 (8 axes), 45 for 200 (10
axes), the menu's eight `ui_` actions beside them counted in (protocol 7; every frame was 24
bytes in 6, 20 before). Lockstep and rollback send a frame's changes page by page ("The input
message" below). A peer's frame is read against this side's own map: another length, or a bit
or an axis past its last action, refuses the whole message; the peers' maps are the same
because the game identity hashes `project.json` ("Channels"). **The one bound is the
datagram:** a frame crosses the network in at most 32 pages (`input_frame.max_pages`: 2,048
digital and 256 axis actions), so the longest still fits one packet. A map past that plays its
first 2,048 and 256 online, and the session logs `net: the input map has <n> digital and <m>
axis actions; a network frame carries the first 2048 and 256, the rest play on this machine
alone`; local play has no bound. `Session.captureInputFrame(slot)` reads what a slot presses
now (`captureInputPages` for every page) — its raw keys as the host fed them plus its queued
injections, through the map — and `Session.setNetworkInputs(frames)` (`setNetworkFrames(frames,
pages)` for frames of more than one page) makes the frames the **only** input the ticks take
(`input_source = .network`) until `useLocalInput`. Every machine applies the same frames the
same way (`input_frame.applyPages` sets each action down or up and each axis action's value),
which is what makes the simulation a function of the frames alone. A networked game therefore
reads **actions**; a raw key (`zigame.input.down("Space")`, deprecated anyway) and the pointer
never cross the wire.

**A tap, a hold, a combo and a chord are worked out before the wire**, on the machine whose player
pressed, from their own keys and in their own time: a frame says that `throw` went down, never that E
has been held for 0.4 s. So they cost no byte more than the action they are (`zigame net simulate` of a
game with nine actions, two players, 150 ms and 5 % loss: 2,998 bytes a second for each in lockstep and
4,618 in state sync, with plain buttons and with taps, holds, double taps, repeats and contexts alike),
a match that waits does not make a hold longer, and two players may have quite different keys. This
machine's keys are read once a tick, so a tap and a hold are as long at 240 pictures a second as at 20. The
**contexts** are the world's (`InputContext`, docs/PROJECT_FORMAT.md → "Contexts"): each machine reads
those of the player it is in the match, the host's say in state sync. There one that only the host turns
on, by a row on the car's `Trigger`, reaches that machine as the rest of the world does: with `InputContext`
in the `fields` of the player's `Replicated`.

## The determinism contract, as it applies here

Lockstep and rollback only work if every machine computes the same bits from the same frames.
The engine's promises are in docs/TESTING.md → "Determinism"; what this phase adds and relies
on:

- **the state digest is the arbiter** (`harness/digest.zig`, order-independent over
  entities, exact over every registered field): both models exchange it and a disagreement is
  a `desync` with the first tick whose digests differ — the first useful fact about the bug;
- `math.random` is seeded from the project and its state is part of the save (below), so a
  re-simulated frame draws the same numbers;
- a save is **bytes**, never a re-parse: the ECS stores are copied raw, so a restored world is
  the captured world bit for bit (`-0.0` included);
- what is NOT deterministic across peers stays out of the simulation: wall time, the audio
  mixer, whether a pad rumbled, the renderer — none of it is in a frame or a digest;
- the fuzz target `net_packet` holds the packet parser to "a verdict on any bytes"
  (docs/TESTING.md → "Fuzzing"), because a peer's datagram is a stranger's file.

The cross-target half of that contract (native vs. wasm, x86-64 vs. ARM64) is verified by the existing
`tools/web/digest_check.mjs`; the browser transport that would let a browser peer join a
native one is checked the same way.

## Transport

`transport.Transport` is one vtable with `send(to, bytes)`, a non-blocking
`receive(buffer)`, `address()` and optional `poll()` and `close()` callbacks.
Each datagram arrives whole or is lost. The limit is 1,200 bytes.
The channels above it handle retries, ordering and acknowledgements.

| implementation | what it is for |
| --- | --- |
| `SimNetwork` | N endpoints in one process with the wire you describe: `latency_ms`, `jitter_ms` (uniform either way), `loss_percent`, `duplicate_percent`, `reorder_percent` (held back one more latency), `bandwidth_bytes_per_second` (a datagram waits for the link before its latency starts). Everything random comes from one PRNG seed, and the clock is `advance(ms)` — the same seed and calls are the same deliveries on every machine. With no conditions it is a loopback |
| `Udp` | a socket bound with `std.Io.net` (`0.0.0.0:<port>`, 0 for any free one); a reader thread of its own (a separate `Io.Threaded` so `destroy` can join safely) blocks on it, drops oversized or truncated datagrams, survives transient socket errors, and fills a 256-slot ring the owning thread drains once per frame; closing wakes the reader with an empty datagram to its own address. A single-threaded build (the browser) has no UDP |
| `Ws` | WebSocket: `listen` (a host taking joiners) or `connect` (a joiner), one binary message a datagram ([The browser transport](#the-browser-transport)); a single-threaded build has none |
| `Provider` | connections an outside service makes for the game, identified by local handles |
| `Mux` | up to four transports, one per address kind. Sends by kind and receives from each in turn. A host can take UDP, WebSocket and provider connections in one match |
| `web.net.Browser` | the page's WebSocket, whose bytes the page moves through the module's exports (docs/WEB.md -> "Joining a match") |

### Writing a provider

A native host imports `const net = @import("zigame").net;` and can bring its
own datagram service. The service opens and authenticates
connections. The engine handles the same handshake, channels and sync models as on UDP.
This adds no discovery or relay service to the engine.

1. Allocate one `net.Provider` per endpoint off the stack. Call
   `try endpoint.init(context, &callbacks)`. Keep all three alive and in place through
   the match. Callbacks run on the session thread and must return without waiting.
2. For every new connection call `try endpoint.accept()` and store the returned
   `net.transport.Handle` with that connection. Refuse excess connections (32 at once).
   On disconnect call `endpoint.retire(handle)`. A reconnect always gets a new handle.
   Keep the original handle on queued packets, even if a native socket number is reused.
   Retire silent connections yourself. A refused or timed-out game peer does
   not close its underlying service connection automatically.
3. Implement `Provider.Callbacks`. In `poll(ctx, endpoint)` process a bounded batch of
   connection events. Return false on permanent service loss. In `receive(ctx)` return
   one `.{ .from = handle, .bytes = message }` valid until the next call, or null when
   empty. Keep native queues bounded. In `send(ctx, handle, bytes)` send or copy the
   whole datagram before returning. Use unreliable delivery. In `close(ctx)` let
   accepted sends, including the final goodbye, leave before releasing the
   connections. Arrange this without blocking the session thread.
4. Pass `endpoint.transport()` to `net.Live.host` or `net.Live.join` with null for the UDP socket.
   For a join, the destination is `.{ .provider = host_handle }` from the **joiner's**
   connection table. A host may instead put the transport into a `net.transport.Mux`
   beside its sockets. Keep the mux in place too. See `src/net/provider_tests.zig`.

`Live.advance` polls once per frame before draining. A host driving `NetSession`
directly calls `transport.poll()` once before its first update each frame.
The adapter reads at most 256 messages
per frame and holds at most 256. It stops reading when full. It rejects sends over
1,200 bytes and drops oversized receives whole. Retirement stops sends immediately.
The adapter accepts final packets from up to 32 retiring connections during one
poll. Those and already queued packets keep the old handle, never a new one.
`Live.destroy` sends goodbye before closing. Failed poll closes
only that provider, and silent peers time out as on UDP. Close the endpoint yourself
if setup fails. A second close does nothing.

`net_status` prints `provider:42` for a local handle. It is neither an account number
nor an address another process can use. No handle travels in the channel header.

### Optional Steam runtime

Desktop downloads and source builds include the Steam loader by default.
Only a trusted game with a Steam App ID running in its own window can start
Steam. Without that setting the player never looks for the runtime. To omit
the loader from a source build, pass `-Dsteam=false`. The browser always
runs without it. Desktop support covers startup, callbacks and the local
player's identity. Invites and relayed matches are separate features.

1. The game maker accepts Valve's [SDK access agreement](https://partner.steamgames.com/documentation/sdk_access_agreement)
   and downloads the [Steamworks SDK](https://partner.steamgames.com/doc/sdk).
   Keep it outside the engine. Check your own distribution terms and the
   [licences of your dependencies](https://partner.steamgames.com/doc/sdk/uploading/distributing_opensource).
2. Supply only the matching runtime from `redistributable_bin` with your game.
   Use `steam_api64.dll` (32-bit Windows uses `steam_api.dll`), `libsteam_api.so`
   or `libsteam_api.dylib`. The loader needs InitFlat and User 023, Friends 018
   and either Utils 011 (SDK 1.65) or Utils 010 (SDKs 1.63 and 1.64).
   It looks for those exports, newest first, before starting and checks the
   App ID afterwards. No SDK file is in zigame or downloaded by the build.
3. Add `"steam": {"app_id": 12345, "directory": "runtime"}` to `project.json`.
   Use your own App ID and put the library in that folder inside the project.
   Use forward slashes. `zigame build` copies that folder with the project.
   If you omit `directory`, put the library beside the executable after
   each build, before signing the game. Changing a signed Mac app breaks
   its signature. The player never searches system directories for Steam.
4. Run a trusted game in its own window. Prefer launching through Steam.
   The player starts Steam before creating the graphics device so the
   [overlay](https://partner.steamgames.com/doc/features/overlay) can attach. For
   a direct launch the player supplies missing SteamAppId and SteamGameId
   environment values during initialization. Valve also describes a development
   fallback, [steam_appid.txt](https://partner.steamgames.com/doc/sdk/api).
   Never ship that file.

The window runs callbacks once per frame and shuts down Steam on exit. After
initialization is attempted the library stays loaded until the process exits.
A missing or incompatible runtime gives one log line and the game continues
offline. Scripts can read the startup result
without trying to connect. Every build provides the same query, including
the browser. Keep account data out of the simulation and logs.

```lua
local steam = zigame.steam.player()
if steam.ready then
    -- steam.name and steam.id (a decimal string) belong to this player.
else
    -- steam.reason explains why this session is offline.
end
```

Run `tools/zig build test:core -Dtest-filter=steam_tests` to test the loader
with a fake library. Tests, `zigame check` and headless runs never start Steam.

## Channels

`channel.Channel` is one peer link. Every packet carries a 24-byte header — magic `ZGNT`,
`protocol_version` (8 since 2026-12-22: predicted actions and their answers in the snapshot header, cues, one stream for what appears and goes, and a character's limbs, its bones turned by hand and its fall, told of by their rows, "Characters that fall"; 7 since 2026-12-09: a frame is its input map's own size, any number of actions, "Input frames"; 6 since 2026-12-09: an input frame carries 64 buttons, 24 bytes where it was 20,
and the input message's button change may pass 32 bits; 5 since 2026-12-08: a `hello` may name no model and plays the host's, which
the `welcome` names, `start` carries the digest interval, and another version is answered in
its own, "Sessions" below; 4 since 2026-12-06: the `hello` names the joiner's sync model; 3 since
2026-10-03: rollback's input message became `input_wire.zig`'s too, as lockstep's did in 2 on
2026-10-02; a peer on another one is turned away in words, "Two versions that meet" below), flags, the sender's peer id, the **game identity** (`game_id.zig`: a hash of
`project.json` with its `name` left out, written back compactly, and the open scene — the GAME,
not the copy, so two people's copies of one example meet whatever each named theirs; any other
manifest key or scene byte is another game), this packet's `seq`, the newest packet `ack`ed and a
32-bit `ack_bits` for the ones before it — then messages: `kind` (unreliable / reliable),
`channel` (the session's vocabulary), a reliable message's `id`, `len`, bytes. A peer on
another version or another game is refused on its first packet; every length is checked
against what is left (`util/span.zig`'s `fits`), and a packet is validated whole before
anything in it is believed.

Unreliable messages ride once. Reliable ones are numbered, resent when a packet carrying them
has not been acknowledged after `resendAfterMs` (1.5 × the RTT the acks measure, 50 … 1000
ms), delivered in order, with out-of-order ones held inside a 64-message window — a window
measured from the **oldest unacknowledged id**, never a count, or a stream stalls forever
(what the first heavy-loss test found). A header flag says whether the ack fields mean
anything, so a peer that has received nothing acknowledges nothing. Every packet acknowledges
what arrived, but only a packet that carried a **reliable** message is owed a bare header when
this side has nothing else to say (`Channel.owe_ack`): ⚠ never answer an unreliable packet with
a bare ack — an unreliable message is never resent, so its ack waits for
the next packet (until 2026-10-02 every packet was owed one, and lockstep at 30 Hz answered
about every other input packet with 24 bytes of header).

## Sessions

One machine **hosts** (peer 1, slot 1); the others **join** with one address (`hello` →
`welcome` with a peer id, a slot, the count and the host's sync model, or `refuse`: full /
already joined / not a host / wrong model / wrong version). **Every side plays one sync model,
the host's**, and a join names none: the `hello`'s
model byte is 0, the `welcome` names the host's (`session.wireModel`: 1 lockstep, 2 rollback, 3
state sync; `NetSession.host_model`), and the joiner plays it (`live.Options.model` null until
then; `Live.syncModel()`, `net_status`'s `model` empty until the welcome) — `net: joined as player
2 of 2; the host plays rollback`. What the model brings comes from the host too: lockstep's delay
and round trip, whether players drop in, and the digest interval (`start`'s body). Every join the
engine prints or returns — `zigame serve`'s line, the docs' examples, a page link — names no
model. A joiner may still name one (`--model`, a page's `&model=`, `zigame.net.join`'s `model`, a
`join_game` row's value); a host on another refuses it with its own in the refusal, so neither
side runs a match the other cannot read (until 2026-12-06 a lockstep page joined a rollback host
and ticked). The joiner stops and says so — `net: the host refused the join: it plays state_sync,
and this joined as lockstep (join without --model and it plays the host's; a page, from the link
without &model=)`, the page "The host at … refused the join" (docs/WEB.md → "Joining a match") —
and the host logs whom it turned away (`net: turned away a joiner at <address>: it joined as
lockstep, and this match is state_sync`) and plays on. A name a script or a row gives that is no
model plays the host's, and the log says so.

**Another version of the game, or of zigame,** is turned away in words that say which copy is
older: "Two versions that meet", below.

A peer id is never one a player still holds (the counter wraps after 254 joins and
skips held ids). A relay or broadcast tries every peer: one whose reliable window is full misses that
message (a reliable custom message is not resent to it) and costs the others nothing. The host tells everyone of everyone (`peer_joined`, `peer_left`), says `start` with the
player count when the match begins, and **relays**: a client's frames and digests reach the
other clients through the host (star topology — one address to know, one NAT hole). A `ping`
every 250 ms carries the sender's tick; the `pong` echoes the send time with the answerer's,
so every side has an RTT and where the other's tick is now (`Peer.tick_offset`). Five seconds of silence is a `peer_left` with `timeout`; a client whose host fell silent hears
`host_lost`. A side whose frame waits longer than that for a slow graphics driver (docs/RENDERING.md →
"Spikes") is not silent: it sends a bare packet header every 250 ms meanwhile (`Live.stillHere`), the
host and a client alike, and one that joins and has not read its welcome yet. It does so for a minute
(`live.still_here_most_ms`): a driver that is not done by then may never be. Nothing else goes out and
nothing is read, the match's clock stands still, and after the halt that side catches up as after any
other. It is no `ping`, whose answer that clock would measure as a slow line.
Non-`hello` packets from unjoined addresses are dropped, peer/slot/player counts and
message `Kind` tags are validated before dispatch, and `.pong` round-trip arithmetic is clamped so a
forged timestamp cannot overflow. Lockstep and rollback enforce `block.slot == sender_slot` on client
input blocks, `input_wire` and `state_sync` refuse `maxInt(u64)` and out-of-range ticks, state-sync
spawns parse and validate component JSON before creating an entity, and `replication.zig` rejects
non-finite (`NaN`/`Inf`) floats on the wire.
**What a joined peer can make this machine keep is bounded** (`session.InboxLimit`): at most
1,024 messages or 256 KiB waiting from one peer in the custom and the edit inboxes (4,096 or
4 MiB in the sync model's, which the driver drains every frame); past that a message is dropped
and counted (`Stats.inbox_dropped`), a kind nobody here reads is never kept, a match with no
`Planet` drops edit messages and one with no scripts custom ones, and the scripts are handed at
most 64 custom messages a frame (`live.max_custom_per_frame`).

## Two versions that meet

One player updated the game yesterday and the other did not. Two copies play together only when
they are the same game (the game identity: `project.json` less its `name`, and the open scene) on a
zigame that speaks the same protocol. When they are not, both sides say in a player's words which
copy is the older one and who has to update. Nobody is told a protocol number.

| Who | What it says |
| --- | --- |
| a joiner whose copy is older | `update the game: the host has a newer version (1.2.0; this is 1.1.0)` |
| a joiner whose copy is newer | `the host has an older version of the game (1.1.0; this is 1.2.0): ask them to update it` |
| the host of the older copy | `update the game: a player with a newer version (1.2.0; this is 1.1.0) could not join` |
| the host of the newer copy | `a player with an older version of the game (1.1.0; this is 1.2.0) could not join: ask them to update it` |
| both, with nothing to tell them apart by | the joiner: `the host's copy of the game is not the same as this one: update the game on both sides` |

The versions are the game's own (`version` in `project.json`, so raise it with each build players
get), or where those are the same or missing, the zigames the copies were made with: `(made with
zigame 1.2.0; this one with 1.1.0)`. When the names differ too it may be another game altogether,
and the words say both: `the host plays another game, or a newer version of this one (…)`. The host
plays on.

**Whoever joins may be a stranger**, and so may a host. Of what another copy says of its version only
the numbers are shown, and that it is a `pre-release` when it is one: the rest of a version can be made
to read as a web address. A text that is no version (`1.2.0`, `1.2.0-rc.1`) is taken for none. A host
answers every joiner it turns away, and is told of one an address for the same answer in ten minutes,
never two within five seconds (`src/net/turned_away.zig`).

**How the two find out** (`src/net/about.zig`). A `hello`, a `welcome` and a refusal end with what
the copy says of itself: the zigame it runs on, the game's version and its name, each a length and
its bytes, 48 at most. A reader that knows nothing of it stops before it, so 1.0.0 reads the
messages it always read. A `hello` on another protocol, or for another game identity, is answered
in the joiner's own version and for the joiner's own game (`session.answerOther`): the header and
the message framing are what every version reads alike, and any other packet would be dropped
unread. ⚠ Every later version keeps that part where it is and adds after it.

**A zigame before 1.1.0** says nothing of itself:

- as the joiner it is told what it can read, and prints its own words for it;
- as the host it answers another version with nothing. After 10 s the joiner says `no answer from
  the host: it is off, out of reach, or has an older version of the game (ask them to update it)`.

**Two zigames can play one match** when both speak the same protocol and the game is the same (one
of the two ran it with `--this-engine`). Each side logs that they differ, and a desync between them
says so first: a different zigame may compute a different world from the same input.

## Lockstep

Every peer sends the frame it is pressing for tick `T + delay`, and tick `T` runs only when
every slot's frame for it is here; otherwise the frame **stalls** (counted, never a
divergence). Input messages go unreliable and are **repeated until acknowledged**: every
message carries the sender's **acks** — for every slot, the first tick it does not hold yet —
and, for each slot the link needs from this side, every frame from that link's own ack on, at
most `max_window` (32), run-length coded (below). So a lost datagram costs nothing (the next
message repeats what it carried), a frame stops crossing the wire once the link has it, and a
burst of loss of any length is recovered from, because a sender restarts at the link's ack.
Until 2026-10-02 every message carried the last twelve 20-byte frames of one slot: 250 bytes a
tick whatever was pressed, and a frame that slid out of the twelve was never sent again, so
with a delay over eleven ticks a burst left both sides waiting for it forever
(`lockstep_tests.zig` → "a burst of loss longer than any message's window"). Rollback sends the
same message since protocol 3 (`net/input_links.zig` is the half both models share; "Rollback"
→ "The wire" below).

In the star a client sends its own slot to the host; the host sends each client every other
slot's frames it holds — its own and the other clients' — from **that client's** acks,
re-encoded rather than relayed verbatim, so a frame lost between the host and one client is
resent by the host alone. Messages go out from `update`, after what arrived is taken, so a
client's frame is passed on in the frame it reached the host. A new link holds nothing until
it says otherwise: nothing is assumed about the empty frames a peer started with
(`Links.linkFor`). ⚠ Never guess what a link holds: two sides may start with different delays
(a live lockstep match once did; a live rollback match picks its own delay on each side), and a
frame this side wrongly thought a peer had is never sent — the live lockstep test stalled for
good that way.

Every side must start with the same delay — the first `delay` ticks run on empty frames
everyone agrees on, and a side that started with more of them ignores the real frames another
sent for those ticks. A live match therefore runs on the HOST's numbers: its `--delay` (or
none) and its worst round trip travel with `start` (`NetSession.match_delay`, `match_rtt_ms`),
and every side makes its model from them. Until 2026-10-02 each side picked a delay from its
own round trip and a press in the first ticks was a desync (`live_tests.zig` → "every side runs
on the host's delay": digests `9eba184d…` against `bbe12065…` with delays 2 and 6).

The delay covers the wire: `Lockstep.delayFor(latency, jitter, hops, min)` is the one-way trip
in whole ticks (twice with three or more peers, because a client's frame crosses the host)
plus one to capture (`delayForRate` counts it in ticks of a slower rate). Every
`digest_interval` fixed steps (60: once a second) each peer sends the digest at the tick's
start, reliably, and compares it with a peer's. During a match the session pings once a second
(`driver.lockstep_keepalive_ms`; the lobby's 250 ms measured the round trip the delay is chosen
from, and every tick's input already proves the link alive).

### The input message

`net/input_wire.zig`, a bit stream (`quantize.BitWriter`, least significant bit first) padded
with zero bits to a byte:

| Field | Bits | What |
| --- | --- | --- |
| `base` | varint | the tick the others are written against: lockstep's next tick to simulate, rollback's oldest ack |
| `ack_count` | 4 | slots acknowledged, 0 … 8, from slot 1 |
| `held` × `ack_count` | varint | the first tick of that slot the sender does not hold, minus `base` |
| `block_count` | 4 | slots with frames, 0 … 8, each at most once |
| `slot` | 3 | the block's slot, minus 1 |
| `first` | zigzag varint | the block's first tick, minus `base` (a link that is behind needs older ones) |
| `count` | 6 | frames in the block, minus 1 (1 … 64) |
| per run: `length` | varint | ticks this frame holds for, 1 … what is left of `count` |
| per page: `buttons?` + `xor` | 1 + varint | the page's 64 buttons differ from the frame before's: their XOR |
| `axes?` + `mask` + values | 1 + 8 + 16 each | which of the page's 8 axes differ, and their new values |

A frame has the pages of the reader's own map ("Input frames": one for every map of up to 64
digital and 8 axis actions, which reads as protocol 6 did), and a page that did not change costs
two bits a run: six ticks of a 200-action map, a press past the first 64 and a tenth axis
pushed, are 19 bytes. "The frame before" is the previous run's, and the empty frame for a
block's first run, so a block reads on its own. A held key over twelve ticks is one run — 8
bytes where twelve 20-byte frames were 240; a two-peer message with a held key is about 13 bytes
of body. `decode` refuses a stranger's message whole: a count past its bound, a run of length 0
or past its block, a slot twice, a tick past 64 bits, trailing bytes, padding that is not zero,
a bit or an axis past the reader's own map, every strict prefix. The
fuzz target `net_packet` reads every delivered message (and its whole input) as one and holds a
message it accepts to reading back the same once written again.

### The lockstep tick rate

A project may run lockstep slower than the 60 Hz fixed step: `project.json` → `"net": {
"tick_rate": 30 }` (Settings → Network; docs/PROJECT_FORMAT.md → "Network"; 60, 30, 20 or 15; read
and checked by `project/net_settings.zig`). It is the game's,
so every peer agrees by construction — the game identity hashes the manifest. The shared
`Driver` reads it at its first frame: a tick's first frame sends this slot's frame and takes
everyone's, and its later frames step the game again on the same frames, so the game still
moves every 60 Hz frame while half the frames cross the wire. The delay is counted in the
slower ticks (`--delay 3` at 30 Hz is 100 ms), a digest stays once a second, and every tick
count the driver answers (`net_simulate`'s `ticks`, the live log, gate 25c) stays in fixed
steps. A button pressed in a frame no tick sends (between two ticks, or during a stall) goes
out with the next frame sent, so a one-frame tap still reaches the game
(`tick_rate_tests.zig`); in rollback one pressed in a wait frame does too. Rollback and state sync
ignore the rate: they send and step every frame.
Swarmfall runs at 30 Hz, as its crowd always stepped.

## Rollback

The local frame is applied after a small delay; a remote slot whose frame has not arrived is
**predicted** to keep pressing what it last pressed; and **every tick's state is saved before
it runs** (`SaveRing`, the last nine ticks). When a remote frame lands for a tick already run
and is not what was guessed, the driver restores that tick's save and re-simulates to the
present with the truth — at most `max_rollback` (8) ticks. **Wait frames**: a peer never
runs more than eight ticks past the oldest tick it has not confirmed from every slot, so the
truth is always still restorable when it lands, and both sides hold to that rule, so neither
drifts. The input delay follows the measured RTT (`delayForRtt`: the one-way trip in ticks
less what a rollback absorbs, plus a margin; 1 … 12), or is fixed with `--delay`. A tick's
digest is recorded with its save and exchanged once every slot's frames before it are known
and no rollback below it is pending.

### The wire

Rollback's input message is lockstep's ("The input message" above; `net/input_links.zig` is the
code both models share): unreliable, every message carrying the sender's acks — for every slot,
the first tick it has not **confirmed** — and, for each slot the link needs from this side, every
frame from that link's own ack on, run-length and delta coded, **repeated until acknowledged**;
in the star the host re-encodes every other slot for each client from that client's acks. What
rollback keeps of its own:

- **a frame goes out in the frame it is made** — input latency is the game, so nothing is
  batched: `submitLocal` marks a message due and the same frame's `update` sends it, after
  taking what arrived (the freshest acks; the host passes a client's frame on in the frame it
  arrived). `rollback_tests.zig` → "a frame goes out in the frame it is made" holds it: across a
  20 ms link the other side has the frame 21 ms later;
- **its base is its oldest ack**: rollback runs past frames it has not got (it predicts them),
  so a slot may be held below the tick it runs, and every `held` must be at or past `base`;
- a message repeats at most **64** frames of a slot (`rollback.max_window`, lockstep's is 32): a
  link's ack lags a round trip, and at rollback's widest delay a round trip is past 32 frames;
- confirmation, prediction, the wait rule and the digests are what they were: at the same seed
  the two-peer runs roll back on the same ticks as before (below).

A burst of loss of any length is recovered from, because a sender restarts at the link's ack.
Until 2026-10-03 every message was the last twelve 20-byte frames of one slot, relayed verbatim
by the host — about 16.9 KB/s a peer whatever was pressed — and a frame that slid out of the
twelve during a burst was never sent again: with a delay past about four ticks both sides
waited eight ticks past it for good (`rollback_tests.zig` → "a burst of loss longer than any
message's window": stuck at tick 140 with 260 waits; now 378 ticks, 22 waits).

### The save

`net/state_snapshot.zig` captures, as bytes:

- **the world** (`ecs/world_snapshot.zig`): every store's raw component bytes with their
  entities — a hidden store (a particle pool) rides along — the entity allocator's next id
  and free list (so an entity made after a restore gets the id it got on the first
  timeline), the alive table, every name, parent, child list and the root order; restored
  through `World.clear`, one revision bump. An entity stays who it was for whatever follows it by
  its id. One that comes back on an id another entity had since counts as born then
  (`World.bornAfter`): it starts its own sound over, and has no last place on the screen to be
  blurred from;
- the frame counter, the simulated clock and the scene fade;
- what a script turned that is no component: how fast the game goes (`zigame.time.scale()` says it; it is
  1 from the first tick of another level), whether it took the mouse, and that it asked for the end of the
  game, though a program that has ended by then does not come back;
- the events waiting for the next frame's reaction rows (a script's `zigame.emit` and the
  variables it wrote): the frame a rollback goes back to hears what the one before it said;
- **which scenes are loaded, the level being played and its clock** (`gameflow_ops.Moment`): a scene
  that joined, left or replaced the others in a tick that is taken back did not, and does so again
  when the tick runs again. Which levels a player has completed is theirs, not the match's;
- **the words on the screen** (`subtitle_ops.Moment`): a line said in a tick that is taken back goes,
  and one it had taken the place of is up again, for as long as it still had;
- **every slot's input snapshot** (the previous-frame state `pressed` and `released` edge on);
- **the scripts** (`scripting/snapshot.zig`): each instance's `self` (with `self.state`),
  its chunk's environment (the globals it set), the upvalues of its functions (a chunk-level
  `local ticks = 0` is state), timers, listeners, the events emitted this frame, and
  `math.random`'s xoshiro state — encoded as plain data (nil, booleans, integers, floats,
  strings, tables of those, entity and cancel handles). Restore works **in place**: `self`,
  the environment and every table still there are cleared and refilled, so a closure
  holding one sees the rolled-back values. An instance the save has and the runtime has not
  is made again (its chunk run, `on_start` not — the save holds what `on_start` did); one the
  runtime has and the save has not is dropped without `on_destroy` (on this timeline it
  never existed);
- **every crowd's rows and clock** (`crowd.Crowds.serialize`, the lockstep save's format): a
  crowd lives outside the ECS, so the world's bytes alone left a taken-back frame's units
  walking on (until 2026-10-01). Restore syncs the crowds to the restored world first, then
  puts the rows back. The bytes grow with the units: a crowd of thousands rolls back, a swarm
  of 250,000 is a lockstep game (docs/SCALE.md);
- **what plays** (`effects/rewind.zig`): of every effect its record (which, where, since when,
  its settings), never a particle. So `zigame.effects.playing` and `count` answer in a frame
  that runs again what they answered the first time, and what only a wrong guess had started is
  gone. The eye and the ear are not taken back: what the frames start again goes on from what is
  on the screen, and its sound is heard once (docs/EFFECTS.md → "Online").

The mixer is not in it, and keeps what the last ticks did instead: a sound that a tick started before
it was taken back goes on when the tick asks for it again, and stops when it does not. One that it
stopped, paused, turned down or replaced on a wrong guess is heard again, where it would be by then
(docs/AUDIO.md → "Where audio runs in a frame"). A cue's effect is entities of the world, so it goes
back and comes again with the rest.

What it cannot carry is said, not hidden: a function, a userdata or a table met twice is kept
**by identity** (right for code, a documented gap for anything else) and every such value is
a `Warning` naming the script and where it sits; a **coroutine** (`zigame.spawn`) cannot be
rewound and is cancelled on restore, with a warning. ⚠ A rollback game keeps its state in plain
tables, `self.state` and locals of numbers, strings and tables.

While the driver re-simulates ticks it has run once, `Session.resimulating` is set, so the
injectors do not count their presses down a second time: an injected `press` of three frames
is still three real ticks long. A controller feels a rumble once, for as long as it was asked for.

**The simulation goes back too**, in 3D and in 2D: bodies, contacts, joints, characters,
vehicles, ropes, characters that fall or lie or are rocked by a push, and the ground that stands in it,
all of it to the bit (docs/PHYSICS.md → "Going back a few ticks"). Ground that can be dug is in it as well: a dig that a
wrong guess made is filled again, the rocks on it are back, and what slept there sleeps, wherever
each machine's camera looks. At the match's first tick every machine makes its
simulation new, its bodies at rest where their `Transform`s say, whatever the game did before. A
scene in which no body has stood yet copies nothing. Every template and example plays a rollback
match as it is: a simulated minute each at 60 ms ± 20 with 5 % loss, about 340 rollbacks and 1,370
ticks run again a peer, in sync.

**So do agents**: where each `NavAgent` is on its way, whose turn it is at a door or a ladder, and the
ground they walk on (docs/NAVIGATION.md → "Over a network"). A scene without one copies nothing.

Two things cannot be put back: a simulation larger than 64 MB, and agents and ground that change
more than 64 MB. Each is refused with a sentence, in `net_simulate`'s answer or as an error in the
log and in `net_status`'s `note` when a live match comes to it. State sync runs both.

**A `Cloth` stays where its machine has it**: it is for the eye. No save has it, no digest counts
it, and a tick that is run again does not move it. So a rule may push a garment about, and a rule
that asks where one is gets no answer: `zigame.cloth.stats` and `.particle` give nil, `.impulse` and
`.grab` give 0, the same on every machine, and the log says so once.

**No script changes fur in a rollback match**: it stays as it was when the match began. To take one stroke
back, every picture of that mesh is read from its files again, about a tenth of a second for maps of 1024 by
1024. So the tools of `zigame.fur` change nothing (they answer 0, a cut `changed` 0, `restore` `false`), the
same on every machine, and the log says it once. Lockstep and state sync have them all.

Measured (debug build, the gate's two-player scene): a save is 3,548 bytes, taken in 0.2 ms
typically and 2 ms at worst; a restore is the same; the ten-minute rollback gate re-simulated
27,000 ticks in 66 s of wall time. The event trace and the perf timings are not in a save (the
trace's re-simulated frames are the truth), nor is the audio mixer. Of the screens it has which
ones the game shows: "A menu in a match" below.

## State sync

Physics does not roll back cheaply at scale,
and a party game cannot hide lockstep's input delay, so a physics game runs the third model:
**host-authoritative state sync**. The host simulates everything; clients receive what
changed, draw the others slightly in the past, and predict only their own player.

```
src/net/
├── quantize.zig            the bit stream; positions to the millimetre, smallest-three rotations, bounded floats, varints
├── replication.zig         what a `Replicated` entity sends, from the registry: layouts, records, deltas, applying a record
├── state_sync.zig          the model's shared half: options, numbers, the input message, the authority rule
├── state_sync_host.zig     the host: input frames by tick, snapshots by priority, baselines, who is told of what
├── state_sync_client.zig   a client: the jitter buffer, interpolation, extrapolation, prediction and correction
├── scene_record.zig        a scene as the host's game came to it: what whoever loads it has without being told
├── roster.zig              what appears and what goes, told to one client: one stream, packed against what it was told before
├── description.zig         what it is told of one thing: enough to make it, with the parts under it
├── host_roster.zig         what the host holds for what a client has
├── client_roster.zig       the client's half: a thing comes and goes when the picture gets there
├── state_sync_part.zig     a state no snapshot could carry, in parts: what goes, and what a client shows of it
├── story_share.zig         time lines, conversations and quests: who has them, and a client's clocks between snapshots
├── relevance.zig           which entities a client has at all: whose they are, how far, in which room, whether they are seen
├── rooms.zig               the level's `Room`s, and what is seen from which
├── sight.zig               whether a player could see a thing: rays from their eyes, ahead by their ping
├── sight_turns.zig         whose turn it is to look: a snapshot's rays shared between the players
├── lag_comp.zig            the players' pose history, and a query as a slot's client saw it
├── judge.zig               fair hits: whom a player's blow meets where they saw the others, and who was behind cover
├── pose_shapes.zig         the geometry of a past pose: a moving sphere, a box, how near a line comes
├── shot_log.zig            the last blows judged, for the tool and the debug draw
├── actions.zig             a predicted action on the wire: the client's outbox, the host's inbox, the answers
├── client_actions.zig      the client's half: predictions on top of the snapshots, handed back or taken back
├── host_actions.zig        the host's half: each action once, in order, in its tick
├── done_once.zig           a gun, lever, plate or coin that a rule of the host's and an action both work: once
└── shelf.zig               what the authority rule takes off a client's world, for a handler to work on
```

### `Replicated`

A component (category *Network*) that puts an entity into the shared state:

| field | default | what |
| --- | --- | --- |
| `fields` | `""` (= `Transform`) | what the host sends: components (`Transform`) or single fields (`Rope.length`), comma-separated. Naming a component also sends **whether the entity has it** |
| `velocity` | `true` | send the physics body's velocity: clients extrapolate with it and correct their player by it |
| `priority` | `1` | how much it matters next to the others when a snapshot is full |
| `precision` | `0.001` | the step a position is sent in, metres |
| `relevance` | `0` | how far from a client's player it is sent **at all**, metres; 0 is everywhere, or as far as `net.relevance` says — "Who is told" below, like the next four |
| `audience` | `everyone` | who it is for: `everyone`, its `team`, its `party`, its `owner`, or whoever is told of one of its `parts` |
| `sight` | `false` | told only to a client whose player could see it |
| `always` | `false` | no distance, room or wall keeps it back |
| `rate` | `0` | times a second it is sent at most; 0 is with every snapshot |

`fields` can't name what a script declares (`zigame.fields`). A client has those values as the
scene has them, or as they were when the thing was told of, and hears of no change after that
(`player:set("Script", { speed = 9 })`). Make such a change in an action ("Predicted actions"),
which the player's own machine runs too, or keep the number in a component and name that. The same goes for
fur that a script changed (`zigame.fur`): nobody is sent it, so change it on every machine.

An entity's `Effect` is best sent as `Effect.playing` when it ends by itself: 45 bytes a hit for the ready
`hit_stone`. The number of its starts goes along, so everybody sees and hears a hit that comes while the
last one's mark is still there: docs/EFFECTS.md → "Online".

Nothing is written per component: `replication.zig` builds a **layout** — one slot per
field, lane or row field — from the registry's own `FieldDescriptor`s, and the descriptor
decides the codec:

| field | how it travels |
| --- | --- |
| `vec2`/`vec3` (a position, a scale) | whole steps of `precision` (1 mm), as the difference from the baseline |
| the velocity | whole steps of `precision × 10` (1 cm/s) |
| a quaternion (`vec4` with `quaternion`) | smallest three: 2 + 3 × 10 bits, under 0.2° |
| a `float` with finite `min`/`max` | 16 bits over the range (24 up to a range of a million), in steps of a power of two: a whole number arrives whole |
| any other float | its own 32 or 64 bits |
| `int`, `enum`, `entity` | a varint (the difference, for an int) |
| `bool`, a component's presence | nothing but the "changed" bit |
| `string` | its bytes, when it changed |
| a row table (`Variables`) | its count and every field of every row, as above |
| the rows of a `Ragdoll`, a `LimbIk`, a `PosedBones` or a `BlendShapes` | how many there are, then those: one that isn't there costs nothing. A shape's weight goes in steps of 1/1024, and its name once: when shapes come and go, the others are found again by theirs. Forty shapes on their way are 57 bytes a snapshot |

An entity's state in its slots is a **record** of integers — what both ends compare bit for
bit. A snapshot entry is the record as its difference from a **baseline**: one bit per slot
(changed or not; one for all of a `Ragdoll`, a `LimbIk`, a `PosedBones` or a `BlendShapes` in which
nothing changed, and one for each row of it that stayed the same when something did), then each changed
slot's value. The baseline is the newest record that
client **acknowledged** (the host keeps every snapshot until then; a client acknowledges a
snapshot only when it read all of it), or the layout's default record for a first send. It is
good however old it is, until the client was sent thirty newer ones of that entity: a client
keeps the last 32.

### The host

- **One tick numbering.** The host starts ticking once it holds every client's first
  `buffer` frames (the jitter's slack: `--delay`, or both ways' jitter plus two ticks), and
  from then on its tick `t` runs on every client's frame `t`. A client's tick and the host's
  tick of the same number took the same input for that client's player, which is what makes
  a correction a measurement rather than a guess. A frame that has not arrived is the last
  one held (a *late input*, counted). Input messages carry the last twelve frames, so one
  lost datagram costs nothing.
- Every `snapshot_interval` ticks (2: thirty a second) it captures each `Replicated` entity
  once and builds a snapshot **per client**: the client's own player always, then whatever
  differs from that client's baselines by the **priority accumulator** — the entity's
  `priority` over `1 + distance / 10 m` from that client's player, added up for every
  snapshot the entity waits — until `snapshot_budget` bytes (1,000) are spent. What does not
  fit waits, and its accumulator grows. The client's own player may take the whole message
  (1,168).
- **What no snapshot could carry goes in parts** (`state_sync_part.zig`: 64 quests that all change
  in one step, a full table of variables, a character heard of for the first time that lies and
  has every finger bent by hand): as many whole rows as there is room for, the same ones until
  the client has them, then those behind. Each is told from the row in its place, a shape of a
  `BlendShapes` too: a part can hold one name twice. A client keeps what it has of the rest until it comes,
  one round trip later for each part. Where the thing is goes in every part. A **fall** goes whole
  or not at all, before the rest: never a body with half of its bones. When it alone is longer
  than the budget, it may take the whole message once it is the first in turn.
- An entity whose `fields` can't be sent (a name that isn't there, more than 2,048 slots) is left
  out, and the log says so once, with the reason.
- What appears and what goes is told beside the snapshots, out of the same budget: "What
  appears and what goes" below.

### A client

- **The others, in the past.** Each entity's records wait in a jitter buffer (32 an
  entity); the render clock runs `interpolation_ms` (100) behind the newest snapshot and
  draws each entity blended between the two records around it (positions lerped, rotations
  nlerped, the rest stepped). With nothing newer it is carried forward at its velocity (up and
  down, a `CharacterBody` on the ground has its ground's: who stands still stays put) for at
  most `extrapolation_ms` (250); when fresher data then puts it somewhere else, the jump is
  not drawn but faded out over a few frames (a visual offset, 15 % of it a frame:
  `snap_max_cm` is the largest), and what IS drawn is held to its velocity: a step it does
  not explain is a **pop** (`pop_max_cm`).
- **The scene's clock is the host's** (`scene_clock.zig`), of the moment the others are drawn at. A tide, the
  waves of a `Water`, the clouds and what a material moves by itself are made of that clock, so they are where
  the host has them, for who joins late too, and a boat lies on the waves it was floated on. The host says it
  four times a second (16 bytes); a client's is brought there at once when it is more than a second off, a
  little at a time otherwise, and never goes back. Behind a screen that stops the world the clock stands: on
  every machine that shows it, and on a client also where only the host's world is stopped, for while the clock
  stands every snapshot says so, and so do the first eight when it goes on. `zigame.water` asks by it. `zigame.time.elapsed()` stays the
  machine's own: a script counts by that, and it may not jump.
- **What the host puts elsewhere is there at once**: a respawn, a portal, a bullet out of its
  pool. A step of more than `correction_jump` (3 m), and of more than twice what the thing's
  speed makes in that time, is neither blended nor faded, so nothing slides through the walls.
- **The authority rule** (`state_sync.stripForClient`). On a client, everything that is not
  its own player keeps only what draws it and what it collides with, in every scene ("The next
  level" below says what a game from 1.0.0 does): scripts are switched
  off, the behaviour components (a `NavAgent` too: the host walks it) and the physics drivers
  (`ActiveRagdoll`, `Grab`, `Vehicle`,
  `Buoyancy`, `CharacterBody`) removed, a replicated dynamic body becomes a **kinematic
  trigger** (`state_sync.proxyBody`; `predictedBody` turns it back) — moved where the snapshots say and pushing nothing, because being shoved by where
  a crate WAS half a second ago is a worse error than the host's shove arriving as a
  correction — and a `Breakable` breaks only when the host's does: the client shatters its
  copy when the host's loses its body (the pieces are the client's own). A `SpriteAnimator` stays,
  without its rows: a torch flickers by itself, a guard plays the clip its state says when
  `SpriteAnimator.state` is sent, and one whose `Sprite.frame` is sent shows the host's cell. What is
  taken off waits on a shelf for "Predicted actions" below.
- **The own player, predicted.** The entities under the `PlayerSlot` a client plays run on
  its own frames at once. After each tick the client writes down its player's centre of mass
  and velocity; a snapshot of the host's tick `t` says where the host had it after the same
  input, and the difference is the **correction**: measured (`corrections`, max and mean in
  cm), then paid in over the next ticks — `correction_rate` (0.2) of what is owed a tick, at
  most `correction_step_max` (5 cm) — by **moving** every body of the player by the same step
  (`PhysicsWorld.shiftBody`, a rigid move that keeps the pose and the velocity) and adding the
  same share of the velocity owed (`addVelocity`: a `CharacterBody` still does the `move` and
  `jump` its script asked of the next step). The ticks written down since are shifted too, so the next
  snapshot measures only what is new. More than `correction_jump` (3 m) is paid at once: the
  host put the player elsewhere. ⚠ Never pay a position correction as a velocity: on a
  ragdoll standing on its feet, friction takes part of it during the step, and Knockabout's
  corrections were 43 cm that way, 3 cm moving the bodies (the gate found it).
- **The props it touches, predicted too.** A replicated body that is dynamic on the host,
  belongs to no player and **stands still** is brought to the present and simulated by the
  client (dynamic, solid) while it is within `prediction_radius` (1.5 m) of the own player,
  corrected the same way; far away and at rest again, it goes back to being drawn from the
  snapshots. The crate a player shoves or carries moves when the player does. A prop that is
  MOVING is moved by somebody else, whose input the client has not got: it stays drawn.

What prediction cannot see is said, not hidden: another player is drawn in the past, so a
bump between two players is not predicted (Knockabout's workers pass through each other on
a `workers` collision layer that ignores itself), and a crate somebody else carries is a
trigger on the client.

### What appears and what goes

A `Replicated` entity that appears on the host appears on every client it is relevant to, and
goes there when it goes. A client is told of both, and of what leaves its relevance or comes
back, in **one stream** (`roster.zig`) over the reliable messages, cut where a message is full: nothing
is too big to tell of (up to 64 KiB for one thing), forty bullets share a message, and what
does not fit now is told next, the nearest first.

- **A thing comes whole** (`description.zig`): its name, its parent, its components as JSON,
  less what stands at its default, and **its parts** the same way: the entities under it that have no
  `Replicated` of their own (the model under a body, the lamp on a cart). They leave a player's
  world with it and come back with it. When the host destroys it, its message says which of them
  went too: the crate a truck leaves behind stays on every screen as it does on the host. At most
  128 come along; past that the log says so, and a part gets a `Replicated` of its own.
- **A thing like the last one costs a small part of the first.** Both ends keep the last
  32 KiB of what this client was told, and a run of bytes that is in there is told as where
  it is: a bullet described in 275 bytes costs 260 the first time and 23 after that. A prop that comes,
  stands half a second and goes costs a client 89 bytes, headers and state told.
- **It comes and goes when the picture gets there.** Each entry says the host's tick, and a client
  draws the others about 100 ms in the past: a bullet is drawn from the muzzle to the wall,
  and the crate that was there before another one on its id is drawn until it went. What this
  person acts on is in the present and comes and goes at once: what is their player's, what an
  action of theirs made or took, and what is within `prediction_radius` of them (the coin
  under their hand). What stood there all along and is theirs to see only now comes at once too.
- **A player's own things come in one piece.** They are told before all the rest, whatever is left of
  the budget, and made when the last of them is in: a script on a player made of nine things finds the
  other eight as it starts.
- **State from the first snapshot on.** A client is sent a new thing's state before it has
  said that it has it, once that differs from what it was told; the entry says which thing it means, so
  it is never taken for the one before on the same id. A thing that stands still since it was
  told of costs no snapshot anything.
- **The budget is shared.** Of `snapshot_budget` three quarters at most go to telling of what
  appears, and the snapshot keeps a quarter at least: a hundred things at once arrive over
  a second, and nobody's movement stops for them.
- **What a host can have a client keep is bounded**: 4,096 things, and 8 MiB of descriptions that
  wait for their moment. What is past that is not made. From a host that speaks of a moment more
  than a minute after its newest snapshot nothing new appears any more, and the log says so.
- **What a client can have the host keep is bounded too**: a client that never says what arrived is
  told of nothing new while about 75 KB of it wait, twice what a line takes in one round trip. Once
  it says so again it is told of the rest, as the world is then.
- **In another scene it begins again** ("The next level" below). A client whose game loads one says
  so and forgets what it was told. When the host's game is in that scene too, it is told in the same
  stream that what follows is about it, what of the scene is gone, and what appeared since: what
  one who joins late is told. That is once a second at most, however often a client says so.

### Who is told

The priority accumulator decides how soon a client hears of an entity; **who is told**
(`relevance.zig`) decides whether it has it at all. What a client is not told is not on that
machine: it costs nothing, and a changed client cannot show it. Everything is told to everyone
until something says otherwise:

| what keeps it from a client | set by | for |
| --- | --- | --- |
| it is **for others** | `Replicated.audience`: `team` or `party` (the `Team` of the thing, or of what it is under, is not the player's), `owner` (only the player whose it is; no one's, the host alone) | a team's plan, a party's chest, a purse |
| it is **too far** | `Replicated.relevance`, metres from the client's player (the mass-weighted centre of the replicated entities in its `PlayerSlot`) | anything in a large level |
| it is in **another room** | a `Room` around it that the player is not in, and that theirs does not open to | a house, a dungeon |
| **something solid hides it** | `Replicated.sight` | the enemies of a match where seeing them first counts |

A project says it once for every `Replicated` thing: `project.json` → `"net": { "relevance": 60,
"sight": true }` (Settings → Network; docs/PROJECT_FORMAT.md → "Network"); a thing's own `relevance` counts instead. **`always`
lifts the last three**: the score, the round timer, what the whole match must know. So does having no
`Transform`. A client's own things are always told to it, and one with no player yet has all that is
not for others.

- **A tree decides as one**: the topmost `Replicated` ancestor's place, radius and sight count
  for every replicated entity under it, so a player's or a cart's parts leave and come back
  together. The audience is each thing's own on top of that: a purse under a player everyone sees can be
  that player's alone. It is for whole things, so a secret goes on an entity of its own.
- **What only holds its parts together decides for none of them**: `audience: parts`. A ragdoll's root
  stays where it began while the body goes about, so each part is judged by its own place, and the root
  is told, with all that is on it, to whoever is told of one: nothing secret goes there. A server gives such a root this by itself ("A dedicated server"
  below). A player who is one stands where its parts are, by weight.
- **A `Room`** is a box: half its size, and an offset. Its name is the entity's; `opens_to` names the
  rooms seen from it, and it from them (either of the two may say it), and `outside` is where no room
  is. What stands in no room is told everywhere. A player hears of a room `margin` metres (2) before
  they are in it. A door that opens is a `set_field` row that writes `opens_to`. What stands in a level's
  first 256 is kept apart. Of a room past them everybody is told what stands in it, and the log and
  `net_status`'s `note` say so; who is in it sees what it opens to, as in any other.
- **Rooms and sight go by the player themselves**, and so does how far a cue with a `range` carries: of what
  has their `PlayerSlot`, the one the engine walks or steers (a `CharacterBody`, a `PlayerController`, a
  `Vehicle`, a `Fighter`), else the oldest. A chest or a turret of theirs in another room opens that room
  to nobody.
- **Sight is asked by the host**, with rays from the player's eyes to a thing's middle, top and sides (of a
  character that lies, to the box round its limbs), ten
  times a second. A wall is a solid body no force moves with something opaque to see on it: a shut
  door hides, glass and an invisible fence do not. It looks **ahead by the player's own ping**, the way they run
  and a step to each side, so what is round the corner is there when they are. A team mate, and
  what is within 3 m, is told whatever stands between. The eyes are the player's, not the camera's: with
  a camera behind them that sees over a wall, leave it off.
- **How big a thing is, its body says** (`RigidBody` and `Collider`, or a `CharacterBody`), or else a
  built-in shape or a `Sprite`. One with none of them, a model from a file with no body, is told
  whatever stands between, and `zigame check` says which: the host has no other way to know that its
  head is over the fence.
- **The rays are shared.** At most 2,048 a snapshot, for all clients: the players take turns, and what
  waited longest comes first, a player before a crate. With 16 players and 200 things behind walls
  whoever comes into plain view is there within half a second, and in a smaller match with the next snapshot.
- **Leaving has a margin**: 1.2 × the radius, a metre from the room's walls, three quarters of a second after
  it was seen last. One standing on the edge does not leave and come back every snapshot.
- **The weather is told like anything else**: a `Weather` is state of the game. Lockstep and rollback have it
  by themselves, and rollback takes a storm back with the tick that called it. In state sync each machine
  goes on with the scene's own, so what a script changes of it at the host reaches the others by a
  `Replicated` on the same entity with `fields: "Weather"`, and with `always` where the project sets a
  distance, for a sky is everybody's. Who joins late then has the weather as it is.
- **What leaves goes** on that client only, the deepest first, with its parts; the host forgets
  what the client had acknowledged of it. **What comes back is told anew**, as it is by then, the
  nearest first and a thing before what is under it ("What appears and what goes" above). A
  scene entity takes its old id again on the client.
- ⚠ **What is in a scene file is on every player's disk**, and in their world until the host has told
  them that it is not theirs. A secret is made by the host while playing.
- **Ask it**: `zigame net told <dir>` (the `who_is_told` tool, `/who_is_told [player]`) says for each player how many
  things they are told of and what keeps the rest, then names those; `--entity ID` asks about one thing. It needs no
  match: it is the host's own rules over the scene as it is, or as it plays (`--seconds N` plays first). While the
  game is stopped no wall stands anywhere, so of what is told only when seen it says that nobody looked.
- **See it**: the `told` debug-draw layer (`zigame screenshot <dir> --debug told`, the editor's bug chip) draws the
  same for the player the camera follows, else the lowest slot. A green box: they are told of it. Dashed: they are
  not, because it is too far away (grey), in a room they do not see (blue), out of their sight (red) or for others
  (violet); grey too is what nobody looked for, the game being stopped. Rooms they see are solid, the others dashed;
  a yellow cross is a place their eyes are looked for.
- **Counted**: `relevant` (the replicated entities a client has; the host's mean over its
  clients) and `relevant_max` in `net_status` and the harness report, which also counts
  `relevance_leaves` and `relevance_enters` on both ends.

**How often, and how much.** `Replicated.rate` sends a thing that many times a second at most, for what may
be a little late: a crowd, a far machine. A client draws it later by as much, so it still moves smoothly and
comes and goes at its moment. One whose last snapshot was lost is sent again at once, and one that is gone
before its next turn goes on at the speed it had until it went. Leave `rate` at 0
for what players shoot at: the picture is that much older. `priority` says who goes first when a snapshot is
full, and `net.bytes_per_second` how much one client is sent (30,000: `snapshot_budget` is a thirtieth of it).

### Stories in a match

Time lines, conversations and quests (docs/STORY.md) are everybody's: the host plays them,
and every client has them, without a `Replicated` that says so.

- **What travels** is where a story is: a film's clock, the line of a conversation that is on
  with what may be answered, how far each quest is. What a film does to the world does not
  travel. Every machine plays the same file by the host's clock, so a gate, a light, a camera,
  a sound or an actor of a film costs nothing. The clock runs on by itself between two
  snapshots, for up to 250 ms without one, and from the spawn that brings a film to its first
  snapshot; a film that ran a little ahead waits, and never goes back.
- **Everybody plays the files they have.** A line, an answer or a moment of a film that a
  client's own copy lacks is not shown there, and its log says so once for each story.
- **It has to come with its entity**: in the scene, or started by its name
  (`zigame.timeline.play("opening")`, `zigame.talk.start`, `zigame.quest.start`, or a row that
  does), which makes one for it. A `Timeline`, `Talk` or `Quests` that is put on an entity the
  clients have already stays the host's alone, and the log says so once.
- **What a player does** (goes on, answers, holds the skip button) reaches the host as input
  does, and a client sees its own choice move at once. `waits_for` and `skip_by` count the
  players who are in the match, and wait for no slot the game plays itself.
- **The host decides.** What a client does to its own copy reaches nobody and is overwritten
  by the next snapshot. A client runs its own player's scripts only, as the host does: a story
  one of them starts by its name comes from the host, for everybody. `timeline_end`,
  `quest_done` and a story's own events are told on the host; a client's script asks
  (`zigame.timeline.state`, `zigame.quest.state`).
- **Who joins late** finds a film at its moment, a conversation on its line and the quests as
  they are; and after the end of a film, the world it left. What a film moved that was stopped
  half way, or that another film moved after it, a newcomer finds only where it is
  `Replicated`.
- **Variables are not a story.** A line that says `{coins}` shows the client's own: give the
  entity with the `Variables` a `Replicated` whose `fields` name them.
- **Measured** (`story_match_tests.zig`, at 150 ms each way, 20 ms of jitter and 5 % loss): a
  film, its conversation and a quest, all on at once, add about 490 bytes a second a client,
  and a client's film is at most 0.3 s behind the host's, the time the network takes included.

### Lag compensation

A client draws the others in the past — a round trip, its input buffer and
`interpolation_ms` behind its own tick, about 480 ms at 150 ms each way, 540 when the wire
jitters by 20 — so a shot it aimed
at a moving player arrives at a host that has the target somewhere else. The host therefore
keeps a short **history of every player collider's pose** (`lag_comp.zig`: one entry a tick,
72 ticks; a `Collider` box, sphere or capsule, or a `CharacterBody` capsule, on an entity in
a `PlayerSlot`'s tree), and each input frame carries its **view lag**: how far behind that
tick the client drew the others when the frame was pressed, in quarter ticks (one byte a
frame in `sync_input`).

A query asked **as seen by** a slot — `zigame.physics.raycast(o, d, max, { as_seen_by =
slot })` or `overlap_sphere(c, r, { as_seen_by = slot })` (docs/SCRIPTING.md) — tests the
other players where that client drew them: the host's tick minus the frame's view lag,
blended between the two recorded ticks around it, held to `rewind_max_ms` (500), and the
rest of the world as it is now. The nearest hit wins.

- **Nothing moves.** The past poses are tested by plain geometry (a ray or a sphere against
  a box, a sphere or a capsule); the physics world is never rewound, so there is nothing to
  restore and a query cannot change the step.
- **Deterministic.** The answer is a function of recorded poses and recorded lags: the
  host's replay re-runs the same frames with the same lags (`sim_harness` records them) and
  gets the same hits.
- **The client never decides a hit.** On a client an `as_seen_by` query answers `nil` (an
  empty list): what the hit does — a `Health`, a score — arrives in the snapshots. Offline
  it is the plain query, the players where they are.
- **Counted**: `rewinds` (queries that looked into the past) and `rewinds_per_second` in
  `net_status` and the harness report.

The attacker's own entities are never rewound (it is where it is now); pass `ignore =
self.id` as with any ray. A mesh, convex or plane collider is not a player shape.

**A character with a `Ragdoll` is met bone by bone, as that player saw it** (`past_figures.zig`):
the ray answers `bone`, `region` and `part` as it does in the present (docs/PHYSICS.md → "A
character that falls"), of the pose it was drawn in then. Beside the capsules the host keeps what each such
character played in each tick (its clips and how far in, the bones turned by hand, the limbs that
reach, the body it lay in: 1.4 KB, and 4 KB for one that lies), and makes a pose of it only when a ray comes near.
A push at the point such a hit gives lands on that bone where it is now. `past_figures_tests.zig`
walks a character past a client that fires when the left shin it draws is in its sights, at 150 ms,
10 ms jitter and 2 % loss: all 13 shots hit that leg, where not one would have hit it at the place it
has reached by then, and each part is posed within 4 mm of where the client drew it. A player that far
off looks 31 ticks back, 517 ms. A host goes back 500 by default, 700 with fair hits: raise
`rewind_max_ms` for such players without them, or a shot at a swinging shin misses it by the tick that
is out of reach.

### Fair hits

Lag compensation answers a script's ray at a player. With `fair_hits` on, the host judges **every
blow of a player where that player saw the others** (Settings → Network has it, with the two times below):

```json
"net": { "fair_hits": true }
```

- The five queries with `as_seen_by = slot`: `raycast`, `raycast_all`, `sphere_cast`,
  `overlap_sphere`, `overlap_box`.
- A `Projectile` a player fired and a `Hitbox` a player carries or whose action made it, with nothing
  to write. A shot whose action a lost packet held up is judged that much further back.

| what the blow meets | where |
| --- | --- |
| the other players, enemies, moving doors: all that is `Replicated` and has a body or a `Health` | where that player saw it, and only there; what they had not seen yet is not there |
| a loose crate: a dynamic body no player drives | there or where it is, since near its player a client moves it in the present |
| the rest: the player's own body, walls, what is not sent, a mesh or convex collider asked by a query | where it is |

**A character with a `Ragdoll` is met by its bones, an enemy's as a player's.** A ray, a flying ball
and a `Projectile` go to the parts it was drawn with at that moment, between its arm and its side too;
a sphere or a box that asks who is somewhere, and a `Hitbox`, meet the capsule of one that stands. One
that lay has no capsule: all of them meet its limbs, where they lay. Nobody's bones hide somebody else
(`judge_bones_tests.zig`).

**Cover.** Looking back is fair to whoever shoots and would be unfair to the one who ran behind a wall
in time. So a player who is hit only where they *were* is spared once no part of them could be
reached for `cover_ms` (200): not from where the blow came from, nor from the body of whoever struck. A
door counts where it was at each moment, and one that lay is reached at the pelvis. A hit where they stand now always counts, wall or not: that
is the game's own rule. Only players are spared, not the game's enemies. With `cover_ms` at
`rewind_max_ms` whoever shoots is always right; at 0 a wall saves at once.

**Bounded.** The host looks back `rewind_max_ms` at most (700 with fair hits, which a ping of 450 ms
needs; 500 without), and no further than the client's ping explains (ping, input buffer, interpolation
and 100 ms), whatever the client says it saw. Past that a player leads their target a little, as they
would in lockstep. At most 4,096 things have a past, the players first: what is left over is met where
it is, and the log and `net_status`'s `note` say so.

**See it.** `net_status` and `net_simulate` count how the blows came out (`hits`): `both` met the target
where it was seen and stood, `looked_back` only where it was seen, `covered` and `elsewhere` did not
count. `judged_shots` tells the last ones in words, `zigame net simulate <dir> --model state_sync
--shots 10` those of a simulated match, and the `shots` debug-draw layer draws them for three seconds:
the target where it was seen, and dashed white where it stood.

It is off unless a project asks: a match made before it plays as it did. On a client an `as_seen_by`
query still answers nothing, so its own effects (a tracer, a spark) come from a plain query or a cue.

### Predicted actions

What a player *does* — casts a spell, fires, pulls a lever, takes a coin — starts on their own
screen in the tick of the key, and the host decides whether it happened. `act` starts one, and
one handler, the same on every machine, says what it does:

```lua
function on_start(self)
  zigame.net.on_action("fireball", function(action)
    if action.tick < (self.ready or 0) then return false, "not ready" end
    if zigame.vars.get("mana") < 10 then return false, "no mana" end
    self.ready = action.tick + 48                      -- eight tenths of a second
    zigame.vars.add("mana", -10)
    zigame.world.spawn_prefab("prefabs/fireball.json", self:get("Transform").position)
    zigame.audio.play("assets/whoosh.wav")
  end)
end

function on_update(self, dt)
  local keys = zigame.input.player(self:get("PlayerSlot").slot)
  if keys.pressed("fire") then zigame.net.act("fireball") end
end
```

`zigame.net.act(name [, target [, data]])` answers the action's **number**, or `nil` and why
not. The handler is told `{name, number, slot, target, data, tick, late, seed, predicted,
player}`; it returns `false` and a reason to refuse, and anything else is yes.

| where | what `act` does |
| --- | --- |
| offline, in lockstep, in rollback, for the host's own player | runs the handler at once; a refusal is taken back at once |
| on a state-sync client | runs it at once as a **prediction** and asks the host, again and again until it answers |
| on the host, in a client's player's own script | runs what that client asked for, and nothing it did not |

**A refusal puts everything back**: components and their fields, names and parents, what was
spawned and what was destroyed, as it was before the action, bodies' motion and what pushed them,
how a character stands or lies and what rocked it (docs/PHYSICS.md → "A character that falls"),
fur that a script changed, gravity, the time scale, the mixer's levels, game variables, the script's `self`, its globals and
the locals its functions share, timers, listeners, events not yet delivered, and the sounds and
effects it began. The reaction rows that answer what it said — `zigame.emit`, a variable it wrote — run in the
action, on every machine, and are a part of it; what they ask the program for (another scene or
level, a save, another match, the end of the game) a prediction leaves to the host. Refused by the
handler itself, the game is bit for bit as if nobody had asked, but for this: bodies it made or broke have
used up numbers of the physics engine, so the pieces of the next wall may lie otherwise in their last
digits (in lockstep and rollback on every machine alike). Refused later by the host, only what
the action did goes: a number by what it added, so a coin found meanwhile stays; anything else unless
something has set it since (of fur, each point of its pictures by itself). Whatever has the id of something the action made or was about by then is
another thing, and is left alone.

What stays: a save, a message and a change of scene that the handler itself asks for; a planet that was
dug, a crowd's agents, a screen that was opened, a sound or an effect that was stopped, which no
journal is kept of; when the host refuses it later, a push on a character it doesn't send (`Ragdoll`
not in a `Replicated`'s fields); some of what the script itself holds when that is over 4,096 values
(the log says so) or its memory is full; and what scripts did after it: one that listened
(`zigame.on`) for an event of the action hears of it in the tick after, and the script of a thing it
made runs from then on. A burst of particles or a shake of the camera goes its way too: it is for the
eye. Ask for all of these when `action_confirmed` comes (`action_refused` brings the `reason`; both
carry `name`, `number`, `slot`, `target` and `player`).

A script that holds much pays for it with each of its actions, for what it holds is written down first:
4 µs on the client that asks when that is 30 values, 0.1 ms for 1,000 and 0.2 ms for 4,000, and half of
that at the host (a release build on a hosted Linux machine). Keep a big table in a script of its own.

Four rules make a handler right on both sides:

- **Everything the action does is in the handler**, not after the call. After it is what only
  this machine does.
- **It checks everything itself**: the range, the price, the cooldown. The host runs the same
  lines, and what a changed client claims is only a wish: a tick it names is never before the one
  of its last action, nor more than half a second old.
- **A cooldown counts in `action.tick`**, as above (`zigame.net.tick()` is the same count for a
  bar that fills), and chance comes from `action.seed`. Both are the same number on both
  machines, and the seed is another in the next match (alone it follows from the project's `seed`);
  the time and `math.random` are not. A changed client can reckon a seed before it asks: a prize worth
  cheating for is drawn with `math.random` where `action.predicted` is false.
- **It sets, and does not turn round.** `zigame.net.act("lamp", lamp, { on = not self.on })` and a
  handler that writes `action.data.on` come to the same on both machines; a handler that writes
  `not self.on` does not once the host has refused the press before.

**The engine's own go the same way with nothing to write.** On a client, its player's `Shooter`
fires, its `Switch` (with the `Door`s behind it) turns and its `Collectible` is taken in the tick
it happens there, once on the host, and in the snapshots for the others. A bullet a client fires
ahead of the host hurts nobody: the hit is the host's. A game from 1.0.0 keeps what it did until you
turn `clients_act_at_once` on (docs/PROJECT_FORMAT.md → "Behaviour"): the lever and the coin wait
for the host's word, and a client's gun fires shots of its own beside the host's. Its host works all of
them from the keys alone then, and refuses a client that asks for one by name. `act` works in it either way.

**What a changed client gets out of it** is no more than a quick player does. The host decides four
of a client's actions a tick, 32 at once after a pause, and the rest wait their turn; a gun fires at
its rate, a lever is pulled once a press, a plate they can reach works twice a second at most. An
action is about what that client was told of by then: for anything else, a thing kept from it ("Who is
told") or the next one on its id, the answer is "its target is gone", as for an id nobody has. And
what came late looks back no further than that client's ping explains ("Fair hits").

**What your rules hand out in the middle of a match works too**: a gun a script adds, a lever it
unlocks, a turret it seats somebody at. The host works them for a client's player from the keys
that machine sends, and no action is needed. When both come, the host's rule and the action, it
is done once (`done_once.zig`). A thing the two have otherwise, a gun your rule made faster say,
goes by the host's: the action is refused ("the host has it otherwise"), and that machine shows
no shots of its own with it before the two agree again.

**Who hears of it.** A script on the client hears the engine's events about what is its own
player's, their gun's `fire` for one. What the player did to something of the host's, a coin or
a lever, only the host's scripts hear of, so a game's answer to it happens once. A script that
wants to show something at once asks for it:

```lua
zigame.on("collect", function(event)
  if event.predicted then self:set("Label", { text = "+1" }) end   -- on this player's own screen
end, { predicted = true })
```

The host may still refuse: draw with it, don't count with it.

**On the player's screen** two versions of a thing are one until all that the host sent up to its
decision is in and drawn, half a second at least, and longer for a thing that is sent seldom (`rate`). A
sent field is the host's value with the action's change on top. A thing the
action moved, or a door it opened, is moved here and handed back when the snapshots say the
same. A thing it made is kept when the host's own arrives (its description names the action and
which of its entities it was), so there is never a second one. A thing it took away stays away,
and comes back whole if the host has it still. So does what it broke here alone: when the same blow fell
on another wall at the host, the one on this screen stands again.

**What an action makes and changes is run by whoever runs the rest of it**, so nothing happens twice:

- A thing the host tells of, a turret say, is the host's. On the acting player's machine its script
  and behaviours run until the snapshots draw the host's in the same place, and then stop there
  without an `on_destroy`: a few tenths of a second for what stands still. What keeps moving, a raft
  or a thrown disc, is ahead of the snapshots all the time, so it goes its own way for five seconds
  after the host's answer, and then slides back to where the host's is drawn, at 20 m/s by a metre in
  the first frame. What makes and gives things (`Shooter`, `Spawner`, `SceneLoader`, `SaveTrigger`,
  `Switch`, `Collectible`) runs at the host alone from the start.
- What it gives a thing of the host's, or switches on there (a lever whose row enables a
  script), works at the host alone.
- What it makes under its own player, a gun in their hand, is that player's, and works as theirs.
- What has no `Replicated` nobody is told of: each machine that ran the handler has its own, and runs
  it whole. That is for what is seen; what makes things for the match needs a `Replicated` itself, or
  this player has those things twice.

**On the wire** (`actions.zig`, message 24) an action is its number, tick, name's hash, target
and data: a dozen bytes for a plain one, eighteen for one of the engine's own, which also says how
this machine has the gun or the lever set. A target is the host's id and which message told this client
of it. It is sent for four ticks and then every fourth until the
snapshot header says it was decided, at most 32 waiting; a refusal's reason comes with the
answer, and so does how much of what comes and goes had been told by then, so that nothing the action took
is back because that message is late. The host runs them in number order, each once, in the tick the client started it in;
one that a loss delayed runs when it arrives, with `late` saying how long, and a lag-compensated
query in it looks back that much further. `net_simulate` counts them on both ends: started,
confirmed, refused, late, and `open` for any left without an answer.

A client's world keeps what the authority rule takes off (behaviours, health, drivers) on a
**shelf** (`shelf.zig`) and puts it back while a handler runs, so `target:get("Health")` works on
both sides. A component the snapshots name in part (`Health.current`) has the scene's own values
in the rest, and no reactions: what follows from a death is the host's. (With `clients_act_at_once`
off the rest is the component's defaults, as in 1.0.0.)

### Cues

What is only seen and heard — the sparks of a hit, the glow of a heal, a swing, a slam — is
**never sent as state**. It is a **cue**: a message of a few bytes that says which one, where and
with what seed, and every machine makes the rest itself. `cues/<name>.cue.json` says what one
is made of (every field: docs/PROJECT_FORMAT.md → "Cues"):

```json
{ "effect": "hit_metal", "sound": "assets/hit.wav", "pitch_spread": 0.1,
  "animation": "Flinch", "layer": "Upper" }
```

Its `effect` is an effect by its name (docs/EFFECTS.md) or a prefab (`prefabs/sparks.json`).

| to play one | |
| --- | --- |
| Lua | `zigame.cue("hit", crate)`, `zigame.cue("boom", { at = {x, y, z}, normal = …, seed = …, scale = 2, to = 3 })` |
| a reaction row | `{"on":"hit","do":"cue","target":"hit"}` — about this entity, or `"value":"other"` |
| the agent | the `play_cue` tool, in the running game |

The name is a cue's, or the path of a sound, a prefab or an effect file for one that is only that. A
cue changes nothing a rule reads: of a prefab only what is seen and heard is kept (no body, no script,
no rule, no camera), it is gone after `life` seconds (an effect by its name that ends by itself plays to
its end), one has 64 entities at most, and all of them together 256. Whoever wants to know that one was
played listens: `zigame.on("cue", function(cue) … end)` has its name, place and seed.

| where | what a cue does |
| --- | --- |
| offline, in lockstep, in rollback | is played at once: every machine runs the whole game |
| on the host of a state-sync match | is played there, and sent to every client that should see it |
| on a client, by its own player's script or action | is played at once, and not again when the host's copy comes |

- **When.** A client plays the host's cue when what it draws has come to that moment, so the
  sparks fly as the blade lands and not a tenth of a second before. About its own player, or
  something it moves itself, it is played on arrival.
- **Who.** With a `range` in the file, every player whose character is that near; else whoever is
  told of the entity it is about ("Who is told"), or, for a part of something, of the thing it is a
  part of; at a place, everyone, or everyone within the project's own distance (`net.relevance`);
  with `to`, that one player. It is settled in the moment it is played: what is hidden from a player
  then is not heard by them, nor is where it was, and only a `range` carries round a corner. One
  about something every player may know of and no client has, a thing without a `Replicated`, is
  played at its place. One about nobody and at no place, a screen's button, is heard on the machine
  it was pressed on and told to nobody.
- **`to` is for state sync.** In lockstep and in rollback every machine runs the whole game from the
  same inputs, so every machine plays every cue, one `to` somebody else as well. What only one
  player should see or hear there, that player's machine asks for: `if zigame.net.local_slot() == 3
  then …`, in what changes no rule.
- **The dice.** The seed of an effect and of a particle and the pitch of a sound follow from the cue's
  seed, and that from the tick, the name and the entity (or from the action), so every screen shows the
  same burst and only a seed the script chose itself is sent.
- **A refused action takes its cues back**: the effect goes, the sound stops, and what the host
  refused is sent to nobody.
- **A cue is a moment.** One that began before a player joined is not shown to them; what lasts (a
  door that is open, a burning house) is state.

**On the wire** (`cues.zig`, messages 25 and 26) a cue is three bytes about an entity and nine at
a place. Each client is sent it three times, unreliably, beside its snapshots, at most 320 bytes
with one; what a client had least often goes first, and of that the newest. So some thirty cues at
a place go out with one snapshot, and a burst of four hundred in one tick within half a second.
After that a cue is over: one that found no room by then is never played there, the log says so
once, and `dropped` counts it. A name is told once, reliably, and is a number after that; a match
has room for 1,024 different ones. With one packet in
twenty lost and 75 ms ± 25 each way, 1,677 cues to two clients all came, each once, 0.4 ticks
after their moment on average (`client_cues_tests.zig`). Sparks that are a cue cost a client
45 bytes, all three copies and the headers told; as a `Replicated` entity the same sparks cost it 63, and are
in the host's world and its digest for as long as they are seen.
`net_simulate` and `net_status` count them: played by the host, shown by the clients, matched (a
client had played it already), late, dropped.

### Characters that fall

A skinned character with a `Ragdoll` (docs/PHYSICS.md → "A character that falls") falls, lies and
gets up on every machine. The body that carries it is `Replicated` as any player's; the entity
with the model gets one of its own:

```json
"Replicated": { "fields": "Animator, Ragdoll", "velocity": false }
```

`zigame check` says when it is missing or names single fields: without it, or with less than the
whole `Ragdoll`, a character stands on one machine and lies on the other. One whose hands reach or
whose bones are turned by hand sends that too: `"Animator, LimbIk, PosedBones, Ragdoll"`. Hands that
hold on and fingers that are bent cost a bit a snapshot each while they stay as they are.

**The host decides** who falls, which way and where it lies. On a client `zigame.ragdoll.fall`,
`.push` and `.get_up` do nothing for a character the host sends and return false, and nothing
that machine simulates moves it. (A character that isn't sent falls by what happens on that
machine, as offline.) Shoot and shove in the host's scripts, with `as_seen_by` for a shot.

**What is sent, and what each machine fills in.** While it falls the host sends where the pelvis is
and how the few joints bend that carry most of the body (six, `Ragdoll.joints`). A client moves
those parts where it is told; the arms, shins and tail that hang from them are bodies of its own,
on the same joints and over the same ground. Once it lies still the host sends every joint, so
it ends as it lies there, and from then on nothing: a body that lies costs one bit a snapshot,
and none while its `Animator` stands still too. One that is thrown, by a car or a blast, is told with
every joint as long as it goes faster than 7 m/s: each limb flies its own way then.

**It doesn't jump.** What a client draws when it first hears of a fall is not quite what the host
had: its clips are some milliseconds off, and a player's own character is ahead of what it hears.
- That difference is added to what it is told, and fades: over 0.3 s, over 0.5 s for the player's own,
  which goes on as it went until its body begins to fall.
- A lost snapshot is caught up with over 0.2 s. After four ticks without a word the body falls on by
  itself, and is taken back over 0.4 s when it is heard of again.
- It gets up from the pose it is seen lying in, by the host's clock. A player's own character goes
  through that up to twice as fast and stands when the host's does, because from then on it moves by
  what its player presses. From its fall until it stands nothing of it is predicted or corrected.
- Where its limbs lay a little otherwise, its way up may be a longer one. It is not cut off when the
  host's is over: what is left of it goes by within a quarter of a second.
- Put elsewhere by the host (a respawn, a portal), it is there at once, all of it, as it falls, lies or
  gets up. The host says so itself: `Ragdoll.puts` counts how often the game moved a body by more than
  25 cm in one step, and goes with every word of it, so a lost one loses nothing. However hard one is
  hit, its flight is not taken for a respawn (`ragdoll_respawn_tests.zig`, `ragdoll_hit_tests.zig`).

**Once the match is over** each machine goes on by itself from what it shows: who is in the air
lands, lies as long as `get_up_after` says and gets up, and `fall`, `push` and `get_up` do something
again.

**Events.** `ragdoll_fell`, `ragdoll_hit`, `ragdoll_settled` and `ragdoll_up` reach the scripts that
run on a machine (on a client its own player's) once each, when that machine shows it. One who joins
late finds a character lying where it lies or on its way up, and hears no `ragdoll_fell`.

**A push that knocks nobody over** is sent as how hard and on which part, and each machine swings it.
A `loose` limb hangs on each machine by itself: where it hangs is not the same to the centimetre.
Standing by strength (`ActiveRagdoll`) is the host's: a client shows the clips, and rocks them.

**Measured** (`ragdoll_sync_tests.zig`: three machines at 150 ms, 20 ms jitter and 5 % loss, two
players shot off the ledges they stand on, the climber with sixteen parts): both lie within 4 mm of
where the host has them, on every machine, and one who joins while they fall, lie or get up sees the
same. Their own player stands within 4 ticks of the host's. No joint goes farther than 0.20 m in a tick,
there as on the host (as it lands). `ragdoll_gate_tests.zig` does it with a person, a fox and a
two-legged animal with a tail of twelve bones: each shot in the shoulder or the foreleg, knocked off its
ledge, lying within 5 mm of the host's below and up again. No joint of theirs goes more than 2 cm farther
in a tick than in the two ticks before and after it, on either machine.

| while it | bytes a second to each client, beside its `Animator` |
| --- | --- |
| stands | 4 |
| falls | about 1,560 |
| lies | 0 |
| gets up | about 280 |

One whole fall, from the shot until it stands, is 4.2 kB a client. Two hands that hold on and ten
bones turned by hand add 7 bytes a second while the character stands, and none while it lies.

### "Bit-identical", precisely

A state-sync client's world is a view, so its digest is not the host's. What the gate holds
equal instead:

1. **The host's replay**: the frames the host applied, tick by tick, re-run in a fresh
   Session of the same project reproduce the host's state digest after every tick —
   `replay_ticks_compared`, `replay_first_mismatch`;
2. **Each client's stream**: every snapshot a client read whole — rebuilt from deltas
   through loss, duplication and reordering — has the digest of exactly what the host put
   into that snapshot for that client — `snapshots_checked`, `entries_mismatched` (0).

**The end-to-end test** (`src/net/gate26_tests.zig`) is Knockabout (docs/TEMPLATES.md) with two
simulated clients and two bots (the host's own slot, which nobody at the host presses, and
slot 4, which nobody joined) at 150 ms / 20 ms jitter / 2 % loss, one simulated minute in
every `zig build test` (about 90 s of wall time in a debug build) and ten under
`ZIGAME_NET_LONG=1`. Measured, one minute:

```
net simulate: state_sync, 3 peers, 3600 ticks (60.0 s simulated) in 94982 ms: in sync
  host replay: a fresh Session given the host's frames agreed at all 3600 ticks
  host (slot 1): 3600 ticks, input delay 5, 0 late inputs, 3600 snapshots with 155476 entries, 44051 bytes/s sent
  client slot 2: 21740 bytes/s from the host, 1771 snapshots (1771 checked, 0 differed), corrections 1741 (max 2.55 cm, mean 0.37 cm), interpolation 99 ms, largest pop 0.00 cm (a jump of 3.30 cm smoothed), 6 props predicted
  client slot 3: 21508 bytes/s from the host, 1751 snapshots (1751 checked, 0 differed), corrections 1729 (max 4.65 cm, mean 0.41 cm), interpolation 100 ms, largest pop 0.00 cm (a jump of 3.31 cm smoothed), 1 props predicted
```

Ten minutes (`ZIGAME_NET_LONG=1`, 955 s of wall time): 36,000 ticks, the host's replay equal
at all of them, 35,257 snapshots checked and none differed, corrections at most 4.66 cm and
5.55 cm (mean 0.21 and 0.33 cm), the largest drawn pop 2.62 cm (a 17.44 cm jump smoothed
away), about 15.9 KB/s to each client, no late input. Live, two windowed processes on
localhost UDP agreed the same way: the client's own line said `corrections 1196 max 1.14 cm
mean 0.03 cm, interpolation 100 ms` at tick 2401.

**The end-to-end test** (`src/net/gate28_tests.zig`) is sixteen players — four simulated
clients and twelve bots, each with a crate, on a 4 × 4 square 12 m apart, every one
`Replicated` with a 15 m relevance — at 150 ms / 20 ms jitter / 5 % loss: in sync, the
host's replay equal at every tick, no client correction over 10 cm, each client's bytes a
second under a pinned 3,600 with relevance on, and on average under three quarters of the
same match with it off. One simulated minute in `test:all`, thirty under `ZIGAME_NET_LONG=1`.
It runs at `@min(16, session.max_peers)` players. Measured, one minute at sixteen:

```
  host replay: a fresh Session given the host's frames agreed at all 3600 ticks
  host relevance: a client has 6 replicated entities on average (at most 7); 146 left a client's relevance, 40 came back
  client slot 2: 2372 bytes/s from the host, 1733 snapshots (1733 checked, 0 differed), corrections 1707 (max 0.70 cm, mean 0.06 cm)
  client slot 5: 2353 bytes/s from the host, 1723 snapshots (1723 checked, 0 differed), corrections 1706 (max 0.13 cm, mean 0.05 cm)
gate 28: 16 players; a client receives at most 2372 bytes/s with relevance, 2266 on average
gate 28: without relevance a client receives at most 6170 bytes/s, 6161 on average (172 % more)
```

Thirty minutes at sixteen (`ZIGAME_NET_LONG=1`, 1,350 s of wall time): 108,000 ticks, the
host's replay equal at all of them, 205,176 snapshots checked and none differed, corrections
at most 2.37 cm (mean 0.06 cm), the largest drawn pop 6.56 cm, at most 2,400 bytes/s to a
client, 871 leaves and 763 returns, no late input.

At eight players a client receives at most 2,974 bytes/s (slot 5 stands in the middle of a
3 × 3 square and has all of it) against 3,792 without. Most of the leaves are the first
snapshot's: every client loaded the whole scene. Lag compensation's tests run the same
harness at 150 ms / 20 ms / 2 %: a client fires the moment its drawn target crosses its
sights, and the host counts 11 of 11 shots as hits with a 500 ms cap, none with 100 ms
(the client's view lag is about 480 ms) and none without rewinding.

## What `zigame check` says

What a host forgets to tell plays well on its own screen, so nobody sees it there. `zigame check` reads
the scenes, prefabs, screens and scripts of a game played by state sync (a start scene with a
`Replicated` in it, or any scene of its own that has one) and names, each as a warning with its file:

| what was forgotten | what it finds |
| --- | --- |
| a field that changes and isn't sent | numbers a pick-up, a row or a script changes, in a `Variables` nobody is told of, or only who stands near it; a player, a `Door`, a `Mover` or what a script moves, a coin or a crate that breaks, with no `Replicated`; a field a script writes on its own entity that `fields` leaves out; a HUD bar that shows one; a misspelt name in `fields` |
| what only the host has | bullets, copies and prefabs a `Shooter`, a `Spawner` or a script makes from a thing with no `Replicated`; a sound or a text of the host's own rows (a `cue` is played everywhere); controls its rows turn on for a player whose `fields` lack `InputContext` |
| a rule that runs on a client | a player's script that counts, makes a prefab the host tells of, or writes or takes away a thing it does, outside `zigame.net.is_host()` and outside an action; a button's row that writes a number; a `Mover` named in `fields` with no `Transform` beside it, which every client then runs by its own clock (39 cm off at 75 ms). In a game that has `clients_act_at_once` off, also one with its `Transform`, and a `Hitbox` with its `Damage`, which strikes there too |
| a script that trusts a client's number | `action.data.damage`, or what a `net_message` says, used with nothing to hold it (`math.min`, a comparison, a table of the script's own); an action's `target` the handler never looks at |

```
scripts/player.lua:7: warning: writes coins on the player's own machine too, where the host's number comes over it: do it under zigame.net.is_host(), or start it with zigame.net.act (docs/NETWORKING.md, Predicted actions)
scenes/main.json: warning: the host moves what it tells nobody of: Gate (Door), Lift (Mover). On a client they stand still: add a Replicated
```

It also names an `audience` nobody belongs to, a `Room` that opens to none, a cue that is not
there, and a `FloatingOrigin` ("What is not here yet"). It hints at `fair_hits` when players strike at others
without it, and at a model from a file that is told only when seen and has no body to say how big it is
(everybody is told of that one).

A script is read, not run, so it is named only for what can be known from its words:

- **A lockstep or rollback game is not asked**: every machine runs all of it. It is one when its
  `project.json` sets a `net.tick_rate`, or when each script and row that opens the game to others
  (`zigame.net.host`, `host_game`) names `lockstep` or `rollback`, and not `state_sync` beside it.
- **A thing is what the script looked for**: `zigame.world.find("Gate")`, `find_by_tag("coin")`, and the names it
  gives them (`self.gate`). Of anything else (a camera, a label of the person's own screen, what an event
  brought) nothing is said, nor of a component the host sends nobody.
- **A script that asks whose machine it is on knows what it does there**: what stands under a question about
  `zigame.net.local_slot()` is left alone, and so is what stands under a name given such an answer or a
  function of the script's own that asks.
- **Numbers told by `net_message` count as told** when a player's script hears that message and writes them.
- A number held to its range in another file is named all the same, and what a script pieces together is
  not seen. A line that is meant says so, with `-- net-ok` at its end or alone on the line above.

## Verifying netcode: the simulated network in the harness

`net_simulate` — the MCP tool, `zigame net simulate <dir>`, `/net_simulate` — opens N
sessions of the project in **this process**, wires them through a `SimNetwork` with the
latency, jitter, loss, duplication and reordering you name, drives them a 60 Hz frame at a
time on the simulated clock with a seeded random input script per slot (a walk over the
project's own actions, never the menu's), in lockstep or rollback, and reports:

```
net simulate: rollback, 2 peers, 3600 ticks (60.0 s simulated) in 6165 ms: in sync
  120 digests compared, 3356 bytes/s per peer (the host 3363, a client at most 3348)
  per peer: input 1479 B/s, headers 1731 (6 bare acks in all), pings 128, digests 18, other 0
  slot 1: 3600 ticks, 488 rollbacks (2666 re-simulated, deepest 8), 3 waits, delay 5, rtt 320 ms, save 3548 B max 1831 us, restore max 1972 us, 201808 bytes sent, digest 9411d83c65325ed4
  slot 2: 3600 ticks, 492 rollbacks (2738 re-simulated, deepest 8), 3 waits, delay 5, rtt 322 ms, save 3548 B max 1933 us, restore max 2412 us, 200907 bytes sent, digest 9411d83c65325ed4
```

`in_sync` means no peer found a desync, every peer reached the last tick, and every final
digest is the same. A desync names its tick; then look for a Lua value the save could not
carry (the `warnings` count) or something reading the clock. `net_simulate`
caps `latency_ms` at 2,000 ms, aborts cleanly on `.peer_left`, threads `Session.trusted` (with
native code off in scratch sessions), and runs inside a scratch scope (`beginScratch`). The same
seed is the same run on every machine, so a report reproduces. `--json` (and the tool)
answer the whole report as an object; the CLI exits 1 out of sync. The op is
`ops/net_ops.zig` over `net/sim_harness.zig`.

**The end-to-end test** (`src/net/gate21_tests.zig`) is exactly this: two peers at 150 ms /
20 ms jitter / 5 % loss on a physics-free two-player scene (`net/test_project.zig`; every
template ships physics), random inputs per slot, a digest every second, in lockstep AND in
rollback, digests equal at every exchange and the final worlds one. One simulated minute per
model runs in every `test:all` (about 2 s and 7 s of wall time in a debug build);
`ZIGAME_NET_LONG=1` runs the ten minutes (36,000 ticks: 23 s and 73 s, 1,200 digests
compared each; rollback's peers roll back 4,901 and 4,932 times, the deepest 8, and send
3,389 B/s each — 2026-10-03, where the old wire sent 16,869 with the same rollbacks). The lockstep and rollback unit tests
run a toy simulation over the same wire — a planted divergence is reported at its digest
tick on both sides.

## Bandwidth

Every byte a channel sends is counted by what it was (`channel.Stats`: packet headers, message
headers, message bodies by channel byte, bare-ack packets) and a session folds its links into a
`Traffic` — input frames, digests, pings, other, headers — that adds up to `bytes_sent` to the
byte. `net_simulate` reports the averages per peer by kind, the host's upload and the busiest
client's, and per peer the same parts (`input_bytes`, `header_bytes`, `ping_bytes`,
`digest_bytes`, `other_bytes`, `ack_only_packets`, `bytes_sent_per_second` in `--json`):

```
net simulate: lockstep at 30 Hz, 4 peers, 1200 ticks (20.0 s simulated) in 15472 ms: in sync
  239 digests compared, 3451 bytes/s per peer (the host 8495, a client at most 1778)
  per peer: input 1866 B/s, headers 1472 (107 bare acks in all), pings 56, digests 56, other 1
```

The live log's five-second line says the bytes a second sent since the match started.
**Swarmfall** (`net/bandwidth_tests.zig`: `net_simulate` at 150 ms / 20 ms jitter / 5 % loss,
gate 25c's seed and random walk, 20 s; the test holds each number under a ceiling that may only
come down), each change on its own:

| Wire | 2 peers, B/s a peer | 4 peers, B/s a peer (host / a client) |
| --- | --- | --- |
| the last twelve 20-byte frames every 60 Hz tick (until 2026-10-02) | 16,957 | 49,368 (144,365 / 17,704) |
| repeated until acknowledged, run-length coded, the host re-encoding per client | 3,214 | 6,820 (16,795 / 3,529) |
| lockstep at 30 Hz (`net.tick_rate`) | 2,072 | 4,129 (9,844 / 2,234) |
| no bare ack for unreliable packets, a ping a second during a match | **1,606** | **3,451 (8,495 / 1,778)** |

Gate 25c's scripted two-player minute sends about 1.8 KB/s a peer (it was 16.9). What is left
is mostly the floor every packet pays: the 24-byte header plus a 4-byte message header, 30
times a second on every link — 840 B/s a link before a frame is carried. A client has one link;
the host, which relays in a star, has one per client, so with four players it sends three
times a client's headers and every other slot's frames to each of three clients. In the
pitch's shape (peers through a relay) the relay carries that share and a player sends
what a client does here. A shorter header once a link is established, and fewer repeats of a
relayed frame, are the next steps if the host must come under 5 KB/s too.

**Rollback** (`net/rollback_bandwidth_tests.zig`: `net_simulate --model rollback` at the same
wire, 20 s; Afterimage with gate 24's seed and input rate, the physics-free net test project with
gate 21's; ceilings that may only come down). Rollback predicts and confirms every 60 Hz frame,
so it cannot take lockstep's slower tick; what it dropped is the repetition ("Rollback" → "The
wire"):

| Wire | Afterimage, 2 peers, B/s a peer (host / client) | net test project, 4 peers, B/s a peer (host / a client) |
| --- | --- | --- |
| the last twelve 20-byte frames of one slot every frame, relayed verbatim (until 2026-10-03) | 16,974 (16,972 / 16,976) | 53,872 (157,273 / 19,408) |
| repeated until acknowledged, run-length coded, the host re-encoding per client (protocol 3) | **3,636 (3,572 / 3,700)** | **7,833 (19,655 / 3,953)** |

Afterimage's two peers now send input 1,732 B/s (it was 15,070), headers 1,753, pings 132,
digests 18. The game did not notice: at the same seed the two-peer runs roll back on the same
ticks — Afterimage's 322 and 305 rollbacks (1,709 and 1,730 ticks re-simulated, the deepest 8,
2 waits), gate 24's minute (1,043 and 940, the deepest 8 and 7) and gate 21's (488 and 492) are
the numbers the old wire gave, and the final digests are the same; so are gate 24's and gate
21's ten minutes (`ZIGAME_NET_LONG=1`: 10,118 and 9,933 rollbacks, 56,932 and 54,664 ticks
re-simulated, at 3,662 B/s a peer where the old wire sent 16,867; 4,901 and 4,932 at 3,389 where
it sent 16,869 — both wires run on the same day). With four peers the waits
moved by a few (160–171 to 153–164; the input a slot presses follows its waits, so that run's
final digest is another — one on every peer). Half of what is left is the floor: the 28 bytes of
headers on every packet, sixty a second on every link (1,680 B/s a link) — rollback's case for
the shorter header. The rest is about a round trip of frames in every message (the link's ack
lags one), most of them one run.

⚠ A wire change moves `channel.protocol_version`, and the version bytes of the
`tests/fuzz/net_packet/` seeds move with it in the same commit; both bandwidth tests' ceilings
may only come down.

## The arena: a small game to copy

`src/net/arena/` is a whole networked game in a few plain files: two doors with levers, coins,
barrels, crates, a gun, a blast and a heal, for four players. What this page describes is in it,
each part where a game needs it:

| what | how it is made | what goes over the wire |
| --- | --- | --- |
| a player | a `CharacterBody` that `player.lua` moves by its own keys | the keys up; where it stands and its health down |
| the gun | a `Shooter`, whose `fire` rows count the shot and play a cue | the action `@shoot`; a bullet once, when it is born: every machine flies its own |
| levers and doors | a `Switch` and a `Door` of one `link` | the action `@use`; one value, and the door while it moves |
| coins | a `Collectible` that adds to a number of `Game` | the action `@collect`; that the coin is gone, and the number |
| barrels | `Health` with a `death` row that plays a cue | their health |
| crates | a dynamic `RigidBody` | where one is while it moves, fifteen times a second |
| the skills | two handlers in `player.lua`: what each costs, whom it meets, what it does | an action each, with whom it is for |
| all that is only seen | six files in `cues/` | a cue: which one, where, its seed |
| the rules | `game.lua`, which runs on the host alone | the numbers it changes |

```json
"Player 1":    { "CharacterBody": { "layer": "players" }, "PlayerSlot": { "slot": 1 },
                 "Health": { "invulnerable": 0, "destroy_on_death": false },
                 "Shooter": { "prefab_path": "prefabs/bullet.json", "rate": 4, "muzzle": [0, 0.2, -0.7],
                   "reactions": [{ "on": "fire", "do": "add_to_variable", "target": "shots1", "value": "1" },
                                 { "on": "fire", "do": "cue", "target": "flash" }] },
                 "Script": { "path": "scripts/player.lua" },
                 "Replicated": { "fields": "Transform,Health.current" } }
"North Lever": { "Switch": { "link": "north", "trigger": "interact" }, "Replicated": { "fields": "Switch.state" } }
"North Door":  { "RigidBody": { "motion": "kinematic" }, "Collider": { "size": [0.1, 1.5, 1] },
                 "Door": { "link": "north", "move": [0, 3.1, 0], "speed": 4 }, "Replicated": {} }
"Crate 1":     { "RigidBody": { "mass": 8 }, "Collider": { "size": [0.4, 0.4, 0.4] }, "Replicated": { "rate": 15 } }
"Game":        { "Script": { "path": "scripts/game.lua" }, "Variables": { "vars": [{ "name": "coins" }] },
                 "Replicated": { "fields": "Variables", "always": true } }
```

A skill, whole. Both machines run these lines, so what it costs is asked on both:

```lua
local BLAST = { cost = 25, wait = 90, reach = 3, damage = 40 }

local function pay(self, action, skill)               -- why not, or nil when it is paid
  if self:get("Health").current <= 0 then return "down" end
  if action.tick < self.ready then return "not ready" end
  if zigame.vars.get(self.mana) < skill.cost then return "no mana" end
  self.ready = action.tick + skill.wait
  zigame.vars.add(self.mana, -skill.cost)
end

zigame.net.on_action("blast", function(action)        -- in on_start
  local why = pay(self, action, BLAST)
  if why then return false, why end
  zigame.cue("blast")
  local at = self:get("Transform").position
  for _, hit in ipairs(zigame.physics.overlap_sphere(at, BLAST.reach, { ignore = self.id, as_seen_by = self.slot })) do
    local health = hit:get("Health")
    if health then hit:set("Health", { current = math.max(0, health.current - BLAST.damage) }) end
  end
end)

if keys.pressed("blast") then zigame.net.act("blast") end   -- in on_update
```

**What holds it** (`net/arena_tests.zig`): four bots play it on four machines at 150 ms ± 20 each way
with one packet in twenty lost, a simulated minute in every run and ten under `ZIGAME_NET_LONG=1`.
**Nothing a player does is counted twice or lost**: each action is decided once and answered the same
on both ends, none is left open, and the shots, coins, pulls, blasts and heals the game counted are
the ones that happened in the host's world. With the keys let go every client shows the host's world, and
the host's frames replay its digest at every tick. Ten minutes of it, beside the same arena as
1.0 had to make it (skills run by the host when the keys arrive, flashes as replicated things with a
`Lifetime`, all of it thirty times a second):

| ten minutes, four players | as 1.0 had to make it | with actions, cues and rates |
| --- | --- | --- |
| the host sends each client | 15,790 bytes/s | 10,270 bytes/s |
| the host sends in all | 49,780 bytes/s | 32,400 bytes/s |
| what a player does shows on their own screen | half a second later | in the tick of the key |
| what the three clients started | | 4,863 actions: 4,860 done, 3 refused, none twice, none lost |

## Playing over the network: the doors

| Door | What |
| --- | --- |
| `zigame net host <dir> [--port N] [--ws-port N] [--model lockstep\|rollback\|state_sync] [--players N] [--delay N] [--headless] [--seconds N]` | host a match on this machine: binds UDP `--port` (4242; 0 for any free one), prints what the others type to join (this machine's own address and the port) and, with `--ws-port`, takes WebSocket joiners there too (a browser page; [below](#the-browser-transport)), the window (or `--headless`) waits until `--players` (2) have joined, then the game runs. The person's command: it opens a socket (docs/PRIVACY.md) |
| `zigame net join <dir> <host:port\|ws://host:port> [--model M] [--delay N] [--headless] [--bot [--seed N]] [--seconds N]` | join one, by the host's address and its port (one without a port is refused) — the same project; it plays the host's model, which the welcome names (`--model` names one, and a host on another refuses the join, ["Sessions"](#sessions)); in lockstep the host's `--delay` is the match's (a joiner's is not used); `--bot` presses a seeded random walk instead of the keys ("A dedicated server") |
| `zigame serve <dir> [--port N] [--bind ADDR] [--max-players N] [--seconds N]` | a dedicated server: state sync with no player of its own, headless, up to 16 joiners who come and go ("A dedicated server", below). The person's command: it opens a socket |
| `net_status` (tool), `/net_status` | the live match: role, model (empty on a joiner until the host's welcome names it), address (and `ws_address`, the `ws://` address a page joins, on a host with `--ws-port`; empty otherwise), players with their round trips and `transport` (`udp`, `ws`, `provider`, or `sim` in the harness), the tick, the delay, rollbacks / re-simulated ticks or stalls, bytes each way, a desync tick, and the last thing that happened; in state sync a client's corrections (max, mean cm) and interpolation delay and the snapshots sent or received; `NotSupported` with none |
| `who_is_told` (tool), `zigame net told <dir>`, `/who_is_told [player]` | state sync: which player the host's rules tell of which `Replicated` thing in the open scene, and why not of the rest ("Who is told", above) |
| `judged_shots` (tool), `/judged_shots [player]`; `--shots N` of `zigame net simulate` | state sync with `net.fair_hits`, on the host: its players' last blows, where each saw its target and where that stood, and why one did not count ("Fair hits", above) |
| the **network pill** in the preview's status strip (tag `net-pill`) | `net: 2/2 · 306 ms · 12 rb` while a match is live on the editor's session (`waiting 1/2` before it starts, red once a peer left); a state-sync client shows its largest correction (`· 2.1 cm`), the host its clients' late inputs (`· 0 late`) |
| `net_simulate` (tool), `zigame net simulate`, `/net_simulate` | the harness above; `--model state_sync [--players N] [--host-idle]` adds per client the bytes a second from the host, corrections, the interpolation delay, frames carried forward, the largest pop, the props it predicted, and the two replay checks |

A live match is `net/live.zig` on the Session (`Session.net_live`, `netHost` / `netJoin` /
`netLeave`): while one is on, `Session.advance` runs the frames through it — the match's
ticks at the peers' pace, never this clock's alone — and both standalone loops defer to it.
The log gets a line every five seconds of ticks (`net: tick 300 digest … (N rollbacks, N
stalls, rtt N ms, N bytes/s sent)`), for the state at a whole multiple of 300 and at no other
tick, so two terminals side by side show the same digest at the same tick. In rollback it comes a
few ticks later, once every player's keys up to that tick are in: a guess is never in it. A
peer leaving, a lost host or a refused join ends the ticking and says why; the window stays.
Stop in the editor leaves the match, so nothing that still arrives reaches the scene you edit. A level
the game loads (`replace`) stops play there as it does without a match, and the others wait until you
press Play.
A join nothing answers for ten seconds says so too (`live.no_answer_ms`): a host refuses another
game's packets without a word, and a firewall looks the same, so the line names both.
Hosting and joining are never MCP tools on their own: an agent verifies with `net_simulate`
and reads a person's match with `net_status`; what the game itself asks for in the agent's run
opens on the person's yes (below).

### When the agent's run asks

A game's own `host_game` / `join_game` row or `zigame.net.host` / `join` meets one gate,
`net_ops.gameNetwork`, which answers one of three:

| Where the game runs | Answer |
| --- | --- |
| The person's own play of a trusted project — Play in the editor's preview, `zigame run`, `zigame net`'s window, a packaged game | **opens** |
| **A run the agent started** in a trusted project — its `play` or `step` from Stopped, in the editor's preview or `zigame mcp` (`Session.agent_run`: the play began inside a call the mailbox ran) | **asks the person**: nothing opens, the request waits on the Session (`Session.net_ask`, the newest one) |
| An untrusted project, a play test (`run_tests`, `zigame test`), a replay, `net_simulate`'s peers, any other headless session | **refused**, and nobody is asked |

A run is the agent's or the person's from the moment play begins: the person's Play stays theirs
when the agent then steps or presses in it, and Stop ends the run and withdraws its request.

**Asking.** A request that asks writes one warning to the log — `zigame.net.join: the game asks to
join 127.0.0.1:4242 in the agent's run; nothing opened. It opens only on the person's yes: call
allow_game_network with {"request":"join 127.0.0.1:4242"}` — and a `net_request` row to the event
trace (`{"request":…,"answer":"asks the person","call":"allow_game_network"}`; the other answers
are `opened`, `failed` and `refused` with `why` `untrusted`, `play_test` or `headless`). The
agent passes the request unchanged to **`allow_game_network`** (`ops/net_ops.allowGameNetwork`),
which is `requires_user_interaction`: on no allowlist, so the person is asked before it runs —

- **in the editor**, on the approval card: "Allow the game to join 127.0.0.1:4242?" (or "host a
  match on UDP port 4242?") over "The agent's test run: the game's own code asks to open the
  network" (`chat_fold.approvalText`). **Allow once** opens that one request; **Deny** sends the
  typed words back and nothing opens; **Always allow** is remembered for this person and
  project, outside it, removable in `/permissions` — and gives the agent's runs of this trusted
  project what the person's own Play already has. A card nobody answers is withdrawn after ten
  minutes, and the tool never runs.
- **in a terminal** (`claude` with the `.mcp.json` that `zigame mcp` writes), by the CLI's own
  permission prompt: the tool carries `_meta["anthropic/requiresUserInteraction"]` and is on no
  allowlist zigame writes, so Claude Code shows "allow_game_network(request: "join …")" and runs
  it only on a yes. A person who runs their CLI with every prompt switched off has answered ahead.

On the yes the op opens exactly the waiting request, with the game's own options (its model, its
players), once: a request that differs from the waiting one is refused naming the right one, so
no call opens anything the game did not ask for; one that comes after Stop, in an untrusted
project or with a match already live answers why in words (an error result) and opens nothing. A
`join` address is at most 64 bytes of letters, digits and `.:-[]`, so the card and the prompt show
exactly what is reached. There is no CLI door and no `/` command (`slash_commands.excluded`): the
request lives in the agent's running game, and the person's own doors are their Play and `zigame
net host` / `join`. Lua's `host` / `join` answer false while the request waits; the session is
networked once it opens (`zigame.net.is_networked()`). Tests: `mcp/allow_game_network_tool_tests.zig`
(the agent's real road through the mailbox, loopback only), the card in
`editor/permissions_card_tests.zig`.

## The browser transport

A browser page has no UDP socket, so it joins over a **WebSocket**, and a native joiner may
too: the same sessions, channels and sync models run over it unchanged.

- **The host** takes WebSocket joiners beside UDP ones: `zigame net host <dir> --ws-port N`
  (0 for any free port; the printed line names `ws://<address>:<port>`). `net/ws.zig`'s
  `Ws.listen` accepts on a thread of its own with its own `Io.Threaded` (the MCP server's
  shape), each connection a task; `transport.Mux` puts the UDP socket and the listener
  behind the one `Transport` the session sends through, by the kind of the address
  (`Address.ip` or `Address.ws`). One match takes any mix of the two.
- **One datagram is one binary message** (RFC 6455; `net/ws_frame.zig`,
  `net/ws_handshake.zig`), at most 1200 bytes as over UDP. Nothing above changes: the
  channels still ack and resend; TCP's ordering only costs latency on a lossy link.
- **A hostile peer loses its own connection, never the host's**: a request head over 4 KiB,
  a request that is not an upgrade (400, or 426 for a wrong version), a frame unmasked
  (1002), text (1003), longer than a datagram or a message reassembled past one (1009), a
  bad close — each closes that connection with the code in brackets, and the host and its
  other joiners carry on. 64 connections at most (503 past that); the handshake has 5 s. A
  joiner that stops reading loses datagrams once its 64 KiB send queue is full rather than
  holding the host up — the session's resends and timeouts cover it as they cover loss.
  Pings are answered; a close is echoed. Any page's `Origin` is accepted: the game id in
  every packet is what refuses another game.
- **A host that stops says so** (1001): what is queued for its joiners has half a second to go
  out, then the host ends every connection itself, one that has said nothing since it connected
  too, so no joiner can keep the host from stopping.
- **A native joiner**: `zigame net join <dir> ws://host:port` (`Ws.connect`; the ops layer's
  `net_ops.join` takes the same text). A host's peer over WebSocket shows as `ws://<address>:<port>` in
  `net_status`, with `transport` `ws`, a UDP one as `<address>:<port>` with `udp`; the host's
  own `ws_address` is the `ws://` address its listener has (empty without `--ws-port`).
- **`wss://`**: the native listener speaks plain `ws://` only, and an https page may open only
  `wss://` — a page served over https reaches the host through a TLS proxy in front of it
  (any reverse proxy that passes WebSocket upgrades). A native `wss://` join is refused and
  says so.
- **The page** (`web/zigame-net.js`, `src/web/net.zig`): `?join=ws://host:port`, joined right
  after the start; what it says while connecting, waiting, when the host cannot be reached
  and when it leaves: docs/WEB.md -> "Joining a match". Its `Browser` transport queues what
  the session sends until the page's socket opens (64 datagrams each way).

Tests: `ws_frame.zig` and `ws_handshake.zig` (units), `ws_tests.zig` (a raw client against
the listener: masking, fragments, ping, and each refusal above; a stalled reader beside a
served one), the transport conformance tests over `Ws`, `ws_live_tests.zig` (a WebSocket
joiner under lockstep and rollback, 240 frames in sync; a UDP and a WebSocket joiner in one
match; the same two under state sync, each joiner's keys moving its own body on the host with
corrections under 1 cm), `src/web/net_tests.zig` (the page's side against a real host), and
`tools/web/net_check.mjs` (a native host and headless Chromium, two processes, offline; with
`--serve`, a dedicated server, two bots and the page).

## Lua API, custom RPCs, late join, and menus

- **`zigame.net.*` (and read-only `net.*` in the console / watches):** scripts query
  `is_networked()`, `is_host()`, `role()` (`"offline"` / `"host"` / `"client"`), `model()` (nil on a
  joiner until the host's welcome names it), `state()` and `note()` ("A game's own menus", below),
  `local_slot()`, `peer_count()`, `rtt()`, and `players()` (`{ { peer, slot, rtt_ms }, ... }`).
  Write-mode scripts can also start or stop sessions via `host(port [, { model, players, max_players }])`,
  `join(address [, { model }])` (no `model`: the host's, "Sessions"), and `leave()` (asked from inside the match's own tick — `on_update`,
  a `net_message` handler, a `leave_game` row — it takes effect when that frame ends) — where `address` accepts IPv4/IPv6 literals or
  hostnames (`localhost:4242`, DNS via `Live.resolveAddress`).
  **Only in the person's own play of a trusted project** (the editor's preview, `zigame run`'s or
  `zigame net`'s window, a packaged game), and in a run the agent started once the person allows
  that request ("When the agent's run asks" above): anywhere else — untrusted, headless, a
  replay, `net_simulate`, a play test — `host` and `join` answer false, the `host_game` /
  `join_game` rows below do nothing, and the log says why (`net_ops.gameNetwork`,
  docs/PRIVACY.md).
- **Reliable custom RPC messages (`Kind.custom`):** `zigame.net.send(slot, topic, payload)` and
  `zigame.net.broadcast(topic, payload)` deliver reliably on a dedicated inbox separate from the
  sync models, with host star-relay (stamping the true sender slot so clients cannot spoof
  `from_slot`). Scripts receive them via `zigame.on("net_message", function(msg) ... end)` with
  `{ from_slot, peer, topic, data }`.
- **The next level.** In lockstep and rollback every machine runs the game's rules, so a scene they
  load is loaded on all of them in the same tick. In state sync the host alone runs them: a client is
  told of what is `Replicated` in the next level and stays between the walls of the last one until it
  loads the scene too. So the host says which level it is in, when it begins and once a second,
  for those who join later in the match's first scene:

  ```lua
  -- the game's rules, on an entity of every level
  function on_start(self)
    if not zigame.net.is_host() then return end
    local function tell() zigame.net.broadcast("level", zigame.scene.loaded()[1]) end
    tell()
    zigame.every(1, tell)
  end
  -- ... and where a level ends: zigame.scene.load("scenes/two.json")

  -- each player's entity: its script runs on that player's own machine
  function on_start(self)
    if self:get("PlayerSlot").slot ~= zigame.net.local_slot() then return end
    zigame.on("net_message", function(message)
      if message.topic ~= "level" or message.from_slot ~= 1 then return end
      if message.data ~= zigame.scene.loaded()[1] then zigame.scene.load(message.data) end
    end)
  end
  ```

  Slot 1 is the host's (a dedicated server's messages come from slot 0), so no other player can send
  everybody elsewhere.
  - Whoever loads the scene has the host's world of it from then on, as one who joined late has: what is
    `Replicated` there is the host's to run and is there once, whoever was first. A client that is
    there before its host is told of nothing until the host is there too.
  - **What is not `Replicated` runs at the host alone** in every scene, loaded or added, as in the
    first: the level's own scripts, a spawner, a goal. What is under a player's own `PlayerSlot` runs
    on that player's machine too. A game from 1.0.0 keeps what it did: in a scene that came after the
    first every machine runs it, so a spawner there makes its things once for each player, until you
    turn `host_runs_every_scene` on (docs/PROJECT_FORMAT.md → "Behaviour"). Until then, begin what
    the host decides with `zigame.net.is_host()`, as above, or make it `Replicated`.
  - So a player's game that goes to a scene of its own, its title or its menu, **leaves the match
    first**: `zigame.net.leave()`, then `zigame.scene.load`, in the same tick if you like. While the
    match is on, the scripts of that scene don't run there.
  - A scene that is **added** (`"additive"`, `"swap"`) with `Replicated` things in it is the host's to
    add: the clients are told of those, and one that adds it too has them twice. Walls and the like,
    which are not `Replicated`, go in a scene that every machine adds. A film, a conversation or a
    quest in it is there once either way, the host's ("Stories in a match"); somebody with a body
    who has a conversation is `Replicated` for that, so they are the host's to add.
- **In-game lobby reactions:** UI buttons and reaction rows support `host_game` (target = port,
  value = `"model,players"`; the players are the cap, so a row's host admits no one after the start), `join_game` (target = `"host:port"`, value = a model, or empty for the host's), and `leave_game`.
  Local UI/menu presses stay responsive on networked clients via local input routing even while
  simulation inputs come from the network driver.
- **State-sync upgrades:**
  - `.owned` entities receive host-authoritative non-`Transform` fields (`Health`, `Variables`,
    `Animator`, etc., via `ApplyOptions.skip_transform = true`) without clobbering local prediction.
  - `CharacterBody` owned players are measured and smoothly reconciled via `PhysicsWorld.shiftBody`
    alongside `RigidBody` players.
  - `Variables.number` and an `AnimationStates` parameter step discretely rather than
    float-interpolating, and an animation's clock (`Animator.time`, an `AnimationLayers` row's,
    an `AnimationStates` row's time and fade) is drawn between two snapshots only the way it
    runs: backwards for a clip with a `speed` below 0, never for one that started again;
    a clip with `root_motion` moves nothing that the snapshots put in its place (`.proxy`): its
    travel is in them already, and the picture is without it, as on the host. Where the `Transform`
    is not sent (a model below its body, `fields` just `Animator`), it stays where it is on a client.
  - A looping clip's clock runs on for ever, past the hour `Animator.time` holds, and below 0
    when it plays backwards: what is sent is the same moment of the clip inside the field's
    range (`Animator.keptTime`).
  - **Late join & drop-in/out:** hosts started with `max_players > expected_players` admit late
    joiners after match start (`StateSync.Host.addLatePeer`), sending all dynamically spawned
    replicated entities in parent-before-child order, and continue running if a client leaves.
    `start` tells every client the match is drop-in (`NetSession.match_drop_in`), so a client
    plays on when another leaves and stops only when it loses the host.
  - **Live `EditSync`:** in a state-sync match `Live` lazily attaches `procgen/edit_sync.zig` on a
    dedicated `edit_inbox` so `zigame.planet.dig` / `fill` / `paint` edits replicate reliably across
    host, clients, and late joiners. Every `Planet` and `TerrainVolume` has one of its own, attached
    again when that world is rebuilt (a new spec makes a new instance, known by its `serial`), and
    every message names its world (docs/PROCGEN.md → "Edits over the network"). A client destroys a
    thing's ground with the thing, so what comes with its number next has none of the old holes.
    Under lockstep and rollback nothing is attached: every side's script makes the edit on its
    own tick.
  - **A full window costs only its own player** something: that somebody joined or left goes to
    everyone who has room, and never keeps a newcomer out (`NetSession.tellOthers`).
  - **Per-slot built-in behaviours:** `PlayerController`, `Vehicle`, `Shooter`, and `Switch` read
    their entity's `PlayerSlot` (defaulting to slot 1) so built-in controllers work out of the box
    in multiplayer.
- **LAN beacon encoding (`src/net/lan_discovery.zig`):** compact `ZGL1` beacon encode/decode and
  TTL-pruned `LobbyTable` for local server browsers; it lists at most 64 games
  (`max_lobby_entries`: beacons are anyone's UDP, so a flood of made-up hosts stops there).

### A game's own menus

A game that hosts or joins from its own menu has a player waiting in front of it, and zigame draws no
screen for that: the browser page and the editor say how a match stands, a packaged game says what its
own screens say. Two calls tell a script:

| `zigame.net.state()` | when |
| --- | --- |
| `"offline"` | there is no match |
| `"joining"` | the host has not answered |
| `"waiting"` | hosting, or in, and the match has not started |
| `"playing"` | the match runs |
| `"refused"` | the host turned this copy away |
| `"stopped"` | the match is over: a player left, or the host did |

`zigame.net.note()` is the match's last words, written for a player to read: who joined or left, that
nobody answers, or which side has to update the game ("Two versions that meet"). It is `nil` when there
are none.

**While a match the game opened doesn't run, the world waits and the menus go on**, as behind a screen
that pauses it: the screens answer, and the scripts with `runs_while_paused` run. A game finished on
1.0.0 stands still as it did then, until you turn `online_menus` on (docs/PROJECT_FORMAT.md →
"Behaviour"). A match that a command or a page opened always holds the whole game until it runs.

What the game has to do itself is one script with `runs_while_paused` on its menu:

```lua
function on_update(self, dt)
  local state = zigame.net.state()
  if state == "playing" then
    zigame.ui.hide("title")
  elseif state ~= "offline" then
    zigame.ui.set_text("status", zigame.net.note() or "Waiting for the other player")
  end
  if state == "refused" or state == "stopped" then zigame.net.leave() end
end
```

- **Take the menu away on `"playing"`**, which every side reads first on the match's first tick. Taken
  away while it waits, it can go a tick earlier on one side than on the other, and the two worlds differ.
- **Leave a match that was refused or is over**: until then `host` and `join` answer false. They may
  follow `leave()` in the same frame, for a "Try again" button.

### A menu in a match

**A menu somebody opens is theirs alone**, in every model: the scene's pause screen, a screen a button
shows, and the engine's `controls` and `accessibility`. The match goes on behind it, on that machine as
on the others, whatever its `pauses_world` says. What is pressed in it is not sent, so their player
stands still, and a key that was down when it closed is no press until it is let go. A rollback that
plays old ticks again does not press anything in it twice.

A screen **the game** shows (`zigame.ui.show` in a script, a `show_screen` row on a trigger) is part of
the match: it comes up on every machine in the same tick, and one with `pauses_world` stops them all.
One that a person has open already becomes everybody's then. So open a person's own menu with the pause
key or a button's row, not from a script. And take down from the script what the script shows
(`zigame.ui.hide`): a person who closes it closes it on their machine alone, and that puts the match
out of sync.

`zigame.ui.shown` and the `screen_shown` event speak of the machine they run on, and a button's rows
act on that one alone. In lockstep and rollback nothing in the world may depend on them: a button whose
row is `load_scene` puts the match out of sync. That goes for a `talk` or `tracker` screen of the game's
own too, which a conversation or a quest puts up on each machine: what every one of them hears in the
same tick is `talk_start` and `talk_end`. A row that would change a value of the game, such as
`set_field`, does nothing there (docs/UI.md → "Values"); in a game made with 1.0 it does, on that machine
alone, until `screens_leave_matches_alone` is turned on.

**In rollback the screens the game shows go back with the world.** One that came up in a tick that is
taken back is not up and stops nothing; one that was taken down is up again. When the tick runs again and
shows it again it is the same screen, with the player's place in it. Its own rows hear of it once: that it
went, when it was shown on a wrong guess, and that it came, when it was taken down on one. The screens a
level starts with are up from its first tick on every machine. A menu that a person opened or closed stays
as they left it.

What a script writes on a widget does not go back (`zigame.ui.set_text`, `set_visible`, `set_image`,
`set_bar`): bind the words to a variable, or write them in every tick. Nor do the tables behind lists: a
row that `add_item` puts in on a wrong guess is there twice afterwards, and a level loaded on one leaves
them empty. So give a list its whole table with `set_items`, in every tick.

## Procedural worlds over the network

A `Planet`'s world is its seed plus an ordered edit log (docs/PROCGEN.md), so it rides the
same models: in lockstep and rollback a script's `zigame.planet.dig` happens on every peer on
the same tick from the same inputs, and a rollback save holds every world and how long its edit
log was. A restore puts those worlds back, whatever the guess had put in their place, and forgets
the edits since (`procgen_ops.editMarks` / `rewindEdits`), so a dig on a mispredicted frame is
taken back with it and none from before is lost — Seedworld holds in sync under `net_simulate` at
100 ms with 2 % loss in both models, and two `zigame net` processes on loopback print the same
digest every 300 ticks. For what the input model cannot carry — a person's or the agent's edit
on one machine, a late joiner, a server-authoritative game — `procgen/edit_sync.zig` is the
**host-authoritative** path over this session layer: a client's dig is a request, the host
orders it into the log and broadcasts `(sequence, edit)`, everyone applies in order, and a late
joiner gets the world's identity and the whole log (docs/PROCGEN.md → "Edits over the
network"; 200 ms client to client at 100 ms a hop in the end-to-end test).

## Crowds over the network

A `Crowd`'s units are never sent: every peer steps the same rows from the same frames
(docs/SCALE.md), its waves come on the crowd's own clock and its attacks are counted in the
step, so lockstep carries a hundred thousand units for the price of the players' input frames.
**Swarmfall** (`zigame new <dir> --example swarmfall`) is the slice: one to four builders in
lockstep co-op, and the end-to-end test (`src/crowd/gate25c_tests.zig`) plays it with two peers
at 150 ms / 20 ms jitter / 5 % loss — scripted play from both players and `net_simulate`'s
random walk — in sync for a simulated minute (ten under `ZIGAME_NET_LONG=1`). Its lockstep runs
at 30 Hz (`net.tick_rate`, as its crowd steps), and four players average about 3.5 KB/s a peer
("Bandwidth" above). Its title and
its HUD neither pause nor capture input: the game shows them, so they would stop everybody. The menu
on Esc is its player's own ("A menu in a match" above).
Rollback plays it as well, with the units' rows in every save (0.9 MB a save after a minute): right
for a crowd of hundreds or a few thousand, while a swarm stays a lockstep game.

## A dedicated server

`zigame serve <dir> [--port N] [--ws-port N] [--bind ADDR] [--max-players N] [--seconds N]` (also
`zigame net serve`) runs the project as a **state-sync host with no player of its own** (`net/server.zig`,
`Live.Options.server`). It has no window, GPU or sound device, and every slot 1 …
`--max-players` (16, the most) is a joiner's. It starts at once and runs on with nobody
connected; players join late and leave whenever they like.

It is the person's command. It binds UDP `--port` (4242; 0 for any free one) on `--bind`
(every interface, `0.0.0.0`, unless told otherwise; the tests and the soak bind `127.0.0.1`)
and prints what to type to join (`zigame net join <dir> <address>:<port>`, no model: a joiner plays the
server's; bound to
every interface it says so and leaves this machine's address to the person). Like
hosting, it is never an MCP tool; `net_status` reads it.

**Browser players.** With `--ws-port N` it also listens on TCP port N of the same interface
for WebSocket joiners (0 for any free one), in the same match: the host's `Mux` (→ "The browser
transport"). A page joins from `?join=ws://<server>:N`, a bot or a native
player from `zigame net join <dir> ws://<server>:N`. The first line names
both: `serving <game> on 127.0.0.1:4242 and ws://127.0.0.1:4243 (state sync, up to 16 players);
join: zigame net join <dir> 127.0.0.1:4242, or from a page
?join=ws://127.0.0.1:4243`. A page whose link asks for another model (`&model=lockstep`) is
refused and told which (→ "Sessions"). `src/net/server_tests.zig` (`server_ws`) plays a UDP
bot and a `ws://` bot on one server, again with its frames 1 ms apart (`server_ws_lag`), so
what crosses the sockets takes more of them, as on a busy machine; `node tools/web/net_check.mjs --serve` (docs/WEB.md ->
"Joining a match") adds headless Chromium (or Firefox, `--firefox`) beside them, offline.
Measured 2026-12-08, every link and bot naming no model: the page
plays the server's state sync 367 ms (Chromium 156) / 469 ms (Firefox 157) after it opens,
its held key moves its body on the server, its corrections
are at most 0.06 cm, no side logs a DESYNC, and it says the host has left 2 ms after the server
stops.

- **The session.** `NetSession.serve` is a host with `local_slot` 0. It counts only its
  joiners, hands out slots from 1, and frees a slot when its player leaves (a rejoin gets one
  again). `welcome` carries the host's own slot (0 here) as a twelfth byte, so a client never
  takes the server for player 1. `start` gives the match all `--max-players` slots.
- **Slots and bodies.** A player's body is what the scene gives their slot: every entity with
  a `PlayerSlot`, and everything under it.
  - At the start, the host first takes the scene's replicated entities as the clients load
    them. The server then keeps a copy of each slot's entities (`server.Slots`, component
    JSON) and clears every slot, since nobody holds one yet.
  - A joiner's slot gets its copy spawned after the next tick, and the clients hear of it as
    they hear of any spawn. What named another thing of the copy names the new one: a joint, the
    part it holds.
  - A `PlayerSlot` entity with no `Replicated` that has something with one under it (a ragdoll's root,
    a script over its parts) gets a `Replicated` as the match begins, on the server and on every client:
    its place, told to whoever is told of one of the parts (`audience: parts`). Without it the clients would
    keep the scene's, and the parts made anew would be under nothing. Who is told of a part is what it is
    when a person hosts.
  - A leaver's entities go at once.
  - In another scene ("The next level" above) the copies are taken anew, and the slots that nobody
    holds are cleared there too: who takes one later gets the body that level gives it.
  - A game that makes its own player entities keeps them: a slot already holding one is not
    filled.
- **Late joiners**, which here means every joiner.
  - The host tells a newcomer first which of the scene's entities are gone since the start
    (`SceneRecord.gone`), however many, so an id the world handed out again arrives as the
    new entity; then of everything that appeared since, the nearest first.
  - A client whose tick is behind the snapshots it reads moves its clock once
    (`Driver.keepClientAhead`). It jumps to the newest snapshot's tick, plus the round trip and
    the host's input buffer, so its frames land before the host's tick reaches them however
    long the host has run.
- **`net_status`.** Every side reports `sent_per_second` and `received_per_second` (bytes,
  mean since the start). A server adds `server`, `max_players`, the players in now, and the
  tick time: `tick_p50_us` and `tick_p99_us` over its last 3,600 ticks (a minute) and
  `tick_max_us`, the longest since it started. `zigame serve` prints the same as a line every
  ten seconds, and once at the end (`server done: …`).
- **Bots.** `zigame net join <dir> <address>:<port> --headless --bot [--seed N]`
  joins as a player whose hands are a seeded random walk over the input map (`net/bot.zig`),
  over UDP (`<address>` is `ip:port`) or WebSocket (`ws://ip:port`, a server with `--ws-port`).
  It is the same walk `net simulate`'s peers press, and the same seed presses the same
  frames. A state-sync client ends with a `state sync:` line: its corrections (count, max and
  mean cm), the snapshots and the bytes a second it received, and `(DESYNC)` if any.

**The soak.** `tools/net/soak.sh [--clients N] [--seconds S] [--project DIR]` runs `zigame serve`
on 127.0.0.1, pinned to one core (bots off that core and its SMT sibling), and N bot processes
against it. It reports the server's CPU (% of one core, 5 s samples), peak memory, bytes a second
per client, tick p50/p99/max, and the bots' corrections and desyncs. Every zigame it starts gets
a scratch HOME. Its default project is a floor, sixteen walking player bodies (one per slot) and
six crates, all `Replicated`.

Measured 2026-12-06: 16 bots for 30 minutes, ReleaseFast, on one core of a Ryzen AI MAX+ 395,
sharing the machine with other builds.

| What | Measured |
| --- | --- |
| bots in the match at the end | 16 of 16; 0 desyncs |
| server CPU | mean 10.7 %, max 13.0 % of one core. Idle (no players) it is 8.9 %: the frame pacer yields the last 1.5 ms of every frame (`frame_pacer.default_spin_ns`), so sixteen players cost about 1.8 points |
| server peak memory | 22 MiB (VmHWM) |
| per client, server to client | 6.1 KB/s (30 snapshots a second) |
| per client, client to server | 17.2 KB/s: 60 packets a second, each carrying the last 12 input frames (`state_sync.input_redundancy`, 20 bytes a frame then; 24 since protocol 6, about 2.9 KB/s more by arithmetic, not measured; since 7 the map's own length, 24 bytes for 64 actions and fewer for fewer) |
| server total | 98 KB/s out, 276 KB/s in (0.8 and 2.2 Mbit/s) |
| tick time | p50 216 µs, p99 511 µs (the last minute), against a 16.7 ms frame; the longest 22 ms, once, 2 minutes in, while another build ran |
| corrections | each bot's mean 0.07–0.11 cm; the largest 0.6–26 cm, where bodies bump (other players are drawn in the past) |

**What a $5 server holds.** A $5 server means 1 vCPU and 1 GB of RAM. Memory fits with room to
spare: 22 MiB of 1 GB. The CPU is measured here at about 11 % of a fast desktop core. A cloud
vCPU is slower, by how much is not measured, but even one five times slower would stay under
about half load. The tick keeps a 30x margin at p99. Bandwidth for a full house running all
month is 254 GB out and 715 GB in; compare that with the plan's included transfer. So sixteen
players on this kind of scene fit. A game with heavier physics or scripts should run the soak
on its own project (`--project`).

**`zigame-server`, the server build.** `tools/zig build server` (any `-Doptimize` and
`-Dtarget`; under `-Dgpu=false` it is part of the default install) builds `src/server_main.zig`
over the same core modules as `zigame`, compiled the same way, and none of the graphics ones.
- **What it runs**: `serve` (and `net serve`); `net host|join --headless`, with `--bot`, so a
  second box can fill a server with bots (`tools/net/soak.sh --zigame <it> --project <dir>`
  needs nothing else); `net simulate`, the game's netcode against simulated players with no
  socket; `check`; `version` and `--help`. Each is the full zigame's own function; only the
  dispatch (`cli/server_commands.zig`) is narrower. Any other command, and a `net host` or
  `join` without `--headless`, exits 2 and names the full zigame.
- **No graphics code**, three ways. Its module has no wgpu, SDL3, dvui or dvui-ds, so a path
  from `serve` into them fails to compile. `runtime/standalone.zig` reaches the window only when
  the binary's root does not declare `zigame_windowless`. And the step runs
  `tools/server/link_check.zig` on the binary before installing it (an unfiltered
  `tools/zig build test` builds and reads it too): it fails on SDL3's,
  wgpu-native's, dvui's, the editor shell's or the renderer's names, or when the binary has no
  names to read. Run on the full zigame, it lists all seven.
- **The same game**: `tools/server/digest_check.sh` (Knockabout by default, loopback only). The
  two binaries' `net simulate` reports are equal but for the wall time. In a lockstep match of two
  seeded bots over UDP, zigame-server hosting a full zigame logs the same digest at every tick
  as the full zigame hosting one. A full-zigame bot on either build's `serve` stays in with no
  desync. Measured 2026-12-08 (20 s matches): the reports equal; the digests equal at ticks 300,
  600 and 900 on all four sides, and so were both sides' last digests (frames 1186 and 1185); on
  `serve`, the same `state sync:` line from both. A joiner on another seed changes the digest at
  tick 300, so the bots' presses are in it.

Sizes, ReleaseFast for `x86_64-linux-gnu.2.36`, the image serving Knockabout (1.4 MB), measured
2026-12-08 and again 2026-12-09 with podman 5.8.7 (`debian:bookworm-slim` is 78.0 MB of each
image):

| | before: the full zigame | zigame-server |
| --- | --- | --- |
| binary | 188.6 MB | 104.9 MB |
| binary without its debug info (`objcopy --strip-debug`) | 49.2 MB | 19.0 MB |
| image | 266.8 MB (the binary with its debug info) | 97.2 MB without its debug info (`NAME`), 183.1 MB with it (`NAME-debug`) |

**The container.** `tools/server/` holds the image recipe; nothing is pulled or pushed:
- `build.sh <project> [--tag NAME] [--only stripped|debug]` builds `zigame-server` once,
  ReleaseFast for `x86_64-linux-gnu.2.36` with `-Dgpu=false`; it needs only libc and libm. From
  that one binary it builds two images:
  - `NAME` (default `zigame-server:local`) holds a copy stripped of its debug info
    (`objcopy --strip-debug`, or `llvm-objcopy`; with neither it stops and says so): a panic's
    stack trace names each function but not its file and line.
  - `NAME-debug` (`zigame-server:local-debug`; a `NAME` with no tag gets `:debug`) holds the
    binary as built, so a trace names the file and line too.
  - `--only` builds one of them. Each image's context is its binary and a copy of the project;
    then `docker build --pull=never` (podman works the same).
- The `Dockerfile` is `debian:bookworm-slim`, a non-root user, `EXPOSE 4242/udp` and
  `4243/tcp`, and `ENTRYPOINT zigame-server serve /srv/zigame/game --port 4242 --ws-port 4243`;
  run it with `-p 4242:4242/udp -p 127.0.0.1:4243:4243/tcp`, the WebSocket port for the TLS
  proxy only.
- The `Caddyfile` ends TLS for `wss://$ZIGAME_DOMAIN` and proxies to `$ZIGAME_WS_UPSTREAM`,
  the server's `--ws-port` (`127.0.0.1:4243` with the run line above). A page served over https
  joins with `?join=wss://<domain>`.

## What is not here yet

- relaying between players behind routers: a dedicated server
  is `zigame serve` (above), and a joiner needs the reachable address of the host or server;
- WebRTC data channels for a page (unordered, so a lost datagram does not hold up the next);
  `wss://` on the native listener itself (today a TLS proxy in front of it); a page hosting a
  match (a browser cannot listen);
- a `FloatingOrigin` in state sync: the host and each client move their own and tell nobody, so
  far from zero a client sees the host's things whole cells from where they are. Turn its `enabled`
  off there. In lockstep and rollback it moves in the same tick on every machine;
- the channel header is 24 bytes (and each message's 4) on every packet: half of rollback's
  3.6 KB/s a peer is headers, sixty packets a second a link — a shorter header once a link is
  established is the next saving, for both models;
- prediction of other players: a state-sync client draws them in the past, so a bump
  between two players arrives as a correction (server-authoritative prediction of the
  whole world, Track A's fourth model, is later); `Replicated` fields in the property grid
  beyond the component's own; the `net_status` numbers as a graph in the editor;
- a smooth start on a dedicated server: a joiner's own body is the server's copy as it was
  when its spawn left, so the joiner's first correction is how far the body went on the
  server meanwhile (the client's lead and the spawn's trip: tens of cm for a body that
  walked), smoothed in like any other, and one mostly up or down on a body that lands
  meanwhile can keep it bobbing a few cm for a second and more;
- an action that shoves a body farther than `prediction_radius` from its player: the shove shows
  when the host's word arrives (a nearer one shows at once), and a handler's `zigame.spawn`
  coroutine is not taken back with the rest;
- the past of a mesh, convex or plane collider: a query meets it where it is, fair hits or not
  (a behaviour's box asks only where the thing stood, so it meets those too).
