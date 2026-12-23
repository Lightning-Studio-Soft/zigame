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
those of the player it is in the match, the host's say in state sync.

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

`transport.Transport` is one vtable — `send(to, bytes)`, a non-blocking `receive(buffer)`,
`address()` — over datagrams of at most 1200 bytes, delivered whole or not at all. Nothing
above it retries, orders or acknowledges.

| implementation | what it is for |
| --- | --- |
| `SimNetwork` | N endpoints in one process with the wire you describe: `latency_ms`, `jitter_ms` (uniform either way), `loss_percent`, `duplicate_percent`, `reorder_percent` (held back one more latency), `bandwidth_bytes_per_second` (a datagram waits for the link before its latency starts). Everything random comes from one PRNG seed, and the clock is `advance(ms)` — the same seed and calls are the same deliveries on every machine. With no conditions it is a loopback |
| `Udp` | a socket bound with `std.Io.net` (`0.0.0.0:<port>`, 0 for any free one); a reader thread of its own (a separate `Io.Threaded` so `destroy` can join safely) blocks on it, drops oversized or truncated datagrams, survives transient socket errors, and fills a 256-slot ring the owning thread drains once per frame; closing wakes the reader with an empty datagram to its own address. A single-threaded build (the browser) has no UDP |
| `Ws` | WebSocket: `listen` (a host taking joiners) or `connect` (a joiner), one binary message a datagram ([The browser transport](#the-browser-transport)); a single-threaded build has none |
| `Mux` | up to four transports as one: sends by the address's kind (`ip` or `ws`), receives from each in turn — a host's UDP socket and WebSocket listener |
| `web.net.Browser` | the page's WebSocket, whose bytes the page moves through the module's exports (docs/WEB.md -> "Joining a match") |

## Channels

`channel.Channel` is one peer link. Every packet carries a 24-byte header — magic `ZGNT`,
`protocol_version` (7 since 2026-12-09: a frame is its input map's own size, any number of actions, "Input frames"; 6 since 2026-12-09: an input frame carries 64 buttons, 24 bytes where it was 20,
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
`host_lost`. Non-`hello` packets from unjoined addresses are dropped, peer/slot/player counts and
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
"tick_rate": 30 }` (docs/PROJECT_FORMAT.md → "Network"; 60, 30, 20 or 15; read and checked by
`project/net_settings.zig`). It is the game's,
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
- the events waiting for the next frame's reaction rows (a script's `zigame.emit` and the
  variables it wrote): the frame a rollback goes back to hears what the one before it said;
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
  of 250,000 is a lockstep game (docs/SCALE.md).

What it cannot carry is said, not hidden: a function, a userdata or a table met twice is kept
**by identity** (right for code, a documented gap for anything else) and every such value is
a `Warning` naming the script and where it sits; a **coroutine** (`zigame.spawn`) cannot be
rewound and is cancelled on restore, with a warning. ⚠ A rollback game keeps its state in plain
tables, `self.state` and locals of numbers, strings and tables.

While the driver re-simulates ticks it has run once, `Session.resimulating` is set, so the
injectors do not count their presses down a second time: an injected `press` of three frames
is still three real ticks long. A controller feels a rumble once, for as long as it was asked for.

**Physics-free scenes only, in this phase.** Jolt and Box2D keep their state on their own
heaps, and a `Cloth` its side table; a scene carrying a `RigidBody`, `Collider`, `CharacterBody`,
`Joint`, `Vehicle`, `Buoyancy` or `Cloth` is refused with a sentence naming them and how many
Lockstep runs any scene.

Measured (debug build, the gate's two-player scene): a save is 3,548 bytes, taken in 0.2 ms
typically and 2 ms at worst; a restore is the same; the ten-minute rollback gate re-simulated
27,000 ticks in 66 s of wall time. The screens stack, the event trace and the perf timings are
not in a save (the trace's re-simulated frames are the truth), nor is the audio mixer.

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
├── state_sync_host.zig     the host: input frames by tick, snapshots by priority, baselines, spawns and despawns
├── state_sync_client.zig   a client: the jitter buffer, interpolation, extrapolation, prediction and correction
├── relevance.zig           which entities a client has at all: a radius from its player
└── lag_comp.zig            the players' pose history, and a query as a slot's client saw it
```

### `Replicated`

A component (category *Network*) that puts an entity into the shared state:

| field | default | what |
| --- | --- | --- |
| `fields` | `""` (= `Transform`) | what the host sends: components (`Transform`) or single fields (`Rope.length`), comma-separated. Naming a component also sends **whether the entity has it** |
| `velocity` | `true` | send the physics body's velocity: clients extrapolate with it and correct their player by it |
| `priority` | `1` | how much it matters next to the others when a snapshot is full |
| `precision` | `0.001` | the step a position is sent in, metres |
| `relevance` | `0` | how far from a client's player it is sent **at all**, metres; 0 is always (the score, a round timer) — "Relevance" below |

Nothing is written per component: `replication.zig` builds a **layout** — one slot per
field, lane or row field — from the registry's own `FieldDescriptor`s, and the descriptor
decides the codec:

| field | how it travels |
| --- | --- |
| `vec2`/`vec3` (a position, a scale) | whole steps of `precision` (1 mm), as the difference from the baseline |
| the velocity | whole steps of `precision × 10` (1 cm/s) |
| a quaternion (`vec4` with `quaternion`) | smallest three: 2 + 3 × 10 bits, under 0.2° |
| a `float` with finite `min`/`max` | 16 bits over the range (24 up to a range of a million) |
| any other float | its own 32 or 64 bits |
| `int`, `enum`, `entity` | a varint (the difference, for an int) |
| `bool`, a component's presence | nothing but the "changed" bit |
| `string` | its bytes, when it changed |
| a row table (`Variables`) | its count and every field of every row, as above |

An entity's state in its slots is a **record** of integers — what both ends compare bit for
bit. A snapshot entry is the record as its difference from a **baseline**: one bit per slot
(changed or not), then each changed slot's value. The baseline is the newest record that
client **acknowledged** (the host keeps every snapshot until then; a client acknowledges a
snapshot only when it read all of it), or the layout's default record for a first send.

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
  fit waits, and its accumulator grows.
- A `Replicated` entity that appears is **spawned** on every client (reliably: its name, its
  parent and every component as JSON), one that goes is **despawned**; a client hears of a
  new entity in snapshots only after it said it has it.

### A client

- **The others, in the past.** Each entity's records wait in a jitter buffer (32 an
  entity); the render clock runs `interpolation_ms` (100) behind the newest snapshot and
  draws each entity blended between the two records around it (positions lerped, rotations
  nlerped, the rest stepped). With nothing newer it is carried forward at its velocity for at
  most `extrapolation_ms` (250); when fresher data then puts it somewhere else, the jump is
  not drawn but faded out over a few frames (a visual offset, 15 % of it a frame:
  `snap_max_cm` is the largest), and what IS drawn is held to its velocity: a step it does
  not explain is a **pop** (`pop_max_cm`).
- **The authority rule** (`state_sync.stripForClient`). On a client, everything that is not
  its own player keeps only what draws it and what it collides with: scripts are switched
  off, the behaviour components and the physics drivers (`ActiveRagdoll`, `Grab`, `Vehicle`,
  `Buoyancy`, `CharacterBody`) removed, a replicated dynamic body becomes a **kinematic
  trigger** (`state_sync.proxyBody`; `predictedBody` turns it back) — moved where the snapshots say and pushing nothing, because being shoved by where
  a crate WAS half a second ago is a worse error than the host's shove arriving as a
  correction — and a `Breakable` breaks only when the host's does: the client shatters its
  copy when the host's loses its body (the pieces are the client's own).
