/* The translate-c root: declarations only.
 *
 * `MINIAUDIO_IMPLEMENTATION` is deliberately NOT defined here — that is the
 * whole reason miniaudio passes translate-c unmodified (DECISIONS D13). The
 * root `build.zig` compiles this with the same `-D` list as `ma_impl.c`.
 */
#include "miniaudio.h"
