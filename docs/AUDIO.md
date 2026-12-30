# zigame — Audio

The sound layer. Add an `AudioSource` to an
entity, point it at a WAV or OGG under `assets/`, and it plays. Add an
`AudioListener` to the camera and turn a source `spatial` on, and it is heard from
where the listener stands.

One engine, compiled into every binary:

| | Library | State |
| --- | --- | --- |
| **mixing, resampling, 3D, devices** | **miniaudio 0.11.25**, vendored (`vendor/miniaudio`) | what the engine runs |
| **OGG decoding** | **stb_vorbis v1.22**, compiled into the same TU | on |

miniaudio is plain C compiled from source for whatever target Zig is building, exactly
like Lua and Jolt, so it needs no prebuilt library and the fast `zig build test` covers
audio — on a machine with no sound card.

- `src/audio/engine.zig` — `AudioEngine`, the only file that knows miniaudio exists.
- `src/audio/wav.zig` — a 16-bit PCM WAVE *writer* (the tests generate their own
  clip, and `blip` wrote the sandbox template's `assets/coin.wav`: 0.2 s at
  48 kHz mono, 19,244 bytes).
- `src/components/audio_source.zig`, `src/components/audio_listener.zig` — the two components.
- `src/audio/nodes.zig` — zigame's own miniaudio nodes: the meters, the room's reverb,
  the occlusion low-pass.
