// The native tier's panic guard (DECISIONS D30 (6), docs/PROJECT_FORMAT.md ->
// "Native code").
//
// A native system runs inside `zigame_native_guarded_call`. When the project's
// library panics, its panic handler (`sdk.zig`'s `Panic`) calls back into the
// engine, which calls `zigame_native_bail`: the stack is cut back to the
// guarded call, which returns 1 instead of 0, and the engine marks the module
// faulted and keeps running. Written in C because a function that returns
// twice has to be one the compiler knows returns twice. Never compiled for
// wasm, where there is no library to guard.
typedef void (*zigame_native_system)(const void *context);

#if defined(__x86_64__) || defined(__i386__)
// `__builtin_setjmp` needs no libc and restores only what the guarded call
// itself saved: five words.
typedef struct {
    void *words[5];
} GuardBuffer;
#define GUARD_SET(guard) __builtin_setjmp((guard).words)
#define GUARD_JUMP(guard) __builtin_longjmp((guard).words, 1)
#else
// clang has `__builtin_setjmp` on x86 only ("not supported for the current
// target" on aarch64-macos, which `zig build mac-check` compiles), so anywhere
// else it is libc's, which every such engine links. Apple's `_setjmp` skips the
// signal mask `setjmp` saves there: a system call per guarded call per frame.
#include <setjmp.h>
typedef struct {
    jmp_buf buffer;
} GuardBuffer;
#if defined(__APPLE__)
#define GUARD_SET(guard) _setjmp((guard).buffer)
#define GUARD_JUMP(guard) _longjmp((guard).buffer, 1)
#else
#define GUARD_SET(guard) setjmp((guard).buffer)
#define GUARD_JUMP(guard) longjmp((guard).buffer, 1)
#endif
#endif

static _Thread_local GuardBuffer guard_buffer;
static _Thread_local int guard_depth;

// No stack protector here: a stack-protector build (every test binary, which
// links libc) checks this frame's canary on the way out of the SECOND return,
// after the long jump restored the frame and stack pointers but not what the
// check compares against, and reports "stack smashing" where there was none.
// The frame holds nothing a caller can overflow.
__attribute__((no_stack_protector)) int zigame_native_guarded_call(zigame_native_system system, const void *context) {
    // Neither is written between the set and the jump, so both survive it;
    // volatile keeps them in memory all the same.
    volatile GuardBuffer saved = guard_buffer;
    volatile int depth = guard_depth;
    if (GUARD_SET(guard_buffer) == 0) {
        guard_depth = depth + 1;
        system(context);
        guard_depth = depth;
        guard_buffer = saved;
        return 0;
    }
    guard_depth = depth;
    guard_buffer = saved;
    return 1;
}

// Back to the innermost guarded call. Returns (doing nothing) when there is
// none: the caller then knows nobody is waiting for it.
void zigame_native_bail(void) {
    if (guard_depth > 0) GUARD_JUMP(guard_buffer);
}
