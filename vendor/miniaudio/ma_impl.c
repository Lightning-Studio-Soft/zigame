/* The one miniaudio translation unit.
 *
 * Built by the root `build.zig` into the static `miniaudio` library with the
 * SAME `-D` list that feeds the translate-c step (`ma_defines` there). Several
 * `MA_NO_*` flags gate `#ifdef` members inside the PUBLIC `ma_context` /
 * `ma_device` structs, so a disagreement between the two silently changes
 * `@sizeOf` on the Zig side and corrupts memory. Never add a define here.
 *
 * OGG comes from stb_vorbis through miniaudio's sanctioned two-include recipe:
 * the header-only pass first (so `MA_HAS_VORBIS` is defined while miniaudio's
 * own implementation compiles and it registers the Ogg decoding backend), the
 * implementation pass after. Gated on ZG_WITH_VORBIS so the OGG decoder can be
 * dropped from a build without editing this file.
 */
#if defined(ZG_WITH_VORBIS)
  #define STB_VORBIS_HEADER_ONLY
  #include "stb_vorbis.c"
#endif

#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#if defined(ZG_WITH_VORBIS)
  #undef STB_VORBIS_HEADER_ONLY
  #include "stb_vorbis.c"
#endif

/* ── The layout canary (src/audio/engine.zig `assertLayout`) ──────────────────
 *
 * translate-c drops `_Alignas` / `__attribute__((aligned))` on struct members
 * SILENTLY (zig-toolchain skill; it cost the physics spike a stack smash), and
 * miniaudio uses `MA_ATOMIC(alignment, type)` in 56 places. Every one of those
 * asks for natural alignment today, so the translated twins match — but a
 * miniaudio bump could change that, and the failure mode is heap corruption in
 * the audio thread. These give the Zig side the C compiler's own numbers so it
 * can refuse to run instead.
 */
size_t zg_ma_sizeof_engine(void)          { return sizeof(ma_engine);          }
size_t zg_ma_alignof_engine(void)         { return _Alignof(ma_engine);        }
size_t zg_ma_sizeof_sound(void)           { return sizeof(ma_sound);           }
size_t zg_ma_alignof_sound(void)          { return _Alignof(ma_sound);         }
size_t zg_ma_sizeof_sound_group(void)     { return sizeof(ma_sound_group);     }
size_t zg_ma_alignof_sound_group(void)    { return _Alignof(ma_sound_group);   }
size_t zg_ma_sizeof_engine_config(void)   { return sizeof(ma_engine_config);   }
size_t zg_ma_alignof_engine_config(void)  { return _Alignof(ma_engine_config); }
size_t zg_ma_sizeof_sound_config(void)    { return sizeof(ma_sound_config);    }
/* zigame's own nodes (src/audio/nodes.zig) embed an `ma_node_base` and fill an
 * `ma_node_config`; both are checked like the structs above. */
size_t zg_ma_sizeof_node_base(void)       { return sizeof(ma_node_base);       }
size_t zg_ma_alignof_node_base(void)      { return _Alignof(ma_node_base);     }
size_t zg_ma_sizeof_node_config(void)     { return sizeof(ma_node_config);     }
size_t zg_ma_alignof_node_config(void)    { return _Alignof(ma_node_config);   }
size_t zg_ma_sizeof_resource_manager(void){ return sizeof(ma_resource_manager);}