- `src/sound_design/` — the engine's own synthesiser: sound effects from presets, music
  loops from a mood, their recipes ([Making sounds and music](#making-sounds-and-music)).
- `vendor/miniaudio/README.md` — what is vendored, its hashes, the one define rule, and the one
  patch: a resource-manager job counted done before it wakes the thread that may free its
  object (a failed streamed load hung the frame forever under load, 2026-11-13).

## Units and conventions

Metres and seconds, **Y up, −Z forward** — the same axes as `Transform`, the renderer
and physics, and also miniaudio's spatializer convention, so nothing is flipped
anywhere.

**Volumes are linear gain**, not decibels: `0` is silence, `1` is the file as recorded,
`2` is twice the amplitude. **Pitch is a ratio**: `2` is an octave up and twice as
fast (miniaudio resamples; it is not a time stretch).

Gain multiplies down the chain: `AudioSource.volume` × its **bus** volume ×
`AudioListener.master_volume`. Mute a bus and every source on it goes silent; set the
master to 0 and everything does.

## Components

### `AudioSource`

A sound this entity plays. Needs a `Transform` on the same entity only when `spatial`
is on.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `clip` | string ≤ 127 | `""` | Project-relative file, e.g. `assets/coin.wav`. Empty plays nothing (not an error). |
| `bus` | string ≤ 15 | `sfx` | Which mix group, **by name** — see [Buses](#buses). |
| `load` | `decode` `stream` | `decode` | `decode` holds the clip in memory; `stream` decodes while playing. |
| `volume` | float 0..4 | `1` | Linear gain. |
| `pitch` | float 0.05..8 | `1` | Speed and pitch together. |
| `pan` | float −1..1 | `0` | Left/right for a non-spatial sound. **Ignored while `spatial` is on.** |
| `looping` | bool | `false` | Restart at the end instead of stopping. |
| `play_on_start` | bool | `true` | Start when the source appears — and the play switch, see below. |
| `spatial` | bool | `false` | Position the sound at the entity's `Transform`. |
| `attenuation` | `none` `inverse` `linear` `exponential` | `inverse` | Falloff curve, `spatial` only. |
| `min_distance` | float | `1` | Metres: full volume closer than this. |
| `max_distance` | float | `100` | Metres: where the curve bottoms out. |
| `rolloff` | float 0..20 | `1` | How sharply volume drops between the two. |
| `doppler_factor` | float 0..10 | `0` | Pitch shift from motion; see [Doppler](#doppler). Off by default because most games do not want it. |

`decode` versus `stream` is the only performance decision here. Decoded clips are
**shared**: ten entities on the same `assets/coin.wav` decode it once (miniaudio's
resource manager reference-counts by path). Use `stream` for music and long ambience,
where holding the whole track in RAM is the wrong trade.

### `AudioListener`

The ears. **The first entity with an `active` listener wins**; its `Transform` gives
the position and the facing every spatial source is mixed against.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `active` | bool | `true` | Whether the world is heard from here. |
| `master_volume` | float 0..2 | `1` | Gain over every bus: the master slider. |

With **no** active listener, spatial sources are still audible — from the origin,
facing −Z — and one warning says so. Silence would be the more confusing failure.

While a time line films (docs/STORY.md), the ears are its camera's, with the
listener's own volume: a shot far from the player hears what it shows.

### Starting and stopping

`play_on_start` doubles as the **play switch**, which is what makes a sound scriptable
without a second field that means almost the same thing:

- `false` → `true` seeks to the beginning and starts. A stopped or never-started
  source replays.
- `true` → `false` stops it.
- Changing `clip`, `bus` or `load` rebuilds the sound from scratch; everything else
  (volume, pitch, pan, looping, the whole spatial block) is applied in place on the
  next tick, so it can be swept mid-play.

```lua
-- a script re-triggering the source on its own entity
self:set("AudioSource", { play_on_start = false })
self:set("AudioSource", { play_on_start = true })
```

For a sound with no entity behind it — a coin pickup, a UI click — use
`zigame.audio.play` instead; it needs no component at all.

## Buses

Five buses exist in every project, because every game has them and a scene that
names one should never fail to load:

| bus | what goes through it |
| --- | --- |
| `master` | not a group of its own: a **multiplier** on all the others, so one slider turns everything down |
| `sfx` | one-off world sounds — footsteps, hits, pickups (the default) |
| `music` | the background track (`Music`'s default) |
| `ui` | interface feedback |
| `voice` | dialogue |

A project may add up to four more and set the volume any of them **starts** at:

```json
"audio": { "buses": { "music": 0.6, "ambience": 0.8 } }
```

`AudioSource.bus` and `Music.bus` are names, so adding a bus is a line in
`project.json` and nothing else. A name no project declares plays on `sfx` with
one warning, and `zigame check` says so.

The manifest sets where a slider **starts**; where it stays is the player's, at
runtime:

| Door | |
| --- | --- |
| `set_bus_volume {bus, volume}` | op + MCP tool: the mixer slider |
| `get_buses` | op + MCP tool: every strip with its volume, `master` first — what a settings sheet lists |
| `zigame.audio.set_bus_volume(bus, volume)` | the same, from a script |

`master` multiplies every strip rather than being one, so it never fights
`AudioListener.master_volume` (which is the engine's own output level).

### Saved starting volumes — Settings → Audio

**Starting volumes** on the **Audio** page edits the project's bus names and starting gains. The five
built-ins stay present; **Add bus** adds a custom row, and custom rows can be
renamed or removed. There are eight ordinary buses plus the separate `master`
multiplier. Names must be unique, valid UTF-8, 1–15 bytes with no NUL or outer
whitespace. Gains must be finite and nonnegative, and multiplying by master must
remain finite. Values above 2 remain intact in the editable gain field.

Click **Apply** while stopped to save `project.json` and replace
the preview mixer. The operation prepares the mixer before the manifest's atomic
replacement; invalid values or a failed write leave both unchanged. Applying
while playing or paused is refused. Apply records a direct edit and ends any
audio preview still playing on the old mixer. Removing or renaming a bus does
not retag scene references; update sources that used it and run `check`.

`zigame audio <dir> ls|set <json-object>` and the agent's `get_audio_settings` /
`set_audio_settings` use the same saved settings. The write tool takes a `settings`
object, for example `{"settings":{"buses":{"music":0.6,"ambience":0.8}}}`.
Bus maps merge: omitted values stay, a `null` value removes a custom bus or
restores a built-in's gain to 1. `{"buses":null}` resets all declarations and gains.
Unrelated existing manifest/audio fields survive. Opening a project validates
saved audio settings. A hand edit of the file counts at once, or at Stop while the game plays
(docs/PROJECT_FORMAT.md → "Hot reload").

### The player's volumes — a `Setting` on the options screen

A game's options screen gives the PLAYER a volume per bus: a `Setting` with
`setting: volume.music` (docs/UI.md -> "Options"). It is a share of the mix the
project makes — 100% is `project.json`'s starting gain, 0% silent — so the mixer
plays `starting gain × share` (`set_bus_volume` under the hood), the choice is
written to the player's `progress.json` beside the saves, and every launch applies
it (`Session.startGame`). Unlike the preview mix below it outlives the session;
unlike the starting volumes it is the player's, never the project's.

### The preview mix, as sliders — Settings → Audio

The **Audio** page of Settings starts with a **Preview mix**:
one slider per bus `get_buses` reports, `master` first, with the gain beside it.
 The slider runs `0 … 2`, so 1 — the file as recorded — is
the middle; above that is gain. A move calls `set_bus_volume` and then **re-reads the mixer**
rather than believing the slider, because only the engine knows what it clamped.

⚠ It is the **session's** mix, not the file's. `set_bus_volume` lasts as long as the session
and `project.json` says where a bus starts, so moving a slider is a note in the status strip
and not a checkpoint — nothing in the scene changed. A project that wants a different
starting mix uses the **Audio** tab's saved settings.

### The strip says what is playing

The mixer is the one part of a running game with nothing on screen: a `Music` that never
started, a bus turned to zero and a clip that failed to load all look exactly alike. So while
anything is playing, the editor's status strip carries a pill with the loudest track's file
name — `AudioEngine.musicPlaying` for the name, `oneShotCount`/`soundCount` for a one-shot
that has no name worth showing (`preview_pane.nowPlaying`). It appears when the mix starts
and goes away when it stops, which is the whole of "is the music on".

### Meters

Every strip has a meter, and so does the whole mix: **root-mean-square and peak over
the last 50 ms**, linear (1 is full scale), over every channel. They answer "is this
actually coming out" with a number, for the person (the `/settings` sheet's bars), for
the agent (`get_buses`) and for a test.

| Door | |
| --- | --- |
| `get_buses` | op + MCP tool: every strip's `volume` **and** its `rms` / `peak`; `master` is the whole mix |
| `/settings` → Audio → Preview mix | a −60…0 dB bar at the end of each slider, live while the sheet is open |
| `AudioEngine.busLevel(name)` / `masterLevel()` | the engine's own (`master` by name too), any thread |

How: miniaudio's node graph is `group[i] → meter[i] → (room reverb unless music/ui)
→ master meter → output` (`src/audio/nodes.zig`). A meter is a node of zigame's own
that copies its input to its output **bit for bit** — every sample-exact test above
still passes through it — and sums squares and the peak on the side; at the end of
each 2400-frame window (48 kHz) it publishes both through atomics, so the audio thread
writes and any thread reads with no lock. It is called on silence too
(`MA_NODE_FLAG_CONTINUOUS_PROCESSING`), so a meter falls to zero when its sound ends
instead of freezing. The `master` meter is the sum of the strips **before**
`AudioListener.master_volume` (the engine's output level).

A `no_device` engine only advances when something pulls it, so in a headless session
the meters are where the last `readFrames` left them; in the editor and a game window
the device's thread keeps them moving. `src/audio/meter_tests.zig` measures the same
frames the meter saw and requires the two numbers to agree (RMS to 1e-4, peak to
1e-6); a strip at a quarter reads a quarter; two strips at ½ and ¼ read 2 : 1 and the
master reads their sum; a meter is exactly 0 once the clip has ended.
`src/mcp/audio_tools_tests.zig` checks the tool on a real session.

## Reverb zones

A `ReverbZone` is a room. Put it on an entity with a `Transform`: the room is the
axis-aligned box `size` half-extents around the entity plus `offset`. While the active
`AudioListener` stands inside it, **every world sound** — every bus but `music` and `ui`,
so `sfx`, `voice` and any the project adds — rings with the room's reverb.

| Field | Default | Meaning |
| --- | --- | --- |
| `size` | `[5, 3, 5]` m | half-extents of the room |
| `offset` | `[0, 0, 0]` m | its centre relative to the entity |
| `fade` | `1` m | how far inside the faces the room fades in (0: a hard edge) |
| `wet` | `0.35` | how much of the reverb is heard, 0…1 |
| `room_size` | `0.6` | how long it rings: 0 a cupboard, 1 a cathedral |
| `damping` | `0.5` | how quickly the ringing loses its highs: 0 bright stone, 1 a furnished room |
| `enabled` | `true` | off leaves the room dry |

**Which room.** Each `update` measures how far inside every enabled zone the listener
is: 0 on a face, rising to 1 `fade` metres in (`reverb_zone.weightAt`). The deepest
wins (the first in entity order on a tie) and its `wet` is scaled by that weight, so
walking through a doorway is a glide rather than a click. In no zone the room is dry.
With no listener the listener is the origin, as for spatial sounds.

**The reverb** is one node of zigame's own in the graph (`src/audio/nodes.zig` →
`Reverb`): Freeverb — eight lowpass-feedback combs and four allpasses per channel,
Jezar's public-domain tunings scaled to the mixer's rate — fed by every world bus's
meter and feeding the master meter. The dry sound always passes at full level and the
room is ADDED to it (`wet` × Freeverb's own wet scale of 3). The game thread only
writes the targets through atomics; the wet level glides to its target across one
processed block, the room size and damping change at once. **At wet 0 it is a
bit-exact copy** of its input, and on the way there it forgets its tail once, so the
next room starts quiet — which is what keeps every sample-exact test above exact and
a scene with no zone sounding exactly as before.

**Cost**: 120 KB of delay lines per engine at 48 kHz; while wet, 24 one-multiply
filter steps per stereo frame. Measured over 10 s of mix pulled headless: the whole
mixer took 15–19 ms dry and 26 ms with a room (ReleaseFast), 48–54 ms and 133–140 ms
(Debug) — about a millisecond of a core per second of sound, optimised.

**Tests**: `src/audio/reverb_tests.zig` plays a 50 ms click and measures 60–460 ms
after it: with no zone exactly 0 (not one sample left), in a hall RMS 0.091 while the
click itself is as loud as it was dry (0.164 vs 0.159); a listener outside the zone,
and a click on `music` or `ui` inside it, leave exact silence; a `room_size` of 0.95
rings 2.6 times what 0.1 does (0.116 vs 0.044); 1 m inside a face with a 2 m fade is
exactly half the zone's wet; the same click rings the same samples twice.

**Seeing a room**: the debug draw's **audio** layer
draws each zone's box dashed and, `fade` metres inside it, the solid box where the room
is heard in full.

## Occlusion

An `AudioOcclusion` on an entity with an `AudioSource` (and a `Transform`) makes it
heard through walls: every frame a ray goes from the listener to the source through
the physics world, and while something solid is in the way the sound is **quieter
and muffled**.

| Field | Default | Meaning |
| --- | --- | --- |
| `volume` | `0.4` | gain while fully blocked, 0…1 (1: walls only muffle) |
| `cutoff` | `1200` Hz | low-pass while fully blocked (20000: walls only quieten) |
| `smoothing` | `0.1` s | time to move between open and blocked, so a closing door fades |
| `enabled` | `true` | off: heard as if nothing were ever in the way |

**What blocks.** Anything with a body, except: sensors (triggers and character
probes — they touch, they are not walls), any character (in 2D a character is a
kinematic capsule rather than a probe, and is left out so the same scene blocks the
same sounds in both engines), the source's own body and the listener's own body (a
camera inside the player's capsule hears fine). A hit within 5 cm of the
source does not count. Both engines answer the same question
(`PhysicsWorld.lineBlocked`; 2D looks in the XY plane). **It needs a running
simulation**: while stopped there are no bodies, so nothing blocks.

**How it sounds.** The amount (0 open … 1 blocked) moves towards the ray's answer by
`dt / smoothing` a frame. The gain is linear from 1 to `volume`; the cutoff is
geometric from 20 kHz to `cutoff` (half blocked at 1.2 kHz is 4.9 kHz: an octave is
an octave). The low-pass is a node of zigame's own between the sound and its bus
(`nodes.Lowpass`: two cascaded one-poles, 12 dB an octave), so an occluded source
costs one small node; **wide open it is a bit-exact copy** — an `AudioOcclusion`
with nothing in the way sounds sample for sample like no component at all.

**Audio stays one-way.** The mixer asks physics through a hook the Session hands it
every frame (`AudioEngine.occluder`, `Session.audioOccluder`), so `src/audio/` never
imports the simulation, and the amount lives in the mixer, never in the world — a
digest cannot see it. `AudioEngine.occlusionOf(entity)` reads it (tests, debugging).

**Budget**: at most 64 rays an update (`max_occlusion_rays`). Past that the occluded
sources take turns — each frame the next 64 are tested and the rest keep their last
answer — so a thousand occluded sources cost 64 raycasts a frame, not a thousand.

**Tests**: `src/audio/occlusion_tests.zig` (a stand-in for physics): open is bit for
bit the same as no component; blocked, a 200 Hz tone drops to 0.392 of open (the gain
0.4 times the filter's 0.97) and a 4 kHz tone to 0.034 (the filter's 1/(1+(f/fc)²));
the amount moves 1/6, 1/2, 1 over one, three and six frames at a 0.1 s smoothing and
back down at the same pace; the ray is asked listener → source naming both; with no
physics nothing blocks; 80 occluded sources cost 64 rays a frame. And through a real
Session (`src/ops/audiophys_tests.zig`), in **both** engines: a static box between the
ears and a looping tone gives occlusion exactly 1 and the mix at 0.36–0.41 of the same
scene without the wall; a trigger in the way, the listener's own `CharacterBody`,
another character standing between (both engines) and a stopped scene never block.

## Under water

With the listener under the surface of a `Water` with `clarity` (docs/RENDERING.md → "Under water"), all that
sounds in the world is dull: a low-pass at 600 Hz between the room and the master meter, there in an eighth
of a second (`src/audio/under_water.zig`). `music` and `ui` stay as they are, as they do in a reverb zone. The
surface is where the large waves are at that moment, and a listener deeper than the water's `depth` is in the
dry. In the dry the node is a bit-exact copy. **Tests**: `src/audio/under_water_tests.zig`.

## Wading

Whoever wades in a `Water` with `clarity` and `ripples` (docs/RENDERING.md → "Wading") is heard, with no file and
no `AudioSource`: a soft swash as a leg pushes the water its hardest, at most four a second for each body, and a
splash as something falls in. A thicker leg sounds lower. `src/water/sound.zig` makes the two sounds once for each
mixer, they are on `sfx`, and are silent from 35 m. For the ear only: they are in no digest, and a tick that runs
again plays none. `ripples: 0` turns them off with the rings. **Tests**: `src/ops/water_ops_tests.zig`,
`src/water/system_tests.zig`.

## The weather

A scene with a `Weather` that plays is heard, with no file and no `AudioSource`: `sound_design/weather_sound.zig`
makes the samples as the mixer asks for them. `sound: false` on the `Weather` turns it off. It is on the bus
named `ambient` where the project declares one (`"audio": {"buses": {"ambient": 0.8}}`), else on `sfx`.

- **Rain** is a hiss with single drops in it, more of them the harder it rains. Snow has no sound.
- **Wind** is a noise about a note that rises as it blows harder, from the wind where the `AudioListener` is: a
  gust is heard as it passes. In a calm there is next to none.
- **Sand** is a hiss higher than the rain's, and louder in more wind. Neither falls over the clouds, and
  from 16 km up nothing blows.
- **Thunder** follows each strike (docs/RENDERING.md → "Lightning") by its distance over 343 metres a second,
  measured to the `AudioListener` and counted in the game's own time. Close by it is a crack; from kilometres away
  the air has taken what is high and it rolls. It comes from the side it struck on, and no two are alike. After a
  load only what strikes from then on is heard.
- **Under a roof** all of it is duller and quieter, and the rain drums on it: five looks up at the sky, by the
  same physics that answers "Occlusion".

`audio/weather_audio.zig` says when, `nodes.Weather` brings it into the mix. A scene without a `Weather` has no
such node. For weather of your own recordings turn `sound` off and play them on an `AudioSource`.

## Music

One component, usually on the scene's `Game` entity:

```json
"Music": { "track": "assets/music/theme.ogg", "volume": 0.8,
           "fade_in": 2, "fade_out": 1, "looping": true, "bus": "music" }
```

It fades in when the scene plays. Change `track` while it is playing and the two
**crossfade** — the old one is still audible while the new one comes up. Set
`playing` to `false` and it fades out instead of stopping mid-bar. With `looping` off it is heard
once and stays over until `playing` has been off and is on again, or `track` changes. (In a game
begun with zigame 1.0 it repeats all the same, until its `sounds_end_once` behaviour is on:
docs/PROJECT_FORMAT.md → "Behaviour".)

Music is **not a sound in the world**: it plays flat into its bus, at its volume, wherever the
listener stands — never spatialised. (Until 2026-10-13 a track kept miniaudio's default and
played from the world's origin, so it faded and panned as the camera followed the player away: `audio_tests.zig` → "music is not a sound in the world".)

A track that starts — the first, and each one a crossfade brings in — is an `audio_play` row in
the event trace with `"music": true`, so a play test (or the agent) can tell the game has music
without hearing it (`script_sound_tests.zig`).

**The fade is arithmetic in the component, not state inside the mixer.** `gain`
(this track) and `previous_gain` (the one it is replacing) are runtime numbers
`components/music.zig` computes in the behaviour phase; `audio/engine.zig` reads
them each frame and sets two `ma_sound` volumes. That is why a crossfade can be
tested headless with no audio device at all, why it is in the behaviour phase's
determinism guarantee like everything else, and why the editor's status strip can
show "music: theme.ogg at 60 %" without asking miniaudio anything
(`AudioEngine.musicPlaying()`).

Music always **streams**: a track is minutes long and holding one in RAM is the
wrong trade.

## Doppler

`AudioSource.doppler_factor` is the amount of pitch shift relative motion causes:
`0` is off (the default), `1` is the real-world amount. It needs a velocity, and
the engine works one out itself — the difference between where a source was last
frame and where it is now, and the same for the listener. That is true of a
physics body, a `Mover`, an animation and a script writing a `Transform` alike,
so nothing has to report anything.

## Where audio runs in a frame

`ops.Session.tickSystems`, **last**:

1. `physics.sync` → 2. `physics.step` → 3. `physics.writeBack` → 4. collision events
   → 5. scripts `on_update` → 6. `Spinner` →
7. **`audio.update(world, dt)`**.

Last on purpose, for two reasons: every `Transform` in the frame is final by then, so a
spatial sound is positioned where its entity actually ended up rather than where it
started; and a sound a script asked for in step 5 is in **this** frame's mix, not the
next one's.

`update` points the listener, creates a `ma_sound` for every entity that gained an
`AudioSource`, pushes only the fields that changed since the last frame, drops the
sounds whose entity or component is gone, and reaps finished one-shots. A sound or a music
player whose id was destroyed and handed out again since the last `update` (`World.bornAfter`)
is dropped first: the new entity on that id starts its own sound, never the old one's.

**Unlike physics and scripts, audio is also synced while stopped or paused.** Setting a
clip in the inspector or through an MCP `set_component` should be audible without
pressing Play, and clearing it should stop the sound.

**Lifecycle.** The engine is created in `Session.open` and lives as long as the session.
**Stop** and **every scene load** call `stopAll`: every sound is destroyed, and the next
tick rebuilds from whatever the world holds then — the same contract as the physics
reset. A looping ambience must not outlive the Stop button.

**A rollback match** runs some ticks twice and the mixer is not in its save, so the mixer keeps what
the last 16 ticks did to it:

- **What they started** (`audio/rerun.zig`). A tick that runs again and asks for the same clip is
  given the sound that is already playing, with the handle it would have had; one it asks for that
  was not there before starts now, and a sound that no longer happened is stopped.
- **What they ended** (`audio/kept.zig`): a sound that `zigame.audio.stop` or `stop_all` stopped or a
  65th pushed out, an `AudioSource` or a `Music` that went, took another clip or was switched off.
  It is silent at once and goes on unheard until its tick can't be taken back any more. A match that
  goes back before that has it again where it would be by then, with the same handle. At most 128 are
  kept, and none of them counts as one of the 64 that `zigame.audio.play` may have at once.
- **What they set**: `set_volume`, `set_pitch`, `set_position`, `set_paused`, `set_bus_volume` and
  `set_bus_paused`. Every tick notes how it found them. A volume that a player chose on a screen of
  the game is theirs, and stands. `set_paused(handle, false)` leaves a sound that is over as it is,
  also in a game whose `sounds_end_once` is off.
- **Music that is over** (`looping` off): a `playing` that a wrong guess turned off, or off and on,
  does not play it again, and one that was turned off and on in a tick known late does, late.

The mixer is told after the last tick that runs again, so a sound that rightly stopped is not heard
in between. The sounds of a bus that was paused on a wrong guess go on from where the pause caught
them, up to eight ticks late. The words of the sounds ("Subtitles" below) go back with the world, and
the ticks that run again say them again. Outside a rollback match nothing is kept.

If miniaudio cannot start, the session still opens, edits and renders: one warning is
logged and `AudioSource` components are silent.

## Devices

**A game you play makes sound; nothing else does.** Three things a person needs to know:

- **Games play sound.** `zigame run` in a window, every packaged game (the same host) and
  the editor open the platform's sound device by default — and so does `zigame sound`,
  whose only job is to be heard.
- **`ZIGAME_AUDIO=none` mutes a run** (`off` means the same), whatever the host.
- **Tests never make noise.** A test build never opens the platform's device, whatever
  it is told; everything headless opens none either.

`AudioEngine.Options.mode` says where the mix goes:

| Mode | What it does |
| --- | --- |
| `no_device` | Opens nothing. The mix only advances when the host pulls it with `readFrames`. What every headless host and every test runs. |
| `null_backend` | A real `ma_device` on miniaudio's `null` backend: an audio thread runs and consumes the mix in real time, no hardware. |
| `device` | The platform's device: WASAPI (Windows), CoreAudio (macOS), ALSA or PulseAudio (Linux). |

**The host owns the choice** (`src/audio/host_mode.zig`, a pure table with its tests in
`host_mode_tests.zig`). A host says what kind of host it is — `Session.openWith(allocator,
io, dir, .{ .audio_host = .window })` — and the chooser answers; plain `Session.open` is
a headless host, so every other caller (the browser module, tools, tests) is unchanged:

| Host | `ZIGAME_AUDIO` unset | `=device` | `=null` | `=none` / `=off` |
| --- | --- | --- | --- | --- |
| **window**: `zigame run` (no `--headless`/`--replay`), a packaged game, the editor, `zigame sound` | `device` | `device` | `null_backend` | `no_device` |
| **headless**: `run --headless`, `run --replay`, `test`, `bench`, `screenshot`, `mcp`, `check`, `replay`, … | `no_device` | `device` | `null_backend` | `no_device` |
| **any host in a test build** | `no_device` | `no_device` | `no_device` | `no_device` |

Where each host decides: `runtime/standalone.zig` → `sessionOptions` (a game window, and
`runLaunched` for a packaged game), `editor/project_runtime.zig` → `session_options`,
and `cli/args.zig` → `Invocation.audible` for `run` and `sound`. A value the variable does
not know (`ZIGAME_AUDIO=loud`) is ignored with one warning. A mode passed by name
(`.audio = .null_backend`, what the tests below use) skips the table, but a test build
still turns `.device` into `no_device`.

**A device that will not open is not a failed start.** miniaudio's device mode tries
every backend the platform has (WASAPI, DirectSound, WinMM on Windows; PulseAudio, ALSA,
JACK on Linux) and ends on its own `null` backend, so a machine with **no sound card**
does not fail — it "opens" `backend Null`, an audio thread with nowhere to send the mix
(measured in a Linux container, 2026-09-25). `host_mode.opened` counts that as a device
that did not open, and so does miniaudio refusing outright. Either way
`host_mode.startOrSilent` logs one warning —

```
warning(audio): audio: the sound device did not open (no sound device answered, only miniaudio's null backend); this session is silent
```

— and the session carries on with the silent `no_device` engine, so the game plays, the
mixer sheet still lists its buses, and every script's `zigame.audio.*` call still works
(into a mix nobody hears).

The log line on open names the mode and the backend, which is how a device run is
verified without ears:

```
info(audio): audio: device, 48000 Hz, 2 ch, backend WASAPI
```

A packaged game prints only warnings to its console (docs/PACKAGING.md), so its info line
is in the log ring, not on stderr; the fallback warning above does reach the console. (The
live check of a packaged game is therefore Windows' own: the game's process owns an active
audio session on the default endpoint.)

**Why a device can be the default at all: audio is one-way.** Nothing in
`audio/engine.zig` writes the world — no `getComponentMut`, no event, no playback state a
script can read — so what the audio thread does cannot change a digest.
`src/ops/audio_host_tests.zig` proves it rather than assuming it: the sandbox template,
its `AudioSource` switched on and a one-shot played, stepped 120 frames in two sessions —
one `no_device`, one `null_backend` whose thread drains the mix in real time (its
one-shot ends and is reaped; the other's never moves) — gives the same `state_digest` on
every frame. A replay recorded in a game window with sound therefore re-runs headless
without it, digest for digest.

### How a test hears

`readFrames(out)` pulls the next block of interleaved f32 frames out of a `no_device`
engine and returns how many frames it wrote. A test ticks, pulls, and measures:

```zig
engine.update(&world, 1.0 / 60.0);
const read = engine.readFrames(buffer);   // buffer is []f32, channels per frame
// …root-mean-square of one channel = "how loud"
```

That is how `src/audio/audio_tests.zig` proves a source with `play_on_start` is
audible, that `volume = 0` is *exactly* silent (the control that shows the first
measurement came from the mix and not the harness), that a spatial source at x = +3 is
louder in the right channel, and that Stop silences.

**Sample for sample.** A flat source at volume 1 on a 48 kHz engine reaches the mix
unchanged — mono is duplicated to both channels and every gain is a multiply by 1 — so
a clip whose frame `i` holds `1000 + i` can be READ back off the output: where the mix
is in the file, frame by frame. That is how the import-settings tests below prove a
loop point and a normalising gain exactly rather than by loudness. Two measured facts
of miniaudio 0.11.25 such a test has to know:

- the clip's first frame reaches the mix **two frames late**: the sound's resampler
  and its bus's each hold one frame, even at pitch 1 (miniaudio runs the resampler
  whenever pitching is enabled). Find the clip's start by its first value, never by a
  fixed index;
- the resampler's held frames are **dropped when the clip ends**: the last two
  frames of a clip that does not loop never reach the mix, and a bus keeps one frame
  of a sound after it is removed. A peak placed at the very end of a test clip is
  never heard.

### In a browser tab

The web game (docs/WEB.md → "Sound") is the one host that pulls a `no_device` mix for
real ears. miniaudio is built `MA_NO_DEVICE_IO` + `MA_NO_THREADING` there, so `no_device`
is the only mode; the page makes an `AudioContext`, and before the game starts
`web.Host` makes the mixer again at the context's `sampleRate` (8–192 kHz, else 48 kHz), so
miniaudio's per-clip resampler is the only one. After every animation frame the page
calls `readFrames` through `zigame_web_audio` for exactly the frames that keep 80 ms queued
in an AudioWorklet (`web/zigame-audio.js`), which plays silence rather than looping when it
runs dry. Because nothing in this file writes the world, pulling or not never moves a
digest — `web/game_host_tests.zig` holds 241 frames of the top-down template with a
looping tone equal both ways. `MA_NO_THREADING` also means no resource-manager job thread:
a streamed sound (every `Music` track) decodes each page after its first two in a job, so
`readFrames` runs the queued jobs itself before it mixes when `has_threading` is false —
without it a track fell silent after 2 s in the browser.

## Import settings: loop points and normalisation

A clip's `assets/<clip>.import.json` (docs/ASSETS.md → "Import settings") is read
when the clip is first loaded and remembered per clip:

```json
{ "loop_start": 1.5, "loop_end": 8.0, "normalize": true }
```

- **`loop_start` / `loop_end`** (seconds) matter only while the sound LOOPS. It
  plays from the top once — an intro — and then `loop_start` .. `loop_end`
  repeats, sample-exact: the frame after `loop_end − 1` is `loop_start`.
  `loop_end: 0` is the end of the file, and so is a `loop_end` past it; a
  `loop_start` at or past the end is ignored with one warning. A clip that does
  not loop plays straight through its loop points. Seconds become frames at the
  clip's OWN sample rate, so a 44.1 kHz file loops where its author meant it to on
  a 48 kHz mixer. Both `AudioSource.looping` and `Music.looping` honour them.
- **`normalize`** brings the clip's peak to full scale: the file is decoded once,
  at its own rate and channel count, `1 / peak` is kept, and every volume set on
  the sound — `AudioSource.volume`, a `Music` fade, a one-shot's — is multiplied
  by it. One gain for the whole clip, not a limiter: the loudest sample plays at
  exactly 1.0 and every other keeps its place relative to it. A clip whose peak is
  below one 16-bit step is silence and is left alone. The decode is paid once per
  clip per session (and again after an edit); for a minutes-long streamed track
  that is a noticeable one-time cost on its first play. The status strip keeps
  showing the COMPONENT's volume, not the gain.

⚠ **A streamed clip with loop points plays from its own `ma_decoder`**, not the
resource manager's stream. miniaudio 0.11.25's stream handles a loop point twice —
the page decoder loops inside the page it fills, and the outer read also stops at
`loop_end` and SEEKS the stream, which is an asynchronous job: the mix went silent at
the first `loop_end` and did not come back within the test's pull. A decoder seeks
synchronously on the mixing thread, so the loop is exact; the trade is that this one
track decodes on the mixing thread instead of the job thread. Streams without loop
points, and every decoded clip, are unchanged. The loop points and the looping flag
also go into the `ma_sound_config` at init rather than being set afterwards, because
a stream decodes its first pages at init.

**Editing a sidecar** reaches the mixer through `Session.onAssetChanged` →
`AudioEngine.invalidateAsset`: what was read from the clip is forgotten, and every
sound and music player on it is dropped and rebuilt on the next tick — from the top,
with the new settings. One-shots already playing finish as they were.

## Formats

| Format | Status |
| --- | --- |
| **WAV** | on — miniaudio's built-in decoder |
| **OGG Vorbis** | on — stb_vorbis, compiled into `ma_impl.c` |
| MP3 | **off** (`MA_NO_MP3`) |
| FLAC | **off** (`MA_NO_FLAC`) |

MP3 and FLAC are trimmed on purpose: WAV covers short effects and OGG covers music at
a fraction of the size, and each extra decoder is binary weight in every build. Turning
one back on is one line in `ma_defines` in `build.zig` — but note that MP3 carries
patent-expiry history no game asset pipeline needs.

Clip paths are **project-relative and may not escape the project**: `..` is refused,
the same rule `Project.resolve` and the script loader enforce. A refused or missing
clip is logged **once per clip path** — never once per frame — and playback carries
on. Sound is the one subsystem where a hard failure would be worse than silence.

## The Lua surface

Four calls, under `zigame.audio`. Everything attached to an entity is component data
and already works through `self:get("AudioSource")` / `self:set("AudioSource", …)` —
no per-component binding code exists, and none is needed.

| Call | Does |
| --- | --- |
| `zigame.audio.play(path [, opts])` | Fire-and-forget one-shot, decoded, mixed flat. |
| `zigame.audio.play_at(path, {x, y, z} [, opts])` | The same, spatialised at a world position. |
| `zigame.audio.stop_all()` | Cut every sound, including the ones components own. |
| `zigame.audio.set_bus_volume(bus, volume)` | Move one mixer slider. |

`opts` is `{ volume = 1, pitch = 1, bus = "sfx" }`; any key may be omitted. `bus` is
a name this project has (see [Buses](#buses)) — anything else is a Lua error saying
which ones do exist, because a typo must never silently play into the wrong group.
Positions accept `{x =, y =, z =}`, `{1, 2, 3}` or three loose numbers, like every
other vector in the Lua API.

Every `play` and `play_at` is an `audio_play` row in the event trace (docs/TESTING.md →
"Event trace") about the calling script's entity, on the frame it ran, with or without a
sound device — the same row the `play_sound` tool and a reaction row write, so a play test
proves "every pickup makes a sound" by counting `t.events({ kind = "audio_play" })`. A clip
that is not in the project still plays nothing and logs one line, and its row says
`"missing": true`, so a count cannot pass on a sound nobody heard.

```lua
function on_update(self, dt)
  if zigame.input.pressed("space") then
    zigame.audio.play("assets/jump.wav", { volume = 0.8, pitch = 0.9 + math.random() * 0.2 })
  end
end

function on_collision(self, event)         -- via zigame.on("collision", …)
  zigame.audio.play_at("assets/thud.wav", event.point)
end
```

**An audio call in a session with no engine does nothing instead of failing the
script** — the deliberate opposite of `zigame.physics.*`, which raises. A missing
simulation means the game is broken and the script should say so loudly; a machine with
no working sound device should still play the game.

One-shots are capped at **64 concurrent** (past that the oldest is dropped, one that loops never) and
**1024** component-driven sounds per scene, so no script loop can exhaust memory.

⚠ **In a match, `zigame.audio.play` is heard on the machine that ran the line.** A rule that only
the host runs is silent for everyone else: play a **cue** there (`zigame.cue("hit", target)`,
docs/NETWORKING.md → "Cues"), whose sound every player near it hears.

## The third door: `play_sound`

The same fire-and-forget one-shot, reachable without a script and without a
component — one op, one MCP tool, one CLI subcommand:

```
Ops.playSound(.{ .clip, .volume = 1, .pitch = 1, .bus = "sfx", .position = null })
```

| Door | Call |
| --- | --- |
| **op** | `session.ops().playSound(request)` (`src/ops/api.zig` → `PlaySoundRequest`) |
| **MCP** | tool `play_sound` — `{clip, volume, pitch, bus, position:[x,y,z]}` |
| **CLI** | `zigame sound <dir> <clip> [--volume V] [--pitch P] [--bus B] [--seconds N]` |

`position` is a world position in metres (Y up, −Z forward); omit it and the
sound is mixed flat, where the listener cannot affect it.

**The op is stricter than the engine, on purpose.** `AudioEngine` never fails a
frame — a missing clip is one log line and silence, because a broken sound must
not stop a game. But a caller that named one file and pressed a button deserves
an answer, so `playSound` checks everything first and maps each failure to its
own error:

| Refusal | Error |
| --- | --- |
| No audio engine in this session (miniaudio would not start) | `NotSupported` |
| The clip is not there | `NotFound` |
| The clip path leaves the project (`../`) | `IoFailed` |
| A bus that is not `sfx` / `music` / `ui` / `voice`, an empty clip, a negative volume, a pitch of 0 | `InvalidField` |

Nothing is added to the mix when it refuses. What it cannot promise is that the
file *decodes*: a `.mp3`, a truncated WAV or a broken OGG exists, so the op
reports the sound as started and the engine's own rule takes over — one log
line per clip and silence. Only the mixer knows, and it is not allowed to fail
a frame to say so.

**`zigame sound` is the one that can be heard.** It opens the project (no scene:
a one-shot needs no world) as a host a person hears, starts the clip on the
platform's device, names the backend and waits `--seconds N` (default 2) so the
process outlives the sound. With `ZIGAME_AUDIO=none`, or on a machine whose
device would not open, the clip is still checked and mixed, and it says why the
room is quiet and exits 0:

```bash
zig-out/bin/zigame sound MyGame assets/coin.wav --volume 0.8    # heard
ZIGAME_AUDIO=none zig-out/bin/zigame sound MyGame assets/coin.wav   # checked, mixed, silent
```

The editor is where the tool is meant to be *audited*: the agent calls
`play_sound` and the human sitting in front of it says whether that was the
right sound — the editor opens the device itself. CI hears nothing whatever the
environment says, because a test build is always `no_device`.

## Subtitles

What a sound says, in words, for players who do not hear it: `subtitles.json` at the project's root.

```json
{
  "speakers": { "Mira": "#ffd37a", "guard": { "name": "@guard", "color": "#9ad1ff" } },
  "sounds": {
    "assets/sounds/storm.wav": "[thunder]",
    "assets/voice/gate.wav": { "speaker": "Mira", "text": "The gate is open." },
    "assets/voice/intro.wav": { "speaker": "Mira", "lines": [
      { "at": 0, "text": "We have one night." },
      { "at": 2.4, "text": "@intro_2", "seconds": 3 }
    ] }
  }
}
```

**The words belong to the sound**, so they come up wherever it is played from: an `AudioSource`, a reaction
row, a script, a cue, an effect, a level's `Music`. Nothing else has to know of them, and a project without
the file has none. As everywhere, `voice/gate.wav` is `assets/voice/gate.wav`; of two names for one sound the
first in the file counts. A sound the engine makes for an effect goes by the name the effect gives it:
`"made:explosion": "[an explosion]"` (docs/EFFECTS.md).

- A sound is one line of words, or a `speaker` with a `text`, or several `lines` of a longer recording,
  each `at` so many seconds after it starts. In square brackets is what is heard and not said. `@key` is a
  line of `strings.json`, and `{coins}` and `{action:use}` work as in any text.
- **A line stays as long as it takes to read**, a second and a half to ten, or its `seconds`. A sound that
  is stopped takes its line with it, and one that did not happen after all does too: an action the host
  refused, a tick a rollback took back.
- **Three lines at most**, the oldest goes. What somebody says next takes the place of what they said
  before.
- **Half of the window stays the game's**, however narrow it is and however large somebody wants the
  words: a line too long for the other half is written in smaller letters, and the older ones go. An
  upright window has letters its width has room for, and a word stays whole as long as letters of the
  size everybody has can keep it so.
- `speakers` gives somebody a colour, and the name as the player reads it; one that is not listed is
  called what the sound calls them.
- **An arrow** points to a voice or a sound with a place in the world that is out of the picture: to the
  left, to the right, or behind. An `AudioSource` too far away to be heard says nothing.
- They stand at the bottom of the window (`"place": "top"` is the other way), over the game's screens and
  under one that pauses it.
- A recording that is not there yet has its words already: they are played as the sound would be.
- **What a film says, and what somebody says in passing** (docs/STORY.md), is shown the same way, one line
  nearest to the edge, and in the dark bar of a film when it has room there. The words of a recording a
  film plays are seen as well. The box of a conversation is not a subtitle: it is there for everybody, and
  the subtitles stand above it.

**The player's own choices** are on the ready page `accessibility` (docs/CONTROLS.md → "The options"):
none at all, how large, how dark the box, the names, the arrows. Subtitles are on unless they say
otherwise.

**A line with no sound** is a script's:

```lua
zigame.subtitles.say("The gate is open.", { speaker = "Mira", from = self.entity })
zigame.subtitles.say("[a door slams]", { from = { x = 4, y = 0, z = -9 }, seconds = 2 })
zigame.subtitles.clear()
```

| Door | Call |
| --- | --- |
| **MCP** | `subtitles` with `sound` and `text` (and `speaker`, `at`, `seconds`), or `speaker` with `color`; with nothing it lists the sounds, and those without words |
| **CLI** | `zigame subtitles <dir> set assets/voice/gate.wav "The gate is open." speaker=Mira` · `ls` · `rm` · `speaker Mira #ffd37a` · `place top` |
| **chat** | `/subtitles` |

Saving the file changes the words of a running game. `zigame check` names what in it cannot be used and
a sound it names that is not there, and which recordings on the `voice` bus have no words. Every line is a
`subtitle` row of the event trace, with or without a sound device and whatever the player chose, so a play
test reads what a player would: `t.events({ kind = "subtitle" })`. They are only for the eye: not in the
world, a save, a digest or a match, and a script cannot ask what is up.

## Making sounds and music

The engine has its own synthesiser
(`src/sound_design/`, core tier, pure Zig), so "create every asset" includes the audio.

| Door | Sound effects | Music loops |
| --- | --- | --- |
| **op** | `Ops.makeSound(allocator, MakeSoundRequest)` | `Ops.makeMusic(allocator, MakeMusicRequest)` |
| **MCP** | `make_sound {preset, seed, params, path, from, preview}` | `make_music {mood, key, tempo, bars, intro_bars, seed, instruments, lead, volume, params, path, from, preview}` |
| **CLI** | `zigame sfx <dir> [preset] [--seed N] [--params JSON] [--out P] [--from P] [--json]` | `zigame music <dir> [mood] [--key K] [--tempo N] [--bars N] [--intro N] [--instruments a,b] [--lead W] [--seed N] [--volume V] [--params JSON] [--out P] [--from P] [--json]` |
| **chat** | `/make_sound`, and the `/sounds` sheet | `/make_music`, and the `/sounds` sheet |

The two ops live in `ops/sound_design_ops.zig`, over `src/sound_design/`.
Both answer a refusal in a sentence (`refused`), never an error, and write nothing then. Both
are on the agent's allowlist (`agent/api.zig` → `auto_approved_mutators`): they only ever write
new files under `assets/`, or files they made themselves, as one `edit:` checkpoint Undo
reverts.

### Sound effects

An sfxr-style generator (`sound_design/sfx.zig`): one oscillator whose pitch slides, steps
through an arpeggio and wobbles, shaped by an envelope with a punch, a resonant low-pass, a
high-pass and a flanger. A **preset** is a starting point: `jump`, `coin`, `pickup`, `powerup`,
`hit`, `hurt`, `explosion`, `laser`, `shoot`, `blip`, `select`, `land`, `step`, `spring`,
`portal`, `magic`, `win`, `lose`. Its **seed** is a variation inside the preset's character (0
is the preset's own middle); try a few and keep the best. **`params`** sets any parameter over
it, in units a person reads:

| Parameter | Unit, range | Meaning |
| --- | --- | --- |
| `wave` | square, saw, triangle, sine, noise | the oscillator |
| `frequency` | Hz, 20–20000 | the starting pitch |
| `slide`, `slide_change` | octaves a second (and per second) | the pitch's glide: + rises |
| `min_frequency` | Hz, 0 off | a falling pitch ends the sound here |
| `vibrato_depth`, `vibrato_rate` | semitones, Hz | the wobble |
| `arpeggio`, `arpeggio_step` | semitones (≤ 8), seconds | notes stepped through, the last held (`[0, 7]` a fifth) |
| `duty`, `duty_sweep` | 0–1, per second | a square's width |
| `repeat` | seconds, 0 off | the pitch starts over (a power-up's stairs) |
| `attack`, `sustain`, `decay` | seconds (≤ 10 together) | fade in, hold, fade out |
| `punch` | 0–1 | how much louder the hold starts |
| `phaser_offset`, `phaser_sweep` | ms, ms a second | the flanger |
| `lowpass`, `lowpass_sweep`, `resonance` | Hz (0 off), octaves a second, 0–1 | the low-pass |
| `highpass`, `highpass_sweep` | Hz (0 off), octaves a second | the high-pass |
| `volume` | 0–1 | the level |

A sound starts with a 1.5 ms fade and ends with a 5 ms one, so it never clicks; one whose
parameters would clip is scaled down WHOLE to a 0.98 peak (one gain, never a limiter) and the
answer warns. It is written mono, 16-bit, 44.1 kHz.

**The answer is how an agent that cannot hear knows what it made**: `seconds` heard (to
−60 dB), `peak`, `rms`, and the pitch near the start and the end, `start_hz` / `end_hz` from the
autocorrelation (`sound_design/analysis.zig`) — a jump rises, a hit falls, `0` is noise.

### Music loops

A small composer (`sound_design/music.zig`) over the same oscillators. A **mood** picks a key,
a tempo, three chord progressions, bass and drum patterns, instruments and an echo:

| Mood | Key, tempo | Character |
| --- | --- | --- |
| `calm` | F major, 84 | soft pads, a triangle melody, light drums, two bars a chord |
| `upbeat` | C major, 124 | four on the floor, a square lead |
| `tense` | D harmonic minor, 138 | pulsing bass, half-time drums |
| `heroic` | G mixolydian, 112 | a saw lead, galloping bass, the flat-seven lift |
| `chiptune` | C major, 150 | a 25 % square lead, arpeggios, noise drums, no pads |
| `ambient` | E lydian, 72 | long pads, a sine melody, deep echoes, no drums |
| `playful` | F major, 116 | staccato triangle, a bouncing root-fifth bass |
| `mysterious` | A phrygian, 92 | the flat-two colour, sparse and soft |

`key` is `C`, `F#`, `Bb`, optionally with a mode: `A minor` (`Am`), `D dorian`, `E harmonic_minor`
(major, minor, dorian, mixolydian, lydian, phrygian, harmonic_minor). `tempo` is 40–240, `bars`
the loop's length (1–64), `intro_bars` 0–4 (1 by default), `instruments` the ones that play
(melody, bass, pads, drums, arpeggio), `lead` the melody's wave, `volume` its peak (1 is
−1 dBFS), and the **seed** picks the progression and the patterns and writes the melody. A
track is at most 120 s.

**In key**: every note is one of the mode's seven; chords are the mode's own triads (sevenths
for calm, ambient and mysterious), voiced near the last; the melody is two-bar phrases, A A′ B
A″, landing on chord tones on strong beats, stepping between (over a pentatonic for calm,
upbeat, chiptune, ambient and playful), ending each phrase with a breath and the loop on the
chord tone nearest the tonic. **In time**: a sixteenth is a whole number of samples
(`music.stepFrames`), so every bar is exactly as long as every other and the loop ends on a
sample; the answer's `tempo` is the one that plays (124 bpm plays at 123.99). The drums end the
loop with a fill.

**It loops without a click.** The loop is rendered in its *steady state*: every note's release
and every echo that rings past the loop's end is folded back onto its start, so bar one sounds
exactly as it does when the loop has just played. The render is linear — voices summed, a filter
per note, one ping-pong delay — so the fold is exact, not a crossfade. The **intro** is the same
steady state's last bars faded in per instrument (the pads and bass swell from silence, the
drums come in for the fill, the melody's echoes in the last 60 ms); every fade reaches 1 where
the loop starts, so the intro runs into bar one as the loop's own end does, and the file starts
at silence. The file is `[intro][loop]`; its import sidecar gets `loop_start` (the intro's
length, landing on the exact frame the mixer rounds to) and `loop_end` 0, so a looping `Music`
or `AudioSource` plays the intro once and the loop after it ([Import settings](#import-settings-loop-points-and-normalisation)).
With `intro_bars` 0 the file is the loop alone and starts mid-sound: give the `Music` a
`fade_in`.

**Why WAV, music too**: the engine decodes WAV and OGG but encodes neither Vorbis nor anything
lossy (stb_vorbis only decodes; miniaudio's encoder writes WAV), and a lossy encoder would pad
the start with priming samples — exactly the click at the loop point the composer is built not
to have. A WAV is exact. The price is size: stereo 16-bit 44.1 kHz is 10.6 MB a minute (an
8-bar upbeat track, 17 s, is 3.0 MB).

### What a made file writes

| File | What |
| --- | --- |
| `assets/sounds/<preset>.wav`, `assets/music/<mood>.wav` | the sound (then `_2`, `_3` … beside one already there), or where `path` says (a `.wav` under `assets/`) |
| `<file>.recipe.json` | its recipe: every parameter, the preset and seed (a sound) or the mood (a track), the generator version and the made file's size and SHA-256 (`sound_design/recipe.zig`, docs/ASSETS.md → "Made assets") |
| `<file>.import.json` | a track's `loop_start` (other settings a person set are kept) |
| `credits.json` → `CREDITS.md` | a record with licence `own` ("Made for this game") and the recipe in words as its source |

**Making it again**: `from` names a made file; its recipe is read, the call's arguments are set
over it, and the file is written in place (`remade`). A `path` naming a made file does the same.
⚠ A path holding a file the engine did NOT make (no recipe beside it — an imported recording)
is refused: a person's file is never replaced.

**Play** (`preview`) renders the same file into `.zigame/sound_design/preview-<hash>.wav`
(git-ignored, named by its content so a changed sound never plays a stale decode; older
previews are deleted) and plays it through the session's mixer on `sfx` or `music`: no file
under `assets/`, no recipe, no credit, no checkpoint. In the editor the person hears it; a
headless host mixes it silently.

⚠ **A recipe is a sidecar, never an asset.** **`zigame check`** reads every recipe
(`project/validate.zig` → `checkRecipes`): one that does not parse is an error naming the key; a
recipe whose file is gone, a file that is no longer what its recipe made (edited by hand or
replaced — `from` would throw that away) and a recipe from another generator version are
warnings. `list_assets` (and `zigame asset ls`, `/assets`) shows a made file as `made`, never
lists a recipe as an asset; `zigame asset rm` deletes the recipe with its file.

### The sound designer — `/sounds`

A sheet over the picture (`editor/sound_sheet.zig`): Sound effect or Music loop;
the preset or mood chips, the wave, a Variation stepper and nine sliders (pitch, slide, fade
in, hold, fade out, punch, vibrato, low-pass, volume) or the key, tempo, bars, intro and the
instruments; **Play** is the op's `preview`, **Save** the op. It holds no sound logic: what it
knows is which slider is which parameter.

### The same bytes everywhere

A recipe made on one machine must make the same file on another, or `check`'s comparison and
`from` would mean nothing. The synthesiser uses IEEE basic operations only — a ninth-order
polynomial sine and an eighth-order power of two instead of libm's `sin` and `exp2`, whose
last bit differs between platforms — and its random stream is SplitMix64 written out, not
std's (which may change in a Zig bump). `sound_design/golden_tests.zig` folds every preset at
two seeds and a track of every mood into one digest, `0x801e74e277921282`, which both the
native `zig build test` and `zig build web-test` (wasm32 under Node) must land on.

### How the agent verifies it

The answer's numbers first (above); then the game: a `Music` on the made track is an
`audio_play` row with `"music": true` in `events`, a sound a reaction or a script plays is a
row too, and `get_buses` reads the bus's meter while it plays in the editor. The recipe "Sound
and music made for the game" (`.zigame/recipes/sound.md`) walks it, and its example runs on a fresh
project in `mcp/agent_recipes_tool_tests.zig`.

### Tests

- `sound_design/sfx_tests.zig` — the same parameters make the same bytes and another seed
  another sound; every preset at six seeds is heard (peak ≥ 0.2, RMS ≥ 0.04), never clips and
  lasts as long as its kind does (a blip 0.04–0.12 s, an explosion 0.5–1.3 s); a jump, a coin
  and a fanfare rise and a laser, a hit and a sigh fall (zero crossings early against late); an
  explosion, a shot and a step are noise and the rest tones (autocorrelation clarity); no two
  presets are the same sound; refusals name the parameter.
- `sound_design/music_tests.zig` — determinism; every mood with its drums out has ≥ 90 % of
  its pitched energy on the key's seven pitch classes (Goertzel chroma), and another key moves
  it; every note is on the sixteenth grid, inside the loop and in the mode; the drums keep a
  tempo asked for (97 bpm: every onset within 4 ms of a sixteenth); the folded loop equals
  three loops rendered end to end (to 1e-4 of the peak); across the file's loop point the
  samples are continuous music's; the intro starts at silence and ends as the loop does.
- `sound_design/weather_sound_tests.zig`, `audio/weather_audio_tests.zig` — thunder close by is louder and higher
  than from far away, ends, stays under full and is duller under a roof; it is heard when its sound has had time
  to come, and once. Rain, wind and sand are louder in more of them, each at its own pitch, silent without them,
  and rain is not heard over its clouds.
- `sound_design/recipe_tests.zig`, `wave_file_tests.zig`, `synth_tests.zig`,
  `analysis_tests.zig` — the sidecar round-trips and refuses in words (a `loop_start` is zero
  or more seconds, as in the import sidecar, so `1e309` is refused, not written back as
  `inf`); the WAV header; the polynomial sine and power of two against std's; the analyses on
  known signals.
- `ops/sound_design_ops_tests.zig` — the WAV, recipe and credit as one checkpoint; a second
  sound beside the first; `from` in place; a person's file never replaced; every refusal; a
  track's loop point on the exact frame; a preview heard in the mixer (RMS > 0.01 pulled) with
  nothing under `assets/`; `check`'s three rules; `list_assets` and `remove_asset`.
- `mcp/sound_design_tools_tests.zig` — the tools' answers, and a `Music` on a made track heard
  on the music bus with its `"music": true` row.
- `editor/sound_sheet_tests.zig` — the sliders' mapping, the requests, `/sounds` through both
  panes with a real mouse at 1.0 and 1.75 with no lint findings, and the smallest window: the
  list has room and both buttons are whole.

## The layout check

translate-c **silently drops `_Alignas` on struct fields**, which cost the physics spike
a stack smash (`vendor/zphysics/PORTING.md`), and miniaudio uses `MA_ATOMIC(alignment,
type)` in 56 places. Every one of them asks for *natural* alignment today, so the
translated twins match — but the failure mode if a bump changes that is heap corruption
on the audio thread, not a compile error.

So `vendor/miniaudio/ma_impl.c` exports the C compiler's own numbers
(`zg_ma_sizeof_engine`, `zg_ma_alignof_engine`, …) and `assertLayout()` compares them
with Zig's `@sizeOf`/`@alignOf` at every `AudioEngine.create`. A mismatch refuses to
start and names the struct. miniaudio, unlike Jolt, is a C API with no hidden C++
layout, so a plain size/align comparison is enough.

**Rule for anyone touching `vendor/miniaudio`:** every configuration macro goes in the
single `ma_defines` list in `build.zig`, which feeds **both** the translate-c step and
the C compile. Several `MA_NO_*` flags gate `#ifdef` members inside the *public*
`ma_context` / `ma_device` structs, so a define present on one side only changes
`@sizeOf` on the Zig side with no diagnostic at all.

## Why miniaudio

Measured against the two alternatives:

- **SDL3 audio** is already linked and would cost +27 KB, but it reaches the build only
  through the GPU module set — an SDL-backed audio system could not live in the core
  layer or run under `-Dgpu=false`, so `zig build test` would not cover it. It also has
  no spatializer, listener, attenuation or pan, so the 3D half would be a mixer we
  write and own.
- **zaudio** (the zig-gamedev wrapper) hardcodes `-DMA_NO_NULL`, offers no decoder or
  backend trimming, and hand-mirrors miniaudio's structs, which makes every miniaudio
  bump an ABI audit.
- **miniaudio direct** costs +530 KB in ReleaseFast (+70 KB of that is stb_vorbis) and
  passes translate-c unmodified, because the whole implementation sits behind
  `MINIAUDIO_IMPLEMENTATION` and `MA_API` is a plain `extern` for a static build.

## What is left

- **Meters: one number per strip.** RMS and peak over the whole window, no left/right
  split, no peak hold and no dB readout in the sheet; the status strip shows no
  meter, and `zigame sound` prints none (it has no mix to pull).
- **Occlusion is one ray.** A wall is all or nothing — no partial occlusion through a
  thin fence, no transmission by material, and no sound finding its way round a
  corner (diffraction). The ray is from the listener's position, not its ears.
- **Reverb: one room at a time.** The deepest zone wins; two rooms are never heard
  at once, the room does not depend on where the SOURCE is (a sound in the next room
  rings with yours), and there are no early reflections or presets.
- **The mixer is not persisted.** `set_bus_volume` lasts as long as the session;
  a player's sliders should survive a restart, which is save/load's business
  and a `/settings` sheet's (stream 4).
- **The editor's "sound plays" indicator.** Nothing in the UI shows that audio is
  running, which mode it is in, or which sources are audible. The state is there
  now — `soundCount()`, `busList()`, `musicPlaying()` — and the status strip is
  where it goes (stream 4).
- **`Music` has no scheduled transitions.** A crossfade starts when `track`
  changes, not on the next bar; anything musical about the timing (Quartz-style
  quantisation) is not modelled at all.
- **Real-device verification is by log line, not by ear.** A window host prints
  the backend it opened and the tests prove the mix is non-zero, but no
  automated check can confirm a human heard anything.
- **No mute switch in the UI.** `ZIGAME_AUDIO=none` is the only way to silence a
  run; a settings toggle, a `--mute` flag and a player-facing volume in a
  packaged game's own settings are not there yet.
- **Made sounds and music are modest.** One oscillator per sound effect (no layering of two
  sounds into one), no recorded or physically modelled instrument, one time signature (4/4),
  no swing, no reverb inside a track (an echo only), no stems or layers for a game to bring in
  as it gets tense, and a composer's melody that a long loop repeats. Music is written as WAV
  (10.6 MB a minute): the engine has no Vorbis encoder. The sheet's sliders reach nine of a
  sound's twenty-four parameters; `params` reaches all of them.
- **Nothing pulls the mix in a device-free host.** `zigame sound` and `zigame mcp`
  start a one-shot into a `no_device` engine that no one advances (neither ticks),
  so the sound is created and correct but never consumed. Harmless — the sounds are
  reaped by the next `update` or by `stopAll` — but it means "it played" in those
  hosts is a claim about the mixer, not about time passing.

## One-shot handle control and bus pausing

- `zigame.audio.play(clip [, opts])` and `zigame.audio.play_at(clip, pos [, opts])` return a `u32` handle (`0` when unavailable or failed). `opts` accepts `volume`, `pitch`, `bus`, and (for spatial sounds) `min_distance`, `max_distance`, and `rolloff`.
- Live one-shot handles can be controlled with `zigame.audio.stop(handle)`, `set_paused(handle, bool)`, `set_volume(handle, vol)`, `set_pitch(handle, pitch)`, `set_position(handle, pos)`, and queried with `is_playing(handle)`. `set_paused(handle, false)` on a sound that is over does nothing: play it again with `play`.
- Bus state can be queried and paused via `zigame.audio.get_bus_volume(bus)`, `set_bus_paused(bus, bool)`, and `is_bus_paused(bus)`. Changing a `Music` component's `bus` at runtime reloads the track onto the new bus group.
- Showing a `pauses_world` screen calls `AudioEngine.setWorldPaused(true)`, pausing world buses (`sfx`, `voice`, custom room buses) while keeping `"ui"` and `"music"` audible.