- **The own player, predicted.** The entities under the `PlayerSlot` a client plays run on
  its own frames at once. After each tick the client writes down its player's centre of mass
  and velocity; a snapshot of the host's tick `t` says where the host had it after the same
  input, and the difference is the **correction**: measured (`corrections`, max and mean in
  cm), then paid in over the next ticks — `correction_rate` (0.2) of what is owed a tick, at
  most `correction_step_max` (5 cm) — by **moving** every body of the player by the same step
  (`PhysicsWorld.shiftBody`, a rigid move that keeps the pose and the velocity) and adding the
  same share of the velocity owed. The ticks written down since are shifted too, so the next
  snapshot measures only what is new. ⚠ Never pay a position correction as a velocity: on a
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

### Relevance

The priority accumulator decides how soon a client hears of an entity; **relevance**
(`relevance.zig`) decides whether it has it at all. `Replicated.relevance` is a
radius in metres from the client's player — the mass-weighted centre of the replicated
entities in its `PlayerSlot` — and 0, the default, is **always**: the score, the round timer,
anything the whole match must know is never left out. Per kind of thing, the radius lives in
the prefab.

- **A tree decides as one**: the topmost `Replicated` ancestor's radius and position count
  for every replicated entity under it, so a player's or a cart's parts leave and come back
  together. A client's own player is always relevant to it; a client with no player yet has
  everything.
