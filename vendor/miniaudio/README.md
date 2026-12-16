# miniaudio — vendored

Upstream: [mackron/miniaudio](https://github.com/mackron/miniaudio) at **`9634bed`**
("Version 0.11.25"). Choice of **public domain (Unlicense) or MIT-0** — `LICENSE`
kept as shipped. The engine-side reference is
`docs/AUDIO.md`.

| File | Upstream path | sha256 |
| --- | --- | --- |
| `miniaudio.h` | `miniaudio.h`, plus the one patch below | `e9504a463b6951db66e726ab428f058f8249d77252df7356d9b4750ea9534920` (upstream: `e9e742f8c4d7cdd0fc81ba7f1c47b719d98d45e0138849aa0ec1e574d554a1ee`) |
| `stb_vorbis.c` | `extras/stb_vorbis.c` | `c8daf8d9f0dad818a1cb6c9194eeb4503b63b8cbf8c744efc12942f3d679f686` |
| `LICENSE` | `LICENSE` | `cf00884e3bae1ec7b49e96bc014079f5b4c803987586b894ac431779927c67b3` |
| `LICENSE.stb_vorbis` | nothings/stb `LICENSE` | `11dd149dbc50748419a22fcec275b5bcfb4c2d86d9fba8802e5c4ffd40c94609` |

`stb_vorbis.c` is **v1.22**, byte-identical between miniaudio's `extras/` and
[nothings/stb](https://github.com/nothings/stb) `2c980bb` (verified 2026-09-03) — so it
is vendored once, from miniaudio, under stb's own MIT / public-domain licence.

**Upstream bytes, with one patch.** `stb_vorbis.c` is unmodified; `miniaudio.h` carries the one
patch below. `.gitattributes` marks both `-text` so the repo's `eol=lf` normalisation cannot
rewrite miniaudio.h's CRLF and invalidate the hashes above. A version bump is a
**re-import**: replace the two files, put the patch back unless upstream has fixed it, refresh
the table, re-run `tools/zig build test` (`src/audio/audio_tests.zig` asserts the version
string, the struct layout and the patch).

## One patch: a job is counted done before it wakes its waiter (2026-11-13)

In 0.11.25 three resource-manager jobs, `load_data_stream`, `load_data_buffer` and
`free_data_buffer`, signal the thread waiting on them and only then add one to the object's
`executionPointer`. That object is the caller's, and the caller may free it as soon as it
wakes. `ma_sound_init` does that itself when a streamed load fails: it frees the data source
and returns the error. The late increment then lands in freed memory. When the next stream
reuses that memory, its first job never matches the counter and re-posts itself forever:
the job thread spins at 100 % and the frame that started the sound waits in a futex. perf
showed it (`ma_job_queue_post` from `load_data_stream`) in the real-game recipe test, whose
kit ships an `.ogg` miniaudio cannot open, and in gate 10's music crossfade, each hanging for
hours on a loaded machine. The patch moves each increment before the job's first signal and
fence release; `load_data_buffer` reads `has_connector` into a local first. `free_data_stream`
already had its increment commented out upstream, and the buffer-node jobs touch only nodes
the resource manager owns. `audio_tests.zig` ("miniaudio counts a stream or buffer job done
before it wakes…") holds the order and fails on the upstream bytes.

Ours, and the only files here that are not upstream:

- **`ma_impl.c`** — the single implementation TU (`MINIAUDIO_IMPLEMENTATION`), the
  two-include stb_vorbis recipe behind `ZG_WITH_VORBIS`, and the `zg_ma_sizeof_*` /
  `zg_ma_alignof_*` canaries the Zig side checks at startup.
- **`ma_translate.c`** — the translate-c root: `#include "miniaudio.h"` with **no**
  `MINIAUDIO_IMPLEMENTATION`. That is exactly why miniaudio needs no fork: only the
  declarations reach Aro, and `MA_API` is a plain `extern` for a static build, so the
  `__attribute__((visibility("default")))` that master's translate-c rejects off Windows
  never appears.

## The one rule: a single define list

`ma_defines` in the root `build.zig` is applied to **both** `TranslateC.defineCMacro` and
the C compile's `-D` flags. Several `MA_NO_*` flags gate `#ifdef MA_SUPPORT_*` members
inside the **public** `ma_context` / `ma_device` structs, so a define present on one side
and missing on the other changes `@sizeOf` on the Zig side with no diagnostic — the
symptom is corrupted memory on the audio thread, not a compile error. Never add a
`#define` to `ma_impl.c`; add it to `ma_defines`.

What the list turns off today: the legacy/duplicate backends (DirectSound, WinMM, JACK,
WebAudio, sndio, audio(4), OSS) and the FLAC and MP3 decoders. What stays: WASAPI
(Windows), CoreAudio (macOS), ALSA + PulseAudio (Linux), the `null` backend (a device with
no hardware) and `noDevice` engines (no device at all — how the tests pull frames), plus
the built-in WAV decoder and OGG through stb_vorbis.