- **Leaving has a margin**: an entity relevant to a client stays until it is 1.2 × its radius
  away, so one standing on the edge does not leave and come back every snapshot.
- **Leaving is a despawn** for that client only (reliable, deepest first, with a reason byte:
  the entity is still in the match). The client destroys its copy and whatever under it is
  not replicated; the host forgets the client's baselines for it.
- **Coming back is a spawn**: the entity's components whole, then its state in full against
  the default record — nearest first, at most `snapshot_budget` bytes of spawns a snapshot,
  parents before children. A scene entity takes its old id again on the client.
- **Counted**: `relevant` (the replicated entities a client has; the host's mean over its
  clients) and `relevant_max` in `net_status` and the harness report, which also counts
  `relevance_leaves` and `relevance_enters` on both ends.

⚠ A non-replicated child of a relevance-limited entity (a lamp on a cart, a model under a
body) is destroyed with it on the client and **not** brought back: the spawn carries
replicated entities only. Put the look on the replicated entity, or give the child its own
`Replicated`.

### Lag compensation

A client draws the others in the past — a round trip, its input buffer and
`interpolation_ms` behind its own tick, about 480 ms at 150 ms each way — so a shot it aimed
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
It runs at `@min(16, session.max_peers)` players. Measured, one minute at sixteen (43.6 s of
wall time in a debug build):

```
net simulate: state_sync, 5 peers, 3600 ticks (60.0 s simulated) in 43633 ms: in sync
  host replay: a fresh Session given the host's frames agreed at all 3600 ticks
  host relevance: a client has 6 replicated entities on average (at most 7); 146 left a client's relevance, 40 came back
  client slot 2: 2494 bytes/s from the host, 1715 snapshots (1715 checked, 0 differed), corrections 1692 (max 0.99 cm, mean 0.06 cm)
  client slot 5: 2457 bytes/s from the host, 1697 snapshots (1697 checked, 0 differed), corrections 1677 (max 0.13 cm, mean 0.05 cm)
gate 28: 16 players; a client receives at most 2494 bytes/s with relevance, 2357 on average
gate 28: without relevance a client receives at most 6158 bytes/s, 6142 on average (161 % more)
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
carry (the `warnings` count), a scene with physics, or something reading the clock. `net_simulate`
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

## Playing over the network: the doors

| Door | What |
| --- | --- |
| `zigame net host <dir> [--port N] [--ws-port N] [--model lockstep\|rollback\|state_sync] [--players N] [--delay N] [--headless] [--seconds N]` | host a match on this machine: binds UDP `--port` (4242; 0 for any free one), prints what the others type to join (this machine's own address and the port) and, with `--ws-port`, takes WebSocket joiners there too (a browser page; [below](#the-browser-transport)), the window (or `--headless`) waits until `--players` (2) have joined, then the game runs. The person's command: it opens a socket (docs/PRIVACY.md) |
| `zigame net join <dir> <host:port\|ws://host:port> [--model M] [--delay N] [--headless] [--bot [--seed N]] [--seconds N]` | join one, by the host's address and its port (one without a port is refused) — the same project; it plays the host's model, which the welcome names (`--model` names one, and a host on another refuses the join, ["Sessions"](#sessions)); in lockstep the host's `--delay` is the match's (a joiner's is not used); `--bot` presses a seeded random walk instead of the keys ("A dedicated server") |
| `zigame serve <dir> [--port N] [--bind ADDR] [--max-players N] [--seconds N]` | a dedicated server: state sync with no player of its own, headless, up to 16 joiners who come and go ("A dedicated server", below). The person's command: it opens a socket |
| `net_status` (tool), `/net_status` | the live match: role, model (empty on a joiner until the host's welcome names it), address (and `ws_address`, the `ws://` address a page joins, on a host with `--ws-port`; empty otherwise), players with their round trips and `transport` (`udp`, `ws`, or `sim` in the harness), the tick, the delay, rollbacks / re-simulated ticks or stalls, bytes each way, a desync tick, and the last thing that happened; in state sync a client's corrections (max, mean cm) and interpolation delay and the snapshots sent or received; `NotSupported` with none |
| the **network pill** in the preview's status strip (tag `net-pill`) | `net: 2/2 · 306 ms · 12 rb` while a match is live on the editor's session (`waiting 1/2` before it starts, red once a peer left); a state-sync client shows its largest correction (`· 2.1 cm`), the host its clients' late inputs (`· 0 late`) |
| `net_simulate` (tool), `zigame net simulate`, `/net_simulate` | the harness above; `--model state_sync [--players N] [--host-idle]` adds per client the bytes a second from the host, corrections, the interpolation delay, frames carried forward, the largest pop, the props it predicted, and the two replay checks |

A live match is `net/live.zig` on the Session (`Session.net_live`, `netHost` / `netJoin` /
`netLeave`): while one is on, `Session.advance` runs the frames through it — the match's
ticks at the peers' pace, never this clock's alone — and both standalone loops defer to it.
The log gets a line every five seconds of ticks (`net: tick 300 digest … (N rollbacks, N
stalls, rtt N ms, N bytes/s sent)`), logged right after the step that reaches the multiple of
300 — never after a frame that ran past it — so two terminals side by side show the same digest
at the same tick. A
peer leaving, a lost host or a refused join ends the ticking and says why; the window stays.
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
    `root_motion` of either is suppressed on `.proxy` entities.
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
    host, clients, and late joiners. It edits the world with the lowest entity id (the same one on
    every side) and attaches again when that world is rebuilt (a new spec makes a new instance).
    Under lockstep and rollback nothing is attached: every side's script makes the edit on its
    own tick.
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
row is `load_scene` or `set_field` puts the match out of sync.

## Procedural worlds over the network

A `Planet`'s world is its seed plus an ordered edit log (docs/PROCGEN.md), so it rides the
same models: in lockstep and rollback a script's `zigame.planet.dig` happens on every peer on
the same tick from the same inputs, and a rollback save records every world's edit-log length
and a restore forgets the edits since (`procgen_ops.editMarks` / `rewindEdits`), so a dig on a
mispredicted frame is taken back with it — Seedworld holds in sync under `net_simulate` at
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
Rollback refuses it (its walls are colliders); a crowd's rows are in no rollback save yet.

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
    they hear of any spawn.
  - A leaver's entities go at once.
  - A game that makes its own player entities keeps them: a slot already holding one is not
    filled.
- **Late joiners**, which here means every joiner.
  - The host sends a newcomer a despawn for each scene entity destroyed since the start
    (`Host.initial_gone`, sent before any spawn), so an id the world handed out again arrives
    as the new entity.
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
- Jolt's and Box2D's state in a rollback save (`physics/state.zig` saves and restores it
  ; the rollback save does not use it yet, so rollback still refuses a
  physics scene — state sync is the physics model);
- the channel header is 24 bytes (and each message's 4) on every packet: half of rollback's
  3.6 KB/s a peer is headers, sixty packets a second a link — a shorter header once a link is
  established is the next saving, for both models;
- prediction of other players: a state-sync client draws them in the past, so a bump
  between two players arrives as a correction (server-authoritative prediction of the
  whole world, Track A's fourth model, is later); `Replicated` fields in the property grid
  beyond the component's own five; the `net_status` numbers as a graph in the editor;
- a smooth start on a dedicated server: a joiner's own body is the server's copy as it was
  when its spawn left, so the joiner's first correction is how far the body went on the
  server meanwhile (the client's lead and the spawn's trip: tens of cm for a body that
  walked), smoothed in like any other, and one mostly up or down on a body that lands
  meanwhile can keep it bobbing a few cm for a second and more;
- relevance by line of sight, by rooms or by team (it is a radius today), and a
  project-wide default radius (it is set per entity or prefab); non-replicated children of a
  relevance-limited entity coming back with it;
- lag compensation for shapes other than boxes, spheres and capsules, for `sphere_cast`,
  `overlap_box` and `raycast_all`, and for things that are not players (a thrown crate is
  tested where the host has it).
